//! 读取本地文件时只接受普通文件，避免 FIFO/设备等阻塞 open 或读取。
//!
//! POSIX 用 O_NONBLOCK 打开后再按 fd 类型判断：即使路径与此同时被换成
//! FIFO，open 也会立即返回而不是永久阻塞；Windows 的普通路径不存在这种
//! 阻塞语义，打开后同样按 fd 类型确认。

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const impl = if (builtin.os.tag == .windows)
    @import("file_open_win.zig")
else
    @import("file_open_posix.zig");

pub const RegularFile = impl.RegularFile;

pub fn openRegular(io: Io, path: []const u8, follow_symlinks: bool) !RegularFile {
    return impl.openRegular(io, path, follow_symlinks);
}

pub fn openRegularInDir(io: Io, dir: std.Io.Dir, name: []const u8, follow_symlinks: bool) !RegularFile {
    return impl.openRegularInDir(io, dir, name, follow_symlinks);
}

pub fn readAlloc(
    io: Io,
    alloc: Allocator,
    path: []const u8,
    follow_symlinks: bool,
    limit: Io.Limit,
) ![]u8 {
    var rf = try openRegular(io, path, follow_symlinks);
    defer rf.file.close(io);
    var file_buf: [64 * 1024]u8 = undefined;
    var file_reader = rf.file.reader(io, &file_buf);
    return file_reader.interface.allocRemaining(alloc, limit) catch |err| switch (err) {
        error.ReadFailed => return file_reader.err orelse error.ReadFailed,
        error.OutOfMemory, error.StreamTooLong => |e| return e,
    };
}
