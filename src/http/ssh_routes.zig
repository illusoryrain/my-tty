const std = @import("std");
const http_request = @import("../http_request.zig");
const http = std.http;
const config = @import("../config.zig");
const ssh = @import("../ssh.zig");
const api_response = @import("../fs/api_response.zig");

const AddHostRequest = struct {
    command: []const u8 = "",
};

/// GET  /api/ssh/hosts  -> 读取 ~/.ssh/config 的 Host 名字
/// POST /api/ssh/hosts  -> 解析 “ssh user@host -p 22” 并追加到 ~/.ssh/config
pub fn handleHosts(
    io: std.Io,
    gpa: std.mem.Allocator,
    cfg: *const config.Config,
    request: *http.Server.Request,
) !void {
    if (request.head.method == .GET or request.head.method == .HEAD) {
        var hosts: std.ArrayList([]const u8) = .empty;
        defer {
            for (hosts.items) |host| gpa.free(host);
            hosts.deinit(gpa);
        }
        ssh.listHosts(io, gpa, cfg.environ, &hosts) catch
            return api_response.respondStatic(request, .internal_server_error, "{\"error\":\"ssh_config\"}\n");
        return api_response.respondJson(request, gpa, .ok, hosts.items);
    }
    if (request.head.method != .POST)
        return api_response.respondStatic(request, .method_not_allowed, "{\"error\":\"method_not_allowed\"}\n");

    if (request.head.content_length) |len| {
        if (len > 4 * 1024)
            return api_response.respondStatic(request, .payload_too_large, "{\"error\":\"bad_body\"}\n");
    }

    var body_buf: [4 * 1024]u8 = undefined;
    const reader = request.readerExpectContinue(&body_buf) catch
        return api_response.respondStatic(request, .bad_request, "{\"error\":\"bad_body\"}\n");
    const body = reader.allocRemaining(gpa, .limited(4 * 1024)) catch
        return api_response.respondStatic(request, .bad_request, "{\"error\":\"bad_body\"}\n");
    defer gpa.free(body);
    if (!http_request.bodyComplete(request))
        return api_response.respondStatic(request, .bad_request, "{\"error\":\"bad_body\"}\n");

    var parsed = std.json.parseFromSlice(AddHostRequest, gpa, body, .{ .ignore_unknown_fields = true }) catch
        return api_response.respondStatic(request, .bad_request, "{\"error\":\"bad_body\"}\n");
    defer parsed.deinit();

    const spec = ssh.parseAddCommand(parsed.value.command) catch
        return api_response.respondStatic(request, .bad_request, "{\"error\":\"invalid_command\"}\n");

    ssh.appendHost(io, gpa, cfg.environ, spec) catch |err| {
        const status: http.Status = switch (err) {
            error.HostExists => .conflict,
            error.InvalidCommand => .bad_request,
            else => .internal_server_error,
        };
        return api_response.respondStatic(request, status, "{\"error\":\"ssh_config\"}\n");
    };

    return api_response.respondJson(request, gpa, .ok, .{ .alias = spec.host });
}
