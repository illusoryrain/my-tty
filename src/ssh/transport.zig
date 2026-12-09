//! SSH 传输层：TCP 连接、标识串、包读写。
//!
//! 一个 Transport 只由它的 owner 线程使用，不做加锁。

const std = @import("std");
const Io = std.Io;
const net = std.Io.net;
const posix = std.posix;
const linux = std.os.linux;
const wire = @import("wire.zig");

pub const ConnectError = error{
    UnknownHost,
    ConnectFailed,
    SocketFailed,
} || std.mem.Allocator.Error;

pub const Transport = struct {
    io: Io,
    gpa: std.mem.Allocator,
    stream: ?net.Stream = null,
    fd: posix.fd_t,
    chacha: ?wire.Chacha = null,
    strict: bool = false,
    /// 未消费的字节。每次 readPacket 后把剩余部分前移。
    in: std.ArrayList(u8) = .empty,
    /// 明文阶段的包序号；不支持 strict KEX 的服务器会在加密后继续沿用。
    plain_send_seq: u32 = 0,
    plain_recv_seq: u32 = 0,

    pub fn connect(io: Io, gpa: std.mem.Allocator, host: []const u8, port: u16, timeout_ms: u32) ConnectError!Transport {
        const addr = net.IpAddress.resolve(io, host, port) catch return error.UnknownHost;
        const fd = try tcpConnect(addr, timeout_ms);
        return .{ .io = io, .gpa = gpa, .fd = fd };
    }

    /// 用一个已有的 fd 作为传输层（ProxyJump 的 direct-tcpip 桥接）。
    pub fn fromFd(io: Io, gpa: std.mem.Allocator, fd: posix.fd_t) Transport {
        return .{ .io = io, .gpa = gpa, .fd = fd };
    }

    pub fn deinit(self: *Transport) void {
        self.in.deinit(self.gpa);
        self.close();
    }

    pub fn close(self: *Transport) void {
        if (self.stream) |s| {
            s.close(self.io);
        } else if (self.fd >= 0) {
            _ = linux.close(self.fd);
        }
        self.stream = null;
        self.fd = -1;
    }

    /// 自己做非阻塞 connect + poll，std 的 Io 实现在带超时时还是 TODO。
    fn tcpConnect(addr: net.IpAddress, timeout_ms: u32) ConnectError!posix.fd_t {
        const family: u32 = switch (addr) {
            .ip4 => linux.AF.INET,
            .ip6 => linux.AF.INET6,
        };
        const rc = linux.socket(family, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, linux.IPPROTO.TCP);
        if (linux.errno(rc) != .SUCCESS) return error.SocketFailed;
        const fd: posix.fd_t = @intCast(rc);
        errdefer _ = linux.close(fd);

        var storage: [@sizeOf(linux.sockaddr.in6)]u8 = @splat(0);
        var addr_len: posix.socklen_t = 0;
        switch (addr) {
            .ip4 => |a| {
                var sin = std.mem.zeroes(linux.sockaddr.in);
                sin.family = linux.AF.INET;
                sin.port = std.mem.nativeToBig(u16, a.port);
                sin.addr = @bitCast(a.bytes);
                @memcpy(storage[0..@sizeOf(linux.sockaddr.in)], std.mem.asBytes(&sin));
                addr_len = @sizeOf(linux.sockaddr.in);
            },
            .ip6 => |a| {
                var sin6 = std.mem.zeroes(linux.sockaddr.in6);
                sin6.family = linux.AF.INET6;
                sin6.port = std.mem.nativeToBig(u16, a.port);
                sin6.flowinfo = a.flow;
                sin6.addr = a.bytes;
                sin6.scope_id = a.interface.index;
                @memcpy(storage[0..@sizeOf(linux.sockaddr.in6)], std.mem.asBytes(&sin6));
                addr_len = @sizeOf(linux.sockaddr.in6);
            },
        }

        switch (linux.errno(linux.connect(fd, @ptrCast(&storage), addr_len))) {
            .SUCCESS => {},
            .INPROGRESS, .AGAIN => {
                var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
                const ms: i32 = if (timeout_ms > 0) @intCast(timeout_ms) else -1;
                const ready = posix.poll(&fds, ms) catch return error.ConnectFailed;
                if (ready == 0) return error.ConnectFailed;
                if (fds[0].revents & (posix.POLL.OUT | posix.POLL.ERR | posix.POLL.HUP) == 0)
                    return error.ConnectFailed;
                var socket_err: c_int = 0;
                var err_len: posix.socklen_t = @sizeOf(c_int);
                if (linux.errno(linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.ERROR, @ptrCast(&socket_err), &err_len)) != .SUCCESS)
                    return error.ConnectFailed;
                if (socket_err != 0) return error.ConnectFailed;
            },
            else => return error.ConnectFailed,
        }

        // 回到阻塞模式：owner 线程用 poll 决定何时读，读写本身是阻塞的。
        const flags = linux.fcntl(fd, linux.F.GETFL, 0);
        const nonblock: usize = @as(u32, @bitCast(linux.O{ .NONBLOCK = true }));
        _ = linux.fcntl(fd, linux.F.SETFL, flags & ~nonblock);
        return fd;
    }

    pub fn handshakeStrings(self: *Transport, alloc: std.mem.Allocator, client_version: []const u8) ![]u8 {
        // 先发自己的标识串；对端可能先发，也可能后发，顺序不重要。
        try self.writeRaw(alloc, client_version);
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
        while (true) {
            if (self.in.items.len > 0) {
                const b = self.in.items[0];
                _ = self.in.orderedRemove(0);
                return b;
            }
            try self.fill();
        }
    }

    fn fill(self: *Transport) !void {
        var buf: [16 * 1024]u8 = undefined;
        const n = posix.read(self.fd, &buf) catch |err| switch (err) {
            error.WouldBlock => return,
            else => return error.ConnectFailed,
        };
        if (n == 0) return error.ConnectionClosed;
        try self.in.appendSlice(self.gpa, buf[0..n]);
    }

    /// 保证 in 里至少 need 字节。
    pub fn ensure(self: *Transport, need: usize) !void {
        while (self.in.items.len < need) {
            try self.fill();
        }
    }

    pub fn consume(self: *Transport, n: usize) void {
        std.debug.assert(n <= self.in.items.len);
        if (n == self.in.items.len) {
            self.in.clearRetainingCapacity();
            return;
        }
        std.mem.copyForwards(u8, self.in.items[0 .. self.in.items.len - n], self.in.items[n..]);
        self.in.shrinkRetainingCapacity(self.in.items.len - n);
    }

    pub fn writeRaw(self: *Transport, alloc: std.mem.Allocator, bytes: []const u8) !void {
        _ = alloc;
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

    /// 读一个 SSH 包，返回负载（复制到 out）。
    pub fn readPacket(self: *Transport, out: *std.ArrayList(u8), alloc: std.mem.Allocator) !void {
        try self.ensure(4);
        var len_buf: [4]u8 = undefined;
        @memcpy(&len_buf, self.in.items[0..4]);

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

        const body_start = 4;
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
        if (pad_len < 4 or pad_len + 1 > body.len) return error.BadPadding;
        const payload = body[1 .. body.len - pad_len];

        out.clearRetainingCapacity();
        try out.appendSlice(alloc, payload);
        self.consume(total);
    }

    pub fn writePacket(self: *Transport, payload: []const u8, alloc: std.mem.Allocator) !void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(alloc);

        if (self.chacha) |*c| {
            try c.seal(payload, wire.paddingForAead(payload.len), &out, alloc);
        } else {
            const pad = wire.paddingForPlain(payload.len);
            const plain_len: u32 = @intCast(1 + payload.len + pad);
            var len_buf: [4]u8 = undefined;
            std.mem.writeInt(u32, &len_buf, plain_len, .big);
            try out.appendSlice(alloc, &len_buf);
            try out.append(alloc, pad);
            try out.appendSlice(alloc, payload);
            var i: usize = 0;
            while (i < pad) : (i += 1) try out.append(alloc, 0);
            self.plain_send_seq +%= 1;
        }
        try self.writeRaw(alloc, out.items);
    }

    pub fn hasCipher(self: *const Transport) bool {
        return self.chacha != null;
    }

    /// 上一次 read 可能一次读进多个包；这些包要优先处理，不能等下一次 poll。
    pub fn hasBuffered(self: *const Transport) bool {
        return self.in.items.len > 0;
    }
};
