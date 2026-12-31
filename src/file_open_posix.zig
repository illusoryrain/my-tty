const std = @import("std");
const Io = std.Io;
const posix = std.posix;

pub const RegularFile = struct {
    file: Io.File,
    meta: Io.File.Stat,
};

pub fn openRegular(io: Io, path: []const u8, follow_symlinks: bool) !RegularFile {
    return openRegularInDir(io, .cwd(), path, follow_symlinks);
}

pub fn openRegularInDir(io: Io, dir: Io.Dir, path: []const u8, follow_symlinks: bool) !RegularFile {
    var flags: posix.O = .{ .ACCMODE = .RDONLY, .NONBLOCK = true };
    if (@hasField(posix.O, "CLOEXEC")) flags.CLOEXEC = true;
    if (@hasField(posix.O, "NOCTTY")) flags.NOCTTY = true;
    if (!follow_symlinks) flags.NOFOLLOW = true;
    const fd = posix.openat(dir.handle, path, flags, 0) catch |err| switch (err) {
        error.PermissionDenied => return error.AccessDenied,
        else => |e| return e,
    };
    var file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    errdefer file.close(io);
    const meta = try file.stat(io);
    if (meta.kind != .file) return error.NotRegular;
    return .{ .file = file, .meta = meta };
}

test "openRegularInDir accepts files and rejects FIFOs without blocking" {
    const io = std.testing.io;
    const linux = std.os.linux;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var f = try tmp.dir.createFile(io, "ok.txt", .{});
    defer f.close(io);
    try f.writePositionalAll(io, "hello", 0);
    var rf = try openRegularInDir(io, tmp.dir, "ok.txt", true);
    defer rf.file.close(io);
    try std.testing.expectEqual(std.Io.File.Kind.file, rf.meta.kind);
    try std.testing.expectEqual(@as(u64, 5), rf.meta.size);

    const rc = linux.mknodat(tmp.dir.handle, "fifo", linux.S.IFIFO | 0o600, 0);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    try std.testing.expectError(error.NotRegular, openRegularInDir(io, tmp.dir, "fifo", true));
    try std.testing.expectError(error.NotRegular, openRegularInDir(io, tmp.dir, "fifo", false));
}
