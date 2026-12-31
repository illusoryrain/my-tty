const std = @import("std");
const http_request = @import("../http_request.zig");
const http = std.http;
const net = std.Io.net;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const auth = @import("../auth.zig");
const config = @import("../config.zig");
const log = @import("../log.zig");
const session = @import("../session_manager.zig");
const websocket = @import("../term/websocket.zig");
const ids = @import("../term/protocol_ids.zig");
const conn = @import("connection_pool.zig");
const peer_mod = @import("peer.zig");
const respond = @import("reply.zig");
const auth_routes = @import("auth_routes.zig");
const route = @import("router.zig");

pub fn main(
    io: Io,
    gpa: Allocator,
    stream: net.Stream,
    cfg: *const config.Config,
    auth_state: *auth.Auth,
    manager: *session.Manager,
) void {
    var token: conn.Token = undefined;
    conn.register(io, &stream, &token) catch {
        _ = conn.release();
        stream.close(io);
        return;
    };
    defer {
        conn.unregister(io, &token);
        _ = conn.release();
        stream.close(io);
    }
    const peer_addr = stream.socket.address;

    var read_buf: [64 * 1024]u8 = undefined;
    var write_buf: [64 * 1024]u8 = undefined;
    var reader = stream.reader(io, &read_buf);
    var writer = stream.writer(io, &write_buf);
    var server: http.Server = .init(&reader.interface, &writer.interface);

    while (true) {
        conn.armIdle(io, &token);
        var request = server.receiveHead() catch return;
        conn.disarmIdle(&token);

        switch (request.upgradeRequested()) {
            .websocket => |maybe_key| {
                const key = maybe_key orelse {
                    respond.respondClose(&request, "bad websocket request\n", .bad_request) catch {};
                    return;
                };
                if (!peer_mod.originAllowed(&request, peer_mod.peerIsLoopback(peer_addr))) {
                    respond.respondClose(&request, "origin not allowed\n", .forbidden) catch {};
                    return;
                }
                const auth_session = auth_routes.wsAuthorized(auth_state, &request) orelse {
                    if (peer_mod.shouldLogAuthFailure(io, peer_addr)) {
                        var pb: [64]u8 = undefined;
                        log.warn("http", "unauthenticated websocket request peer={s} cookie={s}", .{
                            peer_mod.peerText(&pb, peer_addr),
                            if (auth.cookieFromRequest(&request) == null) "no" else "yes",
                        });
                    }
                    respond.respondClose(&request, "unauthorized\n", .unauthorized) catch {};
                    return;
                };
                // 终端可能空闲很久；上面已经 disarm，不再参与 HTTP 空闲清理。
                const sid = ids.parseSessionId(http_request.queryParam(request.head.target, "session"));
                const resume_offset = ids.parseOffset(http_request.queryParam(request.head.target, "offset"));
                const initial_size: ?session.Size = blk: {
                    const cols_text = http_request.queryParam(request.head.target, "cols") orelse break :blk null;
                    const rows_text = http_request.queryParam(request.head.target, "rows") orelse break :blk null;
                    const cols = std.fmt.parseInt(u16, cols_text, 10) catch break :blk null;
                    const rows = std.fmt.parseInt(u16, rows_text, 10) catch break :blk null;
                    if (cols < 2 or rows < 1) break :blk null;
                    break :blk .{ .cols = cols, .rows = rows };
                };
                const remote_only = http_request.queryParam(request.head.target, "remote") != null;
                const ssh_buf = http_request.queryParamDecoded(gpa, request.head.target, "ssh") catch |err| {
                    const status: http.Status = if (err == error.OutOfMemory)
                        .internal_server_error
                    else
                        .bad_request;
                    respond.respondClose(&request, "bad ssh target\n", status) catch {};
                    return;
                };
                defer if (ssh_buf) |buf| gpa.free(buf);
                const ssh_target: ?[]const u8 = ssh_buf;

                var ws = request.respondWebSocket(.{ .key = key }) catch return;
                var peer_buf: [64]u8 = undefined;
                const peer_name = peer_mod.peerText(&peer_buf, peer_addr);
                log.info("http", "websocket connected peer={s}", .{peer_name});
                if (websocket.serve(io, manager, &ws, &stream, auth_session, sid, resume_offset, ssh_target, remote_only, initial_size)) |_| {
                    log.info("http", "websocket disconnected peer={s}", .{peer_name});
                } else |err| {
                    log.warn("http", "websocket disconnected peer={s} error={t}", .{ peer_name, err });
                }
                return;
            },
            .other => {
                respond.respondClose(&request, "unsupported upgrade\n", .bad_request) catch {};
                return;
            },
            .none => {
                route.handle(io, gpa, cfg, auth_state, manager, peer_addr, &token, &request) catch return;
                // 客户端要求关闭，或请求 body 没有干净读完时，绝不能在同一个连接上
                // 继续解析下一段字节：残余 body 会被当成新请求（请求走私/响应错位）。
                if (!request.head.keep_alive) return;
                switch (server.reader.state) {
                    .ready => {},
                    else => return,
                }
            },
        }
    }
}
