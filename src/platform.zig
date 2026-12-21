//! 平台选择入口：Linux 保留 POSIX 实现；Windows 使用独立 Win32 实现。
const builtin = @import("builtin");

pub const is_windows = builtin.os.tag == .windows;
pub const is_linux = builtin.os.tag == .linux;
pub const Waker = @import("platform/waker.zig").Waker;
pub const PipeReader = @import("platform/pipe_reader.zig").PipeReader;
pub const win = if (is_windows) @import("platform/win.zig") else struct {};

const std = @import("std");

/// 跨平台读取单个环境变量并复制给调用方；Windows 使用大小写不敏感的
/// 系统环境查询，Linux 走进程环境块。
pub fn environGetAlloc(alloc: std.mem.Allocator, environ: std.process.Environ, key: []const u8) std.mem.Allocator.Error!?[]u8 {
    if (is_windows) {
        const key_w = std.unicode.utf8ToUtf16LeAllocZ(alloc, key) catch return error.OutOfMemory;
        defer alloc.free(key_w);
        if (environ.block.use_global) {
            const val = environ.getWindows(key_w.ptr) orelse return null;
            return try std.unicode.wtf16LeToWtf8Alloc(alloc, val[0..val.len]);
        }
        var buf: [4096]u16 = undefined;
        const n = win.GetEnvironmentVariableW(key_w.ptr, &buf, buf.len);
        if (n == 0 or n >= buf.len) return null;
        return try std.unicode.wtf16LeToWtf8Alloc(alloc, buf[0..n]);
    } else {
        const v = environ.getPosix(key) orelse return null;
        return try alloc.dupe(u8, v);
    }
}
