//! known_hosts 读取、比对与追加。

const std = @import("std");
const Io = std.Io;
const crypto = std.crypto;
const Sha1 = crypto.hash.Sha1;
const HmacSha1 = crypto.auth.hmac.HmacSha1;
const base64 = std.base64;

pub const Verdict = enum { match, changed, revoked, unknown };

pub const Strict = enum { yes, accept_new, no };

fn decode64(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var t = text;
    while (t.len > 0 and t[t.len - 1] == '=') t = t[0 .. t.len - 1];
    const size = base64.standard_no_pad.Decoder.calcSizeForSlice(t) catch return error.InvalidBase64;
    const out = try alloc.alloc(u8, size);
    errdefer alloc.free(out);
    base64.standard_no_pad.Decoder.decode(out, t) catch return error.InvalidBase64;
    return out;
}

fn hostMatches(pattern: []const u8, host: []const u8) bool {
    // 只支持 OpenSSH 的通配符：* 匹配任意串，? 匹配单个字符。
    var pi: usize = 0;
    var hi: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    while (hi < host.len) {
        if (pi < pattern.len and (pattern[pi] == '?' or pattern[pi] == host[hi])) {
            pi += 1;
            hi += 1;
        } else if (pi < pattern.len and pattern[pi] == '*') {
            star = pi;
            mark = hi;
            pi += 1;
        } else if (star) |s| {
            pi = s + 1;
            mark += 1;
            hi = mark;
        } else return false;
    }
    while (pi < pattern.len and pattern[pi] == '*') pi += 1;
    return pi == pattern.len;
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
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer alloc.free(data);

    var result: ?Verdict = null;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        var line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var revoked = false;
        if (std.mem.startsWith(u8, line, "@revoked ")) {
            revoked = true;
            line = std.mem.trimStart(u8, line["@revoked ".len..], " \t");
        } else if (std.mem.startsWith(u8, line, "@cert-authority ")) {
            line = std.mem.trimStart(u8, line["@cert-authority ".len..], " \t");
        }

        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const host_field = fields.next() orelse continue;
        const key_type = fields.next() orelse continue;
        const key_b64 = fields.next() orelse continue;
        _ = key_type;

        var host_hit = false;
        if (std.mem.startsWith(u8, host_field, "|1|")) {
            host_hit = matchesHashed(alloc, host_field, names);
        } else {
            var hs = std.mem.splitScalar(u8, host_field, ',');
            while (hs.next()) |pattern| {
                for (names) |name| {
                    if (hostMatches(pattern, name)) host_hit = true;
                }
            }
        }
        if (!host_hit) continue;

        const key = decode64(alloc, key_b64) catch continue;
        defer alloc.free(key);
        if (std.mem.eql(u8, key, blob)) return if (revoked) .revoked else .match;
        // @revoked 只吊销列出的那把钥匙，不匹配的条目不影响其它候选。
        if (!revoked) result = .changed;
    }
    return result;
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
    const names = [_][]const u8{ name, host };

    var changed = false;
    for (files) |path| {
        const v = try checkFile(io, alloc, path, &names, blob);
        if (v) |verdict| switch (verdict) {
            .match => return .match,
            .changed => changed = true,
            .revoked => return .revoked,
            .unknown => {},
        };
    }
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
    const names = [_][]const u8{ name, host };

    for (files) |path| {
        const data = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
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

            var host_hit = false;
            if (std.mem.startsWith(u8, host_field, "|1|")) {
                host_hit = matchesHashed(alloc, host_field, &names);
            } else {
                var hs = std.mem.splitScalar(u8, host_field, ',');
                while (hs.next()) |pattern| {
                    for (names) |n| {
                        if (hostMatches(pattern, n)) host_hit = true;
                    }
                }
            }
            if (!host_hit) continue;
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
    if (blob.len >= 4) key_type = blob[4..][0..std.mem.readInt(u32, blob[0..4], .big)];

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
    const f = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false });
    defer f.close(io);
    const end = try f.stat(io);
    try f.writePositionalAll(io, line, end.size);
}

/// 主机密钥变化且用户确认后，用新 key 替换该主机在 known_hosts 里的旧条目。
/// 只删普通主机行，保留 @revoked/@cert-authority；否则下次连接仍会拿旧 key
/// 比对，反复弹“主机密钥已变化”。
fn replaceLine(io: Io, alloc: std.mem.Allocator, path: []const u8, host: []const u8, port: u16, blob: []const u8) !void {
    const name = try hostKeyName(alloc, host, port);
    defer alloc.free(name);
    const names = [_][]const u8{ name, host };

    const old = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => try alloc.dupe(u8, ""),
        else => return err,
    };
    defer alloc.free(old);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    var lines = std.mem.splitScalar(u8, old, '\n');
    while (lines.next()) |raw| {
        const trimmed = std.mem.trim(u8, raw, " \t\r");
        var host_field: ?[]const u8 = null;
        if (trimmed.len > 0 and trimmed[0] != '#') {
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
                if (fields.next()) |hf| {
                    var hit = false;
                    if (std.mem.startsWith(u8, hf, "|1|")) {
                        hit = matchesHashed(alloc, hf, &names);
                    } else {
                        var hs = std.mem.splitScalar(u8, hf, ',');
                        while (hs.next()) |pattern| {
                            for (names) |n| {
                                if (hostMatches(pattern, n)) hit = true;
                            }
                        }
                    }
                    if (hit) host_field = hf;
                }
            }
        }
        if (host_field != null) continue;
        try out.appendSlice(alloc, raw);
        try out.append(alloc, '\n');
    }
    if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(alloc, '\n');
    const line = try formatLine(alloc, host, port, blob, "");
    defer alloc.free(line);
    try out.appendSlice(alloc, line);

    _ = std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path) orelse ".") catch {};
    var atomic = std.Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true }) catch
        return error.KnownHostsWriteFailed;
    defer atomic.deinit(io);
    atomic.file.writeStreamingAll(io, out.items) catch return error.KnownHostsWriteFailed;
    atomic.replace(io) catch return error.KnownHostsWriteFailed;
}

pub fn replace(io: Io, alloc: std.mem.Allocator, path: []const u8, host: []const u8, port: u16, blob: []const u8) !void {
    return replaceLine(io, alloc, path, host, port, blob);
}

test "wildcard host matching" {
    try std.testing.expect(hostMatches("*.example.com", "a.example.com"));
    try std.testing.expect(!hostMatches("*.example.com", "example.com"));
    try std.testing.expect(hostMatches("host?", "host1"));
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
    const data = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(4096));
    defer alloc.free(data);

    var new_b64_buf: [128]u8 = undefined;
    const new_b64 = enc.encode(&new_b64_buf, new_blob);
    try std.testing.expect(std.mem.indexOf(u8, data, old_b64) == null);
    try std.testing.expect(std.mem.indexOf(u8, data, new_b64) != null);
    try std.testing.expect(std.mem.indexOf(u8, data, other_b64) != null);
}
