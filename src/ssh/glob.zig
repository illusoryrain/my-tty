//! OpenSSH 风格的通配符匹配：`*` 匹配任意串，`?` 匹配单个字符。

const std = @import("std");

fn charEql(a: u8, b: u8) bool {
    return std.ascii.toLower(a) == std.ascii.toLower(b);
}

pub fn match(pattern: []const u8, text: []const u8) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    while (ti < text.len) {
        if (pi < pattern.len and (pattern[pi] == '?' or charEql(pattern[pi], text[ti]))) {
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

test "glob wildcard matching" {
    try std.testing.expect(match("*.example.com", "a.example.com"));
    try std.testing.expect(!match("*.example.com", "example.com"));
    try std.testing.expect(match("host?", "host1"));
    try std.testing.expect(!match("host?", "host10"));
}
