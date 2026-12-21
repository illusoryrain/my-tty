//! ssh-agent 协议（仅客户端需要的两种消息）。

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const net = std.Io.net;
const platform = @import("../platform.zig");
const win = platform.win;
const wire = @import("wire.zig");

const REQUEST_IDENTITIES: u8 = 11;
const IDENTITIES_ANSWER: u8 = 12;
const SIGN_REQUEST: u8 = 13;
const SIGN_RESPONSE: u8 = 14;

pub const RSA_SHA2_256: u32 = 2;

pub const Identity = struct {
    blob: []const u8,
    comment: []const u8,
};

fn isPipePath(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "\\\\.\\pipe\\") or std.mem.startsWith(u8, path, "//./pipe/");
}

const PipeHandle = if (builtin.os.tag == .windows) ?win.HANDLE else void;

pub const Agent = struct {
    io: Io,
    alloc: std.mem.Allocator,
    stream: ?net.Stream = null,
    pipe: PipeHandle = if (builtin.os.tag == .windows) null else {},

    pub fn connect(io: Io, alloc: std.mem.Allocator, path: []const u8) !Agent {
        if (builtin.os.tag == .windows) {
            if (isPipePath(path)) {
                const wpath = try std.unicode.utf8ToUtf16LeAllocZ(alloc, path);
                defer alloc.free(wpath);
                const h = win.CreateFileW(
                    wpath.ptr,
                    0x80000000 | 0x40000000,
                    0x00000001 | 0x00000002,
                    null,
                    3,
                    0,
                    null,
                ) orelse return error.AgentConnect;
                if (h == win.INVALID_HANDLE_VALUE) return error.AgentConnect;
                var read_mode: win.DWORD = 0; // PIPE_READMODE_BYTE
                _ = win.SetNamedPipeHandleState(h, &read_mode, null, null);
                return .{ .io = io, .alloc = alloc, .pipe = h };
            }
        }
        const stream = (net.UnixAddress{ .path = path }).connect(io) catch return error.AgentConnect;
        return .{ .io = io, .alloc = alloc, .stream = stream };
    }

    pub fn deinit(self: *Agent) void {
        if (builtin.os.tag == .windows) {
            if (self.pipe) |h| {
                win.CloseHandle(h);
                self.pipe = null;
            }
        }
        if (self.stream) |s| {
            s.close(self.io);
            self.stream = null;
        }
    }

    fn writeAll(self: *Agent, bytes: []const u8) !void {
        if (builtin.os.tag == .windows) {
            if (self.pipe) |h| {
                var off: usize = 0;
                while (off < bytes.len) {
                    var written: win.DWORD = 0;
                    const n: usize = @min(bytes.len - off, std.math.maxInt(win.DWORD));
                    if (!win.WriteFile(h, bytes[off..].ptr, @intCast(n), &written, null).toBool())
                        return error.AgentWrite;
                    if (written == 0) return error.AgentWrite;
                    off += written;
                }
                return;
            }
        }
        const s = self.stream orelse return error.AgentWrite;
        var buf: [4096]u8 = undefined;
        var w = s.writer(self.io, &buf);
        w.interface.writeAll(bytes) catch return error.AgentWrite;
        w.interface.flush() catch return error.AgentWrite;
    }

    fn readExact(self: *Agent, buf: []u8) !void {
        var off: usize = 0;
        while (off < buf.len) {
            var n: usize = 0;
            if (builtin.os.tag == .windows) {
                if (self.pipe) |h| {
                    var got: win.DWORD = 0;
                    if (!win.ReadFile(h, buf[off..].ptr, @intCast(buf.len - off), &got, null).toBool())
                        return error.AgentRead;
                    n = got;
                } else {
                    const s = self.stream orelse return error.AgentRead;
                    var iov = [_][]u8{buf[off..]};
                    n = s.read(self.io, &iov) catch return error.AgentRead;
                }
            } else {
                const s = self.stream orelse return error.AgentRead;
                var iov = [_][]u8{buf[off..]};
                n = s.read(self.io, &iov) catch return error.AgentRead;
            }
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
        return out.items;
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
