import { t } from "./js/i18n.js";
// ES module 入口：加载模块图，显式注入跨模块回调，再启动登录检查。
import "./js/app-state.js";
import "./js/http-client.js";
import "./js/state.js";
import "./js/auth-state.js";
import "./js/prompt.js";
import "./js/paths.js";
import "./js/pane-bar.js";
import "./js/tab-bar.js";
import "./js/terminal-pane.js";
import "./js/terminal-connection.js";
import "./js/pane-layout.js";
import "./js/file-api.js";
import "./js/file-browser.js";
import "./js/file-transfer.js";
import "./js/file-actions.js";
import "./js/text-editor.js";
import "./js/app-events.js";
import "./js/clipboard.js";
import "./js/mobile-key-bar.js";
import "./js/editor-line-numbers.js";
import "./js/ssh-hosts.js";
import { bootAuth } from "./js/authentication.js";
import { applyTheme } from "./js/theme.js";
import { hooks } from "./js/state.js";
import { activateTab, closeTab } from "./js/tab-bar.js";
import { syncFilesToCwd } from "./js/file-browser.js";
import { sendResize } from "./js/terminal-connection.js";
import { positionPaneBar } from "./js/pane-bar.js";

// 下游依赖 xterm 的内部字段；创建终端后由 terminal-pane 做运行时检查。
if (typeof Terminal === "undefined") console.error(t("xterm.js 未加载"));

hooks.activateTab = activateTab;
hooks.closeTab = closeTab;
hooks.syncFilesToCwd = syncFilesToCwd;
hooks.sendResize = sendResize;
hooks.positionPaneBar = positionPaneBar;

applyTheme(false);
bootAuth();
