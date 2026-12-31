const std = @import("std");
const builtin = @import("builtin");
const http = std.http;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const win = @import("../platform/win.zig");
const limits = @import("limits.zig");
const paths = @import("paths.zig");
const respond = @import("api_response.zig");
const query = @import("query_param.zig");

const Entry = struct {
    name: []const u8,
    kind: []const u8,
    size: u64,
};

pub fn list(io: Io, arena: Allocator, request: *http.Server.Request) !void {
    const rel = paths.normalized(arena, try query.param(arena, request, "path")) catch
        return respond.fail(request, arena, .bad_request, "invalid_path");

    var entries: std.ArrayList(Entry) = .empty;
    var truncated = false;
    if (builtin.os.tag == .windows and rel.len == 0) {
        const mask = win.GetLogicalDrives();
        var letter: u8 = 'A';
        while (letter <= 'Z') : (letter += 1) {
            const bit = @as(u32, 1) << @intCast(letter - 'A');
            if (mask & bit == 0) continue;
            const name = try std.fmt.allocPrint(arena, "{c}:", .{letter});
            entries.append(arena, .{ .name = name, .kind = "directory", .size = 0 }) catch
                return respond.fail(request, arena, .internal_server_error, "out_of_memory");
        }
    } else if (builtin.os.tag == .windows) {
        const abs = paths.resolveExisting(io, arena, rel) catch |err| return respond.failMapped(request, arena, err);
        listWindowsDirectory(io, arena, abs, &entries, &truncated) catch |err|
            return respond.failMapped(request, arena, err);
    } else {
        const abs = paths.resolveExisting(io, arena, rel) catch |err| return respond.failMapped(request, arena, err);
        var dir = Dir.cwd().openDir(io, abs, .{ .iterate = true, .follow_symlinks = false }) catch |err|
            return respond.failMapped(request, arena, err);
        defer dir.close(io);

        var it = dir.iterate();
        var seen: usize = 0;
        while (it.next(io) catch |err| return respond.failMapped(request, arena, err)) |entry| {
            // 目录可能非常大；计数包含被跳过的非 UTF-8 名字，避免扫描无界增长。
            if (seen >= limits.max_list_entries) {
                truncated = true;
                break;
            }
            seen += 1;
            // 前端用 JSON 字符串展示/操作文件名；非 UTF-8 名字会被 JSON 编码成
            // 数字数组，可能被字符串化成另一个路径。直接跳过，避免误操作别的文件。
            if (!std.unicode.utf8ValidateSlice(entry.name)) {
                truncated = true;
                continue;
            }
            const name = arena.dupe(u8, entry.name) catch return respond.fail(request, arena, .internal_server_error, "out_of_memory");
            // 列表按链接指向的类型展示：指向文件的链接可以编辑，指向目录的可以展开。
            var kind = entry.kind;
            var size: u64 = 0;
            if (entry.kind == .sym_link) {
                if (dir.statFile(io, entry.name, .{ .follow_symlinks = true })) |st| {
                    kind = st.kind;
                    if (kind == .file) size = st.size;
                } else |_| {}
            } else if (entry.kind == .file) {
                if (dir.statFile(io, entry.name, .{ .follow_symlinks = false })) |st| size = st.size else |_| {}
            }
            entries.append(arena, .{
                .name = name,
                .kind = @tagName(kind),
                .size = size,
            }) catch return respond.fail(request, arena, .internal_server_error, "out_of_memory");
        }
    }

    std.mem.sort(Entry, entries.items, {}, entryLessThan);

    if (entries.items.len > 1024)
        return respond.respondEntryListStream(request, rel, entries.items, truncated);
    const Payload = struct { path: []const u8, entries: []const Entry, truncated: bool };
    return respond.respondJson(request, arena, .ok, Payload{
        .path = rel,
        .entries = entries.items,
        .truncated = truncated,
    });
}

/// Windows 目录枚举直接取 FIND_DATA 里的属性/大小，避免为每个文件再开一次句柄。
/// 后者在真实 Windows 上会被 Defender 逐文件检查，几百个文件的目录就会卡很久。
fn listWindowsDirectory(
    io: Io,
    arena: Allocator,
    abs: []const u8,
    entries: *std.ArrayList(Entry),
    truncated: *bool,
) !void {
    if (builtin.os.tag != .windows) unreachable;
    var long_path: []const u8 = abs;
    if (abs.len >= 240 and !std.mem.startsWith(u8, abs, "\\\\?\\")) {
        if (std.mem.startsWith(u8, abs, "\\\\")) {
            long_path = try std.fmt.allocPrint(arena, "\\\\?\\UNC\\{s}", .{abs[2..]});
        } else {
            long_path = try std.fmt.allocPrint(arena, "\\\\?\\{s}", .{abs});
        }
    }
    const ends_sep = long_path.len > 0 and (long_path[long_path.len - 1] == '\\' or long_path[long_path.len - 1] == '/');
    const pattern = if (ends_sep)
        try std.fmt.allocPrint(arena, "{s}*", .{long_path})
    else
        try std.fmt.allocPrint(arena, "{s}\\*", .{long_path});
    const pattern_w = try std.unicode.wtf8ToWtf16LeAllocZ(arena, pattern);

    var fd: win.WIN32_FIND_DATAW = undefined;
    const found = win.FindFirstFileW(pattern_w.ptr, &fd) orelse return error.FileNotFound;
    if (found == win.INVALID_HANDLE_VALUE) {
        return switch (win.GetLastError()) {
            .FILE_NOT_FOUND, .NO_MORE_FILES => {},
            .PATH_NOT_FOUND => error.FileNotFound,
            .DIRECTORY => error.NotDir,
            .ACCESS_DENIED => error.AccessDenied,
            .INVALID_NAME => error.BadPathName,
            .FILENAME_EXCED_RANGE => error.NameTooLong,
            else => error.Unexpected,
        };
    }
    defer _ = win.FindClose(found);

    var seen: usize = 0;
    while (true) {
        const name_w_len = std.mem.indexOfScalar(u16, &fd.cFileName, 0) orelse fd.cFileName.len;
        const name_w = fd.cFileName[0..name_w_len];
        const dot = name_w.len == 1 and name_w[0] == '.';
        const dotdot = name_w.len == 2 and name_w[0] == '.' and name_w[1] == '.';
        if (!dot and !dotdot) {
            if (seen >= limits.max_list_entries) {
                truncated.* = true;
                return;
            }
            seen += 1;
            var name_buf: [3 * 260]u8 = undefined;
            const name_len = std.unicode.wtf16LeToWtf8(&name_buf, name_w);
            const name_raw = name_buf[0..name_len];
            if (!std.unicode.utf8ValidateSlice(name_raw)) {
                truncated.* = true;
            } else {
                const name = try arena.dupe(u8, name_raw);
                var kind: []const u8 = if (fd.dwFileAttributes & win.FILE_ATTRIBUTE_REPARSE_POINT != 0)
                    "sym_link"
                else if (fd.dwFileAttributes & win.FILE_ATTRIBUTE_DIRECTORY != 0)
                    "directory"
                else
                    "file";
                var size: u64 = 0;
                if (std.mem.eql(u8, kind, "file")) {
                    size = (@as(u64, fd.nFileSizeHigh) << 32) | fd.nFileSizeLow;
                } else if (std.mem.eql(u8, kind, "sym_link")) {
                    const sep: []const u8 = if (ends_sep) "" else "\\";
                    const full = try std.fmt.allocPrint(arena, "{s}{s}{s}", .{ long_path, sep, name });
                    if (Dir.cwd().statFile(io, full, .{ .follow_symlinks = true })) |st| {
                        kind = @tagName(st.kind);
                        if (st.kind == .file) size = st.size;
                    } else |_| {}
                }
                entries.append(arena, .{ .name = name, .kind = kind, .size = size }) catch
                    return error.OutOfMemory;
            }
        }
        if (!win.FindNextFileW(found, &fd).toBool()) {
            switch (win.GetLastError()) {
                .NO_MORE_FILES => break,
                .ACCESS_DENIED => return error.AccessDenied,
                else => return error.Unexpected,
            }
        }
    }
}

fn entryLessThan(_: void, a: Entry, b: Entry) bool {
    const a_dir = std.mem.eql(u8, a.kind, "directory");
    const b_dir = std.mem.eql(u8, b.kind, "directory");
    if (a_dir != b_dir) return a_dir;
    return std.mem.lessThan(u8, a.name, b.name);
}
