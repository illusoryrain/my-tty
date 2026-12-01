//! 常驻 PTY 会话管理器（不依赖任何终端复用器）。
//!
//! WebSocket 只是会话的一个“前端”：断开后 PTY 继续运行，输出进入每会话
//! 最多 512 KiB（初始 64 KiB，按需增长）的环形缓冲。重连时客户端带上会话 id
//! 和已收到的字节偏移，服务端只回放缺失部分（不会 reset 终端，因此不影响
//! 文本选择/复制）。
//!
//! 线程模型：
//!   - 每个会话一条 pump 线程，只负责读 PTY、写环形缓冲、转发给当前前端。
//!   - 每条 WebSocket 连接线程负责读输入、resize、以及最后的 detach。
//!
//! 协议（文本帧为 JSON，二进制帧为终端数据）：
//!   ready {"t":"ready","session":"<32 hex>","offset":N}
//!         在回放前发送；客户端把 offset 设为 N，之后按二进制帧长度累加。
//!   gap   {"t":"gap","lost":N}   缓冲区已丢弃 N 字节，从当前最旧的数据开始回放。
//!   exit  {"t":"exit"}           shell 已退出。
//!   cwd   {"t":"cwd","path":"<相对文件 root>"}  shell 的工作目录变化；只在
//!         cwd 位于文件 root 内时发送，path 为相对 root 的 POSIX 路径。
//!   error {"t":"error","reason":"..."}
//! 客户端 → 服务端：二进制 = 输入；文本 {t:"resize",cols,rows}、{t:"cwd"}
//! （立即读一次并回报 cwd）或 {t:"close"}。

const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;

const pty = @import("pty.zig");
const config = @import("config.zig");
const process = @import("term/process_cleanup.zig");
const ids = @import("term/protocol_ids.zig");
pub const parseSessionId = ids.parseSessionId;
pub const parseOffset = ids.parseOffset;
const auth = @import("auth.zig");

const Allocator = std.mem.Allocator;
const state = @import("session_state.zig");
pub const Attachment = state.Attachment;
const Session = state.Session;
const sendTakenOver = state.sendTakenOver;
const sendCwd = state.sendCwd;
const pump = state.pump;
pub const refreshCwd = state.refreshCwd;

/// 会话输出缓冲的上限；创建时只分配 initial_ring_capacity，按需翻倍。
const ring_capacity: usize = 512 * 1024;
const initial_ring_capacity: usize = 64 * 1024;
const closed_grace_ns: i96 = 60 * std.time.ns_per_s;

const Retired = struct {
    att: *Attachment,
    deadline_ns: i96,
};

pub const Manager = struct {
    io: Io,
    gpa: Allocator,
    cfg: *const config.Config,
    /// 登录会话校验由 server 在启动时绑定；单元测试里的 Manager 不需要。
    auth_state: ?*auth.Auth = null,
    mutex: Io.Mutex = .init,
    sessions: std.ArrayList(*Session) = .empty,
    /// 被接管、但还没 detach 的旧前端。写线程如果卡住，由 sweep 在 2 秒后
    /// 直接 shutdown，避免旧连接永久占着 socket，也保证 attach 不必等它。
    retire_mutex: Io.Mutex = .init,
    retiring: std.ArrayList(Retired) = .empty,
    /// 当前还挂着的 WebSocket 前端数量；退出时用来判断是否可以安全释放会话。
    live_attachments: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    pub fn init(io: Io, gpa: Allocator, cfg: *const config.Config) Manager {
        return .{ .io = io, .gpa = gpa, .cfg = cfg };
    }

    /// 只释放列表本身；会话应当在 shutdown() 里清理干净。
    pub fn deinit(self: *Manager) void {
        self.retiring.deinit(self.gpa);
        self.sessions.deinit(self.gpa);
    }

    fn retire(self: *Manager, att: *Attachment) void {
        self.retire_mutex.lockUncancelable(self.io);
        defer self.retire_mutex.unlock(self.io);
        self.retiring.append(self.gpa, .{
            .att = att,
            .deadline_ns = self.now() + 2 * std.time.ns_per_s,
        }) catch {
            att.stream.shutdown(self.io, .both) catch {};
        };
    }

    fn unretire(self: *Manager, att: *Attachment) void {
        self.retire_mutex.lockUncancelable(self.io);
        defer self.retire_mutex.unlock(self.io);
        var i: usize = 0;
        while (i < self.retiring.items.len) : (i += 1) {
            if (self.retiring.items[i].att == att) {
                _ = self.retiring.swapRemove(i);
                return;
            }
        }
    }

    fn sweepRetiring(self: *Manager, ts: i96) void {
        self.retire_mutex.lockUncancelable(self.io);
        defer self.retire_mutex.unlock(self.io);
        var i: usize = 0;
        while (i < self.retiring.items.len) {
            const r = self.retiring.items[i];
            if (ts < r.deadline_ns) {
                i += 1;
                continue;
            }
            _ = self.retiring.swapRemove(i);
            r.att.stream.shutdown(self.io, .both) catch {};
        }
    }

    fn shutAttachment(self: *Manager, att: *Attachment) void {
        att.alive.store(false, .release);
        att.stream.shutdown(self.io, .both) catch {};
    }

    /// 注销/过期时结束一个登录会话拥有的全部终端：关闭前端并杀掉 shell。
    /// 不能只关 WebSocket：否则旧 shell 会继续运行，而且新登录只要拿到旧的
    /// session id 就还能接回它（session id 也会出现在代理日志的 URL 里）。
    pub fn revokeAuthSession(self: *Manager, session_id: [16]u8) void {
        self.revokeSessions(session_id, null);
    }

    /// 定期复查登录会话。会话过期/被淘汰后，终端也必须跟着结束。
    pub fn enforceAuth(self: *Manager, auth_state: *auth.Auth) void {
        self.revokeSessions(null, auth_state);
    }

    fn revokeSessions(
        self: *Manager,
        owner: ?[16]u8,
        auth_state: ?*auth.Auth,
    ) void {
        self.mutex.lockUncancelable(self.io);
        var i: usize = 0;
        while (i < self.sessions.items.len) {
            const s = self.sessions.items[i];
            s.mutex.lockUncancelable(self.io);

            const revoke = if (owner) |id|
                std.mem.eql(u8, &s.auth_session, &id)
            else
                !(auth_state orelse unreachable).sessionValid(&s.auth_session);

            // 同一轮里可能已经标记过；不要每秒重复扫 /proc、重复杀进程。
            const first = revoke and !s.closing;
            if (first) {
                if (s.attachment) |att| self.shutAttachment(att);
                s.closing = true;
            }
            const destroy_now = revoke and s.attachment == null and s.attachments == 0;
            s.mutex.unlock(self.io);

            if (destroy_now) {
                self.destroyLocked(s);
            } else {
                if (first) self.stopLocked(s);
                i += 1;
            }
        }
        self.mutex.unlock(self.io);

        // 被接管、正在 retire 的旧前端也要按同一个登录会话关掉。
        self.retire_mutex.lockUncancelable(self.io);
        defer self.retire_mutex.unlock(self.io);
        for (self.retiring.items) |r| {
            const revoke = if (owner) |id|
                std.mem.eql(u8, &r.att.auth_session, &id)
            else
                !(auth_state orelse unreachable).sessionValid(&r.att.auth_session);
            if (revoke) self.shutAttachment(r.att);
        }
    }

    fn now(self: *Manager) i96 {
        return Io.Clock.awake.now(self.io).nanoseconds;
    }

    /// attach 时不能无限等 session 锁：慢客户端可能让 pump 长时间卡在写 socket 上。
    fn lockSessionBounded(self: *Manager, s: *Session, timeout_ms: u32) bool {
        var waited: u32 = 0;
        while (!s.mutex.tryLock()) {
            if (waited >= timeout_ms) return false;
            Io.sleep(self.io, Io.Duration.fromMilliseconds(2), .real) catch return false;
            waited += 2;
        }
        return true;
    }

    /// 找到已有会话就 attach；否则创建新会话。整个过程持有 manager 锁，
    /// 保证 sweep 不会在 attach 期间释放会话。
    pub fn attach(
        self: *Manager,
        att: *Attachment,
        session_id: ?[16]u8,
        offset: u64,
    ) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        // 票据/握手可能刚好和注销并发；拿到 manager 锁后再确认一次，避免
        // 注销流程已经清空会话后又新建一个属于已失效登录会话的 shell。
        if (self.auth_state) |a| {
            if (!a.sessionValid(&att.auth_session)) return error.Unauthorized;
        }

        const session = blk: {
            if (session_id) |sid| {
                if (self.findLocked(sid)) |found| {
                    if (!self.lockSessionBounded(found, 250)) return error.SessionBusy;
                    // 只有同一个登录会话才能接回已有 shell；注销后重新登录拿着
                    // 旧 session id 进来时，必须得到一个新会话，不能接管旧 shell。
                    const owned = std.mem.eql(u8, &found.auth_session, &att.auth_session);
                    // closed/closing 的会话不能再接；但旧前端可能还持有指针。
                    const reusable = owned and !found.closed and !found.closing;
                    const busy = found.attachment != null or found.attachments > 0;
                    found.mutex.unlock(self.io);
                    if (reusable) break :blk found;
                    // 只回收自己会话组里已经空闲的旧壳；不能销毁别的登录会话。
                    if (owned and !busy) self.destroyLocked(found);
                }
            }
            break :blk try self.createLocked(att.auth_session);
        };

        if (!self.lockSessionBounded(session, 250)) return error.SessionBusy;
        defer session.mutex.unlock(self.io);

        // 同一个会话被另一个前端接管时，先踢掉旧的。旧 Attachment 仍算一个
        // ref，必须等它自己 detach 后才能释放 Session。
        if (session.attachment) |old| {
            // 先入队 close：sendRaw 会检查 alive，不能先置 false。
            if (sendTakenOver(old)) {
                old.alive.store(false, .release);
                self.retire(old);
            } else {
                old.alive.store(false, .release);
                old.stream.shutdown(self.io, .both) catch {};
            }
            session.attachment = null;
        }

        const total = session.total;
        const start_abs = session.start_abs;
        var from = offset;
        if (from > total) from = total;
        var gap_lost: u64 = 0;
        if (from < start_abs) {
            gap_lost = start_abs - from;
            from = start_abs;
        }

        att.session = session;
        session.attachments += 1;
        session.last_activity_ns = self.now();
        _ = self.live_attachments.fetchAdd(1, .acq_rel);
        errdefer {
            att.session = null;
            if (session.attachments > 0) session.attachments -= 1;
            _ = self.live_attachments.fetchSub(1, .acq_rel);
        }

        var hello_buf: [128]u8 = undefined;
        const hello = std.fmt.bufPrint(
            &hello_buf,
            "{{\"t\":\"ready\",\"session\":\"{s}\",\"offset\":{d}}}",
            .{ std.fmt.bytesToHex(session.id, .lower), from },
        ) catch "{\"t\":\"ready\",\"offset\":0}";
        try att.sendText(hello);

        if (gap_lost > 0) {
            var gap_buf: [80]u8 = undefined;
            const note = std.fmt.bufPrint(&gap_buf, "{{\"t\":\"gap\",\"lost\":{d}}}", .{gap_lost}) catch
                "{\"t\":\"gap\"}";
            att.sendText(note) catch {};
        }

        const count: usize = @intCast(total - from);
        if (count > 0) {
            try session.sendRing(att, @intCast(from - start_abs), count);
        }

        if (session.cwd_valid) {
            sendCwd(att, session.cwd[0..session.cwd_len]) catch {};
        }

        session.attachment = att;
    }

    pub fn detach(self: *Manager, att: *Attachment) void {
        const session = att.session orelse {
            self.unretire(att);
            return;
        };
        // 必须先拿 session 锁再 unretire：attach 在持有同一把锁时把旧前端加入
        // retiring。否则 detach 可能先查不到条目、attach 随后又加入，留下悬空指针。
        session.mutex.lockUncancelable(self.io);
        self.unretire(att);
        att.session = null;
        if (session.attachment == att) session.attachment = null;
        session.last_activity_ns = self.now();
        if (session.attachments > 0) session.attachments -= 1;
        session.mutex.unlock(self.io);

        _ = self.live_attachments.fetchSub(1, .acq_rel);
        // closing 且 refs 变为 0 的会话交给 sweep 回收。不在这里拿着裸 Session*
        // 去抢 manager 锁：sweep 可能已经先把它释放，指针身份比较虽然不 deref，
        // 但多一次跨锁生命周期判断只会更脆弱。
    }

    /// 前端主动 {t:"close"}：立刻结束 shell，而不是留在后台等 TTL。
    pub fn destroyAttached(self: *Manager, att: *Attachment) void {
        const session = att.session orelse {
            att.alive.store(false, .release);
            return;
        };
        att.session = null;
        att.alive.store(false, .release);
        // 先叫醒可能正卡在写终端输出的 pump，再拿 session 锁，避免关闭分屏被慢客户端拖住。
        att.stream.shutdown(self.io, .both) catch {};

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        // 释放引用必须和 session 的事件在同一把锁下；释放后不再解引用 session。
        var destroy_now = false;
        var stop_now = false;
        if (self.containsLocked(session)) {
            session.mutex.lockUncancelable(self.io);
            const was_current = session.attachment == att;
            if (was_current) session.attachment = null;
            if (session.attachments > 0) session.attachments -= 1;
            const left = session.attachments;
            if (was_current and left > 0) {
                // 旧前端被顶掉后还没 detach；先把 shell/pump 停掉，等最后一个 ref。
                session.closing = true;
                stop_now = true;
            } else if (left == 0 and session.attachment == null and
                (was_current or session.closing))
            {
                destroy_now = true;
            }
            session.mutex.unlock(self.io);
        }

        _ = self.live_attachments.fetchSub(1, .acq_rel);

        if (stop_now) self.stopLocked(session);
        if (destroy_now) self.destroyLocked(session);
    }

    /// 定期回收：没有前端且空闲超过 pty_idle_minutes 的会话，以及已经退出的会话。
    pub fn sweep(self: *Manager) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const ts = self.now();
        self.sweepRetiring(ts);
        const idle_minutes = self.cfg.pty_idle_minutes;
        const idle_ns: i96 = @as(i96, @intCast(idle_minutes)) * 60 * @as(i96, std.time.ns_per_s);

        var i: usize = 0;
        while (i < self.sessions.items.len) {
            const s = self.sessions.items[i];
            // 不阻塞在可能卡住写 socket 的 session 上；下一轮再试。
            if (!s.mutex.tryLock()) {
                i += 1;
                continue;
            }
            const detached = s.attachment == null and s.attachments == 0;
            const expired = if (s.closing)
                true
            else if (s.closed)
                ts - s.closed_ns > closed_grace_ns
            else if (idle_minutes == 0)
                true
            else
                ts - s.last_activity_ns > idle_ns;
            s.mutex.unlock(self.io);

            if (detached and expired) {
                self.destroyLocked(s);
            } else {
                i += 1;
            }
        }
    }

    /// 退出兜底：只杀 shell（连同后台作业），不释放任何会话结构。
    /// 只应在连接线程可能还引用 manager 时使用。
    pub fn killChildren(self: *Manager) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.sessions.items) |s| {
            s.stopping.store(true, .release);
            process.killSessionProcesses(self.io, s.child);
            _ = linux.kill(-s.child, .KILL);
            _ = linux.kill(s.child, .KILL);
        }
    }

    /// 优雅退出：先叫醒所有前端连接，等它们 detach，再回收会话。
    /// 超时仍有连接没退出时宁可不释放内存，也不冒 use-after-free 的风险。
    pub fn shutdown(self: *Manager) void {
        self.mutex.lockUncancelable(self.io);
        for (self.sessions.items) |s| {
            s.mutex.lockUncancelable(self.io);
            if (s.attachment) |att| {
                att.alive.store(false, .release);
                att.stream.shutdown(self.io, .both) catch {};
            }
            s.mutex.unlock(self.io);
        }
        self.mutex.unlock(self.io);

        var waited: u32 = 0;
        while (self.live_attachments.load(.acquire) > 0 and waited < 200) : (waited += 1) {
            Io.sleep(self.io, Io.Duration.fromMilliseconds(10), .real) catch break;
        }

        if (self.live_attachments.load(.acquire) == 0) {
            self.killAll();
        } else {
            // 连接线程还没退干净：只杀 shell，不释放会话结构。
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            for (self.sessions.items) |s| _ = linux.kill(-s.child, .KILL);
        }
    }

    pub fn killAll(self: *Manager) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.sessions.items.len > 0) {
            const s = self.sessions.items[self.sessions.items.len - 1];
            self.destroyLocked(s);
        }
    }

    fn containsLocked(self: *Manager, needle: *Session) bool {
        for (self.sessions.items) |s| if (s == needle) return true;
        return false;
    }

    fn findLocked(self: *Manager, id: [16]u8) ?*Session {
        for (self.sessions.items) |s| {
            if (std.mem.eql(u8, &s.id, &id)) return s;
        }
        return null;
    }

    /// 优先淘汰已退出/最久没活动的空闲会话。
    fn evictOneLocked(self: *Manager) ?*Session {
        var victim: ?*Session = null;
        var victim_score: i96 = std.math.maxInt(i96);
        for (self.sessions.items) |s| {
            if (!s.mutex.tryLock()) continue;
            const free = s.attachment == null and s.attachments == 0;
            const score: i96 = if (s.closed or s.closing) 0 else s.last_activity_ns;
            s.mutex.unlock(self.io);
            if (free and score < victim_score) {
                victim_score = score;
                victim = s;
            }
        }
        return victim;
    }

    fn createLocked(self: *Manager, auth_session: [16]u8) !*Session {
        if (self.sessions.items.len >= self.cfg.max_sessions) {
            if (self.evictOneLocked()) |victim| {
                self.destroyLocked(victim);
            } else {
                return error.TooManySessions;
            }
        }

        const spawned = pty.spawn(self.io, self.gpa, .{
            .shell = self.cfg.shell,
            .environ = self.cfg.environ,
            .cols = 80,
            .rows = 24,
        }) catch return error.PtySpawnFailed;

        const s = self.gpa.create(Session) catch {
            process.killChild(spawned.child);
            _ = linux.close(spawned.master);
            return error.OutOfMemory;
        };
        const buf = self.gpa.alloc(u8, initial_ring_capacity) catch {
            self.gpa.destroy(s);
            process.killChild(spawned.child);
            _ = linux.close(spawned.master);
            return error.OutOfMemory;
        };

        var id: [16]u8 = undefined;
        self.io.random(&id);

        s.* = .{
            .io = self.io,
            .gpa = self.gpa,
            .id = id,
            .auth_session = auth_session,
            .master = spawned.master,
            .child = spawned.child,
            .buf = buf,
            .buf_max = ring_capacity,
            .last_activity_ns = self.now(),
        };

        self.sessions.append(self.gpa, s) catch |err| {
            self.gpa.free(buf);
            self.gpa.destroy(s);
            process.killChild(spawned.child);
            _ = linux.close(spawned.master);
            return err;
        };

        s.pump_thread = std.Thread.spawn(.{}, pump, .{s}) catch |err| {
            _ = self.sessions.pop();
            self.gpa.free(buf);
            self.gpa.destroy(s);
            process.killChild(spawned.child);
            _ = linux.close(spawned.master);
            return err;
        };

        const sid = std.fmt.bytesToHex(s.id[0..4].*, .lower);
        std.debug.print("会话创建 sid={s} pid={d}\n", .{ sid[0..], s.child });
        return s;
    }

    /// 先停 shell 和 pump，但不回收内存；旧 Attachment 还可能用着 Session/master。
    fn stopLocked(self: *Manager, s: *Session) void {
        // 后台作业会被 job control 拆到新的进程组，单杀 -pid 收不干净；
        // 先按 session id 扫一遍 /proc，再 HUP shell（pump 用 poll + stopping，
        // 不依赖 slave 先关闭，避免 join 永久卡住）。
        s.stopping.store(true, .release);
        process.killSessionProcesses(self.io, s.child);
        _ = linux.kill(-s.child, .HUP);
        _ = linux.kill(s.child, .HUP);
        if (s.pump_thread) |t| {
            t.join();
            s.pump_thread = null;
        }
    }

    fn destroyLocked(self: *Manager, s: *Session) void {
        const sid = std.fmt.bytesToHex(s.id[0..4].*, .lower);
        std.debug.print("会话回收 sid={s} pid={d}\n", .{ sid[0..], s.child });
        for (self.sessions.items, 0..) |item, i| {
            if (item == s) {
                _ = self.sessions.swapRemove(i);
                break;
            }
        }

        self.stopLocked(s);
        pty.reap(s.child);
        _ = linux.close(s.master);
        self.gpa.free(s.buf);
        self.gpa.destroy(s);
    }
};
