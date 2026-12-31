const std = @import("std");
const Io = std.Io;

pub const RegularFile = struct {
    file: Io.File,
    meta: Io.File.Stat,
};

pub fn openRegular(io: Io, path: []const u8, follow_symlinks: bool) !RegularFile {
    return openRegularInDir(io, .cwd(), path, follow_symlinks);
}

pub fn openRegularInDir(io: Io, dir: Io.Dir, path: []const u8, follow_symlinks: bool) !RegularFile {
    var file = try dir.openFile(io, path, .{
        .mode = .read_only,
        .follow_symlinks = follow_symlinks,
        .allow_directory = false,
    });
    errdefer file.close(io);
    const meta = try file.stat(io);
    if (meta.kind != .file) return error.NotRegular;
    return .{ .file = file, .meta = meta };
}
