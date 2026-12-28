const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const posix = std.posix;
const Io = std.Io;
const pty = @import("../pty.zig");

/// 杀掉同一 session（sid == shell pid）里的所有进程，包括 job control 拆出去的
/// 后台作业。只读 /proc/<pid>/stat 的第 6 个字段，Linux 专用。
///
/// 多个会话一起销毁时用 `killSessions` 只扫一遍 /proc，避免每会话重复遍历。
pub fn killSessions(io: Io, sids: []const pty.ProcessId) void {
    if (builtin.os.tag == .windows) return;
    if (sids.len == 0) return;
    var proc = std.Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true }) catch return;
    defer proc.close(io);

    var it = proc.iterate();
    while (it.next(io) catch return) |entry| {
        const pid = std.fmt.parseInt(posix.pid_t, entry.name, 10) catch continue;
        if (pid <= 1) continue;

        var path_buf: [std.fs.max_name_bytes + 16]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "/proc/{s}/stat", .{entry.name}) catch continue;
        const fd = posix.openat(posix.AT.FDCWD, path, .{
            .ACCMODE = .RDONLY,
            .CLOEXEC = true,
        }, 0) catch continue;
        defer _ = linux.close(fd);

        var buf: [512]u8 = undefined;
        // ESRCH 当成“已经没了”，避免 std.Io 把 /proc 的竞态当成 programmer bug。
        const rc = linux.read(fd, &buf, buf.len);
        const n: usize = switch (linux.errno(rc)) {
            .SUCCESS => @intCast(rc),
            else => continue,
        };
        if (n == 0) continue;

        const line = buf[0..n];
        const rparen = std.mem.lastIndexOfScalar(u8, line, ')') orelse continue;
        var fields = std.mem.tokenizeAny(u8, line[rparen + 1 ..], " ");
        _ = fields.next() orelse continue; // state
        _ = fields.next() orelse continue; // ppid
        _ = fields.next() orelse continue; // pgrp
        const session_text = fields.next() orelse continue;
        const session = std.fmt.parseInt(posix.pid_t, session_text, 10) catch continue;
        if (pid == session) continue; // shell 本身走 HUP/TERM，避免直接 SIGKILL
        if (sessionIsOneOf(sids, session)) _ = linux.kill(pid, .KILL);
    }
}

fn sessionIsOneOf(sids: []const pty.ProcessId, session: pty.ProcessId) bool {
    for (sids) |sid| if (sid == session) return true;
    return false;
}

pub fn killSessionProcesses(io: Io, sid: pty.ProcessId) void {
    var one = [_]pty.ProcessId{sid};
    killSessions(io, &one);
}
