//! ssh-agent 协议（仅客户端需要的两种消息）。

const std = @import("std");
const Io = std.Io;
const net = std.Io.net;
const posix = std.posix;
const linux = std.os.linux;
const wire = @import("wire.zig");

const REQUEST_IDENTITIES: u8 = 11;
const IDENTITIES_ANSWER: u8 = 12;
const SIGN_REQUEST: u8 = 13;
const SIGN_RESPONSE: u8 = 14;

pub const RSA_SHA2_256: u32 = 2;
pub const RSA_SHA2_512: u32 = 4;

pub const Identity = struct {
    blob: []const u8,
    comment: []const u8,
};

pub const Agent = struct {
    io: Io,
    alloc: std.mem.Allocator,
    fd: posix.fd_t,

    pub fn connect(io: Io, alloc: std.mem.Allocator, path: []const u8) !Agent {
        const stream = try (net.UnixAddress{ .path = path }).connect(io);
        return .{ .io = io, .alloc = alloc, .fd = stream.socket.handle };
    }

    pub fn deinit(self: *Agent) void {
        _ = linux.close(self.fd);
    }

    fn writeAll(self: *Agent, bytes: []const u8) !void {
        var off: usize = 0;
        while (off < bytes.len) {
            const rc = linux.write(self.fd, bytes[off..].ptr, bytes.len - off);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return error.AgentWrite;
                    off += @intCast(rc);
                },
                .INTR => continue,
                else => return error.AgentWrite,
            }
        }
    }

    fn readExact(self: *Agent, buf: []u8) !void {
        var off: usize = 0;
        while (off < buf.len) {
            const n = posix.read(self.fd, buf[off..]) catch return error.AgentRead;
            if (n == 0) return error.AgentRead;
            off += n;
        }
    }

    fn request(self: *Agent, payload: []const u8, out: *std.ArrayList(u8)) !void {
        var frame = wire.Writer.init(self.alloc);
        defer frame.deinit();
        try frame.u32be(@intCast(payload.len));
        try frame.raw(payload);
        try self.writeAll(frame.items());

        var len_buf: [4]u8 = undefined;
        try self.readExact(&len_buf);
        const len = std.mem.readInt(u32, &len_buf, .big);
        if (len == 0 or len > 1024 * 1024) return error.AgentProtocol;
        try out.resize(self.alloc, len);
        try self.readExact(out.items);
    }

    pub fn identities(self: *Agent, arena: std.mem.Allocator) ![]Identity {
        var reply: std.ArrayList(u8) = .empty;
        defer reply.deinit(self.alloc);
        try self.request(&.{REQUEST_IDENTITIES}, &reply);
        if (reply.items[0] != IDENTITIES_ANSWER) return error.AgentProtocol;
        var c = wire.Cursor.init(reply.items[1..]);
        const count = try c.u32be();
        var out: std.ArrayList(Identity) = .empty;
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            const blob = try c.string();
            const comment = try c.string();
            try out.append(arena, .{
                .blob = try arena.dupe(u8, blob),
                .comment = try arena.dupe(u8, comment),
            });
        }
        const result = try arena.dupe(Identity, out.items);
        return result;
    }

    /// 返回完整 SSH 签名 blob（string algo + string sig）。
    pub fn sign(
        self: *Agent,
        arena: std.mem.Allocator,
        key_blob: []const u8,
        data: []const u8,
        rsa_sha2_256: bool,
    ) ![]u8 {
        var w = wire.Writer.init(self.alloc);
        defer w.deinit();
        try w.byte(SIGN_REQUEST);
        try w.string(key_blob);
        try w.string(data);
        try w.u32be(if (rsa_sha2_256) RSA_SHA2_256 else 0);

        var reply: std.ArrayList(u8) = .empty;
        defer reply.deinit(self.alloc);
        try self.request(w.items(), &reply);
        if (reply.items.len == 1) return error.AgentFailure;
        if (reply.items[0] != SIGN_RESPONSE) return error.AgentProtocol;
        var c = wire.Cursor.init(reply.items[1..]);
        const sig = try c.string();
        return arena.dupe(u8, sig);
    }
};
