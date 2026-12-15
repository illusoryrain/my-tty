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
} || std.mem.Allocator.Error;

pub const Transport = struct {
    io: Io,
    gpa: std.mem.Allocator,
    stream: ?net.Stream = null,
    fd: posix.fd_t,
    chacha: ?wire.Chacha = null,
    strict: bool = false,
    /// 未消费的字节；start 之前是已经消费的前缀。
    in: std.ArrayList(u8) = .empty,
    in_start: usize = 0,
    /// 加密后的发送包复用一个缓冲区，避免每个包都分配。
    send_out: std.ArrayList(u8) = .empty,
    /// 明文阶段的包序号；不支持 strict KEX 的服务器会在加密后继续沿用。
    plain_send_seq: u32 = 0,
    plain_recv_seq: u32 = 0,

    pub fn connect(io: Io, gpa: std.mem.Allocator, host: []const u8, port: u16, timeout_ms: u32) ConnectError!Transport {
        const options: net.IpAddress.ConnectOptions = .{
            .mode = .stream,
            .protocol = .tcp,
            .timeout = if (timeout_ms > 0)
                .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(@intCast(timeout_ms)) } }
            else
                .none,
        };

        // 先按字面地址处理（含带 zone 的 IPv6），不要把 IP 当域名走 DNS。
        if (net.IpAddress.resolve(io, host, port)) |addr| {
            const stream = addr.connect(io, options) catch return error.ConnectFailed;
            return .{ .io = io, .gpa = gpa, .stream = stream, .fd = stream.socket.handle };
        } else |_| {}

        // 域名：用 HostName.connect 解析全部 A/AAAA 并逐个尝试，和系统 ssh
        // 一样会在 IPv6 失败后回退 IPv4；只调 IpAddress.resolve 只能解析字面
        // 地址，任何域名都会在这里变成“连接失败”。
        const host_name = net.HostName.init(host) catch return error.UnknownHost;
        const stream = host_name.connect(io, port, options) catch |err| switch (err) {
            error.UnknownHostName, error.NoAddressReturned => return error.UnknownHost,
            else => return error.ConnectFailed,
        };
        return .{ .io = io, .gpa = gpa, .stream = stream, .fd = stream.socket.handle };
    }

    /// 用一个已有的 fd 作为传输层（ProxyJump 的 direct-tcpip 桥接）。
    pub fn fromFd(io: Io, gpa: std.mem.Allocator, fd: posix.fd_t) Transport {
        return .{ .io = io, .gpa = gpa, .fd = fd };
    }

    pub fn deinit(self: *Transport) void {
        self.in.deinit(self.gpa);
        self.send_out.deinit(self.gpa);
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

    fn fill(self: *Transport) !void {
        const read_chunk = 64 * 1024;
        try self.in.ensureUnusedCapacity(self.gpa, read_chunk);
        const dest = self.in.unusedCapacitySlice();
        const n = posix.read(self.fd, dest[0..read_chunk]) catch |err| switch (err) {
            error.WouldBlock => return,
            else => return error.ConnectFailed,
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
            try c.seal(payload, wire.paddingForAead(payload.len), &self.send_out, self.gpa);
        } else {
            const pad = wire.paddingForPlain(payload.len);
            const plain_len: u32 = @intCast(1 + payload.len + pad);
            var len_buf: [4]u8 = undefined;
            std.mem.writeInt(u32, &len_buf, plain_len, .big);
            try self.send_out.appendSlice(self.gpa, &len_buf);
            try self.send_out.append(self.gpa, pad);
            try self.send_out.appendSlice(self.gpa, payload);
            var i: usize = 0;
            while (i < pad) : (i += 1) try self.send_out.append(self.gpa, 0);
            self.plain_send_seq +%= 1;
        }
        try self.writeRaw(self.send_out.items);
    }

    /// 上一次 read 可能一次读进多个包；这些包要优先处理，不能等下一次 poll。
    pub fn hasBuffered(self: *const Transport) bool {
        return self.pending().len > 0;
    }
};
