//! 内嵌静态资源。
//!
//! 所有前端文件在编译期用 `@embedFile` 打进二进制，运行时不读磁盘、不依赖
//! Node/npm。第三方 xterm.js 的版本与许可证见 `web/vendor/xterm/`。
//!
//! 启动时把可压缩的资源预压成 gzip（WOFF2 字体已压缩，按原样内嵌），并生成一个本进程
//! 唯一的 ETag：浏览器用 `no-cache` 每次校验，重启后 ETag 变化，不会拿旧文件。
//!
//! 子资源（入口脚本、样式、字体）按内容算版本号，并把 HTML/CSS 里对它们的引用
//! 改写成 `/app.js?v=<hash>`；`js/` 下的 ES module 共享整组模块的内容版本号，
//! JS 里的相对 import 也会改写成 `./foo.js?v=<version>`。带着当前版本号的请求
//! 可以长期强缓存（immutable），页面刷新不再逐文件发 304 校验；内容变了版本号
//! 就变，URL 随之变化。

const std = @import("std");
const compression = @import("compression.zig");
const content_hash = @import("content_hash.zig");
const web = @import("web_assets");

pub const Asset = struct {
    path: []const u8,
    mime: []const u8,
    body: []const u8,
    /// 资源只随二进制变化，用 no-cache + ETag 让浏览器每次校验、命中回 304。
    cache_control: []const u8 = "no-cache",
    /// 启动时预压缩的 gzip 副本；null 表示按明文发送（太小或压缩失败）。
    gzip: ?[]const u8 = null,
    /// 内容版本号（16 位十六进制）；null 表示不参与版本化 URL（HTML 页面本身）。
    /// ES module 使用整组模块共享的版本号，保证循环依赖下 import 版本一致。
    version: ?[16]u8 = null,
    /// 启动时改写引用后新分配的 body；deinit 时释放。
    owned_body: ?[]u8 = null,

    /// 请求带着与当前内容一致的 `?v=` 时可以强缓存。
    pub fn versionMatches(self: *const Asset, requested: ?[]const u8) bool {
        const v = self.version orelse return false;
        const r = requested orelse return false;
        return std.mem.eql(u8, &v, r);
    }
};

/// 版本化 URL 的缓存策略：内容变化时 URL 一定变化，所以可以缓存一年且不校验。
pub const immutable_cache_control = "public, max-age=31536000, immutable";

const html: []const u8 = "text/html; charset=utf-8";
const css: []const u8 = "text/css; charset=utf-8";
const js: []const u8 = "text/javascript; charset=utf-8";

pub var all = [_]Asset{
    .{
        .path = "/",
        .mime = html,
        .body = web.index_html,
    },
    .{
        .path = "/index.html",
        .mime = html,
        .body = web.index_html,
    },
    .{
        .path = "/app.js",
        .mime = js,
        .body = web.app_entry,
    },
    .{
        .path = "/js/app-state.js",
        .mime = js,
        .body = web.js_app_state,
    },
    .{
        .path = "/js/http-client.js",
        .mime = js,
        .body = web.js_http_client,
    },
    .{
        .path = "/js/i18n.js",
        .mime = js,
        .body = web.js_i18n,
    },
    .{
        .path = "/js/state.js",
        .mime = js,
        .body = web.js_state,
    },
    .{
        .path = "/js/auth-state.js",
        .mime = js,
        .body = web.js_auth_state,
    },
    .{
        .path = "/js/prompt.js",
        .mime = js,
        .body = web.js_prompt,
    },
    .{
        .path = "/js/paths.js",
        .mime = js,
        .body = web.js_paths,
    },
    .{
        .path = "/js/pane-bar.js",
        .mime = js,
        .body = web.js_pane_bar,
    },
    .{
        .path = "/js/tab-bar.js",
        .mime = js,
        .body = web.js_tab_bar,
    },
    .{
        .path = "/js/theme.js",
        .mime = js,
        .body = web.js_theme,
    },
    .{
        .path = "/js/terminal-pane.js",
        .mime = js,
        .body = web.js_terminal_pane,
    },
    .{
        .path = "/js/terminal-connection.js",
        .mime = js,
        .body = web.js_terminal_connection,
    },
    .{
        .path = "/js/pane-layout.js",
        .mime = js,
        .body = web.js_pane_layout,
    },
    .{
        .path = "/js/file-api.js",
        .mime = js,
        .body = web.js_file_api,
    },
    .{
        .path = "/js/file-source.js",
        .mime = js,
        .body = web.js_file_source,
    },
    .{
        .path = "/js/file-browser.js",
        .mime = js,
        .body = web.js_file_browser,
    },
    .{
        .path = "/js/file-transfer.js",
        .mime = js,
        .body = web.js_file_transfer,
    },
    .{
        .path = "/js/file-actions.js",
        .mime = js,
        .body = web.js_file_actions,
    },
    .{
        .path = "/js/text-editor.js",
        .mime = js,
        .body = web.js_text_editor,
    },
    .{
        .path = "/js/app-events.js",
        .mime = js,
        .body = web.js_app_events,
    },
    .{
        .path = "/js/terminal-search.js",
        .mime = js,
        .body = web.js_terminal_search,
    },
    .{
        .path = "/js/clipboard.js",
        .mime = js,
        .body = web.js_clipboard,
    },
    .{
        .path = "/js/mobile-key-bar.js",
        .mime = js,
        .body = web.js_mobile_key_bar,
    },
    .{
        .path = "/js/editor-line-numbers.js",
        .mime = js,
        .body = web.js_editor_line_numbers,
    },
    .{
        .path = "/js/ssh-hosts.js",
        .mime = js,
        .body = web.js_ssh_hosts,
    },
    .{
        .path = "/js/authentication.js",
        .mime = js,
        .body = web.js_authentication,
    },
    .{
        .path = "/style.css",
        .mime = css,
        .body = web.style_css,
    },
    .{
        .path = "/vendor/xterm/xterm.css",
        .mime = css,
        .body = web.xterm_css,
    },
    .{
        .path = "/vendor/xterm/xterm.js",
        .mime = js,
        .body = web.xterm_js,
    },
    .{
        .path = "/vendor/xterm/addon-search.js",
        .mime = js,
        .body = web.addon_search_js,
    },
    .{
        .path = "/vendor/xterm/addon-web-links.js",
        .mime = js,
        .body = web.addon_web_links_js,
    },
    .{
        .path = "/vendor/fonts/JetBrainsMono-Regular.woff2",
        .mime = "font/woff2",
        .body = web.jetbrains_mono_woff2,
    },
    .{
        .path = "/vendor/fonts/JetBrainsMonoNerdFontMono.woff2",
        .mime = "font/woff2",
        .body = web.jetbrains_mono_nerd_woff2,
    },
    .{
        .path = "/vendor/fonts/JuliaMono-Regular.woff2",
        .mime = "font/woff2",
        .body = web.julia_mono_woff2,
    },
};

/// `"<32 hex>"` 与 `"<32 hex>-gz"`；两种编码使用不同 ETag，严格符合 Vary 语义。
var etag_plain: [34]u8 = undefined;
var etag_gzip: [37]u8 = undefined;

const min_gzip_bytes = 1024;

/// 启动时调用一次，之后 `all` 只读。内存不足时逐个回退成明文，不影响启动。
pub fn prepare(io: std.Io, allocator: std.mem.Allocator) void {
    var raw: [16]u8 = undefined;
    io.random(&raw);
    const hex = std.fmt.bytesToHex(raw, .lower);
    _ = std.fmt.bufPrint(&etag_plain, "\"{s}\"", .{&hex}) catch unreachable;
    _ = std.fmt.bufPrint(&etag_gzip, "\"{s}-gz\"", .{&hex}) catch unreachable;

    versionAssets(allocator);

    for (&all) |*asset| {
        if (asset.body.len < min_gzip_bytes) continue;
        const zipped = compression.gzipAlloc(allocator, asset.body) catch continue;
        // woff2 之类本来就压缩过的资源再 gzip 只会更大，保持原样。
        if (zipped.len >= asset.body.len) {
            allocator.free(zipped);
            continue;
        }
        asset.gzip = zipped;
    }
}

pub fn deinit(allocator: std.mem.Allocator) void {
    for (&all) |*asset| {
        if (asset.gzip) |buf| allocator.free(buf);
        asset.gzip = null;
        if (asset.owned_body) |buf| allocator.free(buf);
        asset.owned_body = null;
    }
}

fn isHtml(asset: *const Asset) bool {
    return std.mem.eql(u8, asset.mime, html);
}

fn isCss(asset: *const Asset) bool {
    return std.mem.eql(u8, asset.mime, css);
}

fn isModule(asset: *const Asset) bool {
    if (!std.mem.eql(u8, asset.mime, js)) return false;
    return std.mem.eql(u8, asset.path, "/app.js") or std.mem.startsWith(u8, asset.path, "/js/");
}

/// 所有 ES module 共享同一个版本号：循环依赖下无法给每条 import 独立算内容
/// 哈希，但整组模块内容一变版本号就变，所有 import 的 ?v= 一起更新，可以长期
/// 强缓存而不串版本。
fn moduleVersion() [16]u8 {
    var h = std.hash.Wyhash.init(0);
    for (&all) |*asset| {
        if (!isModule(asset)) continue;
        h.update(asset.path);
        h.update(asset.body);
    }
    var be: [8]u8 = undefined;
    std.mem.writeInt(u64, &be, h.final(), .big);
    return std.fmt.bytesToHex(be, .lower);
}

/// 依赖顺序：先给资源算版本；ES module 改写相对 import 并共用版本号；
/// CSS 可能引用字体，改写后再算自己的版本；最后改写 HTML。任何一步内存不足
/// 都保留原文，对应引用退化成不带版本号的 no-cache URL，功能不受影响。
fn versionAssets(allocator: std.mem.Allocator) void {
    for (&all) |*asset| {
        if (isHtml(asset) or isCss(asset) or isModule(asset)) continue;
        asset.version = content_hash.contentVersion(asset.body);
    }
    const js_version = moduleVersion();
    for (&all) |*asset| {
        if (!isModule(asset)) continue;
        asset.version = js_version;
        if (rewriteJsImports(allocator, asset, js_version)) |body| {
            asset.owned_body = body;
            asset.body = body;
        }
    }
    for (&all) |*asset| {
        if (!isCss(asset)) continue;
        if (rewriteRefs(allocator, asset.body)) |body| {
            asset.owned_body = body;
            asset.body = body;
        }
        asset.version = content_hash.contentVersion(asset.body);
    }
    // "/" 与 "/index.html" 各自持有一份改写结果，释放时不依赖共享指针的顺序。
    for (&all) |*asset| {
        if (!isHtml(asset)) continue;
        if (rewriteRefs(allocator, asset.body)) |body| {
            asset.owned_body = body;
            asset.body = body;
        }
    }
}

/// 把 ES module 里的 `"./xxx.js"` / `"./js/xxx.js"` 改成带统一版本号的 URL。
fn rewriteJsImports(allocator: std.mem.Allocator, asset: *Asset, version: [16]u8) ?[]u8 {
    var current: []const u8 = asset.body;
    var owned: ?[]u8 = null;
    const from_root = std.mem.eql(u8, asset.path, "/app.js");
    for (&all) |*mod| {
        if (!std.mem.startsWith(u8, mod.path, "/js/")) continue;
        const base = mod.path["/js/".len..];
        var rel_buf: [160]u8 = undefined;
        const rel = std.fmt.bufPrint(&rel_buf, "./{s}{s}", .{ if (from_root) "js/" else "", base }) catch continue;
        var quoted_buf: [164]u8 = undefined;
        const needle = std.fmt.bufPrint(&quoted_buf, "\"{s}\"", .{rel}) catch continue;
        var repl_buf: [192]u8 = undefined;
        const repl = std.fmt.bufPrint(&repl_buf, "\"{s}?v={s}\"", .{ rel, &version }) catch continue;
        if (std.mem.indexOf(u8, current, needle) == null) continue;
        const next = std.mem.replaceOwned(u8, allocator, current, needle, repl) catch {
            if (owned) |buf| allocator.free(buf);
            return null;
        };
        if (owned) |buf| allocator.free(buf);
        owned = next;
        current = next;
    }
    return owned;
}

/// 把 body 里所有 `"<path>"` 换成 `"<path>?v=<version>"`；没有任何引用时返回 null。
/// 引用必须是双引号绝对路径（index.html/style.css 的现有写法）；新增资源引用
/// 保持这种写法，否则会静默退化成不带版本号的 no-cache URL。
fn rewriteRefs(allocator: std.mem.Allocator, body: []const u8) ?[]u8 {
    var current: []const u8 = body;
    var owned: ?[]u8 = null;
    for (&all) |*asset| {
        const v = asset.version orelse continue;
        var needle_buf: [128]u8 = undefined;
        var repl_buf: [160]u8 = undefined;
        const needle = std.fmt.bufPrint(&needle_buf, "\"{s}\"", .{asset.path}) catch continue;
        const repl = std.fmt.bufPrint(&repl_buf, "\"{s}?v={s}\"", .{ asset.path, &v }) catch continue;
        if (std.mem.indexOf(u8, current, needle) == null) continue;
        const next = std.mem.replaceOwned(u8, allocator, current, needle, repl) catch {
            if (owned) |buf| allocator.free(buf);
            return null;
        };
        if (owned) |buf| allocator.free(buf);
        owned = next;
        current = next;
    }
    return owned;
}

pub fn etag(gzip: bool) []const u8 {
    return if (gzip) &etag_gzip else &etag_plain;
}

pub fn find(path: []const u8) ?*const Asset {
    for (&all) |*asset| {
        if (std.mem.eql(u8, asset.path, path)) return asset;
    }
    return null;
}
