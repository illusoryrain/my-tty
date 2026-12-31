//! 远程文件 API：与本地 /api/fs/* 同形，操作走会话上的 SFTP 通道。

const std = @import("std");
const http = std.http;
const Allocator = std.mem.Allocator;

const session_mod = @import("../session_manager.zig");
const ssh_session = @import("../ssh/session.zig");
const ssh_conn = @import("../ssh/conn.zig");
const sftp = @import("../ssh/sftp.zig");
const content_hash = @import("../content_hash.zig");
const fs_paths = @import("../fs/paths.zig");
const limits = @import("../fs/limits.zig");
const respond = @import("../fs/api_response.zig");
const query = @import("../fs/query_param.zig");
const http_request = @import("../http_request.zig");

fn parseConn(arena: Allocator, request: *http.Server.Request) !?[16]u8 {
    const text = try query.param(arena, request, "conn");
    if (text.len == 0) return null;
    if (text.len != 32) return null;
    var id: [16]u8 = undefined;
    _ = std.fmt.hexToBytes(&id, text) catch return null;
    return id;
}

fn pathOf(arena: Allocator, request: *http.Server.Request) ![]const u8 {
    const rel = try fs_paths.normalized(arena, try query.param(arena, request, "path"));
    return rel;
}

fn absolutize(arena: Allocator, rel: []const u8) ![]u8 {
    if (rel.len == 0) return arena.dupe(u8, "/");
    return std.fmt.allocPrint(arena, "/{s}", .{rel});
}

pub const Ctx = struct {
    session: *session_mod.Session,
    conn: *ssh_conn.Conn,
};

fn openCtx(
    arena: Allocator,
    manager: *session_mod.Manager,
    auth_session: [16]u8,
    request: *http.Server.Request,
) !?Ctx {
    const id = try parseConn(arena, request) orelse return null;
    const s = manager.acquireSession(id, auth_session) orelse return null;
    return .{
        .session = s,
        .conn = @ptrCast(@alignCast(s.remote.?.ctx)),
    };
}

pub fn handle(
    gpa: Allocator,
    manager: *session_mod.Manager,
    auth_session: [16]u8,
    request: *http.Server.Request,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const target = request.head.target;
    const path = http_request.pathOnly(target);

    if (std.mem.eql(u8, path, "/api/ssh/fs/list")) {
        if (request.head.method != .GET) return respond.fail(request, arena, .method_not_allowed, "method_not_allowed");
        return list(arena, manager, auth_session, request) catch |err| failMapped(request, arena, err);
    }
    if (std.mem.eql(u8, path, "/api/ssh/fs/read")) {
        if (request.head.method != .GET) return respond.fail(request, arena, .method_not_allowed, "method_not_allowed");
        return read(arena, manager, auth_session, request) catch |err| failMapped(request, arena, err);
    }
    if (std.mem.eql(u8, path, "/api/ssh/fs/write")) {
        if (request.head.method != .PUT) return respond.fail(request, arena, .method_not_allowed, "method_not_allowed");
        return write(gpa, arena, manager, auth_session, request) catch |err| failMapped(request, arena, err);
    }
    if (std.mem.eql(u8, path, "/api/ssh/fs/mkdir")) {
        if (request.head.method != .POST) return respond.fail(request, arena, .method_not_allowed, "method_not_allowed");
        return simpleOp(arena, manager, auth_session, request, .mkdir) catch |err| failMapped(request, arena, err);
    }
    if (std.mem.eql(u8, path, "/api/ssh/fs/chmod")) {
        if (request.head.method != .POST) return respond.fail(request, arena, .method_not_allowed, "method_not_allowed");
        return chmod(arena, manager, auth_session, request) catch |err| failMapped(request, arena, err);
    }
    if (std.mem.eql(u8, path, "/api/ssh/fs/rename")) {
        if (request.head.method != .POST) return respond.fail(request, arena, .method_not_allowed, "method_not_allowed");
        return rename(arena, manager, auth_session, request) catch |err| failMapped(request, arena, err);
    }
    if (std.mem.eql(u8, path, "/api/ssh/fs/delete")) {
        if (request.head.method != .DELETE) return respond.fail(request, arena, .method_not_allowed, "method_not_allowed");
        return simpleOp(arena, manager, auth_session, request, .delete) catch |err| failMapped(request, arena, err);
    }
    if (std.mem.eql(u8, path, "/api/ssh/fs/upload")) {
        if (request.head.method != .PUT) return respond.fail(request, arena, .method_not_allowed, "method_not_allowed");
        return upload(arena, manager, auth_session, request) catch |err| failMapped(request, arena, err);
    }
    if (std.mem.eql(u8, path, "/api/ssh/fs/download")) {
        if (request.head.method != .GET) return respond.fail(request, arena, .method_not_allowed, "method_not_allowed");
        return download(arena, manager, auth_session, request) catch |err| switch (err) {
            // 响应流已经开始后再出错不能补发一个 JSON 错误响应；直接让连接
            // 断开，客户端会看到截断的下载。
            error.StreamFailed => return err,
            else => failMapped(request, arena, err),
        };
    }
    return respond.fail(request, arena, .not_found, "not_found");
}

fn kindOf(perms: u32) []const u8 {
    return switch (perms & 0o170000) {
        0o040000 => "directory",
        0o120000 => "sym_link",
        else => "file",
    };
}

const Entry = struct {
    name: []const u8,
    kind: []const u8,
    size: u64,
};

fn list(arena: Allocator, manager: *session_mod.Manager, auth_session: [16]u8, request: *http.Server.Request) !void {
    const ctx = try openCtx(arena, manager, auth_session, request) orelse
        return respond.fail(request, arena, .not_found, "no_remote_session");
    defer manager.releaseSession(ctx.session);

    const rel = try pathOf(arena, request);
    const abs = try absolutize(arena, rel);

    // 多要 3 条：给 "."、".." 和截断判定留余量，避免远端超大目录无限收集。
    var cmd = ssh_session.ListCmd{
        .cmd = .{ .run = ssh_session.ListCmd.run },
        .path = abs,
        .arena = arena,
        .max_entries = limits.max_list_entries + 3,
    };
    try ctx.conn.submit(&cmd.cmd);

    var entries: std.ArrayList(Entry) = .empty;
    var truncated = false;
    for (cmd.names) |item| {
        if (std.mem.eql(u8, item.filename, ".") or std.mem.eql(u8, item.filename, "..")) continue;
        if (!std.unicode.utf8ValidateSlice(item.filename)) {
            truncated = true;
            continue;
        }
        if (entries.items.len >= limits.max_list_entries) {
            truncated = true;
            break;
        }
        const kind = kindOf(item.attrs.perms);
        try entries.append(arena, .{
            .name = item.filename,
            .kind = kind,
            .size = if (std.mem.eql(u8, kind, "file")) item.attrs.size else 0,
        });
    }
    std.mem.sort(Entry, entries.items, {}, entryLessThan);

    if (entries.items.len > 1024) return respond.respondEntryListStream(request, rel, entries.items, truncated);
    const Payload = struct { path: []const u8, entries: []const Entry, truncated: bool };
    return respond.respondJson(request, arena, .ok, Payload{
        .path = rel,
        .entries = entries.items,
        .truncated = truncated,
    });
}

fn entryLessThan(_: void, a: Entry, b: Entry) bool {
    const a_dir = std.mem.eql(u8, a.kind, "directory");
    const b_dir = std.mem.eql(u8, b.kind, "directory");
    if (a_dir != b_dir) return a_dir;
    return std.mem.lessThan(u8, a.name, b.name);
}

fn read(arena: Allocator, manager: *session_mod.Manager, auth_session: [16]u8, request: *http.Server.Request) !void {
    const ctx = try openCtx(arena, manager, auth_session, request) orelse
        return respond.fail(request, arena, .not_found, "no_remote_session");
    defer manager.releaseSession(ctx.session);

    const rel = try pathOf(arena, request);
    if (rel.len == 0) return respond.fail(request, arena, .bad_request, "invalid_path");
    const abs = try absolutize(arena, rel);

    var stat = ssh_session.StatCmd{ .cmd = .{ .run = ssh_session.StatCmd.run }, .path = abs };
    try ctx.conn.submit(&stat.cmd);
    if (!std.mem.eql(u8, kindOf(stat.attrs.perms), "file"))
        return respond.fail(request, arena, .bad_request, "not_a_file");
    if (stat.attrs.size > limits.max_read)
        return respond.fail(request, arena, .payload_too_large, "file_too_large");

    // 改用 stat 得到的真实文件大小作为读上限：小文件走同步路径，
    // 不会因为传 max_read（1 MiB）而分配整块窗口缓冲、发 16 个流水线 READ。
    var cmd = ssh_session.ReadCmd{ .cmd = .{ .run = ssh_session.ReadCmd.run }, .path = abs, .max = @intCast(stat.attrs.size), .arena = arena };
    try ctx.conn.submit(&cmd.cmd);
    const bytes = cmd.data;

    if (std.mem.indexOfScalar(u8, bytes, 0) != null or !std.unicode.utf8ValidateSlice(bytes))
        return respond.fail(request, arena, .unsupported_media_type, "binary_file");

    const version = content_hash.contentVersion(bytes);
    const Payload = struct { path: []const u8, content: []const u8, size: u64, version: []const u8 };
    return respond.respondJson(request, arena, .ok, Payload{
        .path = rel,
        .content = bytes,
        .size = stat.attrs.size,
        .version = &version,
    });
}

fn readBody(gpa: Allocator, arena: Allocator, request: *http.Server.Request, cap: usize) !?[]const u8 {
    if (request.head.content_length) |len| {
        if (len > cap) {
            try respond.failClose(request, arena, .payload_too_large, "body_too_large");
            return null;
        }
    }
    var body_buf: [4096]u8 = undefined;
    const reader = request.readerExpectContinue(&body_buf) catch {
        try respond.fail(request, arena, .bad_request, "bad_body");
        return null;
    };
    const body = reader.allocRemaining(gpa, .limited(cap)) catch |err| {
        if (err == error.StreamTooLong) {
            try respond.failClose(request, arena, .payload_too_large, "body_too_large");
        } else {
            try respond.failClose(request, arena, .bad_request, "bad_body");
        }
        return null;
    };
    if (!http_request.bodyComplete(request)) {
        gpa.free(body);
        try respond.failClose(request, arena, .bad_request, "bad_body");
        return null;
    }
    return body;
}

const PrepareWriteCmd = struct {
    cmd: ssh_conn.Command,
    path: []const u8,
    base: []const u8,
    max_read: usize,
    arena: Allocator,
    exclusive: bool,
    resolved: []const u8 = &.{},
    mode: u32 = 0o644,
    existing_size: ?u64 = null,

    pub fn run(cmd: *ssh_conn.Command, c: *ssh_conn.Conn) anyerror!void {
        const self: *PrepareWriteCmd = @fieldParentPtr("cmd", cmd);
        const st = c.sftpLstat(self.path) catch |err| switch (err) {
            error.FileNotFound => {
                if (self.exclusive) {
                    self.resolved = self.path;
                    return;
                }
                if (self.base.len > 0) return error.ModifiedOnDisk;
                self.resolved = self.path;
                return;
            },
            else => return err,
        };
        if (self.exclusive) return error.RemoteFileExists;
        const kind = st.perms & 0o170000;
        if (kind == 0o040000) return error.IsDir;
        if (kind == 0o120000) {
            const real = try c.sftpRealpath(self.path);
            defer c.alloc.free(real);
            const target = try c.sftpStat(real);
            const target_kind = target.perms & 0o170000;
            if (target_kind == 0o040000) return error.IsDir;
            if (target_kind != 0o100000) return error.NotRegular;
            self.resolved = try self.arena.dupe(u8, real);
            self.existing_size = target.size;
            if (target.flags & sftp.AttrFlags.PERMISSIONS != 0) self.mode = target.perms & 0o7777;
        } else if (kind == 0o100000) {
            self.resolved = self.path;
            self.existing_size = st.size;
            if (st.flags & sftp.AttrFlags.PERMISSIONS != 0) self.mode = st.perms & 0o7777;
        } else {
            return error.NotRegular;
        }
        if (self.base.len > 0) {
            const size = self.existing_size orelse 0;
            if (size > self.max_read) return error.ModifiedOnDisk;
            const current = c.sftpRead(self.resolved, @intCast(size), self.arena) catch return error.ModifiedOnDisk;
            const version = content_hash.contentVersion(current);
            if (!std.mem.eql(u8, &version, self.base)) return error.ModifiedOnDisk;
        }
    }
};

fn writeTargetError(request: *http.Server.Request, arena: Allocator, err: anyerror) !void {
    return switch (err) {
        error.RemoteFileExists => respond.fail(request, arena, .conflict, "already_exists"),
        error.ModifiedOnDisk => respond.fail(request, arena, .conflict, "modified_on_disk"),
        error.IsDir, error.NotRegular => respond.fail(request, arena, .bad_request, "not_a_file"),
        else => failMapped(request, arena, err),
    };
}

fn write(
    gpa: Allocator,
    arena: Allocator,
    manager: *session_mod.Manager,
    auth_session: [16]u8,
    request: *http.Server.Request,
) !void {
    const ctx = try openCtx(arena, manager, auth_session, request) orelse
        return respond.fail(request, arena, .not_found, "no_remote_session");
    defer manager.releaseSession(ctx.session);

    const rel = try pathOf(arena, request);
    if (rel.len == 0) return respond.fail(request, arena, .bad_request, "invalid_path");
    const base = try query.param(arena, request, "base");
    const exclusive = std.mem.eql(u8, try query.param(arena, request, "exclusive"), "1");
    const abs = try absolutize(arena, rel);
    if (!http_request.requestDeclaresBody(request))
        return respond.fail(request, arena, .length_required, "length_required");

    const body = (try readBody(gpa, arena, request, limits.max_write)) orelse return;
    defer gpa.free(body);

    var prep = PrepareWriteCmd{
        .cmd = .{ .run = PrepareWriteCmd.run },
        .path = abs,
        .base = if (exclusive) "" else base,
        .max_read = limits.max_read,
        .arena = arena,
        .exclusive = exclusive,
    };
    ctx.conn.submit(&prep.cmd) catch |err| return writeTargetError(request, arena, err);

    try writeViaTemp(arena, ctx.conn, prep.resolved, prep.mode, body, exclusive);

    const version = content_hash.contentVersion(body);
    const Payload = struct { ok: bool, path: []const u8, size: usize, version: []const u8 };
    return respond.respondJson(request, arena, .ok, Payload{
        .ok = true,
        .path = rel,
        .size = body.len,
        .version = &version,
    });
}

fn tempPath(arena: Allocator, conn: *ssh_conn.Conn, abs: []const u8) ![]u8 {
    var rand: [8]u8 = undefined;
    conn.io.random(&rand);
    const hex = std.fmt.bytesToHex(rand, .lower);
    const dir = std.fs.path.dirname(abs) orelse "/";
    return std.fmt.allocPrint(arena, "{s}/.my-tty-tmp-{s}", .{ dir, hex[0..] });
}

fn deleteQuietly(conn: *ssh_conn.Conn, path: []const u8) void {
    var rm = ssh_session.DeleteCmd{ .cmd = .{ .run = ssh_session.DeleteCmd.run }, .path = path, .is_dir = false };
    conn.submit(&rm.cmd) catch {};
}

fn writeViaTemp(arena: Allocator, conn: *ssh_conn.Conn, abs: []const u8, mode: u32, body: []const u8, exclusive: bool) !void {
    if (exclusive) {
        // 新建文件：直接 O_EXCL 写，避免覆盖。
        var cmd = ssh_session.WriteExclusiveCmd{ .cmd = .{ .run = ssh_session.WriteExclusiveCmd.run }, .path = abs, .data = body, .mode = mode };
        return conn.submit(&cmd.cmd);
    }
    const tmp = try tempPath(arena, conn, abs);
    var cleanup = true;
    defer if (cleanup) deleteQuietly(conn, tmp);
    var w = ssh_session.WriteCmd{ .cmd = .{ .run = ssh_session.WriteCmd.run }, .path = tmp, .data = body, .mode = mode };
    try conn.submit(&w.cmd);
    var r = ssh_session.RenameCmd{ .cmd = .{ .run = ssh_session.RenameCmd.run }, .from = tmp, .to = abs };
    try conn.submit(&r.cmd);
    cleanup = false;
}

const SimpleKind = enum { mkdir, delete };

fn simpleOp(
    arena: Allocator,
    manager: *session_mod.Manager,
    auth_session: [16]u8,
    request: *http.Server.Request,
    kind: SimpleKind,
) !void {
    const ctx = try openCtx(arena, manager, auth_session, request) orelse
        return respond.fail(request, arena, .not_found, "no_remote_session");
    defer manager.releaseSession(ctx.session);

    const rel = try pathOf(arena, request);
    if (rel.len == 0) return respond.fail(request, arena, .bad_request, "invalid_path");
    const abs = try absolutize(arena, rel);

    switch (kind) {
        .mkdir => {
            var cmd = ssh_session.MkdirAllCmd{ .cmd = .{ .run = ssh_session.MkdirAllCmd.run }, .path = abs };
            try ctx.conn.submit(&cmd.cmd);
        },
        .delete => {
            var cmd = ssh_session.DeleteTreeCmd{ .cmd = .{ .run = ssh_session.DeleteTreeCmd.run }, .path = abs, .arena = arena };
            try ctx.conn.submit(&cmd.cmd);
        },
    }
    return respond.respondJson(request, arena, .ok, .{ .ok = true, .path = rel });
}

fn chmod(arena: Allocator, manager: *session_mod.Manager, auth_session: [16]u8, request: *http.Server.Request) !void {
    const ctx = try openCtx(arena, manager, auth_session, request) orelse
        return respond.fail(request, arena, .not_found, "no_remote_session");
    defer manager.releaseSession(ctx.session);

    const rel = try pathOf(arena, request);
    if (rel.len == 0) return respond.fail(request, arena, .bad_request, "invalid_path");
    const mode_text = try query.param(arena, request, "mode");
    const mode = std.fmt.parseInt(u32, mode_text, 8) catch
        return respond.fail(request, arena, .bad_request, "invalid_mode");
    const abs = try absolutize(arena, rel);

    var cmd = ssh_session.ChmodCmd{ .cmd = .{ .run = ssh_session.ChmodCmd.run }, .path = abs, .mode = mode };
    try ctx.conn.submit(&cmd.cmd);
    return respond.respondJson(request, arena, .ok, .{ .ok = true, .path = rel });
}

fn rename(arena: Allocator, manager: *session_mod.Manager, auth_session: [16]u8, request: *http.Server.Request) !void {
    const ctx = try openCtx(arena, manager, auth_session, request) orelse
        return respond.fail(request, arena, .not_found, "no_remote_session");
    defer manager.releaseSession(ctx.session);

    const from_rel = try fs_paths.normalized(arena, try query.param(arena, request, "from"));
    const to_rel = try fs_paths.normalized(arena, try query.param(arena, request, "to"));
    if (from_rel.len == 0 or to_rel.len == 0)
        return respond.fail(request, arena, .bad_request, "invalid_path");
    const overwrite = std.mem.eql(u8, try query.param(arena, request, "overwrite"), "1");
    const from = try absolutize(arena, from_rel);
    const to = try absolutize(arena, to_rel);

    // 和本地 rename 一致：默认不覆盖已有目标，由界面确认后再显式 overwrite=1。
    if (!overwrite) {
        var st = ssh_session.LstatCmd{ .cmd = .{ .run = ssh_session.LstatCmd.run }, .path = to };
        if (ctx.conn.submit(&st.cmd)) |_| {
            return respond.fail(request, arena, .conflict, "already_exists");
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
    }
    var cmd = ssh_session.RenameCmd{ .cmd = .{ .run = ssh_session.RenameCmd.run }, .from = from, .to = to };
    try ctx.conn.submit(&cmd.cmd);
    return respond.respondJson(request, arena, .ok, .{ .ok = true, .path = to_rel });
}

const stream_chunk_bytes = 2 * 1024 * 1024;

fn upload(
    arena: Allocator,
    manager: *session_mod.Manager,
    auth_session: [16]u8,
    request: *http.Server.Request,
) !void {
    const ctx = try openCtx(arena, manager, auth_session, request) orelse
        return respond.fail(request, arena, .not_found, "no_remote_session");
    defer manager.releaseSession(ctx.session);

    const rel = try pathOf(arena, request);
    if (rel.len == 0) return respond.fail(request, arena, .bad_request, "invalid_path");
    const abs = try absolutize(arena, rel);

    if (!http_request.requestDeclaresBody(request))
        return respond.fail(request, arena, .length_required, "length_required");
    if (request.head.content_length) |len| {
        if (len > limits.max_upload)
            return respond.failClose(request, arena, .payload_too_large, "upload_too_large");
    }
    var prep = PrepareWriteCmd{
        .cmd = .{ .run = PrepareWriteCmd.run },
        .path = abs,
        .base = "",
        .max_read = 0,
        .arena = arena,
        .exclusive = false,
    };
    ctx.conn.submit(&prep.cmd) catch |err| return switch (err) {
        error.IsDir, error.NotRegular => respond.failClose(request, arena, .bad_request, "not_a_file"),
        else => failMapped(request, arena, err),
    };
    var head_buf: [16 * 1024]u8 = undefined;
    const body_reader = request.readerExpectContinue(&head_buf) catch
        return respond.fail(request, arena, .bad_request, "bad_body");

    var total: u64 = 0;
    streamWriteViaTemp(arena, ctx.conn, prep.resolved, prep.mode, body_reader, request, &total) catch |err| switch (err) {
        error.BadBody => return respond.failClose(request, arena, .bad_request, "bad_body"),
        error.BodyTooLarge => return respond.failClose(request, arena, .payload_too_large, "upload_too_large"),
        else => return err,
    };
    return respond.respondJson(request, arena, .ok, .{ .ok = true, .path = rel, .size = total });
}

/// 把 HTTP 请求体按块写进远程临时文件再原子改名：内存只保留一个块，
/// 不再把最多 64 MiB 的上传整体缓冲在服务端。
fn streamWriteViaTemp(
    arena: Allocator,
    conn: *ssh_conn.Conn,
    abs: []const u8,
    mode: u32,
    body_reader: *std.Io.Reader,
    request: *http.Server.Request,
    total_out: *u64,
) !void {
    const tmp = try tempPath(arena, conn, abs);
    var cleanup = true;
    defer if (cleanup) deleteQuietly(conn, tmp);

    var open = ssh_session.OpenWriteCmd{
        .cmd = .{ .run = ssh_session.OpenWriteCmd.run },
        .path = tmp,
        .pflags = sftp.FXF.WRITE | sftp.FXF.CREAT | sftp.FXF.TRUNC,
        .arena = arena,
        .mode = mode,
    };
    try conn.submit(&open.cmd);

    var handle_open = true;
    defer if (handle_open) {
        var close = ssh_session.CloseHandleCmd{ .cmd = .{ .run = ssh_session.CloseHandleCmd.run }, .handle = open.handle };
        conn.submit(&close.cmd) catch {};
    };

    const chunk = try arena.alloc(u8, stream_chunk_bytes);
    var total: u64 = 0;
    while (true) {
        var filled: usize = 0;
        while (filled < chunk.len) {
            const n = body_reader.readSliceShort(chunk[filled..]) catch return error.BadBody;
            if (n == 0) break;
            filled += n;
            if (total + filled > limits.max_upload) return error.BodyTooLarge;
        }
        if (filled == 0) break;
        var w = ssh_session.WriteAtCmd{
            .cmd = .{ .run = ssh_session.WriteAtCmd.run },
            .handle = open.handle,
            .offset = total,
            .data = chunk[0..filled],
        };
        try conn.submit(&w.cmd);
        total += filled;
        if (filled < chunk.len) break;
    }

    // 先关闭句柄再检查请求体完整性并改名，close 失败说明服务端可能没落盘。
    var close = ssh_session.CloseHandleCmd{ .cmd = .{ .run = ssh_session.CloseHandleCmd.run }, .handle = open.handle };
    try conn.submit(&close.cmd);
    handle_open = false;

    if (!http_request.bodyComplete(request)) return error.BadBody;

    var r = ssh_session.RenameCmd{ .cmd = .{ .run = ssh_session.RenameCmd.run }, .from = tmp, .to = abs };
    try conn.submit(&r.cmd);
    cleanup = false;
    total_out.* = total;
}

fn download(arena: Allocator, manager: *session_mod.Manager, auth_session: [16]u8, request: *http.Server.Request) !void {
    const ctx = try openCtx(arena, manager, auth_session, request) orelse
        return respond.fail(request, arena, .not_found, "no_remote_session");
    defer manager.releaseSession(ctx.session);

    const rel = try pathOf(arena, request);
    if (rel.len == 0) return respond.fail(request, arena, .bad_request, "invalid_path");
    const abs = try absolutize(arena, rel);

    var open = ssh_session.OpenReadStatCmd{
        .cmd = .{ .run = ssh_session.OpenReadStatCmd.run },
        .path = abs,
        .arena = arena,
    };
    try ctx.conn.submit(&open.cmd);
    var handle_open = true;
    defer if (handle_open) {
        var close = ssh_session.CloseHandleCmd{ .cmd = .{ .run = ssh_session.CloseHandleCmd.run }, .handle = open.handle };
        ctx.conn.submit(&close.cmd) catch {};
    };
    if (!std.mem.eql(u8, kindOf(open.attrs.perms), "file"))
        return respond.fail(request, arena, .bad_request, "not_a_file");
    if (open.attrs.size > limits.max_upload)
        return respond.fail(request, arena, .payload_too_large, "file_too_large");

    var disposition_buf: [fs_paths.max_disposition_bytes]u8 = undefined;
    const disposition = fs_paths.contentDisposition(&disposition_buf, fs_paths.basename(rel));
    var headers = [_]http.Header{
        .{ .name = "content-type", .value = "application/octet-stream" },
        .{ .name = "content-disposition", .value = disposition },
        .{ .name = "cache-control", .value = "no-store" },
        .{ .name = "x-content-type-options", .value = "nosniff" },
    };

    var stream_buf: [64 * 1024]u8 = undefined;
    var body = try request.respondStreaming(&stream_buf, .{
        .content_length = open.attrs.size,
        .respond_options = .{
            .extra_headers = &headers,
            .keep_alive = respond.keepAliveForRequest(request),
        },
    });

    // 流式读取：每块走完整 SSH 通道窗口，不再把最多 64 MiB 的文件读进 arena。
    const chunk = try arena.alloc(u8, stream_chunk_bytes);
    var offset: u64 = 0;
    while (offset < open.attrs.size) {
        const want: usize = @intCast(@min(open.attrs.size - offset, chunk.len));
        var rc = ssh_session.ReadAtCmd{
            .cmd = .{ .run = ssh_session.ReadAtCmd.run },
            .handle = open.handle,
            .offset = offset,
            .out = chunk[0..want],
        };
        ctx.conn.submit(&rc.cmd) catch return error.StreamFailed;
        const data = rc.data;
        if (data.len == 0) return error.StreamFailed;
        body.writer.writeAll(data) catch return error.StreamFailed;
        offset += data.len;
    }

    var close = ssh_session.CloseHandleCmd{ .cmd = .{ .run = ssh_session.CloseHandleCmd.run }, .handle = open.handle };
    ctx.conn.submit(&close.cmd) catch return error.StreamFailed;
    handle_open = false;
    body.end() catch return error.StreamFailed;
}

fn failMapped(request: *http.Server.Request, arena: Allocator, err: anyerror) !void {
    if (err == error.TooManyEntries)
        return respond.fail(request, arena, .payload_too_large, "too_many_entries");
    const status: http.Status = switch (err) {
        error.FileNotFound => .not_found,
        error.AccessDenied => .forbidden,
        error.ConnectionClosed, error.ProtocolError, error.SftpFailure, error.UnsupportedOperation => .bad_gateway,
        error.OutOfMemory => .internal_server_error,
        else => .internal_server_error,
    };
    return respond.fail(request, arena, status, "remote_error");
}
