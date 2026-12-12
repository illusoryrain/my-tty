//! 确定性随机输入回归：解析器只允许返回错误，不能越界、崩溃或泄漏。
//! 不依赖外部语料，CI 每次都跑同一组种子。

const std = @import("std");
const wire = @import("wire.zig");
const sftp = @import("sftp.zig");
const keys = @import("keys.zig");

fn randomBytes(random: std.Random, buf: []u8) void {
    random.bytes(buf);
}

test "random SSH wire input never crashes" {
    var prng = std.Random.DefaultPrng.init(0x5eed_1234);
    const random = prng.random();
    var buf: [512]u8 = undefined;
    var i: usize = 0;
    while (i < 512) : (i += 1) {
        const len = random.intRangeAtMost(usize, 0, buf.len);
        randomBytes(random, buf[0..len]);
        var c = wire.Cursor.init(buf[0..len]);
        _ = c.byte() catch {};
        _ = c.boolean() catch {};
        _ = c.u32be() catch {};
        _ = c.u64be() catch {};
        _ = c.string() catch {};
        _ = c.mpint() catch {};
        _ = c.fixed(len / 2) catch {};
        _ = c.rest();
        _ = c.expectEnd() catch {};
    }
}

test "random SFTP attributes and name lists never crash" {
    var prng = std.Random.DefaultPrng.init(0x5eed_5678);
    const random = prng.random();
    var buf: [1024]u8 = undefined;
    var i: usize = 0;
    while (i < 256) : (i += 1) {
        const len = random.intRangeAtMost(usize, 0, buf.len);
        randomBytes(random, buf[0..len]);
        var c = wire.Cursor.init(buf[0..len]);
        _ = sftp.getAttrs(&c) catch {};

        var c2 = wire.Cursor.init(buf[0..len]);
        var names: std.ArrayList(sftp.Name) = .empty;
        defer names.deinit(std.testing.allocator);
        _ = sftp.firstNames(&c2, &names, std.testing.allocator) catch {};
    }
}

test "random public/private key input never crashes" {
    var prng = std.Random.DefaultPrng.init(0x5eed_9abc);
    const random = prng.random();
    var buf: [2048]u8 = undefined;
    var i: usize = 0;
    while (i < 64) : (i += 1) {
        const len = random.intRangeAtMost(usize, 0, buf.len);
        randomBytes(random, buf[0..len]);
        if (keys.parsePublic(std.testing.allocator, buf[0..len])) |key| {
            var owned = key;
            owned.deinit(std.testing.allocator);
        } else |_| {}
        if (keys.parsePrivate(std.testing.allocator, buf[0..len], null)) |key| {
            var owned = key;
            owned.deinit(std.testing.allocator);
        } else |_| {}
    }
}
