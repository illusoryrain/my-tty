//! ~/.ssh/config 的读取与 Host 解析。

const std = @import("std");
const Io = std.Io;
const pty = @import("../pty.zig");

pub const Strict = enum { yes, accept_new, no };

pub const Resolved = struct {
    alloc: std.mem.Allocator,
    host_name: []u8,
    user: []u8,
    port: u16 = 22,
    identity_files: std.ArrayList([]u8) = .empty,
    certificate_files: std.ArrayList([]u8) = .empty,
    identities_only: bool = false,
    user_known_hosts: std.ArrayList([]u8) = .empty,
    global_known_hosts: std.ArrayList([]u8) = .empty,
    /// 配置写成 `none` 时禁用对应的 known_hosts，而不是回退到默认路径。
    user_known_hosts_none: bool = false,
    global_known_hosts_none: bool = false,
    strict: Strict = .accept_new,
    host_key_alias: ?[]u8 = null,
    proxy_jump: ?[]u8 = null,
    connect_timeout: u32 = 0,
    server_alive_interval: u32 = 0,
    server_alive_count_max: u32 = 3,

    pub fn deinit(self: *Resolved) void {
        self.alloc.free(self.host_name);
        self.alloc.free(self.user);
        for (self.identity_files.items) |p| self.alloc.free(p);
        self.identity_files.deinit(self.alloc);
        for (self.certificate_files.items) |p| self.alloc.free(p);
        self.certificate_files.deinit(self.alloc);
        for (self.user_known_hosts.items) |p| self.alloc.free(p);
        self.user_known_hosts.deinit(self.alloc);
        for (self.global_known_hosts.items) |p| self.alloc.free(p);
        self.global_known_hosts.deinit(self.alloc);
        if (self.host_key_alias) |p| self.alloc.free(p);
        if (self.proxy_jump) |p| self.alloc.free(p);
    }
};

const State = struct {
    io: Io,
    alloc: std.mem.Allocator,
    alias: []const u8,
    out: *Resolved,
    user: []u8,
    home: []const u8,
    depth: usize = 0,
    seen_hostname: bool = false,
    seen_user: bool = false,
    seen_port: bool = false,
    seen_identities_only: bool = false,
    seen_strict: bool = false,
    seen_host_key_alias: bool = false,
    seen_proxy_jump: bool = false,
    seen_connect_timeout: bool = false,
    seen_alive_interval: bool = false,
    seen_alive_count: bool = false,
    seen_user_known_hosts: bool = false,
    seen_global_known_hosts: bool = false,
    active: bool = true,
};

pub const Error = error{
    ConfigUnreadable,
    UnsupportedKeyword,
    UnsupportedMatch,
} || std.mem.Allocator.Error;

pub fn configPath(io: Io, alloc: std.mem.Allocator, environ: std.process.Environ) ![]u8 {
    const home = try pty.resolveHome(io, alloc, environ);
    defer alloc.free(home);
    return std.fmt.allocPrint(alloc, "{s}/.ssh/config", .{home});
}

pub fn resolve(
    io: Io,
    alloc: std.mem.Allocator,
    environ: std.process.Environ,
    alias: []const u8,
) Error!Resolved {
    const home = pty.resolveHome(io, alloc, environ) catch return error.ConfigUnreadable;
    defer alloc.free(home);

    const path = try std.fmt.allocPrint(alloc, "{s}/.ssh/config", .{home});
    defer alloc.free(path);

    const user = blk: {
        if (environ.getPosix("USER")) |u| break :blk try alloc.dupe(u8, u);
        break :blk try alloc.dupe(u8, "root");
    };

    var out = Resolved{
        .alloc = alloc,
        .host_name = try alloc.dupe(u8, alias),
        .user = user,
    };
    errdefer out.deinit();

    var st = State{ .io = io, .alloc = alloc, .alias = alias, .out = &out, .user = out.user, .home = home };
    try parseFile(&st, path);
    return out;
}

fn parseFile(st: *State, path: []const u8) Error!void {
    if (st.depth > 16) return error.ConfigUnreadable;
    const data = Io.Dir.cwd().readFileAlloc(st.io, path, st.alloc, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return error.ConfigUnreadable,
    };
    defer st.alloc.free(data);

    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        const line = stripInlineComment(std.mem.trim(u8, raw, " \t\r"));
        if (line.len == 0 or line[0] == '#') continue;

        const key_end = std.mem.indexOfAny(u8, line, " \t=") orelse line.len;
        const key = line[0..key_end];
        var value = std.mem.trim(u8, line[key_end..], " \t=");
        if (value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"') value = value[1 .. value.len - 1];

        if (std.ascii.eqlIgnoreCase(key, "Host")) {
            st.active = hostListMatches(value, st.alias);
            continue;
        }
        if (std.ascii.eqlIgnoreCase(key, "Match")) {
            st.active = try matchCondition(st, value);
            continue;
        }
        if (std.ascii.eqlIgnoreCase(key, "Include")) {
            try include(st, value);
            continue;
        }
        if (!st.active) continue;
        try applyKeyword(st, key, value);
    }
}

/// 行尾注释：OpenSSH 把空白后的 `#` 当注释（引号内的 `#` 和紧贴值的
/// `foo#bar` 不算）。不处理的话 `User root # login` 会把整段当用户名，
/// 终端 ssh 能登录、这里密码永远认证失败。
fn stripInlineComment(line: []const u8) []const u8 {
    var in_quote = false;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const ch = line[i];
        if (in_quote and ch == '\\' and i + 1 < line.len) {
            i += 1;
            continue;
        }
        if (ch == '"') {
            in_quote = !in_quote;
            continue;
        }
        if (ch == '#' and !in_quote and (i == 0 or line[i - 1] == ' ' or line[i - 1] == '\t'))
            return std.mem.trimEnd(u8, line[0..i], " \t");
    }
    return line;
}

fn include(st: *State, value: []const u8) Error!void {
    // Include 里的 Host 只影响被包含文件；返回后恢复父文件的 Host 上下文。
    // 否则 `Host x / Include other.conf / User root` 在 other.conf 以不匹配的
    // Host 结尾时，后面的 User/Port 会被静默跳过，登录用户就错了。
    const saved_active = st.active;
    defer st.active = saved_active;

    var pattern = value;
    var owned: ?[]u8 = null;
    defer if (owned) |p| st.alloc.free(p);
    if (pattern.len > 0 and pattern[0] == '~') {
        owned = try std.fmt.allocPrint(st.alloc, "{s}{s}", .{ st.home, pattern[1..] });
        pattern = owned.?;
    } else if (pattern.len > 0 and pattern[0] != '/') {
        owned = try std.fmt.allocPrint(st.alloc, "{s}/.ssh/{s}", .{ st.home, pattern });
        pattern = owned.?;
    }

    if (std.mem.endsWith(u8, pattern, "/*")) {
        const dir_path = pattern[0 .. pattern.len - 2];
        var dir = Io.Dir.cwd().openDir(st.io, dir_path, .{ .iterate = true }) catch return;
        defer dir.close(st.io);
        var it = dir.iterate();
        while (it.next(st.io) catch return) |entry| {
            if (entry.kind != .file) continue;
            const full = try std.fmt.allocPrint(st.alloc, "{s}/{s}", .{ dir_path, entry.name });
            defer st.alloc.free(full);
            st.depth += 1;
            defer st.depth -= 1;
            try parseFile(st, full);
        }
        return;
    }
    st.depth += 1;
    defer st.depth -= 1;
    try parseFile(st, pattern);
}

fn hostListMatches(list: []const u8, alias: []const u8) bool {
    var positive = false;
    var it = std.mem.tokenizeAny(u8, list, " \t,");
    while (it.next()) |raw| {
        const negated = raw.len > 0 and raw[0] == '!';
        const pattern = if (negated) raw[1..] else raw;
        if (!globMatch(pattern, alias)) continue;
        if (negated) return false;
        positive = true;
    }
    return positive;
}

fn globMatch(pattern: []const u8, text: []const u8) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    while (ti < text.len) {
        if (pi < pattern.len and (pattern[pi] == '?' or pattern[pi] == text[ti])) {
            pi += 1;
            ti += 1;
        } else if (pi < pattern.len and pattern[pi] == '*') {
            star = pi;
            mark = ti;
            pi += 1;
        } else if (star) |s| {
            pi = s + 1;
            mark += 1;
            ti = mark;
        } else return false;
    }
    while (pi < pattern.len and pattern[pi] == '*') pi += 1;
    return pi == pattern.len;
}

fn matchCondition(st: *State, value: []const u8) Error!bool {
    var rest = std.mem.trim(u8, value, " \t");
    var ok = true;
    while (rest.len > 0) {
        const end = std.mem.indexOfAny(u8, rest, " \t") orelse rest.len;
        const key = rest[0..end];
        rest = std.mem.trim(u8, rest[end..], " \t");

        var arg: []const u8 = "";
        if (rest.len > 0 and rest[0] == '"') {
            const close = std.mem.indexOfScalarPos(u8, rest, 1, '"') orelse return error.UnsupportedMatch;
            arg = rest[1..close];
            rest = std.mem.trim(u8, rest[close + 1 ..], " \t");
        } else {
            const aend = std.mem.indexOfAny(u8, rest, " \t") orelse rest.len;
            arg = rest[0..aend];
            rest = std.mem.trim(u8, rest[aend..], " \t");
        }

        if (std.ascii.eqlIgnoreCase(key, "all")) {
            continue;
        } else if (std.ascii.eqlIgnoreCase(key, "host") or std.ascii.eqlIgnoreCase(key, "originalhost")) {
            if (!hostListMatches(arg, st.alias)) ok = false;
        } else if (std.ascii.eqlIgnoreCase(key, "user")) {
            if (!globMatch(arg, st.user)) ok = false;
        } else {
            return error.UnsupportedMatch;
        }
    }
    return ok;
}

fn setOnceStr(st: *State, seen: *bool, target: *[]u8, value: []const u8) Error!void {
    if (seen.*) return;
    seen.* = true;
    st.alloc.free(target.*);
    target.* = try st.alloc.dupe(u8, value);
}

fn applyKeyword(st: *State, key: []const u8, value: []const u8) Error!void {
    const out = st.out;
    if (std.ascii.eqlIgnoreCase(key, "HostName")) return setOnceStr(st, &st.seen_hostname, &out.host_name, value);
    if (std.ascii.eqlIgnoreCase(key, "User")) {
        try setOnceStr(st, &st.seen_user, &out.user, value);
        st.user = out.user;
        return;
    }
    if (std.ascii.eqlIgnoreCase(key, "Port")) {
        if (st.seen_port) return;
        st.seen_port = true;
        out.port = std.fmt.parseInt(u16, value, 10) catch return error.ConfigUnreadable;
        return;
    }
    if (std.ascii.eqlIgnoreCase(key, "IdentityFile")) {
        try out.identity_files.append(st.alloc, try expandPath(st, value));
        return;
    }
    if (std.ascii.eqlIgnoreCase(key, "CertificateFile")) {
        try out.certificate_files.append(st.alloc, try expandPath(st, value));
        return;
    }
    if (std.ascii.eqlIgnoreCase(key, "IdentitiesOnly")) {
        if (st.seen_identities_only) return;
        st.seen_identities_only = true;
        out.identities_only = std.ascii.eqlIgnoreCase(value, "yes") or std.ascii.eqlIgnoreCase(value, "true");
        return;
    }
    if (std.ascii.eqlIgnoreCase(key, "UserKnownHostsFile")) {
        if (st.seen_user_known_hosts) return;
        st.seen_user_known_hosts = true;
        var it = std.mem.tokenizeAny(u8, value, " \t");
        while (it.next()) |item| {
            if (std.mem.eql(u8, item, "none")) {
                out.user_known_hosts_none = true;
                continue;
            }
            try out.user_known_hosts.append(st.alloc, try expandPath(st, item));
        }
        return;
    }
    if (std.ascii.eqlIgnoreCase(key, "GlobalKnownHostsFile")) {
        if (st.seen_global_known_hosts) return;
        st.seen_global_known_hosts = true;
        var it = std.mem.tokenizeAny(u8, value, " \t");
        while (it.next()) |item| {
            if (std.mem.eql(u8, item, "none")) {
                out.global_known_hosts_none = true;
                continue;
            }
            try out.global_known_hosts.append(st.alloc, try expandPath(st, item));
        }
        return;
    }
    if (std.ascii.eqlIgnoreCase(key, "StrictHostKeyChecking")) {
        if (st.seen_strict) return;
        st.seen_strict = true;
        if (std.ascii.eqlIgnoreCase(value, "yes")) out.strict = .yes else if (std.ascii.eqlIgnoreCase(value, "no") or std.ascii.eqlIgnoreCase(value, "off"))
            out.strict = .no
        else
            out.strict = .accept_new;
        return;
    }
    if (std.ascii.eqlIgnoreCase(key, "HostKeyAlias")) {
        if (st.seen_host_key_alias) return;
        st.seen_host_key_alias = true;
        out.host_key_alias = try st.alloc.dupe(u8, value);
        return;
    }
    if (std.ascii.eqlIgnoreCase(key, "ProxyJump")) {
        if (st.seen_proxy_jump) return;
        st.seen_proxy_jump = true;
        // `ProxyJump none` 是 OpenSSH 用来取消上层默认跳板的写法。
        if (std.ascii.eqlIgnoreCase(value, "none")) return;
        out.proxy_jump = try st.alloc.dupe(u8, value);
        return;
    }
    if (std.ascii.eqlIgnoreCase(key, "ConnectTimeout")) {
        if (st.seen_connect_timeout) return;
        st.seen_connect_timeout = true;
        out.connect_timeout = std.fmt.parseInt(u32, value, 10) catch 0;
        return;
    }
    if (std.ascii.eqlIgnoreCase(key, "ServerAliveInterval")) {
        if (st.seen_alive_interval) return;
        st.seen_alive_interval = true;
        out.server_alive_interval = std.fmt.parseInt(u32, value, 10) catch 0;
        return;
    }
    if (std.ascii.eqlIgnoreCase(key, "ServerAliveCountMax")) {
        if (st.seen_alive_count) return;
        st.seen_alive_count = true;
        out.server_alive_count_max = std.fmt.parseInt(u32, value, 10) catch 3;
        return;
    }

    // 明确不兑现的关键字：静默忽略会让用户以为配置生效了。
    if (std.ascii.eqlIgnoreCase(key, "Ciphers") or
        std.ascii.eqlIgnoreCase(key, "KexAlgorithms") or
        std.ascii.eqlIgnoreCase(key, "HostKeyAlgorithms") or
        std.ascii.eqlIgnoreCase(key, "PubkeyAcceptedAlgorithms") or
        std.ascii.eqlIgnoreCase(key, "PubkeyAcceptedKeyTypes"))
        return error.UnsupportedKeyword;
    if (std.ascii.eqlIgnoreCase(key, "Compression") and !std.ascii.eqlIgnoreCase(value, "no"))
        return error.UnsupportedKeyword;
    if (std.ascii.eqlIgnoreCase(key, "ProxyCommand")) {
        // `ProxyCommand none` 同样是取消默认代理，不是真正的外部命令。
        if (std.ascii.eqlIgnoreCase(value, "none")) return;
        return error.UnsupportedKeyword;
    }

    // 其它关键字（ForwardAgent、SendEnv 等）与连接无关，忽略。
}

fn expandPath(st: *State, value: []const u8) Error![]u8 {
    if (value.len > 0 and value[0] == '~') {
        return std.fmt.allocPrint(st.alloc, "{s}{s}", .{ st.home, value[1..] });
    }
    if (value.len > 0 and value[0] != '/') {
        return std.fmt.allocPrint(st.alloc, "{s}/.ssh/{s}", .{ st.home, value });
    }
    return st.alloc.dupe(u8, value);
}

test "host patterns" {
    try std.testing.expect(hostListMatches("prod", "prod"));
    try std.testing.expect(hostListMatches("prod staging", "staging"));
    try std.testing.expect(!hostListMatches("prod !blocked", "blocked"));
    try std.testing.expect(hostListMatches("*", "anything"));
    try std.testing.expect(!hostListMatches("*", "anything") == false);
}

test "glob matching" {
    try std.testing.expect(globMatch("*.example.com", "a.example.com"));
    try std.testing.expect(!globMatch("*.example.com", "example.com"));
}

test "inline comments are ignored like OpenSSH" {
    try std.testing.expectEqualStrings("User root", stripInlineComment("User root # login user"));
    try std.testing.expectEqualStrings("Port 22", stripInlineComment("Port 22\t# default"));
    try std.testing.expectEqualStrings("User foo#bar", stripInlineComment("User foo#bar"));
    try std.testing.expectEqualStrings("User \"foo # bar\"", stripInlineComment("User \"foo # bar\" # comment"));
    try std.testing.expectEqualStrings("", stripInlineComment("# whole line"));
}
