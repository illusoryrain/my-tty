const std = @import("std");
const http_request = @import("../http_request.zig");
const http = std.http;
const Allocator = std.mem.Allocator;

/// 取 query 参数并按 urlencoded 解码；编码非法时返回 InvalidEncoding。
pub fn param(arena: Allocator, request: *http.Server.Request, key: []const u8) http_request.DecodeError![]const u8 {
    return (try http_request.queryParamDecoded(arena, request.head.target, key)) orelse "";
}
