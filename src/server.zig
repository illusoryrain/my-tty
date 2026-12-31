//! 监听、accept 循环、维护线程与退出流程。
//!
//! 只用 std.http.Server；一条连接一个线程，静态资源全部来自内存。
//! 单条连接的处理在 `http/connection.zig`，路由在 `http/router.zig`。
//! 这里没有任何 TLS 代码。

const std = @import("std");
const builtin = @import("builtin");
const net = std.Io.net;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const platform = @import("platform.zig");
const win = platform.win;
const linux = std.os.linux;
const posix = std.posix;

const assets = @import("embedded_assets.zig");
const auth = @import("auth.zig");
const config = @import("config.zig");
const log = @import("log.zig");
const session = @import("session_manager.zig");
const conn = @import("http/connection_pool.zig");
const connection = @import("http/connection.zig");

/// HTTP 请求处理时会用到归档/下载/上传的栈缓冲；1 MiB 足够覆盖这些路径，
/// 同时避免默认 16 MiB × N 连接把虚拟地址空间撑爆。
const connection_stack = 1024 * 1024;
const maint_stack = 128 * 1024;

var shutting_down = std.atomic.Value(bool).init(false);
var console_ctrl_count = std.atomic.Value(u32).init(0);
var listen_handle = if (builtin.os.tag == .windows)
    std.atomic.Value(usize).init(0)
else
    std.atomic.Value(posix.fd_t).init(-1);
var win_shutdown_event = std.atomic.Value(usize).init(0);

fn onSignal(_: posix.SIG) callconv(.c) void {
    shutting_down.store(true, .release);
    if (builtin.os.tag != .windows) {
        const fd = listen_handle.load(.acquire);
        if (fd >= 0) _ = linux.shutdown(fd, 2); // SHUT_RDWR
    }
}

fn onConsoleCtrl(ctrl_type: win.DWORD) callconv(.winapi) win.BOOL {
    const ctrl_c: win.DWORD = 0;
    const ctrl_break: win.DWORD = 1;
    const ctrl_close: win.DWORD = 2;
    const ctrl_logoff: win.DWORD = 5;
    const ctrl_shutdown: win.DWORD = 6;
    switch (ctrl_type) {
        ctrl_c, ctrl_break, ctrl_close, ctrl_logoff, ctrl_shutdown => {},
        else => return win.BOOL.FALSE,
    }
    if (ctrl_type == ctrl_c or ctrl_type == ctrl_break) {
        // 第一次 Ctrl+C 走正常退出；再按一次直接强制结束，防止清理路径
        // 被卡住的子进程/连接拖住。
        const n = console_ctrl_count.fetchAdd(1, .acq_rel) +% 1;
        if (n >= 2) {
            log.warn("server", "repeated console interrupt; exiting immediately", .{});
            std.process.exit(130);
        }
    }
    shutting_down.store(true, .release);
    const raw = win_shutdown_event.load(.acquire);
    if (raw != 0) _ = win.SetEvent(@ptrFromInt(raw));
    return win.BOOL.TRUE;
}

fn installSignalHandlers() void {
    if (builtin.os.tag == .windows) {
        // 父进程可能继承了“忽略 Ctrl+C”的标志，先恢复默认处理再安装自己的。
        _ = win.SetConsoleCtrlHandler(null, win.BOOL.FALSE);
        _ = win.SetConsoleCtrlHandler(onConsoleCtrl, win.BOOL.TRUE);
        return;
    }
    const act: posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(.TERM, &act, null);
    posix.sigaction(.INT, &act, null);
}

/// Zig 的 `reuse_address` 在 Linux 上同时设置 SO_REUSEADDR 和 SO_REUSEPORT。
/// SO_REUSEPORT 允许两个 my-tty 绑定同一个端口，内核会把新连接分给任意一个；
/// 登录会话只存在各自进程的内存里，刷新页面落到另一个进程时就会表现为“登录
/// 自己掉了”。这里只开 SO_REUSEADDR：重启可以复用端口，第二个实例 bind 失败。
fn listenReuseAddr(addr: net.IpAddress) !net.Server {
    const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, linux.IPPROTO.TCP);
    if (posix.errno(rc) != .SUCCESS) return error.SocketFailed;
    const fd: posix.fd_t = @intCast(rc);
    errdefer _ = linux.close(fd);

    const on = std.mem.toBytes(@as(c_int, 1));
    if (posix.errno(linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, &on, on.len)) != .SUCCESS)
        return error.SocketFailed;

    var sa = std.mem.zeroes(linux.sockaddr.in);
    sa.family = linux.AF.INET;
    sa.port = std.mem.nativeToBig(u16, addr.ip4.port);
    sa.addr = @bitCast(addr.ip4.bytes);
    switch (posix.errno(linux.bind(fd, @ptrCast(&sa), @sizeOf(linux.sockaddr.in)))) {
        .SUCCESS => {},
        .ADDRINUSE => return error.AddressInUse,
        else => return error.BindFailed,
    }
    if (posix.errno(linux.listen(fd, 128)) != .SUCCESS) return error.ListenFailed;

    return .{ .socket = .{ .handle = fd, .address = addr }, .options = {} };
}

const AcceptCtx = struct {
    io: Io,
    gpa: Allocator,
    cfg: *const config.Config,
    auth_state: *auth.Auth,
    manager: *session.Manager,
    listener: *net.Server,
};

fn acceptConnections(ctx: *AcceptCtx) void {
    const io = ctx.io;
    const gpa = ctx.gpa;
    while (true) {
        const stream = ctx.listener.accept(io) catch |err| {
            if (shutting_down.load(.acquire)) break;
            switch (err) {
                error.Canceled => break,
                else => {
                    log.warn("server", "accept failed error={t}", .{err});
                    Io.sleep(io, Io.Duration.fromMilliseconds(100), .real) catch {};
                    continue;
                },
            }
        };

        if (shutting_down.load(.acquire)) {
            stream.close(io);
            break;
        }
        if (!conn.acquire(ctx.cfg.max_tcp_connections)) {
            stream.close(io);
            continue;
        }

        conn.tuneSocket(&stream);
        const thread = std.Thread.spawn(.{ .stack_size = connection_stack }, connection.main, .{
            io, gpa, stream, ctx.cfg, ctx.auth_state, ctx.manager,
        }) catch {
            conn.release();
            stream.close(io);
            continue;
        };
        thread.detach();
    }
}

pub fn run(io: Io, gpa: Allocator, cfg: *const config.Config) !void {
    var auth_state = try auth.Auth.init(io, gpa, cfg.password orelse unreachable, cfg.session_ttl_days, cfg.session_idle_hours);
    var manager = session.Manager.init(io, gpa, cfg);
    manager.auth_state = &auth_state;
    defer manager.deinit();

    const addr = try net.IpAddress.parseIp4(cfg.host, cfg.port);
    var listener = if (builtin.os.tag == .windows)
        addr.listen(io, .{}) catch return error.SocketFailed
    else
        try listenReuseAddr(addr);
    defer listener.deinit(io);
    if (builtin.os.tag == .windows) {
        listen_handle.store(@intFromPtr(listener.socket.handle), .release);
    } else {
        listen_handle.store(listener.socket.handle, .release);
    }
    defer listen_handle.store(if (builtin.os.tag == .windows) 0 else -1, .release);

    try conn.init(gpa);
    defer conn.deinit(gpa);

    // 预压缩静态资源并生成本进程的 ETag；失败时逐个回退明文，不影响启动。
    assets.prepare(io, gpa);
    defer assets.deinit(gpa);

    if (builtin.os.tag == .windows) {
        const ev = win.CreateEventW(null, .TRUE, .FALSE, null) orelse return error.SystemResources;
        win_shutdown_event.store(@intFromPtr(ev), .release);
    }
    installSignalHandlers();

    const maint = std.Thread.spawn(.{ .stack_size = maint_stack }, maintenance, .{ io, &auth_state, &manager }) catch return error.SystemResources;

    log.info("server", "listening version={s} address=http://{s}:{d} shell={s} session_ttl_days={d} session_idle_hours={d} max_tcp_connections={d} max_terminals={d} pty_idle_minutes={d}", .{
        config.version,
        cfg.host,
        cfg.port,
        cfg.shell,
        cfg.session_ttl_days,
        cfg.session_idle_hours,
        cfg.max_tcp_connections,
        cfg.max_terminals,
        cfg.pty_idle_minutes,
    });

    var accept_ctx = AcceptCtx{
        .io = io,
        .gpa = gpa,
        .cfg = cfg,
        .auth_state = &auth_state,
        .manager = &manager,
        .listener = &listener,
    };
    if (builtin.os.tag == .windows) {
        const ev: win.HANDLE = @ptrFromInt(win_shutdown_event.load(.acquire));
        const accept_thread = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, acceptConnections, .{&accept_ctx}) catch return error.SystemResources;
        accept_thread.detach();
        _ = win.WaitForSingleObject(ev, win.INFINITE);
    } else {
        acceptConnections(&accept_ctx);
    }

    shutting_down.store(true, .release);
    log.info("server", "shutdown requested", .{});
    if (builtin.os.tag == .windows) {
        // Windows 不等待连接/泵线程 join，避免慢客户端或卡住的 ConPTY 拖住退出；
        // 直接终止本地 shell 进程树后退出，Job Object 的 KILL_ON_JOB_CLOSE 兜底。
        manager.killChildrenForExit();
        log.info("server", "shutdown complete", .{});
        std.process.exit(0);
    }
    // 必须先唤醒连接，再 join 维护线程：维护线程可能在 sweep() 里等一个
    // 卡在慢客户端写入上的 session 锁；连接不先 shutdown，就会永远 join 不返回。
    conn.shutdownAllConnections(io);
    maint.join();

    log.info("server", "reaping sessions", .{});
    // auth_state/manager 都在本函数的栈上，绝不能在线程还在使用时返回。
    var waited: u32 = 0;
    while (conn.active() > 0 and waited < 500) : (waited += 1) {
        Io.sleep(io, Io.Duration.fromMilliseconds(10), .real) catch break;
    }

    if (conn.active() == 0) {
        manager.shutdown();
    } else {
        // 还有连接卡在慢速传输里：不释放会话结构，只杀 shell 后直接退出。
        manager.killChildren();
        log.warn("server", "shutdown timeout active_connections={d}; forcing exit", .{conn.active()});
        std.process.exit(0);
    }
    log.info("server", "shutdown complete", .{});
    if (builtin.os.tag == .windows) std.process.exit(0);
}

fn maintenance(io: Io, auth_state: *auth.Auth, manager: *session.Manager) void {
    var ticks: u32 = 0;
    // 1 秒一跳，便于 SIGTERM 时尽快 join；每 60 跳做一次清理。
    while (!shutting_down.load(.acquire)) {
        Io.sleep(io, Io.Duration.fromSeconds(1), .real) catch |err| {
            log.err("server", "maintenance sleep failed error={t}; stopping cleanup", .{err});
            return;
        };
        if (shutting_down.load(.acquire)) break;
        ticks += 1;
        conn.sweepIdleConnections(io);
        // 会话回收每秒一次：pty_idle_minutes=0 也要在 ~1s 内生效；
        // 登录会话/票据的清理保持每分钟一次即可。
        manager.sweep();
        // 已建立的 WebSocket 绑定登录会话；注销/过期后下一次 tick 内踢掉。
        manager.enforceAuth(auth_state);
        if (ticks % 60 == 0) auth_state.sweep();
    }
}
