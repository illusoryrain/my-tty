//! 统一运行日志格式：UTC 时间戳、级别、组件、事件和 key=value 字段。
//! 每行一次写出，避免并发日志交错；日志仍写 stderr，由 journal/启动器收集。

const std = @import("std");

fn formatTimestamp(buf: *[32]u8, nanoseconds: i96) []const u8 {
    const secs_i = @divFloor(nanoseconds, std.time.ns_per_s);
    const millis: u64 = @intCast(@divFloor(@mod(nanoseconds, std.time.ns_per_s), std.time.ns_per_ms));
    const secs: u64 = if (secs_i > 0) @intCast(secs_i) else 0;
    const epoch = std.time.epoch.EpochSeconds{ .secs = secs };
    const day = epoch.getEpochDay().calculateYearDay();
    const md = day.calculateMonthDay();
    const ds = epoch.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        day.year,
        md.month.numeric(),
        md.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
        millis,
    }) catch "1970-01-01T00:00:00.000Z";
}

fn timestamp(buf: *[32]u8) []const u8 {
    const ns = std.Io.Clock.real.now(std.Options.debug_io).nanoseconds;
    return formatTimestamp(buf, ns);
}

fn write(level: []const u8, comptime component: []const u8, comptime fmt: []const u8, args: anytype) void {
    var buf: [32]u8 = undefined;
    const ts = timestamp(&buf);
    std.debug.print("{s} {s} {s}: " ++ fmt ++ "\n", .{ ts, level, component } ++ args);
}

pub fn info(comptime component: []const u8, comptime fmt: []const u8, args: anytype) void {
    write("INFO ", component, fmt, args);
}

pub fn warn(comptime component: []const u8, comptime fmt: []const u8, args: anytype) void {
    write("WARN ", component, fmt, args);
}

pub fn err(comptime component: []const u8, comptime fmt: []const u8, args: anytype) void {
    write("ERROR", component, fmt, args);
}

test "timestamp formatting" {
    var buf: [32]u8 = undefined;
    const ts = formatTimestamp(&buf, 0);
    try std.testing.expectEqualStrings("1970-01-01T00:00:00.000Z", ts);
    const sample = formatTimestamp(&buf, 1_796_000_000_123 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(usize, 24), sample.len);
    try std.testing.expect(sample[4] == '-' and sample[10] == 'T' and sample[23] == 'Z');
}
