//! SSH 传输层：TCP 连接、标识串、包读写。
//!
//! 一个 Transport 只由它的 owner 线程使用，不做加锁。Windows 的 AFD socket
//! 不能 poll，所以登录后的 owner 循环使用独立读线程把网络字节搬进队列，
//! 由 owner 线程按需取走；握手/测试阶段还未启动读线程时直接阻塞读写。

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const net = std.Io.net;
const platform = @import("../platform.zig");
const pty = @import("../pty.zig");
const win = platform.win;
const posix = std.posix;
const linux = std.os.linux;
const wire = @import("wire.zig");
const net_connect = @import("connect.zig");

const is_windows = builtin.os.tag == .windows;
/// 读线程在 owner 来得及消费前的缓冲上限。SSH 通道窗口只有 2 MiB，正常
/// 情况下不会接近这个值；超过说明对端不遵守窗口或本地消费已卡死，直接断开。
const max_rx_buffer: usize = 4 * 1024 * 1024;

pub const ConnectError = error{
    UnknownHost,
    ConnectFailed,
} || std.mem.Allocator.Error;

const Rx = if (is_windows) struct {
    io: Io = undefined,
    gpa: std.mem.Allocator = undefined,
    stream: ?net.Stream = null,
    local: ?pty.Handle = null,
    mutex: Io.Mutex = .init,
    buf: std.ArrayList(u8) = .empty,
    eof: bool = false,
    event: ?win.HANDLE = null,
    thread: ?std.Thread = null,
    thread_handle: ?win.HANDLE = null,
} else struct {};

pub const Transport = struct {
    io: Io,
    gpa: std.mem.Allocator,
    stream: ?net.Stream = null,
    fd: (if (is_windows) void else posix.fd_t) = if (is_windows) {} else -1,
    local: (if (is_windows) ?pty.Handle else void) = if (is_windows) null else {},
    /// Windows 读线程状态放在堆上：Transport/Conn 在握手前可能按值移动，
    /// 线程持有固定地址，不能指向栈上的临时副本。
    rx: if (is_windows) ?*Rx else Rx = if (is_windows) null else .{},
    chacha: ?wire.Chacha = null,
    /// 未消费的字节；start 之前是已经消费的前缀。
    in: std.ArrayList(u8) = .empty,
    in_start: usize = 0,
    /// 加密后的发送包复用一个缓冲区，避免每个包都分配。
    send_out: std.ArrayList(u8) = .empty,
    /// 明文阶段的包序号；不支持 strict KEX 的服务器会在加密后继续沿用。
    plain_send_seq: u32 = 0,
    plain_recv_seq: u32 = 0,
    /// 0 表示不限制；握手/协议等待阶段设置绝对截止时间（单调时钟纳秒），
    /// 避免对端持续发送 IGNORE/banner 让每次读超时不断续命。
    deadline_ns: i96 = 0,

    pub fn setDeadline(self: *Transport, deadline_ns: i96) void {
        self.deadline_ns = deadline_ns;
    }

    pub fn setReadTimeout(self: *Transport, seconds: i32) void {
        self.deadline_ns = if (seconds <= 0)
            0
        else
            Io.Clock.awake.now(self.io).nanoseconds + @as(i96, seconds) * std.time.ns_per_s;
    }

    pub fn connect(io: Io, gpa: std.mem.Allocator, host: []const u8, port: u16, timeout_ms: u32) ConnectError!Transport {
        const stream = net_connect.connect(io, host, port, timeout_ms) catch |err| switch (err) {
            error.UnknownHost => return error.UnknownHost,
            error.ConnectFailed => return error.ConnectFailed,
        };
        return make(io, gpa, stream, null);
    }

    fn make(io: Io, gpa: std.mem.Allocator, stream: net.Stream, local: ?pty.Handle) Transport {
        return .{
            .io = io,
            .gpa = gpa,
            .stream = stream,
            .fd = if (is_windows) {} else stream.socket.handle,
            .local = if (is_windows) local else {},
        };
    }

    /// 用一个已有的 fd/handle 作为传输层（ProxyJump 的 direct-tcpip 桥接）。
    pub fn fromFd(io: Io, gpa: std.mem.Allocator, fd: if (is_windows) pty.Handle else posix.fd_t) Transport {
        if (is_windows) {
            return .{ .io = io, .gpa = gpa, .local = fd };
        } else {
            return .{ .io = io, .gpa = gpa, .fd = fd };
        }
    }

    pub fn startReader(self: *Transport) !void {
        if (!is_windows) return;
        if (self.rx) |rx| {
            if (rx.thread != null) return;
            if (rx.event) |ev| win.CloseHandle(ev);
            rx.buf.deinit(self.gpa);
            self.gpa.destroy(rx);
            self.rx = null;
        }
        if (self.stream == null and self.local == null) return;
        const ev = win.CreateEventW(null, .TRUE, .FALSE, null) orelse return error.SystemResources;
        const rx = self.gpa.create(Rx) catch {
            win.CloseHandle(ev);
            return error.SystemResources;
        };
        rx.* = .{
            .io = self.io,
            .gpa = self.gpa,
            .stream = self.stream,
            .local = self.local,
            .event = ev,
        };
        const th = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, rxLoop, .{rx}) catch {
            win.CloseHandle(ev);
            self.gpa.destroy(rx);
            return error.SystemResources;
        };
        rx.thread_handle = th.getHandle();
        rx.thread = th;
        self.rx = rx;
    }

    pub fn stopReader(self: *Transport) void {
        if (!is_windows) return;
        const rx = self.rx orelse return;
        if (rx.thread) |t| {
            if (self.stream) |s| {
                s.shutdown(self.io, .both) catch {};
                t.join();
            } else {
                // 本地管道（ProxyJump 桥接）没有 shutdown；取消阻塞中的 ReadFile。
                const h = rx.thread_handle orelse t.getHandle();
                while (win.WaitForSingleObject(h, 10) != win.WAIT_OBJECT_0) {
                    _ = win.CancelSynchronousIo(h);
                }
                t.join();
            }
            rx.thread = null;
            rx.thread_handle = null;
        }
    }

    pub fn deinit(self: *Transport) void {
        self.stopReader();
        if (is_windows) {
            if (self.rx) |rx| {
                if (rx.event) |ev| win.CloseHandle(ev);
                rx.buf.deinit(self.gpa);
                self.gpa.destroy(rx);
                self.rx = null;
            }
        }
        self.in.deinit(self.gpa);
        self.send_out.deinit(self.gpa);
        self.close();
    }

    pub fn close(self: *Transport) void {
        if (self.stream) |s| {
            s.close(self.io);
        } else if (is_windows) {
            if (self.local) |h| pty.closeHandle(h);
            self.local = null;
        } else if (self.fd >= 0) {
            _ = linux.close(self.fd);
            self.fd = -1;
        }
        self.stream = null;
        if (is_windows) self.local = null else self.fd = -1;
    }

    fn rxLoop(rx: *Rx) void {
        var buf: [64 * 1024]u8 = undefined;
        while (true) {
            var n: usize = 0;
            if (rx.stream) |s| {
                var iov = [_][]u8{&buf};
                n = s.read(rx.io, &iov) catch 0;
            } else if (rx.local) |h| {
                n = pty.readBlocking(h, &buf) catch 0;
            } else {
                n = 0;
            }
            if (n == 0) {
                rx.mutex.lockUncancelable(rx.io);
                rx.eof = true;
                if (rx.event) |ev| _ = win.SetEvent(ev);
                rx.mutex.unlock(rx.io);
                return;
            }
            rx.mutex.lockUncancelable(rx.io);
            if (rx.buf.items.len >= max_rx_buffer or n > max_rx_buffer - rx.buf.items.len) {
                rx.eof = true;
                if (rx.event) |ev| _ = win.SetEvent(ev);
                rx.mutex.unlock(rx.io);
                return;
            }
            rx.buf.appendSlice(rx.gpa, buf[0..n]) catch {
                rx.eof = true;
                if (rx.event) |ev| _ = win.SetEvent(ev);
                rx.mutex.unlock(rx.io);
                return;
            };
            if (rx.event) |ev| _ = win.SetEvent(ev);
            rx.mutex.unlock(rx.io);
        }
    }

    /// 非阻塞取走读线程已缓冲的字节。
    fn drainRx(self: *Transport) bool {
        if (!is_windows) return false;
        const rx = self.rx orelse return false;
        if (rx.thread == null) return false;
        rx.mutex.lockUncancelable(self.io);
        if (rx.buf.items.len > 0) {
            self.in.appendSlice(self.gpa, rx.buf.items) catch {
                rx.mutex.unlock(self.io);
                return false;
            };
            rx.buf.clearRetainingCapacity();
            if (!rx.eof) {
                if (rx.event) |ev| _ = win.ResetEvent(ev);
            }
        }
        const got = self.in.items.len > 0;
        rx.mutex.unlock(self.io);
        return got;
    }

    fn pullRx(self: *Transport, timeout_ms: i32) !void {
        if (!is_windows) return;
        const rx = self.rx orelse return;
        if (rx.thread == null) return;
        while (true) {
            rx.mutex.lockUncancelable(self.io);
            if (rx.buf.items.len > 0) {
                self.in.appendSlice(self.gpa, rx.buf.items) catch {
                    rx.mutex.unlock(self.io);
                    return error.OutOfMemory;
                };
                rx.buf.clearRetainingCapacity();
                if (!rx.eof) {
                    if (rx.event) |ev| _ = win.ResetEvent(ev);
                }
                rx.mutex.unlock(self.io);
                return;
            }
            if (rx.eof) {
                rx.mutex.unlock(self.io);
                return error.ConnectionClosed;
            }
            if (rx.event) |ev| _ = win.ResetEvent(ev);
            rx.mutex.unlock(self.io);
            const ev = rx.event orelse return error.ConnectionClosed;
            const wait_ms: win.DWORD = if (timeout_ms < 0)
                win.INFINITE
            else
                @intCast(timeout_ms);
            const rc = win.WaitForSingleObject(ev, wait_ms);
            if (rc == win.WAIT_TIMEOUT) return error.ReadTimeout;
            if (rc != win.WAIT_OBJECT_0) return error.ConnectionClosed;
        }
    }

    const RxEvent = if (is_windows) ?win.HANDLE else void;

    pub fn rxEventHandle(self: *Transport) RxEvent {
        if (!is_windows) return {};
        const rx = self.rx orelse return null;
        return rx.event;
    }

    fn readRawBlocking(self: *Transport, dest: []u8) anyerror!usize {
        if (is_windows) {
            if (self.stream) |s| {
                var iov = [_][]u8{dest};
                const n = s.read(self.io, &iov) catch return error.ConnectFailed;
                return n;
            }
            if (self.local) |h| {
                return pty.readBlocking(h, dest) catch return error.ConnectFailed;
            }
            return error.ConnectFailed;
        }
        return posix.read(self.fd, dest) catch |err| switch (err) {
            error.WouldBlock => return error.WouldBlock,
            else => return error.ConnectFailed,
        };
    }

    pub fn handshakeStrings(self: *Transport, alloc: std.mem.Allocator, client_version: []const u8) ![]u8 {
        // 先发自己的标识串；对端可能先发，也可能后发，顺序不重要。
        try self.writeRaw(client_version);
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(alloc);
        while (true) {
            const b = self.readByteBlocking() catch return error.ConnectFailed;
            if (b == '\n') break;
            if (b != '\r') try line.append(alloc, b);
            if (line.items.len > 255) return error.BadIdentification;
        }
        if (!std.mem.startsWith(u8, line.items, "SSH-2.0-")) return error.BadIdentification;
        return line.toOwnedSlice(alloc);
    }

    fn readByteBlocking(self: *Transport) !u8 {
        try self.ensure(1);
        const b = self.in.items[self.in_start];
        self.consume(1);
        return b;
    }

    fn pending(self: *const Transport) []const u8 {
        return self.in.items[self.in_start..];
    }

    fn compact(self: *Transport) void {
        if (self.in_start == 0) return;
        const rest = self.in.items.len - self.in_start;
        std.mem.copyForwards(u8, self.in.items[0..rest], self.in.items[self.in_start..]);
        self.in.items.len = rest;
        self.in_start = 0;
    }

    fn readWaitMs(self: *Transport) !i32 {
        var ms: i32 = 30_000;
        if (self.deadline_ns != 0) {
            const rem = self.deadline_ns - Io.Clock.awake.now(self.io).nanoseconds;
            if (rem <= 0) return error.ReadTimeout;
            const rem_ms = @divTrunc(rem + std.time.ns_per_ms - 1, std.time.ns_per_ms);
            ms = @min(ms, @as(i32, @intCast(@min(rem_ms, std.math.maxInt(i32)))));
        }
        return ms;
    }

    fn fill(self: *Transport) !void {
        const read_chunk = 64 * 1024;
        try self.in.ensureUnusedCapacity(self.gpa, read_chunk);
        const wait_ms = try self.readWaitMs();
        if (is_windows) {
            if (self.rx == null) self.startReader() catch return error.ConnectFailed;
            try self.pullRx(wait_ms);
            return;
        }
        var pfd = [_]posix.pollfd{.{ .fd = self.fd, .events = posix.POLL.IN, .revents = 0 }};
        const ready = posix.poll(&pfd, wait_ms) catch return error.ConnectFailed;
        if (ready == 0) return error.ReadTimeout;
        const dest = self.in.unusedCapacitySlice();
        const n = self.readRawBlocking(dest[0..read_chunk]) catch |err| switch (err) {
            error.WouldBlock => return error.ReadTimeout,
            else => return err,
        };
        if (n == 0) return error.ConnectionClosed;
        self.in.items.len += n;
    }

    /// 保证未消费区至少有 need 字节。
    pub fn ensure(self: *Transport, need: usize) !void {
        while (self.pending().len < need) {
            self.compact();
            try self.fill();
        }
    }

    pub fn consume(self: *Transport, n: usize) void {
        std.debug.assert(n <= self.pending().len);
        self.in_start += n;
        if (self.in_start == self.in.items.len) {
            self.in.clearRetainingCapacity();
            self.in_start = 0;
        } else if (self.in_start >= 64 * 1024 and self.in_start * 2 >= self.in.items.len) {
            // 只在消费超过低水位时搬一次，避免每包都 memmove。
            self.compact();
        }
    }

    pub fn writeRaw(self: *Transport, bytes: []const u8) !void {
        if (is_windows) {
            if (self.stream) |s| {
                var write_buf: [4096]u8 = undefined;
                var w = s.writer(self.io, &write_buf);
                w.interface.writeAll(bytes) catch return error.ConnectFailed;
                w.interface.flush() catch return error.ConnectFailed;
                return;
            }
            if (self.local) |h| {
                pty.writeAll(h, bytes) catch return error.ConnectFailed;
                return;
            }
            return error.ConnectFailed;
        }
        var off: usize = 0;
        while (off < bytes.len) {
            const rc = std.os.linux.write(self.fd, bytes[off..].ptr, bytes.len - off);
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return error.ConnectFailed;
                    off += @intCast(rc);
                },
                .INTR => continue,
                else => return error.ConnectFailed,
            }
        }
    }

    pub const PacketView = struct {
        /// 指向 in 里的已解密负载；处理完必须 consume。
        payload: []const u8,
        consumed: usize,
    };

    /// 读一个 SSH 包，返回 in 里的视图，不复制。
    pub fn readPacketView(self: *Transport) !PacketView {
        try self.ensure(4);
        var len_buf: [4]u8 = undefined;
        @memcpy(&len_buf, self.pending()[0..4]);

        var plain_len: usize = undefined;
        if (self.chacha) |*c| {
            plain_len = c.openLength(len_buf);
        } else {
            plain_len = wire.plainLength(len_buf);
        }
        if (plain_len < 1 or plain_len > wire.max_payload + 64) return error.PacketTooLarge;
        const aligned = if (self.chacha != null)
            plain_len % wire.block_size == 0
        else
            (4 + plain_len) % wire.block_size == 0;
        if (!aligned) return error.BadPadding;

        const tag_overhead: usize = if (self.chacha != null) wire.tag_len else 0;
        const total = 4 + plain_len + tag_overhead;
        try self.ensure(total);

        const body_start = self.in_start + 4;
        const body_len = plain_len;
        var body: []u8 = undefined;
        if (self.chacha) |*c| {
            const ct = self.in.items[body_start..][0 .. body_len + wire.tag_len];
            body = c.open(len_buf, ct) catch return error.BadMac;
        } else {
            body = self.in.items[body_start..][0..body_len];
            self.plain_recv_seq +%= 1;
        }

        const pad_len = body[0];
        if (pad_len < 4 or @as(usize, pad_len) >= body.len) return error.BadPadding;
        return .{ .payload = body[1 .. body.len - pad_len], .consumed = total };
    }

    /// 兼容需要拥有 payload 的调用方；热路径直接使用 readPacketView。
    pub fn readPacket(self: *Transport, out: *std.ArrayList(u8), alloc: std.mem.Allocator) !void {
        const p = try self.readPacketView();
        out.clearRetainingCapacity();
        try out.appendSlice(alloc, p.payload);
        self.consume(p.consumed);
    }

    pub fn writePacket(self: *Transport, payload: []const u8) !void {
        self.send_out.clearRetainingCapacity();
        if (self.chacha) |*c| {
            var pad_random: [32]u8 = undefined;
            self.io.random(&pad_random);
            try c.seal(payload, wire.paddingForAead(payload.len), pad_random, &self.send_out, self.gpa);
        } else {
            const pad = wire.paddingForPlain(payload.len);
            const plain_len: u32 = @intCast(1 + payload.len + pad);
            var len_buf: [4]u8 = undefined;
            std.mem.writeInt(u32, &len_buf, plain_len, .big);
            try self.send_out.appendSlice(self.gpa, &len_buf);
            try self.send_out.append(self.gpa, pad);
            try self.send_out.appendSlice(self.gpa, payload);
            var pad_buf: [255]u8 = undefined;
            self.io.random(pad_buf[0..pad]);
            try self.send_out.appendSlice(self.gpa, pad_buf[0..pad]);
            self.plain_send_seq +%= 1;
        }
        try self.writeRaw(self.send_out.items);
    }

    /// 最近一次成功读出的包的序号（用于 UNIMPLEMENTED 回包）。
    pub fn lastReceivedSeq(self: *const Transport) u32 {
        if (self.chacha) |c| return c.recv_seq -% 1;
        return self.plain_recv_seq -% 1;
    }

    /// 上一次 read 可能一次读进多个包；这些包要优先处理，不能等下一次 poll。
    pub fn hasBuffered(self: *Transport) bool {
        if (is_windows) _ = self.drainRx();
        return self.pending().len > 0;
    }
};
