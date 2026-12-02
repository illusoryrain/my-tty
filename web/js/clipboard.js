import { loginOverlay, promptOverlay } from "./app-state.js";
import { activePane } from "./terminal-pane.js";

/// 返回是否真的写进了剪贴板。调用方据此决定要不要清除终端选区，
/// 复制失败时保留选区，下一次 Ctrl+C 还能重试。
export function copyText(text) {
  if (!text) return Promise.resolve(false);
  if (navigator.clipboard && navigator.clipboard.writeText) {
    try {
      return navigator.clipboard.writeText(text).then(
        () => true,
        () => legacyCopy(text)
      );
    } catch (_) {
      return Promise.resolve(legacyCopy(text));
    }
  }
  return Promise.resolve(legacyCopy(text));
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
  let ok = false;
  try {
    ok = document.execCommand("copy");
  } catch (_) {}
  ta.remove();
  if (previous instanceof HTMLElement && previous.isConnected) previous.focus();
  return ok;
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
    // 普通输入框/编辑器让浏览器自己处理。
    if (target instanceof Element && target.closest("input, textarea, [contenteditable='true']")) return;
    // xterm 的 textarea 有焦点时由 xterm 处理；Win+V 会先把焦点拿走，
    // 此时事件可能落在 .xterm 区域但 textarea 已失焦，必须由这里兜底。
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
