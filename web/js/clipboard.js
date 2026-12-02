import { loginOverlay, promptOverlay } from "./app-state.js";
import { activePane } from "./terminal-pane.js";

/// 同步写剪贴板。只用于必须 preventDefault 的显式复制快捷键
/// （Ctrl+Shift+C，避免触发 DevTools）；普通 Ctrl+C/Insert/Cmd+C 走浏览器
/// 原生 copy 事件，不需要权限，也不会有异步失败窗口。
export function copyTextSync(text) {
  if (!text) return false;
  const previous = document.activeElement;
  const ta = document.createElement("textarea");
  ta.value = text;
  ta.setAttribute("readonly", "");
  ta.style.position = "fixed";
  ta.style.opacity = "0";
  document.body.appendChild(ta);
  ta.select();
  let ok = false;
  try {
    ok = document.execCommand("copy");
  } catch (_) {}
  ta.remove();
  if (previous instanceof HTMLElement && previous.isConnected) previous.focus();
  return ok;
}

function isEditable(target) {
  return target instanceof Element && !!target.closest("input, textarea, [contenteditable='true']");
}

/// 终端选区只在终端确实拥有焦点/事件来自终端区域时才参与复制，
/// 避免页面其他地方的原生选择被终端选区抢走。
function terminalSelectionForCopy(ev) {
  if (!activePane) return null;
  const textarea = activePane.term.textarea;
  const target = ev.target;
  const focusedTerminal = document.activeElement === textarea;
  const insideTerminal = target instanceof Element && !!target.closest(".pane-term");
  if (!focusedTerminal && !insideTerminal) return null;
  if (isEditable(target) && target !== textarea) return null;
  return activePane.term.getSelection() || null;
}

// 单一复制路径：浏览器发起 copy 事件时，把 xterm 的内部选区同步写进
// clipboardData。Ctrl+C、Ctrl+Insert、macOS Cmd+C 都走这里，不依赖异步
// Clipboard API，也不存在“写失败但选区已经清掉”的窗口。
document.addEventListener(
  "copy",
  (ev) => {
    if (!loginOverlay.hidden || !promptOverlay.hidden) return;
    const text = terminalSelectionForCopy(ev);
    if (!text || !ev.clipboardData) return;
    ev.clipboardData.setData("text/plain", text);
    ev.preventDefault();
    activePane.term.clearSelection();
  },
  true
);

// 兜底：Win+V 等系统剪贴板面板关闭后，paste 可能落在 body 或已经失焦的
// .xterm 区域。正常的 Ctrl+V 仍由 xterm 的 textarea 处理。
document.addEventListener(
  "paste",
  (ev) => {
    if (ev.defaultPrevented || !activePane) return;
    if (!loginOverlay.hidden || !promptOverlay.hidden) return;
    const target = ev.target;
    if (isEditable(target)) return;
    if (
      target instanceof Element &&
      target.closest(".xterm") &&
      document.activeElement === activePane.term.textarea
    ) {
      return;
    }
    const text = ev.clipboardData && ev.clipboardData.getData("text/plain");
    if (!text) return;
    ev.preventDefault();
    activePane.term.paste(text);
  },
  true
);

// Win+V 会把焦点交给系统面板；面板关闭后浏览器窗口重新获得焦点时，
// 如果丢失前焦点就在终端里，把焦点还给终端，下一次原生 paste 才有目标。
let terminalWasFocused = false;
document.addEventListener(
  "focusin",
  (ev) => {
    terminalWasFocused = !!activePane && ev.target === activePane.term.textarea;
  },
  true
);

window.addEventListener("focus", () => {
  if (!terminalWasFocused || !activePane) return;
  if (!loginOverlay.hidden || !promptOverlay.hidden) return;
  if (activePane.el.isConnected) activePane.term.focus();
});
