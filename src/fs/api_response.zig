const std = @import("std");
const compression = @import("../compression.zig");
const http_request = @import("../http_request.zig");
const http_security = @import("../http_security.zig");
const log = @import("../log.zig");
const http = std.http;
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub fn keepAliveForRequest(request: *const http.Server.Request) bool {
    if (!http_request.requestHasBody(request)) return true;
    return http_request.bodyComplete(request);
}

fn fillApiHeaders(dst: []http.Header, gzip: bool) []const http.Header {
    var n: usize = 0;
    dst[n] = .{ .name = "content-type", .value = "application/json; charset=utf-8" };
    n += 1;
    dst[n] = .{ .name = "cache-control", .value = "no-store" };
    n += 1;
    if (gzip) {
        dst[n] = .{ .name = "content-encoding", .value = "gzip" };
        n += 1;
        dst[n] = .{ .name = "vary", .value = "accept-encoding" };
        n += 1;
    }
    @memcpy(dst[n..][0..http_security.security_headers.len], &http_security.security_headers);
    n += http_security.security_headers.len;
    return dst[0..n];
}

/// JSON / 固定文本响应的头：和 server.zig 的静态资源用同一套安全头。
pub fn apiHeaders(buf: *[2 + http_security.security_headers.len]http.Header) []const http.Header {
    return fillApiHeaders(buf, false);
}

/// 同 apiHeaders，但在流式/压缩响应里附带 content-encoding 与 vary。
pub fn apiHeadersMaybeGzip(
    buf: *[4 + http_security.security_headers.len]http.Header,
    gzip: bool,
) []const http.Header {
    return fillApiHeaders(buf, gzip);
}

pub fn respondJson(request: *http.Server.Request, alloc: Allocator, status: http.Status, value: anytype) anyerror!void {
    return respondJsonKeepAlive(request, alloc, status, value, keepAliveForRequest(request));
}

/// JSON 小于这个值时压缩的头比省下的字节还多，不值得。
const min_json_gzip_bytes = 1024;

fn respondJsonKeepAlive(
    request: *http.Server.Request,
    alloc: Allocator,
    status: http.Status,
    value: anytype,
    keep_alive: bool,
) anyerror!void {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    std.json.Stringify.value(value, .{}, &out.writer) catch
        return respondStatic(request, .internal_server_error, "{\"error\":\"json_encode_failed\"}");

    // 大目录列表和文本文件读取的 JSON 都是高度可压缩的文本：3000 项列表
    // 约 131 KiB -> 20 KiB。压缩失败或反而更大时回退明文。
    var body: []const u8 = out.written();
    var gzipped: ?[]u8 = null;
    defer if (gzipped) |buf| alloc.free(buf);
    if (body.len >= min_json_gzip_bytes and http_request.acceptsGzip(request)) {
        if (compression.gzipAlloc(alloc, body) catch null) |buf| {
            if (buf.len < body.len) {
                gzipped = buf;
                body = buf;
            } else alloc.free(buf);
        }
    }

    var header_buf: [4 + http_security.security_headers.len]http.Header = undefined;
    return request.respond(body, .{
        .status = status,
        .extra_headers = apiHeadersMaybeGzip(&header_buf, gzipped != null),
        .keep_alive = keep_alive,
    });
}

/// 不经过 JSON 编码 / 分配器的固定响应，避免 OOM 时递归调用自身。
pub fn respondStatic(request: *http.Server.Request, status: http.Status, body: []const u8) !void {
    var header_buf: [2 + http_security.security_headers.len]http.Header = undefined;
    return request.respond(body, .{
        .status = status,
        .extra_headers = apiHeaders(&header_buf),
        .keep_alive = keepAliveForRequest(request),
    });
}

pub fn fail(request: *http.Server.Request, alloc: Allocator, status: http.Status, code: []const u8) anyerror!void {
    const Payload = struct { @"error": []const u8 };
    return respondJson(request, alloc, status, Payload{ .@"error" = code });
}

/// body 没有读完的错误必须关连接，避免残余字节被当成下一个请求。
pub fn failClose(request: *http.Server.Request, alloc: Allocator, status: http.Status, code: []const u8) anyerror!void {
    const Payload = struct { @"error": []const u8 };
    return respondJsonKeepAlive(request, alloc, status, Payload{ .@"error" = code }, false);
}

pub fn failMapped(request: *http.Server.Request, alloc: Allocator, err: anyerror) anyerror!void {
    return switch (err) {
        error.InvalidPath, error.BadPathName, error.SymLinkLoop => fail(request, alloc, .bad_request, "invalid_path"),
        error.NameTooLong => fail(request, alloc, .bad_request, "path_too_long"),
        error.NotRegular => fail(request, alloc, .bad_request, "not_a_file"),
        error.FileNotFound => fail(request, alloc, .not_found, "not_found"),
        error.PathAlreadyExists => fail(request, alloc, .conflict, "already_exists"),
        error.DirNotEmpty => fail(request, alloc, .conflict, "not_empty"),
        error.CrossDevice => fail(request, alloc, .conflict, "cross_device"),
        error.NotDir => fail(request, alloc, .conflict, "not_a_directory"),
        error.IsDir => fail(request, alloc, .conflict, "is_a_directory"),
        error.AccessDenied, error.PermissionDenied => fail(request, alloc, .forbidden, "access_denied"),
        error.OutOfMemory => fail(request, alloc, .internal_server_error, "out_of_memory"),
        else => {
            log.err("fs", "unexpected I/O error error={t}", .{err});
            return fail(request, alloc, .internal_server_error, "io_error");
        },
    };
}

/// 大目录列表流式输出 JSON；客户端支持 gzip 时边生成边压缩，不把完整
/// JSON 和压缩结果都拷进内存。entries 只需包含 name/kind/size 字段。
pub fn respondEntryListStream(
    request: *http.Server.Request,
    rel: []const u8,
    entries: anytype,
    truncated: bool,
) !void {
    const use_gzip = http_request.acceptsGzip(request);
    var header_buf: [4 + http_security.security_headers.len]http.Header = undefined;
    var body_buf: [16 * 1024]u8 = undefined;
    var body = try request.respondStreaming(&body_buf, .{
        .respond_options = .{
            .status = .ok,
            .extra_headers = apiHeadersMaybeGzip(&header_buf, use_gzip),
            .keep_alive = keepAliveForRequest(request),
        },
    });
    if (use_gzip) {
        const flate = std.compress.flate;
        var window: [flate.max_window_len]u8 = undefined;
        var compressor = try flate.Compress.init(&body.writer, &window, .gzip, .default);
        try writeEntryListJson(&compressor.writer, rel, entries, truncated);
        try compressor.finish();
    } else {
        try writeEntryListJson(&body.writer, rel, entries, truncated);
    }
    try body.end();
}

fn writeEntryListJson(w: *Io.Writer, rel: []const u8, entries: anytype, truncated: bool) !void {
    try w.writeAll("{\"path\":");
    try std.json.Stringify.value(rel, .{}, w);
    try w.writeAll(",\"entries\":[");
    for (entries, 0..) |entry, i| {
        if (i != 0) try w.writeByte(',');
        try std.json.Stringify.value(entry, .{}, w);
    }
    try w.writeAll("],\"truncated\":");
    try std.json.Stringify.value(truncated, .{}, w);
    try w.writeByte('}');
}
