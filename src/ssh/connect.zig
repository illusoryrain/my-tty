//! 带 ConnectTimeout 的 SSH TCP 建连。
//!
//! 标准库目前对带 timeout 的 connect 还是 `@panic("TODO")`，所以这里按平台
//! 实现非阻塞建连：POSIX 用 O_NONBLOCK + poll，Windows 用 AFD + 事件等待。
//! 超时覆盖同一主机的全部候选地址（DNS 返回的地址共享同一个截止时间）。

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const net = std.Io.net;

const impl = if (builtin.os.tag == .windows)
    @import("connect_windows.zig")
else
    @import("connect_posix.zig");

pub const Error = error{ UnknownHost, ConnectFailed };

pub fn connect(
    io: Io,
    host: []const u8,
    port: u16,
    timeout_ms: u32,
) Error!net.Stream {
    const deadline_ns: i96 = if (timeout_ms == 0)
        0
    else
        Io.Clock.awake.now(io).nanoseconds + @as(i96, timeout_ms) * std.time.ns_per_ms;

    // 先按字面地址处理（含带 zone 的 IPv6），不要把 IP 当域名走 DNS。
    if (net.IpAddress.resolve(io, host, port)) |addr| {
        return impl.connectAddr(io, addr, deadline_ns) catch return error.ConnectFailed;
    } else |_| {}

    const host_name = net.HostName.init(host) catch return error.UnknownHost;
    var results_buf: [64]net.HostName.LookupResult = undefined;
    var results: Io.Queue(net.HostName.LookupResult) = .init(&results_buf);
    host_name.lookup(io, &results, .{ .port = port }) catch |err| switch (err) {
        error.UnknownHostName, error.NoAddressReturned => return error.UnknownHost,
        else => return error.ConnectFailed,
    };

    while (results.getOne(io)) |item| {
        switch (item) {
            .address => |addr| {
                if (impl.connectAddr(io, addr, deadline_ns)) |stream| return stream else |_| {}
            },
            .canonical_name => {},
        }
    } else |err| switch (err) {
        error.Closed => {},
        error.Canceled => return error.ConnectFailed,
    }
    return error.ConnectFailed;
}
