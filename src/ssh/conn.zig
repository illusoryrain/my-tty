//! SSH 客户端连接：密钥交换、认证、会话通道、SFTP。
//!
//! 一条 Conn 对应一条 TCP 连接和一个 owner 线程。除认证阶段（发生在
//! WebSocket 线程）外，所有 socket I/O 都只发生在 owner 线程里。

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;
const platform = @import("../platform.zig");
const pty = @import("../pty.zig");
const win = platform.win;
const is_windows = builtin.os.tag == .windows;
const crypto = std.crypto;
const Sha256 = crypto.hash.sha2.Sha256;
const X25519 = crypto.dh.X25519;
const wire = @import("wire.zig");
const keys = @import("keys.zig");
const sftp = @import("sftp.zig");
const transport = @import("transport.zig");

pub const Msg = struct {
    pub const DISCONNECT = 1;
    pub const IGNORE = 2;
    pub const UNIMPLEMENTED = 3;
    pub const DEBUG = 4;
    pub const SERVICE_REQUEST = 5;
    pub const SERVICE_ACCEPT = 6;
    pub const EXT_INFO = 7;
    pub const KEXINIT = 20;
    pub const NEWKEYS = 21;
    pub const ECDH_INIT = 30;
    pub const ECDH_REPLY = 31;
    pub const USERAUTH_REQUEST = 50;
    pub const USERAUTH_FAILURE = 51;
    pub const USERAUTH_SUCCESS = 52;
    pub const USERAUTH_BANNER = 53;
    pub const USERAUTH_PK_OK = 60;
    pub const USERAUTH_INFO_REQUEST = 60;
    pub const USERAUTH_INFO_RESPONSE = 61;
    pub const GLOBAL_REQUEST = 80;
    pub const REQUEST_SUCCESS = 81;
    pub const REQUEST_FAILURE = 82;
    pub const CHANNEL_OPEN = 90;
    pub const CHANNEL_OPEN_CONFIRMATION = 91;
    pub const CHANNEL_OPEN_FAILURE = 92;
    pub const CHANNEL_WINDOW_ADJUST = 93;
    pub const CHANNEL_DATA = 94;
    pub const CHANNEL_EOF = 96;
    pub const CHANNEL_CLOSE = 97;
    pub const CHANNEL_REQUEST = 98;
    pub const CHANNEL_SUCCESS = 99;
    pub const CHANNEL_FAILURE = 100;
};

pub const version = "my-tty_0.2";

const window_size: u32 = 2 * 1024 * 1024;
const max_packet: u32 = 32 * 1024;
/// 一次 SFTP READ/WRITE 的数据量。留出协议与通道头的余量，让整个 SFTP 包
/// 正好落在一个 SSH CHANNEL_DATA 包里，避免每个 32 KiB 请求都被拆成两包。
const sftp_chunk_size: usize = max_packet - 256;
/// 收到这么多终端/SFTP 数据后再批量发一次 CHANNEL_WINDOW_ADJUST；初始窗口
/// 2 MiB，远大于阈值，不会因为延迟补充而把对端卡住。
const window_adjust_threshold: u32 = 512 * 1024;
const kex_algs = [_][]const u8{ "kex-strict-c-v00@openssh.com", "curve25519-sha256" };
const hostkey_algs = [_][]const u8{
    // 和 OpenSSH 一样优先证书算法：服务端同时提供证书和裸主机密钥时
    // 应真正验证证书链，而不是悄悄退回裸密钥让 @cert-authority 失效。
    "ssh-ed25519-cert-v01@openssh.com",
    "ssh-ed25519",
    "ecdsa-sha2-nistp256-cert-v01@openssh.com",
    "ecdsa-sha2-nistp256",
    "rsa-sha2-256-cert-v01@openssh.com",
    "rsa-sha2-256",
};
const cipher_algs = [_][]const u8{"chacha20-poly1305@openssh.com"};
const mac_algs = [_][]const u8{"hmac-sha2-256"};
const comp_algs = [_][]const u8{"none"};

pub const OpenError = error{
    ConnectFailed,
    BadIdentification,
    KexFailed,
    KexAlgorithmMismatch,
    HostKeyMismatch,
    AuthFailed,
    AuthRejected,
    ChannelFailed,
    PacketTooLarge,
    ProtocolError,
} || std.mem.Allocator.Error;

pub const Conn = struct {
    alloc: std.mem.Allocator,
    io: Io,
    t: transport.Transport,

    v_c: []u8 = &.{},
    v_s: []u8 = &.{},
    session_id: [32]u8 = @splat(0),
    have_session: bool = false,
    host_key: []u8 = &.{},
    /// 主机证书的 CA 公钥 blob；普通主机密钥为空。
    host_ca: []u8 = &.{},
    host_key_algo: []const u8 = &.{},
    host_name: []u8 = &.{},
    /// HostKeyAlias：校验主机证书里的 principals 时用它替代真实 HostName。
    cert_host_name: ?[]u8 = null,
    /// 最近一次 USERAuth_FAILURE 里服务器允许的方法；用于诊断与选择下一步。
    auth_methods: [128]u8 = undefined,
    auth_methods_len: usize = 0,
    /// 最近一次 USERAuth_FAILURE 的 partial success：服务器已接受一个因子，
    /// 还要求继续完成剩下的因子（如 publickey+password）。
    auth_partial: bool = false,
    /// 键盘交互遇到了无法用已知密码回答的提示（OTP 等）。
    kbd_needs_prompt: bool = false,

    local_id: u32 = 0,
    term_local: u32 = std.math.maxInt(u32),
    term_remote: u32 = 0,
    term_window: u32 = 0,
    /// 已收到但还没发 CHANNEL_WINDOW_ADJUST 的字节数。
    term_adjust_pending: u32 = 0,
    sftp_local: u32 = std.math.maxInt(u32),
    sftp_remote: u32 = 0,
    sftp_window: u32 = 0,
    sftp_adjust_pending: u32 = 0,
    sftp_open: bool = false,
    /// 子系统打不开或中途关闭：后续文件操作直接失败，不再反复开通道。
    sftp_failed: bool = false,

    /// 终端输出与输入使用的本地连接端（POSIX socketpair / Windows 管道）；
    /// 另一端（session 端）交给会话泵和前端。
    out_handle: pty.Handle = pty.invalid_handle,
    /// owner 线程一次批次里的终端输出；攒到一次 write 再交给 pump。
    term_out: std.ArrayList(u8) = .empty,
    in_handle: pty.Handle = pty.invalid_handle,
    reader: platform.PipeReader = .{},
    waker: platform.Waker = .{},
    closed: bool = false,

    // SFTP 字节流
    sftp_in: std.ArrayList(u8) = .empty,
    sftp_in_start: usize = 0,
    cmd_writer: wire.Writer,
    sftp_next_id: u32 = 1,
    /// 协商后的 SFTP 读写块大小；没有 limits@openssh.com 时用保守默认值。
    sftp_read_chunk: usize = sftp_chunk_size,
    sftp_write_chunk: usize = sftp_chunk_size,
    /// 服务端声明支持 posix-rename@openssh.com 时才使用原子替换式改名。
    sftp_posix_rename: bool = false,
    /// 远程 shell 写下的 pid 文件；用于通过 SFTP 读 /proc/<pid>/cwd。
    pid_file: ?[]u8 = null,
    /// 从 pid_file 读出的 pid；会话期间 shell 进程不变，不必每秒重读。
    remote_pid: ?u32 = null,
    cwd_mutex: Io.Mutex = .init,
    cwd_buf: [std.fs.max_path_bytes]u8 = undefined,
    cwd_len: usize = 0,
    last_cwd_check: i96 = 0,
    keepalive_interval: u32 = 0,
    keepalive_count_max: u32 = 3,
    keepalive_pending: u32 = 0,
    last_keepalive: i96 = 0,

    /// ProxyJump：跳板机连接与它的转发线程。
    jump: ?*Conn = null,
    jump_thread: ?std.Thread = null,

    /// 所有出站包复用同一个 writer，避免每包构造 ArrayList。
    send_writer: wire.Writer,
    // owner 线程命令队列
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    commands: std.ArrayList(*Command) = .empty,
    /// commands[0..commands_head] 是已经取走/完成的旧项，避免每次 orderedRemove(0)。
    commands_head: usize = 0,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),

    pub fn connect(alloc: std.mem.Allocator, io: Io, host: []const u8, port: u16, timeout_ms: u32) OpenError!Conn {
        const t = transport.Transport.connect(io, alloc, host, port, timeout_ms) catch return error.ConnectFailed;
        return initWithTransport(alloc, io, host, t);
    }

    /// 通过 ProxyJump 桥接的 fd 建立连接。
    pub fn connectVia(alloc: std.mem.Allocator, io: Io, host: []const u8, t: transport.Transport) OpenError!Conn {
        return initWithTransport(alloc, io, host, t);
    }

    fn initWithTransport(alloc: std.mem.Allocator, io: Io, host: []const u8, t: transport.Transport) OpenError!Conn {
        var self = Conn{ .alloc = alloc, .io = io, .t = t, .send_writer = wire.Writer.init(alloc), .cmd_writer = wire.Writer.init(alloc) };
        errdefer self.deinit();
        self.v_c = try std.fmt.allocPrint(alloc, "SSH-2.0-{s}", .{version});
        self.host_name = try alloc.dupe(u8, host);
        const banner = try std.fmt.allocPrint(alloc, "SSH-2.0-{s}\r\n", .{version});
        defer alloc.free(banner);
        self.v_s = self.t.handshakeStrings(alloc, banner) catch return error.BadIdentification;
        return self;
    }

    pub fn deinit(self: *Conn) void {
        if (self.jump) |j| {
            j.stop();
            if (self.jump_thread) |t| t.join();
            const a = j.alloc;
            j.deinit();
            a.destroy(j);
            self.jump = null;
            self.jump_thread = null;
        }
        if (is_windows) self.reader.close(self.io);
        self.commands.deinit(self.alloc);
        self.send_writer.deinit();
        self.cmd_writer.deinit();
        self.sftp_in.deinit(self.alloc);
        self.term_out.deinit(self.alloc);
        if (self.pid_file) |p| self.alloc.free(p);
        self.t.deinit();
        if (pty.isValid(self.out_handle)) pty.closeHandle(self.out_handle);
        self.out_handle = pty.invalid_handle;
        self.in_handle = pty.invalid_handle;
        self.waker.close();
        if (self.v_c.len > 0) self.alloc.free(self.v_c);
        if (self.v_s.len > 0) self.alloc.free(self.v_s);
        if (self.host_key.len > 0) self.alloc.free(self.host_key);
        if (self.host_ca.len > 0) self.alloc.free(self.host_ca);
        if (self.host_name.len > 0) self.alloc.free(self.host_name);
        if (self.cert_host_name) |n| self.alloc.free(n);
        self.cert_host_name = null;
    }

    fn packet(self: *Conn, typ: u8, body: []const u8) !void {
        self.send_writer.clearRetainingCapacity();
        try self.send_writer.byte(typ);
        try self.send_writer.raw(body);
        try self.t.writePacket(self.send_writer.items());
    }

    fn readPacket(self: *Conn, payload: *std.ArrayList(u8)) !u8 {
        try self.t.readPacket(payload, self.alloc);
        if (payload.items.len == 0) return error.ProtocolError;
        return payload.items[0];
    }

    /// 完整的密钥交换。返回服务器主机密钥；调用方负责核对 known_hosts。
    pub fn kex(self: *Conn) !void {
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(self.alloc);

        const i_c = try self.sendKexInit();
        defer self.alloc.free(i_c);

        while (true) {
            const typ = try self.readPacket(&payload);
            if (typ == Msg.KEXINIT) break;
            if (typ == Msg.DISCONNECT) return error.KexFailed;
        }
        try self.finishKex(payload.items, i_c);
    }

    /// 服务器在会话中发起重协商（例如达到 RekeyLimit 后）。
    fn rekey(self: *Conn, server_payload: []const u8) !void {
        const i_c = try self.sendKexInit();
        defer self.alloc.free(i_c);
        try self.finishKex(server_payload, i_c);
    }

    fn sendKexInit(self: *Conn) ![]u8 {
        var cookie: [16]u8 = undefined;
        self.io.random(&cookie);
        var w = wire.Writer.init(self.alloc);
        defer w.deinit();
        try w.raw(&cookie);
        try w.nameList(&kex_algs);
        try w.nameList(&hostkey_algs);
        try w.nameList(&cipher_algs);
        try w.nameList(&cipher_algs);
        try w.nameList(&mac_algs);
        try w.nameList(&mac_algs);
        try w.nameList(&comp_algs);
        try w.nameList(&comp_algs);
        try w.nameList(&.{});
        try w.nameList(&.{});
        try w.boolean(false);
        try w.u32be(0);
        try self.packet(Msg.KEXINIT, w.items());

        // 交换哈希里的 I_C 是完整负载，包含消息类型字节。
        var full = wire.Writer.init(self.alloc);
        defer full.deinit();
        try full.byte(Msg.KEXINIT);
        try full.raw(w.items());
        return full.list.toOwnedSlice(self.alloc);
    }

    fn finishKex(self: *Conn, server_payload: []const u8, i_c: []const u8) !void {
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(self.alloc);

        const i_s = server_payload;
        var c = wire.Cursor.init(server_payload[1..]);
        _ = try c.fixed(16); // cookie
        const server_kex = try c.string();
        const server_hostkey = try c.string();
        const server_cipher_c2s = try c.string();
        const server_cipher_s2c = try c.string();
        _ = try c.string(); // mac c2s
        _ = try c.string(); // mac s2c
        const server_comp_c2s = try c.string();
        const server_comp_s2c = try c.string();
        _ = try c.string();
        _ = try c.string();
        _ = try c.boolean();
        _ = try c.u32be();

        _ = containsName(server_kex, "curve25519-sha256") orelse return error.KexAlgorithmMismatch;
        self.host_key_algo = firstCommon(&hostkey_algs, server_hostkey) orelse return error.KexAlgorithmMismatch;
        _ = firstCommon(&cipher_algs, server_cipher_c2s) orelse return error.KexAlgorithmMismatch;
        _ = firstCommon(&cipher_algs, server_cipher_s2c) orelse return error.KexAlgorithmMismatch;
        _ = firstCommon(&comp_algs, server_comp_c2s) orelse return error.KexAlgorithmMismatch;
        _ = firstCommon(&comp_algs, server_comp_s2c) orelse return error.KexAlgorithmMismatch;

        // ECDH
        const kp = X25519.KeyPair.generate(self.io);
        var init_body = wire.Writer.init(self.alloc);
        defer init_body.deinit();
        try init_body.string(&kp.public_key);
        try self.packet(Msg.ECDH_INIT, init_body.items());

        const reply_type = try self.readPacket(&payload);
        if (reply_type != Msg.ECDH_REPLY) return error.KexFailed;
        var rc = wire.Cursor.init(payload.items[1..]);
        const k_s = try rc.string();
        const q_s = try rc.string();
        const sig = try rc.string();
        if (q_s.len != 32) return error.KexFailed;

        const shared = X25519.scalarmult(kp.secret_key, q_s[0..32].*) catch return error.KexFailed;
        var all_zero = true;
        for (shared) |b| {
            if (b != 0) all_zero = false;
        }
        if (all_zero) return error.KexFailed;

        // H = HASH(V_C | V_S | I_C | I_S | K_S | Q_C | Q_S | K)
        var hw = wire.Writer.init(self.alloc);
        defer hw.deinit();
        try hw.string(self.v_c);
        try hw.string(self.v_s);
        try hw.string(i_c);
        try hw.string(i_s);
        try hw.string(k_s);
        try hw.string(&kp.public_key);
        try hw.string(q_s);
        try hw.mpint(&shared);
        var h: [32]u8 = undefined;
        Sha256.hash(hw.items(), &h, .{});

        // 重协商必须使用同一把主机密钥；否则说明连接被劫持。
        if (self.host_key.len > 0) {
            if (!std.mem.eql(u8, self.host_key, k_s)) return error.HostKeyMismatch;
        }

        if (isCertAlgo(self.host_key_algo)) {
            var cert = keys.parseCert(self.alloc, k_s) catch return error.KexFailed;
            defer cert.deinit();
            // 服务器用证书内嵌的私钥签名，证书本身再由 CA 签名。
            try keys.verifySignature(self.alloc, cert.key_blob, sig, &h);
            const now: u64 = @intCast(@divTrunc(Io.Clock.real.now(self.io).nanoseconds, std.time.ns_per_s));
            try keys.verifyCert(self.alloc, cert, now, self.cert_host_name orelse self.host_name, true);
            if (self.host_ca.len == 0) self.host_ca = try self.alloc.dupe(u8, cert.ca_blob);
            if (self.host_key.len == 0) self.host_key = try self.alloc.dupe(u8, k_s);
        } else {
            try keys.verifySignature(self.alloc, k_s, sig, &h);
            if (self.host_key.len == 0) self.host_key = try self.alloc.dupe(u8, k_s);
        }
        if (!self.have_session) {
            self.session_id = h;
            self.have_session = true;
        }

        // 派生方向密钥。chacha 需要 64 字节、无 IV、无 MAC。
        const c2s = try deriveKey(self.alloc, &shared, &h, &self.session_id, 'C', 64);
        defer self.alloc.free(c2s);
        const s2c = try deriveKey(self.alloc, &shared, &h, &self.session_id, 'D', 64);
        defer self.alloc.free(s2c);

        try self.packet(Msg.NEWKEYS, &.{});
        const nk = try self.readPacket(&payload);
        if (nk != Msg.NEWKEYS) return error.KexFailed;

        // strict KEX 会把包序号清零；普通 KEX 则继续沿用（包括首次加密前
        // 那些明文包的序号）。
        var send_seq: u32 = 0;
        var recv_seq: u32 = 0;
        if (containsName(server_kex, "kex-strict-s-v00@openssh.com") == null) {
            if (self.t.chacha) |old| {
                send_seq = old.send_seq;
                recv_seq = old.recv_seq;
            } else {
                send_seq = self.t.plain_send_seq;
                recv_seq = self.t.plain_recv_seq;
            }
        }

        self.t.chacha = .{
            .send_main = c2s[0..32].*,
            .send_header = c2s[32..64].*,
            .recv_main = s2c[0..32].*,
            .recv_header = s2c[32..64].*,
            .send_seq = send_seq,
            .recv_seq = recv_seq,
        };
    }

    /// 认证前先请求 ssh-userauth 服务。
    pub fn service(self: *Conn) !void {
        var body = wire.Writer.init(self.alloc);
        defer body.deinit();
        try body.string("ssh-userauth");
        try self.packet(Msg.SERVICE_REQUEST, body.items());

        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(self.alloc);
        while (true) {
            const typ = try self.readPacket(&payload);
            switch (typ) {
                Msg.SERVICE_ACCEPT => return,
                Msg.EXT_INFO, Msg.DEBUG, Msg.IGNORE => continue,
                Msg.DISCONNECT => return error.AuthFailed,
                else => return error.AuthFailed,
            }
        }
    }

    fn recordAuthFailure(self: *Conn, body: []const u8) void {
        var c = wire.Cursor.init(body);
        const methods = c.string() catch return;
        self.auth_methods_len = @min(methods.len, self.auth_methods.len);
        @memcpy(self.auth_methods[0..self.auth_methods_len], methods[0..self.auth_methods_len]);
        self.auth_partial = c.boolean() catch false;
    }

    pub fn authMethods(self: *const Conn) []const u8 {
        return self.auth_methods[0..self.auth_methods_len];
    }

    pub fn authPartial(self: *const Conn) bool {
        return self.auth_partial;
    }

    /// 发送 method=none 的请求，拿到服务器要求的认证方法列表。
    /// 返回 true 表示服务器直接接受了 none（例如无密码账户）。
    pub fn beginAuth(self: *Conn, user: []const u8) !bool {
        var w = wire.Writer.init(self.alloc);
        defer w.deinit();
        try w.string(user);
        try w.string("ssh-connection");
        try w.string("none");
        try self.packet(Msg.USERAUTH_REQUEST, w.items());

        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(self.alloc);
        while (true) {
            const typ = try self.readPacket(&payload);
            switch (typ) {
                Msg.USERAUTH_SUCCESS => return true,
                Msg.USERAUTH_FAILURE => {
                    self.recordAuthFailure(payload.items[1..]);
                    return false;
                },
                Msg.USERAUTH_BANNER, Msg.EXT_INFO, Msg.DEBUG, Msg.IGNORE => continue,
                Msg.DISCONNECT => return error.AuthFailed,
                else => return error.AuthFailed,
            }
        }
    }

    pub fn kbdNeedsPrompt(self: *const Conn) bool {
        return self.kbd_needs_prompt;
    }

    fn userauthRequest(self: *Conn, body: []const u8) !void {
        try self.packet(Msg.USERAUTH_REQUEST, body);
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(self.alloc);
        while (true) {
            const typ = try self.readPacket(&payload);
            switch (typ) {
                Msg.USERAUTH_SUCCESS => return,
                Msg.USERAUTH_FAILURE => {
                    self.recordAuthFailure(payload.items[1..]);
                    return error.AuthRejected;
                },
                Msg.USERAUTH_BANNER, Msg.EXT_INFO, Msg.DEBUG, Msg.IGNORE => continue,
                Msg.DISCONNECT => return error.AuthFailed,
                else => return error.AuthFailed,
            }
        }
    }

    /// 密码认证（服务端可能把它包在 keyboard-interactive 里，由调用方决定是否用
    /// 同一密码回应）。
    pub const NewPasswordAsk = *const fn (ctx: *anyopaque, prompt: []const u8) ?[]const u8;

    pub fn authPassword(
        self: *Conn,
        user: []const u8,
        password: []const u8,
        ask_ctx: *anyopaque,
        ask_new: ?NewPasswordAsk,
    ) !void {
        var w = wire.Writer.init(self.alloc);
        defer w.deinit();
        try w.string(user);
        try w.string("ssh-connection");
        try w.string("password");
        try w.boolean(false);
        try w.string(password);
        try self.packet(Msg.USERAUTH_REQUEST, w.items());

        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(self.alloc);
        while (true) {
            const typ = try self.readPacket(&payload);
            switch (typ) {
                Msg.USERAUTH_SUCCESS => return,
                Msg.USERAUTH_FAILURE => {
                    self.recordAuthFailure(payload.items[1..]);
                    return error.AuthRejected;
                },
                Msg.USERAUTH_BANNER, Msg.EXT_INFO, Msg.DEBUG, Msg.IGNORE => continue,
                Msg.USERAUTH_PK_OK => {
                    // 密码上下文里的 60 是 PASSWD_CHANGEREQ。
                    var rc = wire.Cursor.init(payload.items[1..]);
                    const prompt = rc.string() catch "Password expired";
                    _ = rc.string() catch {};
                    const new_password = if (ask_new) |f|
                        f(ask_ctx, prompt) orelse return error.PasswordChangeRequired
                    else
                        return error.PasswordChangeRequired;

                    w.clearRetainingCapacity();
                    try w.string(user);
                    try w.string("ssh-connection");
                    try w.string("password");
                    try w.boolean(true);
                    try w.string(password);
                    try w.string(new_password);
                    try self.packet(Msg.USERAUTH_REQUEST, w.items());
                },
                Msg.DISCONNECT => return error.AuthFailed,
                else => return error.AuthFailed,
            }
        }
    }

    const SelfSignCtx = struct {
        key: keys.PrivateKey,
        alloc: std.mem.Allocator,
        io: Io,
        fn sign(ctx: *anyopaque, data: []const u8, algo: []const u8) anyerror![]u8 {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            return keys.signBlob(c.alloc, c.key, algo, data, c.io);
        }
    };

    /// 公钥认证：先探测，服务端同意后再签名。
    pub fn authPublicKey(self: *Conn, user: []const u8, key: keys.PrivateKey) !void {
        const sig_algo = switch (key.kind) {
            .ed25519 => "ssh-ed25519",
            .rsa => "rsa-sha2-256",
            .ecdsa_p256 => "ecdsa-sha2-nistp256",
        };
        var ctx = SelfSignCtx{ .key = key, .alloc = self.alloc, .io = self.io };
        try self.authPublicKeyBlob(user, key.blob, sig_algo, sig_algo, &ctx, SelfSignCtx.sign);
    }

    pub const SignFn = *const fn (ctx: *anyopaque, data: []const u8, sig_algo: []const u8) anyerror![]u8;

    /// 公钥认证的通用形式：blob 是公钥，sign 负责生成签名 blob。
    pub fn authPublicKeyBlob(
        self: *Conn,
        user: []const u8,
        blob: []const u8,
        req_algo: []const u8,
        sig_algo: []const u8,
        sign_ctx: *anyopaque,
        sign: SignFn,
    ) !void {
        var probe = wire.Writer.init(self.alloc);
        defer probe.deinit();
        try probe.string(user);
        try probe.string("ssh-connection");
        try probe.string("publickey");
        try probe.boolean(false);
        try probe.string(req_algo);
        try probe.string(blob);
        try self.packet(Msg.USERAUTH_REQUEST, probe.items());

        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(self.alloc);
        while (true) {
            const typ = try self.readPacket(&payload);
            switch (typ) {
                Msg.USERAUTH_FAILURE => {
                    self.recordAuthFailure(payload.items[1..]);
                    return error.AuthRejected;
                },
                Msg.USERAUTH_PK_OK => break,
                Msg.USERAUTH_BANNER, Msg.EXT_INFO, Msg.DEBUG, Msg.IGNORE => continue,
                else => return error.AuthFailed,
            }
        }

        // 请求本身从消息类型字节开始；签名覆盖 session_id | 请求。
        var request = wire.Writer.init(self.alloc);
        defer request.deinit();
        try request.byte(Msg.USERAUTH_REQUEST);
        try request.string(user);
        try request.string("ssh-connection");
        try request.string("publickey");
        try request.boolean(true);
        try request.string(req_algo);
        try request.string(blob);

        var signed = wire.Writer.init(self.alloc);
        defer signed.deinit();
        try signed.string(&self.session_id);
        try signed.raw(request.items());

        const signature = try sign(sign_ctx, signed.items(), sig_algo);
        defer self.alloc.free(signature);

        var req = wire.Writer.init(self.alloc);
        defer req.deinit();
        // userauthRequest 会补消息类型字节，这里只放类型之后的字段。
        try req.raw(request.items()[1..]);
        try req.string(signature);
        try self.userauthRequest(req.items());
    }

    /// 用户名下的 OpenSSH 用户证书：请求里用证书类型和证书 blob，签名用底层密钥。
    pub fn authPublicKeyCert(self: *Conn, user: []const u8, key: keys.PrivateKey, cert_blob: []const u8) !void {
        const sig_algo = switch (key.kind) {
            .ed25519 => "ssh-ed25519",
            .rsa => "rsa-sha2-256",
            .ecdsa_p256 => "ecdsa-sha2-nistp256",
        };
        var c = wire.Cursor.init(cert_blob);
        const cert_type = c.string() catch return error.InvalidKey;
        var sctx = SelfSignCtx{ .key = key, .alloc = self.alloc, .io = self.io };
        try self.authPublicKeyBlob(user, cert_blob, cert_type, sig_algo, &sctx, SelfSignCtx.sign);
    }

    /// keyboard-interactive：每一轮都用同一个密码回答。
    pub const KeyboardAsk = *const fn (
        ctx: *anyopaque,
        index: u32,
        name: []const u8,
        instruction: []const u8,
        prompt: []const u8,
        echo: bool,
    ) ?[]const u8;

    /// 键盘交互认证。initial 用于第一个“密码”提示；其它提示交给 ask 由用户输入
    /// （OTP/二次验证）。ask 为空时所有提示都用 initial。
    pub fn authKeyboard(
        self: *Conn,
        user: []const u8,
        initial: ?[]const u8,
        ask_ctx: *anyopaque,
        ask: ?KeyboardAsk,
    ) !void {
        var w = wire.Writer.init(self.alloc);
        defer w.deinit();
        try w.string(user);
        try w.string("ssh-connection");
        try w.string("keyboard-interactive");
        try w.string("");
        try w.string("");
        try self.packet(Msg.USERAUTH_REQUEST, w.items());

        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(self.alloc);
        var prompt_index: u32 = 0;
        while (true) {
            const typ = try self.readPacket(&payload);
            switch (typ) {
                Msg.USERAUTH_SUCCESS => return,
                Msg.USERAUTH_FAILURE => {
                    self.recordAuthFailure(payload.items[1..]);
                    return error.AuthRejected;
                },
                Msg.USERAUTH_BANNER, Msg.EXT_INFO, Msg.DEBUG, Msg.IGNORE => continue,
                Msg.USERAUTH_INFO_REQUEST => {
                    var rc = wire.Cursor.init(payload.items[1..]);
                    const name = try rc.string();
                    const instruction = try rc.string();
                    _ = try rc.string(); // language
                    const count = try rc.u32be();
                    var resp = wire.Writer.init(self.alloc);
                    defer resp.deinit();
                    try resp.u32be(count);
                    var i: u32 = 0;
                    while (i < count) : (i += 1) {
                        const prompt = try rc.string();
                        const echo = try rc.boolean();
                        const answer = blk: {
                            if (prompt_index == 0 and initial != null and isSecretPrompt(prompt))
                                break :blk initial.?;
                            if (ask) |f| break :blk f(ask_ctx, prompt_index, name, instruction, prompt, echo) orelse
                                return error.AuthRejected;
                            // 非交互场景（HTTP 测试）遇到 OTP 等额外提示：不能再拿
                            // 密码硬试，交给真正的连接流程弹窗。
                            self.kbd_needs_prompt = true;
                            return error.AuthRejected;
                        };
                        try resp.string(answer);
                        prompt_index += 1;
                    }
                    try self.packet(Msg.USERAUTH_INFO_RESPONSE, resp.items());
                },
                else => return error.AuthFailed,
            }
        }
    }

    /// 带 PTY 的 exec：用于注入 shell 包装命令（记录 pid 以便跟踪 cwd）。
    pub fn openTerminalExec(self: *Conn, term: []const u8, cols: u16, rows: u16, command: []const u8) !void {
        try self.openChannel(&self.term_local, &self.term_remote, &self.term_window);
        try self.requestPty(term, cols, rows);

        var w = wire.Writer.init(self.alloc);
        defer w.deinit();
        try w.u32be(self.term_remote);
        try w.string("exec");
        try w.boolean(true);
        try w.string(command);
        try self.packet(Msg.CHANNEL_REQUEST, w.items());
        try self.expectChannelSuccess();
    }

    fn requestPty(self: *Conn, term: []const u8, cols: u16, rows: u16) !void {
        var w = wire.Writer.init(self.alloc);
        defer w.deinit();
        try w.u32be(self.term_remote);
        try w.string("pty-req");
        try w.boolean(true);
        try w.string(term);
        try w.u32be(cols);
        try w.u32be(rows);
        try w.u32be(0);
        try w.u32be(0);
        try w.string("");
        try self.packet(Msg.CHANNEL_REQUEST, w.items());
        try self.expectChannelSuccess();
    }

    /// 打开 direct-tcpip 通道（ProxyJump 用），通道字节流即到目标的 TCP 连接。
    pub fn openDirectTcpip(self: *Conn, host: []const u8, port: u16) !u32 {
        const sender = self.local_id;
        self.local_id += 1;
        self.term_local = sender;

        var w = wire.Writer.init(self.alloc);
        defer w.deinit();
        try w.string("direct-tcpip");
        try w.u32be(sender);
        try w.u32be(window_size);
        try w.u32be(max_packet);
        try w.string(host);
        try w.u32be(port);
        try w.string("127.0.0.1");
        try w.u32be(0);
        try self.packet(Msg.CHANNEL_OPEN, w.items());

        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(self.alloc);
        while (true) {
            const typ = try self.readPacket(&payload);
            switch (typ) {
                Msg.CHANNEL_OPEN_CONFIRMATION => {
                    var c = wire.Cursor.init(payload.items[1..]);
                    const recipient = try c.u32be();
                    if (recipient != sender) return error.ProtocolError;
                    self.term_remote = try c.u32be();
                    self.term_window = try c.u32be();
                    _ = try c.u32be();
                    return sender;
                },
                Msg.CHANNEL_OPEN_FAILURE => return error.ChannelFailed,
                Msg.GLOBAL_REQUEST => try self.replyGlobalFailure(payload.items[1..]),
                Msg.CHANNEL_WINDOW_ADJUST => try self.applyWindowAdjust(payload.items[1..]),
                Msg.IGNORE, Msg.DEBUG, Msg.EXT_INFO => continue,
                else => return error.ProtocolError,
            }
        }
    }

    /// 执行一条命令（不分配 PTY），用于连通性测试与一次性任务。
    pub fn openExec(self: *Conn, command: []const u8) !void {
        try self.openChannel(&self.term_local, &self.term_remote, &self.term_window);
        var w = wire.Writer.init(self.alloc);
        defer w.deinit();
        try w.u32be(self.term_remote);
        try w.string("exec");
        try w.boolean(true);
        try w.string(command);
        try self.packet(Msg.CHANNEL_REQUEST, w.items());
        try self.expectChannelSuccess();
    }

    fn openChannel(self: *Conn, out_local: *u32, out_remote: *u32, out_window: *u32) !void {
        const sender = self.local_id;
        self.local_id += 1;
        out_local.* = sender;
        var w = wire.Writer.init(self.alloc);
        defer w.deinit();
        try w.string("session");
        try w.u32be(sender);
        try w.u32be(window_size);
        try w.u32be(max_packet);
        try self.packet(Msg.CHANNEL_OPEN, w.items());

        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(self.alloc);
        while (true) {
            const typ = try self.readPacket(&payload);
            switch (typ) {
                Msg.CHANNEL_OPEN_CONFIRMATION => {
                    var c = wire.Cursor.init(payload.items[1..]);
                    const recipient = try c.u32be();
                    if (recipient != sender) return error.ProtocolError;
                    out_remote.* = try c.u32be();
                    out_window.* = try c.u32be();
                    _ = try c.u32be();
                    return;
                },
                Msg.CHANNEL_OPEN_FAILURE => return error.ChannelFailed,
                Msg.GLOBAL_REQUEST => try self.replyGlobalFailure(payload.items[1..]),
                Msg.CHANNEL_WINDOW_ADJUST => try self.applyWindowAdjust(payload.items[1..]),
                Msg.IGNORE, Msg.DEBUG, Msg.EXT_INFO => continue,
                else => return error.ProtocolError,
            }
        }
    }

    fn expectChannelSuccess(self: *Conn) !void {
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(self.alloc);
        while (true) {
            const typ = try self.readPacket(&payload);
            switch (typ) {
                Msg.CHANNEL_SUCCESS => return,
                Msg.CHANNEL_FAILURE => return error.ChannelFailed,
                Msg.GLOBAL_REQUEST => try self.replyGlobalFailure(payload.items[1..]),
                Msg.CHANNEL_WINDOW_ADJUST => try self.applyWindowAdjust(payload.items[1..]),
                Msg.IGNORE, Msg.DEBUG, Msg.EXT_INFO => continue,
                else => return error.ProtocolError,
            }
        }
    }

    fn applyWindowAdjust(self: *Conn, body: []const u8) !void {
        var c = wire.Cursor.init(body);
        const channel = try c.u32be();
        const n = try c.u32be();
        // 远端可以重复发送 WINDOW_ADJUST；用饱和加法避免恶意/异常数值把
        // ReleaseSafe 的溢出检查变成进程崩溃。
        if (channel == self.term_local) self.term_window +|= n;
        if (channel == self.sftp_local) self.sftp_window +|= n;
    }

    fn replyGlobalFailure(self: *Conn, body: []const u8) !void {
        var c = wire.Cursor.init(body);
        _ = try c.string();
        const want_reply = try c.boolean();
        if (!want_reply) return;
        _ = c.rest();
        try self.packet(Msg.REQUEST_FAILURE, &.{});
    }

    /// 打开 SFTP 子系统。第一次文件操作时调用。
    pub fn ensureSftp(self: *Conn) !void {
        if (self.sftp_failed) return error.ChannelFailed;
        if (self.sftp_open) return;
        try self.openChannel(&self.sftp_local, &self.sftp_remote, &self.sftp_window);
        var w = wire.Writer.init(self.alloc);
        defer w.deinit();
        try w.u32be(self.sftp_remote);
        try w.string("subsystem");
        try w.boolean(true);
        try w.string("sftp");
        try self.packet(Msg.CHANNEL_REQUEST, w.items());
        // 服务端没配 Subsystem 时会回 CHANNEL_FAILURE 或直接关通道，不能干等 SFTP 数据。
        self.expectChannelSuccess() catch |err| {
            self.sftp_failed = true;
            return err;
        };
        self.sftp_open = true;
        self.sftp_in.clearRetainingCapacity();
        self.sftp_in_start = 0;
        self.sftpInit() catch |err| {
            self.sftp_open = false;
            self.sftp_failed = true;
            return err;
        };
    }

    fn sftpInit(self: *Conn) !void {
        const w = self.commandWriter();
        try w.byte(sftp.FXP.INIT);
        try w.u32be(sftp.version);
        try self.sftpSend(w.items());
        const view = try self.sftpReadView();
        defer self.sftpConsume(view.consumed);
        const reply = view.payload;
        if (reply.len < 5 or reply[0] != sftp.FXP.VERSION) return error.ProtocolError;
        const v = std.mem.readInt(u32, reply[1..5], .big);
        if (v < sftp.version) return error.ProtocolError;
        self.sftp_read_chunk = sftp_chunk_size;
        self.sftp_write_chunk = sftp_chunk_size;
        self.sftp_posix_rename = false;
        // VERSION 之后是若干个 name/data 扩展对；兼容较旧的服务器，解析失败
        // 只忽略剩余扩展，不影响基本 SFTP v3 操作。
        var c = wire.Cursor.init(reply[5..]);
        while (c.remaining() > 0) {
            const ext_name = c.string() catch break;
            const ext_data = c.string() catch break;
            self.applySftpExtension(ext_name, ext_data);
        }
    }

    fn applySftpExtension(self: *Conn, name: []const u8, data: []const u8) void {
        if (std.mem.eql(u8, name, "posix-rename@openssh.com")) {
            self.sftp_posix_rename = true;
            return;
        }
        if (!std.mem.eql(u8, name, "limits@openssh.com") or data.len < 32) return;
        const max_packet_len = std.mem.readInt(u64, data[0..8], .big);
        const max_read_len = std.mem.readInt(u64, data[8..16], .big);
        const max_write_len = std.mem.readInt(u64, data[16..24], .big);
        self.sftp_read_chunk = negotiatedSftpChunk(max_read_len, max_packet_len);
        self.sftp_write_chunk = negotiatedSftpChunk(max_write_len, max_packet_len);
    }

    // ---- 通道数据 ----

    /// 发一个 CHANNEL_DATA 包。分两段接收是为了让 SFTP 的“4 字节长度前缀 +
    /// payload”不经过中间缓冲；第二段通常为空。
    fn sendChannelChunk(self: *Conn, channel: u32, first: []const u8, second: []const u8) !void {
        self.send_writer.clearRetainingCapacity();
        try self.send_writer.byte(Msg.CHANNEL_DATA);
        try self.send_writer.u32be(channel);
        try self.send_writer.u32be(@intCast(first.len + second.len));
        try self.send_writer.raw(first);
        try self.send_writer.raw(second);
        try self.t.writePacket(self.send_writer.items());
    }

    fn sendChannelData(self: *Conn, channel: u32, window: *u32, data: []const u8) anyerror!void {
        var off: usize = 0;
        while (off < data.len) {
            while (window.* == 0) {
                if (!self.running.load(.acquire) or self.closed) return error.ConnectionClosed;
                try self.pumpOnceFiltered(-1, false);
                self.flushOutput();
                if (!self.running.load(.acquire) or self.closed) return error.ConnectionClosed;
            }
            const n = @min(@min(@as(usize, window.*), @as(usize, max_packet)), data.len - off);
            try self.sendChannelChunk(channel, data[off..][0..n], &.{});
            window.* -= @intCast(n);
            off += n;
        }
    }

    pub fn writeInput(self: *Conn, data: []const u8) anyerror!void {
        try self.sendChannelData(self.term_remote, &self.term_window, data);
    }

    pub fn resize(self: *Conn, cols: u16, rows: u16) !void {
        const w = self.commandWriter();
        try w.u32be(self.term_remote);
        try w.string("window-change");
        try w.boolean(false);
        try w.u32be(cols);
        try w.u32be(rows);
        try w.u32be(0);
        try w.u32be(0);
        try self.packet(Msg.CHANNEL_REQUEST, w.items());
    }

    fn sendWindowAdjust(self: *Conn, channel: u32, n: u32) !void {
        self.send_writer.clearRetainingCapacity();
        try self.send_writer.byte(Msg.CHANNEL_WINDOW_ADJUST);
        try self.send_writer.u32be(channel);
        try self.send_writer.u32be(n);
        try self.t.writePacket(self.send_writer.items());
    }

    fn queueWindowAdjust(self: *Conn, channel: u32, n: u32) !void {
        if (channel == self.term_local) {
            self.term_adjust_pending +|= n;
            if (self.term_adjust_pending >= window_adjust_threshold) {
                const total = self.term_adjust_pending;
                self.term_adjust_pending = 0;
                try self.sendWindowAdjust(channel, total);
            }
        } else if (channel == self.sftp_local) {
            self.sftp_adjust_pending +|= n;
            if (self.sftp_adjust_pending >= window_adjust_threshold) {
                const total = self.sftp_adjust_pending;
                self.sftp_adjust_pending = 0;
                try self.sendWindowAdjust(channel, total);
            }
        }
    }

    fn writeOutput(self: *Conn, data: []const u8) void {
        if (!pty.isValid(self.out_handle)) return;
        self.term_out.appendSlice(self.alloc, data) catch return;
    }

    fn flushOutput(self: *Conn) void {
        if (self.term_out.items.len == 0) return;
        defer self.term_out.clearRetainingCapacity();
        if (!pty.isValid(self.out_handle)) return;
        pty.writeAll(self.out_handle, self.term_out.items) catch return;
    }

    fn remoteChannel(self: *const Conn, local: u32) ?u32 {
        if (local == self.term_local) return self.term_remote;
        if (local == self.sftp_local) return self.sftp_remote;
        return null;
    }

    /// 处理一个入站包。
    fn handlePacket(self: *Conn) !void {
        const pkt = try self.t.readPacketView();
        if (pkt.payload.len == 0) {
            self.t.consume(pkt.consumed);
            return error.ProtocolError;
        }
        const typ = pkt.payload[0];
        const body = pkt.payload[1..];

        if (typ == Msg.KEXINIT) {
            // rekey 会继续读包，先把这一包变成自己的缓冲。
            const copy = try self.alloc.dupe(u8, pkt.payload);
            defer self.alloc.free(copy);
            self.t.consume(pkt.consumed);
            return self.rekey(copy);
        }
        defer self.t.consume(pkt.consumed);

        switch (typ) {
            Msg.CHANNEL_DATA => {
                var c = wire.Cursor.init(body);
                const channel = try c.u32be();
                const data = try c.string();
                if (channel == self.term_local) {
                    self.writeOutput(data);
                    try self.queueWindowAdjust(channel, @intCast(data.len));
                } else if (channel == self.sftp_local) {
                    try self.sftp_in.appendSlice(self.alloc, data);
                    try self.queueWindowAdjust(channel, @intCast(data.len));
                }
            },
            Msg.CHANNEL_WINDOW_ADJUST => try self.applyWindowAdjust(body),
            Msg.CHANNEL_EOF => {
                var c = wire.Cursor.init(body);
                const channel = try c.u32be();
                if (channel == self.term_local) self.finishTerminal();
                if (channel == self.sftp_local) self.sftp_failed = true;
            },
            Msg.CHANNEL_CLOSE => {
                var c = wire.Cursor.init(body);
                const channel = try c.u32be();
                if (channel == self.term_local) self.finishTerminal();
                if (channel == self.sftp_local) self.sftp_failed = true;
                // 对端发来的 recipient channel 是它分配的本地 channel 号；
                // 回包必须填我们这边记录的远端 channel 号，不能原样回显。
                if (self.remoteChannel(channel)) |remote| {
                    var reply_buf: [4]u8 = undefined;
                    std.mem.writeInt(u32, &reply_buf, remote, .big);
                    try self.packet(Msg.CHANNEL_CLOSE, &reply_buf);
                }
            },
            Msg.CHANNEL_REQUEST => {
                var c = wire.Cursor.init(body);
                const channel = try c.u32be();
                _ = try c.string(); // request name
                const want_reply = try c.boolean();
                if (want_reply) {
                    if (self.remoteChannel(channel)) |remote| {
                        var w = wire.Writer.init(self.alloc);
                        defer w.deinit();
                        try w.u32be(remote);
                        try self.packet(Msg.CHANNEL_SUCCESS, w.items());
                    }
                }
            },
            Msg.GLOBAL_REQUEST => try self.replyGlobalFailure(body),
            Msg.REQUEST_SUCCESS, Msg.REQUEST_FAILURE => {
                self.keepalive_pending -|= 1;
            },
            Msg.IGNORE, Msg.DEBUG, Msg.EXT_INFO => {},
            Msg.DISCONNECT => return error.ProtocolError,
            else => try self.packet(Msg.UNIMPLEMENTED, &.{ 0, 0, 0, 0 }),
        }
    }

    fn finishTerminal(self: *Conn) void {
        if (self.closed) return;
        self.flushOutput();
        self.closed = true;
        self.in_handle = pty.invalid_handle;
        if (is_windows) self.reader.close(self.io);
        self.t.stopReader();
        if (pty.isValid(self.out_handle)) {
            pty.closeHandle(self.out_handle);
            self.out_handle = pty.invalid_handle;
        }
        self.wake();
    }

    fn wake(self: *Conn) void {
        self.waker.wake();
    }

    /// 读一次 socket 并处理；timeout_ms < 0 表示不限时。
    pub fn pumpOnce(self: *Conn, timeout_ms: i32) anyerror!void {
        return self.pumpOnceFiltered(timeout_ms, true);
    }

    /// 内部等待通道窗口/SFTP 响应时不要把本地输入也读出来：否则读到的输入
    /// 又调用 writeInput，窗口仍为 0 时会递归 pumpOnce，极端情况下栈溢出。
    fn pumpOnceFiltered(self: *Conn, timeout_ms: i32, allow_input: bool) anyerror!void {
        if (self.t.hasBuffered()) return self.handlePacket();
        if (is_windows) {
            var handles: [3]win.HANDLE = undefined;
            var count: win.DWORD = 0;
            var rx_index: ?win.DWORD = null;
            var in_index: ?win.DWORD = null;
            var wake_index: ?win.DWORD = null;
            if (self.waker.event) |ev| {
                wake_index = count;
                handles[count] = ev;
                count += 1;
            }
            if (self.t.rxEventHandle()) |ev| {
                rx_index = count;
                handles[count] = ev;
                count += 1;
            }
            if (allow_input) {
                if (self.reader.dataEvent()) |ev| {
                    in_index = count;
                    handles[count] = ev;
                    count += 1;
                }
            }
            // start() 之前还没有 rx 线程/本地输入/唤醒事件：直接阻塞读一个包。
            if (count == 0) return self.handlePacket();
            const wait_ms: win.DWORD = if (timeout_ms < 0) win.INFINITE else @intCast(timeout_ms);
            const rc = win.WaitForMultipleObjects(count, &handles, .FALSE, wait_ms);
            if (rc == win.WAIT_TIMEOUT) return;
            if (rc == win.WAIT_FAILED) return error.ProtocolError;
            const ready_index: win.DWORD = rc - win.WAIT_OBJECT_0;
            if (wake_index != null and ready_index == wake_index.?) {
                self.drainWake();
                return;
            }
            if (rx_index != null and ready_index == rx_index.?) {
                try self.handlePacket();
                return;
            }
            if (in_index != null and ready_index == in_index.?) {
                var buf: [max_packet]u8 = undefined;
                const len = self.reader.read(self.io, &buf) catch return;
                if (len == 0) {
                    self.finishTerminal();
                    return;
                }
                try self.writeInput(buf[0..len]);
                return;
            }
        } else {
            var fds = [_]posix.pollfd{
                .{ .fd = self.t.fd, .events = posix.POLL.IN, .revents = 0 },
                .{ .fd = if (allow_input) self.in_handle else -1, .events = posix.POLL.IN, .revents = 0 },
                .{ .fd = self.waker.fd, .events = posix.POLL.IN, .revents = 0 },
            };
            const n = posix.poll(&fds, timeout_ms) catch return error.ProtocolError;
            if (n == 0) return;
            if (fds[2].revents != 0) self.drainWake();

            if (fds[1].revents & (posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR | posix.POLL.NVAL) != 0) {
                var buf: [max_packet]u8 = undefined;
                var eof = fds[1].revents & (posix.POLL.HUP | posix.POLL.ERR | posix.POLL.NVAL) != 0;
                if (fds[1].revents & posix.POLL.IN != 0) {
                    const got: ?usize = posix.read(self.in_handle, &buf) catch |err| switch (err) {
                        error.WouldBlock => null,
                        else => blk: {
                            eof = true;
                            break :blk null;
                        },
                    };
                    if (got) |len| {
                        if (len == 0) eof = true else try self.writeInput(buf[0..len]);
                    }
                }
                if (eof) {
                    self.finishTerminal();
                    return;
                }
            }
            if (fds[0].revents & (posix.POLL.IN | posix.POLL.HUP | posix.POLL.ERR) != 0) {
                try self.handlePacket();
            }
        }
    }

    fn drainWake(self: *Conn) void {
        self.waker.drain();
    }

    /// 从 SFTP 字节流里取一个完整包（u32 长度 + 负载），返回 sftp_in 的视图。
    const SftpView = struct { payload: []const u8, consumed: usize };
    const PendingId = struct { id: u32 };
    const PendingRead = struct { id: u32, offset: u64, len: u32 };
    const PendingEntry = struct { id: u32, index: usize };

    /// 按 SSH 通道窗口和当前协商块大小推导 SFTP 同时挂起请求数，
    /// 不再用固定的小窗口限制高延迟链路吞吐。
    fn sftpPipelineDepth(chunk: usize) usize {
        if (chunk == 0) return 1;
        return @max(1, @as(usize, window_size) / chunk);
    }

    fn pendingIndex(comptime T: type, items: []const T, id: u32) ?usize {
        for (items, 0..) |item, i| {
            if (item.id == id) return i;
        }
        return null;
    }

    fn removeAt(comptime T: type, items: []T, pos: usize) void {
        var i = pos;
        while (i + 1 < items.len) : (i += 1) items[i] = items[i + 1];
    }

    fn sftpConsume(self: *Conn, n: usize) void {
        self.sftp_in_start += n;
        if (self.sftp_in_start == self.sftp_in.items.len) {
            self.sftp_in.clearRetainingCapacity();
            self.sftp_in_start = 0;
        } else if (self.sftp_in_start >= 64 * 1024 and self.sftp_in_start * 2 >= self.sftp_in.items.len) {
            const rest = self.sftp_in.items.len - self.sftp_in_start;
            std.mem.copyForwards(u8, self.sftp_in.items[0..rest], self.sftp_in.items[self.sftp_in_start..]);
            self.sftp_in.items.len = rest;
            self.sftp_in_start = 0;
        }
    }

    fn sftpReadView(self: *Conn) !SftpView {
        // 帧读取失败（断链、畸形长度等）后流已经不可继续解析，整个通道失效。
        errdefer self.sftp_failed = true;
        while (true) {
            const pending = self.sftp_in.items[self.sftp_in_start..];
            if (pending.len >= 4) {
                const len = std.mem.readInt(u32, pending[0..4], .big);
                if (len > 256 * 1024) return error.PacketTooLarge;
                if (pending.len >= 4 + len) {
                    return .{ .payload = pending[4..][0..len], .consumed = 4 + len };
                }
            }
            if (self.sftp_failed) return error.ChannelFailed;
            if (!self.running.load(.acquire) or self.closed) return error.ConnectionClosed;
            try self.pumpOnceFiltered(200, false);
            self.flushOutput();
        }
    }

    fn sftpProtocolError(self: *Conn) anyerror {
        self.sftp_failed = true;
        return error.ProtocolError;
    }

    /// 复用同一块命令缓冲，构建下一个 SFTP 请求前清空。
    fn commandWriter(self: *Conn) *wire.Writer {
        self.cmd_writer.clearRetainingCapacity();
        return &self.cmd_writer;
    }

    /// 发送一个完整 SFTP 帧（4 字节长度 + 多个 payload 段），直接流式拼出
    /// SSH CHANNEL_DATA；WRITE 的大块数据保持在原缓冲区里，不再先复制进
    /// 命令缓冲。
    fn sftpSendParts(self: *Conn, parts: []const []const u8) !void {
        var payload_len: usize = 0;
        for (parts) |part| payload_len += part.len;
        var len_buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &len_buf, @intCast(payload_len), .big);
        const total = 4 + payload_len;
        var sent: usize = 0;
        var seg_index: usize = 0;
        var seg_off: usize = 0;
        while (sent < total) {
            while (self.sftp_window == 0) {
                if (!self.running.load(.acquire) or self.closed) return error.ConnectionClosed;
                try self.pumpOnceFiltered(200, false);
                if (!self.running.load(.acquire) or self.closed) return error.ConnectionClosed;
                self.flushOutput();
            }
            const n = @min(@min(@as(usize, self.sftp_window), @as(usize, max_packet)), total - sent);
            self.send_writer.clearRetainingCapacity();
            try self.send_writer.byte(Msg.CHANNEL_DATA);
            try self.send_writer.u32be(self.sftp_remote);
            try self.send_writer.u32be(@intCast(n));
            var need = n;
            while (need > 0) {
                const seg = if (seg_index == 0) len_buf[0..] else parts[seg_index - 1];
                if (seg_off == seg.len) {
                    seg_index += 1;
                    seg_off = 0;
                    continue;
                }
                const take = @min(need, seg.len - seg_off);
                try self.send_writer.raw(seg[seg_off..][0..take]);
                seg_off += take;
                need -= take;
            }
            try self.t.writePacket(self.send_writer.items());
            self.sftp_window -= @intCast(n);
            sent += n;
        }
    }

    fn sftpSend(self: *Conn, payload: []const u8) !void {
        return self.sftpSendParts(&.{payload});
    }

    // ---- SFTP 操作 ----

    pub fn sftpRealpath(self: *Conn, path: []const u8) ![]u8 {
        try self.ensureSftp();
        const id = self.nextSftpId();
        const w = self.commandWriter();
        try w.byte(sftp.FXP.REALPATH);
        try w.u32be(id);
        try w.string(path);
        try self.sftpSend(w.items());
        const view = try self.sftpReadView();
        defer self.sftpConsume(view.consumed);
        const r = view.payload;
        if (r.len == 0) return error.ProtocolError;
        if (r[0] != sftp.FXP.NAME) return sftpError(r);
        var c = wire.Cursor.init(r[1..]);
        _ = try c.u32be();
        const count = try c.u32be();
        if (count == 0) return error.ProtocolError;
        return self.alloc.dupe(u8, try c.string());
    }

    /// 批量解析目录里的符号链接目标类型：把 STAT 请求按通道窗口流水线发出去，
    /// 避免每个符号链接各走一次 submit/SFTP 往返。解析失败的条目保持原样。
    pub fn resolveSymlinks(self: *Conn, path: []const u8, entries: []sftp.Name) !void {
        var symlink_count: usize = 0;
        for (entries) |entry| {
            if ((entry.attrs.perms & 0o170000) == 0o120000) symlink_count += 1;
        }
        if (symlink_count == 0) return;
        const depth = sftpPipelineDepth(self.sftp_read_chunk);
        const pending_items = try self.alloc.alloc(PendingEntry, depth);
        defer self.alloc.free(pending_items);
        var pending: usize = 0;
        var scan: usize = 0;
        const w = self.commandWriter();
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        while (true) {
            while (pending < depth and scan < entries.len) : (scan += 1) {
                const entry = entries[scan];
                if ((entry.attrs.perms & 0o170000) != 0o120000) continue;
                const full = if (std.mem.endsWith(u8, path, "/"))
                    std.fmt.bufPrint(&path_buf, "{s}{s}", .{ path, entry.filename }) catch continue
                else if (path.len == 0)
                    std.fmt.bufPrint(&path_buf, "/{s}", .{entry.filename}) catch continue
                else
                    std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ path, entry.filename }) catch continue;
                w.clearRetainingCapacity();
                try w.byte(sftp.FXP.STAT);
                const id = self.nextSftpId();
                try w.u32be(id);
                try w.string(full);
                try self.sftpSend(w.items());
                pending_items[pending] = .{ .id = id, .index = scan };
                pending += 1;
            }
            if (pending == 0) break;

            const view = try self.sftpReadView();
            defer self.sftpConsume(view.consumed);
            const r = view.payload;
            if (r.len == 0) return self.sftpProtocolError();
            var c = wire.Cursor.init(r[1..]);
            const id = c.u32be() catch return self.sftpProtocolError();
            const pos = pendingIndex(PendingEntry, pending_items[0..pending], id) orelse return self.sftpProtocolError();
            const entry_index = pending_items[pos].index;
            removeAt(PendingEntry, pending_items[0..pending], pos);
            pending -= 1;
            if (r[0] == sftp.FXP.ATTRS) {
                const attrs = sftp.getAttrs(&c) catch continue;
                entries[entry_index].attrs = attrs;
            }
        }
    }

    /// 列出目录内容。max_entries 非 0 时最多收集这么多条原始 NAME 记录，
    /// 防止远端超大目录把服务端内存吃光；调用方多要几条用来判断截断。
    pub fn sftpList(self: *Conn, path: []const u8, arena: std.mem.Allocator, max_entries: usize) ![]sftp.Name {
        try self.ensureSftp();
        const id = self.nextSftpId();
        const w = self.commandWriter();
        try w.byte(sftp.FXP.OPENDIR);
        try w.u32be(id);
        try w.string(path);
        try self.sftpSend(w.items());
        const handle_copy = blk: {
            const view = try self.sftpReadView();
            defer self.sftpConsume(view.consumed);
            const reply = view.payload;
            if (reply.len == 0 or reply[0] != sftp.FXP.HANDLE) return sftpError(reply);
            var hc = wire.Cursor.init(reply[1..]);
            _ = try hc.u32be();
            break :blk try self.alloc.dupe(u8, try hc.string());
        };
        defer {
            self.alloc.free(handle_copy);
            self.sftpCloseHandle(handle_copy) catch {};
        }

        var out: std.ArrayList(sftp.Name) = .empty;
        const depth = sftpPipelineDepth(self.sftp_read_chunk);
        const pending_items = try self.alloc.alloc(PendingId, depth);
        defer self.alloc.free(pending_items);
        var pending: usize = 0;
        var eof = false;
        var full = false;
        var failed: ?anyerror = null;

        while (true) {
            while (!eof and !full and failed == null and pending < depth) {
                const rid = self.nextSftpId();
                w.clearRetainingCapacity();
                try w.byte(sftp.FXP.READDIR);
                try w.u32be(rid);
                try w.string(handle_copy);
                try self.sftpSend(w.items());
                pending_items[pending] = .{ .id = rid };
                pending += 1;
            }
            if (pending == 0) break;

            const view = try self.sftpReadView();
            defer self.sftpConsume(view.consumed);
            const r = view.payload;
            if (r.len == 0) return self.sftpProtocolError();
            var c = wire.Cursor.init(r[1..]);
            const rid = c.u32be() catch return self.sftpProtocolError();
            const pos = pendingIndex(PendingId, pending_items[0..pending], rid) orelse return self.sftpProtocolError();
            removeAt(PendingId, pending_items[0..pending], pos);
            pending -= 1;
            if (failed != null) continue;
            if (r[0] == sftp.FXP.STATUS) {
                const code = c.u32be() catch return self.sftpProtocolError();
                if (code == sftp.StatusCode.EOF) {
                    eof = true;
                } else {
                    failed = sftpError(r);
                    eof = true;
                }
                continue;
            }
            if (r[0] != sftp.FXP.NAME) return self.sftpProtocolError();
            if (full) continue;
            const count = c.u32be() catch return self.sftpProtocolError();
            var i: u32 = 0;
            while (i < count) : (i += 1) {
                const filename = c.string() catch return self.sftpProtocolError();
                if (max_entries != 0 and out.items.len >= max_entries) {
                    full = true;
                    break;
                }
                _ = c.string() catch return self.sftpProtocolError();
                const attrs = sftp.getAttrs(&c) catch return self.sftpProtocolError();
                const copy = try arena.dupe(u8, filename);
                try out.append(arena, .{
                    .filename = copy,
                    .longname = copy,
                    .attrs = attrs,
                });
            }
        }

        if (failed) |err| return err;

        return out.items;
    }

    fn sftpHandleFromReply(reply: []const u8, alloc: std.mem.Allocator) ![]u8 {
        if (reply.len == 0 or reply[0] != sftp.FXP.HANDLE) return sftpError(reply);
        var hc = wire.Cursor.init(reply[1..]);
        _ = try hc.u32be();
        return alloc.dupe(u8, try hc.string());
    }

    fn sftpOpenHandle(
        self: *Conn,
        path: []const u8,
        pflags: u32,
        perms: ?u32,
        alloc: std.mem.Allocator,
    ) ![]u8 {
        try self.ensureSftp();
        const w = self.commandWriter();
        try w.byte(sftp.FXP.OPEN);
        try w.u32be(self.nextSftpId());
        try w.string(path);
        try w.u32be(pflags);
        if (perms) |mode| {
            try w.u32be(sftp.AttrFlags.PERMISSIONS);
            try w.u32be(mode);
        } else {
            try w.u32be(0);
        }
        try self.sftpSend(w.items());
        const view = try self.sftpReadView();
        defer self.sftpConsume(view.consumed);
        return sftpHandleFromReply(view.payload, alloc);
    }

    pub fn sftpOpenRead(self: *Conn, path: []const u8, alloc: std.mem.Allocator) ![]u8 {
        return self.sftpOpenHandle(path, sftp.FXF.READ, null, alloc);
    }

    pub const OpenReadInfo = struct { handle: []u8, attrs: sftp.Attrs };

    /// 把 STAT 和 OPEN 放进同一个 SFTP 窗口流水线发出，再一起收结果；
    /// 远程下载/读取少等一次网络往返，且拿到的是同一路径的属性和句柄。
    pub fn sftpOpenReadWithStat(self: *Conn, path: []const u8, alloc: std.mem.Allocator) !OpenReadInfo {
        try self.ensureSftp();
        const w = self.commandWriter();
        const stat_id = self.nextSftpId();
        try w.byte(sftp.FXP.STAT);
        try w.u32be(stat_id);
        try w.string(path);
        try self.sftpSend(w.items());

        w.clearRetainingCapacity();
        const open_id = self.nextSftpId();
        try w.byte(sftp.FXP.OPEN);
        try w.u32be(open_id);
        try w.string(path);
        try w.u32be(sftp.FXF.READ);
        try w.u32be(0);
        try self.sftpSend(w.items());

        var attrs: sftp.Attrs = .{};
        var handle: ?[]u8 = null;
        var stat_err: ?anyerror = null;
        var open_err: ?anyerror = null;
        var pending: usize = 2;
        while (pending > 0) : (pending -= 1) {
            const view = try self.sftpReadView();
            defer self.sftpConsume(view.consumed);
            const r = view.payload;
            if (r.len == 0) return self.sftpProtocolError();
            var c = wire.Cursor.init(r[1..]);
            const id = c.u32be() catch return self.sftpProtocolError();
            if (id == stat_id) {
                if (r[0] == sftp.FXP.ATTRS) {
                    attrs = sftp.getAttrs(&c) catch return self.sftpProtocolError();
                } else if (r[0] == sftp.FXP.STATUS) {
                    stat_err = sftpError(r);
                } else return self.sftpProtocolError();
            } else if (id == open_id) {
                if (r[0] == sftp.FXP.HANDLE) {
                    const raw_handle = c.string() catch return self.sftpProtocolError();
                    handle = try alloc.dupe(u8, raw_handle);
                } else if (r[0] == sftp.FXP.STATUS) {
                    open_err = sftpError(r);
                } else return self.sftpProtocolError();
            } else return self.sftpProtocolError();
        }
        if (handle) |h| {
            if (stat_err) |err| {
                self.sftpCloseHandle(h) catch {};
                alloc.free(h);
                return err;
            }
            if (open_err) |err| {
                alloc.free(h);
                return err;
            }
            return .{ .handle = h, .attrs = attrs };
        }
        if (open_err) |err| return err;
        if (stat_err) |err| return err;
        return error.ProtocolError;
    }

    pub fn sftpOpenWrite(self: *Conn, path: []const u8, pflags: u32, alloc: std.mem.Allocator) ![]u8 {
        return self.sftpOpenWriteMode(path, pflags, 0o644, alloc);
    }

    pub fn sftpOpenWriteMode(self: *Conn, path: []const u8, pflags: u32, mode: u32, alloc: std.mem.Allocator) ![]u8 {
        return self.sftpOpenHandle(path, pflags, mode, alloc);
    }

    pub fn sftpCloseHandle(self: *Conn, handle: []const u8) !void {
        const w = self.commandWriter();
        try w.byte(sftp.FXP.CLOSE);
        try w.u32be(self.nextSftpId());
        try w.string(handle);
        try self.sftpSend(w.items());
        const view = try self.sftpReadView();
        defer self.sftpConsume(view.consumed);
        try checkStatus(view.payload);
    }

    pub fn sftpRead(self: *Conn, path: []const u8, max: usize, arena: std.mem.Allocator) ![]u8 {
        const handle = try self.sftpOpenRead(path, self.alloc);
        defer self.alloc.free(handle);
        const data = self.sftpReadBody(handle, max, arena) catch |err| {
            // 出错也尽量关掉句柄；关不掉就放弃，不要掩盖原始错误。
            self.sftpCloseHandle(handle) catch {};
            return err;
        };
        try self.sftpCloseHandle(handle);
        return data;
    }

    fn sftpReadBody(self: *Conn, handle: []const u8, max: usize, arena: std.mem.Allocator) ![]u8 {
        if (max == 0) return &.{};
        const buf = try arena.alloc(u8, max);
        return self.sftpReadInto(handle, 0, buf);
    }

    /// 从 start_offset 开始流水线读取，结果写进调用方提供的 out；返回实际有效前缀。
    /// out 归调用方所有，避免流式下载每块再进 arena 复制。
    pub fn sftpReadAt(self: *Conn, handle: []const u8, start_offset: u64, out: []u8) ![]u8 {
        return self.sftpReadInto(handle, start_offset, out);
    }

    fn sftpReadInto(self: *Conn, handle: []const u8, start_offset: u64, out: []u8) ![]u8 {
        if (out.len == 0) return &.{};
        const w = self.commandWriter();
        const depth = sftpPipelineDepth(self.sftp_read_chunk);
        const pending_items = try self.alloc.alloc(PendingRead, depth);
        defer self.alloc.free(pending_items);
        var pending: usize = 0;
        var next: u64 = start_offset;
        const end_limit: u64 = start_offset + out.len;
        var max_end: usize = 0;
        var eof = false;
        var pending_err: ?anyerror = null;

        while ((pending_err == null and !eof and next < end_limit) or pending > 0) {
            while (pending_err == null and !eof and next < end_limit and pending < depth) {
                const remaining: usize = @intCast(end_limit - next);
                const n: u32 = @intCast(@min(remaining, self.sftp_read_chunk));
                w.clearRetainingCapacity();
                try w.byte(sftp.FXP.READ);
                const id = self.nextSftpId();
                try w.u32be(id);
                try w.string(handle);
                try w.u64be(next);
                try w.u32be(n);
                try self.sftpSend(w.items());
                pending_items[pending] = .{ .id = id, .offset = next, .len = n };
                pending += 1;
                next += n;
            }
            if (pending == 0) break;

            const view = try self.sftpReadView();
            defer self.sftpConsume(view.consumed);
            const r = view.payload;
            if (r.len == 0) return self.sftpProtocolError();
            var c = wire.Cursor.init(r[1..]);
            const id = c.u32be() catch return self.sftpProtocolError();
            const pos = pendingIndex(PendingRead, pending_items[0..pending], id) orelse return self.sftpProtocolError();
            const offset = pending_items[pos].offset;
            const want = pending_items[pos].len;
            removeAt(PendingRead, pending_items[0..pending], pos);
            pending -= 1;

            // 一个请求失败后继续收完这条窗口里已经发出的响应，保持 request-id 对齐。
            if (pending_err != null) continue;
            if (r[0] == sftp.FXP.DATA) {
                const chunk = c.string() catch return self.sftpProtocolError();
                if (offset >= start_offset) {
                    const rel = offset - start_offset;
                    if (rel < out.len) {
                        const at: usize = @intCast(rel);
                        const n = @min(chunk.len, out.len - at);
                        @memcpy(out[at..][0..n], chunk[0..n]);
                        if (at + n > max_end) max_end = at + n;
                    }
                }
                if (chunk.len < want) eof = true;
            } else if (r[0] == sftp.FXP.STATUS) {
                const code = c.u32be() catch return self.sftpProtocolError();
                if (code == sftp.StatusCode.EOF) {
                    eof = true;
                } else {
                    pending_err = sftpError(r);
                    eof = true;
                }
            } else return self.sftpProtocolError();
        }
        if (pending_err) |err| return err;
        return out[0..max_end];
    }

    pub fn sftpWrite(self: *Conn, path: []const u8, data: []const u8) !void {
        return self.sftpWriteMode(path, data, 0o644);
    }

    pub fn sftpWriteMode(self: *Conn, path: []const u8, data: []const u8, mode: u32) !void {
        return self.sftpWriteFlags(path, data, sftp.FXF.WRITE | sftp.FXF.CREAT | sftp.FXF.TRUNC, mode);
    }

    pub fn sftpWriteExclusive(self: *Conn, path: []const u8, data: []const u8) !void {
        return self.sftpWriteExclusiveMode(path, data, 0o644);
    }

    pub fn sftpWriteExclusiveMode(self: *Conn, path: []const u8, data: []const u8, mode: u32) !void {
        return self.sftpWriteFlags(path, data, sftp.FXF.WRITE | sftp.FXF.CREAT | sftp.FXF.EXCL, mode);
    }

    fn sftpWriteFlags(self: *Conn, path: []const u8, data: []const u8, pflags: u32, mode: u32) !void {
        const handle = try self.sftpOpenWriteMode(path, pflags, mode, self.alloc);
        defer self.alloc.free(handle);
        self.sftpWriteAt(handle, 0, data) catch |err| {
            self.sftpCloseHandle(handle) catch {};
            return err;
        };
        try self.sftpCloseHandle(handle);
    }

    pub fn sftpWriteAt(self: *Conn, handle: []const u8, start_offset: u64, data: []const u8) !void {
        if (data.len == 0) return;
        return self.sftpWriteWindow(handle, start_offset, data);
    }

    fn sftpWriteWindow(self: *Conn, handle: []const u8, start_offset: u64, data: []const u8) !void {
        const w = self.commandWriter();
        const depth = sftpPipelineDepth(self.sftp_write_chunk);
        const pending_items = try self.alloc.alloc(PendingId, depth);
        defer self.alloc.free(pending_items);
        var pending: usize = 0;
        var sent: usize = 0;
        var pending_err: ?anyerror = null;
        while ((pending_err == null and sent < data.len) or pending > 0) {
            while (pending_err == null and sent < data.len and pending < depth) {
                const n = @min(data.len - sent, self.sftp_write_chunk);
                w.clearRetainingCapacity();
                try w.byte(sftp.FXP.WRITE);
                const id = self.nextSftpId();
                try w.u32be(id);
                try w.string(handle);
                try w.u64be(start_offset + @as(u64, @intCast(sent)));
                try w.u32be(@intCast(n));
                try self.sftpSendParts(&.{ w.items(), data[sent..][0..n] });
                pending_items[pending] = .{ .id = id };
                pending += 1;
                sent += n;
            }
            if (pending == 0) break;

            const view = try self.sftpReadView();
            defer self.sftpConsume(view.consumed);
            const r = view.payload;
            if (r.len == 0) return self.sftpProtocolError();
            var c = wire.Cursor.init(r[1..]);
            const id = c.u32be() catch return self.sftpProtocolError();
            const pos = pendingIndex(PendingId, pending_items[0..pending], id) orelse return self.sftpProtocolError();
            removeAt(PendingId, pending_items[0..pending], pos);
            pending -= 1;
            if (pending_err != null) continue;
            if (r[0] != sftp.FXP.STATUS) return self.sftpProtocolError();
            const code = c.u32be() catch return self.sftpProtocolError();
            pending_err = statusError(code);
        }
        if (pending_err) |err| return err;
    }

    pub fn sftpOp(self: *Conn, typ: u8, path: []const u8) !void {
        try self.ensureSftp();
        const w = self.commandWriter();
        try w.byte(typ);
        try w.u32be(self.nextSftpId());
        try w.string(path);
        try self.sftpSend(w.items());
        const view = try self.sftpReadView();
        defer self.sftpConsume(view.consumed);
        try checkStatus(view.payload);
    }

    /// MKDIR 比 RMDIR/REMOVE 多一个 attrs 字段；漏掉会让 sftp-server 直接断通道。
    pub fn sftpMkdir(self: *Conn, path: []const u8) !void {
        try self.ensureSftp();
        const w = self.commandWriter();
        try w.byte(sftp.FXP.MKDIR);
        try w.u32be(self.nextSftpId());
        try w.string(path);
        try w.u32be(0); // attrs flags：不设置任何属性
        try self.sftpSend(w.items());
        const view = try self.sftpReadView();
        defer self.sftpConsume(view.consumed);
        try checkStatus(view.payload);
    }

    /// 递归创建目录（等价 mkdir -p）；已存在的目录通过 stat 校验后跳过。
    pub fn sftpMkdirAll(self: *Conn, path: []const u8) !void {
        try self.ensureSftp();
        if (path.len == 0 or std.mem.eql(u8, path, "/")) return;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        if (path.len > buf.len) return error.NameTooLong;
        @memcpy(buf[0..path.len], path);
        var end = path.len;
        while (end > 1 and buf[end - 1] == '/') end -= 1;
        var i: usize = if (buf[0] == '/') 1 else 0;
        while (i < end) {
            var j = i;
            while (j < end and buf[j] != '/') j += 1;
            if (j == i) {
                i += 1;
                continue;
            }
            const prefix = buf[0..j];
            self.sftpMkdir(prefix) catch |err| {
                const st = self.sftpStat(prefix) catch return err;
                if ((st.perms & 0o170000) != 0o040000) return error.NotDir;
            };
            i = j + 1;
        }
    }

    pub fn sftpRename(self: *Conn, from: []const u8, to: []const u8) !void {
        try self.ensureSftp();
        const w = self.commandWriter();
        if (self.sftp_posix_rename) {
            try w.byte(sftp.FXP.EXTENDED);
            try w.u32be(self.nextSftpId());
            try w.string("posix-rename@openssh.com");
        } else {
            try w.byte(sftp.FXP.RENAME);
            try w.u32be(self.nextSftpId());
        }
        try w.string(from);
        try w.string(to);
        try self.sftpSend(w.items());
        const view = try self.sftpReadView();
        defer self.sftpConsume(view.consumed);
        try checkStatus(view.payload);
    }

    pub fn sftpStat(self: *Conn, path: []const u8) !sftp.Attrs {
        return self.sftpStatOp(sftp.FXP.STAT, path);
    }

    /// 不跟随符号链接：删除时用它判断条目本身是不是目录。
    pub fn sftpLstat(self: *Conn, path: []const u8) !sftp.Attrs {
        return self.sftpStatOp(sftp.FXP.LSTAT, path);
    }

    fn sftpStatOp(self: *Conn, typ: u8, path: []const u8) !sftp.Attrs {
        try self.ensureSftp();
        const w = self.commandWriter();
        try w.byte(typ);
        try w.u32be(self.nextSftpId());
        try w.string(path);
        try self.sftpSend(w.items());
        const view = try self.sftpReadView();
        defer self.sftpConsume(view.consumed);
        const r = view.payload;
        if (r.len == 0 or r[0] != sftp.FXP.ATTRS) return sftpError(r);
        var c = wire.Cursor.init(r[1..]);
        _ = try c.u32be();
        return sftp.getAttrs(&c);
    }

    pub fn sftpSetMode(self: *Conn, path: []const u8, mode: u32) !void {
        try self.ensureSftp();
        const w = self.commandWriter();
        try w.byte(sftp.FXP.SETSTAT);
        try w.u32be(self.nextSftpId());
        try w.string(path);
        try sftp.putAttrs(w, .{ .flags = sftp.AttrFlags.PERMISSIONS, .perms = mode });
        try self.sftpSend(w.items());
        const view = try self.sftpReadView();
        defer self.sftpConsume(view.consumed);
        try checkStatus(view.payload);
    }

    fn nextSftpId(self: *Conn) u32 {
        const id = self.sftp_next_id;
        self.sftp_next_id +%= 1;
        return id;
    }

    pub fn setKeepalive(self: *Conn, interval_s: u32, count_max: u32) void {
        self.keepalive_interval = interval_s;
        self.keepalive_count_max = if (count_max == 0) 3 else count_max;
    }

    pub fn setPidFile(self: *Conn, path: []const u8) !void {
        if (self.pid_file) |p| self.alloc.free(p);
        self.pid_file = try self.alloc.dupe(u8, path);
        self.remote_pid = null;
    }

    /// 更新远程 cwd（SFTP 读 /proc/<pid>/cwd），失败时保持上一次的值。
    /// pid 在 shell 生命周期里不变，第一次读成功后缓存，之后每秒只查一次 realpath。
    pub fn refreshCwd(self: *Conn) void {
        const pid = self.remote_pid orelse blk: {
            const pid_file = self.pid_file orelse return;
            var arena_state = std.heap.ArenaAllocator.init(self.alloc);
            defer arena_state.deinit();
            const pid_text = self.sftpRead(pid_file, 32, arena_state.allocator()) catch return;
            const parsed = std.fmt.parseInt(u32, std.mem.trim(u8, pid_text, " \r\n"), 10) catch return;
            self.remote_pid = parsed;
            break :blk parsed;
        };
        var buf: [64]u8 = undefined;
        const proc = std.fmt.bufPrint(&buf, "/proc/{d}/cwd", .{pid}) catch return;
        const real = self.sftpRealpath(proc) catch return;
        defer self.alloc.free(real);

        self.cwd_mutex.lockUncancelable(self.io);
        defer self.cwd_mutex.unlock(self.io);
        if (real.len <= self.cwd_buf.len) {
            @memcpy(self.cwd_buf[0..real.len], real);
            self.cwd_len = real.len;
        }
    }

    pub fn cwdCopy(self: *Conn, buf: []u8) ?usize {
        self.cwd_mutex.lockUncancelable(self.io);
        defer self.cwd_mutex.unlock(self.io);
        if (self.cwd_len == 0) return null;
        const n = @min(self.cwd_len, buf.len);
        @memcpy(buf[0..n], self.cwd_buf[0..n]);
        return n;
    }

    // ---- owner 线程 ----

    pub fn loop(self: *Conn) void {
        while (self.running.load(.acquire) and !self.closed) {
            self.pumpOnce(200) catch {
                self.finishTerminal();
                break;
            };
            if (self.closed) break;
            // 一次 TCP read 往往带着多个 SSH 包。先把成批的包处理完，再回到
            // poll，让终端的 64 KiB 批量发送真正攒得起来。
            var drained: u8 = 0;
            while (self.t.hasBuffered() and drained < 64) : (drained += 1) {
                self.pumpOnce(0) catch {
                    self.finishTerminal();
                    break;
                };
            }
            self.drainCommands();
            self.flushOutput();
            const now_ns = Io.Clock.awake.now(self.io).nanoseconds;
            if (self.keepalive_interval > 0 and
                now_ns - self.last_keepalive >= @as(i96, self.keepalive_interval) * std.time.ns_per_s)
            {
                if (self.keepalive_pending >= self.keepalive_count_max) {
                    self.finishTerminal();
                    break;
                }
                self.last_keepalive = now_ns;
                self.keepalive_pending += 1;
                var w = wire.Writer.init(self.alloc);
                defer w.deinit();
                w.string("keepalive@openssh.com") catch {
                    self.finishTerminal();
                    break;
                };
                w.boolean(true) catch {};
                self.packet(Msg.GLOBAL_REQUEST, w.items()) catch {
                    self.finishTerminal();
                    break;
                };
            }
            if (self.pid_file != null and now_ns - self.last_cwd_check >= 1000 * std.time.ns_per_ms) {
                self.last_cwd_check = now_ns;
                self.refreshCwd();
            }
        }
        self.finishTerminal();
        self.running.store(false, .release);
        // 叫醒所有还在 submit 里等待的命令：队列里没被取走的由等待方自己撤回，
        // 已经取走的会由 drainCommands 正常完成。
        self.mutex.lockUncancelable(self.io);
        for (self.commands.items[self.commands_head..]) |cmd| cmd.cond.signal(self.io);
        self.mutex.unlock(self.io);
    }

    /// 建立终端管道，返回交给会话层（pump 读、前端写）的那一端。
    pub fn start(self: *Conn) !pty.Handle {
        const pair = pty.createDuplex(self.io, self.alloc) catch return error.SystemResources;
        var waker = platform.Waker.init(self.io) catch {
            pty.closeHandle(pair.session);
            pty.closeHandle(pair.conn);
            return error.SystemResources;
        };
        if (is_windows) {
            self.reader = platform.PipeReader.init(self.io, self.alloc, pair.conn.read) catch {
                waker.close();
                pty.closeHandle(pair.session);
                pty.closeHandle(pair.conn);
                return error.SystemResources;
            };
        }
        self.t.startReader() catch {
            if (is_windows) self.reader.close(self.io);
            waker.close();
            pty.closeHandle(pair.session);
            pty.closeHandle(pair.conn);
            return error.SystemResources;
        };
        self.waker = waker;
        self.out_handle = pair.conn;
        self.in_handle = pair.conn;
        return pair.session;
    }

    fn drainCommands(self: *Conn) void {
        if (!self.mutex.tryLock()) return;
        defer self.mutex.unlock(self.io);
        while (self.commands_head < self.commands.items.len) {
            const cmd = self.commands.items[self.commands_head];
            self.commands_head += 1;
            self.mutex.unlock(self.io);
            cmd.err = null;
            cmd.run(cmd, self) catch |e| {
                cmd.err = e;
            };
            self.mutex.lockUncancelable(self.io);
            cmd.done.store(true, .release);
            cmd.cond.signal(self.io);
        }
        if (self.commands_head == self.commands.items.len) {
            self.commands.clearRetainingCapacity();
            self.commands_head = 0;
        } else if (self.commands_head >= 64 and self.commands_head * 2 >= self.commands.items.len) {
            const rest = self.commands.items.len - self.commands_head;
            std.mem.copyForwards(*Command, self.commands.items[0..rest], self.commands.items[self.commands_head..]);
            self.commands.items.len = rest;
            self.commands_head = 0;
        }
    }

    pub fn submit(self: *Conn, cmd: *Command) !void {
        self.mutex.lockUncancelable(self.io);
        self.commands.append(self.alloc, cmd) catch |err| {
            self.mutex.unlock(self.io);
            return err;
        };
        // 保持持锁直到进入 wait：省掉一次 unlock/lock，也避免 owner 在
        // append 之后、wake 之前被别的提交者唤醒空跑。
        self.wake();
        while (!cmd.done.load(.acquire)) {
            if (!self.running.load(.acquire)) {
                // 命令还在队列里才能安全撤回；如果 owner 已经取走，就必须等它跑完，
                // 否则调用方的栈上 Command 会先失效。
                if (self.removeQueuedLocked(cmd)) {
                    self.mutex.unlock(self.io);
                    return error.ConnectionClosed;
                }
            }
            cmd.cond.wait(self.io, &self.mutex) catch {};
        }
        const err = cmd.err;
        self.mutex.unlock(self.io);
        if (err) |e| return e;
    }

    fn removeQueuedLocked(self: *Conn, needle: *Command) bool {
        for (self.commands.items[self.commands_head..], self.commands_head..) |item, i| {
            if (item == needle) {
                _ = self.commands.orderedRemove(i);
                return true;
            }
        }
        return false;
    }

    pub fn stop(self: *Conn) void {
        self.running.store(false, .release);
        self.wake();
    }
};

pub const Command = struct {
    run: *const fn (cmd: *Command, conn: *Conn) anyerror!void,
    err: ?anyerror = null,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    cond: Io.Condition = .init,
};

fn negotiatedSftpChunk(limit: u64, packet_limit: u64) usize {
    if (limit == 0) return sftp_chunk_size;
    // 256 KiB 上限保证 DATA 帧（含协议头）不超过 sftpReadView 的帧长限制。
    const hard_cap: u64 = 256 * 1024 - 64;
    var cap = @min(limit, hard_cap);
    if (packet_limit > 512) cap = @min(cap, packet_limit - 512);
    if (cap == 0) return sftp_chunk_size;
    return @intCast(cap);
}

fn isCertAlgo(algo: []const u8) bool {
    return std.mem.endsWith(u8, algo, "-cert-v01@openssh.com");
}

fn isSecretPrompt(prompt: []const u8) bool {
    return containsIgnoreCase(prompt, "password") or
        containsIgnoreCase(prompt, "passphrase") or
        std.mem.indexOf(u8, prompt, "密码") != null or
        std.mem.indexOf(u8, prompt, "口令") != null;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return needle.len == 0;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

fn containsName(list: []const u8, name: []const u8) ?void {
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |item| {
        if (std.mem.eql(u8, item, name)) return {};
    }
    return null;
}

fn firstCommon(ours: []const []const u8, server: []const u8) ?[]const u8 {
    for (ours) |candidate| {
        if (containsName(server, candidate) != null) return candidate;
    }
    return null;
}

fn deriveKey(alloc: std.mem.Allocator, shared: []const u8, h: []const u8, session_id: []const u8, letter: u8, want: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try appendHash(&out, alloc, shared, h, &.{letter}, session_id);
    while (out.items.len < want) {
        // 后续块：HASH(K || H || 已生成的全部密钥)
        try appendHash(&out, alloc, shared, h, out.items, &.{});
    }
    return out.toOwnedSlice(alloc);
}

fn appendHash(out: *std.ArrayList(u8), alloc: std.mem.Allocator, shared: []const u8, h: []const u8, suffix: []const u8, session_id: []const u8) !void {
    var w = wire.Writer.init(alloc);
    defer w.deinit();
    try w.mpint(shared);
    try w.raw(h);
    try w.raw(suffix);
    try w.raw(session_id);
    var digest: [32]u8 = undefined;
    Sha256.hash(w.items(), &digest, .{});
    try out.appendSlice(alloc, &digest);
}

fn statusError(code: u32) ?anyerror {
    return switch (code) {
        sftp.StatusCode.OK => null,
        sftp.StatusCode.NO_SUCH_FILE => error.FileNotFound,
        sftp.StatusCode.PERMISSION_DENIED => error.AccessDenied,
        sftp.StatusCode.EOF => error.EndOfStream,
        sftp.StatusCode.OP_UNSUPPORTED => error.UnsupportedOperation,
        else => error.SftpFailure,
    };
}

fn sftpError(reply: []const u8) anyerror {
    if (reply.len >= 9 and reply[0] == sftp.FXP.STATUS) {
        const code = std.mem.readInt(u32, reply[5..9], .big);
        return statusError(code) orelse error.ProtocolError;
    }
    return error.ProtocolError;
}

fn checkStatus(reply: []const u8) !void {
    if (reply.len < 9 or reply[0] != sftp.FXP.STATUS) return error.ProtocolError;
    const code = std.mem.readInt(u32, reply[5..9], .big);
    if (statusError(code)) |e| return e;
}

test "sftp chunk negotiation respects packet and server limits" {
    try std.testing.expectEqual(sftp_chunk_size, negotiatedSftpChunk(0, 34000));
    try std.testing.expectEqual(@as(usize, 34000 - 512), negotiatedSftpChunk(261120, 34000));
    try std.testing.expectEqual(@as(usize, 261120), negotiatedSftpChunk(261120, 262144));
    try std.testing.expectEqual(@as(usize, 256 * 1024 - 64), negotiatedSftpChunk(1024 * 1024, 1024 * 1024));
}

test "algorithm negotiation picks client preference" {
    try std.testing.expectEqualStrings("curve25519-sha256", firstCommon(&kex_algs, "curve25519-sha256,diffie-hellman-group14-sha256").?);
    try std.testing.expect(firstCommon(&cipher_algs, "aes256-ctr") == null);
}
