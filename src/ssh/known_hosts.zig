//! known_hosts 读取、比对与追加。

const std = @import("std");
const Io = std.Io;
const file_io = @import("../file_io.zig");
const crypto = std.crypto;
const Sha1 = crypto.hash.Sha1;
const HmacSha1 = crypto.auth.hmac.HmacSha1;
const base64 = std.base64;
const glob = @import("glob.zig");

pub const Verdict = enum { match, changed, revoked, unknown };

fn decode64(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var t = text;
    while (t.len > 0 and t[t.len - 1] == '=') t = t[0 .. t.len - 1];
    const size = base64.standard_no_pad.Decoder.calcSizeForSlice(t) catch return error.InvalidBase64;
    const out = try alloc.alloc(u8, size);
    errdefer alloc.free(out);
    base64.standard_no_pad.Decoder.decode(out, t) catch return error.InvalidBase64;
    return out;
}

/// known_hosts 的主机字段（明文逗号分隔或 |1| 哈希形式）是否命中 names。
fn hostFieldMatches(alloc: std.mem.Allocator, field: []const u8, names: []const []const u8) bool {
    if (std.mem.startsWith(u8, field, "|1|")) return matchesHashed(alloc, field, names);
    var hs = std.mem.splitScalar(u8, field, ',');
    var matched = false;
    while (hs.next()) |raw_pattern| {
        var pattern = raw_pattern;
        var negated = false;
        if (pattern.len > 0 and pattern[0] == '!') {
            negated = true;
            pattern = pattern[1..];
        }
        for (names) |name| {
            if (!glob.match(pattern, name)) continue;
            if (negated) return false;
            matched = true;
        }
    }
    return matched;
}

/// 本地 known_hosts 里的主机名：非 22 端口写作 [host]:port。
pub fn hostKeyName(alloc: std.mem.Allocator, host: []const u8, port: u16) ![]u8 {
    if (port == 22) return alloc.dupe(u8, host);
    return std.fmt.allocPrint(alloc, "[{s}]:{d}", .{ host, port });
}

fn matchesHashed(alloc: std.mem.Allocator, field: []const u8, names: []const []const u8) bool {
    var it = std.mem.splitScalar(u8, field, '|');
    _ = it.next(); // 空
    const kind = it.next() orelse return false;
    if (!std.mem.eql(u8, kind, "1")) return false;
    const salt_b64 = it.next() orelse return false;
    const hash_b64 = it.next() orelse return false;
    if (it.next() != null) return false;

    const salt = decode64(alloc, salt_b64) catch return false;
    defer alloc.free(salt);
    const want = decode64(alloc, hash_b64) catch return false;
    defer alloc.free(want);

    for (names) |name| {
        var mac: [Sha1.digest_length]u8 = undefined;
        HmacSha1.create(&mac, name, salt);
        if (std.mem.eql(u8, &mac, want)) return true;
    }
    return false;
}

/// 检查一份 known_hosts 文件。revoked 也按 changed 处理。
fn checkFile(io: Io, alloc: std.mem.Allocator, path: []const u8, names: []const []const u8, blob: []const u8) !?Verdict {
    const data = file_io.readAlloc(io, alloc, path, true, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer alloc.free(data);

    var matched = false;
    var changed = false;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        var line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var revoked = false;
        if (std.mem.startsWith(u8, line, "@revoked ")) {
            revoked = true;
            line = std.mem.trimStart(u8, line["@revoked ".len..], " \t");
        } else if (std.mem.startsWith(u8, line, "@cert-authority ")) {
            // @cert-authority 行保存的是 CA 公钥，不是主机密钥；混进普通
            // 主机密钥比对会被误判成“主机密钥已变化”，交由 checkAuthority 处理。
            continue;
        }

        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const host_field = fields.next() orelse continue;
        _ = fields.next() orelse continue; // key type
        const key_b64 = fields.next() orelse continue;

        if (!hostFieldMatches(alloc, host_field, names)) continue;

        const key = decode64(alloc, key_b64) catch continue;
        defer alloc.free(key);
        if (std.mem.eql(u8, key, blob)) {
            if (revoked) return .revoked;
            matched = true;
            continue;
        }
        // @revoked 只吊销列出的那把钥匙，不匹配的条目不影响其它候选。
        if (!revoked) changed = true;
    }
    if (matched) return .match;
    return if (changed) .changed else null;
}

pub fn check(
    io: Io,
    alloc: std.mem.Allocator,
    files: []const []const u8,
    host: []const u8,
    port: u16,
    blob: []const u8,
) !Verdict {
    const name = try hostKeyName(alloc, host, port);
    defer alloc.free(name);
    // 非 22 端口的主机名在 known_hosts 里只以 [host]:port 形式匹配；
    // 再用裸 host 兜底会把 22 端口的固定密钥错误地沿用到别的端口。
    const names = [_][]const u8{name};

    var matched = false;
    var changed = false;
    for (files) |path| {
        const v = try checkFile(io, alloc, path, &names, blob);
        if (v) |verdict| switch (verdict) {
            .match => matched = true,
            .changed => changed = true,
            .revoked => return .revoked,
            .unknown => {}, // checkFile 只返回 match/changed/revoked
        };
    }
    if (matched) return .match;
    return if (changed) .changed else .unknown;
}

/// 证书主机：known_hosts 里保存的是 CA 公钥，用 @cert-authority 标记。
pub fn checkAuthority(
    io: Io,
    alloc: std.mem.Allocator,
    files: []const []const u8,
    host: []const u8,
    port: u16,
    ca_blob: []const u8,
) !bool {
    const name = try hostKeyName(alloc, host, port);
    defer alloc.free(name);
    const names = [_][]const u8{name};

    for (files) |path| {
        const data = file_io.readAlloc(io, alloc, path, true, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer alloc.free(data);
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |raw| {
            var line = std.mem.trim(u8, raw, " \t\r");
            if (!std.mem.startsWith(u8, line, "@cert-authority ")) continue;
            line = std.mem.trimStart(u8, line["@cert-authority ".len..], " \t");
            var fields = std.mem.tokenizeAny(u8, line, " \t");
            const host_field = fields.next() orelse continue;
            _ = fields.next() orelse continue; // key type
            const key_b64 = fields.next() orelse continue;

            if (!hostFieldMatches(alloc, host_field, &names)) continue;
            const key = decode64(alloc, key_b64) catch continue;
            defer alloc.free(key);
            if (std.mem.eql(u8, key, ca_blob)) return true;
        }
    }
    return false;
}

pub fn appendAuthority(io: Io, alloc: std.mem.Allocator, path: []const u8, host: []const u8, port: u16, ca_blob: []const u8) !void {
    try appendLine(io, alloc, path, host, port, ca_blob, "@cert-authority ");
}

pub fn append(io: Io, alloc: std.mem.Allocator, path: []const u8, host: []const u8, port: u16, blob: []const u8) !void {
    return appendLine(io, alloc, path, host, port, blob, "");
}

fn formatLine(alloc: std.mem.Allocator, host: []const u8, port: u16, blob: []const u8, prefix: []const u8) ![]u8 {
    const name = try hostKeyName(alloc, host, port);
    defer alloc.free(name);

    var key_type: []const u8 = "unknown";
    if (blob.len >= 4) {
        const n = std.mem.readInt(u32, blob[0..4], .big);
        if (n <= blob.len - 4) key_type = blob[4..][0..n];
    }

    const enc = base64.standard_no_pad.Encoder;
    const size = enc.calcSize(blob.len);
    const b64 = try alloc.alloc(u8, size);
    defer alloc.free(b64);
    _ = enc.encode(b64, blob);

    var line: std.ArrayList(u8) = .empty;
    errdefer line.deinit(alloc);
    try line.appendSlice(alloc, prefix);
    try line.appendSlice(alloc, name);
    try line.append(alloc, ' ');
    try line.appendSlice(alloc, key_type);
    try line.append(alloc, ' ');
    try line.appendSlice(alloc, b64);
    try line.append(alloc, '\n');
    return line.toOwnedSlice(alloc);
}

fn appendLine(io: Io, alloc: std.mem.Allocator, path: []const u8, host: []const u8, port: u16, blob: []const u8, prefix: []const u8) !void {
    const line = try formatLine(alloc, host, port, blob, prefix);
    defer alloc.free(line);

    _ = std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path) orelse ".") catch {};
    const f = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .read = true });
    defer f.close(io);
    const end = try f.stat(io);
    var pos = end.size;
    if (pos > 0) {
        var last: [1]u8 = undefined;
        const got = try f.readPositionalAll(io, &last, pos - 1);
        if (got == 1 and last[0] != '\n') {
            // 已有文件末尾没有换行时先补一个，否则新条目会和上一行粘在一起。
            try f.writePositionalAll(io, "\n", pos);
            pos += 1;
        }
    }
    try f.writePositionalAll(io, line, pos);
}

/// 主机密钥变化且用户确认后，用新 key 替换该主机在 known_hosts 里的旧条目。
/// 只删普通主机行，保留 @revoked/@cert-authority；否则下次连接仍会拿旧 key
/// 比对，反复弹“主机密钥已变化”。
fn replaceLine(io: Io, alloc: std.mem.Allocator, path: []const u8, host: []const u8, port: u16, blob: []const u8) !void {
    const name = try hostKeyName(alloc, host, port);
    defer alloc.free(name);
    const names = [_][]const u8{name};

    // 写临时文件再 replace 会覆盖符号链接本身；先解析到真实目标，保留链接。
    var owned_target: ?[]u8 = null;
    defer if (owned_target) |t| alloc.free(t);
    var target: []const u8 = path;
    if (std.Io.Dir.cwd().realPathFileAlloc(io, path, alloc)) |resolved| {
        owned_target = resolved[0 .. resolved.len + 1];
        target = resolved;
    } else |_| {}

    const old = file_io.readAlloc(io, alloc, target, true, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => try alloc.dupe(u8, ""),
        else => return err,
    };
    defer alloc.free(old);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var lines = std.mem.splitScalar(u8, old, '\n');
    while (lines.next()) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r");
        if (trimmed.len == 0) continue;
        var drop = false;
        if (trimmed[0] != '#') {
            var line = trimmed;
            var marker = false;
            if (std.mem.startsWith(u8, line, "@revoked ")) {
                marker = true;
                line = std.mem.trimStart(u8, line["@revoked ".len..], " \t");
            } else if (std.mem.startsWith(u8, line, "@cert-authority ")) {
                marker = true;
                line = std.mem.trimStart(u8, line["@cert-authority ".len..], " \t");
            }
            if (!marker) {
                var fields = std.mem.tokenizeAny(u8, line, " \t");
                if (fields.next()) |hf| drop = hostFieldMatches(alloc, hf, &names);
            }
        }
        if (drop) continue;
        try out.appendSlice(alloc, raw);
        try out.append(alloc, '\n');
    }
    const line = try formatLine(alloc, host, port, blob, "");
    defer alloc.free(line);
    try out.appendSlice(alloc, line);

    _ = std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(target) orelse ".") catch {};
    const st = std.Io.Dir.cwd().statFile(io, target, .{}) catch null;
    var atomic = if (st) |s|
        std.Io.Dir.cwd().createFileAtomic(io, target, .{ .replace = true, .permissions = s.permissions }) catch
            return error.KnownHostsWriteFailed
    else
        std.Io.Dir.cwd().createFileAtomic(io, target, .{ .replace = true }) catch
            return error.KnownHostsWriteFailed;
    defer atomic.deinit(io);
    atomic.file.writeStreamingAll(io, out.items) catch return error.KnownHostsWriteFailed;
    atomic.replace(io) catch return error.KnownHostsWriteFailed;
}

pub fn replace(io: Io, alloc: std.mem.Allocator, path: []const u8, host: []const u8, port: u16, blob: []const u8) !void {
    return replaceLine(io, alloc, path, host, port, blob);
}

test "hashed known_hosts entry matches" {
    var salt: [20]u8 = undefined;
    for (&salt, 0..) |*b, i| b.* = @intCast(i);
    var mac: [Sha1.digest_length]u8 = undefined;
    HmacSha1.create(&mac, "example.com", &salt);
    const enc = base64.standard_no_pad.Encoder;
    var salt_b64: [64]u8 = undefined;
    var hash_b64: [64]u8 = undefined;
    const s1 = enc.encode(salt_b64[0..], &salt);
    const s2 = enc.encode(hash_b64[0..], &mac);
    const field = try std.fmt.allocPrint(std.testing.allocator, "|1|{s}|{s}", .{ s1, s2 });
    defer std.testing.allocator.free(field);
    try std.testing.expect(matchesHashed(std.testing.allocator, field, &.{"example.com"}));
}

test "revoked key is reported separately" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const blob = "\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x04key!";
    const enc = base64.standard_no_pad.Encoder;
    var b64_buf: [128]u8 = undefined;
    const b64 = enc.encode(&b64_buf, blob);

    const line = try std.fmt.allocPrint(std.testing.allocator, "@revoked revoked.example ssh-ed25519 {s}\n", .{b64});
    defer std.testing.allocator.free(line);
    var f = try tmp.dir.createFile(io, "known_hosts", .{});
    defer f.close(io);
    try f.writePositionalAll(io, line, 0);

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &path_buf);
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/known_hosts", .{path_buf[0..len]});
    defer std.testing.allocator.free(path);

    const files = [_][]const u8{path};
    try std.testing.expectEqual(Verdict.revoked, try check(io, std.testing.allocator, &files, "revoked.example", 22, blob));
}

test "changed host key replaces the old entry" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const old_blob = "\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x04old!";
    const new_blob = "\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x04new!";
    const other_blob = "\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x05other";
    const enc = base64.standard_no_pad.Encoder;
    var old_b64_buf: [128]u8 = undefined;
    var other_b64_buf: [128]u8 = undefined;
    const old_b64 = enc.encode(&old_b64_buf, old_blob);
    const other_b64 = enc.encode(&other_b64_buf, other_blob);

    const old_line = try std.fmt.allocPrint(alloc, "changed.example ssh-ed25519 {s}\nother.example ssh-ed25519 {s}\n", .{ old_b64, other_b64 });
    defer alloc.free(old_line);
    var f = try tmp.dir.createFile(io, "known_hosts", .{});
    defer f.close(io);
    try f.writePositionalAll(io, old_line, 0);

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &path_buf);
    const path = try std.fmt.allocPrint(alloc, "{s}/known_hosts", .{path_buf[0..len]});
    defer alloc.free(path);

    try replace(io, alloc, path, "changed.example", 22, new_blob);
    const data = try file_io.readAlloc(io, alloc, path, true, .limited(4096));
    defer alloc.free(data);

    var new_b64_buf: [128]u8 = undefined;
    const new_b64 = enc.encode(&new_b64_buf, new_blob);
    try std.testing.expect(std.mem.indexOf(u8, data, old_b64) == null);
    try std.testing.expect(std.mem.indexOf(u8, data, new_b64) != null);
    try std.testing.expect(std.mem.indexOf(u8, data, other_b64) != null);
}

test "cert authority entries do not look like changed host keys" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const host_blob = "\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x04host";
    const ca_blob = "\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x02ca";
    const enc = base64.standard_no_pad.Encoder;
    var ca_b64_buf: [128]u8 = undefined;
    const ca_b64 = enc.encode(&ca_b64_buf, ca_blob);
    const line = try std.fmt.allocPrint(alloc, "@cert-authority ca.example ssh-ed25519 {s}\n", .{ca_b64});
    defer alloc.free(line);
    var f = try tmp.dir.createFile(io, "known_hosts", .{});
    defer f.close(io);
    try f.writePositionalAll(io, line, 0);

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &path_buf);
    const path = try std.fmt.allocPrint(alloc, "{s}/known_hosts", .{path_buf[0..len]});
    defer alloc.free(path);

    const files = [_][]const u8{path};
    try std.testing.expectEqual(
        Verdict.unknown,
        try check(io, alloc, &files, "ca.example", 22, host_blob),
    );
}

test "append adds a newline before the new entry" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var f = try tmp.dir.createFile(io, "known_hosts", .{});
    try f.writePositionalAll(io, "existing.example ssh-ed25519 AAAA", 0);
    f.close(io);

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &path_buf);
    const path = try std.fmt.allocPrint(alloc, "{s}/known_hosts", .{path_buf[0..len]});
    defer alloc.free(path);

    const blob = "\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x02key";
    try append(io, alloc, path, "new.example", 22, blob);
    const data = try file_io.readAlloc(io, alloc, path, true, .limited(4096));
    defer alloc.free(data);
    try std.testing.expect(std.mem.startsWith(u8, data, "existing.example ssh-ed25519 AAAA\nnew.example "));
}
