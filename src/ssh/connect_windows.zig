const std = @import("std");
const Io = std.Io;
const net = std.Io.net;
const posix = std.posix;
const win = @import("../platform/win.zig");
const windows = std.os.windows;
const ntdll = windows.ntdll;
const ws2_32 = windows.ws2_32;

const PosixAddress = extern union {
    any: posix.sockaddr,
    in: posix.sockaddr.in,
    in6: posix.sockaddr.in6,
};

fn addressToPosix(a: *const net.IpAddress, storage: *PosixAddress) posix.socklen_t {
    return switch (a.*) {
        .ip4 => |ip4| {
            const raw: *align(1) const u32 = @ptrCast(&ip4.bytes);
            storage.in = .{
                .family = posix.AF.INET,
                .port = std.mem.nativeToBig(u16, ip4.port),
                .addr = raw.*,
            };
            return @sizeOf(posix.sockaddr.in);
        },
        .ip6 => |*ip6| {
            storage.in6 = .{
                .family = posix.AF.INET6,
                .port = std.mem.nativeToBig(u16, ip6.port),
                .flowinfo = ip6.flow,
                .addr = ip6.bytes,
                .scope_id = ip6.interface.index,
            };
            return @sizeOf(posix.sockaddr.in6);
        },
    };
}

fn openSocket(family: posix.sa_family_t) !windows.HANDLE {
    var handle: windows.HANDLE = undefined;
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    switch (ntdll.NtCreateFile(
        &handle,
        .{
            .STANDARD = .{ .RIGHTS = .{ .WRITE_DAC = true }, .SYNCHRONIZE = true },
            .GENERIC = .{ .WRITE = true, .READ = true },
        },
        &.{
            .ObjectName = @constCast(&windows.UNICODE_STRING.init(
                windows.AFD.DEVICE_NAME ++ .{ '\\', 'E', 'n', 'd', 'p', 'o', 'i', 'n', 't' },
            )),
        },
        &iosb,
        null,
        .{},
        .{ .READ = true, .WRITE = true },
        .OPEN_IF,
        .{ .IO = .ASYNCHRONOUS },
        &windows.AFD.OPEN_PACKET.FULL_EA_INFORMATION{ .Value = .{
            .EndpointType = .{ .CONNECTIONLESS = false, .MESSAGEMODE = false, .RAW = false },
            .GroupID = 0,
            .AddressFamily = @intCast(family),
            .SocketType = ws2_32.SOCK.STREAM,
            .Protocol = ws2_32.IPPROTO.TCP,
            .TransportDeviceNameLength = 0,
            .TransportDeviceName = undefined,
        } },
        @sizeOf(windows.AFD.OPEN_PACKET.FULL_EA_INFORMATION),
    )) {
        .SUCCESS => return handle,
        else => return error.ConnectFailed,
    }
}

fn waitTimeoutMs(io: Io, deadline_ns: i96) ?u32 {
    if (deadline_ns == 0) return null;
    const rem = deadline_ns - Io.Clock.awake.now(io).nanoseconds;
    if (rem <= 0) return 0;
    const ms = @divTrunc(rem + std.time.ns_per_ms - 1, std.time.ns_per_ms);
    return @intCast(@min(ms, @as(i64, std.math.maxInt(u32) - 1)));
}

fn afdControl(
    handle: windows.HANDLE,
    event: windows.HANDLE,
    code: windows.CTL_CODE,
    input: []const u8,
    output: []u8,
    timeout_ms: ?u32,
) !windows.NTSTATUS {
    _ = win.ResetEvent(event);
    var iosb: windows.IO_STATUS_BLOCK = undefined;
    const rc = ntdll.NtDeviceIoControlFile(
        handle,
        event,
        null,
        null,
        &iosb,
        code,
        if (input.len > 0) input.ptr else null,
        @intCast(input.len),
        if (output.len > 0) output.ptr else null,
        @intCast(output.len),
    );
    switch (rc) {
        .PENDING => {
            const wait_ms: win.DWORD = timeout_ms orelse win.INFINITE;
            const waited = win.WaitForSingleObject(event, wait_ms);
            if (waited == win.WAIT_TIMEOUT) {
                var cancel_iosb: windows.IO_STATUS_BLOCK = undefined;
                _ = ntdll.NtCancelIoFileEx(handle, &iosb, &cancel_iosb);
                _ = win.WaitForSingleObject(event, win.INFINITE);
                return error.ConnectFailed;
            }
            if (waited != win.WAIT_OBJECT_0) return error.ConnectFailed;
            return iosb.u.Status;
        },
        else => return rc,
    }
}

fn bindActive(handle: windows.HANDLE, event: windows.HANDLE, address: *const net.IpAddress) !void {
    const Storage = extern struct { Info: windows.AFD.BIND_INFO, Address: PosixAddress };
    var storage: Storage = .{ .Info = .{ .Mode = .Active }, .Address = undefined };
    const addr_len = addressToPosix(address, &storage.Address);
    const input = @as([]const u8, @ptrCast(&storage))[0 .. @offsetOf(Storage, "Address") + addr_len];
    const output = @as([]u8, @ptrCast(&storage.Address))[0..addr_len];
    const status = try afdControl(handle, event, windows.IOCTL.AFD.BIND, input, output, null);
    switch (status) {
        .SUCCESS => {},
        .INSUFFICIENT_RESOURCES => return error.ConnectFailed,
        else => return error.ConnectFailed,
    }
}

pub fn connectAddr(io: Io, addr: net.IpAddress, deadline_ns: i96) !net.Stream {
    const family: posix.sa_family_t = switch (addr) {
        .ip4 => posix.AF.INET,
        .ip6 => posix.AF.INET6,
    };
    const handle = try openSocket(family);
    errdefer win.CloseHandle(handle);
    const event = win.CreateEventW(null, .TRUE, .FALSE, null) orelse return error.ConnectFailed;
    defer win.CloseHandle(event);

    try bindActive(handle, event, &.{ .ip4 = .unspecified(0) });

    const Storage = extern struct { Reserved0: [3]usize = @splat(0), Address: PosixAddress };
    var storage: Storage = .{ .Address = undefined };
    const addr_len = addressToPosix(&addr, &storage.Address);
    const input = @as([]const u8, @ptrCast(&storage))[0 .. @offsetOf(Storage, "Address") + addr_len];
    const timeout = waitTimeoutMs(io, deadline_ns);
    if (deadline_ns != 0 and timeout == 0) return error.ConnectFailed;
    const status = try afdControl(handle, event, windows.IOCTL.AFD.CONNECT, input, &.{}, timeout);
    if (status != .SUCCESS) return error.ConnectFailed;

    return .{ .socket = .{ .handle = handle, .address = addr } };
}
