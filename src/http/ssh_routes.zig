const std = @import("std");
const http_request = @import("../http_request.zig");
const http = std.http;
const config = @import("../config.zig");
const ssh = @import("../ssh.zig");
const api_response = @import("../fs/api_response.zig");

const AddHostRequest = struct {
    command: []const u8 = "",
};

const TestRequest = struct {
    host: []const u8 = "",
    password: []const u8 = "",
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
        const config_path = ssh.configPath(io, gpa, cfg.environ) catch
            return api_response.respondStatic(request, .internal_server_error, "{\"error\":\"ssh_config\"}\n");
        defer gpa.free(config_path);
        const rel = if (config_path.len > 0 and config_path[0] == '/') config_path[1..] else config_path;

        var hosts: std.ArrayList([]const u8) = .empty;
        defer {
            for (hosts.items) |host| gpa.free(host);
            hosts.deinit(gpa);
        }
        ssh.listHosts(io, gpa, cfg.environ, &hosts) catch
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
/// 真正跑一次 ssh（远程执行 true），把认证/端口/主机密钥问题在打开终端前
/// 返回给界面。密码只用于这次测试，不保存。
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
    defer gpa.free(body);
    if (!http_request.bodyComplete(request))
        return api_response.respondStatic(request, .bad_request, "{\"error\":\"bad_body\"}\n");

    var parsed = std.json.parseFromSlice(TestRequest, gpa, body, .{ .ignore_unknown_fields = true }) catch
        return api_response.respondStatic(request, .bad_request, "{\"error\":\"bad_body\"}\n");
    defer parsed.deinit();

    const req = parsed.value;
    if (req.host.len == 0)
        return api_response.respondJson(request, gpa, .bad_request, .{
            .ok = false,
            .@"error" = "主机不能为空",
        });

    const config_path = ssh.configPath(io, gpa, cfg.environ) catch
        return api_response.respondJson(request, gpa, .ok, .{
            .ok = false,
            .@"error" = "无法读取 ~/.ssh/config",
        });
    defer gpa.free(config_path);

    var askpass: ?[]u8 = null;
    defer if (askpass) |path| gpa.free(path);
    const known_path = ssh.knownHostsPath(io, gpa, cfg.environ) catch
        return api_response.respondJson(request, gpa, .ok, .{
            .ok = false,
            .@"error" = "无法读取 ~/.ssh",
        });
    defer gpa.free(known_path);
    var known_opt: ?[]u8 = null;
    defer if (known_opt) |value| gpa.free(value);
    known_opt = try std.fmt.allocPrint(gpa, "UserKnownHostsFile={s}", .{known_path});

    var argv: [16][]const u8 = undefined;
    var argc: usize = 0;
    argv[argc] = ssh.program;
    argc += 1;
    argv[argc] = "-F";
    argc += 1;
    argv[argc] = config_path;
    argc += 1;
    argv[argc] = "-T";
    argc += 1;
    argv[argc] = "-o";
    argc += 1;
    argv[argc] = "ConnectTimeout=8";
    argc += 1;
    argv[argc] = "-o";
    argc += 1;
    argv[argc] = known_opt.?;
    argc += 1;
    if (req.password.len > 0) {
        askpass = try ssh.askpassPath(gpa);
        argv[argc] = "-o";
        argc += 1;
        argv[argc] = "PreferredAuthentications=password,keyboard-interactive";
        argc += 1;
    } else {
        argv[argc] = "-o";
        argc += 1;
        argv[argc] = "BatchMode=yes";
        argc += 1;
    }
    argv[argc] = "--";
    argc += 1;
    argv[argc] = req.host;
    argc += 1;
    argv[argc] = "true";
    argc += 1;

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.putPosixBlock(cfg.environ.block.view());
    if (askpass) |path| {
        try env.put("SSH_ASKPASS", path);
        try env.put("SSH_ASKPASS_REQUIRE", "force");
        try env.put("MYTTY_SSH_ASKPASS", "1");
        try env.put("MYTTY_SSH_PASSWORD", req.password);
    }

    const result = std.process.run(gpa, io, .{
        .argv = argv[0..argc],
        .environ_map = &env,
        .timeout = .{ .duration = .{
            .raw = std.Io.Duration.fromMilliseconds(15000),
            .clock = .awake,
        } },
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(4096),
    }) catch |err| {
        const message = switch (err) {
            error.Timeout => "连接超时",
            else => "无法启动 ssh",
        };
        return api_response.respondJson(request, gpa, .ok, .{
            .ok = false,
            .@"error" = message,
        });
    };
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    if (result.term.success())
        return api_response.respondJson(request, gpa, .ok, .{ .ok = true });

    const text = std.mem.trim(u8, result.stderr, " \t\r\n");
    return api_response.respondJson(request, gpa, .ok, .{
        .ok = false,
        .@"error" = if (text.len > 0) text else "连接失败",
    });
}
