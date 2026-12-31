//! SSH 密钥交换与认证（从 conn.zig 拆出）。

const std = @import("std");
const Io = std.Io;
const crypto = std.crypto;
const Sha256 = crypto.hash.sha2.Sha256;
const X25519 = crypto.dh.X25519;
const wire = @import("wire.zig");
const keys = @import("keys.zig");
const conn_mod = @import("conn.zig");
const Conn = conn_mod.Conn;
const Msg = conn_mod.Msg;

fn packet(self: *Conn, typ: u8, body: []const u8) !void {
    return self.packet(typ, body);
}
fn readPacket(self: *Conn, payload: *std.ArrayList(u8)) !u8 {
    return self.readPacket(payload);
}
fn readAuthReply(self: *Conn, payload: *std.ArrayList(u8)) !u8 {
    return self.readAuthReply(payload);
}

pub const kex_algs = [_][]const u8{ "kex-strict-c-v00@openssh.com", "curve25519-sha256" };
pub const hostkey_algs = [_][]const u8{
    // 和 OpenSSH 一样优先证书算法：服务端同时提供证书和裸主机密钥时
    // 应真正验证证书链，而不是悄悄退回裸密钥让 @cert-authority 失效。
    "ssh-ed25519-cert-v01@openssh.com",
    "ssh-ed25519",
    "ecdsa-sha2-nistp256-cert-v01@openssh.com",
    "ecdsa-sha2-nistp256",
    "rsa-sha2-256-cert-v01@openssh.com",
    "rsa-sha2-256",
};
pub const cipher_algs = [_][]const u8{"chacha20-poly1305@openssh.com"};
pub const mac_algs = [_][]const u8{"hmac-sha2-256"};
pub const comp_algs = [_][]const u8{"none"};

pub fn kex(self: *Conn) !void {
    self.setReadTimeout(Conn.setup_timeout_s);
    defer self.clearReadTimeout();
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(self.alloc);

    const i_c = try sendKexInit(self);
    defer self.alloc.free(i_c);

    var saw_unexpected = false;
    while (true) {
        const typ = try readPacket(self, &payload);
        if (typ == Msg.KEXINIT) break;
        if (typ == Msg.DISCONNECT) return error.KexFailed;
        saw_unexpected = true;
    }
    if (saw_unexpected) {
        var c = wire.Cursor.init(payload.items[1..]);
        _ = c.fixed(16) catch {};
        const server_kex = c.string() catch "";
        if (containsName(server_kex, "kex-strict-s-v00@openssh.com") != null)
            return error.ProtocolError;
    }
    try finishKex(self, payload.items, i_c);
}

/// 服务器在会话中发起重协商（例如达到 RekeyLimit 后）。
pub fn rekey(self: *Conn, server_payload: []const u8) !void {
    self.setReadTimeout(Conn.setup_timeout_s);
    defer self.clearReadTimeout();
    const i_c = try sendKexInit(self);
    defer self.alloc.free(i_c);
    try finishKex(self, server_payload, i_c);
}

pub fn sendKexInit(self: *Conn) ![]u8 {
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
    try packet(self, Msg.KEXINIT, w.items());

    // 交换哈希里的 I_C 是完整负载，包含消息类型字节。
    var full = wire.Writer.init(self.alloc);
    defer full.deinit();
    try full.byte(Msg.KEXINIT);
    try full.raw(w.items());
    return full.list.toOwnedSlice(self.alloc);
}

pub fn finishKex(self: *Conn, server_payload: []const u8, i_c: []const u8) !void {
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
    var kp = X25519.KeyPair.generate(self.io);
    var init_body = wire.Writer.init(self.alloc);
    defer init_body.deinit();
    try init_body.string(&kp.public_key);
    try packet(self, Msg.ECDH_INIT, init_body.items());

    const reply_type = try readPacket(self, &payload);
    if (reply_type != Msg.ECDH_REPLY) return error.KexFailed;
    var rc = wire.Cursor.init(payload.items[1..]);
    const k_s = try rc.string();
    const q_s = try rc.string();
    const sig = try rc.string();
    if (q_s.len != 32) return error.KexFailed;

    var shared = X25519.scalarmult(kp.secret_key, q_s[0..32].*) catch return error.KexFailed;
    defer std.crypto.secureZero(u8, &shared);
    std.crypto.secureZero(u8, std.mem.asBytes(&kp.secret_key));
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
    defer {
        std.crypto.secureZero(u8, c2s);
        self.alloc.free(c2s);
    }
    const s2c = try deriveKey(self.alloc, &shared, &h, &self.session_id, 'D', 64);
    defer {
        std.crypto.secureZero(u8, s2c);
        self.alloc.free(s2c);
    }

    try packet(self, Msg.NEWKEYS, &.{});
    const nk = try readPacket(self, &payload);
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
    try packet(self, Msg.SERVICE_REQUEST, body.items());

    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(self.alloc);
    const typ = try readAuthReply(self, &payload);
    if (typ != Msg.SERVICE_ACCEPT) return error.AuthFailed;
}

pub fn recordAuthFailure(self: *Conn, body: []const u8) void {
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
    try packet(self, Msg.USERAUTH_REQUEST, w.items());

    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(self.alloc);
    const typ = try readAuthReply(self, &payload);
    switch (typ) {
        Msg.USERAUTH_SUCCESS => return true,
        Msg.USERAUTH_FAILURE => {
            recordAuthFailure(self, payload.items[1..]);
            return false;
        },
        else => return error.AuthFailed,
    }
}

pub fn kbdNeedsPrompt(self: *const Conn) bool {
    return self.kbd_needs_prompt;
}

pub fn userauthRequest(self: *Conn, body: []const u8) !void {
    try packet(self, Msg.USERAUTH_REQUEST, body);
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(self.alloc);
    const typ = try readAuthReply(self, &payload);
    switch (typ) {
        Msg.USERAUTH_SUCCESS => return,
        Msg.USERAUTH_FAILURE => {
            recordAuthFailure(self, payload.items[1..]);
            return error.AuthRejected;
        },
        else => return error.AuthFailed,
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
    defer {
        std.crypto.secureZero(u8, w.list.allocatedSlice());
        w.deinit();
    }
    try w.string(user);
    try w.string("ssh-connection");
    try w.string("password");
    try w.boolean(false);
    try w.string(password);
    try packet(self, Msg.USERAUTH_REQUEST, w.items());

    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(self.alloc);
    while (true) {
        const typ = try readAuthReply(self, &payload);
        switch (typ) {
            Msg.USERAUTH_SUCCESS => return,
            Msg.USERAUTH_FAILURE => {
                recordAuthFailure(self, payload.items[1..]);
                return error.AuthRejected;
            },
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
                try packet(self, Msg.USERAUTH_REQUEST, w.items());
            },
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
    try authPublicKeyBlob(self, user, key.blob, sig_algo, sig_algo, &ctx, SelfSignCtx.sign);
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
    try packet(self, Msg.USERAUTH_REQUEST, probe.items());

    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(self.alloc);
    const probe_reply = try readAuthReply(self, &payload);
    switch (probe_reply) {
        Msg.USERAUTH_FAILURE => {
            recordAuthFailure(self, payload.items[1..]);
            return error.AuthRejected;
        },
        Msg.USERAUTH_PK_OK => {},
        else => return error.AuthFailed,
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
    try userauthRequest(self, req.items());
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
    try authPublicKeyBlob(self, user, cert_blob, cert_type, sig_algo, &sctx, SelfSignCtx.sign);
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
    try packet(self, Msg.USERAUTH_REQUEST, w.items());

    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(self.alloc);
    var prompt_index: u32 = 0;
    while (true) {
        const typ = try readAuthReply(self, &payload);
        switch (typ) {
            Msg.USERAUTH_SUCCESS => return,
            Msg.USERAUTH_FAILURE => {
                recordAuthFailure(self, payload.items[1..]);
                return error.AuthRejected;
            },
            Msg.USERAUTH_INFO_REQUEST => {
                var rc = wire.Cursor.init(payload.items[1..]);
                const name = try rc.string();
                const instruction = try rc.string();
                _ = try rc.string(); // language
                const count = try rc.u32be();
                var resp = wire.Writer.init(self.alloc);
                defer {
                    std.crypto.secureZero(u8, resp.list.allocatedSlice());
                    resp.deinit();
                }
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
                try packet(self, Msg.USERAUTH_INFO_RESPONSE, resp.items());
            },
            else => return error.AuthFailed,
        }
    }
}

pub fn isCertAlgo(algo: []const u8) bool {
    return std.mem.endsWith(u8, algo, "-cert-v01@openssh.com");
}

pub fn isSecretPrompt(prompt: []const u8) bool {
    return containsIgnoreCase(prompt, "password") or
        containsIgnoreCase(prompt, "passphrase") or
        std.mem.indexOf(u8, prompt, "密码") != null or
        std.mem.indexOf(u8, prompt, "口令") != null;
}

pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return needle.len == 0;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

pub fn containsName(list: []const u8, name: []const u8) ?void {
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |item| {
        if (std.mem.eql(u8, item, name)) return {};
    }
    return null;
}

pub fn firstCommon(ours: []const []const u8, server: []const u8) ?[]const u8 {
    for (ours) |candidate| {
        if (containsName(server, candidate) != null) return candidate;
    }
    return null;
}

pub fn deriveKey(alloc: std.mem.Allocator, shared: []const u8, h: []const u8, session_id: []const u8, letter: u8, want: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try appendHash(&out, alloc, shared, h, &.{letter}, session_id);
    while (out.items.len < want) {
        // 后续块：HASH(K || H || 已生成的全部密钥)
        try appendHash(&out, alloc, shared, h, out.items, &.{});
    }
    return out.toOwnedSlice(alloc);
}

pub fn appendHash(out: *std.ArrayList(u8), alloc: std.mem.Allocator, shared: []const u8, h: []const u8, suffix: []const u8, session_id: []const u8) !void {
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
