const std = @import("std");
const http_request = @import("../http_request.zig");
const log_text = @import("../log_text.zig");
const http = std.http;
const net = std.Io.net;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const auth = @import("../auth.zig");
const config = @import("../config.zig");
const log = @import("../log.zig");
const session = @import("../session_manager.zig");
const fsapi = @import("../fs/api.zig");
const conn = @import("connection_pool.zig");
const peer_mod = @import("peer.zig");
const respond = @import("reply.zig");
const auth_routes = @import("auth_routes.zig");
const ssh_routes = @import("ssh_routes.zig");
const ssh_fs_routes = @import("ssh_fs_routes.zig");
const static = @import("static_assets.zig");

pub fn handle(
    io: Io,
    gpa: Allocator,
    cfg: *const config.Config,
    auth_state: *auth.Auth,
    manager: *session.Manager,
    peer: net.IpAddress,
    conn_token: *conn.Token,
    request: *http.Server.Request,
) !void {
    const path = http_request.pathOnly(request.head.target);
    // X-Forwarded-* 只有本机反向代理才有资格设置；直连客户端伪造的不认。
    const trust_forwarded = peer_mod.peerIsLoopback(peer);

    // TE + CL 同时出现时，代理和后端可能选不同的长度，直接拒绝。
    if (request.head.transfer_encoding != .none and request.head.content_length != null)
        return respond.respondClose(request, "{\"error\":\"bad_request\"}\n", .bad_request);

    // 只有登录和文件写入/上传会读取请求体。其余路径一旦带 body 就直接关闭，
    // 既不 drain 一个可能永远发不完的 body，也不给 std.http 的 keep-alive
    // 逻辑机会把残余字节解释成下一个请求。
    if (http_request.requestHasBody(request) and !acceptsRequestBody(path, request.head.method)) {
        return respond.respondClose(request, "{\"error\":\"unexpected_body\"}\n", .bad_request);
    }

    // 浏览器发起的写操作必须来自当前站点。SameSite=Strict 是第一层防护，
    // 这里再显式校验 Origin，覆盖同站子域/localhost 不同端口等 Cookie 仍会发送的场景。
    // 非浏览器客户端可以不带 Origin（curl/自动化工具），不影响现有用法。
    if (request.head.method != .GET and request.head.method != .HEAD and
        !peer_mod.originAllowed(request, trust_forwarded))
    {
        return respond.respondClose(request, "{\"error\":\"bad_origin\"}\n", .forbidden);
    }

    // 唯一的例外：登录端点本身。没有它就无法获得会话。
    if (std.mem.eql(u8, path, "/api/auth/login")) {
        // 这是唯一会读取未登录请求 body 的地方，而且 body 只有 4 KiB；
        // 给整个请求 10 秒上限，挡住慢 body 占住连接线程。
        conn.connSetDeadline(io, conn_token, 10);
        defer conn.connClearDeadline(conn_token);
        return auth_routes.handleLogin(gpa, cfg, auth_state, peer, trust_forwarded, request);
    }

    // 其余所有 API（含注销、状态、票据）都必须先通过会话认证。
    if (std.mem.startsWith(u8, path, "/api/")) {
        const auth_session = auth_routes.authorized(auth_state, request) orelse {
            // 登录过期和“网络没恢复”在浏览器里看起来一样；这条日志用来区分：
            // 真的 401 会打 cookie=yes/no，纯网络失败则什么都不会打。
            if (peer_mod.shouldLogAuthFailure(io, peer)) {
                var pb: [64]u8 = undefined;
                var lb: [256]u8 = undefined;
                log.warn("http", "unauthenticated API request path={s} peer={s} cookie={s}", .{
                    log_text.logText(&lb, path),
                    peer_mod.peerText(&pb, peer),
                    if (auth.cookieFromRequest(request) == null) "no" else "yes",
                });
            }
            return respond.deny(request);
        };
        // 已认证 API 默认给整个请求一个总时限；上传/大文件分支在下面按体积
        // 覆盖成更长的截止时间，避免慢速客户端永久占住连接线程。
        conn.connSetDeadline(io, conn_token, 30);
        defer conn.connClearDeadline(conn_token);
        if (std.mem.eql(u8, path, "/api/auth/logout")) {
            var pb: [64]u8 = undefined;
            log.info("auth", "logout peer={s}", .{peer_mod.peerText(&pb, peer)});
            return auth_routes.handleLogout(auth_state, manager, trust_forwarded, request);
        }
        if (std.mem.eql(u8, path, "/api/auth/status")) return auth_routes.handleStatus(request);
        if (std.mem.eql(u8, path, "/api/auth/ticket")) return auth_routes.handleTicket(auth_state, request);
        if (std.mem.startsWith(u8, path, "/api/ssh/fs/")) {
            conn.connSetDeadline(io, conn_token, uploadDeadline(request, 600));
            defer conn.connClearDeadline(conn_token);
            return ssh_fs_routes.handle(gpa, manager, auth_session, request);
        }
        if (std.mem.eql(u8, path, "/api/ssh/hosts")) {
            conn.connSetDeadline(io, conn_token, 15);
            defer conn.connClearDeadline(conn_token);
            return ssh_routes.handleHosts(io, gpa, cfg, request);
        }
        if (std.mem.eql(u8, path, "/api/ssh/test")) {
            conn.connSetDeadline(io, conn_token, 20);
            defer conn.connClearDeadline(conn_token);
            return ssh_routes.handleTest(io, gpa, cfg, request);
        }
        if (std.mem.startsWith(u8, path, "/api/fs/")) {
            conn.connSetDeadline(io, conn_token, uploadDeadline(request, 600));
            defer conn.connClearDeadline(conn_token);
            return fsapi.handle(io, gpa, request);
        }
        return respond.respond(request, "{\"error\":\"not_found\"}\n", .not_found);
    }

    // HEAD 由 respond 透明处理（省略 body），所以和 GET 走同一套路由。
    if (request.head.method != .GET and request.head.method != .HEAD) {
        return respond.respond(request, "method not allowed\n", .method_not_allowed);
    }

    // 静态资源是公开入口，而且体积可能很大；客户端只收响应头、不读 body 时
    // 会永久占住连接线程（接收窗口为 0 时 TCP keepalive 也救不了）。给整个
    // 响应一个总时限，超时由维护线程 shutdown 唤醒阻塞的写操作。
    conn.connSetDeadline(io, conn_token, 60);
    defer conn.connClearDeadline(conn_token);

    return static.serve(request);
}
/// 已认证文件 API 的总时限；上传/写入按体积放宽，chunked 按 64 MiB 上限估算。
fn uploadDeadline(request: *const http.Server.Request, base_seconds: i96) i96 {
    if (request.head.method != .PUT or !http_request.requestHasBody(request)) return base_seconds;
    const bytes: i96 = if (request.head.content_length) |n| @intCast(n) else 64 * 1024 * 1024;
    return @min(@as(i96, 3600), 120 + @divTrunc(bytes, 32 * 1024));
}

/// 只允许这些端点自己读取 body；其余请求体一律拒绝。
pub fn acceptsRequestBody(path: []const u8, method: http.Method) bool {
    if (std.mem.eql(u8, path, "/api/auth/login")) return method == .POST;
    if (std.mem.eql(u8, path, "/api/ssh/hosts")) return method == .POST;
    if (std.mem.eql(u8, path, "/api/ssh/test")) return method == .POST;
    if (std.mem.eql(u8, path, "/api/fs/write")) return method == .PUT;
    if (std.mem.eql(u8, path, "/api/fs/upload")) return method == .PUT;
    if (std.mem.eql(u8, path, "/api/ssh/fs/write")) return method == .PUT;
    if (std.mem.eql(u8, path, "/api/ssh/fs/upload")) return method == .PUT;
    return false;
}
