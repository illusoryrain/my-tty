//! 建立一条可用的远程终端连接：解析 ssh_config、核对 known_hosts、认证、
//! 打开 PTY 通道。

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const file_io = @import("../file_io.zig");
const log = @import("../log.zig");
const pty = @import("../pty.zig");
const platform = @import("../platform.zig");
const conn_mod = @import("conn.zig");
const config = @import("config.zig");
const known_hosts = @import("known_hosts.zig");
const keys = @import("keys.zig");
const agent_mod = @import("agent.zig");

pub const Prompt = struct {
    ctx: *anyopaque,
    /// 未知/变化的主机密钥。返回 true 表示接受（未知时会被写入 known_hosts）。
    hostKey: *const fn (ctx: *anyopaque, host: []const u8, fingerprint: []const u8, changed: bool) bool,
    /// 需要密码时调用；返回 null 表示用户取消。proxy 为 true 表示这是 ProxyJump 跳板机。
    password: *const fn (ctx: *anyopaque, host: []const u8, user: []const u8, proxy: bool) ?[]const u8,
    /// 加密私钥的 passphrase；返回 null 表示跳过这把密钥。
    passphrase: *const fn (ctx: *anyopaque, path: []const u8) ?[]const u8,
    /// keyboard-interactive 的额外提示（OTP 等）；为空时所有提示都用密码回答。
    keyboard: ?conn_mod.Conn.KeyboardAsk = null,
    /// 密码过期时设置新密码。
    new_password: ?conn_mod.Conn.NewPasswordAsk = null,
};

pub const Options = struct {
    alias: []const u8,
    term: []const u8 = "xterm-256color",
    cols: u16 = 80,
    rows: u16 = 24,
};

/// 建立连接并返回已经打开 PTY 通道的 Conn。调用方负责 start/loop。
pub fn establish(
    io: Io,
    alloc: std.mem.Allocator,
    environ: std.process.Environ,
    opts: Options,
    prompt: Prompt,
    password_hint: ?[]const u8,
) anyerror!*conn_mod.Conn {
    const c = try openAuthed(io, alloc, environ, opts.alias, prompt, password_hint, 0, null, null);
    errdefer {
        const a = c.alloc;
        c.deinit();
        a.destroy(c);
    }
    try openTerminalWithCwd(c, opts.term, opts.cols, opts.rows);
    return c;
}

const JumpTarget = struct {
    alias: []const u8,
    /// ProxyJump 里显式写了 user@ 时覆盖配置里的 User。
    user: ?[]const u8 = null,
    /// 显式写了 :port 时覆盖配置里的 Port。
    port: ?u16 = null,
};

pub fn parseJump(arena: std.mem.Allocator, value: []const u8) !JumpTarget {
    var rest = value;
    // 多级跳板用逗号分隔；这里只取第一级，后续由它的配置继续递归。
    if (std.mem.indexOfScalar(u8, rest, ',')) |i| rest = rest[0..i];
    var alias = rest;
    var user: ?[]const u8 = null;
    if (std.mem.indexOfScalar(u8, alias, '@')) |i| {
        if (i > 0) user = try arena.dupe(u8, alias[0..i]);
        alias = alias[i + 1 ..];
    }
    var port: ?u16 = null;
    if (alias.len > 0 and alias[0] == '[') {
        // [::1]:2222 / [2001:db8::1]：配置名和 dial 都使用去掉方括号的地址。
        const close = std.mem.indexOfScalar(u8, alias, ']') orelse return error.InvalidProxyJump;
        if (close + 1 < alias.len) {
            if (alias[close + 1] != ':') return error.InvalidProxyJump;
            port = std.fmt.parseInt(u16, alias[close + 2 ..], 10) catch
                return error.InvalidProxyJump;
        }
        alias = alias[1..close];
    } else if (std.mem.count(u8, alias, ":") == 1) {
        // 只有一个冒号才可能是 host:port；裸 IPv6 地址里的多个冒号不是端口。
        if (std.mem.lastIndexOfScalar(u8, alias, ':')) |i| {
            port = std.fmt.parseInt(u16, alias[i + 1 ..], 10) catch
                return error.InvalidProxyJump;
            alias = alias[0..i];
        }
    }
    if (alias.len == 0) return error.InvalidProxyJump;
    return .{ .alias = try arena.dupe(u8, alias), .user = user, .port = port };
}

/// 只做连接、主机密钥校验与认证，不打开终端；ProxyJump 递归使用。
fn openAuthed(
    io: Io,
    alloc: std.mem.Allocator,
    environ: std.process.Environ,
    alias: []const u8,
    prompt: Prompt,
    password_hint: ?[]const u8,
    depth: u8,
    user_override: ?[]const u8,
    port_override: ?u16,
) anyerror!*conn_mod.Conn {
    if (depth > 4) return error.ProxyChainTooDeep;
    var cfg = try config.resolve(io, alloc, environ, alias);
    defer cfg.deinit();
    const port: u16 = port_override orelse cfg.port;
    const user: []const u8 = user_override orelse cfg.user;

    const c = try alloc.create(conn_mod.Conn);
    errdefer alloc.destroy(c);

    var jump: ?*conn_mod.Conn = null;
    var jump_thread: ?std.Thread = null;
    errdefer if (jump) |j| {
        j.stop();
        if (jump_thread) |t| t.join();
        const a = j.alloc;
        j.deinit();
        a.destroy(j);
    };

    if (cfg.proxy_jump) |pj| {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const target = try parseJump(arena_state.allocator(), pj);
        // 目标主机的密码不能复用到跳板机；跳板机的凭据另行提示或走密钥/agent。
        const j = try openAuthed(io, alloc, environ, target.alias, prompt, null, depth + 1, target.user, target.port);
        // 交给 errdefer 管理，失败路径不会泄漏跳板连接。
        jump = j;
        _ = j.openDirectTcpip(cfg.host_name, port) catch return error.ConnectFailed;
        const fd = try j.start();
        const th = std.Thread.spawn(.{}, conn_mod.Conn.loop, .{j}) catch |err| {
            pty.closeHandle(fd);
            return err;
        };
        jump_thread = th;
        const bridged = conn_mod.Conn.connectVia(
            alloc,
            io,
            cfg.host_name,
            @import("transport.zig").Transport.fromFd(io, alloc, fd),
        ) catch return error.ConnectFailed;
        c.* = bridged;
        c.jump = j;
        c.jump_thread = th;
        // 所有权已转移给 c，避免 errdefer 重复销毁。
        jump = null;
        jump_thread = null;
    } else {
        c.* = conn_mod.Conn.connect(alloc, io, cfg.host_name, port, cfg.connect_timeout) catch return error.ConnectFailed;
    }
    errdefer c.deinit();

    if (cfg.host_key_alias) |key_alias| c.cert_host_name = try alloc.dupe(u8, key_alias);
    try c.kex();
    try verifyHostKey(io, alloc, environ, &cfg, c, prompt, port);
    try c.service();

    const authed = try authenticate(io, alloc, environ, &cfg, c, user, password_hint, prompt, true, depth > 0);
    if (!authed) return error.AuthFailed;
    c.setKeepalive(cfg.server_alive_interval, cfg.server_alive_count_max);

    jump = null;
    jump_thread = null;
    return c;
}

const AuthOutcome = enum { success, rejected, partial };

const AuthMethod = enum {
    password,
    publickey,
    keyboard,

    fn wireName(self: AuthMethod) []const u8 {
        return switch (self) {
            .password => "password",
            .publickey => "publickey",
            .keyboard => "keyboard-interactive",
        };
    }
};

const AuthProgress = struct {
    password: bool = false,
    keys: bool = false,
    keyboard: bool = false,

    fn used(self: AuthProgress, method: AuthMethod) bool {
        return switch (method) {
            .password => self.password,
            .publickey => self.keys,
            .keyboard => self.keyboard,
        };
    }

    fn mark(self: *AuthProgress, method: AuthMethod) void {
        switch (method) {
            .password => self.password = true,
            .publickey => self.keys = true,
            .keyboard => self.keyboard = true,
        }
    }

    fn reset(self: *AuthProgress) void {
        self.* = .{};
    }
};

const password_order = [_]AuthMethod{ .password, .keyboard, .publickey };
const key_order = [_]AuthMethod{ .publickey, .keyboard, .password };

/// 按服务器 name-list 指定的顺序完成认证。partial success 表示一个因子已通过，
/// 列表已换成下一个因子；这里只做列表里的方法，不会把几种认证各盲试一遍。
fn authenticate(
    io: Io,
    alloc: std.mem.Allocator,
    environ: std.process.Environ,
    cfg: *const config.Resolved,
    c: *conn_mod.Conn,
    user: []const u8,
    password_hint: ?[]const u8,
    prompt: Prompt,
    allow_prompt: bool,
    is_proxy: bool,
) !bool {
    if (try c.beginAuth(user)) return true;

    var password = password_hint;
    var progress: AuthProgress = .{};
    var partial_rounds: u8 = 0;

    while (true) {
        const methods = c.authMethods();
        const order = if (password_hint != null) password_order else key_order;
        // 少数服务器（或隐藏认证方式的设备）在 method=none 时不返回方法列表。
        // 这时不能直接放弃，否则永远不会发送密码；按本地优先顺序试一遍。
        const listed = methods.len > 0;

        var choice: ?AuthMethod = null;
        for (order) |candidate| {
            if (!progress.used(candidate) and (!listed or containsMethod(methods, candidate.wireName()))) {
                choice = candidate;
                break;
            }
        }
        const method = choice orelse return false;

        const outcome = switch (method) {
            .password => blk: {
                progress.mark(.password);
                if (password == null) {
                    if (!allow_prompt) return error.AuthPromptRequired;
                    password = prompt.password(prompt.ctx, cfg.host_name, user, is_proxy) orelse return false;
                }
                break :blk try passwordOnce(c, user, password.?, prompt);
            },
            .publickey => blk: {
                progress.mark(.publickey);
                break :blk try authenticateIdentities(io, alloc, environ, cfg, c, user, prompt);
            },
            .keyboard => blk: {
                progress.mark(.keyboard);
                break :blk try keyboardOnce(c, user, password, prompt);
            },
        };

        // 成功结束；rejected 表示这个方法已排除，下一轮选列表里剩下的方法。
        if (outcome == .success) return true;
        // partial 表示服务器接受了一个因子、已换成下一组方法。密码模式会先试
        // password，在 AuthenticationMethods=publickey,password 的服务器上这
        // 一步必然被拒；公钥完成后剩下的 password 必须允许再试一次，否则正确
        // 密码也永远走不到。新一轮因子开始，清空上一轮的“已试过”标记。
        if (outcome == .partial) {
            partial_rounds += 1;
            if (partial_rounds > 8) return false;
            progress.reset();
        }
    }
}

fn containsMethod(methods: []const u8, name: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, methods, ',');
    while (it.next()) |item| {
        if (std.mem.eql(u8, item, name)) return true;
    }
    return false;
}

fn passwordOnce(c: *conn_mod.Conn, user: []const u8, password: []const u8, prompt: Prompt) !AuthOutcome {
    c.authPassword(user, password, prompt.ctx, prompt.new_password) catch |err| switch (err) {
        error.AuthRejected => return if (c.authPartial()) .partial else .rejected,
        else => return err,
    };
    return .success;
}

fn keyboardOnce(c: *conn_mod.Conn, user: []const u8, password: ?[]const u8, prompt: Prompt) !AuthOutcome {
    c.authKeyboard(user, password, prompt.ctx, prompt.keyboard) catch |err| switch (err) {
        error.AuthRejected => return if (c.authPartial()) .partial else .rejected,
        else => return err,
    };
    return .success;
}

fn collectKnownHostsPaths(
    io: Io,
    alloc: std.mem.Allocator,
    environ: std.process.Environ,
    cfg: *const config.Resolved,
    files: *std.ArrayList([]const u8),
) !void {
    if (cfg.user_known_hosts.items.len > 0) {
        for (cfg.user_known_hosts.items) |p| try files.append(alloc, try alloc.dupe(u8, p));
    } else if (!cfg.user_known_hosts_none) {
        const home = pty.resolveHome(io, alloc, environ) catch return error.ConfigUnreadable;
        defer alloc.free(home);
        try files.append(alloc, try std.fmt.allocPrint(alloc, "{s}/.ssh/known_hosts", .{home}));
    }
    if (cfg.global_known_hosts.items.len > 0) {
        for (cfg.global_known_hosts.items) |p| try files.append(alloc, try alloc.dupe(u8, p));
    } else if (!cfg.global_known_hosts_none) {
        if (builtin.os.tag == .windows) {
            const program_data = try platform.environGetAlloc(alloc, environ, "ProgramData") orelse try alloc.dupe(u8, "C:\\ProgramData");
            defer alloc.free(program_data);
            try files.append(alloc, try std.fmt.allocPrint(alloc, "{s}\\ssh\\ssh_known_hosts", .{program_data}));
        } else {
            try files.append(alloc, try alloc.dupe(u8, "/etc/ssh/ssh_known_hosts"));
        }
    }
}

const HostKeyStatus = enum { trusted, unknown, changed, revoked };

/// 按 known_hosts 与 StrictHostKeyChecking 规则判断主机密钥/证书是否可信。
fn evaluateHostKey(
    io: Io,
    alloc: std.mem.Allocator,
    files: []const []const u8,
    name: []const u8,
    port: u16,
    c: *conn_mod.Conn,
    strict: config.Strict,
) HostKeyStatus {
    const verdict = known_hosts.check(io, alloc, files, name, port, c.host_key) catch .unknown;
    if (c.host_ca.len > 0) {
        // @revoked 的钥匙任何情况下都不接受，连 StrictHostKeyChecking=no 也不行。
        if (verdict == .revoked) return .revoked;
        if ((known_hosts.check(io, alloc, files, name, port, c.host_ca) catch .unknown) == .revoked)
            return .revoked;
        if (verdict == .match) return .trusted;
        if (known_hosts.checkAuthority(io, alloc, files, name, port, c.host_ca) catch false)
            return .trusted;
        if (strict == .no) return .trusted;
        return if (verdict == .changed) .changed else .unknown;
    }
    return switch (verdict) {
        .match => .trusted,
        .revoked => .revoked,
        .changed => if (strict == .no) .trusted else .changed,
        .unknown => if (strict == .no) .trusted else .unknown,
    };
}

fn verifyHostKey(
    io: Io,
    alloc: std.mem.Allocator,
    environ: std.process.Environ,
    cfg: *const config.Resolved,
    c: *conn_mod.Conn,
    prompt: Prompt,
    port: u16,
) anyerror!void {
    const name = cfg.host_key_alias orelse cfg.host_name;
    var files: std.ArrayList([]const u8) = .empty;
    defer {
        for (files.items) |p| alloc.free(p);
        files.deinit(alloc);
    }
    try collectKnownHostsPaths(io, alloc, environ, cfg, &files);

    const status = evaluateHostKey(io, alloc, files.items, name, port, c, cfg.strict);
    const is_cert = c.host_ca.len > 0;
    switch (status) {
        .trusted => return,
        .revoked => return error.HostKeyRejected,
        .changed => {
            if (cfg.strict == .yes) return if (is_cert) error.HostKeyRejected else error.HostKeyChanged;
            const blob = if (is_cert) c.host_ca else c.host_key;
            const fp = try keys.fingerprint(alloc, blob);
            defer alloc.free(fp);
            if (!prompt.hostKey(prompt.ctx, cfg.host_name, fp, true))
                return if (is_cert) error.HostKeyRejected else error.HostKeyChanged;
            if (is_cert) {
                appendAuthority(io, alloc, environ, cfg, name, port, c.host_ca) catch |err|
                    log.warn("ssh", "failed to write known_hosts error={t}", .{err});
            } else {
                // 用户确认后必须把新 key 写回去，否则每次连接都会拿旧 key 比对；
                replaceKnownHost(io, alloc, environ, cfg, name, port, c.host_key) catch |err|
                    log.warn("ssh", "failed to update known_hosts error={t}", .{err});
            }
        },
        .unknown => {
            if (cfg.strict == .yes) return error.HostKeyRejected;
            // 证书首次信任写入 CA，因此展示给用户的是 CA 的指纹。
            const blob = if (is_cert) c.host_ca else c.host_key;
            const fp = try keys.fingerprint(alloc, blob);
            defer alloc.free(fp);
            if (!prompt.hostKey(prompt.ctx, cfg.host_name, fp, false)) return error.HostKeyRejected;
            if (is_cert) {
                appendAuthority(io, alloc, environ, cfg, name, port, c.host_ca) catch |err|
                    log.warn("ssh", "failed to write known_hosts error={t}", .{err});
            } else {
                appendKnownHost(io, alloc, environ, cfg, name, port, c.host_key) catch |err|
                    log.warn("ssh", "failed to write known_hosts error={t}", .{err});
            }
        },
    }
}

const KnownHostsAction = enum { append, replace, authority };

fn updateKnownHost(
    io: Io,
    alloc: std.mem.Allocator,
    environ: std.process.Environ,
    cfg: *const config.Resolved,
    name: []const u8,
    port: u16,
    blob: []const u8,
    action: KnownHostsAction,
) !void {
    if (cfg.user_known_hosts.items.len == 0 and cfg.user_known_hosts_none) return;
    const path = if (cfg.user_known_hosts.items.len > 0)
        try alloc.dupe(u8, cfg.user_known_hosts.items[0])
    else blk: {
        const home = pty.resolveHome(io, alloc, environ) catch return error.ConfigUnreadable;
        defer alloc.free(home);
        break :blk try std.fmt.allocPrint(alloc, "{s}/.ssh/known_hosts", .{home});
    };
    defer alloc.free(path);

    switch (action) {
        .append => try known_hosts.append(io, alloc, path, name, port, blob),
        .replace => try known_hosts.replace(io, alloc, path, name, port, blob),
        .authority => try known_hosts.appendAuthority(io, alloc, path, name, port, blob),
    }
}

fn appendKnownHost(
    io: Io,
    alloc: std.mem.Allocator,
    environ: std.process.Environ,
    cfg: *const config.Resolved,
    name: []const u8,
    port: u16,
    blob: []const u8,
) !void {
    return updateKnownHost(io, alloc, environ, cfg, name, port, blob, .append);
}

fn replaceKnownHost(
    io: Io,
    alloc: std.mem.Allocator,
    environ: std.process.Environ,
    cfg: *const config.Resolved,
    name: []const u8,
    port: u16,
    blob: []const u8,
) !void {
    return updateKnownHost(io, alloc, environ, cfg, name, port, blob, .replace);
}

fn appendAuthority(
    io: Io,
    alloc: std.mem.Allocator,
    environ: std.process.Environ,
    cfg: *const config.Resolved,
    name: []const u8,
    port: u16,
    ca_blob: []const u8,
) !void {
    return updateKnownHost(io, alloc, environ, cfg, name, port, ca_blob, .authority);
}

fn authenticateIdentities(
    io: Io,
    alloc: std.mem.Allocator,
    environ: std.process.Environ,
    cfg: *const config.Resolved,
    c: *conn_mod.Conn,
    user: []const u8,
    prompt: Prompt,
) !AuthOutcome {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // agent 身份优先：带 passphrase 的私钥通常都由 agent 持有。
    // IdentitiesOnly=yes 时只允许配置文件明确列出的身份，不能用 agent 里
    // 其它现成的 key。
    if (!cfg.identities_only) {
        const sock_opt = try platform.environGetAlloc(alloc, environ, "SSH_AUTH_SOCK");
        defer if (sock_opt) |s| alloc.free(s);
        const default_pipe: ?[]u8 = if (builtin.os.tag == .windows and sock_opt == null)
            try alloc.dupe(u8, "\\\\.\\pipe\\openssh-ssh-agent")
        else
            null;
        defer if (default_pipe) |p| alloc.free(p);
        if (sock_opt orelse default_pipe) |sock| {
            var ag = agent_mod.Agent.connect(io, alloc, sock) catch null;
            if (ag) |*a| {
                defer a.deinit();
                const ids = a.identities(arena) catch &.{};
                for (ids) |id| {
                    const algo = sigAlgoForBlob(id.blob) orelse continue;
                    const S = struct {
                        a: *agent_mod.Agent,
                        arena: std.mem.Allocator,
                        key_blob: []const u8,
                        rsa: bool,
                        fn sign(ctx: *anyopaque, data: []const u8, _: []const u8) anyerror![]u8 {
                            const s: *@This() = @ptrCast(@alignCast(ctx));
                            return s.a.sign(s.arena, s.key_blob, data, s.rsa);
                        }
                    };
                    var sctx = S{ .a = a, .arena = c.alloc, .key_blob = id.blob, .rsa = std.mem.eql(u8, algo, "rsa-sha2-256") };
                    c.authPublicKeyBlob(user, id.blob, algo, algo, &sctx, S.sign) catch |err| switch (err) {
                        error.AuthRejected => {
                            if (c.authPartial()) return .partial;
                            continue;
                        },
                        else => return err,
                    };
                    return .success;
                }
            }
        }
    }

    // 配置文件里的 IdentityFile；没配置时用 OpenSSH 的默认身份。
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(arena);
    try collectIdentityPaths(arena, io, alloc, environ, cfg, &paths);
    if (cfg.identities_only and paths.items.len == 0) return .rejected;

    for (paths.items) |path| {
        const data = file_io.readAlloc(io, arena, path, true, .limited(1024 * 1024)) catch continue;
        defer std.crypto.secureZero(u8, data);
        const key = keys.parsePrivate(arena, data, null) catch |err| switch (err) {
            error.EncryptedPrivateKey => blk: {
                const pass = prompt.passphrase(prompt.ctx, path) orelse continue;
                break :blk keys.parsePrivate(arena, data, pass) catch continue;
            },
            else => continue,
        };
        switch (try authWithCert(io, arena, cfg, c, user, key, path)) {
            .success => return .success,
            .partial => return .partial,
            .rejected => {},
        }
        c.authPublicKey(user, key) catch |err| switch (err) {
            error.AuthRejected => {
                if (c.authPartial()) return .partial;
                continue;
            },
            else => return err,
        };
        return .success;
    }
    return .rejected;
}

fn noPassphrase(_: *anyopaque, _: []const u8) ?[]const u8 {
    return null;
}

/// 有匹配的用户证书就用证书认证；没有匹配的证书返回 rejected，交给普通公钥。
fn authWithCert(
    io: Io,
    arena: std.mem.Allocator,
    cfg: *const config.Resolved,
    c: *conn_mod.Conn,
    user: []const u8,
    key: keys.PrivateKey,
    key_path: []const u8,
) !AuthOutcome {
    var candidates: std.ArrayList([]const u8) = .empty;
    defer candidates.deinit(arena);
    for (cfg.certificate_files.items) |p| try candidates.append(arena, p);
    const default = std.fmt.allocPrint(arena, "{s}-cert.pub", .{key_path}) catch return .rejected;
    try candidates.append(arena, default);

    for (candidates.items) |path| {
        const data = file_io.readAlloc(io, arena, path, true, .limited(256 * 1024)) catch continue;
        const cert_blob = keys.fileKeyBlob(arena, data) catch continue;
        const embedded = keys.certKeyBlob(arena, cert_blob) catch continue;
        if (!std.mem.eql(u8, embedded, key.blob)) continue;
        c.authPublicKeyCert(user, key, cert_blob) catch |err| switch (err) {
            error.AuthRejected => {
                if (c.authPartial()) return .partial;
                continue;
            },
            else => return err,
        };
        return .success;
    }
    return .rejected;
}

fn sigAlgoForBlob(blob: []const u8) ?[]const u8 {
    var c = @import("wire.zig").Cursor.init(blob);
    const algo = c.string() catch return null;
    if (std.mem.eql(u8, algo, "ssh-ed25519")) return "ssh-ed25519";
    if (std.mem.eql(u8, algo, "ssh-rsa")) return "rsa-sha2-256";
    if (std.mem.eql(u8, algo, "ecdsa-sha2-nistp256")) return "ecdsa-sha2-nistp256";
    return null;
}

fn openTerminalWithCwd(c: *conn_mod.Conn, term: []const u8, cols: u16, rows: u16) !void {
    // 远程 cwd 依赖 SFTP 读 pid 文件，但缺少 SFTP 不能阻断终端本身。
    const home: ?[]u8 = c.sftpRealpath(".") catch null;
    defer if (home) |h| c.alloc.free(h);

    var rand: [16]u8 = undefined;
    c.io.random(&rand);
    const hex = std.fmt.bytesToHex(rand, .lower);
    const inner = try std.fmt.allocPrint(
        c.alloc,
        "umask 077; d=\"${{HOME:-/tmp}}/.cache/my-tty\"; mkdir -p \"$d\" && chmod 700 \"$d\"; printf %s $$ > \"$d/{s}.pid\"; exec \"${{SHELL:-/bin/sh}}\" -l",
        .{hex[0..]},
    );
    defer c.alloc.free(inner);
    const quoted = try shellQuote(c.alloc, inner);
    defer c.alloc.free(quoted);
    // 外层统一用 sh -c：即使远端默认 shell 是 fish/csh，也按 POSIX 语法执行。
    const cmd = try std.fmt.allocPrint(c.alloc, "sh -c {s}", .{quoted});
    defer c.alloc.free(cmd);
    if (home) |h| {
        const pid_path = try std.fmt.allocPrint(c.alloc, "{s}/.cache/my-tty/{s}.pid", .{ h, hex[0..] });
        defer c.alloc.free(pid_path);
        try c.setPidFile(pid_path);
    }
    try c.openTerminalExec(term, cols, rows, cmd);
}

/// 单引号包裹，内部单引号写成 '\''，避免远程 home 里的特殊字符被 shell 解释。
fn shellQuote(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.append(alloc, '\'');
    for (text) |ch| {
        if (ch == '\'') {
            try out.appendSlice(alloc, "'\\''");
        } else {
            try out.append(alloc, ch);
        }
    }
    try out.append(alloc, '\'');
    return out.toOwnedSlice(alloc);
}

pub const Probe = union(enum) {
    ok,
    unknown_host_key,
    changed_host_key,
    revoked_host_key,
    auth_prompt_required,
    auth_interactive_required,
    password_change_required,
    /// 认证已成功，但服务器拒绝 exec（例如只允许交互式 shell）。
    /// 不能把它当成密码失败，否则 UI 会拦住实际终端连接。
    auth_ok_exec_failed,
    /// 配置了 ProxyJump；预检直接连目标会得出错误结论，交给实际连接流程。
    proxy_jump_untested,
    auth_failed: AuthFailure,
    failed: []const u8,
};

pub const AuthFailure = struct {
    methods: [128]u8 = undefined,
    len: usize = 0,
    user: [128]u8 = undefined,
    user_len: usize = 0,
    host: [256]u8 = undefined,
    host_len: usize = 0,

    pub fn allowed(self: *const AuthFailure) []const u8 {
        return self.methods[0..self.len];
    }

    pub fn username(self: *const AuthFailure) []const u8 {
        return self.user[0..self.user_len];
    }

    pub fn hostname(self: *const AuthFailure) []const u8 {
        return self.host[0..self.host_len];
    }
};

const default_identity_names = [_][]const u8{ "id_ed25519", "id_ecdsa", "id_rsa" };

fn collectIdentityPaths(
    arena: std.mem.Allocator,
    io: Io,
    alloc: std.mem.Allocator,
    environ: std.process.Environ,
    cfg: *const config.Resolved,
    paths: *std.ArrayList([]const u8),
) !void {
    for (cfg.identity_files.items) |p| try paths.append(arena, p);
    if (paths.items.len > 0 or cfg.identities_only) return;
    const home = pty.resolveHome(io, alloc, environ) catch return error.ConfigUnreadable;
    defer alloc.free(home);
    for (default_identity_names) |name| {
        try paths.append(arena, try std.fmt.allocPrint(arena, "{s}/.ssh/{s}", .{ home, name }));
    }
}

/// 配置里的身份文件是否有加密私钥；用于 HTTP 测试提示用户去连接流程输口令。
fn hasEncryptedIdentity(
    io: Io,
    alloc: std.mem.Allocator,
    environ: std.process.Environ,
    cfg: *const config.Resolved,
) bool {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(arena);
    collectIdentityPaths(arena, io, alloc, environ, cfg, &paths) catch return false;
    for (paths.items) |path| {
        const data = file_io.readAlloc(io, arena, path, true, .limited(1024 * 1024)) catch continue;
        defer std.crypto.secureZero(u8, data);
        _ = keys.parsePrivate(arena, data, null) catch |err| switch (err) {
            error.EncryptedPrivateKey => return true,
            else => continue,
        };
    }
    return false;
}

/// HTTP 连通性测试：不打开终端，只做到认证 + 远程执行 true。
/// HTTP 请求里没法确认未知主机密钥，这类情况明确返回给界面。
pub fn probe(
    io: Io,
    alloc: std.mem.Allocator,
    environ: std.process.Environ,
    alias: []const u8,
    password: ?[]const u8,
) !Probe {
    var cfg = try config.resolve(io, alloc, environ, alias);
    defer cfg.deinit();

    // 预检没有实现 ProxyJump；直接连目标会在“目标只允许从跳板访问”时误报失败。
    // 让 UI 继续走实际连接流程，那里会建立跳板。
    if (cfg.proxy_jump != null) return .proxy_jump_untested;

    const c = try alloc.create(conn_mod.Conn);
    defer alloc.destroy(c);
    c.* = conn_mod.Conn.connect(alloc, io, cfg.host_name, cfg.port, cfg.connect_timeout) catch return .{ .failed = "连接失败" };
    defer c.deinit();
    if (cfg.host_key_alias) |key_alias| c.cert_host_name = alloc.dupe(u8, key_alias) catch
        return .{ .failed = "密钥交换失败" };
    c.kex() catch return .{ .failed = "密钥交换失败" };

    var files: std.ArrayList([]const u8) = .empty;
    defer {
        for (files.items) |p| alloc.free(p);
        files.deinit(alloc);
    }
    collectKnownHostsPaths(io, alloc, environ, &cfg, &files) catch |err| switch (err) {
        error.ConfigUnreadable => return .{ .failed = "无法读取 ~/.ssh" },
        else => return err,
    };

    const name = cfg.host_key_alias orelse cfg.host_name;
    switch (evaluateHostKey(io, alloc, files.items, name, cfg.port, c, cfg.strict)) {
        .trusted => {},
        .unknown => return .unknown_host_key,
        .changed => return .changed_host_key,
        .revoked => return .revoked_host_key,
    }

    c.service() catch return .{ .failed = "认证服务不可用" };
    const encrypted_identity = password == null and hasEncryptedIdentity(io, alloc, environ, &cfg);
    var probe_ctx: u8 = 0;
    const probe_prompt = Prompt{
        .ctx = &probe_ctx,
        .hostKey = undefined,
        .password = undefined,
        .passphrase = noPassphrase,
    };
    const authed = authenticate(io, alloc, environ, &cfg, c, cfg.user, password, probe_prompt, false, false) catch |err| switch (err) {
        error.PasswordChangeRequired => return .password_change_required,
        error.AuthPromptRequired => return if (encrypted_identity) .auth_prompt_required else .auth_interactive_required,
        else => return .{ .failed = "认证失败" },
    };
    if (!authed) {
        // 密钥模式下，加密私钥需要交互输入口令；HTTP 测试没法弹窗，交给连接流程。
        if (encrypted_identity) return .auth_prompt_required;
        if (c.kbdNeedsPrompt()) return .auth_interactive_required;
        var failure = AuthFailure{};
        const methods = c.authMethods();
        failure.len = @min(methods.len, failure.methods.len);
        @memcpy(failure.methods[0..failure.len], methods[0..failure.len]);
        failure.user_len = @min(cfg.user.len, failure.user.len);
        @memcpy(failure.user[0..failure.user_len], cfg.user[0..failure.user_len]);
        failure.host_len = @min(cfg.host_name.len, failure.host.len);
        @memcpy(failure.host[0..failure.host_len], cfg.host_name[0..failure.host_len]);
        return .{ .auth_failed = failure };
    }

    c.openExec("true") catch return .auth_ok_exec_failed;
    var waited: u32 = 0;
    while (!c.closed and waited < 100) : (waited += 1) {
        c.pumpOnce(100) catch break;
    }
    return .ok;
}
