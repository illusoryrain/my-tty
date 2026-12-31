//! SFTP 客户端操作（从 conn.zig 拆出）。
//!
//! 所有函数都以 `*Conn` 作为第一个参数，复用同一个 SSH 通道与窗口控制。

const std = @import("std");
const Io = std.Io;
const wire = @import("wire.zig");
const sftp = @import("sftp.zig");
const conn_mod = @import("conn.zig");
const Conn = conn_mod.Conn;
const Msg = conn_mod.Msg;
const max_packet = conn_mod.max_packet;
const window_size = conn_mod.window_size;
const sftp_chunk_size = conn_mod.sftp_chunk_size;

pub fn sftpInit(self: *Conn) !void {
    const w = commandWriter(self);
    try w.byte(sftp.FXP.INIT);
    try w.u32be(sftp.version);
    try sftpSend(self, w.items());
    const view = try sftpReadView(self);
    defer sftpConsume(self, view.consumed);
    const reply = view.payload;
    if (reply.len < 5 or reply[0] != sftp.FXP.VERSION) return error.ProtocolError;
    const v = std.mem.readInt(u32, reply[1..5], .big);
    if (v < sftp.version) return error.ProtocolError;
    self.sftp_read_chunk = sftp_chunk_size;
    self.sftp_write_chunk = sftp_chunk_size;
    self.sftp_posix_rename = false;
    // VERSION 之后是若干个 name/data 扩展对；兼容较旧的服务器，解析失败
    // 只忽略剩余扩展，不影响基本 SFTP v3 操作。
    var c = wire.Cursor.init(reply[5..]);
    while (c.remaining() > 0) {
        const ext_name = c.string() catch break;
        const ext_data = c.string() catch break;
        applySftpExtension(self, ext_name, ext_data);
    }
}

pub fn applySftpExtension(self: *Conn, name: []const u8, data: []const u8) void {
    if (std.mem.eql(u8, name, "posix-rename@openssh.com")) {
        self.sftp_posix_rename = true;
        return;
    }
    if (!std.mem.eql(u8, name, "limits@openssh.com") or data.len < 32) return;
    const max_packet_len = std.mem.readInt(u64, data[0..8], .big);
    const max_read_len = std.mem.readInt(u64, data[8..16], .big);
    const max_write_len = std.mem.readInt(u64, data[16..24], .big);
    self.sftp_read_chunk = negotiatedSftpChunk(max_read_len, max_packet_len);
    self.sftp_write_chunk = negotiatedSftpChunk(max_write_len, max_packet_len);
}
/// 从 SFTP 字节流里取一个完整包（u32 长度 + 负载），返回 sftp_in 的视图。
const SftpView = struct { payload: []const u8, consumed: usize };
const PendingId = struct { id: u32 };
const PendingRead = struct { id: u32, offset: u64, len: u32 };
const PendingEntry = struct { id: u32, index: usize };

/// 按 SSH 通道窗口和当前协商块大小推导 SFTP 同时挂起请求数，
/// 不再用固定的小窗口限制高延迟链路吞吐。
/// 同时挂起的 SFTP 请求数上限。对端可以把 limits@openssh.com 的
/// max_read/max_write 报得很小；如果直接按 window_size/chunk 计算，
/// 一个恶意服务器就能让我们为一条流水线分配数百万个 pending 项。
const max_sftp_pipeline_depth: usize = 256;
/// SFTP 等待窗口/响应没有进展的最长时间；防止恶意服务器让 owner 线程
/// 无限空转、HTTP 线程永远卡在 submit。
const sftp_wait_timeout_ns: i96 = 120 * std.time.ns_per_s;

pub fn sftpPipelineDepth(chunk: usize) usize {
    if (chunk == 0) return 1;
    return @max(1, @min(@as(usize, window_size) / chunk, max_sftp_pipeline_depth));
}

pub fn pendingIndex(comptime T: type, items: []const T, id: u32) ?usize {
    for (items, 0..) |item, i| {
        if (item.id == id) return i;
    }
    return null;
}

pub fn removeAt(comptime T: type, items: []T, pos: usize) void {
    var i = pos;
    while (i + 1 < items.len) : (i += 1) items[i] = items[i + 1];
}

pub fn sftpConsume(self: *Conn, n: usize) void {
    self.sftp_in_start += n;
    if (self.sftp_in_start == self.sftp_in.items.len) {
        self.sftp_in.clearRetainingCapacity();
        self.sftp_in_start = 0;
    } else if (self.sftp_in_start >= 64 * 1024 and self.sftp_in_start * 2 >= self.sftp_in.items.len) {
        const rest = self.sftp_in.items.len - self.sftp_in_start;
        std.mem.copyForwards(u8, self.sftp_in.items[0..rest], self.sftp_in.items[self.sftp_in_start..]);
        self.sftp_in.items.len = rest;
        self.sftp_in_start = 0;
    }
}

pub fn sftpReadView(self: *Conn) !SftpView {
    // 帧读取失败（断链、畸形长度等）后流已经不可继续解析，整个通道失效。
    errdefer self.sftp_failed = true;
    const wait_start = Io.Clock.awake.now(self.io).nanoseconds;
    while (true) {
        const pending = self.sftp_in.items[self.sftp_in_start..];
        if (pending.len >= 4) {
            const len = std.mem.readInt(u32, pending[0..4], .big);
            if (len > 256 * 1024) return error.PacketTooLarge;
            if (pending.len >= 4 + len) {
                return .{ .payload = pending[4..][0..len], .consumed = 4 + len };
            }
        }
        if (self.sftp_failed) return error.ChannelFailed;
        if (!self.running.load(.acquire) or self.closed) return error.ConnectionClosed;
        if (Io.Clock.awake.now(self.io).nanoseconds - wait_start >= sftp_wait_timeout_ns) {
            self.sftp_failed = true;
            return error.ChannelFailed;
        }
        try self.pumpOnceFiltered(200, false);
        self.flushOutput();
    }
}

pub fn sftpProtocolError(self: *Conn) anyerror {
    self.sftp_failed = true;
    return error.ProtocolError;
}

/// 复用同一块命令缓冲，构建下一个 SFTP 请求前清空。
pub fn commandWriter(self: *Conn) *wire.Writer {
    self.cmd_writer.clearRetainingCapacity();
    return &self.cmd_writer;
}

/// 发送一个完整 SFTP 帧（4 字节长度 + 多个 payload 段），直接流式拼出
/// SSH CHANNEL_DATA；WRITE 的大块数据保持在原缓冲区里，不再先复制进
/// 命令缓冲。
pub fn sftpSendParts(self: *Conn, parts: []const []const u8) !void {
    var payload_len: usize = 0;
    for (parts) |part| payload_len += part.len;
    var len_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_buf, @intCast(payload_len), .big);
    const total = 4 + payload_len;
    var sent: usize = 0;
    var seg_index: usize = 0;
    var seg_off: usize = 0;
    var stall_start: ?i96 = null;
    while (sent < total) {
        while (self.sftp_window == 0) {
            if (self.sftp_failed) return error.ChannelFailed;
            if (!self.running.load(.acquire) or self.closed) return error.ConnectionClosed;
            const now = Io.Clock.awake.now(self.io).nanoseconds;
            const started = stall_start orelse blk: {
                stall_start = now;
                break :blk now;
            };
            if (now - started >= sftp_wait_timeout_ns) {
                self.sftp_failed = true;
                return error.ChannelFailed;
            }
            try self.pumpOnceFiltered(200, false);
            if (!self.running.load(.acquire) or self.closed) return error.ConnectionClosed;
            self.flushOutput();
        }
        stall_start = null;
        const n = @min(@min(@as(usize, self.sftp_window), @as(usize, max_packet)), total - sent);
        self.send_writer.clearRetainingCapacity();
        try self.send_writer.byte(Msg.CHANNEL_DATA);
        try self.send_writer.u32be(self.sftp_remote);
        try self.send_writer.u32be(@intCast(n));
        var need = n;
        while (need > 0) {
            const seg = if (seg_index == 0) len_buf[0..] else parts[seg_index - 1];
            if (seg_off == seg.len) {
                seg_index += 1;
                seg_off = 0;
                continue;
            }
            const take = @min(need, seg.len - seg_off);
            try self.send_writer.raw(seg[seg_off..][0..take]);
            seg_off += take;
            need -= take;
        }
        try self.t.writePacket(self.send_writer.items());
        self.sftp_window -= @intCast(n);
        sent += n;
    }
}

pub fn sftpSend(self: *Conn, payload: []const u8) !void {
    return sftpSendParts(self, &.{payload});
}

pub fn sftpStatusRequest(self: *Conn, payload: []const u8) !void {
    try sftpSend(self, payload);
    const view = try sftpReadView(self);
    defer sftpConsume(self, view.consumed);
    try checkStatus(view.payload);
}

// ---- SFTP 操作 ----

pub fn sftpRealpath(self: *Conn, path: []const u8) ![]u8 {
    try self.ensureSftp();
    const id = nextSftpId(self);
    const w = commandWriter(self);
    try w.byte(sftp.FXP.REALPATH);
    try w.u32be(id);
    try w.string(path);
    try sftpSend(self, w.items());
    const view = try sftpReadView(self);
    defer sftpConsume(self, view.consumed);
    const r = view.payload;
    if (r.len == 0) return error.ProtocolError;
    if (r[0] != sftp.FXP.NAME) return sftpError(r);
    var c = wire.Cursor.init(r[1..]);
    _ = try c.u32be();
    const count = try c.u32be();
    if (count == 0) return error.ProtocolError;
    return self.alloc.dupe(u8, try c.string());
}

/// 批量解析目录里的符号链接目标类型：把 STAT 请求按通道窗口流水线发出去，
/// 避免每个符号链接各走一次 submit/SFTP 往返。解析失败的条目保持原样。
pub fn resolveSymlinks(self: *Conn, path: []const u8, entries: []sftp.Name) !void {
    var symlink_count: usize = 0;
    for (entries) |entry| {
        if ((entry.attrs.perms & 0o170000) == 0o120000) symlink_count += 1;
    }
    if (symlink_count == 0) return;
    const depth = sftpPipelineDepth(self.sftp_read_chunk);
    const pending_items = try self.alloc.alloc(PendingEntry, depth);
    defer self.alloc.free(pending_items);
    var pending: usize = 0;
    var scan: usize = 0;
    const w = commandWriter(self);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    while (true) {
        while (pending < depth and scan < entries.len) : (scan += 1) {
            const entry = entries[scan];
            if ((entry.attrs.perms & 0o170000) != 0o120000) continue;
            const full = if (std.mem.endsWith(u8, path, "/"))
                std.fmt.bufPrint(&path_buf, "{s}{s}", .{ path, entry.filename }) catch continue
            else if (path.len == 0)
                std.fmt.bufPrint(&path_buf, "/{s}", .{entry.filename}) catch continue
            else
                std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ path, entry.filename }) catch continue;
            w.clearRetainingCapacity();
            try w.byte(sftp.FXP.STAT);
            const id = nextSftpId(self);
            try w.u32be(id);
            try w.string(full);
            try sftpSend(self, w.items());
            pending_items[pending] = .{ .id = id, .index = scan };
            pending += 1;
        }
        if (pending == 0) break;

        const view = try sftpReadView(self);
        defer sftpConsume(self, view.consumed);
        const r = view.payload;
        if (r.len == 0) return sftpProtocolError(self);
        var c = wire.Cursor.init(r[1..]);
        const id = c.u32be() catch return sftpProtocolError(self);
        const pos = pendingIndex(PendingEntry, pending_items[0..pending], id) orelse return sftpProtocolError(self);
        const entry_index = pending_items[pos].index;
        removeAt(PendingEntry, pending_items[0..pending], pos);
        pending -= 1;
        if (r[0] == sftp.FXP.ATTRS) {
            const attrs = sftp.getAttrs(&c) catch continue;
            entries[entry_index].attrs = attrs;
        }
    }
}

/// 列出目录内容。max_entries 非 0 时最多收集这么多条原始 NAME 记录，
/// 防止远端超大目录把服务端内存吃光；调用方多要几条用来判断截断。
pub fn sftpList(self: *Conn, path: []const u8, arena: std.mem.Allocator, max_entries: usize) ![]sftp.Name {
    try self.ensureSftp();
    const id = nextSftpId(self);
    const w = commandWriter(self);
    try w.byte(sftp.FXP.OPENDIR);
    try w.u32be(id);
    try w.string(path);
    try sftpSend(self, w.items());
    const handle_copy = blk: {
        const view = try sftpReadView(self);
        defer sftpConsume(self, view.consumed);
        const reply = view.payload;
        if (reply.len == 0 or reply[0] != sftp.FXP.HANDLE) return sftpError(reply);
        var hc = wire.Cursor.init(reply[1..]);
        _ = try hc.u32be();
        break :blk try self.alloc.dupe(u8, try hc.string());
    };
    defer {
        sftpCloseHandle(self, handle_copy) catch {};
        self.alloc.free(handle_copy);
    }

    var out: std.ArrayList(sftp.Name) = .empty;
    const depth = sftpPipelineDepth(self.sftp_read_chunk);
    const pending_items = try self.alloc.alloc(PendingId, depth);
    defer self.alloc.free(pending_items);
    var pending: usize = 0;
    var eof = false;
    var full = false;
    var failed: ?anyerror = null;

    while (true) {
        while (!eof and !full and failed == null and pending < depth) {
            const rid = nextSftpId(self);
            w.clearRetainingCapacity();
            try w.byte(sftp.FXP.READDIR);
            try w.u32be(rid);
            try w.string(handle_copy);
            try sftpSend(self, w.items());
            pending_items[pending] = .{ .id = rid };
            pending += 1;
        }
        if (pending == 0) break;

        const view = try sftpReadView(self);
        defer sftpConsume(self, view.consumed);
        const r = view.payload;
        if (r.len == 0) return sftpProtocolError(self);
        var c = wire.Cursor.init(r[1..]);
        const rid = c.u32be() catch return sftpProtocolError(self);
        const pos = pendingIndex(PendingId, pending_items[0..pending], rid) orelse return sftpProtocolError(self);
        removeAt(PendingId, pending_items[0..pending], pos);
        pending -= 1;
        if (failed != null) continue;
        if (r[0] == sftp.FXP.STATUS) {
            const code = c.u32be() catch return sftpProtocolError(self);
            if (code == sftp.StatusCode.EOF) {
                eof = true;
            } else {
                failed = sftpError(r);
                eof = true;
            }
            continue;
        }
        if (r[0] != sftp.FXP.NAME) return sftpProtocolError(self);
        if (full) continue;
        const count = c.u32be() catch return sftpProtocolError(self);
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            const filename = c.string() catch return sftpProtocolError(self);
            if (max_entries != 0 and out.items.len >= max_entries) {
                full = true;
                break;
            }
            _ = c.string() catch return sftpProtocolError(self);
            const attrs = sftp.getAttrs(&c) catch return sftpProtocolError(self);
            const copy = try arena.dupe(u8, filename);
            try out.append(arena, .{
                .filename = copy,
                .longname = copy,
                .attrs = attrs,
            });
        }
    }

    if (failed) |err| return err;

    return out.items;
}

pub fn sftpHandleFromReply(reply: []const u8, alloc: std.mem.Allocator) ![]u8 {
    if (reply.len == 0 or reply[0] != sftp.FXP.HANDLE) return sftpError(reply);
    var hc = wire.Cursor.init(reply[1..]);
    _ = try hc.u32be();
    return alloc.dupe(u8, try hc.string());
}

pub fn sftpOpenHandle(
    self: *Conn,
    path: []const u8,
    pflags: u32,
    perms: ?u32,
    alloc: std.mem.Allocator,
) ![]u8 {
    try self.ensureSftp();
    const w = commandWriter(self);
    try w.byte(sftp.FXP.OPEN);
    try w.u32be(nextSftpId(self));
    try w.string(path);
    try w.u32be(pflags);
    if (perms) |mode| {
        try w.u32be(sftp.AttrFlags.PERMISSIONS);
        try w.u32be(mode);
    } else {
        try w.u32be(0);
    }
    try sftpSend(self, w.items());
    const view = try sftpReadView(self);
    defer sftpConsume(self, view.consumed);
    return sftpHandleFromReply(view.payload, alloc);
}

pub fn sftpOpenRead(self: *Conn, path: []const u8, alloc: std.mem.Allocator) ![]u8 {
    return sftpOpenHandle(self, path, sftp.FXF.READ, null, alloc);
}

pub const OpenReadInfo = struct { handle: []u8, attrs: sftp.Attrs };

/// 把 STAT 和 OPEN 放进同一个 SFTP 窗口流水线发出，再一起收结果；
/// 远程下载/读取少等一次网络往返，且拿到的是同一路径的属性和句柄。
pub fn sftpOpenReadWithStat(self: *Conn, path: []const u8, alloc: std.mem.Allocator) !OpenReadInfo {
    try self.ensureSftp();
    const w = commandWriter(self);
    const stat_id = nextSftpId(self);
    try w.byte(sftp.FXP.STAT);
    try w.u32be(stat_id);
    try w.string(path);
    try sftpSend(self, w.items());

    w.clearRetainingCapacity();
    const open_id = nextSftpId(self);
    try w.byte(sftp.FXP.OPEN);
    try w.u32be(open_id);
    try w.string(path);
    try w.u32be(sftp.FXF.READ);
    try w.u32be(0);
    try sftpSend(self, w.items());

    var attrs: sftp.Attrs = .{};
    var handle: ?[]u8 = null;
    errdefer if (handle) |h| {
        sftpCloseHandle(self, h) catch {};
        alloc.free(h);
    };
    var stat_err: ?anyerror = null;
    var open_err: ?anyerror = null;
    var got_stat = false;
    var got_open = false;
    var pending: usize = 2;
    while (pending > 0) : (pending -= 1) {
        const view = try sftpReadView(self);
        defer sftpConsume(self, view.consumed);
        const r = view.payload;
        if (r.len == 0) return sftpProtocolError(self);
        var c = wire.Cursor.init(r[1..]);
        const id = c.u32be() catch return sftpProtocolError(self);
        if (id == stat_id) {
            if (got_stat) return sftpProtocolError(self);
            got_stat = true;
            if (r[0] == sftp.FXP.ATTRS) {
                attrs = sftp.getAttrs(&c) catch return sftpProtocolError(self);
            } else if (r[0] == sftp.FXP.STATUS) {
                stat_err = sftpError(r);
            } else return sftpProtocolError(self);
        } else if (id == open_id) {
            if (got_open) return sftpProtocolError(self);
            got_open = true;
            if (r[0] == sftp.FXP.HANDLE) {
                const raw_handle = c.string() catch return sftpProtocolError(self);
                handle = try alloc.dupe(u8, raw_handle);
            } else if (r[0] == sftp.FXP.STATUS) {
                open_err = sftpError(r);
            } else return sftpProtocolError(self);
        } else return sftpProtocolError(self);
    }
    if (handle) |h| {
        if (stat_err) |err| return err;
        return .{ .handle = h, .attrs = attrs };
    }
    if (open_err) |err| return err;
    if (stat_err) |err| return err;
    return error.ProtocolError;
}

pub fn sftpOpenWrite(self: *Conn, path: []const u8, pflags: u32, alloc: std.mem.Allocator) ![]u8 {
    return sftpOpenWriteMode(self, path, pflags, 0o644, alloc);
}

pub fn sftpOpenWriteMode(self: *Conn, path: []const u8, pflags: u32, mode: u32, alloc: std.mem.Allocator) ![]u8 {
    return sftpOpenHandle(self, path, pflags, mode, alloc);
}

pub fn sftpCloseHandle(self: *Conn, handle: []const u8) !void {
    const w = commandWriter(self);
    try w.byte(sftp.FXP.CLOSE);
    try w.u32be(nextSftpId(self));
    try w.string(handle);
    try sftpStatusRequest(self, w.items());
}

pub fn sftpRead(self: *Conn, path: []const u8, max: usize, arena: std.mem.Allocator) ![]u8 {
    const handle = try sftpOpenRead(self, path, self.alloc);
    defer self.alloc.free(handle);
    const data = sftpReadBody(self, handle, max, arena) catch |err| {
        // 出错也尽量关掉句柄；关不掉就放弃，不要掩盖原始错误。
        sftpCloseHandle(self, handle) catch {};
        return err;
    };
    try sftpCloseHandle(self, handle);
    return data;
}

pub fn sftpReadBody(self: *Conn, handle: []const u8, max: usize, arena: std.mem.Allocator) ![]u8 {
    if (max == 0) return &.{};
    const buf = try arena.alloc(u8, max);
    return sftpReadInto(self, handle, 0, buf);
}

/// 从 start_offset 开始流水线读取，结果写进调用方提供的 out；返回实际有效前缀。
/// out 归调用方所有，避免流式下载每块再进 arena 复制。
pub fn sftpReadAt(self: *Conn, handle: []const u8, start_offset: u64, out: []u8) ![]u8 {
    return sftpReadInto(self, handle, start_offset, out);
}

pub fn sftpReadInto(self: *Conn, handle: []const u8, start_offset: u64, out: []u8) ![]u8 {
    if (out.len == 0) return &.{};
    const w = commandWriter(self);
    const depth = sftpPipelineDepth(self.sftp_read_chunk);
    const pending_items = try self.alloc.alloc(PendingRead, depth);
    defer self.alloc.free(pending_items);
    var pending: usize = 0;
    var next: u64 = start_offset;
    const end_limit: u64 = start_offset + out.len;
    var max_end: usize = 0;
    var eof = false;
    var pending_err: ?anyerror = null;

    while ((pending_err == null and !eof and next < end_limit) or pending > 0) {
        while (pending_err == null and !eof and next < end_limit and pending < depth) {
            const remaining: usize = @intCast(end_limit - next);
            const n: u32 = @intCast(@min(remaining, self.sftp_read_chunk));
            w.clearRetainingCapacity();
            try w.byte(sftp.FXP.READ);
            const id = nextSftpId(self);
            try w.u32be(id);
            try w.string(handle);
            try w.u64be(next);
            try w.u32be(n);
            try sftpSend(self, w.items());
            pending_items[pending] = .{ .id = id, .offset = next, .len = n };
            pending += 1;
            next += n;
        }
        if (pending == 0) break;

        const view = try sftpReadView(self);
        defer sftpConsume(self, view.consumed);
        const r = view.payload;
        if (r.len == 0) return sftpProtocolError(self);
        var c = wire.Cursor.init(r[1..]);
        const id = c.u32be() catch return sftpProtocolError(self);
        const pos = pendingIndex(PendingRead, pending_items[0..pending], id) orelse return sftpProtocolError(self);
        const offset = pending_items[pos].offset;
        const want = pending_items[pos].len;
        removeAt(PendingRead, pending_items[0..pending], pos);
        pending -= 1;

        // 一个请求失败后继续收完这条窗口里已经发出的响应，保持 request-id 对齐。
        if (pending_err != null) continue;
        if (r[0] == sftp.FXP.DATA) {
            const chunk = c.string() catch return sftpProtocolError(self);
            if (offset >= start_offset) {
                const rel = offset - start_offset;
                if (rel < out.len) {
                    const at: usize = @intCast(rel);
                    const n = @min(chunk.len, out.len - at);
                    @memcpy(out[at..][0..n], chunk[0..n]);
                    if (at + n > max_end) max_end = at + n;
                }
            }
            if (chunk.len < want) eof = true;
        } else if (r[0] == sftp.FXP.STATUS) {
            const code = c.u32be() catch return sftpProtocolError(self);
            if (code == sftp.StatusCode.EOF) {
                eof = true;
            } else {
                pending_err = sftpError(r);
                eof = true;
            }
        } else return sftpProtocolError(self);
    }
    if (pending_err) |err| return err;
    return out[0..max_end];
}

pub fn sftpWrite(self: *Conn, path: []const u8, data: []const u8) !void {
    return sftpWriteMode(self, path, data, 0o644);
}

pub fn sftpWriteMode(self: *Conn, path: []const u8, data: []const u8, mode: u32) !void {
    return sftpWriteFlags(self, path, data, sftp.FXF.WRITE | sftp.FXF.CREAT | sftp.FXF.TRUNC, mode);
}

pub fn sftpWriteExclusive(self: *Conn, path: []const u8, data: []const u8) !void {
    return sftpWriteExclusiveMode(self, path, data, 0o644);
}

pub fn sftpWriteExclusiveMode(self: *Conn, path: []const u8, data: []const u8, mode: u32) !void {
    return sftpWriteFlags(self, path, data, sftp.FXF.WRITE | sftp.FXF.CREAT | sftp.FXF.EXCL, mode);
}

pub fn sftpWriteFlags(self: *Conn, path: []const u8, data: []const u8, pflags: u32, mode: u32) !void {
    const handle = try sftpOpenWriteMode(self, path, pflags, mode, self.alloc);
    defer self.alloc.free(handle);
    sftpWriteAt(self, handle, 0, data) catch |err| {
        sftpCloseHandle(self, handle) catch {};
        return err;
    };
    try sftpCloseHandle(self, handle);
}

pub fn sftpWriteAt(self: *Conn, handle: []const u8, start_offset: u64, data: []const u8) !void {
    if (data.len == 0) return;
    return sftpWriteWindow(self, handle, start_offset, data);
}

pub fn sftpWriteWindow(self: *Conn, handle: []const u8, start_offset: u64, data: []const u8) !void {
    const w = commandWriter(self);
    const depth = sftpPipelineDepth(self.sftp_write_chunk);
    const pending_items = try self.alloc.alloc(PendingId, depth);
    defer self.alloc.free(pending_items);
    var pending: usize = 0;
    var sent: usize = 0;
    var pending_err: ?anyerror = null;
    while ((pending_err == null and sent < data.len) or pending > 0) {
        while (pending_err == null and sent < data.len and pending < depth) {
            const n = @min(data.len - sent, self.sftp_write_chunk);
            w.clearRetainingCapacity();
            try w.byte(sftp.FXP.WRITE);
            const id = nextSftpId(self);
            try w.u32be(id);
            try w.string(handle);
            try w.u64be(start_offset + @as(u64, @intCast(sent)));
            try w.u32be(@intCast(n));
            try sftpSendParts(self, &.{ w.items(), data[sent..][0..n] });
            pending_items[pending] = .{ .id = id };
            pending += 1;
            sent += n;
        }
        if (pending == 0) break;

        const view = try sftpReadView(self);
        defer sftpConsume(self, view.consumed);
        const r = view.payload;
        if (r.len == 0) return sftpProtocolError(self);
        var c = wire.Cursor.init(r[1..]);
        const id = c.u32be() catch return sftpProtocolError(self);
        const pos = pendingIndex(PendingId, pending_items[0..pending], id) orelse return sftpProtocolError(self);
        removeAt(PendingId, pending_items[0..pending], pos);
        pending -= 1;
        if (pending_err != null) continue;
        if (r[0] != sftp.FXP.STATUS) return sftpProtocolError(self);
        const code = c.u32be() catch return sftpProtocolError(self);
        pending_err = statusError(code);
    }
    if (pending_err) |err| return err;
}

pub fn sftpOp(self: *Conn, typ: u8, path: []const u8) !void {
    try self.ensureSftp();
    const w = commandWriter(self);
    try w.byte(typ);
    try w.u32be(nextSftpId(self));
    try w.string(path);
    try sftpStatusRequest(self, w.items());
}

/// MKDIR 比 RMDIR/REMOVE 多一个 attrs 字段；漏掉会让 sftp-server 直接断通道。
pub fn sftpMkdir(self: *Conn, path: []const u8) !void {
    try self.ensureSftp();
    const w = commandWriter(self);
    try w.byte(sftp.FXP.MKDIR);
    try w.u32be(nextSftpId(self));
    try w.string(path);
    try w.u32be(0); // attrs flags：不设置任何属性
    try sftpStatusRequest(self, w.items());
}

/// 递归创建目录（等价 mkdir -p）；已存在的目录通过 stat 校验后跳过。
pub fn sftpMkdirAll(self: *Conn, path: []const u8) !void {
    try self.ensureSftp();
    if (path.len == 0 or std.mem.eql(u8, path, "/")) return;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len > buf.len) return error.NameTooLong;
    @memcpy(buf[0..path.len], path);
    var end = path.len;
    while (end > 1 and buf[end - 1] == '/') end -= 1;
    var i: usize = if (buf[0] == '/') 1 else 0;
    while (i < end) {
        var j = i;
        while (j < end and buf[j] != '/') j += 1;
        if (j == i) {
            i += 1;
            continue;
        }
        const prefix = buf[0..j];
        sftpMkdir(self, prefix) catch |err| {
            const st = sftpStat(self, prefix) catch return err;
            if ((st.perms & 0o170000) != 0o040000) return error.NotDir;
        };
        i = j + 1;
    }
}

pub fn sftpRename(self: *Conn, from: []const u8, to: []const u8) !void {
    try self.ensureSftp();
    const w = commandWriter(self);
    if (self.sftp_posix_rename) {
        try w.byte(sftp.FXP.EXTENDED);
        try w.u32be(nextSftpId(self));
        try w.string("posix-rename@openssh.com");
    } else {
        try w.byte(sftp.FXP.RENAME);
        try w.u32be(nextSftpId(self));
    }
    try w.string(from);
    try w.string(to);
    try sftpStatusRequest(self, w.items());
}

pub fn sftpStat(self: *Conn, path: []const u8) !sftp.Attrs {
    return sftpStatOp(self, sftp.FXP.STAT, path);
}

/// 不跟随符号链接：删除时用它判断条目本身是不是目录。
pub fn sftpLstat(self: *Conn, path: []const u8) !sftp.Attrs {
    return sftpStatOp(self, sftp.FXP.LSTAT, path);
}

pub fn sftpStatOp(self: *Conn, typ: u8, path: []const u8) !sftp.Attrs {
    try self.ensureSftp();
    const w = commandWriter(self);
    try w.byte(typ);
    try w.u32be(nextSftpId(self));
    try w.string(path);
    try sftpSend(self, w.items());
    const view = try sftpReadView(self);
    defer sftpConsume(self, view.consumed);
    const r = view.payload;
    if (r.len == 0 or r[0] != sftp.FXP.ATTRS) return sftpError(r);
    var c = wire.Cursor.init(r[1..]);
    _ = try c.u32be();
    return sftp.getAttrs(&c);
}

pub fn sftpSetMode(self: *Conn, path: []const u8, mode: u32) !void {
    try self.ensureSftp();
    const w = commandWriter(self);
    try w.byte(sftp.FXP.SETSTAT);
    try w.u32be(nextSftpId(self));
    try w.string(path);
    try sftp.putAttrs(w, .{ .flags = sftp.AttrFlags.PERMISSIONS, .perms = mode });
    try sftpStatusRequest(self, w.items());
}

pub fn nextSftpId(self: *Conn) u32 {
    const id = self.sftp_next_id;
    self.sftp_next_id +%= 1;
    return id;
}

pub fn negotiatedSftpChunk(limit: u64, packet_limit: u64) usize {
    if (limit == 0) return sftp_chunk_size;
    // 256 KiB 上限保证 DATA 帧（含协议头）不超过 sftpReadView 的帧长限制。
    const hard_cap: u64 = 256 * 1024 - 64;
    var cap = @min(limit, hard_cap);
    if (packet_limit > 512) cap = @min(cap, packet_limit - 512);
    if (cap == 0) return sftp_chunk_size;
    return @intCast(cap);
}

pub fn statusError(code: u32) ?anyerror {
    return switch (code) {
        sftp.StatusCode.OK => null,
        sftp.StatusCode.NO_SUCH_FILE => error.FileNotFound,
        sftp.StatusCode.PERMISSION_DENIED => error.AccessDenied,
        sftp.StatusCode.EOF => error.EndOfStream,
        sftp.StatusCode.OP_UNSUPPORTED => error.UnsupportedOperation,
        else => error.SftpFailure,
    };
}

pub fn sftpError(reply: []const u8) anyerror {
    if (reply.len >= 9 and reply[0] == sftp.FXP.STATUS) {
        const code = std.mem.readInt(u32, reply[5..9], .big);
        return statusError(code) orelse error.ProtocolError;
    }
    return error.ProtocolError;
}

pub fn checkStatus(reply: []const u8) !void {
    if (reply.len < 9 or reply[0] != sftp.FXP.STATUS) return error.ProtocolError;
    const code = std.mem.readInt(u32, reply[5..9], .big);
    if (statusError(code)) |e| return e;
}
