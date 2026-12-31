const std = @import("std");
const http = std.http;
const net = std.Io.net;
const Io = std.Io;
const session = @import("../session_manager.zig");
const ssh_client = @import("../ssh/client.zig");
const pty = @import("../pty.zig");
const Manager = session.Manager;
const Attachment = session.Attachment;

pub const Control = struct {
    t: []const u8 = "",
    cols: ?u16 = null,
    rows: ?u16 = null,
    password: ?[]const u8 = null,
    accept: ?bool = null,
    host: ?[]const u8 = null,
    user: ?[]const u8 = null,
    fingerprint: ?[]const u8 = null,
    changed: ?bool = null,
};

/// 解析一条控制消息。分配只发生在调用方提供的栈缓冲里，消息用完即弃。
pub fn parseControl(scratch: []u8, data: []const u8) !Control {
    var fba: std.heap.FixedBufferAllocator = .init(scratch);
    return std.json.parseFromSliceLeaky(Control, fba.allocator(), data, .{ .ignore_unknown_fields = true });
}

/// 远程连接的第一帧：{"t":"password","password":"..."}。密钥认证传空字符串。
fn readPassword(ws: *http.Server.WebSocket, scratch: []u8, out: []u8) ![]const u8 {
    // 浏览器可能在密码帧前后发 resize 等控制帧；跳过它们，别把连接搞失败。
    while (true) {
        const msg = ws.readSmallMessage() catch return error.PasswordMissing;
        if (msg.opcode != .text) continue;
        const control = parseControl(scratch, msg.data) catch continue;
        if (!std.mem.eql(u8, control.t, "password")) continue;
        const pw = control.password orelse "";
        // parseControl 对无转义字符串返回 ws 输入缓冲里的切片；后续读
        // (例如主机密钥确认) 会覆盖它，所以这里必须复制出来。
        if (pw.len > out.len) return error.PasswordMissing;
        @memcpy(out[0..pw.len], pw);
        return out[0..pw.len];
    }
}

const WsPrompt = struct {
    ws: *http.Server.WebSocket,
    scratch: [1024]u8 = undefined,
    pw: [4096]u8 = undefined,
    newpw: [4096]u8 = undefined,

    fn sendJson(self: *WsPrompt, comptime T: type, value: T) bool {
        var buf: [2048]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        std.json.Stringify.value(value, .{}, &w) catch return false;
        self.ws.writeMessage(w.buffered(), .text) catch return false;
        return true;
    }

    fn hostKey(ctx: *anyopaque, host: []const u8, fingerprint: []const u8, changed: bool) bool {
        const self: *WsPrompt = @ptrCast(@alignCast(ctx));
        const Payload = struct {
            t: []const u8 = "hostkey",
            host: []const u8,
            fingerprint: []const u8,
            changed: bool,
        };
        if (!self.sendJson(Payload, Payload{ .host = host, .fingerprint = fingerprint, .changed = changed })) return false;
        while (true) {
            const msg = self.ws.readSmallMessage() catch return false;
            if (msg.opcode != .text) continue;
            const control = parseControl(&self.scratch, msg.data) catch continue;
            if (control.accept) |accept| return accept;
        }
    }

    fn passphrase(ctx: *anyopaque, path: []const u8) ?[]const u8 {
        const self: *WsPrompt = @ptrCast(@alignCast(ctx));
        const Payload = struct {
            t: []const u8 = "authprompt",
            kind: []const u8 = "passphrase",
            path: []const u8,
        };
        if (!self.sendJson(Payload, Payload{ .path = path })) return null;
        while (true) {
            const msg = self.ws.readSmallMessage() catch return null;
            if (msg.opcode != .text) continue;
            const control = parseControl(&self.scratch, msg.data) catch continue;
            if (!std.mem.eql(u8, control.t, "password")) continue;
            const pw = control.password orelse continue;
            if (pw.len > self.pw.len) return null;
            @memcpy(self.pw[0..pw.len], pw);
            return self.pw[0..pw.len];
        }
    }

    fn password(ctx: *anyopaque, host: []const u8, user: []const u8, proxy: bool) ?[]const u8 {
        const self: *WsPrompt = @ptrCast(@alignCast(ctx));
        const Payload = struct {
            t: []const u8 = "authprompt",
            host: []const u8,
            user: []const u8,
            jump: bool = false,
        };
        if (!self.sendJson(Payload, Payload{ .host = host, .user = user, .jump = proxy })) return null;
        while (true) {
            const msg = self.ws.readSmallMessage() catch return null;
            if (msg.opcode != .text) continue;
            const control = parseControl(&self.scratch, msg.data) catch continue;
            if (!std.mem.eql(u8, control.t, "password")) continue;
            const pw = control.password orelse continue;
            if (pw.len > self.pw.len) return null;
            @memcpy(self.pw[0..pw.len], pw);
            return self.pw[0..pw.len];
        }
    }

    fn newPassword(ctx: *anyopaque, prompt: []const u8) ?[]const u8 {
        const self: *WsPrompt = @ptrCast(@alignCast(ctx));
        const Payload = struct {
            t: []const u8 = "authprompt",
            kind: []const u8 = "newpassword",
            prompt: []const u8,
        };
        if (!self.sendJson(Payload, Payload{ .prompt = prompt })) return null;
        while (true) {
            const msg = self.ws.readSmallMessage() catch return null;
            if (msg.opcode != .text) continue;
            const control = parseControl(&self.scratch, msg.data) catch continue;
            if (!std.mem.eql(u8, control.t, "password")) continue;
            const pw = control.password orelse continue;
            if (pw.len > self.newpw.len) return null;
            @memcpy(self.newpw[0..pw.len], pw);
            return self.newpw[0..pw.len];
        }
    }

    fn keyboard(
        ctx: *anyopaque,
        index: u32,
        name: []const u8,
        instruction: []const u8,
        prompt: []const u8,
        echo: bool,
    ) ?[]const u8 {
        const self: *WsPrompt = @ptrCast(@alignCast(ctx));
        const Payload = struct {
            t: []const u8 = "authprompt",
            kind: []const u8 = "keyboard",
            index: u32,
            name: []const u8,
            instruction: []const u8,
            prompt: []const u8,
            echo: bool,
        };
        if (!self.sendJson(Payload, Payload{
            .index = index,
            .name = name,
            .instruction = instruction,
            .prompt = prompt,
            .echo = echo,
        })) return null;
        while (true) {
            const msg = self.ws.readSmallMessage() catch return null;
            if (msg.opcode != .text) continue;
            const control = parseControl(&self.scratch, msg.data) catch continue;
            if (!std.mem.eql(u8, control.t, "password")) continue;
            const pw = control.password orelse continue;
            if (pw.len > self.pw.len) return null;
            @memcpy(self.pw[0..pw.len], pw);
            return self.pw[0..pw.len];
        }
    }
};

/// 接管一条已升级的 WebSocket：attach 到会话、转发输入与 resize，断开时 detach。
pub fn serve(
    io: Io,
    manager: *Manager,
    ws: *http.Server.WebSocket,
    stream: *const net.Stream,
    auth_session: [16]u8,
    session_id: ?[16]u8,
    offset: u64,
    ssh_target: ?[]const u8,
    remote_only: bool,
    size: ?session.Size,
) !void {
    var att: Attachment = .{
        .io = io,
        .gpa = manager.gpa,
        .ws = ws,
        .stream = stream,
        .auth_session = auth_session,
    };
    // 先启动写线程：attach 的 hello/回放也走队列，attach 本身不必等 socket。
    try att.startWriter();
    defer att.stopWriter();
    // 握手后的等待阶段（读密码、SSH 握手/主机密钥确认）也要受登录会话
    // 注销/过期约束；和已 attach 的会话一样在 Manager 里登记。
    try manager.registerPending(&att);
    defer manager.unregisterPending(&att);

    // 远程连接要先读密码帧。升级响应还在缓冲里没 flush 时，浏览器不会触发
    // onopen，也就不会发密码，双方会一直等到超时。
    try ws.flush();

    const attach_result = blk: {
        if (ssh_target) |target| {
            if (session_id != null) break :blk error.InvalidSshParams;
            // 远程连接只有一次握手：第一帧必须带密码（密钥认证传空字符串）。
            var password_scratch: [8192]u8 = undefined;
            var password_buf: [8192]u8 = undefined;
            defer std.crypto.secureZero(u8, &password_scratch);
            defer std.crypto.secureZero(u8, &password_buf);
            const password = readPassword(ws, &password_scratch, &password_buf) catch break :blk error.InvalidSshParams;
            var prompt = WsPrompt{ .ws = ws };
            defer {
                std.crypto.secureZero(u8, &prompt.scratch);
                std.crypto.secureZero(u8, &prompt.pw);
                std.crypto.secureZero(u8, &prompt.newpw);
            }
            const iface = ssh_client.Prompt{
                .ctx = &prompt,
                .hostKey = WsPrompt.hostKey,
                .password = WsPrompt.password,
                .passphrase = WsPrompt.passphrase,
                .keyboard = WsPrompt.keyboard,
                .new_password = WsPrompt.newPassword,
            };
            const conn = ssh_client.establish(
                io,
                manager.gpa,
                manager.cfg.environ,
                .{ .alias = target },
                iface,
                if (password.len > 0) password else null,
            ) catch |err| break :blk err;
            manager.attachRemote(&att, conn, offset) catch |err| {
                // attachRemote 接管 conn 所有权，失败路径由它负责销毁。
                break :blk err;
            };
            break :blk {};
        }
        break :blk manager.attach(
            &att,
            session_id,
            offset,
            if (remote_only) .remote else .local,
            size,
        );
    };
    // attach（无论成功失败）后就不再是 pending：成功时已进入 sessions 列表，
    // 失败时直接返回。之后的注销由 revokeSessions 通过 sessions/retiring 处理。
    manager.unregisterPending(&att);
    attach_result catch |err| {
        const body = switch (err) {
            error.HostKeyRejected, error.HostKeyChanged => "{\"t\":\"error\",\"reason\":\"hostkey_rejected\"}",
            error.NoIdentity, error.AuthFailed => "{\"t\":\"error\",\"reason\":\"auth_failed\"}",
            error.ConnectFailed => "{\"t\":\"error\",\"reason\":\"connect_failed\"}",
            error.KexFailed, error.KexAlgorithmMismatch => "{\"t\":\"error\",\"reason\":\"ssh_kex_failed\"}",
            error.ChannelFailed => "{\"t\":\"error\",\"reason\":\"ssh_channel_failed\"}",
            error.UnsupportedKeyword, error.UnsupportedMatch => "{\"t\":\"error\",\"reason\":\"ssh_config_unsupported\"}",
            error.TooManySessions => "{\"t\":\"error\",\"reason\":\"too_many_sessions\"}",
            error.SessionBusy => "{\"t\":\"error\",\"reason\":\"session_busy\"}",
            error.PtySpawnFailed => "{\"t\":\"error\",\"reason\":\"pty_failed\"}",
            error.SshUnavailable => "{\"t\":\"error\",\"reason\":\"ssh_unavailable\"}",
            error.RemoteSessionExpired => "{\"t\":\"error\",\"reason\":\"remote_session_expired\"}",
            error.Unauthorized => "{\"t\":\"error\",\"reason\":\"unauthorized\"}",
            else => if (ssh_target != null)
                "{\"t\":\"error\",\"reason\":\"ssh_failed\"}"
            else
                "{\"t\":\"error\"}",
        };
        att.dropQueued();
        // writerLoop 可能正拿着 send_mutex 写队列里的帧；错误帧必须排队，
        // 否则两个线程会同时写同一个 WebSocket/Wirer。
        att.send_mutex.lockUncancelable(io);
        ws.writeMessage(body, .text) catch {};
        att.send_mutex.unlock(io);
        return err;
    };
    defer manager.detach(&att);

    // 控制消息都很小，用固定栈缓冲解析，避免每条心跳都走 page_allocator。
    var control_scratch: [1024]u8 = undefined;
    defer std.crypto.secureZero(u8, &control_scratch);

    while (true) {
        const msg = ws.readSmallMessage() catch return;
        // 注销/接管/认证过期后 socket 可能还有已经读出的消息；不能再让它
        // 写入共享 PTY，否则旧前端仍能向新前端正在使用的 shell 注入输入。
        if (!att.alive.load(.acquire)) return;
        switch (msg.opcode) {
            .ping => att.sendRaw(msg.data, .pong) catch return,
            .binary => {
                const s = att.session orelse return;
                pty.writeAll(s.masterSnapshot(), msg.data) catch return;
            },
            .text => {
                const control = parseControl(&control_scratch, msg.data) catch continue;
                if (std.mem.eql(u8, control.t, "close")) {
                    manager.destroyAttached(&att);
                    return;
                }
                if (std.mem.eql(u8, control.t, "ping")) {
                    // 应用层心跳：空终端没有输出，靠它确认连接还活着。
                    att.sendText("{\"t\":\"pong\"}") catch return;
                    continue;
                }
                if (std.mem.eql(u8, control.t, "cwd")) {
                    const s = att.session orelse return;
                    if (s.remote) |r| r.refresh_cwd(r.ctx);
                    session.refreshCwd(s, true);
                    continue;
                }
                if (std.mem.eql(u8, control.t, "resize")) {
                    const s = att.session orelse return;
                    const cols = control.cols orelse continue;
                    const rows = control.rows orelse continue;
                    if (cols < 2 or rows < 1) continue;
                    // 远程 SSH 会话的“PTY”在对面，pty.resize(s.master) 只会
                    // 改本地 socketpair；必须发 SSH window-change，否则远端一
                    // 直停在建立时的 80x24，ps 等命令按 80 列截断。
                    if (s.remote) |r| {
                        r.resize(r.ctx, cols, rows);
                    } else {
                        s.mutex.lockUncancelable(io);
                        pty.resize(s.master, cols, rows);
                        s.mutex.unlock(io);
                    }
                }
            },
            else => return,
        }
    }
}

test "control message parsing" {
    var scratch: [1024]u8 = undefined;
    const parsed = try parseControl(&scratch,
        \\{"t":"resize","cols":120,"rows":40}
    );
    try std.testing.expectEqualStrings("resize", parsed.t);
    try std.testing.expectEqual(@as(?u16, 120), parsed.cols);
    try std.testing.expectEqual(@as(?u16, 40), parsed.rows);
}

test "password control parsing" {
    var scratch: [1024]u8 = undefined;
    const parsed = try parseControl(&scratch,
        \\{"t":"password","password":"p@ss word"}
    );
    try std.testing.expectEqualStrings("password", parsed.t);
    try std.testing.expectEqualStrings("p@ss word", parsed.password.?);
}

test "unknown control fields are ignored" {
    var scratch: [1024]u8 = undefined;
    const parsed = try parseControl(&scratch,
        \\{"t":"ping","extra":true}
    );
    try std.testing.expectEqualStrings("ping", parsed.t);
}
