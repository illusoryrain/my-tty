//! SSH 客户端连接：密钥交换、认证、会话通道、SFTP。
//!
//! 一条 Conn 对应一条 TCP 连接和一个 owner 线程。除认证阶段（发生在
//! WebSocket 线程）外，所有 socket I/O 都只发生在 owner 线程里。

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const posix = std.posix;
const log = @import("../log.zig");
const log_text = @import("../log_text.zig");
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
const sftp_client = @import("sftp_client.zig");
const conn_auth = @import("conn_auth.zig");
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
    pub const CHANNEL_EXTENDED_DATA = 95;
    pub const CHANNEL_EOF = 96;
    pub const CHANNEL_CLOSE = 97;
    pub const CHANNEL_REQUEST = 98;
    pub const CHANNEL_SUCCESS = 99;
    pub const CHANNEL_FAILURE = 100;
};

pub const version = "my-tty_0.2";

pub const window_size: u32 = 2 * 1024 * 1024;
pub const max_packet: u32 = 32 * 1024;
/// 一次 SFTP READ/WRITE 的数据量。留出协议与通道头的余量，让整个 SFTP 包
/// 正好落在一个 SSH CHANNEL_DATA 包里，避免每个 32 KiB 请求都被拆成两包。
pub const sftp_chunk_size: usize = max_packet - 256;
/// 收到这么多终端/SFTP 数据后再批量发一次 CHANNEL_WINDOW_ADJUST；初始窗口
/// 2 MiB，远大于阈值，不会因为延迟补充而把对端卡住。
const window_adjust_threshold: u32 = 512 * 1024;
/// 远端到本地管道/终端或 SFTP 解析器的待消费缓冲上限，避免对端不遵守
/// 流控或持续发送未请求的数据时把进程内存吃光。
const max_term_output_buffer: usize = 4 * 1024 * 1024;
const max_sftp_buffer: usize = 4 * 1024 * 1024;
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
    /// 远端 exec/通道请求携带的退出码（如果服务器发送了 exit-status）。
    /// owner 线程写入、pump 线程读取，用原子量保存；maxInt(u64) 表示尚未收到。
    exit_status: std.atomic.Value(u64) = std.atomic.Value(u64).init(std.math.maxInt(u64)),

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
        if (is_windows) self.t.startReader() catch return error.ConnectFailed;
        const banner = try std.fmt.allocPrint(alloc, "SSH-2.0-{s}\r\n", .{version});
        defer alloc.free(banner);
        self.t.setReadTimeout(setup_timeout_s);
        self.v_s = self.t.handshakeStrings(alloc, banner) catch {
            self.t.setDeadline(0);
            return error.BadIdentification;
        };
        self.t.setDeadline(0);
        return self;
    }

    pub const setup_timeout_s: i32 = 60;

    pub fn setReadTimeout(self: *Conn, seconds: i32) void {
        self.t.setReadTimeout(seconds);
    }

    pub fn clearReadTimeout(self: *Conn) void {
        self.t.setDeadline(0);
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

    pub fn packet(self: *Conn, typ: u8, body: []const u8) !void {
        self.send_writer.clearRetainingCapacity();
        defer std.crypto.secureZero(u8, self.send_writer.list.allocatedSlice());
        try self.send_writer.byte(typ);
        try self.send_writer.raw(body);
        try self.t.writePacket(self.send_writer.items());
    }

    pub fn readPacket(self: *Conn, payload: *std.ArrayList(u8)) !u8 {
        try self.t.readPacket(payload, self.alloc);
        if (payload.items.len == 0) return error.ProtocolError;
        return payload.items[0];
    }

    /// 忽略认证阶段允许穿插的 banner/debug/ignore，返回下一个有意义的包类型。
    /// 整体等待受 setup_timeout_s 限制，不能靠周期性 IGNORE 无限续命。
    pub fn readAuthReply(self: *Conn, payload: *std.ArrayList(u8)) !u8 {
        self.setReadTimeout(setup_timeout_s);
        defer self.clearReadTimeout();
        while (true) {
            const typ = try self.readPacket(payload);
            switch (typ) {
                Msg.USERAUTH_BANNER, Msg.EXT_INFO, Msg.DEBUG, Msg.IGNORE => continue,
                Msg.DISCONNECT => return error.AuthFailed,
                else => return typ,
            }
        }
    }

    /// 完整的密钥交换。返回服务器主机密钥；调用方负责核对 known_hosts。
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
        self.setReadTimeout(setup_timeout_s);
        defer self.clearReadTimeout();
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
        self.setReadTimeout(setup_timeout_s);
        defer self.clearReadTimeout();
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
        sftp_client.sftpInit(self) catch |err| {
            self.sftp_open = false;
            self.sftp_failed = true;
            return err;
        };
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
            var stalled_ms: u32 = 0;
            while (window.* == 0) {
                if (!self.running.load(.acquire) or self.closed) return error.ConnectionClosed;
                if (stalled_ms >= 120_000) return error.ConnectionClosed;
                try self.pumpOnceFiltered(200, false);
                stalled_ms += 200;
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
        const w = sftp_client.commandWriter(self);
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

    fn writeOutput(self: *Conn, data: []const u8) !void {
        if (!pty.isValid(self.out_handle)) return;
        if (self.term_out.items.len >= max_term_output_buffer or
            data.len > max_term_output_buffer - self.term_out.items.len)
            return error.ProtocolError;
        try self.term_out.appendSlice(self.alloc, data);
    }

    fn appendSftpData(self: *Conn, data: []const u8) !void {
        if (self.sftp_in.items.len >= max_sftp_buffer or
            data.len > max_sftp_buffer - self.sftp_in.items.len)
            return error.ProtocolError;
        try self.sftp_in.appendSlice(self.alloc, data);
    }

    pub fn flushOutput(self: *Conn) void {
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
            return conn_auth.rekey(self, copy);
        }
        defer self.t.consume(pkt.consumed);

        switch (typ) {
            Msg.CHANNEL_DATA => {
                var c = wire.Cursor.init(body);
                const channel = try c.u32be();
                const data = try c.string();
                if (channel == self.term_local) {
                    try self.writeOutput(data);
                    try self.queueWindowAdjust(channel, @intCast(data.len));
                } else if (channel == self.sftp_local) {
                    try self.appendSftpData(data);
                    try self.queueWindowAdjust(channel, @intCast(data.len));
                }
            },
            Msg.CHANNEL_EXTENDED_DATA => {
                var c = wire.Cursor.init(body);
                const channel = try c.u32be();
                _ = try c.u32be(); // data_type_code (stderr)
                const data = try c.string();
                if (channel == self.term_local) {
                    try self.writeOutput(data);
                    try self.queueWindowAdjust(channel, @intCast(data.len));
                } else if (channel == self.sftp_local) {
                    try self.appendSftpData(data);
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
                const request = try c.string();
                const want_reply = try c.boolean();
                if (std.mem.eql(u8, request, "exit-status")) {
                    if (c.u32be()) |code| self.exit_status.store(code, .release) else |_| {}
                    if (want_reply) {
                        if (self.remoteChannel(channel)) |remote| {
                            var w = wire.Writer.init(self.alloc);
                            defer w.deinit();
                            try w.u32be(remote);
                            try self.packet(Msg.CHANNEL_SUCCESS, w.items());
                        }
                    }
                    return;
                }
                if (want_reply) {
                    if (self.remoteChannel(channel)) |remote| {
                        var w = wire.Writer.init(self.alloc);
                        defer w.deinit();
                        try w.u32be(remote);
                        try self.packet(Msg.CHANNEL_FAILURE, w.items());
                    }
                }
            },
            Msg.CHANNEL_OPEN => {
                var c = wire.Cursor.init(body);
                _ = c.string() catch {};
                const sender = c.u32be() catch 0;
                var w = wire.Writer.init(self.alloc);
                defer w.deinit();
                try w.u32be(sender);
                try w.u32be(3); // SSH_OPEN_UNKNOWN_CHANNEL_TYPE
                try w.string("unsupported channel type");
                try w.string("");
                try self.packet(Msg.CHANNEL_OPEN_FAILURE, w.items());
            },
            Msg.GLOBAL_REQUEST => try self.replyGlobalFailure(body),
            Msg.REQUEST_SUCCESS, Msg.REQUEST_FAILURE => {
                self.keepalive_pending -|= 1;
            },
            Msg.IGNORE, Msg.DEBUG, Msg.EXT_INFO => {},
            Msg.DISCONNECT => {
                var rc = wire.Cursor.init(body);
                const code = rc.u32be() catch 0;
                const desc = rc.string() catch "server disconnected";
                var db: [256]u8 = undefined;
                log.warn("ssh", "server disconnected code={d} description={s}", .{ code, log_text.logText(&db, desc) });
                return error.ProtocolError;
            },
            else => {
                var seq_buf: [4]u8 = undefined;
                std.mem.writeInt(u32, &seq_buf, self.t.lastReceivedSeq(), .big);
                try self.packet(Msg.UNIMPLEMENTED, &seq_buf);
            },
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
    pub fn pumpOnceFiltered(self: *Conn, timeout_ms: i32, allow_input: bool) anyerror!void {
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

    pub const NewPasswordAsk = conn_auth.NewPasswordAsk;
    pub const KeyboardAsk = conn_auth.KeyboardAsk;
    pub const SignFn = conn_auth.SignFn;

    pub fn kex(self: *Conn) !void {
        return conn_auth.kex(self);
    }
    pub fn service(self: *Conn) !void {
        return conn_auth.service(self);
    }
    pub fn authMethods(self: *const Conn) []const u8 {
        return self.auth_methods[0..self.auth_methods_len];
    }
    pub fn authPartial(self: *const Conn) bool {
        return self.auth_partial;
    }
    pub fn beginAuth(self: *Conn, user: []const u8) !bool {
        return conn_auth.beginAuth(self, user);
    }
    pub fn kbdNeedsPrompt(self: *const Conn) bool {
        return self.kbd_needs_prompt;
    }
    pub fn authPassword(self: *Conn, user: []const u8, password: []const u8, ask_ctx: *anyopaque, ask_new: ?NewPasswordAsk) !void {
        return conn_auth.authPassword(self, user, password, ask_ctx, ask_new);
    }
    pub fn authPublicKey(self: *Conn, user: []const u8, key: keys.PrivateKey) !void {
        return conn_auth.authPublicKey(self, user, key);
    }
    pub fn authPublicKeyBlob(self: *Conn, user: []const u8, blob: []const u8, req_algo: []const u8, sig_algo: []const u8, sign_ctx: *anyopaque, sign: SignFn) !void {
        return conn_auth.authPublicKeyBlob(self, user, blob, req_algo, sig_algo, sign_ctx, sign);
    }
    pub fn authPublicKeyCert(self: *Conn, user: []const u8, key: keys.PrivateKey, cert_blob: []const u8) !void {
        return conn_auth.authPublicKeyCert(self, user, key, cert_blob);
    }
    pub fn authKeyboard(self: *Conn, user: []const u8, initial: ?[]const u8, ask_ctx: *anyopaque, ask: ?KeyboardAsk) !void {
        return conn_auth.authKeyboard(self, user, initial, ask_ctx, ask);
    }

    pub const OpenReadInfo = sftp_client.OpenReadInfo;

    pub fn sftpRealpath(self: *Conn, path: []const u8) ![]u8 {
        return sftp_client.sftpRealpath(self, path);
    }
    pub fn resolveSymlinks(self: *Conn, path: []const u8, entries: []sftp.Name) !void {
        return sftp_client.resolveSymlinks(self, path, entries);
    }
    pub fn sftpList(self: *Conn, path: []const u8, arena: std.mem.Allocator, max_entries: usize) ![]sftp.Name {
        return sftp_client.sftpList(self, path, arena, max_entries);
    }
    pub fn sftpOpenRead(self: *Conn, path: []const u8, alloc: std.mem.Allocator) ![]u8 {
        return sftp_client.sftpOpenRead(self, path, alloc);
    }
    pub fn sftpOpenReadWithStat(self: *Conn, path: []const u8, alloc: std.mem.Allocator) !OpenReadInfo {
        return sftp_client.sftpOpenReadWithStat(self, path, alloc);
    }
    pub fn sftpOpenWrite(self: *Conn, path: []const u8, pflags: u32, alloc: std.mem.Allocator) ![]u8 {
        return sftp_client.sftpOpenWrite(self, path, pflags, alloc);
    }
    pub fn sftpOpenWriteMode(self: *Conn, path: []const u8, pflags: u32, mode: u32, alloc: std.mem.Allocator) ![]u8 {
        return sftp_client.sftpOpenWriteMode(self, path, pflags, mode, alloc);
    }
    pub fn sftpCloseHandle(self: *Conn, handle: []const u8) !void {
        return sftp_client.sftpCloseHandle(self, handle);
    }
    pub fn sftpRead(self: *Conn, path: []const u8, max: usize, arena: std.mem.Allocator) ![]u8 {
        return sftp_client.sftpRead(self, path, max, arena);
    }
    pub fn sftpReadAt(self: *Conn, handle: []const u8, start_offset: u64, out: []u8) ![]u8 {
        return sftp_client.sftpReadAt(self, handle, start_offset, out);
    }
    pub fn sftpWrite(self: *Conn, path: []const u8, data: []const u8) !void {
        return sftp_client.sftpWrite(self, path, data);
    }
    pub fn sftpWriteMode(self: *Conn, path: []const u8, data: []const u8, mode: u32) !void {
        return sftp_client.sftpWriteMode(self, path, data, mode);
    }
    pub fn sftpWriteExclusive(self: *Conn, path: []const u8, data: []const u8) !void {
        return sftp_client.sftpWriteExclusive(self, path, data);
    }
    pub fn sftpWriteExclusiveMode(self: *Conn, path: []const u8, data: []const u8, mode: u32) !void {
        return sftp_client.sftpWriteExclusiveMode(self, path, data, mode);
    }
    pub fn sftpWriteAt(self: *Conn, handle: []const u8, start_offset: u64, data: []const u8) !void {
        return sftp_client.sftpWriteAt(self, handle, start_offset, data);
    }
    pub fn sftpOp(self: *Conn, typ: u8, path: []const u8) !void {
        return sftp_client.sftpOp(self, typ, path);
    }
    pub fn sftpMkdir(self: *Conn, path: []const u8) !void {
        return sftp_client.sftpMkdir(self, path);
    }
    pub fn sftpMkdirAll(self: *Conn, path: []const u8) !void {
        return sftp_client.sftpMkdirAll(self, path);
    }
    pub fn sftpRename(self: *Conn, from: []const u8, to: []const u8) !void {
        return sftp_client.sftpRename(self, from, to);
    }
    pub fn sftpStat(self: *Conn, path: []const u8) !sftp.Attrs {
        return sftp_client.sftpStat(self, path);
    }
    pub fn sftpLstat(self: *Conn, path: []const u8) !sftp.Attrs {
        return sftp_client.sftpLstat(self, path);
    }
    pub fn sftpSetMode(self: *Conn, path: []const u8, mode: u32) !void {
        return sftp_client.sftpSetMode(self, path, mode);
    }

    pub fn getExitStatus(self: *const Conn) ?u32 {
        const code = self.exit_status.load(.acquire);
        if (code == std.math.maxInt(u64)) return null;
        return @intCast(code);
    }

    pub fn setKeepalive(self: *Conn, interval_s: u32, count_max: u32) void {
        self.keepalive_interval = interval_s;
        self.keepalive_count_max = if (count_max == 0) 3 else count_max;
        self.last_keepalive = Io.Clock.awake.now(self.io).nanoseconds;
    }

    pub fn setPidFile(self: *Conn, path: []const u8) !void {
        const next = try self.alloc.dupe(u8, path);
        if (self.pid_file) |p| self.alloc.free(p);
        self.pid_file = next;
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

test "sftp chunk negotiation respects packet and server limits" {
    try std.testing.expectEqual(sftp_chunk_size, sftp_client.negotiatedSftpChunk(0, 34000));
    try std.testing.expectEqual(@as(usize, 34000 - 512), sftp_client.negotiatedSftpChunk(261120, 34000));
    try std.testing.expectEqual(@as(usize, 261120), sftp_client.negotiatedSftpChunk(261120, 262144));
    try std.testing.expectEqual(@as(usize, 256 * 1024 - 64), sftp_client.negotiatedSftpChunk(1024 * 1024, 1024 * 1024));
    // 恶意服务器把 max_read/write 报成 1 时，流水线深度也不能变成数百万。
    try std.testing.expect(sftp_client.sftpPipelineDepth(1) <= 256);
}

test "algorithm negotiation picks client preference" {
    try std.testing.expectEqualStrings("curve25519-sha256", conn_auth.firstCommon(&conn_auth.kex_algs, "curve25519-sha256,diffie-hellman-group14-sha256").?);
    try std.testing.expect(conn_auth.firstCommon(&conn_auth.cipher_algs, "aes256-ctr") == null);
}
