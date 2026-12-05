//! SSH 主机配置：只读写系统 OpenSSH 的 ~/.ssh/config。
//!
//! my-tty 不实现 SSH 协议，也不保存密码。主机列表、添加主机和连接参数
//! 都只有这一条路径：配置文件。

const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const Io = std.Io;
const pty = @import("pty.zig");

pub const program = "/usr/bin/ssh";
pub const max_hosts = 256;
pub const max_config_bytes = 256 * 1024;

pub const Params = struct {
    host: []const u8,
    user: []const u8 = "",
    port: u16 = 22,
    password: ?[]const u8 = null,
};

pub const AddParams = struct {
    host: []const u8,
    user: []const u8 = "",
    port: u16 = 22,
};

/// 配置文件和命令行里都必须是单个完整的值：空白会拆成两个参数，
/// `#` 会变成注释，引号会被 OpenSSH 当成语法。
pub fn validToken(value: []const u8) bool {
    if (value.len == 0) return false;
    for (value) |c| {
        switch (c) {
            ' ', '\t', '\r', '\n', '#', '"', '\'' => return false,
            else => if (c < 0x20 or c == 0x7f) return false,
        }
    }
    return true;
}

/// 解析 VSCode 风格的 “ssh user@host -p 22”。只接受 ssh 命令本身、目标、
/// `-l` 和 `-p`；其他选项直接拒绝。
pub fn parseAddCommand(text: []const u8) !AddParams {
    var tokens = std.mem.tokenizeAny(u8, text, " \t\r\n");
    const first = tokens.next() orelse return error.InvalidCommand;
    if (!std.mem.eql(u8, first, "ssh")) return error.InvalidCommand;

    var host: ?[]const u8 = null;
    var user: []const u8 = "";
    var port: u16 = 22;
    var saw_port = false;

    while (tokens.next()) |token| {
        if (std.mem.eql(u8, token, "-p")) {
            if (saw_port) return error.InvalidCommand;
            const value = tokens.next() orelse return error.InvalidCommand;
            port = std.fmt.parseInt(u16, value, 10) catch return error.InvalidCommand;
            if (port == 0) return error.InvalidCommand;
            saw_port = true;
            continue;
        }
        if (std.mem.eql(u8, token, "-l")) {
            if (user.len > 0) return error.InvalidCommand;
            const value = tokens.next() orelse return error.InvalidCommand;
            if (!validToken(value)) return error.InvalidCommand;
            user = value;
            continue;
        }
        if (token.len > 0 and token[0] == '-') return error.InvalidCommand;
        if (host != null) return error.InvalidCommand;

        if (std.mem.indexOfScalar(u8, token, '@')) |at| {
            if (user.len > 0) return error.InvalidCommand;
            const name = token[0..at];
            const address = token[at + 1 ..];
            if (!validToken(name) or !validToken(address) or
                std.mem.indexOfScalar(u8, address, '@') != null)
                return error.InvalidCommand;
            user = name;
            host = address;
        } else {
            if (!validToken(token)) return error.InvalidCommand;
            host = token;
        }
    }

    const address = host orelse return error.InvalidCommand;
    return .{ .host = address, .user = user, .port = port };
}

fn isPattern(alias: []const u8) bool {
    return alias.len > 0 and (alias[0] == '!' or
        std.mem.indexOfScalar(u8, alias, '*') != null or
        std.mem.indexOfScalar(u8, alias, '?') != null);
}

/// 从 SSH config 文本里提取 Host 名字。通配 Host（`*`、`?`、`!`）跳过；
/// `Include` 不展开，只读主文件。
pub fn parseHosts(
    gpa: std.mem.Allocator,
    data: []const u8,
    out: *std.ArrayList([]const u8),
) !void {
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line_raw| {
        var line = std.mem.trim(u8, line_raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.indexOfScalar(u8, line, '#')) |hash| {
            line = std.mem.trimEnd(u8, line[0..hash], " \t");
        }

        var parts = std.mem.tokenizeAny(u8, line, " \t");
        const key = parts.next() orelse continue;
        if (!std.ascii.eqlIgnoreCase(key, "Host")) continue;

        while (parts.next()) |alias| {
            if (!validToken(alias) or isPattern(alias)) continue;
            if (contains(out.items, alias)) continue;
            if (out.items.len >= max_hosts) return;
            const copy = try gpa.dupe(u8, alias);
            out.append(gpa, copy) catch {
                gpa.free(copy);
                return error.OutOfMemory;
            };
        }
    }
}

fn contains(items: []const []const u8, needle: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

pub fn configPath(io: Io, gpa: std.mem.Allocator, environ: std.process.Environ) ![]u8 {
    const home = try pty.resolveHome(io, gpa, environ);
    defer gpa.free(home);
    return std.fmt.allocPrint(gpa, "{s}/.ssh/config", .{home});
}

/// 配置文件和 known_hosts 必须来自同一个 home，否则列出的主机和实际连接
/// 会看到不同的 HostKey。
pub fn knownHostsPath(io: Io, gpa: std.mem.Allocator, environ: std.process.Environ) ![]u8 {
    const home = try pty.resolveHome(io, gpa, environ);
    defer gpa.free(home);
    return std.fmt.allocPrint(gpa, "{s}/.ssh/known_hosts", .{home});
}

const Block = struct {
    start: usize,
    end: usize,
};

fn findHostBlock(data: []const u8, alias: []const u8) ?Block {
    var pos: usize = 0;
    var start: ?usize = null;
    while (pos < data.len) {
        const line_end = std.mem.indexOfScalarPos(u8, data, pos, '\n') orelse data.len;
        const line = std.mem.trim(u8, data[pos..line_end], " \t\r");
        var tokens = std.mem.tokenizeAny(u8, line, " \t");
        const key = tokens.next() orelse {
            pos = if (line_end < data.len) line_end + 1 else line_end;
            continue;
        };
        const is_host = std.ascii.eqlIgnoreCase(key, "Host");
        const is_match = std.ascii.eqlIgnoreCase(key, "Match");
        if (is_host or is_match) {
            if (start) |s| return .{ .start = s, .end = pos };
            if (is_host) {
                while (tokens.next()) |token| {
                    if (std.mem.eql(u8, token, alias)) {
                        start = pos;
                        break;
                    }
                }
            }
        }
        pos = if (line_end < data.len) line_end + 1 else line_end;
    }
    if (start) |s| return .{ .start = s, .end = data.len };
    return null;
}

fn readConfig(io: Io, gpa: std.mem.Allocator, environ: std.process.Environ) !?[]u8 {
    const path = try configPath(io, gpa, environ);
    defer gpa.free(path);
    return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_config_bytes)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

fn replaceConfig(io: Io, gpa: std.mem.Allocator, environ: std.process.Environ, data: []const u8) !void {
    const path = try configPath(io, gpa, environ);
    defer gpa.free(path);
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return error.ConfigWriteFailed;
    var atomic = std.Io.Dir.cwd().createFileAtomic(io, path, .{
        .replace = true,
        .permissions = st.permissions,
    }) catch return error.ConfigWriteFailed;
    defer atomic.deinit(io);
    atomic.file.writeStreamingAll(io, data) catch return error.ConfigWriteFailed;
    atomic.replace(io) catch return error.ConfigWriteFailed;
}

/// 从 ~/.ssh/config 删除一个 Host。多别名行只删指定名字；否则整块删除。
pub fn removeHost(
    io: Io,
    gpa: std.mem.Allocator,
    environ: std.process.Environ,
    alias: []const u8,
) !void {
    const data = try readConfig(io, gpa, environ) orelse return error.HostNotFound;
    defer gpa.free(data);
    const block = findHostBlock(data, alias) orelse return error.HostNotFound;

    const line_end = std.mem.indexOfScalarPos(u8, data, block.start, '\n') orelse data.len;
    var tokens = std.mem.tokenizeAny(u8, std.mem.trim(u8, data[block.start..line_end], " \t\r"), " \t");
    _ = tokens.next();
    var remaining: std.ArrayList([]const u8) = .empty;
    defer remaining.deinit(gpa);
    var total: usize = 0;
    while (tokens.next()) |token| {
        total += 1;
        if (!std.mem.eql(u8, token, alias)) try remaining.append(gpa, token);
    }
    if (total == 0) return error.HostNotFound;

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    if (remaining.items.len > 0) {
        try out.appendSlice(gpa, data[0..block.start]);
        try out.appendSlice(gpa, "Host");
        for (remaining.items) |token| {
            try out.append(gpa, ' ');
            try out.appendSlice(gpa, token);
        }
        if (line_end < data.len) try out.appendSlice(gpa, data[line_end..]) else try out.append(gpa, '\n');
    } else {
        var start = block.start;
        if (start > 0) {
            const before_end = start - 1;
            const prev_nl = if (before_end == 0) null else
                std.mem.lastIndexOfScalar(u8, data[0..before_end], '\n');
            const prev_start = if (prev_nl) |p| p + 1 else 0;
            if (std.mem.eql(u8, std.mem.trim(u8, data[prev_start..start], " \t\r\n"), "# Added by my-tty"))
                start = prev_start;
        }
        try out.appendSlice(gpa, data[0..start]);
        try out.appendSlice(gpa, data[block.end..]);
    }

    try replaceConfig(io, gpa, environ, out.items);
}

/// 读取当前进程用户 ~/.ssh/config 的 Host 名字。文件不存在时返回空列表。
pub fn listHosts(
    io: Io,
    gpa: std.mem.Allocator,
    environ: std.process.Environ,
    out: *std.ArrayList([]const u8),
) !void {
    const path = try configPath(io, gpa, environ);
    defer gpa.free(path);

    const data = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_config_bytes)) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer gpa.free(data);

    try parseHosts(gpa, data, out);
}

/// 把新主机追加到 ~/.ssh/config。只追加，不改动已有内容；同名主机直接报错。
pub fn appendHost(
    io: Io,
    gpa: std.mem.Allocator,
    environ: std.process.Environ,
    spec: AddParams,
) !void {
    if (!validToken(spec.host) or (spec.user.len > 0 and !validToken(spec.user)) or spec.port == 0)
        return error.InvalidCommand;

    const path = try configPath(io, gpa, environ);
    defer gpa.free(path);

    var existing: ?[]u8 = null;
    existing = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_config_bytes)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return error.ConfigUnreadable,
    };
    defer if (existing) |data| gpa.free(data);
    const data = existing orelse "";

    var hosts: std.ArrayList([]const u8) = .empty;
    defer {
        for (hosts.items) |host| gpa.free(host);
        hosts.deinit(gpa);
    }
    parseHosts(gpa, data, &hosts) catch return error.ConfigUnreadable;
    if (contains(hosts.items, spec.host)) return error.HostExists;

    const dir = std.fs.path.dirname(path) orelse return error.ConfigWriteFailed;
    _ = std.Io.Dir.cwd().createDirPathStatus(io, dir, std.Io.File.Permissions.fromMode(0o700)) catch
        return error.ConfigWriteFailed;

    const prefix: []const u8 = if (data.len > 0 and data[data.len - 1] != '\n') "\n" else "";
    const block = if (spec.user.len > 0)
        try std.fmt.allocPrint(
            gpa,
            "{s}\n# Added by my-tty\nHost {s}\n    HostName {s}\n    User {s}\n    Port {d}\n",
            .{ prefix, spec.host, spec.host, spec.user, spec.port },
        )
    else
        try std.fmt.allocPrint(
            gpa,
            "{s}\n# Added by my-tty\nHost {s}\n    HostName {s}\n    Port {d}\n",
            .{ prefix, spec.host, spec.host, spec.port },
        );
    defer gpa.free(block);

    const fd = posix.openat(posix.AT.FDCWD, path, .{
        .ACCMODE = .WRONLY,
        .APPEND = true,
        .CREAT = true,
        .CLOEXEC = true,
    }, 0o600) catch return error.ConfigWriteFailed;
    defer _ = linux.close(fd);

    if (!writeAll(fd, block)) return error.ConfigWriteFailed;
}

fn writeAll(fd: posix.fd_t, data: []const u8) bool {
    var offset: usize = 0;
    while (offset < data.len) {
        const rc = linux.write(fd, data.ptr + offset, data.len - offset);
        const signed: isize = @bitCast(rc);
        if (signed <= 0) return false;
        offset += @intCast(signed);
    }
    return true;
}

/// 用 /proc/<server pid>/exe 作为 SSH_ASKPASS。ssh 调起它时，main 会检测
/// MYTTY_SSH_ASKPASS 并只把 MYTTY_SSH_PASSWORD 写到 stdout。
pub fn askpassPath(gpa: std.mem.Allocator) ![]u8 {
    return std.fmt.allocPrint(gpa, "/proc/{d}/exe", .{linux.getpid()});
}

test "ssh add command parsing" {
    const one = try parseAddCommand("ssh deploy@example.com");
    try std.testing.expectEqualStrings("example.com", one.host);
    try std.testing.expectEqualStrings("deploy", one.user);
    try std.testing.expectEqual(@as(u16, 22), one.port);

    const two = try parseAddCommand("ssh -p 2222 root@10.0.0.12");
    try std.testing.expectEqualStrings("10.0.0.12", two.host);
    try std.testing.expectEqualStrings("root", two.user);
    try std.testing.expectEqual(@as(u16, 2222), two.port);

    const three = try parseAddCommand("ssh -l deploy example.com -p 2200");
    try std.testing.expectEqualStrings("deploy", three.user);
    try std.testing.expectEqual(@as(u16, 2200), three.port);

    try std.testing.expectError(error.InvalidCommand, parseAddCommand(""));
    try std.testing.expectError(error.InvalidCommand, parseAddCommand("scp root@example.com:/tmp"));
    try std.testing.expectError(error.InvalidCommand, parseAddCommand("ssh -oProxyCommand=id example.com"));
    try std.testing.expectError(error.InvalidCommand, parseAddCommand("ssh -p 0 example.com"));
    try std.testing.expectError(error.InvalidCommand, parseAddCommand("ssh a@b@example.com"));
    try std.testing.expectError(error.InvalidCommand, parseAddCommand("ssh deploy@ -p 22"));
    try std.testing.expectError(error.InvalidCommand, parseAddCommand("ssh example.com extra"));
}

test "ssh config host names" {
    var hosts: std.ArrayList([]const u8) = .empty;
    defer {
        for (hosts.items) |host| std.testing.allocator.free(host);
        hosts.deinit(std.testing.allocator);
    }

    const cfg =
        \\# comment
        \\Host prod
        \\    HostName 10.0.0.12
        \\    User root
        \\
        \\Host dev staging
        \\    User deploy
        \\
        \\Host *
        \\    ServerAliveInterval 30
        \\
        \\Host prod
        \\    Port 2222
        \\
        \\Host !blocked
        \\
        \\host lower
        \\    HostName lower.example
        \\    # trailing comment
        \\
    ;
    try parseHosts(std.testing.allocator, cfg, &hosts);

    try std.testing.expectEqual(@as(usize, 4), hosts.items.len);
    try std.testing.expectEqualStrings("prod", hosts.items[0]);
    try std.testing.expectEqualStrings("dev", hosts.items[1]);
    try std.testing.expectEqualStrings("staging", hosts.items[2]);
    try std.testing.expectEqualStrings("lower", hosts.items[3]);
}
