const std = @import("std");
const content_hash = @import("../content_hash.zig");
const http = std.http;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const file_io = @import("../file_io.zig");
const limits = @import("limits.zig");
const paths = @import("paths.zig");
const respond = @import("api_response.zig");
const query = @import("query_param.zig");

pub fn read(io: Io, arena: Allocator, request: *http.Server.Request) !void {
    const rel = paths.normalized(arena, try query.param(arena, request, "path")) catch
        return respond.fail(request, arena, .bad_request, "invalid_path");
    if (rel.len == 0) return respond.fail(request, arena, .bad_request, "invalid_path");
    const abs = paths.resolveExisting(io, arena, rel) catch |err| return respond.failMapped(request, arena, err);

    var rf = file_io.openRegular(io, abs, false) catch |err|
        return respond.failMapped(request, arena, err);
    defer rf.file.close(io);
    if (rf.meta.size > limits.max_read) return respond.fail(request, arena, .payload_too_large, "file_too_large");

    // 直接读已打开的 fd，不再 stat 后再按路径 open 一次。
    var file_buf: [64 * 1024]u8 = undefined;
    var file_reader = rf.file.reader(io, &file_buf);
    const bytes = file_reader.interface.allocRemaining(arena, .limited(limits.max_read + 1)) catch |err| switch (err) {
        error.StreamTooLong => return respond.fail(request, arena, .payload_too_large, "file_too_large"),
        error.OutOfMemory => return respond.fail(request, arena, .internal_server_error, "out_of_memory"),
        else => return respond.failMapped(request, arena, err),
    };
    if (std.mem.indexOfScalar(u8, bytes, 0) != null or !std.unicode.utf8ValidateSlice(bytes))
        return respond.fail(request, arena, .unsupported_media_type, "binary_file");

    const Payload = struct { path: []const u8, content: []const u8, size: u64, version: []const u8 };
    const version = content_hash.contentVersion(bytes);
    return respond.respondJson(request, arena, .ok, Payload{
        .path = rel,
        .content = bytes,
        .size = bytes.len,
        .version = &version,
    });
}
