//! 远程文件 API：与本地 /api/fs/* 同形，操作走会话上的 SFTP 通道。

const std = @import("std");
const http = std.http;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const session_mod = @import("../session_manager.zig");
const ssh_session = @import("../ssh/session.zig");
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
    manager: *session_mod.Manager,
    session: *session_mod.Session,
    conn: *@import("../ssh/conn.zig").Conn,
};

fn openCtx(
    arena: Allocator,
    manager: *session_mod.Manager,
    request: *http.Server.Request,
) !?Ctx {
    const id = try parseConn(arena, request) orelse return null;
    const s = manager.acquireSession(id) orelse return null;
    const remote = s.remote orelse {
        manager.releaseSession(s);
        return null;
    };
    return .{
        .manager = manager,
        .session = s,
        .conn = @ptrCast(@alignCast(remote.ctx)),
    };
}

pub fn handle(
    io: Io,
    gpa: Allocator,
    manager: *session_mod.Manager,
    request: *http.Server.Request,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const target = request.head.target;
    const path = http_request.pathOnly(target);

    if (std.mem.eql(u8, path, "/api/ssh/fs/list")) {
        if (request.head.method != .GET) return respond.fail(request, arena, .method_not_allowed, "method_not_allowed");
        return list(arena, manager, request) catch |err| failMapped(request, arena, err);
    }
    if (std.mem.eql(u8, path, "/api/ssh/fs/read")) {
        if (request.head.method != .GET) return respond.fail(request, arena, .method_not_allowed, "method_not_allowed");
        return read(arena, manager, request) catch |err| failMapped(request, arena, err);
    }
    if (std.mem.eql(u8, path, "/api/ssh/fs/write")) {
        if (request.head.method != .PUT) return respond.fail(request, arena, .method_not_allowed, "method_not_allowed");
        return write(io, gpa, arena, manager, request) catch |err| failMapped(request, arena, err);
    }
    if (std.mem.eql(u8, path, "/api/ssh/fs/mkdir")) {
        if (request.head.method != .POST) return respond.fail(request, arena, .method_not_allowed, "method_not_allowed");
        return simpleOp(arena, manager, request, .mkdir) catch |err| failMapped(request, arena, err);
    }
    if (std.mem.eql(u8, path, "/api/ssh/fs/chmod")) {
        if (request.head.method != .POST) return respond.fail(request, arena, .method_not_allowed, "method_not_allowed");
        return chmod(arena, manager, request) catch |err| failMapped(request, arena, err);
    }
    if (std.mem.eql(u8, path, "/api/ssh/fs/rename")) {
        if (request.head.method != .POST) return respond.fail(request, arena, .method_not_allowed, "method_not_allowed");
        return rename(arena, manager, request) catch |err| failMapped(request, arena, err);
    }
    if (std.mem.eql(u8, path, "/api/ssh/fs/delete")) {
        if (request.head.method != .DELETE) return respond.fail(request, arena, .method_not_allowed, "method_not_allowed");
        return simpleOp(arena, manager, request, .delete) catch |err| failMapped(request, arena, err);
    }
    if (std.mem.eql(u8, path, "/api/ssh/fs/upload")) {
        if (request.head.method != .PUT) return respond.fail(request, arena, .method_not_allowed, "method_not_allowed");
        return upload(io, gpa, arena, manager, request) catch |err| failMapped(request, arena, err);
    }
    if (std.mem.eql(u8, path, "/api/ssh/fs/download")) {
        if (request.head.method != .GET) return respond.fail(request, arena, .method_not_allowed, "method_not_allowed");
        return download(arena, manager, request) catch |err| failMapped(request, arena, err);
    }
    return respond.fail(request, arena, .not_found, "not_found");
}

const kindOf = struct {
    fn get(perms: u32) []const u8 {
        return switch (perms & 0o170000) {
            0o040000 => "directory",
            0o120000 => "sym_link",
            else => "file",
        };
    }
};

const Entry = struct {
    name: []const u8,
    kind: []const u8,
    size: u64,
};

fn list(arena: Allocator, manager: *session_mod.Manager, request: *http.Server.Request) !void {
    const ctx = try openCtx(arena, manager, request) orelse
        return respond.fail(request, arena, .not_found, "no_remote_session");
    defer manager.releaseSession(ctx.session);

    const rel = try pathOf(arena, request);
    const abs = try absolutize(arena, rel);

    var cmd = ssh_session.ListCmd{ .cmd = .{ .run = ssh_session.ListCmd.run }, .path = abs, .arena = arena };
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
        var kind = kindOf.get(item.attrs.perms);
        var size = item.attrs.size;
        // 符号链接按指向的类型展示：指向文件的可以编辑，指向目录的可以展开。
        if (std.mem.eql(u8, kind, "sym_link")) {
            if (joinAbs(arena, abs, item.filename) catch null) |target| {
                var st = ssh_session.StatCmd{ .cmd = .{ .run = ssh_session.StatCmd.run }, .path = target };
                if (ctx.conn.submit(&st.cmd)) |_| {
                    kind = kindOf.get(st.attrs.perms);
                    size = st.attrs.size;
                } else |_| {}
            }
        }
        try entries.append(arena, .{
            .name = item.filename,
            .kind = kind,
            .size = if (std.mem.eql(u8, kind, "file")) size else 0,
        });
    }
    std.mem.sort(Entry, entries.items, {}, entryLessThan);

    const Payload = struct { path: []const u8, entries: []const Entry, truncated: bool };
    return respond.respondJson(request, arena, .ok, Payload{
        .path = rel,
        .entries = entries.items,
        .truncated = truncated,
    });
}

fn joinAbs(arena: Allocator, dir: []const u8, name: []const u8) ![]u8 {
    if (std.mem.eql(u8, dir, "/")) return std.fmt.allocPrint(arena, "/{s}", .{name});
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, name });
}

fn entryLessThan(_: void, a: Entry, b: Entry) bool {
    const a_dir = std.mem.eql(u8, a.kind, "directory");
    const b_dir = std.mem.eql(u8, b.kind, "directory");
    if (a_dir != b_dir) return a_dir;
    return std.mem.lessThan(u8, a.name, b.name);
}

fn read(arena: Allocator, manager: *session_mod.Manager, request: *http.Server.Request) !void {
    const ctx = try openCtx(arena, manager, request) orelse
        return respond.fail(request, arena, .not_found, "no_remote_session");
    defer manager.releaseSession(ctx.session);

    const rel = try pathOf(arena, request);
    if (rel.len == 0) return respond.fail(request, arena, .bad_request, "invalid_path");
    const abs = try absolutize(arena, rel);

    var stat = ssh_session.StatCmd{ .cmd = .{ .run = ssh_session.StatCmd.run }, .path = abs };
    try ctx.conn.submit(&stat.cmd);
    if (!std.mem.eql(u8, kindOf.get(stat.attrs.perms), "file"))
        return respond.fail(request, arena, .bad_request, "not_a_file");
    if (stat.attrs.size > limits.max_read)
        return respond.fail(request, arena, .payload_too_large, "file_too_large");

    var cmd = ssh_session.ReadCmd{ .cmd = .{ .run = ssh_session.ReadCmd.run }, .path = abs, .max = limits.max_read, .arena = arena };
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

fn readBody(io: Io, gpa: Allocator, arena: Allocator, request: *http.Server.Request, cap: usize) !?[]const u8 {
    _ = io;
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
    const body = reader.allocRemaining(gpa, .limited(cap)) catch {
        try respond.failClose(request, arena, .bad_request, "bad_body");
        return null;
    };
    if (!http_request.bodyComplete(request)) {
        gpa.free(body);
        try respond.failClose(request, arena, .bad_request, "bad_body");
        return null;
    }
    return body;
}

fn write(
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    manager: *session_mod.Manager,
    request: *http.Server.Request,
) !void {
    const ctx = try openCtx(arena, manager, request) orelse
        return respond.fail(request, arena, .not_found, "no_remote_session");
    defer manager.releaseSession(ctx.session);

    const rel = try pathOf(arena, request);
    if (rel.len == 0) return respond.fail(request, arena, .bad_request, "invalid_path");
    const base = try query.param(arena, request, "base");
    const exclusive = std.mem.eql(u8, try query.param(arena, request, "exclusive"), "1");
    const abs = try absolutize(arena, rel);

    const body = (try readBody(io, gpa, arena, request, limits.max_write)) orelse return;
    defer gpa.free(body);

    if (exclusive) {
        // 先探测目标：sftp 的 EXCL 失败不区分“已存在”和其他错误，界面需要明确冲突码。
        var st = ssh_session.StatCmd{ .cmd = .{ .run = ssh_session.StatCmd.run }, .path = abs };
        if (ctx.conn.submit(&st.cmd)) |_| {
            return respond.fail(request, arena, .conflict, "already_exists");
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
    }

    if (base.len > 0 and !exclusive) {
        var cur = ssh_session.ReadCmd{ .cmd = .{ .run = ssh_session.ReadCmd.run }, .path = abs, .max = limits.max_read, .arena = arena };
        ctx.conn.submit(&cur.cmd) catch {
            return respond.fail(request, arena, .conflict, "modified_on_disk");
        };
        const version = content_hash.contentVersion(cur.data);
        if (!std.mem.eql(u8, &version, base))
            return respond.fail(request, arena, .conflict, "modified_on_disk");
    }

    try writeViaTemp(arena, ctx.conn, abs, body, exclusive);

    const version = content_hash.contentVersion(body);
    const Payload = struct { ok: bool, path: []const u8, size: usize, version: []const u8 };
    return respond.respondJson(request, arena, .ok, Payload{
        .ok = true,
        .path = rel,
        .size = body.len,
        .version = &version,
    });
}

fn writeViaTemp(arena: Allocator, conn: *@import("../ssh/conn.zig").Conn, abs: []const u8, body: []const u8, exclusive: bool) !void {
    if (exclusive) {
        // 新建文件：直接 O_EXCL 写，避免覆盖。
        var cmd = ssh_session.WriteExclusiveCmd{ .cmd = .{ .run = ssh_session.WriteExclusiveCmd.run }, .path = abs, .data = body };
        return conn.submit(&cmd.cmd);
    }
    var rand: [8]u8 = undefined;
    conn.io.random(&rand);
    const hex = std.fmt.bytesToHex(rand, .lower);
    const dir = std.fs.path.dirname(abs) orelse "/";
    const tmp = try std.fmt.allocPrint(arena, "{s}/.my-tty-tmp-{s}", .{ dir, hex[0..] });
    var w = ssh_session.WriteCmd{ .cmd = .{ .run = ssh_session.WriteCmd.run }, .path = tmp, .data = body };
    try conn.submit(&w.cmd);
    var r = ssh_session.RenameCmd{ .cmd = .{ .run = ssh_session.RenameCmd.run }, .from = tmp, .to = abs };
    conn.submit(&r.cmd) catch |err| {
        var rm = ssh_session.DeleteCmd{ .cmd = .{ .run = ssh_session.DeleteCmd.run }, .path = tmp, .is_dir = false };
        conn.submit(&rm.cmd) catch {};
        return err;
    };
}

const SimpleKind = enum { mkdir, delete };

fn simpleOp(
    arena: Allocator,
    manager: *session_mod.Manager,
    request: *http.Server.Request,
    kind: SimpleKind,
) !void {
    const ctx = try openCtx(arena, manager, request) orelse
        return respond.fail(request, arena, .not_found, "no_remote_session");
    defer manager.releaseSession(ctx.session);

    const rel = try pathOf(arena, request);
    if (rel.len == 0) return respond.fail(request, arena, .bad_request, "invalid_path");
    const abs = try absolutize(arena, rel);

    switch (kind) {
        .mkdir => {
            var cmd = ssh_session.MkdirCmd{ .cmd = .{ .run = ssh_session.MkdirCmd.run }, .path = abs };
            try ctx.conn.submit(&cmd.cmd);
        },
        .delete => {
            var stat = ssh_session.LstatCmd{ .cmd = .{ .run = ssh_session.LstatCmd.run }, .path = abs };
            try ctx.conn.submit(&stat.cmd);
            const is_dir = std.mem.eql(u8, kindOf.get(stat.attrs.perms), "directory");
            var cmd = ssh_session.DeleteCmd{ .cmd = .{ .run = ssh_session.DeleteCmd.run }, .path = abs, .is_dir = is_dir };
            try ctx.conn.submit(&cmd.cmd);
        },
    }
    return respond.respondJson(request, arena, .ok, .{ .ok = true, .path = rel });
}

fn chmod(arena: Allocator, manager: *session_mod.Manager, request: *http.Server.Request) !void {
    const ctx = try openCtx(arena, manager, request) orelse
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

fn rename(arena: Allocator, manager: *session_mod.Manager, request: *http.Server.Request) !void {
    const ctx = try openCtx(arena, manager, request) orelse
        return respond.fail(request, arena, .not_found, "no_remote_session");
    defer manager.releaseSession(ctx.session);

    const from_rel = try fs_paths.normalized(arena, try query.param(arena, request, "from"));
    const to_rel = try fs_paths.normalized(arena, try query.param(arena, request, "to"));
    if (from_rel.len == 0 or to_rel.len == 0)
        return respond.fail(request, arena, .bad_request, "invalid_path");
    const from = try absolutize(arena, from_rel);
    const to = try absolutize(arena, to_rel);

    var cmd = ssh_session.RenameCmd{ .cmd = .{ .run = ssh_session.RenameCmd.run }, .from = from, .to = to };
    try ctx.conn.submit(&cmd.cmd);
    return respond.respondJson(request, arena, .ok, .{ .ok = true, .path = to_rel });
}

fn upload(
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    manager: *session_mod.Manager,
    request: *http.Server.Request,
) !void {
    const ctx = try openCtx(arena, manager, request) orelse
        return respond.fail(request, arena, .not_found, "no_remote_session");
    defer manager.releaseSession(ctx.session);

    const rel = try pathOf(arena, request);
    if (rel.len == 0) return respond.fail(request, arena, .bad_request, "invalid_path");
    const abs = try absolutize(arena, rel);

    const body = (try readBody(io, gpa, arena, request, limits.max_upload)) orelse return;
    defer gpa.free(body);

    try writeViaTemp(arena, ctx.conn, abs, body, false);
    return respond.respondJson(request, arena, .ok, .{ .ok = true, .path = rel, .size = body.len });
}

fn download(arena: Allocator, manager: *session_mod.Manager, request: *http.Server.Request) !void {
    const ctx = try openCtx(arena, manager, request) orelse
        return respond.fail(request, arena, .not_found, "no_remote_session");
    defer manager.releaseSession(ctx.session);

    const rel = try pathOf(arena, request);
    if (rel.len == 0) return respond.fail(request, arena, .bad_request, "invalid_path");
    const abs = try absolutize(arena, rel);

    var stat = ssh_session.StatCmd{ .cmd = .{ .run = ssh_session.StatCmd.run }, .path = abs };
    try ctx.conn.submit(&stat.cmd);
    if (!std.mem.eql(u8, kindOf.get(stat.attrs.perms), "file"))
        return respond.fail(request, arena, .bad_request, "not_a_file");
    if (stat.attrs.size > limits.max_upload)
        return respond.fail(request, arena, .payload_too_large, "file_too_large");

    var cmd = ssh_session.ReadCmd{ .cmd = .{ .run = ssh_session.ReadCmd.run }, .path = abs, .max = @intCast(stat.attrs.size), .arena = arena };
    try ctx.conn.submit(&cmd.cmd);

    var disposition_buf: [fs_paths.max_disposition_bytes]u8 = undefined;
    const disposition = fs_paths.contentDisposition(&disposition_buf, fs_paths.basename(rel));
    var headers = [_]http.Header{
        .{ .name = "content-type", .value = "application/octet-stream" },
        .{ .name = "content-disposition", .value = disposition },
        .{ .name = "cache-control", .value = "no-store" },
        .{ .name = "x-content-type-options", .value = "nosniff" },
    };
    return request.respond(cmd.data, .{
        .extra_headers = &headers,
        .keep_alive = respond.keepAliveForRequest(request),
    });
}

fn failMapped(request: *http.Server.Request, arena: Allocator, err: anyerror) !void {
    const status: http.Status = switch (err) {
        error.FileNotFound => .not_found,
        error.AccessDenied => .forbidden,
        error.ConnectionClosed, error.ProtocolError, error.SftpFailure, error.UnsupportedOperation => .bad_gateway,
        error.OutOfMemory => .internal_server_error,
        else => .internal_server_error,
    };
    return respond.fail(request, arena, status, "remote_error");
}
