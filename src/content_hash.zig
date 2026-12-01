//! 内容哈希：静态资源版本与编辑器冲突检测共用。

const std = @import("std");

/// 内容版本号：16 位十六进制。静态资源用它生成 `?v=` 缓存键，编辑器用它
/// 检测“打开之后文件又被改过”。用内容哈希而不是 mtime：粗粒度时间戳的文件
/// 系统上，同一秒内的两次写入 mtime 相同，哈希不会。
pub fn contentVersion(body: []const u8) [16]u8 {
    const h = std.hash.Wyhash.hash(0, body);
    var be: [8]u8 = undefined;
    std.mem.writeInt(u64, &be, h, .big);
    return std.fmt.bytesToHex(be, .lower);
}

test "content version changes with content" {
    const a = contentVersion("hello\n");
    const b = contentVersion("hello!\n");
    try std.testing.expect(!std.mem.eql(u8, &a, &b));
    const again = contentVersion("hello\n");
    try std.testing.expectEqualSlices(u8, &a, &again);
}
