const std = @import("std");
const http = std.http;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const respond = @import("api_response.zig");

pub const FileMeta = struct {};

pub const StagedFile = struct {
    atomic: std.Io.File.Atomic,
};

/// Windows 没有 umask/POSIX ACL，原子替换文件时不保留 POSIX 元数据。
pub fn stageWrite(io: Io, abs: []const u8, meta: ?FileMeta, replace: bool) anyerror!StagedFile {
    _ = meta;
    return .{
        .atomic = try Dir.cwd().createFileAtomic(io, abs, .{
            .replace = replace,
        }),
    };
}

pub fn finishStaged(staged: *StagedFile, io: Io, meta: ?FileMeta) anyerror!void {
    _ = staged;
    _ = io;
    _ = meta;
}

pub fn ensureRegularOrMissing(
    io: Io,
    alloc: Allocator,
    request: *http.Server.Request,
    abs: []const u8,
) !bool {
    const st = Dir.cwd().statFile(io, abs, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return true,
        else => {
            try respond.failMapped(request, alloc, err);
            return false;
        },
    };
    if (st.kind != .file) {
        try respond.fail(request, alloc, .bad_request, "not_a_file");
        return false;
    }
    return true;
}

pub fn existingMeta(io: Io, alloc: Allocator, abs: []const u8) anyerror!?FileMeta {
    _ = alloc;
    const st = Dir.cwd().statFile(io, abs, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.IsDir => return error.NotRegular,
        else => return err,
    };
    if (st.kind != .file) return error.NotRegular;
    return .{};
}
