//! SFTP v3 协议编解码（纯函数，不碰网络）。

const std = @import("std");
const wire = @import("wire.zig");

pub const version = 3;

pub const FXP = struct {
    pub const INIT: u8 = 1;
    pub const VERSION: u8 = 2;
    pub const OPEN: u8 = 3;
    pub const CLOSE: u8 = 4;
    pub const READ: u8 = 5;
    pub const WRITE: u8 = 6;
    pub const LSTAT: u8 = 7;
    pub const FSTAT: u8 = 8;
    pub const SETSTAT: u8 = 9;
    pub const FSETSTAT: u8 = 10;
    pub const OPENDIR: u8 = 11;
    pub const READDIR: u8 = 12;
    pub const REMOVE: u8 = 13;
    pub const MKDIR: u8 = 14;
    pub const RMDIR: u8 = 15;
    pub const REALPATH: u8 = 16;
    pub const STAT: u8 = 17;
    pub const RENAME: u8 = 18;
    pub const READLINK: u8 = 19;
    pub const SYMLINK: u8 = 20;
    pub const STATUS: u8 = 101;
    pub const HANDLE: u8 = 102;
    pub const DATA: u8 = 103;
    pub const NAME: u8 = 104;
    pub const ATTRS: u8 = 105;
    pub const EXTENDED: u8 = 200;
};

pub const FXF = struct {
    pub const READ: u32 = 0x01;
    pub const WRITE: u32 = 0x02;
    pub const APPEND: u32 = 0x04;
    pub const CREAT: u32 = 0x08;
    pub const TRUNC: u32 = 0x10;
    pub const EXCL: u32 = 0x20;
};

pub const AttrFlags = struct {
    pub const SIZE: u32 = 0x01;
    pub const UIDGID: u32 = 0x02;
    pub const PERMISSIONS: u32 = 0x04;
    pub const ACMODTIME: u32 = 0x08;
    pub const EXTENDED: u32 = 0x80000000;
};

pub const StatusCode = struct {
    pub const OK: u32 = 0;
    pub const EOF: u32 = 1;
    pub const NO_SUCH_FILE: u32 = 2;
    pub const PERMISSION_DENIED: u32 = 3;
    pub const FAILURE: u32 = 4;
    pub const BAD_MESSAGE: u32 = 5;
    pub const NO_CONNECTION: u32 = 6;
    pub const CONNECTION_LOST: u32 = 7;
    pub const OP_UNSUPPORTED: u32 = 8;
};

pub const Attrs = struct {
    flags: u32 = 0,
    size: u64 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    perms: u32 = 0,
    atime: u32 = 0,
    mtime: u32 = 0,
};

pub fn putAttrs(w: *wire.Writer, attrs: Attrs) !void {
    try w.u32be(attrs.flags);
    if (attrs.flags & AttrFlags.SIZE != 0) try w.u64be(attrs.size);
    if (attrs.flags & AttrFlags.UIDGID != 0) {
        try w.u32be(attrs.uid);
        try w.u32be(attrs.gid);
    }
    if (attrs.flags & AttrFlags.PERMISSIONS != 0) try w.u32be(attrs.perms);
    if (attrs.flags & AttrFlags.ACMODTIME != 0) {
        try w.u32be(attrs.atime);
        try w.u32be(attrs.mtime);
    }
}

pub fn getAttrs(c: *wire.Cursor) !Attrs {
    var a = Attrs{};
    a.flags = try c.u32be();
    if (a.flags & AttrFlags.SIZE != 0) a.size = try c.u64be();
    if (a.flags & AttrFlags.UIDGID != 0) {
        a.uid = try c.u32be();
        a.gid = try c.u32be();
    }
    if (a.flags & AttrFlags.PERMISSIONS != 0) a.perms = try c.u32be();
    if (a.flags & AttrFlags.ACMODTIME != 0) {
        a.atime = try c.u32be();
        a.mtime = try c.u32be();
    }
    if (a.flags & AttrFlags.EXTENDED != 0) return error.UnsupportedAttrs;
    return a;
}

pub const Name = struct {
    filename: []const u8,
    longname: []const u8,
    attrs: Attrs,
};

/// NAME 响应：u32 count，然后逐个 filename/longname/attrs。
pub fn firstNames(c: *wire.Cursor, out: *std.ArrayList(Name), alloc: std.mem.Allocator) !void {
    const count = try c.u32be();
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const filename = try c.string();
        const longname = try c.string();
        const attrs = try getAttrs(c);
        try out.append(alloc, .{ .filename = filename, .longname = longname, .attrs = attrs });
    }
}

/// 只保留文件名里最后一段；SFTP 列表里的 name 是纯文件名。
pub fn baseName(path: []const u8) []const u8 {
    var i = path.len;
    while (i > 0) : (i -= 1) {
        if (path[i - 1] == '/' and i - 1 < path.len) return path[i..];
    }
    return path;
}

test "attrs round trip" {
    var w = wire.Writer.init(std.testing.allocator);
    defer w.deinit();
    try putAttrs(&w, .{ .flags = AttrFlags.SIZE | AttrFlags.PERMISSIONS, .size = 42, .perms = 0o644 });
    var c = wire.Cursor.init(w.items());
    const a = try getAttrs(&c);
    try std.testing.expectEqual(@as(u64, 42), a.size);
    try std.testing.expectEqual(@as(u32, 0o644), a.perms);
}
