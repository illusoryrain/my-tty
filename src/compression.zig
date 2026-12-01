//! gzip 压缩。

const std = @import("std");
const flate = std.compress.flate;

/// 用 gzip 容器压缩一段资源。调用方负责释放返回值。
///
/// 压缩器和工作窗口都放在本次调用的栈上，不共享全局状态：不同连接可以同时
/// 压缩，不需要锁，也不会把并发响应串行化。`noinline` 保证这块较大的栈帧
/// 不会并进调用方的函数帧。
pub noinline fn gzipAlloc(alloc: std.mem.Allocator, input: []const u8) ![]u8 {
    var out = try std.Io.Writer.Allocating.initCapacity(alloc, 64);
    errdefer out.deinit();

    var window: [flate.max_window_len]u8 = undefined;
    var compressor: flate.Compress = try flate.Compress.init(&out.writer, &window, .gzip, .default);
    try compressor.writer.writeAll(input);
    try compressor.finish();
    return out.toOwnedSlice();
}

test "gzip compresses repetitive input" {
    var input: [8192]u8 = undefined;
    @memset(&input, 'a');
    const out = try gzipAlloc(std.testing.allocator, &input);
    defer std.testing.allocator.free(out);
    try std.testing.expect(out.len > 16);
    try std.testing.expectEqual(@as(u8, 0x1f), out[0]);
    try std.testing.expectEqual(@as(u8, 0x8b), out[1]);
    try std.testing.expect(out.len < input.len / 4);
}
