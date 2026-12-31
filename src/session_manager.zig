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
const builtin = @import("builtin");
const linux = std.os.linux;
const Io = std.Io;

const platform = @import("platform.zig");
const log = @import("log.zig");
const pty = @import("pty.zig");
const ssh_conn = @import("ssh/conn.zig");
const ssh_session = @import("ssh/session.zig");
const config = @import("config.zig");
const process = @import("term/process_cleanup.zig");
const ids = @import("term/protocol_ids.zig");
pub const parseSessionId = ids.parseSessionId;
pub const parseOffset = ids.parseOffset;
const auth = @import("auth.zig");

const Allocator = std.mem.Allocator;
const state = @import("session_state.zig");
pub const Attachment = state.Attachment;
pub const Session = state.Session;
const sendTakenOver = state.sendTakenOver;
const sendCwd = state.sendCwd;
const pump = state.pump;
pub const refreshCwd = state.refreshCwd;

/// 会话输出缓冲的上限；创建时只分配 initial_ring_capacity，按需翻倍。
const ring_capacity: usize = 512 * 1024;
const initial_ring_capacity: usize = 64 * 1024;
const closed_grace_ns: i96 = 60 * std.time.ns_per_s;
const pump_stack = 256 * 1024;

const Retired = struct {
    att: *Attachment,
    deadline_ns: i96,
};

pub const Size = struct { cols: u16, rows: u16 };

pub const Manager = struct {
    io: Io,
    gpa: Allocator,
    cfg: *const config.Config,
    /// 登录会话校验由 server 在启动时绑定；单元测试里的 Manager 不需要。
    auth_state: ?*auth.Auth = null,
    mutex: Io.Mutex = .init,
    sessions: std.ArrayList(*Session) = .empty,
    session_map: std.AutoHashMap([16]u8, *Session),
    /// 被接管、但还没 detach 的旧前端。写线程如果卡住，由 sweep 在 2 秒后
    /// 直接 shutdown，避免旧连接永久占着 socket，也保证 attach 不必等它。
    retire_mutex: Io.Mutex = .init,
    retiring: std.ArrayList(Retired) = .empty,
    /// 已完成 WebSocket 握手、但还没 attach 的前端（等密码、SSH 握手/确认）。
    /// 它们同样属于一个登录会话，注销/过期时由 revokeSessions 立即关闭。
    pending: std.ArrayList(*Attachment) = .empty,
    /// 当前还挂着的 WebSocket 前端数量；退出时用来判断是否可以安全释放会话。
    live_attachments: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    pub fn init(io: Io, gpa: Allocator, cfg: *const config.Config) Manager {
        var m = Manager{ .io = io, .gpa = gpa, .cfg = cfg, .session_map = undefined };
        m.session_map = .init(gpa);
        return m;
    }

    /// 只释放列表本身；会话应当在 shutdown() 里清理干净。
    pub fn deinit(self: *Manager) void {
        self.retiring.deinit(self.gpa);
        self.pending.deinit(self.gpa);
        self.sessions.deinit(self.gpa);
        self.session_map.deinit();
    }

    /// 把尚未 attach 的 WebSocket 纳入登录会话管理；失败说明会话已失效。
    pub fn registerPending(self: *Manager, att: *Attachment) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.auth_state) |a| {
            if (!a.sessionValid(&att.auth_session)) return error.Unauthorized;
        }
        try self.pending.append(self.gpa, att);
    }

    pub fn unregisterPending(self: *Manager, att: *Attachment) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var i: usize = 0;
        while (i < self.pending.items.len) : (i += 1) {
            if (self.pending.items[i] == att) {
                _ = self.pending.swapRemove(i);
                return;
            }
        }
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
        var victims: std.ArrayList(*Session) = .empty;
        defer victims.deinit(self.gpa);

        self.mutex.lockUncancelable(self.io);
        var i: usize = 0;
        while (i < self.sessions.items.len) {
            const s = self.sessions.items[i];
            s.mutex.lockUncancelable(self.io);

            const revoke = if (owner) |id|
                std.mem.eql(u8, &s.auth_session, &id)
            else
                !(auth_state orelse unreachable).sessionValid(&s.auth_session);

            if (!revoke) {
                s.mutex.unlock(self.io);
                i += 1;
                continue;
            }

            if (s.attachment) |att| self.shutAttachment(att);
            s.lifecycle = .closing;
            // 持有一个临时引用，保证 stop/join 期间结构体不会被别的线程回收。
            self.retain(s);
            const removed = self.removeLocked(s);
            s.mutex.unlock(self.io);

            if (removed) {
                self.release(s);
            } else {
                i += 1;
            }
            victims.append(self.gpa, s) catch {
                // 控制结构 OOM 时退回同步停止；临时引用仍然有效。
                self.stopSession(s, true);
                self.release(s);
            };
        }
        for (self.pending.items) |att| {
            const revoke = if (owner) |id|
                std.mem.eql(u8, &att.auth_session, &id)
            else
                !(auth_state orelse unreachable).sessionValid(&att.auth_session);
            if (revoke) self.shutAttachment(att);
        }
        self.mutex.unlock(self.io);

        // 所有待停止会话只扫一遍 /proc；真正的 join 也在 manager 锁外完成。
        self.stopBatch(victims.items);
        for (victims.items) |s| self.release(s);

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

    pub const AttachMode = enum { local, remote };

    /// 找到已有会话就 attach；本地模式找不到时创建本地 shell。
    /// 远程模式找不到时直接报错，绝不退回本地 shell。
    /// size 是新会话（ConPTY）的初始终端尺寸，由前端在建立连接时带上；
    /// Windows 在 conhost 启动前立即 ResizePseudoConsole 会被吞掉，初始尺寸
    /// 必须直接交给 CreatePseudoConsole。
    pub fn attach(
        self: *Manager,
        att: *Attachment,
        session_id: ?[16]u8,
        offset: u64,
        mode: AttachMode,
        size: ?Size,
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
                    const reusable = owned and found.lifecycle == .active;
                    const busy = found.attachment != null or found.refs.load(.acquire) > 1;
                    found.mutex.unlock(self.io);
                    if (reusable) break :blk found;
                    // 只回收自己会话组里已经空闲的旧壳；不能销毁别的登录会话。
                    if (owned and !busy) self.destroyLocked(found);
                }
            }
            if (mode == .remote) return error.RemoteSessionExpired;
            break :blk try self.createLocked(att.auth_session, size);
        };

        try self.attachSessionLocked(att, session, offset);
    }

    fn destroyConn(conn: *ssh_conn.Conn) void {
        const alloc = conn.alloc;
        conn.deinit();
        alloc.destroy(conn);
    }

    /// 接管一条已经完成认证、打开 PTY 通道的 SSH 连接。
    /// 成功或失败都会接管 conn 的所有权：失败时由这里销毁，调用方不要重复释放。
    pub fn attachRemote(
        self: *Manager,
        att: *Attachment,
        conn: *ssh_conn.Conn,
        offset: u64,
    ) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        // SSH 建连/认证/用户确认可能耗时；期间登录会话可能已注销或过期。
        // 和本地 attach 一样，拿到 manager 锁后再确认一次。
        if (self.auth_state) |a| {
            if (!a.sessionValid(&att.auth_session)) {
                destroyConn(conn);
                return error.Unauthorized;
            }
        }

        const session = self.createRemoteLocked(att.auth_session, conn) catch |err| {
            destroyConn(conn);
            return err;
        };
        errdefer self.destroyLocked(session);
        try self.attachSessionLocked(att, session, offset);
    }

    fn attachSessionLocked(self: *Manager, att: *Attachment, session: *Session, offset: u64) !void {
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
        self.retain(session);
        session.last_activity_ns = self.now();
        _ = self.live_attachments.fetchAdd(1, .acq_rel);
        errdefer {
            att.session = null;
            self.release(session);
            _ = self.live_attachments.fetchSub(1, .acq_rel);
        }

        var win_buf: [64]u8 = undefined;
        const win_flag: []const u8 = if (builtin.os.tag == .windows and session.remote == null)
            std.fmt.bufPrint(&win_buf, ",\"windows\":true,\"windowsBuild\":{d}", .{platform.win.windowsBuildNumber()}) catch ",\"windows\":true"
        else
            "";
        var hello_buf: [192]u8 = undefined;
        const hello = std.fmt.bufPrint(
            &hello_buf,
            "{{\"t\":\"ready\",\"session\":\"{s}\",\"offset\":{d}{s}}}",
            .{ std.fmt.bytesToHex(session.id, .lower), from, win_flag },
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
        if (session.lifecycle == .closed) {
            // ssh 可能在 attach 之前就结束；回放完输出后补上退出帧。
            att.sendText("{\"t\":\"exit\"}") catch {};
            att.sendRaw("", .connection_close) catch {};
        }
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
        session.mutex.unlock(self.io);

        _ = self.live_attachments.fetchSub(1, .acq_rel);
        self.release(session);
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

        var release_list = false;
        var owned = false;
        self.mutex.lockUncancelable(self.io);
        if (self.containsLocked(session)) {
            session.mutex.lockUncancelable(self.io);
            if (session.attachment == att) {
                session.attachment = null;
                session.lifecycle = .closing;
                owned = true;
            }
            session.mutex.unlock(self.io);
            if (owned) release_list = self.removeLocked(session);
        }
        self.mutex.unlock(self.io);
        _ = self.live_attachments.fetchSub(1, .acq_rel);

        // 只有当前前端仍拥有这个会话时才停止 shell；若期间已被新前端接管，
        // 旧连接发来的 close 不能结束新前端的会话，只需释放自己的引用。
        if (owned) {
            self.stopSession(session, true);
            if (release_list) self.release(session);
        }
        self.release(session);
    }

    /// 定期回收：没有前端且空闲超过 pty_idle_minutes 的会话，以及已经退出的会话。
    pub fn sweep(self: *Manager) void {
        var victims: std.ArrayList(*Session) = .empty;
        defer victims.deinit(self.gpa);

        self.mutex.lockUncancelable(self.io);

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
            // 只有列表这一个引用时才安全回收；还有 Attachment/stop 持有时下一轮再说。
            const detached = s.attachment == null and s.refs.load(.acquire) == 1;
            const expired = switch (s.lifecycle) {
                .closing => true,
                .closed => ts - s.closed_ns > closed_grace_ns,
                .active => idle_minutes == 0 or ts - s.last_activity_ns > idle_ns,
            };
            s.mutex.unlock(self.io);

            if (detached and expired) {
                self.retain(s);
                _ = self.removeLocked(s);
                self.release(s);
                victims.append(self.gpa, s) catch {
                    self.stopSession(s, true);
                    self.release(s);
                };
            } else {
                i += 1;
            }
        }
        self.mutex.unlock(self.io);

        self.stopBatch(victims.items);
        for (victims.items) |s| self.release(s);
    }

    /// Windows 快速退出：拿不到 manager 锁就直接放弃（进程退出后 Job Object
    /// 会回收本地进程树），不阻塞 Ctrl+C 退出路径。
    pub fn killChildrenForExit(self: *Manager) void {
        if (!self.mutex.tryLock()) return;
        defer self.mutex.unlock(self.io);
        for (self.sessions.items) |s| {
            s.stopping.store(true, .release);
            if (s.remote) |r| {
                r.stop(r.ctx);
            } else if (s.tryMasterSnapshot()) |master| {
                pty.terminateHandle(master, s.child);
            }
        }
    }

    /// 退出兜底：只杀 shell（连同后台作业），不释放任何会话结构。
    /// 只应在连接线程可能还引用 manager 时使用。
    pub fn killChildren(self: *Manager) void {
        var pids: std.ArrayList(pty.ProcessId) = .empty;
        defer pids.deinit(self.gpa);

        self.mutex.lockUncancelable(self.io);
        for (self.sessions.items) |s| {
            s.stopping.store(true, .release);
            if (s.remote) |r| {
                r.stop(r.ctx);
            } else {
                pids.append(self.gpa, s.child) catch {};
            }
        }
        self.mutex.unlock(self.io);

        process.killSessions(self.io, pids.items);

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.sessions.items) |s| {
            if (s.remote) |r| {
                r.stop(r.ctx);
                continue;
            }
            if (builtin.os.tag == .windows) {
                pty.terminateHandle(s.masterSnapshot(), s.child);
            } else {
                _ = linux.kill(-s.child, .KILL);
                _ = linux.kill(s.child, .KILL);
            }
        }
    }

    /// 优雅退出：先叫醒所有前端连接，等它们 detach，再回收会话。
    /// 超时仍有连接没退出时宁可不释放内存，也不冒 use-after-free 的风险。
    pub fn shutdown(self: *Manager) void {
        self.mutex.lockUncancelable(self.io);
        for (self.pending.items) |att| self.shutAttachment(att);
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
            for (self.sessions.items) |s| {
                if (s.remote) |r| {
                    r.stop(r.ctx);
                    continue;
                }
                if (builtin.os.tag == .windows) {
                    pty.terminateHandle(s.masterSnapshot(), s.child);
                } else {
                    _ = linux.kill(-s.child, .KILL);
                }
            }
        }
    }

    pub fn killAll(self: *Manager) void {
        var victims: std.ArrayList(*Session) = .empty;
        defer victims.deinit(self.gpa);

        self.mutex.lockUncancelable(self.io);
        while (self.sessions.items.len > 0) {
            const s = self.sessions.pop() orelse break;
            self.retain(s);
            self.release(s); // drop the list ref; the temporary ref keeps it alive
            victims.append(self.gpa, s) catch {
                // 控制结构 OOM 时退回同步销毁；这是退出路径，宁可慢也要收干净。
                self.stopSession(s, true);
                self.release(s);
            };
        }
        self.mutex.unlock(self.io);

        self.stopBatch(victims.items);
        for (victims.items) |s| self.release(s);
    }

    fn containsLocked(self: *Manager, needle: *Session) bool {
        for (self.sessions.items) |s| if (s == needle) return true;
        return false;
    }

    /// 取一个会话并持有引用，供跨线程的文件操作使用。只能访问同一个登录
    /// 会话创建的资源，避免另一个已登录会话拿着日志里的 session id 操作它。
    pub fn acquireSession(self: *Manager, id: [16]u8, owner: [16]u8) ?*Session {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const s = self.findLocked(id) orelse return null;
        s.mutex.lockUncancelable(self.io);
        defer s.mutex.unlock(self.io);
        if (s.lifecycle != .active) return null;
        if (s.remote == null) return null;
        if (!std.mem.eql(u8, &s.auth_session, &owner)) return null;
        self.retain(s);
        return s;
    }

    pub fn releaseSession(self: *Manager, s: *Session) void {
        self.release(s);
    }

    fn findLocked(self: *Manager, id: [16]u8) ?*Session {
        return self.session_map.get(id);
    }

    /// 优先淘汰同一登录会话下已退出/最久没活动的空闲终端。
    fn evictOneLocked(self: *Manager, auth_session: [16]u8) ?*Session {
        var victim: ?*Session = null;
        var victim_score: i96 = std.math.maxInt(i96);
        for (self.sessions.items) |s| {
            if (!std.mem.eql(u8, &s.auth_session, &auth_session)) continue;
            if (!s.mutex.tryLock()) continue;
            const free = s.attachment == null and s.refs.load(.acquire) == 1;
            const score: i96 = if (s.lifecycle != .active) 0 else s.last_activity_ns;
            s.mutex.unlock(self.io);
            if (free and score < victim_score) {
                victim_score = score;
                victim = s;
            }
        }
        return victim;
    }

    /// 创建失败时按同一顺序回收：唤醒事件、缓冲区、会话、子进程、PTY。
    fn abandonSpawn(self: *Manager, spawned: pty.Pty, s: ?*Session, buf: ?[]u8, wake: platform.Waker, reader: platform.PipeReader) void {
        var w = wake;
        w.close();
        var r = reader;
        r.close(self.io);
        if (buf) |b| self.gpa.free(b);
        if (s) |session| self.gpa.destroy(session);
        pty.terminateHandle(spawned.master, spawned.child);
        pty.releaseHandle(spawned.master, spawned.child);
    }

    fn createLocked(self: *Manager, auth_session: [16]u8, size: ?Size) !*Session {
        const cap = self.cfg.max_terminals;
        if (cap != 0 and self.sessions.items.len >= cap) {
            if (self.evictOneLocked(auth_session)) |victim| {
                self.destroyLocked(victim);
            } else {
                return error.TooManySessions;
            }
        }

        const spawned = pty.spawn(self.io, self.gpa, .{
            .shell = self.cfg.shell,
            .environ = self.cfg.environ,
            .cols = if (size) |s| s.cols else 80,
            .rows = if (size) |s| s.rows else 24,
        }) catch return error.PtySpawnFailed;

        // 唤醒事件只用来叫醒等待；失败时退回 500ms 超时，不影响会话可用性。
        const wake = platform.Waker.init(self.io) catch platform.Waker{};

        const s = self.gpa.create(Session) catch {
            self.abandonSpawn(spawned, null, null, wake, .{});
            return error.OutOfMemory;
        };
        const buf = self.gpa.alloc(u8, initial_ring_capacity) catch {
            self.abandonSpawn(spawned, s, null, wake, .{});
            return error.OutOfMemory;
        };
        var reader: platform.PipeReader = .{};
        if (builtin.os.tag == .windows) {
            reader = platform.PipeReader.init(self.io, self.gpa, spawned.master.read) catch |err| {
                self.abandonSpawn(spawned, s, buf, wake, .{});
                return err;
            };
        }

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
            .wake = wake,
            .reader = reader,
        };

        self.sessions.append(self.gpa, s) catch |err| {
            self.abandonSpawn(spawned, s, buf, wake, reader);
            return err;
        };
        self.session_map.put(s.id, s) catch |err| {
            _ = self.sessions.pop();
            self.abandonSpawn(spawned, s, buf, wake, reader);
            return err;
        };

        s.pump_thread = std.Thread.spawn(.{ .stack_size = pump_stack }, pump, .{s}) catch |err| {
            _ = self.session_map.remove(s.id);
            _ = self.sessions.pop();
            self.abandonSpawn(spawned, s, buf, wake, reader);
            return err;
        };

        const sid = std.fmt.bytesToHex(s.id[0..4].*, .lower);
        log.info("session", "created session={s} pid={d}", .{ sid[0..], s.child });
        return s;
    }

    fn createRemoteLocked(self: *Manager, auth_session: [16]u8, conn: *ssh_conn.Conn) !*Session {
        const cap = self.cfg.max_terminals;
        if (cap != 0 and self.sessions.items.len >= cap) {
            if (self.evictOneLocked(auth_session)) |victim| {
                self.destroyLocked(victim);
            } else {
                return error.TooManySessions;
            }
        }

        const master = conn.start() catch return error.PtySpawnFailed;

        var wake = platform.Waker.init(self.io) catch platform.Waker{};

        const s = self.gpa.create(Session) catch {
            pty.closeHandle(master);
            wake.close();
            return error.OutOfMemory;
        };
        const buf = self.gpa.alloc(u8, initial_ring_capacity) catch {
            self.gpa.destroy(s);
            pty.closeHandle(master);
            wake.close();
            return error.OutOfMemory;
        };
        var reader: platform.PipeReader = .{};
        if (builtin.os.tag == .windows) {
            reader = platform.PipeReader.init(self.io, self.gpa, master.read) catch |err| {
                self.gpa.free(buf);
                self.gpa.destroy(s);
                pty.closeHandle(master);
                wake.close();
                return err;
            };
        }

        var id: [16]u8 = undefined;
        self.io.random(&id);

        s.* = .{
            .io = self.io,
            .gpa = self.gpa,
            .id = id,
            .auth_session = auth_session,
            .master = master,
            .child = -1,
            .remote = ssh_session.remote(conn),
            .buf = buf,
            .buf_max = ring_capacity,
            .last_activity_ns = self.now(),
            .wake = wake,
            .reader = reader,
        };

        self.sessions.append(self.gpa, s) catch |err| {
            reader.close(self.io);
            self.gpa.free(buf);
            self.gpa.destroy(s);
            pty.closeHandle(master);
            wake.close();
            return err;
        };
        self.session_map.put(s.id, s) catch |err| {
            _ = self.sessions.pop();
            reader.close(self.io);
            self.gpa.free(buf);
            self.gpa.destroy(s);
            pty.closeHandle(master);
            wake.close();
            return err;
        };

        s.pump_thread = std.Thread.spawn(.{ .stack_size = pump_stack }, pump, .{s}) catch |err| {
            _ = self.session_map.remove(s.id);
            _ = self.sessions.pop();
            reader.close(self.io);
            self.gpa.free(buf);
            self.gpa.destroy(s);
            pty.closeHandle(master);
            wake.close();
            return err;
        };
        s.remote_thread = std.Thread.spawn(.{ .stack_size = pump_stack }, ssh_conn.Conn.loop, .{conn}) catch |err| {
            _ = self.session_map.remove(s.id);
            _ = self.sessions.pop();
            s.remote.?.stop(s.remote.?.ctx);
            // SSH owner 线程没能启动时，pump 没人会关闭它的管道另一端；
            // 必须自己置 stopping 并唤醒，否则 join pump 会永久卡住。
            s.stopping.store(true, .release);
            s.wake.wake();
            s.pump_thread.?.join();
            reader.close(self.io);
            self.gpa.free(buf);
            self.gpa.destroy(s);
            pty.closeHandle(master);
            wake.close();
            return err;
        };

        const sid = std.fmt.bytesToHex(s.id[0..4].*, .lower);
        log.info("session", "created session={s} remote=true", .{sid[0..]});
        return s;
    }

    fn removeLocked(self: *Manager, needle: *Session) bool {
        for (self.sessions.items, 0..) |s, i| {
            if (s == needle) {
                _ = self.sessions.swapRemove(i);
                _ = self.session_map.remove(s.id);
                return true;
            }
        }
        return false;
    }

    /// 停 shell 和 pump，但不回收内存；可以在 manager 锁外执行。
    /// scan=false 表示调用方已经批量扫过 /proc。
    fn stopSession(self: *Manager, s: *Session, scan: bool) void {
        s.stop_mutex.lockUncancelable(self.io);
        defer s.stop_mutex.unlock(self.io);

        if (!s.stopping.load(.acquire)) {
            // 先置 stopping 再 wake：否则 pump 可能在 wake 后、store 前醒来，
            // 把正在销毁的会话当成正常退出并尝试发送 exit 帧。
            s.stopping.store(true, .release);
            if (s.remote) |r| {
                // 关闭 SSH 通道；owner 线程收起本地管道，pump 读到 EOF。
                r.stop(r.ctx);
            } else if (builtin.os.tag == .windows) {
                pty.terminateHandle(s.masterSnapshot(), s.child);
            } else {
                // 后台作业会被 job control 拆到新的进程组，单杀 -pid 收不干净；
                // 先按 session id 扫一遍 /proc，再 HUP shell。
                if (scan) process.killSessionProcesses(self.io, s.child);
                _ = linux.kill(-s.child, .HUP);
                _ = linux.kill(s.child, .HUP);
            }
            s.wake.wake();
        }
        if (s.pump_thread) |t| {
            t.join();
            s.pump_thread = null;
        }
        if (s.remote_thread) |t| {
            t.join();
            s.remote_thread = null;
        }
    }

    /// 一批会话只扫一次 /proc，然后逐个 HUP + join。
    fn stopBatch(self: *Manager, sessions: []const *Session) void {
        if (sessions.len == 0) return;

        var pids: std.ArrayList(pty.ProcessId) = .empty;
        defer pids.deinit(self.gpa);

        var scan_all = true;
        for (sessions) |s| {
            if (s.stopping.load(.acquire)) continue;
            if (s.remote != null) continue;
            pids.append(self.gpa, s.child) catch {
                scan_all = false;
                break;
            };
        }
        if (scan_all) {
            process.killSessions(self.io, pids.items);
            for (sessions) |s| self.stopSession(s, false);
        } else {
            // 控制结构 OOM 时退回每会话扫描，宁可慢也不能漏杀。
            for (sessions) |s| self.stopSession(s, true);
        }
    }

    fn retain(_: *Manager, s: *Session) void {
        _ = s.refs.fetchAdd(1, .acq_rel);
    }

    /// 释放一个生命周期引用；最后一个引用负责真正回收。
    fn release(self: *Manager, s: *Session) void {
        if (s.refs.fetchSub(1, .acq_rel) != 1) return;
        self.destroySession(s);
    }

    fn destroySession(self: *Manager, s: *Session) void {
        const sid = std.fmt.bytesToHex(s.id[0..4].*, .lower);
        log.info("session", "reaped session={s} pid={d}", .{ sid[0..], s.child });
        self.stopSession(s, true);
        s.reader.close(self.io);
        if (s.remote) |r| {
            r.destroy(r.ctx);
            s.remote = null;
            pty.closeHandle(s.master);
        } else {
            pty.releaseHandle(s.master, s.child);
        }
        s.wake.close();
        if (s.cwd_read_buf.len > 0) self.gpa.free(s.cwd_read_buf);
        self.gpa.free(s.buf);
        self.gpa.destroy(s);
    }

    /// createLocked 的淘汰路径仍持有 manager 锁；只在这里保留同步销毁。
    fn destroyLocked(self: *Manager, s: *Session) void {
        _ = self.removeLocked(s);
        self.release(s);
    }
};
