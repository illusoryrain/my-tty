//! my-tty：把 Linux PTY / Windows ConPTY 暴露成浏览器里的终端。
//!
//! 静态页面、WebSocket 升级、PTY 桥接，以及内置的 SSH 客户端（src/ssh/）。
//! 远程连接不调用系统 ssh；传输与认证都由 Zig 标准库的 crypto 实现。
//! TLS、鉴权体系、反向代理配置都不在本项目内。

const std = @import("std");
const config = @import("config.zig");
const log = @import("log.zig");
const server = @import("server.zig");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = init.minimal.args.toSlice(arena) catch {
        log.err("main", "failed to parse command-line arguments", .{});
        std.process.exit(2);
    };

    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            std.debug.print("{s}", .{config.Config.usage});
            return;
        }
        if (std.mem.eql(u8, arg, "--version")) {
            std.debug.print("my-tty {s}\n", .{config.version});
            return;
        }
    }

    var cfg = config.Config.parse(arena, init) catch |err| {
        log.err("config", "invalid configuration reason={s}", .{describe(err)});
        std.debug.print("\n{s}", .{config.Config.usage});
        std.process.exit(2);
    };

    if (argsContain(args, "--check-config")) {
        log.info("main", "config check passed host={s} port={d} session_ttl_days={d} session_idle_hours={d} max_tcp_connections={d} max_terminals={d} pty_idle_minutes={d}", .{
            cfg.host, cfg.port, cfg.session_ttl_days, cfg.session_idle_hours, cfg.max_tcp_connections, cfg.max_terminals, cfg.pty_idle_minutes,
        });
        return;
    }

    if (cfg.password == null) {
        var raw: [12]u8 = undefined;
        init.io.random(&raw);
        const hex = std.fmt.bytesToHex(raw, .lower);
        cfg.password = arena.dupe(u8, &hex) catch {
            log.err("main", "failed to generate random password", .{});
            std.process.exit(2);
        };
        log.warn("auth", "no password configured; using ephemeral password={s} (changes on restart; configure --password or a config file)", .{cfg.password.?});
    }

    server.run(init.io, init.gpa, &cfg) catch |err| {
        log.err("main", "startup failed error={t}", .{err});
        std.process.exit(1);
    };
}

fn argsContain(args: []const [:0]const u8, needle: []const u8) bool {
    for (args[1..]) |arg| if (std.mem.eql(u8, arg, needle)) return true;
    return false;
}

fn describe(err: config.Config.ParseError) []const u8 {
    return switch (err) {
        error.UnknownArgument => "unknown argument",
        error.MissingValue => "option requires a value",
        error.InvalidPort => "invalid port",
        error.InvalidNumber => "invalid number (expected a non-negative integer)",
        error.InvalidHost => "listen host must be an IPv4 literal",
        error.EmptyPassword => "password cannot be empty",
        error.WeakPassword => "password is too weak: use at least 8 characters and avoid change-me/password",
        error.InvalidShell => "shell must be an absolute path",
        error.ShellNotFound => "shell does not exist or is not executable",
        error.InvalidSessionTtl => "session TTL must be 1-365 days and idle timeout must not exceed 8760 hours",
        error.InvalidPtyIdle => "pty idle retention must not exceed 7 days (10080 minutes)",
        error.ConfigReadFailed => "failed to read config file",
        error.ConfigInvalid => "config file is not valid JSON or has wrong field types",
        else => "unknown error",
    };
}
