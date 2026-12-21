const std = @import("std");
const builtin = @import("builtin");
const net = std.Io.net;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const windows = std.os.windows;

/// HTTP 阶段等待请求头的空闲上限（秒）。
///
/// 不能用 SO_RCVTIMEO 做超时：std.Io.Threaded 的 netRead 把 EAGAIN 当成
/// “programmer bug” 直接 panic。这里维护一张“正在等请求头”的连接表，
/// 由维护线程主动 shutdown 超时连接；请求开始处理后立刻移出表，
/// 避免误杀慢速的大文件传输。
const idle_seconds: i96 = 30;
var active_connections = std.atomic.Value(u32).init(0);

pub fn active() u32 {
    return active_connections.load(.acquire);
}

/// 占用一个连接名额；max = 0 表示不限制，正数才执行显式上限。
pub fn acquire(max: usize) bool {
    const prev = active_connections.fetchAdd(1, .acq_rel);
    if (max != 0 and prev >= max) {
        _ = active_connections.fetchSub(1, .acq_rel);
        return false;
    }
    return true;
}

pub fn release() void {
    _ = active_connections.fetchSub(1, .acq_rel);
}

var conn_mutex: Io.Mutex = .init;

/// 每条连接在自己的线程栈上持有一个 Token，注册到全局表里供维护线程扫描。
/// 热路径（等请求头、设置超时）只更新本线程的原子字段，不再每次请求抢全局锁；
/// 注销和扫描共用 conn_mutex，保证 Token 出表后维护线程不会再访问它。
pub const Token = struct {
    stream: ?*const net.Stream = null,
    waiting_head: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// 单调时钟（纳秒）。只用来比较超时，不需要 i96 精度。
    last_ns: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// 0 = 无截止时间；非 0 时到点就 shutdown，用于未登录登录请求的慢 body。
    deadline_ns: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
};

/// 用 socket handle 直接索引连接表，连接数由部署层控制，应用不预先分配固定槽位。
var conn_gpa: Allocator = undefined;
var conn_slots: std.AutoHashMapUnmanaged(net.Socket.Handle, *Token) = .empty;

pub fn init(gpa: Allocator) !void {
    conn_gpa = gpa;
    conn_slots = .empty;
    try conn_slots.ensureTotalCapacity(gpa, 64);
}

pub fn deinit(gpa: Allocator) void {
    conn_slots.deinit(gpa);
    conn_slots = .empty;
}

pub fn monotonicNs(io: Io) i96 {
    return Io.Clock.awake.now(io).nanoseconds;
}

fn monotonicU64(io: Io) u64 {
    const ns = monotonicNs(io);
    if (ns <= 0) return 0;
    return std.math.cast(u64, ns) orelse std.math.maxInt(u64);
}

/// 登记一条已接受的连接。失败时调用方应关闭连接。
pub fn register(io: Io, stream: *const net.Stream, token: *Token) !void {
    token.* = .{ .stream = stream, .last_ns = .init(monotonicU64(io)) };
    conn_mutex.lockUncancelable(io);
    conn_slots.put(conn_gpa, stream.socket.handle, token) catch |err| {
        conn_mutex.unlock(io);
        return err;
    };
    conn_mutex.unlock(io);
}

/// 标记连接正在等请求头。
pub fn armIdle(io: Io, token: *Token) void {
    token.last_ns.store(monotonicU64(io), .release);
    token.waiting_head.store(true, .release);
}

/// 请求头已经收到：处理请求期间不再参与空闲清理。
pub fn disarmIdle(token: *Token) void {
    token.waiting_head.store(false, .release);
}

/// 给一个连接设置整体截止时间（秒）；用于登录这种小 body 的请求。
pub fn connSetDeadline(io: Io, token: *Token, seconds: i96) void {
    if (seconds == 0) {
        token.deadline_ns.store(0, .release);
        return;
    }
    const delta: u64 = std.math.cast(u64, seconds) orelse std.math.maxInt(u64);
    const now = monotonicU64(io);
    const add = delta *| @as(u64, std.time.ns_per_s);
    token.deadline_ns.store(now +| add, .release);
}

pub fn connClearDeadline(token: *Token) void {
    token.deadline_ns.store(0, .release);
}

pub fn unregister(io: Io, token: *Token) void {
    conn_mutex.lockUncancelable(io);
    defer conn_mutex.unlock(io);
    const stream = token.stream orelse return;
    _ = conn_slots.remove(stream.socket.handle);
    token.stream = null;
}

pub fn sweepIdleConnections(io: Io) void {
    conn_mutex.lockUncancelable(io);
    defer conn_mutex.unlock(io);
    const ts = monotonicU64(io);
    const idle_limit: u64 = @intCast(idle_seconds * std.time.ns_per_s);
    var it = conn_slots.iterator();
    while (it.next()) |entry| {
        const token = entry.value_ptr.*;
        const last = token.last_ns.load(.acquire);
        const idle = token.waiting_head.load(.acquire) and ts > last and ts - last > idle_limit;
        const deadline = token.deadline_ns.load(.acquire);
        if (idle or (deadline != 0 and ts > deadline)) {
            if (token.stream) |stream| stream.shutdown(io, .both) catch {}; // 唤醒阻塞在 receiveHead 或慢速读写的线程
        }
    }
}

/// 让内核自己发现死连接：空闲 60 秒后每 15 秒探测一次，4 次失败后断开。
/// 客户端掉电/掉 Wi-Fi/手机锁屏不会发 FIN，没有它服务端会永远挂着一个僵尸前端。
/// 同时关掉 Nagle，终端按键不用等 40ms。
fn afdSetOption(handle: net.Socket.Handle, level: i32, optname: u32, optval: *const anyopaque, optlen: usize) void {
    const win = @import("../platform/win.zig");
    const ev = win.CreateEventW(null, .TRUE, .FALSE, null) orelse return;
    defer win.CloseHandle(ev);
    var info = windows.AFD.SOCKOPT_INFO{
        .mode = .set,
        .level = level,
        .optname = optname,
        .optval = optval,
        .optlen = optlen,
    };
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    const status = windows.ntdll.NtDeviceIoControlFile(
        handle,
        ev,
        null,
        null,
        &iosb,
        windows.IOCTL.AFD.SOCKOPT,
        &info,
        @sizeOf(windows.AFD.SOCKOPT_INFO),
        null,
        0,
    );
    if (status == .PENDING) _ = win.WaitForSingleObject(ev, win.INFINITE);
}

fn tuneSocketWindows(handle: net.Socket.Handle) void {
    const ws2 = windows.ws2_32;
    var one: c_int = 1;
    afdSetOption(handle, ws2.SOL.SOCKET, ws2.SO.KEEPALIVE, &one, @sizeOf(c_int));
    var idle: c_int = 60;
    afdSetOption(handle, ws2.IPPROTO.TCP, ws2.TCP.KEEPALIVE, &idle, @sizeOf(c_int));
    var interval: c_int = 15;
    afdSetOption(handle, ws2.IPPROTO.TCP, ws2.TCP.KEEPINTVL, &interval, @sizeOf(c_int));
    var count: c_int = 4;
    afdSetOption(handle, ws2.IPPROTO.TCP, ws2.TCP.KEEPCNT, &count, @sizeOf(c_int));
    var nodelay: c_int = 1;
    afdSetOption(handle, ws2.IPPROTO.TCP, ws2.TCP.NODELAY, &nodelay, @sizeOf(c_int));
}

pub fn tuneSocket(stream: *const net.Stream) void {
    if (builtin.os.tag == .windows) {
        tuneSocketWindows(stream.socket.handle);
        return;
    }
    const fd = stream.socket.handle;
    var one: c_int = 1;
    std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.KEEPALIVE, std.mem.asBytes(&one)) catch {};
    var idle: c_int = 60;
    std.posix.setsockopt(fd, std.posix.IPPROTO.TCP, std.os.linux.TCP.KEEPIDLE, std.mem.asBytes(&idle)) catch {};
    var interval: c_int = 15;
    std.posix.setsockopt(fd, std.posix.IPPROTO.TCP, std.os.linux.TCP.KEEPINTVL, std.mem.asBytes(&interval)) catch {};
    var count: c_int = 4;
    std.posix.setsockopt(fd, std.posix.IPPROTO.TCP, std.os.linux.TCP.KEEPCNT, std.mem.asBytes(&count)) catch {};
    var nodelay: c_int = 1;
    std.posix.setsockopt(fd, std.posix.IPPROTO.TCP, std.os.linux.TCP.NODELAY, std.mem.asBytes(&nodelay)) catch {};
}

/// 退出时唤醒所有已接受连接（包括正在传文件的），让连接线程尽快返回。
pub fn shutdownAllConnections(io: Io) void {
    conn_mutex.lockUncancelable(io);
    defer conn_mutex.unlock(io);
    var it = conn_slots.valueIterator();
    while (it.next()) |token_ptr| {
        const token = token_ptr.*;
        if (token.stream) |stream| stream.shutdown(io, .both) catch {};
    }
}

test "zero max means unlimited" {
    try std.testing.expect(acquire(0));
    try std.testing.expect(acquire(0));
    try std.testing.expectEqual(@as(u32, 2), active());
    release();
    release();
    try std.testing.expectEqual(@as(u32, 0), active());
}

test "positive max still rejects excess connections" {
    try std.testing.expect(acquire(1));
    try std.testing.expect(!acquire(1));
    try std.testing.expectEqual(@as(u32, 1), active());
    release();
    try std.testing.expectEqual(@as(u32, 0), active());
}
