//! 把 ssh.Conn 接到终端会话抽象上。

const std = @import("std");
const state = @import("../session_state.zig");
const limits = @import("../fs/limits.zig");
const sftp = @import("sftp.zig");
const conn_mod = @import("conn.zig");

pub fn remote(c: *conn_mod.Conn) state.Remote {
    return .{
        .ctx = c,
        .cwd = cwd,
        .refresh_cwd = refreshCwd,
        .resize = resize,
        .exit_status = exitStatus,
        .stop = stop,
        .destroy = destroy,
    };
}

fn cwd(ctx: *anyopaque, buf: []u8) ?usize {
    const c: *conn_mod.Conn = @ptrCast(@alignCast(ctx));
    return c.cwdCopy(buf);
}

const RefreshCwdCmd = struct {
    cmd: conn_mod.Command,

    pub fn run(cmd: *conn_mod.Command, c: *conn_mod.Conn) anyerror!void {
        _ = cmd;
        c.refreshCwd();
    }
};

fn refreshCwd(ctx: *anyopaque) void {
    const c: *conn_mod.Conn = @ptrCast(@alignCast(ctx));
    var cmd = RefreshCwdCmd{ .cmd = .{ .run = RefreshCwdCmd.run } };
    c.submit(&cmd.cmd) catch {};
}

const ResizeCmd = struct {
    cmd: conn_mod.Command,
    cols: u16,
    rows: u16,

    pub fn run(cmd: *conn_mod.Command, c: *conn_mod.Conn) anyerror!void {
        const self: *ResizeCmd = @fieldParentPtr("cmd", cmd);
        try c.resize(self.cols, self.rows);
    }
};

fn resize(ctx: *anyopaque, cols: u16, rows: u16) void {
    const c: *conn_mod.Conn = @ptrCast(@alignCast(ctx));
    var rc = ResizeCmd{ .cmd = .{ .run = ResizeCmd.run }, .cols = cols, .rows = rows };
    c.submit(&rc.cmd) catch {};
}

fn exitStatus(ctx: *anyopaque) ?u32 {
    const c: *conn_mod.Conn = @ptrCast(@alignCast(ctx));
    return c.getExitStatus();
}

fn stop(ctx: *anyopaque) void {
    const c: *conn_mod.Conn = @ptrCast(@alignCast(ctx));
    c.stop();
}

fn destroy(ctx: *anyopaque) void {
    const c: *conn_mod.Conn = @ptrCast(@alignCast(ctx));
    const alloc = c.alloc;
    c.deinit();
    alloc.destroy(c);
}

pub const ListCmd = struct {
    cmd: conn_mod.Command,
    path: []const u8,
    arena: std.mem.Allocator,
    /// 0 = 不限制；调用方想要前 N 条时传 N + 少量余量。
    max_entries: usize = 0,
    names: []sftp.Name = &.{},

    pub fn run(cmd: *conn_mod.Command, c: *conn_mod.Conn) anyerror!void {
        const self: *ListCmd = @fieldParentPtr("cmd", cmd);
        self.names = try c.sftpList(self.path, self.arena, self.max_entries);
        try c.resolveSymlinks(self.path, self.names);
    }
};

pub const ReadCmd = struct {
    cmd: conn_mod.Command,
    path: []const u8,
    max: usize,
    arena: std.mem.Allocator,
    data: []u8 = &.{},

    pub fn run(cmd: *conn_mod.Command, c: *conn_mod.Conn) anyerror!void {
        const self: *ReadCmd = @fieldParentPtr("cmd", cmd);
        self.data = try c.sftpRead(self.path, self.max, self.arena);
    }
};

pub const WriteCmd = struct {
    cmd: conn_mod.Command,
    path: []const u8,
    data: []const u8,
    mode: u32 = 0o644,

    pub fn run(cmd: *conn_mod.Command, c: *conn_mod.Conn) anyerror!void {
        const self: *WriteCmd = @fieldParentPtr("cmd", cmd);
        try c.sftpWriteMode(self.path, self.data, self.mode);
    }
};

pub const WriteExclusiveCmd = struct {
    cmd: conn_mod.Command,
    path: []const u8,
    data: []const u8,
    mode: u32 = 0o644,

    pub fn run(cmd: *conn_mod.Command, c: *conn_mod.Conn) anyerror!void {
        const self: *WriteExclusiveCmd = @fieldParentPtr("cmd", cmd);
        try c.sftpWriteExclusiveMode(self.path, self.data, self.mode);
    }
};

pub const StatCmd = struct {
    cmd: conn_mod.Command,
    path: []const u8,
    attrs: sftp.Attrs = .{},

    pub fn run(cmd: *conn_mod.Command, c: *conn_mod.Conn) anyerror!void {
        const self: *StatCmd = @fieldParentPtr("cmd", cmd);
        self.attrs = try c.sftpStat(self.path);
    }
};

pub const LstatCmd = struct {
    cmd: conn_mod.Command,
    path: []const u8,
    attrs: sftp.Attrs = .{},

    pub fn run(cmd: *conn_mod.Command, c: *conn_mod.Conn) anyerror!void {
        const self: *LstatCmd = @fieldParentPtr("cmd", cmd);
        self.attrs = try c.sftpLstat(self.path);
    }
};

pub const MkdirAllCmd = struct {
    cmd: conn_mod.Command,
    path: []const u8,

    pub fn run(cmd: *conn_mod.Command, c: *conn_mod.Conn) anyerror!void {
        const self: *MkdirAllCmd = @fieldParentPtr("cmd", cmd);
        try c.sftpMkdirAll(self.path);
    }
};

pub const MkdirCmd = struct {
    cmd: conn_mod.Command,
    path: []const u8,

    pub fn run(cmd: *conn_mod.Command, c: *conn_mod.Conn) anyerror!void {
        const self: *MkdirCmd = @fieldParentPtr("cmd", cmd);
        try c.sftpMkdir(self.path);
    }
};

pub const DeleteCmd = struct {
    cmd: conn_mod.Command,
    path: []const u8,
    is_dir: bool,

    pub fn run(cmd: *conn_mod.Command, c: *conn_mod.Conn) anyerror!void {
        const self: *DeleteCmd = @fieldParentPtr("cmd", cmd);
        try c.sftpOp(if (self.is_dir) sftp.FXP.RMDIR else sftp.FXP.REMOVE, self.path);
    }
};

pub const DeleteTreeCmd = struct {
    cmd: conn_mod.Command,
    path: []const u8,
    arena: std.mem.Allocator,

    pub fn run(cmd: *conn_mod.Command, c: *conn_mod.Conn) anyerror!void {
        const self: *DeleteTreeCmd = @fieldParentPtr("cmd", cmd);
        try deleteTree(c, self.path, self.arena);
    }
};

const max_delete_depth: usize = 64;

fn deleteTree(c: *conn_mod.Conn, path: []const u8, arena: std.mem.Allocator) anyerror!void {
    var remaining: usize = limits.max_list_entries;
    return deleteTreeAt(c, path, arena, 0, &remaining);
}

/// 递归删除远端目录。限制深度和总条目数，避免恶意/异常目录树把服务端
/// 栈或内存撑爆；同时用 max_entries+1 区分“刚好删完”和“被截断”。
fn deleteTreeAt(
    c: *conn_mod.Conn,
    path: []const u8,
    arena: std.mem.Allocator,
    depth: usize,
    remaining: *usize,
) anyerror!void {
    if (depth > max_delete_depth) return error.TooManyEntries;
    const st = try c.sftpLstat(path);
    if ((st.perms & 0o170000) != 0o040000) return c.sftpOp(sftp.FXP.REMOVE, path);
    if (remaining.* == 0) return error.TooManyEntries;
    const entries = try c.sftpList(path, arena, remaining.* + 1);
    if (entries.len > remaining.*) return error.TooManyEntries;
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.filename, ".") or std.mem.eql(u8, entry.filename, "..")) continue;
        if (remaining.* == 0) return error.TooManyEntries;
        remaining.* -= 1;
        const child = try std.fmt.allocPrint(arena, "{s}/{s}", .{ path, entry.filename });
        if ((entry.attrs.perms & 0o170000) == 0o040000) {
            try deleteTreeAt(c, child, arena, depth + 1, remaining);
        } else {
            try c.sftpOp(sftp.FXP.REMOVE, child);
        }
    }
    return c.sftpOp(sftp.FXP.RMDIR, path);
}

pub const RenameCmd = struct {
    cmd: conn_mod.Command,
    from: []const u8,
    to: []const u8,

    pub fn run(cmd: *conn_mod.Command, c: *conn_mod.Conn) anyerror!void {
        const self: *RenameCmd = @fieldParentPtr("cmd", cmd);
        try c.sftpRename(self.from, self.to);
    }
};

pub const ChmodCmd = struct {
    cmd: conn_mod.Command,
    path: []const u8,
    mode: u32,

    pub fn run(cmd: *conn_mod.Command, c: *conn_mod.Conn) anyerror!void {
        const self: *ChmodCmd = @fieldParentPtr("cmd", cmd);
        try c.sftpSetMode(self.path, self.mode);
    }
};

pub const OpenWriteCmd = struct {
    cmd: conn_mod.Command,
    path: []const u8,
    pflags: u32,
    arena: std.mem.Allocator,
    mode: u32 = 0o644,
    handle: []u8 = &.{},

    pub fn run(cmd: *conn_mod.Command, c: *conn_mod.Conn) anyerror!void {
        const self: *OpenWriteCmd = @fieldParentPtr("cmd", cmd);
        self.handle = try c.sftpOpenWriteMode(self.path, self.pflags, self.mode, self.arena);
    }
};

pub const WriteAtCmd = struct {
    cmd: conn_mod.Command,
    handle: []const u8,
    offset: u64,
    data: []const u8,

    pub fn run(cmd: *conn_mod.Command, c: *conn_mod.Conn) anyerror!void {
        const self: *WriteAtCmd = @fieldParentPtr("cmd", cmd);
        try c.sftpWriteAt(self.handle, self.offset, self.data);
    }
};

pub const OpenReadCmd = struct {
    cmd: conn_mod.Command,
    path: []const u8,
    arena: std.mem.Allocator,
    handle: []u8 = &.{},

    pub fn run(cmd: *conn_mod.Command, c: *conn_mod.Conn) anyerror!void {
        const self: *OpenReadCmd = @fieldParentPtr("cmd", cmd);
        self.handle = try c.sftpOpenRead(self.path, self.arena);
    }
};

pub const OpenReadStatCmd = struct {
    cmd: conn_mod.Command,
    path: []const u8,
    arena: std.mem.Allocator,
    handle: []u8 = &.{},
    attrs: sftp.Attrs = .{},

    pub fn run(cmd: *conn_mod.Command, c: *conn_mod.Conn) anyerror!void {
        const self: *OpenReadStatCmd = @fieldParentPtr("cmd", cmd);
        const info = try c.sftpOpenReadWithStat(self.path, self.arena);
        self.handle = info.handle;
        self.attrs = info.attrs;
    }
};

pub const ReadAtCmd = struct {
    cmd: conn_mod.Command,
    handle: []const u8,
    offset: u64,
    out: []u8,
    data: []u8 = &.{},

    pub fn run(cmd: *conn_mod.Command, c: *conn_mod.Conn) anyerror!void {
        const self: *ReadAtCmd = @fieldParentPtr("cmd", cmd);
        self.data = try c.sftpReadAt(self.handle, self.offset, self.out);
    }
};

pub const CloseHandleCmd = struct {
    cmd: conn_mod.Command,
    handle: []const u8,

    pub fn run(cmd: *conn_mod.Command, c: *conn_mod.Conn) anyerror!void {
        const self: *CloseHandleCmd = @fieldParentPtr("cmd", cmd);
        try c.sftpCloseHandle(self.handle);
    }
};
