//! PTY 会话状态与前端 Attachment：环形输出缓冲、pump、cwd 同步和发送队列。
//! Manager 只负责生命周期；这些状态由本文件持有，避免把连接队列和会话回收混在一起。

const std = @import("std");
const builtin = @import("builtin");
const http = std.http;
const net = std.Io.net;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const pty = @import("pty.zig");
const platform = @import("platform.zig");
const ids = @import("term/protocol_ids.zig");
const parseSessionId = ids.parseSessionId;
const parseOffset = ids.parseOffset;

const writer_stack = 128 * 1024;
const pump_read_bytes = 64 * 1024;

pub const Attachment = struct {
    io: Io,
    gpa: Allocator,
    ws: *http.Server.WebSocket,
    stream: *const net.Stream,
    session: ?*Session = null,
    /// 建立这条 WebSocket 时绑定的登录会话；登录会话注销/过期后由 Manager 关闭。
    auth_session: [16]u8 = @splat(0),
    /// 直接写 socket 时用（attach 失败的错误帧）；正常输出走队列。
    send_mutex: Io.Mutex = .init,
    /// pump/attach 与连接线程会并发读写，必须是原子量。
    alive: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),

    /// 每个前端一条写线程。pump 只把输出放进队列，绝不在持有 session 锁时
    /// 阻塞在慢客户端上；队列有硬上限，超过就断开，避免无限占内存。
    out_mutex: Io.Mutex = .init,
    out_cond: Io.Condition = .init,
    /// 一块固定的字节队列；帧只保存 offset/len，不再逐帧 malloc。
    out_buf: []u8 = &.{},
    out_len: usize = 0,
    out_start: usize = 0,
    out_frames: std.ArrayList(Frame) = .empty,
    out_head: usize = 0,
    out_closed: bool = false,
    writer: ?std.Thread = null,
    /// writer 批量写 socket 的暂存区；只在 writer 线程使用。
    write_buf: [max_write_batch]u8 = undefined,

    const max_out_bytes: usize = 1024 * 1024;
    /// 字节数管不住空帧：一条 0 字节 ping 只占队列项。限制帧数，避免慢客户端
    /// 用海量 ping 把内存堆到几百 MB。
    const max_out_frames: usize = 1024;
    const max_write_batch: usize = 256 * 1024;
    const Frame = struct {
        offset: usize,
        len: usize,
        op: http.Server.WebSocket.Opcode,
    };

    fn ensureBuffers(self: *Attachment) !void {
        if (self.out_buf.len != 0) return;
        self.out_buf = try self.gpa.alloc(u8, max_out_bytes);
        errdefer {
            self.gpa.free(self.out_buf);
            self.out_buf = &.{};
        }
        try self.out_frames.ensureTotalCapacity(self.gpa, max_out_frames);
    }

    pub fn startWriter(self: *Attachment) !void {
        try self.ensureBuffers();
        self.writer = std.Thread.spawn(.{ .stack_size = writer_stack }, writerLoop, .{self}) catch |err| {
            self.deinitQueue();
            return err;
        };
    }

    pub fn stopWriter(self: *Attachment) void {
        self.out_mutex.lockUncancelable(self.io);
        self.out_closed = true;
        self.out_cond.broadcast(self.io);
        self.out_mutex.unlock(self.io);
        // 唤醒可能卡在慢客户端写操作里的 writer，否则 join 会一直等。
        self.stream.shutdown(self.io, .both) catch {};
        if (self.writer) |thread| {
            thread.join();
            self.writer = null;
        }
        self.deinitQueue();
    }

    pub fn dropQueued(self: *Attachment) void {
        self.out_mutex.lockUncancelable(self.io);
        defer self.out_mutex.unlock(self.io);
        self.out_len = 0;
        self.out_start = 0;
        self.out_frames.clearRetainingCapacity();
        self.out_head = 0;
    }

    fn compactLocked(self: *Attachment) void {
        if (self.out_start == 0 and self.out_head == 0) return;
        const old_start = self.out_start;
        const rest = self.out_len - old_start;
        if (rest > 0) std.mem.copyForwards(u8, self.out_buf[0..rest], self.out_buf[old_start..self.out_len]);
        self.out_len = rest;
        self.out_start = 0;

        const pending = self.out_frames.items.len - self.out_head;
        if (pending > 0) {
            std.mem.copyForwards(Frame, self.out_frames.items[0..pending], self.out_frames.items[self.out_head..]);
            for (self.out_frames.items[0..pending]) |*frame| frame.offset -= old_start;
        }
        self.out_frames.items.len = pending;
        self.out_head = 0;
    }

    fn deinitQueue(self: *Attachment) void {
        self.out_mutex.lockUncancelable(self.io);
        defer self.out_mutex.unlock(self.io);
        if (self.out_buf.len > 0) self.gpa.free(self.out_buf);
        self.out_buf = &.{};
        self.out_frames.deinit(self.gpa);
        self.out_frames = .empty;
        self.out_len = 0;
        self.out_start = 0;
        self.out_head = 0;
    }

    pub fn sendRaw(self: *Attachment, data: []const u8, op: http.Server.WebSocket.Opcode) !void {
        if (!self.alive.load(.acquire)) return error.Closed;
        self.out_mutex.lockUncancelable(self.io);
        defer self.out_mutex.unlock(self.io);
        if (self.out_closed) return error.Closed;
        try self.ensureBuffers();

        const chunks = if (data.len == 0) 1 else (data.len + max_write_batch - 1) / max_write_batch;
        if (self.out_frames.items.len - self.out_head + chunks > max_out_frames) {
            self.compactLocked();
            if (self.out_frames.items.len - self.out_head + chunks > max_out_frames) return error.QueueFull;
        }
        if (self.out_len + data.len > max_out_bytes) {
            self.compactLocked();
            if (self.out_len + data.len > max_out_bytes) return error.QueueFull;
        }
        // 已消费帧仍占着数组尾部槽位；即使 pending 很少，也要先压缩才能
        // appendAssumeCapacity，否则长期运行时下标会越过分配容量。
        if (self.out_frames.items.len + chunks > self.out_frames.capacity) {
            self.compactLocked();
        }

        if (data.len == 0) {
            self.out_frames.appendAssumeCapacity(.{ .offset = self.out_len, .len = 0, .op = op });
        } else {
            var off: usize = 0;
            while (off < data.len) {
                const n = @min(data.len - off, max_write_batch);
                @memcpy(self.out_buf[self.out_len..][0..n], data[off..][0..n]);
                self.out_frames.appendAssumeCapacity(.{ .offset = self.out_len, .len = n, .op = op });
                self.out_len += n;
                off += n;
            }
        }
        self.out_cond.signal(self.io);
    }

    pub fn sendText(self: *Attachment, data: []const u8) !void {
        return self.sendRaw(data, .text);
    }

    fn writerLoop(self: *Attachment) void {
        while (true) {
            self.out_mutex.lockUncancelable(self.io);
            while (self.out_head == self.out_frames.items.len and !self.out_closed) {
                self.out_cond.waitUncancelable(self.io, &self.out_mutex);
            }
            if (self.out_head == self.out_frames.items.len) {
                self.out_len = 0;
                self.out_start = 0;
                self.out_frames.clearRetainingCapacity();
                self.out_head = 0;
                self.out_mutex.unlock(self.io);
                return;
            }

            const first = self.out_frames.items[self.out_head];
            var end = self.out_head + 1;
            var total = first.len;
            if (first.op == .binary) {
                while (end < self.out_frames.items.len) {
                    const next = self.out_frames.items[end];
                    if (next.op != .binary or total + next.len > max_write_batch) break;
                    total += next.len;
                    end += 1;
                }
            }

            @memcpy(self.write_buf[0..total], self.out_buf[first.offset..][0..total]);
            const op = first.op;
            self.out_head = end;
            if (self.out_head == self.out_frames.items.len) {
                self.out_len = 0;
                self.out_start = 0;
                self.out_frames.clearRetainingCapacity();
                self.out_head = 0;
            } else {
                self.out_start = self.out_frames.items[self.out_head].offset;
            }
            self.out_mutex.unlock(self.io);

            self.send_mutex.lockUncancelable(self.io);
            self.ws.writeMessage(self.write_buf[0..total], op) catch {
                self.send_mutex.unlock(self.io);
                self.alive.store(false, .release);
                self.stream.shutdown(self.io, .both) catch {};
                return;
            };
            self.send_mutex.unlock(self.io);
            if (op == .connection_close) {
                self.stream.shutdown(self.io, .both) catch {};
                return;
            }
        }
    }
};

/// 会话被新前端接管时发给旧前端的 WebSocket 关闭码。
///
/// 浏览器拿到这个码就知道“不是我掉线，是别的窗口接管了”，因此不会自动重连；
/// 否则两个页面会互相把对方踢下线，来回争抢同一个 shell。
const taken_over_close = [2]u8{ 0x0F, 0xA1 }; // 4001

pub fn sendTakenOver(att: *Attachment) bool {
    // 只入队，不在这里写 socket：attach 持有 manager/session 锁，任何阻塞写
    // 都会把整个接管路径卡死。写线程空闲时会发出 4001；如果它正卡在慢客户端
    // 的写操作里，sweep 会在 2 秒后强制关闭连接，旧页面最多按 1006 处理。
    att.dropQueued();
    att.sendRaw(&taken_over_close, .connection_close) catch return false;
    return true;
}

pub const Lifecycle = enum { active, closing, closed };

pub const Session = struct {
    io: Io,
    gpa: Allocator,
    id: [16]u8,
    /// 创建这个 shell 的登录会话；注销/过期后整个 shell 一起结束。
    auth_session: [16]u8 = @splat(0),
    master: pty.Handle,
    child: pty.ProcessId,
    pump_thread: ?std.Thread = null,
    mutex: Io.Mutex = .init,
    buf: []u8,
    /// 允许增长到的上限；0 表示固定容量（测试用栈缓冲）。
    buf_max: usize = 0,
    /// buf 中有效数据的起点（环形）。
    start: usize = 0,
    len: usize = 0,
    /// 缓冲区里最旧字节的绝对偏移。
    start_abs: u64 = 0,
    /// 从创建到现在累计输出的字节数。
    total: u64 = 0,
    attachment: ?*Attachment = null,
    /// 唯一的生命周期引用计数：sessions 列表、每个 Attachment、每次 stop
    /// 各持有一个；最后一个 release 负责 join pump、reap 并释放内存。
    refs: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),
    /// destroy 时置位，让 pump 的 poll 循环尽快退出。
    stopping: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    stop_mutex: Io.Mutex = .init,
    /// 唤醒 pump 的事件；初始化失败时退回等待超时。
    wake: platform.Waker = .{},
    /// Windows 下管道异步读取线程；POSIX 不使用。
    reader: platform.PipeReader = .{},
    lifecycle: Lifecycle = .active,
    closed_ns: i96 = 0,
    last_activity_ns: i96 = 0,
    /// 远程连接（SSH）。child 为 -1 时 cwd 来自这里，而不是 /proc。
    remote: ?Remote = null,
    /// SSH owner 线程；本地 PTY 会话为 null。
    remote_thread: ?std.Thread = null,
    /// shell 最近一次被观测到的 cwd（绝对路径）。
    cwd: [std.fs.max_path_bytes]u8 = undefined,
    cwd_len: usize = 0,
    cwd_valid: bool = false,
    /// 读取 cwd 的临时缓冲放堆上，避免在泵线程/连接线程栈上放
    /// max_path_bytes（Windows 约 96 KiB）的大数组；串行化并发刷新。
    cwd_read_mutex: Io.Mutex = .init,
    cwd_read_buf: []u8 = &.{},

    /// 跨线程读 Handle 时在会话锁内复制，避免和 pump 退出时清空 hpc
    /// 构成非原子数据竞争。返回值只用于不访问 hpc 的只读字段。
    pub fn masterSnapshot(self: *Session) pty.Handle {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.master;
    }

    pub fn tryMasterSnapshot(self: *Session) ?pty.Handle {
        if (!self.mutex.tryLock()) return null;
        defer self.mutex.unlock(self.io);
        return self.master;
    }

    fn now(self: *Session) i96 {
        return Io.Clock.awake.now(self.io).nanoseconds;
    }

    fn appendLocked(self: *Session, data: []const u8) void {
        self.total += data.len;

        // 空闲会话只占 64 KiB；输出多了再翻倍到 512 KiB，避免一开始就全量常驻。
        const needed = self.len + data.len;
        if (needed > self.buf.len and self.buf.len < self.buf_max) {
            var want = self.buf.len;
            while (want < needed and want < self.buf_max) want *= 2;
            if (want > self.buf_max) want = self.buf_max;
            if (want > self.buf.len) _ = self.growLocked(want);
        }

        if (data.len >= self.buf.len) {
            // 单次输出比整个缓冲还大，只保留最后 buf.len 字节。
            const tail = data[data.len - self.buf.len ..];
            @memcpy(self.buf, tail);
            self.start = 0;
            self.len = self.buf.len;
            self.start_abs = self.total - self.buf.len;
            return;
        }

        const overflow = if (self.len + data.len > self.buf.len)
            self.len + data.len - self.buf.len
        else
            0;
        if (overflow > 0) {
            self.start = (self.start + overflow) % self.buf.len;
            self.len -= overflow;
            self.start_abs += overflow;
        }

        const write_at = (self.start + self.len) % self.buf.len;
        const first = @min(data.len, self.buf.len - write_at);
        @memcpy(self.buf[write_at..][0..first], data[0..first]);
        if (first < data.len) {
            @memcpy(self.buf[0 .. data.len - first], data[first..]);
        }
        self.len += data.len;
    }

    /// 扩容并把环形内容按顺序搬成线性布局（start = 0）。失败时保持原缓冲。
    fn growLocked(self: *Session, want: usize) bool {
        const gpa = self.gpa;
        const new_buf = gpa.alloc(u8, want) catch return false;
        const first = @min(self.len, self.buf.len - self.start);
        @memcpy(new_buf[0..first], self.buf[self.start..][0..first]);
        if (self.len > first) @memcpy(new_buf[first..self.len], self.buf[0 .. self.len - first]);
        gpa.free(self.buf);
        self.buf = new_buf;
        self.start = 0;
        return true;
    }

    /// 发送环形缓冲的一段；数据可能在物理上分成两段。
    pub fn sendRing(self: *Session, att: *Attachment, index: usize, count: usize) !void {
        if (count == 0) return;
        const begin = (self.start + index) % self.buf.len;
        const first = @min(count, self.buf.len - begin);
        try att.sendRaw(self.buf[begin..][0..first], .binary);
        if (first < count) {
            try att.sendRaw(self.buf[0 .. count - first], .binary);
        }
    }
};

/// 远程会话的回调：由 SSH 层提供 cwd、resize 与停止。
pub const Remote = struct {
    ctx: *anyopaque,
    cwd: *const fn (ctx: *anyopaque, buf: []u8) ?usize,
    /// 立刻向远端查询一次 cwd（而不是只读 owner 线程的缓存）。
    refresh_cwd: *const fn (ctx: *anyopaque) void,
    resize: *const fn (ctx: *anyopaque, cols: u16, rows: u16) void,
    exit_status: ?*const fn (ctx: *anyopaque) ?u32 = null,
    stop: *const fn (ctx: *anyopaque) void,
    destroy: *const fn (ctx: *anyopaque) void,
};

fn readProcCwd(io: Io, master: pty.Handle, child: pty.ProcessId, buf: []u8) ?usize {
    return pty.readCwd(io, master, child, buf);
}

/// 把 shell 的绝对 cwd 转成相对 `/` 的路径；文件面板固定以 `/` 为根。
fn relativeCwd(abs_raw: []const u8) ?[]const u8 {
    var abs = abs_raw;
    while (abs.len > 1 and abs[abs.len - 1] == '/') abs = abs[0 .. abs.len - 1];

    if (abs.len == 1 and abs[0] == '/') return "";
    if (abs.len > 1 and abs[0] == '/') return abs[1..];
    return null;
}

pub fn sendCwd(att: *Attachment, abs_raw: []const u8) !void {
    const rel = relativeCwd(abs_raw) orelse return;
    // JSON 会把每个控制字节转义成 6 个字符（`\u00XX`），按实际路径长度
    // 动态分配，不把 max_path_bytes*6（Windows 约 590 KiB）压在栈上。
    const buf = try att.gpa.alloc(u8, rel.len * 6 + 64);
    defer att.gpa.free(buf);
    var w: std.Io.Writer = .fixed(buf);
    const Payload = struct {
        t: []const u8 = "cwd",
        path: []const u8,
    };
    std.json.Stringify.value(Payload{ .path = rel }, .{}, &w) catch return error.WriteFailed;
    try att.sendText(w.buffered());
}

/// 读取 shell 的 cwd，变了才发；force 用于客户端主动请求。
pub fn refreshCwd(s: *Session, force: bool) void {
    s.cwd_read_mutex.lockUncancelable(s.io);
    defer s.cwd_read_mutex.unlock(s.io);
    if (s.cwd_read_buf.len == 0) {
        s.cwd_read_buf = s.gpa.alloc(u8, std.fs.max_path_bytes) catch return;
    }
    const buf = s.cwd_read_buf;
    const n = if (s.remote) |r|
        r.cwd(r.ctx, buf) orelse return
    else
        readProcCwd(s.io, s.masterSnapshot(), s.child, buf) orelse return;
    const abs = buf[0..n];
    if (!std.unicode.utf8ValidateSlice(abs)) return;

    s.mutex.lockUncancelable(s.io);
    defer s.mutex.unlock(s.io);

    const changed = !s.cwd_valid or !std.mem.eql(u8, s.cwd[0..s.cwd_len], abs);
    if (changed) {
        if (abs.len > s.cwd.len) return;
        @memcpy(s.cwd[0..abs.len], abs);
        s.cwd_len = abs.len;
        s.cwd_valid = true;
    }
    if (!changed and !force) return;

    const att = s.attachment orelse return;
    if (!att.alive.load(.acquire)) return;
    sendCwd(att, abs) catch {
        att.alive.store(false, .release);
        att.stream.shutdown(s.io, .both) catch {};
    };
}

pub fn pump(s: *Session) void {
    var batch: [pump_read_bytes]u8 = undefined;
    // 500ms 一跳保证 cwd 轮询；stop 会写 wake，不必等超时。
    var idle_ticks: u8 = 0;
    var last_cwd_ns: i96 = 0;

    const emit = struct {
        fn run(session: *Session, data: []const u8) void {
            const io = session.io;
            session.mutex.lockUncancelable(io);
            session.appendLocked(data);
            if (session.attachment != null) session.last_activity_ns = session.now();
            if (session.attachment) |att| {
                if (att.alive.load(.acquire)) {
                    while (true) {
                        att.sendRaw(data, .binary) catch |err| switch (err) {
                            error.QueueFull => {
                                session.mutex.unlock(io);
                                Io.sleep(io, Io.Duration.fromMilliseconds(1), .real) catch {};
                                session.mutex.lockUncancelable(io);
                                if (session.attachment != att or session.stopping.load(.acquire)) break;
                                continue;
                            },
                            else => {
                                att.alive.store(false, .release);
                                att.stream.shutdown(io, .both) catch {};
                                break;
                            },
                        };
                        break;
                    }
                }
            }
            session.mutex.unlock(io);
        }
    }.run;

    const is_windows = builtin.os.tag == .windows;
    var close_thread: ?std.Thread = null;
    outer: while (!s.stopping.load(.acquire)) {
        const ready = if (is_windows) blk: {
            // 本地 ConPTY 的 conhost 不会因 shell 退出自行关闭输出管道；同时等
            // shell 进程句柄，退出后关闭伪控制台让 conhost 刷出收尾输出并关闭管道。
            const proc = if (s.remote == null and close_thread == null) s.master.process else null;
            switch (s.reader.wait(s.io, &s.wake, proc, 500) catch break) {
                .data => break :blk pty.WaitResult.handle,
                .wake => break :blk pty.WaitResult.wake,
                .timeout => break :blk pty.WaitResult.timeout,
                .process => {
                    s.mutex.lockUncancelable(s.io);
                    const maybe_hpc = s.master.hpc;
                    s.master.hpc = null;
                    s.mutex.unlock(s.io);
                    if (maybe_hpc) |h| {
                        if (std.Thread.spawn(.{}, pty.closePseudoConsole, .{h})) |t| {
                            close_thread = t;
                        } else |_| {
                            pty.closePseudoConsole(h);
                        }
                    }
                    break :blk pty.WaitResult.handle;
                },
            }
        } else pty.waitHandleEvent(s.io, s.master, &s.wake, 500) catch break;
        switch (ready) {
            .timeout => {
                idle_ticks +%= 1;
                if (idle_ticks % 2 == 1) refreshCwd(s, false);
                continue;
            },
            .wake => {
                if (close_thread != null) {
                    s.wake.drain();
                    continue;
                }
                break;
            },
            .handle => {},
        }
        idle_ticks = 0;

        var batch_len: usize = 0;
        while (true) {
            // 直接读进聚合缓冲的剩余空间，省掉一次 64 KiB 的临时拷贝。
            var n: usize = 0;
            if (is_windows) {
                n = s.reader.read(s.io, batch[batch_len..]) catch break;
            } else {
                n = pty.read(s.master, batch[batch_len..]) catch |err| switch (err) {
                    error.WouldBlock => break,
                    else => break :outer,
                };
            }
            if (n == 0) break :outer;
            batch_len += n;
            if (batch_len == batch.len) {
                emit(s, batch[0..batch_len]);
                batch_len = 0;
            }
            // 同一次等待之后通常还有后续小包；继续非阻塞读，凑满
            // 64 KiB 再交给 WebSocket，避免一个 PTY 小包一个 frame。
            const more = if (is_windows) s.reader.hasMore(s.io) else pty.hasMoreReadable(s.master);
            if (!more) break;
        }
        if (batch_len > 0) emit(s, batch[0..batch_len]);

        // `cd` 的提示符就是最后一块输出，没必要等下一次 500ms 空闲心跳才发现 cwd
        // 变了。输出后最多每 100ms 查一次，持续刷屏时每秒也只多读 10 次。
        const now_ns = Io.Clock.awake.now(s.io).nanoseconds;
        if (now_ns - last_cwd_ns >= 100 * std.time.ns_per_ms) {
            last_cwd_ns = now_ns;
            refreshCwd(s, false);
        }
    }
    if (close_thread) |t| {
        // 销毁路径不能因为 conhost 卡在 ClosePseudoConsole 而永久 join 卡死；
        // 该线程只持有 HPCON 句柄，detach 后自行收尾是安全的。
        if (s.stopping.load(.acquire)) t.detach() else t.join();
    }

    const io = s.io;
    s.mutex.lockUncancelable(io);
    s.lifecycle = .closed;
    s.closed_ns = s.now();
    if (!s.stopping.load(.acquire)) {
        if (s.attachment) |att| {
            if (att.alive.load(.acquire)) {
                var exit_buf: [64]u8 = undefined;
                const exit_frame = if (s.remote) |r| blk: {
                    if (r.exit_status) |get_status| {
                        if (get_status(r.ctx)) |code| {
                            break :blk std.fmt.bufPrint(&exit_buf, "{{\"t\":\"exit\",\"code\":{d}}}", .{code}) catch "{\"t\":\"exit\"}";
                        }
                    }
                    break :blk "{\"t\":\"exit\"}";
                } else "{\"t\":\"exit\"}";
                att.sendText(exit_frame) catch {};
                // 退出帧和 close 帧都走写线程；这里不能先 shutdown，否则慢一步
                // 的写线程还没 flush，浏览器只会看到一个没有原因的断开。
                att.sendRaw("", .connection_close) catch {};
            }
        }
    }
    s.mutex.unlock(io);
}

test "cwd relative to /" {
    try std.testing.expectEqualStrings("srv/work", relativeCwd("/srv/work").?);
    try std.testing.expectEqualStrings("srv/work", relativeCwd("/srv/work/").?);
    try std.testing.expectEqualStrings("", relativeCwd("/").?);
    try std.testing.expect(relativeCwd("srv/work") == null);
}

test "ring buffer replay offsets" {
    // 不启动真实 PTY：手工构造一个 Session 测环形逻辑。
    var buf: [16]u8 = undefined;
    var s: Session = .{
        .io = std.testing.io,
        .gpa = std.testing.allocator,
        .id = @splat(0),
        .master = pty.invalid_handle,
        .child = -1,
        .buf = &buf,
    };
    s.appendLocked("abcdefghij");
    try std.testing.expectEqual(@as(usize, 10), s.len);
    try std.testing.expectEqual(@as(u64, 0), s.start_abs);
    s.appendLocked("klmnopqrst");
    // 16 字节容量，保留最后 16 字节。
    try std.testing.expectEqual(@as(usize, 16), s.len);
    try std.testing.expectEqual(@as(u64, 4), s.start_abs);
    try std.testing.expectEqual(@as(u64, 20), s.total);
}

test "ring buffer keeps the newest bytes for arbitrary appends" {
    var storage: [37]u8 = undefined;
    var s: Session = .{
        .io = std.testing.io,
        .gpa = std.testing.allocator,
        .id = @splat(0),
        .master = pty.invalid_handle,
        .child = -1,
        .buf = &storage,
    };

    var reference: std.ArrayList(u8) = .empty;
    defer reference.deinit(std.testing.allocator);

    var seed: u64 = 0x9e3779b97f4a7c15;
    var step: usize = 0;
    while (step < 300) : (step += 1) {
        seed = seed *% 6364136223846793005 +% 1442695040888963407;
        const len = 1 + @as(usize, @intCast((seed >> 40) % 60));
        var tmp: [64]u8 = undefined;
        for (tmp[0..len]) |*b| {
            seed = seed *% 6364136223846793005 +% 1442695040888963407;
            b.* = @truncate(seed >> 33);
        }

        s.appendLocked(tmp[0..len]);
        try reference.appendSlice(std.testing.allocator, tmp[0..len]);

        const keep = @min(reference.items.len, storage.len);
        try std.testing.expectEqual(keep, s.len);
        try std.testing.expectEqual(reference.items.len, s.total);
        try std.testing.expectEqual(reference.items.len - keep, s.start_abs);

        var got: [storage.len]u8 = undefined;
        for (0..s.len) |i| got[i] = s.buf[(s.start + i) % s.buf.len];
        try std.testing.expectEqualSlices(
            u8,
            reference.items[reference.items.len - keep ..],
            got[0..s.len],
        );
    }
}

test "ring buffer grows on demand up to its cap" {
    var s: Session = .{
        .io = std.testing.io,
        .gpa = std.testing.allocator,
        .id = @splat(0),
        .master = pty.invalid_handle,
        .child = -1,
        .buf = try std.testing.allocator.alloc(u8, 4),
        .buf_max = 16,
    };
    defer std.testing.allocator.free(s.buf);

    s.appendLocked("ab");
    try std.testing.expectEqual(@as(usize, 4), s.buf.len);
    s.appendLocked("cdef");
    try std.testing.expectEqual(@as(usize, 8), s.buf.len);
    s.appendLocked("ghijklmn");
    try std.testing.expectEqual(@as(usize, 16), s.buf.len);
    try std.testing.expectEqual(@as(u64, 14), s.total);
    try std.testing.expectEqual(@as(usize, 14), s.len);
    try std.testing.expectEqual(@as(u64, 0), s.start_abs);

    var got: [16]u8 = undefined;
    for (0..s.len) |i| got[i] = s.buf[(s.start + i) % s.buf.len];
    try std.testing.expectEqualStrings("abcdefghijklmn", got[0..s.len]);

    s.appendLocked("op");
    s.appendLocked("qr");
    try std.testing.expectEqual(@as(usize, 16), s.buf.len);
    try std.testing.expectEqual(@as(u64, 2), s.start_abs);
    for (0..s.len) |i| got[i] = s.buf[(s.start + i) % s.buf.len];
    try std.testing.expectEqualStrings("cdefghijklmnopqr", got[0..s.len]);
}

test "session id parsing rejects junk" {
    try std.testing.expect(parseSessionId("0123456789abcdef0123456789abcdef") != null);
    try std.testing.expect(parseSessionId(null) == null);
    try std.testing.expect(parseSessionId("0123456789abcdef") == null);
    try std.testing.expect(parseSessionId("0123456789abcdef0123456789abcdeg") == null);
    try std.testing.expectEqual(@as(u64, 123), parseOffset("123"));
    try std.testing.expectEqual(@as(u64, 0), parseOffset("nope"));
    try std.testing.expectEqual(@as(u64, 0), parseOffset(null));
}

fn testAttachment() Attachment {
    return .{
        .io = std.testing.io,
        .gpa = std.testing.allocator,
        .ws = undefined,
        .stream = undefined,
    };
}

test "output queue is bounded by frame count as well as bytes" {
    var att = testAttachment();
    defer att.deinitQueue();

    var i: usize = 0;
    while (i < Attachment.max_out_frames) : (i += 1) try att.sendRaw("", .pong);
    try std.testing.expectError(error.QueueFull, att.sendRaw("", .pong));
    try std.testing.expectEqual(@as(usize, 0), att.out_len);
    try std.testing.expectEqual(Attachment.max_out_frames, att.out_frames.items.len);
}

test "output queue compacts consumed frames that still occupy capacity" {
    var att = testAttachment();
    defer att.deinitQueue();

    var i: usize = 0;
    while (i < Attachment.max_out_frames) : (i += 1) try att.sendRaw("", .pong);
    // 模拟写线程不断消费前面的帧，但队列始终没有彻底清空过。旧实现只按
    // pending 判上限，已消费帧会一直占着数组槽位，最终写到容量之外。
    var round: usize = 0;
    while (round < Attachment.max_out_frames * 2) : (round += 1) {
        att.out_head = att.out_frames.items.len - 1;
        try att.sendRaw("", .pong);
    }
    try std.testing.expect(att.out_frames.items.len <= att.out_frames.capacity);
}

test "cwd control bytes fit the escaped json buffer" {
    var att = testAttachment();
    defer att.deinitQueue();

    var path: [2001]u8 = undefined;
    path[0] = '/';
    @memset(path[1..], 1);
    try sendCwd(&att, &path);
    try std.testing.expectEqual(@as(usize, 1), att.out_frames.items.len);
    const frame = att.out_frames.items[0];
    const queued = att.out_buf[frame.offset..][0..frame.len];
    try std.testing.expect(std.mem.indexOf(u8, queued, "\\u0001") != null);
}
