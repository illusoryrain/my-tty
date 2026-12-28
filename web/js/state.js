import { t } from "./i18n.js";
// 跨模块共享的运行时状态与不依赖 tab-bar/terminal-pane 的纯状态操作，
// 避免 ES module 循环依赖。所有模块都从这里读取实时值。
import { interruptBtn, keysBar, statusEl, store } from "./app-state.js";
import { setFileSource } from "./file-source.js";

export let tabs = [];
export let activeTab = null;
export let panes = [];
export let activePane = null;
export let cwdSyncEnabled = store.get("myttty.cwdSync") !== "0";
export function setCwdSyncEnabled(value) {
  cwdSyncEnabled = !!value;
}
/// 由 app.js 在启动时注入的回调，避免模块互相 import。
export const hooks = {};

export function resetTabs() {
  tabs.length = 0;
  activeTab = null;
}

export function setActiveTab(tab) {
  activeTab = tab;
}

export function setPanes(list) {
  panes = list;
}

export function setActivePane(pane) {
  activePane = pane;
}

export function switchPanes(tab) {
  setPanes(tab ? tab.panes : []);
  setActivePane(
    tab
      ? tab.activePane && tab.panes.includes(tab.activePane)
        ? tab.activePane
        : tab.panes[tab.panes.length - 1] || null
      : null
  );
}

export function clearPanes() {
  setPanes([]);
  setActivePane(null);
}

export function captureActivePane(tab) {
  if (tab && tab.kind === "terminal") tab.activePane = activePane;
}

export function restoreActivePane(tab, index) {
  if (!tab) return;
  const i = Number.isInteger(index) ? index : tab.panes.length - 1;
  tab.activePane = tab.panes[Math.min(Math.max(i, 0), tab.panes.length - 1)] || null;
}

/// 文件面板跟随当前分屏：远程分屏（已完成握手）操作远程文件，其余操作本地。
export function syncFileSource() {
  const pane = activePane;
  if (pane && pane.remoteTarget && pane.sessionId && pane.alive) {
    setFileSource({ kind: "ssh", conn: pane.sessionId, path: pane.cwd || "" });
  } else {
    setFileSource({ kind: "local" });
  }
}

export function saveSessions() {
  try {
    // 只持久化终端标签；文件编辑标签不恢复内容，刷新后重新打开即可。
    const termTabs = tabs.filter((t) => t.kind === "terminal");
    sessionStorage.setItem(
      "myttty.tabs",
      JSON.stringify({
        active: Math.max(0, termTabs.indexOf(activeTab)),
        tabs: termTabs.map((t) => ({
          x: t.splitX,
          y: t.splitY,
          a: Math.max(0, t.panes.indexOf(t.activePane)),
          s: t.panes.map((p) => p.sessionId || ""),
          r: t.panes.map((p) => p.remoteTarget || ""),
        })),
      })
    );
  } catch (_) {}
}

export function markAuthStopped() {
  for (const t of tabs) for (const p of t.panes) p.authStopped = true;
}

export function setPaneStatus(pane, text, kind) {
  pane.status.textContent = text;
  pane.status.className = `pane-status ${kind || ""}`;
  pane.dot.className = `pane-dot ${kind || ""}`;
  // 悬浮标题栏默认隐藏；出错时常驻，方便点击重连/关闭。
  pane.bar.classList.toggle("attention", kind === "error");
  hooks.positionPaneBar?.(pane);
  if (pane.tab) {
    pane.tab.btn.classList.toggle(
      "down",
      pane.tab.panes.some((p) => p.status.classList.contains("error"))
    );
  }
  updateSummary();
}

export function updateSummary() {
  if (activeTab && activeTab.kind === "editor") {
    const ed = activeTab.editor;
    keysBar.hidden = true;
    interruptBtn.disabled = true;
    statusEl.textContent = ed ? (ed.dirty ? t(`{0} · 未保存`, [ed.name]) : ed.name) : t("文件");
    statusEl.title = ed ? ed.path : "";
    statusEl.className = ed && ed.dirty ? "pending" : "";
    return;
  }
  keysBar.hidden = false;
  interruptBtn.disabled = false;
  const total = panes.length;
  const alive = panes.filter((p) => p.alive).length;
  statusEl.textContent =
    total === 0 ? t("无会话") : alive === total ? t("已连接") : t(`{0}/{1} 已连接`, [alive, total]);
  statusEl.title = statusEl.textContent;
  statusEl.className = alive === total && total > 0 ? "ok" : total ? "pending" : "";
}

// 粘滞 Ctrl 状态（移动端按键条）。
let ctrlSticky = false;
export function toggleCtrlSticky() {
  ctrlSticky = !ctrlSticky;
  keysBar.querySelector('[data-key="ctrl"]').classList.toggle("active", ctrlSticky);
  return ctrlSticky;
}
export function takeCtrlSticky() {
  if (!ctrlSticky) return false;
  ctrlSticky = false;
  keysBar.querySelector('[data-key="ctrl"]').classList.remove("active");
  return true;
}
