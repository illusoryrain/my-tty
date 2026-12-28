//! SSH 二进制协议的基础类型与包保护。
//!
//! 只实现本项目使用的算法：curve25519-sha256、chacha20-poly1305@openssh.com。
//! 报文格式见 RFC 4253 与 OpenSSH PROTOCOL.chacha20poly1305。

const std = @import("std");
const crypto = std.crypto;
const Poly1305 = crypto.onetimeauth.Poly1305;
const ChaCha20 = crypto.stream.chacha.ChaCha20With64BitNonce;

/// 单个 SSH 包负载上限。OpenSSH 自己收 256 KiB；SFTP 的 DATA 包只有 32 KiB。
pub const max_payload = 256 * 1024;
/// chacha20-poly1305 的认证标签长度。
pub const tag_len = 16;
/// 包块大小（加密与明文阶段都是 8）。
pub const block_size = 8;

pub const ParseError = error{
    Truncated,
    BadPadding,
    BadMac,
    PacketTooLarge,
};

/// 追加写入 SSH 数据类型。
pub const Writer = struct {
    alloc: std.mem.Allocator,
    list: std.ArrayList(u8) = .empty,

    pub fn init(alloc: std.mem.Allocator) Writer {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Writer) void {
        self.list.deinit(self.alloc);
    }

    pub fn clearRetainingCapacity(self: *Writer) void {
        self.list.clearRetainingCapacity();
    }

    pub fn byte(self: *Writer, b: u8) !void {
        try self.list.append(self.alloc, b);
    }

    pub fn raw(self: *Writer, bytes: []const u8) !void {
        try self.list.appendSlice(self.alloc, bytes);
    }

    pub fn u32be(self: *Writer, v: u32) !void {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, v, .big);
        try self.list.appendSlice(self.alloc, &buf);
    }

    pub fn u64be(self: *Writer, v: u64) !void {
        var buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &buf, v, .big);
        try self.list.appendSlice(self.alloc, &buf);
    }

    pub fn boolean(self: *Writer, v: bool) !void {
        try self.byte(if (v) 1 else 0);
    }

    /// SSH string：4 字节长度 + 内容。
    pub fn string(self: *Writer, bytes: []const u8) !void {
        try self.u32be(@intCast(bytes.len));
        try self.raw(bytes);
    }

    /// mpint：大端无符号整数。去掉前导零，最高位为 1 时补一个 0。
    pub fn mpint(self: *Writer, big_endian: []const u8) !void {
        var start: usize = 0;
        while (start < big_endian.len and big_endian[start] == 0) start += 1;
        const body = big_endian[start..];
        if (body.len == 0) {
            try self.u32be(0);
            return;
        }
        if (body[0] & 0x80 != 0) {
            try self.u32be(@intCast(body.len + 1));
            try self.byte(0);
            try self.raw(body);
        } else {
            try self.string(body);
        }
    }

    pub fn nameList(self: *Writer, names: []const []const u8) !void {
        var total: usize = 0;
        for (names, 0..) |item, i| total += item.len + if (i == 0) @as(usize, 0) else 1;
        try self.u32be(@intCast(total));
        for (names, 0..) |item, i| {
            if (i != 0) try self.byte(',');
            try self.raw(item);
        }
    }

    pub fn items(self: *const Writer) []const u8 {
        return self.list.items;
    }
};

/// 读取 SSH 数据类型；所有字符串都借用输入缓冲，不复制。
pub const Cursor = struct {
    data: []const u8,
    pos: usize = 0,

    pub fn init(data: []const u8) Cursor {
        return .{ .data = data };
    }

    pub fn remaining(self: *const Cursor) usize {
        return self.data.len - self.pos;
    }

    pub fn byte(self: *Cursor) ParseError!u8 {
        if (self.pos >= self.data.len) return error.Truncated;
        const b = self.data[self.pos];
        self.pos += 1;
        return b;
    }

    pub fn boolean(self: *Cursor) ParseError!bool {
        return (try self.byte()) != 0;
    }

    pub fn u32be(self: *Cursor) ParseError!u32 {
        if (self.remaining() < 4) return error.Truncated;
        const v = std.mem.readInt(u32, self.data[self.pos..][0..4], .big);
        self.pos += 4;
        return v;
    }

    pub fn u64be(self: *Cursor) ParseError!u64 {
        if (self.remaining() < 8) return error.Truncated;
        const v = std.mem.readInt(u64, self.data[self.pos..][0..8], .big);
        self.pos += 8;
        return v;
    }

    pub fn fixed(self: *Cursor, n: usize) ParseError![]const u8 {
        if (self.remaining() < n) return error.Truncated;
        const out = self.data[self.pos..][0..n];
        self.pos += n;
        return out;
    }

    pub fn string(self: *Cursor) ParseError![]const u8 {
        const len = try self.u32be();
        if (self.remaining() < len) return error.Truncated;
        const out = self.data[self.pos..][0..len];
        self.pos += len;
        return out;
    }

    /// mpint 的数值部分（去掉符号位）。
    pub fn mpint(self: *Cursor) ParseError![]const u8 {
        const raw = try self.string();
        if (raw.len > 0 and raw[0] & 0x80 != 0) return error.Truncated;
        return raw;
    }

    pub fn rest(self: *Cursor) []const u8 {
        const out = self.data[self.pos..];
        self.pos = self.data.len;
        return out;
    }

    pub fn expectEnd(self: *const Cursor) ParseError!void {
        if (self.pos != self.data.len) return error.Truncated;
    }
};

/// chacha20-poly1305@openssh.com 的双向包保护。
///
/// 密钥 64 字节：前 32 字节加密负载，后 32 字节加密长度。
/// Poly1305 密钥取负载密钥在计数器 0 下的前 32 字节输出；
/// 负载用计数器 1；认证标签只覆盖密文（不含长度）。
pub const Chacha = struct {
    send_main: [32]u8,
    send_header: [32]u8,
    recv_main: [32]u8,
    recv_header: [32]u8,
    send_seq: u32 = 0,
    recv_seq: u32 = 0,

    fn nonce(seq: u32) [8]u8 {
        var out: [8]u8 = undefined;
        std.mem.writeInt(u64, &out, seq, .big);
        return out;
    }

    fn polyKey(main: [32]u8, seq: u32) [32]u8 {
        var key: [32]u8 = @splat(0);
        ChaCha20.stream(&key, 0, main, nonce(seq));
        return key;
    }

    fn lengthMask(header: [32]u8, seq: u32) [4]u8 {
        var block: [4]u8 = @splat(0);
        ChaCha20.stream(&block, 0, header, nonce(seq));
        return block;
    }

    /// 加密一个完整负载：4 字节密文长度 + 密文包体 + 标签，写进 out。
    pub fn seal(self: *Chacha, payload: []const u8, pad_len: u8, pad_random: [32]u8, out: *std.ArrayList(u8), alloc: std.mem.Allocator) !void {
        if (self.send_seq == std.math.maxInt(u32)) return error.NonceExhausted;
        if (payload.len > max_payload) return error.PacketTooLarge;
        const plain_len: u32 = @intCast(1 + payload.len + pad_len);
        const n = nonce(self.send_seq);
        const start = out.items.len;
        const body_len: usize = 1 + payload.len + pad_len;
        const total = 4 + body_len + tag_len;

        // 一次扩容到最终大小，直接在目标切片上写明文、加密并追加标签。
        try out.resize(alloc, start + total);
        const buf = out.items[start..];
        buf[4] = pad_len;
        @memcpy(buf[5..][0..payload.len], payload);
        for (buf[5 + payload.len ..][0..pad_len], 0..) |*b, i| b.* = pad_random[i % pad_random.len];

        const body = buf[4..][0..body_len];
        ChaCha20.xor(body, body, 1, self.send_main, n);

        var len_buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &len_buf, plain_len, .big);
        const mask = lengthMask(self.send_header, self.send_seq);
        for (&len_buf, mask) |*b, m| b.* ^= m;
        @memcpy(buf[0..4], &len_buf);

        // 标签覆盖“加密后的长度 + 密文”。
        const tag = polyKey(self.send_main, self.send_seq);
        var mac: [tag_len]u8 = undefined;
        Poly1305.create(&mac, buf[0..][0 .. 4 + body_len], &tag);
        @memcpy(buf[4 + body_len ..][0..tag_len], &mac);

        self.send_seq +%= 1;
    }

    /// 用长度密文解出明文包长度。
    pub fn openLength(self: *const Chacha, encrypted: [4]u8) u32 {
        const mask = lengthMask(self.recv_header, self.recv_seq);
        var plain: [4]u8 = undefined;
        for (&plain, encrypted, mask) |*p, e, m| p.* = e ^ m;
        return std.mem.readInt(u32, &plain, .big);
    }

    /// 校验并解密一个包体（不含 4 字节长度）。len_ct 是加密后的长度字段。
    pub fn open(self: *Chacha, len_ct: [4]u8, cipher_and_tag: []u8) ![]u8 {
        if (self.recv_seq == std.math.maxInt(u32)) return error.NonceExhausted;
        if (cipher_and_tag.len < tag_len) return error.Truncated;
        const body = cipher_and_tag[0 .. cipher_and_tag.len - tag_len];
        const tag_bytes = cipher_and_tag[cipher_and_tag.len - tag_len ..];

        var mac: [tag_len]u8 = undefined;
        const key = polyKey(self.recv_main, self.recv_seq);
        var st = Poly1305.init(&key);
        st.update(&len_ct);
        st.update(body);
        st.final(&mac);
        if (!std.crypto.timing_safe.eql([tag_len]u8, mac, tag_bytes[0..tag_len].*))
            return error.BadMac;

        ChaCha20.xor(body, body, 1, self.recv_main, nonce(self.recv_seq));
        self.recv_seq +%= 1;
        return body;
    }

    /// 加密一段数据（nonce=0，无长度字段），用于构造测试私钥。
    pub fn sealRaw(key: [64]u8, plain: []const u8, out: *std.ArrayList(u8), alloc: std.mem.Allocator) !void {
        const start = out.items.len;
        try out.appendSlice(alloc, plain);
        const body = out.items[start..];
        const zero_nonce: [8]u8 = @splat(0);
        var poly: [32]u8 = @splat(0);
        ChaCha20.stream(&poly, 0, key[0..32].*, zero_nonce);
        ChaCha20.xor(body, body, 1, key[0..32].*, zero_nonce);
        var mac: [tag_len]u8 = undefined;
        Poly1305.create(&mac, body, &poly);
        try out.appendSlice(alloc, &mac);
    }

    /// 解密 OpenSSH 私钥里的整段密文（nonce=0，无长度字段，标签覆盖密文）。
    pub fn openRaw(key: [64]u8, data: []u8) ![]u8 {
        if (data.len < tag_len) return error.Truncated;
        const body = data[0 .. data.len - tag_len];
        const tag_bytes = data[data.len - tag_len ..];
        const zero_nonce: [8]u8 = @splat(0);
        var poly: [32]u8 = @splat(0);
        ChaCha20.stream(&poly, 0, key[0..32].*, zero_nonce);
        var mac: [tag_len]u8 = undefined;
        Poly1305.create(&mac, body, &poly);
        if (!std.crypto.timing_safe.eql([tag_len]u8, mac, tag_bytes[0..tag_len].*))
            return error.BadMac;
        ChaCha20.xor(body, body, 1, key[0..32].*, zero_nonce);
        return body;
    }
};

/// 未加密阶段的包长度（4 字节大端）。
pub fn plainLength(buf: [4]u8) u32 {
    return std.mem.readInt(u32, &buf, .big);
}

/// 未加密阶段：4 + packet_length 必须是 8 的倍数。
pub fn paddingForPlain(payload_len: usize) u8 {
    return paddingForBase(4 + 1 + payload_len);
}

/// AEAD 阶段（chacha）：长度字段单独加密，packet_length 本身必须是 8 的倍数。
pub fn paddingForAead(payload_len: usize) u8 {
    return paddingForBase(1 + payload_len);
}

fn paddingForBase(base: usize) u8 {
    const rem = base % block_size;
    const pad = if (rem == 0) block_size else block_size - rem;
    return @intCast(if (pad < 4) pad + block_size else pad);
}

test "mpint strips leading zeros and adds sign byte" {
    var w = Writer.init(std.testing.allocator);
    defer w.deinit();
    try w.mpint(&.{ 0x00, 0x00, 0x80 });
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 2, 0, 0x80 }, w.items());

    w.clearRetainingCapacity();
    try w.mpint(&.{ 0, 0 });
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, w.items());
}

test "cursor round trip" {
    var w = Writer.init(std.testing.allocator);
    defer w.deinit();
    try w.byte(42);
    try w.u32be(0xdeadbeef);
    try w.string("hello");
    try w.boolean(true);

    var c = Cursor.init(w.items());
    try std.testing.expectEqual(@as(u8, 42), try c.byte());
    try std.testing.expectEqual(@as(u32, 0xdeadbeef), try c.u32be());
    try std.testing.expectEqualStrings("hello", try c.string());
    try std.testing.expect(try c.boolean());
    try c.expectEnd();
}

test "chacha seal/open round trip" {
    var main: [32]u8 = @splat(0);
    var header: [32]u8 = @splat(0);
    for (&main, 0..) |*b, i| b.* = @intCast(i);
    for (&header, 0..) |*b, i| b.* = @intCast(100 + i);

    var sender = Chacha{
        .send_main = main,
        .send_header = header,
        .recv_main = main,
        .recv_header = header,
    };
    var receiver = Chacha{
        .send_main = main,
        .send_header = header,
        .recv_main = main,
        .recv_header = header,
    };

    const payload = "the quick brown fox";
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try sender.seal(payload, paddingForAead(payload.len), @splat(0), &out, std.testing.allocator);

    var len_buf: [4]u8 = undefined;
    @memcpy(&len_buf, out.items[0..4]);
    const plain_len = receiver.openLength(len_buf);
    try std.testing.expectEqual(@as(u32, @intCast(1 + payload.len + paddingForAead(payload.len))), plain_len);

    var len_ct: [4]u8 = undefined;
    @memcpy(&len_ct, out.items[0..4]);
    const body = out.items[4..];
    const plain = try receiver.open(len_ct, body);
    try std.testing.expectEqual(@as(u8, paddingForAead(payload.len)), plain[0]);
    try std.testing.expectEqualSlices(u8, payload, plain[1..][0..payload.len]);
}
