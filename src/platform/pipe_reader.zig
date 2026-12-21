//! Windows 匿名管道读取器：匿名管道句柄不能像 Event 那样等待数据就绪，
//! 这里用一条后台读线程 + 环形缓冲 + 事件，让会话泵和 SSH owner 线程
//! 可以同时等待管道数据、网络事件和停止事件。POSIX 使用 poll，不需要它。

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const win = @import("win.zig");
const Waker = @import("waker.zig").Waker;

const is_windows = builtin.os.tag == .windows;
const ring_bytes = 64 * 1024;

pub const WaitResult = enum { data, wake, timeout, process };

pub const PipeReader = if (is_windows) struct {
    state: ?*State = null,

    const State = struct {
        io: Io,
        gpa: std.mem.Allocator,
        handle: win.HANDLE,
        mutex: Io.Mutex = .init,
        buf: []u8,
        start: usize = 0,
        len: usize = 0,
        eof: bool = false,
        closing: bool = false,
        data_event: win.HANDLE,
        space_event: win.HANDLE,
        thread: ?std.Thread = null,
    };

    pub fn init(io: Io, gpa: std.mem.Allocator, handle: win.HANDLE) !PipeReader {
        const st = try gpa.create(State);
        errdefer gpa.destroy(st);
        const buf = try gpa.alloc(u8, ring_bytes);
        errdefer gpa.free(buf);
        const data_ev = win.CreateEventW(null, .TRUE, .FALSE, null) orelse return error.SystemResources;
        errdefer win.CloseHandle(data_ev);
        const space_ev = win.CreateEventW(null, .TRUE, .TRUE, null) orelse return error.SystemResources;
        errdefer win.CloseHandle(space_ev);

        st.* = .{
            .io = io,
            .gpa = gpa,
            .handle = handle,
            .buf = buf,
            .data_event = data_ev,
            .space_event = space_ev,
        };
        st.thread = std.Thread.spawn(.{ .stack_size = 128 * 1024 }, readerLoop, .{st}) catch return error.SystemResources;
        return .{ .state = st };
    }

    fn readerLoop(st: *State) void {
        var tmp: [32 * 1024]u8 = undefined;
        while (true) {
            st.mutex.lockUncancelable(st.io);
            if (st.closing) {
                st.mutex.unlock(st.io);
                return;
            }
            if (st.len == st.buf.len) {
                _ = win.ResetEvent(st.space_event);
                st.mutex.unlock(st.io);
                _ = win.WaitForSingleObject(st.space_event, win.INFINITE);
                continue;
            }
            const free = st.buf.len - st.len;
            st.mutex.unlock(st.io);

            const want = @min(tmp.len, free);
            var got: win.DWORD = 0;
            if (!win.ReadFile(st.handle, &tmp, @intCast(want), &got, null).toBool()) {
                st.mutex.lockUncancelable(st.io);
                st.eof = true;
                _ = win.SetEvent(st.data_event);
                st.mutex.unlock(st.io);
                return;
            }
            if (got == 0) {
                st.mutex.lockUncancelable(st.io);
                st.eof = true;
                _ = win.SetEvent(st.data_event);
                st.mutex.unlock(st.io);
                return;
            }

            st.mutex.lockUncancelable(st.io);
            const was_empty = st.len == 0;
            const write_at = (st.start + st.len) % st.buf.len;
            const n: usize = got;
            const first = @min(n, st.buf.len - write_at);
            @memcpy(st.buf[write_at..][0..first], tmp[0..first]);
            if (first < n) @memcpy(st.buf[0 .. n - first], tmp[first..n]);
            st.len += n;
            if (was_empty) _ = win.SetEvent(st.data_event);
            if (st.len == st.buf.len) _ = win.ResetEvent(st.space_event);
            st.mutex.unlock(st.io);
        }
    }

    pub fn dataEvent(self: *const PipeReader) ?win.HANDLE {
        const st = self.state orelse return null;
        return st.data_event;
    }

    pub fn wait(self: *PipeReader, io: Io, waker: *Waker, process: ?win.HANDLE, timeout_ms: i32) !WaitResult {
        _ = io;
        const st = self.state orelse return .timeout;
        var handles: [3]win.HANDLE = undefined;
        var count: win.DWORD = 0;
        var wake_index: ?win.DWORD = null;
        var process_index: ?win.DWORD = null;
        if (waker.event) |ev| {
            wake_index = count;
            handles[count] = ev;
            count += 1;
        }
        const data_index = count;
        handles[count] = st.data_event;
        count += 1;
        if (process) |ph| {
            process_index = count;
            handles[count] = ph;
            count += 1;
        }
        const wait_ms: win.DWORD = if (timeout_ms < 0) win.INFINITE else @intCast(timeout_ms);
        const rc = win.WaitForMultipleObjects(count, &handles, .FALSE, wait_ms);
        if (rc == win.WAIT_TIMEOUT) return .timeout;
        if (wake_index) |wi| {
            if (rc == win.WAIT_OBJECT_0 + wi) return .wake;
        }
        if (rc == win.WAIT_OBJECT_0 + data_index) return .data;
        if (process_index) |pi| {
            if (rc == win.WAIT_OBJECT_0 + pi) return .process;
        }
        return error.WaitFailed;
    }

    pub fn read(self: *PipeReader, io: Io, out: []u8) !usize {
        const st = self.state orelse return 0;
        st.mutex.lockUncancelable(io);
        defer st.mutex.unlock(io);
        if (st.len == 0) {
            if (st.eof) return 0;
            return error.WouldBlock;
        }
        const n = @min(out.len, st.len);
        const first = @min(n, st.buf.len - st.start);
        @memcpy(out[0..first], st.buf[st.start..][0..first]);
        if (first < n) @memcpy(out[first..n], st.buf[0 .. n - first]);
        st.start = (st.start + n) % st.buf.len;
        st.len -= n;
        if (st.len == 0 and !st.eof) _ = win.ResetEvent(st.data_event);
        if (st.len < st.buf.len) _ = win.SetEvent(st.space_event);
        return n;
    }

    pub fn hasMore(self: *PipeReader, io: Io) bool {
        const st = self.state orelse return false;
        st.mutex.lockUncancelable(io);
        defer st.mutex.unlock(io);
        return st.len > 0;
    }

    pub fn close(self: *PipeReader, io: Io) void {
        _ = io;
        const st = self.state orelse return;
        self.state = null;
        st.mutex.lockUncancelable(st.io);
        st.closing = true;
        _ = win.SetEvent(st.data_event);
        _ = win.SetEvent(st.space_event);
        st.mutex.unlock(st.io);
        if (st.thread) |th| {
            const h = th.getHandle();
            while (win.WaitForSingleObject(h, 10) != win.WAIT_OBJECT_0) {
                _ = win.CancelSynchronousIo(h);
            }
            th.join();
            st.thread = null;
        }
        win.CloseHandle(st.data_event);
        win.CloseHandle(st.space_event);
        st.gpa.free(st.buf);
        st.gpa.destroy(st);
    }
} else struct {
    pub fn close(self: *@This(), io: Io) void {
        _ = self;
        _ = io;
    }
};
