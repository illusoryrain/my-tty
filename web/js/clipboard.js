import { loginOverlay, promptOverlay } from "./app-state.js";
import { activePane } from "./terminal-pane.js";

export function copyText(text) {
  if (!text) return Promise.resolve();
  if (navigator.clipboard && navigator.clipboard.writeText) {
    return navigator.clipboard.writeText(text).catch(() => legacyCopy(text));
  }
  legacyCopy(text);
  return Promise.resolve();
}

function legacyCopy(text) {
  const previous = document.activeElement;
  const ta = document.createElement("textarea");
  ta.value = text;
  ta.setAttribute("readonly", "");
  ta.style.position = "fixed";
  ta.style.opacity = "0";
  document.body.appendChild(ta);
  ta.select();
  try {
    document.execCommand("copy");
  } catch (_) {}
  ta.remove();
  if (previous instanceof HTMLElement && previous.isConnected) previous.focus();
}

// Windows 剪贴板历史（Win+V）关闭面板后，paste 事件有时落在 body，
// 而不是 xterm 的 textarea；xterm 只监听自己的元素，会完全收不到。
// 这不是普通 Ctrl+V 的路径（那条仍由 xterm 处理），只在目标不是输入框/终端时兜底。
document.addEventListener(
  "paste",
  (ev) => {
    if (ev.defaultPrevented || !activePane) return;
    if (!loginOverlay.hidden || !promptOverlay.hidden) return;
    const target = ev.target;
    if (target instanceof Element && target.closest(".xterm")) return;
    if (target instanceof Element && target.closest("input, textarea, [contenteditable='true']")) return;
    const text = ev.clipboardData && ev.clipboardData.getData("text/plain");
    if (!text) return;
    ev.preventDefault();
    activePane.term.paste(text);
  },
  true
);
