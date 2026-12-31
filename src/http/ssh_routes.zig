const std = @import("std");
const http_request = @import("../http_request.zig");
const http = std.http;
const config = @import("../config.zig");
const ssh = @import("../ssh.zig");
const ssh_client = @import("../ssh/client.zig");
const api_response = @import("../fs/api_response.zig");

const AddHostRequest = struct {
    command: []const u8 = "",
};

const TestRequest = struct {
    host: []const u8 = "",
    password: []const u8 = "",
};

fn virtualConfigPath(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    var start: usize = 0;
    while (start < path.len and path[start] == '/') start += 1;
    const out = try alloc.alloc(u8, path.len - start);
    for (path[start..], 0..) |c, i| out[i] = if (c == '\\') '/' else c;
    return out;
}

/// GET  /api/ssh/hosts  -> 读取 ~/.ssh/config 的 Host 名字
/// POST /api/ssh/hosts  -> 解析 “ssh user@host -p 22” 并追加到 ~/.ssh/config
pub fn handleHosts(
    io: std.Io,
    gpa: std.mem.Allocator,
    cfg: *const config.Config,
    request: *http.Server.Request,
) !void {
    if (request.head.method == .GET or request.head.method == .HEAD) {
        const config_path = ssh.configPath(io, gpa, cfg.environ) catch
            return api_response.respondStatic(request, .internal_server_error, "{\"error\":\"ssh_config\"}\n");
        defer gpa.free(config_path);
        // 返回与 /api/fs/* 相同的虚拟相对路径（POSIX 去掉前导 `/`，
        // Windows 把 `C:\\Users\\...` 转成 `C:/Users/...`），编辑器才能用
        // 本地文件 API 直接打开它。
        const rel = try virtualConfigPath(gpa, config_path);
        defer gpa.free(rel);

        var hosts: std.ArrayList([]const u8) = .empty;
        defer {
            for (hosts.items) |host| gpa.free(host);
            hosts.deinit(gpa);
        }
        ssh.listHostsFromPath(io, gpa, config_path, &hosts) catch
            return api_response.respondStatic(request, .internal_server_error, "{\"error\":\"ssh_config\"}\n");
        return api_response.respondJson(request, gpa, .ok, .{ .path = rel, .hosts = hosts.items });
    }
    if (request.head.method == .DELETE) {
        const name_buf = http_request.queryParamDecoded(gpa, request.head.target, "name") catch |err| {
            const status: http.Status = if (err == error.OutOfMemory)
                .internal_server_error
            else
                .bad_request;
            return api_response.respondStatic(request, status, "{\"error\":\"bad_query\"}\n");
        };
        defer if (name_buf) |name| gpa.free(name);
        const name = name_buf orelse
            return api_response.respondStatic(request, .bad_request, "{\"error\":\"missing_name\"}\n");
        if (name.len == 0)
            return api_response.respondStatic(request, .bad_request, "{\"error\":\"missing_name\"}\n");

        ssh.removeHost(io, gpa, cfg.environ, name) catch |err| {
            const status: http.Status = switch (err) {
                error.HostNotFound => .not_found,
                else => .internal_server_error,
            };
            return api_response.respondStatic(request, status, "{\"error\":\"ssh_config\"}\n");
        };
        return api_response.respondJson(request, gpa, .ok, .{ .ok = true });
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

/// POST /api/ssh/test
///
/// 真正走一次 SSH 握手与认证（远程执行 true），把端口/认证/主机密钥问题
/// 在打开终端前返回给界面。密码只用于这次测试，不保存。
pub fn handleTest(
    io: std.Io,
    gpa: std.mem.Allocator,
    cfg: *const config.Config,
    request: *http.Server.Request,
) !void {
    if (request.head.method != .POST)
        return api_response.respondStatic(request, .method_not_allowed, "{\"error\":\"method_not_allowed\"}\n");

    if (request.head.content_length) |len| {
        if (len > 8 * 1024)
            return api_response.respondStatic(request, .payload_too_large, "{\"error\":\"bad_body\"}\n");
    }

    var body_buf: [8 * 1024]u8 = undefined;
    const reader = request.readerExpectContinue(&body_buf) catch
        return api_response.respondStatic(request, .bad_request, "{\"error\":\"bad_body\"}\n");
    const body = reader.allocRemaining(gpa, .limited(8 * 1024)) catch
        return api_response.respondStatic(request, .bad_request, "{\"error\":\"bad_body\"}\n");
    defer {
        std.crypto.secureZero(u8, @constCast(body));
        gpa.free(body);
    }
    if (!http_request.bodyComplete(request))
        return api_response.respondStatic(request, .bad_request, "{\"error\":\"bad_body\"}\n");

    var parsed = std.json.parseFromSlice(TestRequest, gpa, body, .{ .ignore_unknown_fields = true }) catch
        return api_response.respondStatic(request, .bad_request, "{\"error\":\"bad_body\"}\n");
    defer parsed.deinit();
    defer std.crypto.secureZero(u8, @constCast(parsed.value.password));

    const req = parsed.value;
    if (req.host.len == 0)
        return api_response.respondJson(request, gpa, .bad_request, .{
            .ok = false,
            .@"error" = "主机不能为空",
        });

    const result = ssh_client.probe(
        io,
        gpa,
        cfg.environ,
        req.host,
        if (req.password.len > 0) req.password else null,
    ) catch |err| {
        const message = switch (err) {
            error.UnsupportedKeyword, error.UnsupportedMatch => "ssh_config 包含不支持的选项",
            error.ConfigUnreadable => "无法读取 ~/.ssh/config",
            else => "连接失败",
        };
        return api_response.respondJson(request, gpa, .ok, .{ .ok = false, .@"error" = message });
    };

    return switch (result) {
        .ok => api_response.respondJson(request, gpa, .ok, .{ .ok = true }),
        .unknown_host_key => api_response.respondJson(request, gpa, .ok, .{
            .ok = false,
            .reason = "unknown_host_key",
            .@"error" = "主机密钥尚未确认；点击“连接”后会显示指纹，由你确认。",
        }),
        .changed_host_key => api_response.respondJson(request, gpa, .ok, .{
            .ok = false,
            .reason = "changed_host_key",
            .@"error" = "主机密钥已变化；点击“连接”后会显示警告，确认后才能继续。",
        }),
        .revoked_host_key => api_response.respondJson(request, gpa, .ok, .{
            .ok = false,
            .reason = "revoked_host_key",
            .@"error" = "主机密钥已被 known_hosts 标记为 @revoked，连接被拒绝。",
        }),
        .auth_prompt_required => api_response.respondJson(request, gpa, .ok, .{
            .ok = false,
            .reason = "auth_prompt_required",
            .@"error" = "私钥已加密；点击“连接”后会提示输入口令。",
        }),
        .auth_interactive_required => api_response.respondJson(request, gpa, .ok, .{
            .ok = false,
            .reason = "auth_interactive_required",
            .@"error" = "服务器需要交互式认证（OTP/二次验证）；点击“连接”后按提示输入。",
        }),
        .password_change_required => api_response.respondJson(request, gpa, .ok, .{
            .ok = false,
            .reason = "password_change_required",
            .@"error" = "密码已过期；点击“连接”后可设置新密码。",
        }),
        .auth_ok_exec_failed => api_response.respondJson(request, gpa, .ok, .{
            .ok = false,
            .reason = "auth_ok_exec_failed",
            .@"error" = "认证成功，但服务器拒绝执行测试命令；点击“连接”继续，终端可能仍可用。",
        }),
        .proxy_jump_untested => api_response.respondJson(request, gpa, .ok, .{
            .ok = false,
            .reason = "proxy_jump_untested",
            .@"error" = "该主机配置了 ProxyJump；点击“连接”由实际连接流程测试跳板和认证。",
        }),
        .auth_failed => |failure| {
            const methods = failure.allowed();
            var buf: [512]u8 = undefined;
            const message = if (methods.len == 0)
                std.fmt.bufPrint(&buf, "认证失败：{s}@{s}（服务器没有接受密码或密钥）", .{ failure.username(), failure.hostname() }) catch
                    "认证失败：服务器没有接受密码或密钥"
            else
                std.fmt.bufPrint(&buf, "认证失败：{s}@{s} 未通过（服务器允许：{s}）", .{ failure.username(), failure.hostname(), methods }) catch
                    "认证失败：服务器没有接受密码或密钥";
            return api_response.respondJson(request, gpa, .ok, .{
                .ok = false,
                .reason = "auth_failed",
                .@"error" = message,
            });
        },
        .failed => |message| api_response.respondJson(request, gpa, .ok, .{ .ok = false, .@"error" = message }),
    };
}
