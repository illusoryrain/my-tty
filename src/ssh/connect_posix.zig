const std = @import("std");
const Io = std.Io;
const net = std.Io.net;
const posix = std.posix;
const linux = std.os.linux;

const SockAddr = extern union {
    any: posix.sockaddr,
    in: posix.sockaddr.in,
    in6: posix.sockaddr.in6,
};

fn toPosix(addr: net.IpAddress, storage: *SockAddr) posix.socklen_t {
    return switch (addr) {
        .ip4 => |a| {
            const raw: *align(1) const u32 = @ptrCast(&a.bytes);
            storage.in = .{
                .family = posix.AF.INET,
                .port = std.mem.nativeToBig(u16, a.port),
                .addr = raw.*,
            };
            return @sizeOf(posix.sockaddr.in);
        },
        .ip6 => |a| {
            storage.in6 = .{
                .family = posix.AF.INET6,
                .port = std.mem.nativeToBig(u16, a.port),
                .flowinfo = a.flow,
                .addr = a.bytes,
                .scope_id = a.interface.index,
            };
            return @sizeOf(posix.sockaddr.in6);
        },
    };
}

fn pollTimeoutMs(io: Io, deadline_ns: i96) ?i32 {
    if (deadline_ns == 0) return null;
    const rem = deadline_ns - Io.Clock.awake.now(io).nanoseconds;
    if (rem <= 0) return 0;
    const ms = @divTrunc(rem + std.time.ns_per_ms - 1, std.time.ns_per_ms);
    return @intCast(@min(ms, std.math.maxInt(i32)));
}

pub fn connectAddr(io: Io, addr: net.IpAddress, deadline_ns: i96) !net.Stream {
    const family: u32 = switch (addr) {
        .ip4 => linux.AF.INET,
        .ip6 => linux.AF.INET6,
    };
    const rc = linux.socket(
        family,
        linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK,
        linux.IPPROTO.TCP,
    );
    if (linux.errno(rc) != .SUCCESS) return error.ConnectFailed;
    const fd: posix.fd_t = @intCast(rc);
    errdefer _ = linux.close(fd);

    var storage: SockAddr = undefined;
    const addr_len = toPosix(addr, &storage);

    var connected = false;
    while (true) {
        const crc = linux.connect(fd, &storage.any, addr_len);
        switch (linux.errno(crc)) {
            .SUCCESS => {
                connected = true;
                break;
            },
            .INTR => continue,
            .INPROGRESS, .AGAIN => break,
            else => return error.ConnectFailed,
        }
    }

    if (!connected) {
        while (true) {
            var pfd = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
            const timeout = pollTimeoutMs(io, deadline_ns) orelse -1;
            if (deadline_ns != 0 and timeout == 0) return error.ConnectFailed;
            const n = posix.poll(&pfd, timeout) catch return error.ConnectFailed;
            if (n == 0) return error.ConnectFailed;
            if (pfd[0].revents & (posix.POLL.OUT | posix.POLL.ERR | posix.POLL.HUP) != 0) break;
        }
        var so_error: c_int = 0;
        var opt_len: posix.socklen_t = @sizeOf(c_int);
        const grc = linux.getsockopt(
            fd,
            linux.SOL.SOCKET,
            linux.SO.ERROR,
            std.mem.asBytes(&so_error).ptr,
            &opt_len,
        );
        if (linux.errno(grc) != .SUCCESS or so_error != 0) return error.ConnectFailed;
    }

    // 会话阶段按阻塞 fd 使用（读之前已有 poll）。
    const fl_rc = linux.fcntl(fd, posix.F.GETFL, 0);
    if (linux.errno(fl_rc) != .SUCCESS) return error.ConnectFailed;
    const flags: u32 = @intCast(fl_rc);
    const blocking_flags = flags & ~@as(u32, @intCast(linux.SOCK.NONBLOCK));
    if (linux.errno(linux.fcntl(fd, posix.F.SETFL, blocking_flags)) != .SUCCESS)
        return error.ConnectFailed;

    return .{ .socket = .{ .handle = fd, .address = addr } };
}
