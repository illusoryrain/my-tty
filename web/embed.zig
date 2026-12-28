//! 前端静态资源的编译期入口。
//!
//! 单独做成一个 module，是因为 Zig 只允许 `@embedFile` 读取模块根目录内的文件；
//! 根模块在 `src/` 下，直接写 `../web/...` 会被拒绝。
//!
//! JS 以原生 ES module 提供，`app.js` 只负责加载模块图；CSS 仍按下面的顺序拼接。
//! 不引入打包器，也不改变 `/app.js`、`/style.css` 这两个对外 URL。

pub const index_html = @embedFile("index.html");
pub const app_entry = @embedFile("app.js");
pub const js_app_state = @embedFile("js/app-state.js");
pub const js_http_client = @embedFile("js/http-client.js");
pub const js_i18n = @embedFile("js/i18n.js");
pub const js_state = @embedFile("js/state.js");
pub const js_auth_state = @embedFile("js/auth-state.js");
pub const js_prompt = @embedFile("js/prompt.js");
pub const js_paths = @embedFile("js/paths.js");
pub const js_pane_bar = @embedFile("js/pane-bar.js");
pub const js_tab_bar = @embedFile("js/tab-bar.js");
pub const js_theme = @embedFile("js/theme.js");
pub const js_terminal_pane = @embedFile("js/terminal-pane.js");
pub const js_terminal_connection = @embedFile("js/terminal-connection.js");
pub const js_pane_layout = @embedFile("js/pane-layout.js");
pub const js_file_api = @embedFile("js/file-api.js");
pub const js_file_source = @embedFile("js/file-source.js");
pub const js_file_browser = @embedFile("js/file-browser.js");
pub const js_file_transfer = @embedFile("js/file-transfer.js");
pub const js_file_actions = @embedFile("js/file-actions.js");
pub const js_text_editor = @embedFile("js/text-editor.js");
pub const js_app_events = @embedFile("js/app-events.js");
pub const js_terminal_search = @embedFile("js/terminal-search.js");
pub const js_clipboard = @embedFile("js/clipboard.js");
pub const js_mobile_key_bar = @embedFile("js/mobile-key-bar.js");
pub const js_editor_line_numbers = @embedFile("js/editor-line-numbers.js");
pub const js_authentication = @embedFile("js/authentication.js");
pub const js_ssh_hosts = @embedFile("js/ssh-hosts.js");
pub const style_css =
    @embedFile("css/app-shell.css") ++
    @embedFile("css/file-manager.css") ++
    @embedFile("css/remote.css") ++
    @embedFile("css/terminal-panes.css") ++
    @embedFile("css/text-editor.css") ++
    @embedFile("css/dialogs.css") ++
    @embedFile("css/mobile-key-bar.css") ++
    @embedFile("css/upload-progress.css") ++
    @embedFile("css/pane-splitters.css") ++
    @embedFile("css/mobile-layout.css");
pub const xterm_css = @embedFile("vendor/xterm/xterm.css");
pub const xterm_js = @embedFile("vendor/xterm/xterm.js");
pub const addon_search_js = @embedFile("vendor/xterm/addon-search.js");
pub const addon_web_links_js = @embedFile("vendor/xterm/addon-web-links.js");
pub const jetbrains_mono_woff2 = @embedFile("vendor/fonts/JetBrainsMono-Regular.woff2");
pub const jetbrains_mono_nerd_woff2 = @embedFile("vendor/fonts/JetBrainsMonoNerdFontMono.woff2");
pub const julia_mono_woff2 = @embedFile("vendor/fonts/JuliaMono-Regular.woff2");
