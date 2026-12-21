//! 跨平台线程唤醒原语：POSIX eventfd / Windows manual-reset Event。
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

pub const Waker = if (builtin.os.tag == .windows) struct {
    event: ?*anyopaque = null,

    pub fn init(io: Io) !Waker {
        _ = io;
        const win = @import("win.zig");
        const h = win.CreateEventW(null, .TRUE, .FALSE, null) orelse return error.SystemResources;
        return .{ .event = h };
    }

    pub fn wake(self: *Waker) void {
        const win = @import("win.zig");
        if (self.event) |h| _ = win.SetEvent(h);
    }

    pub fn drain(self: *Waker) void {
        const win = @import("win.zig");
        if (self.event) |h| _ = win.ResetEvent(h);
    }

    pub fn close(self: *Waker) void {
        const win = @import("win.zig");
        if (self.event) |h| win.CloseHandle(h);
        self.event = null;
    }
} else struct {
    fd: std.posix.fd_t = -1,

    pub fn init(io: Io) !Waker {
        _ = io;
        const rc = std.os.linux.eventfd(0, std.os.linux.EFD.CLOEXEC | std.os.linux.EFD.NONBLOCK);
        return switch (std.os.linux.errno(rc)) {
            .SUCCESS => .{ .fd = @intCast(rc) },
            else => error.SystemResources,
        };
    }

    pub fn wake(self: *Waker) void {
        if (self.fd < 0) return;
        const one: u64 = 1;
        _ = std.os.linux.write(self.fd, std.mem.asBytes(&one), @sizeOf(u64));
    }

    pub fn drain(self: *Waker) void {
        if (self.fd < 0) return;
        var buf: [64]u8 = undefined;
        while (true) {
            const rc = std.os.linux.read(self.fd, &buf, buf.len);
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => if (rc == 0) return,
                else => return,
            }
        }
    }

    pub fn close(self: *Waker) void {
        if (self.fd >= 0) _ = std.os.linux.close(self.fd);
        self.fd = -1;
    }
};
