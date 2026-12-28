// 终端分屏悬浮状态栏的位置与拖拽。
import { store } from "./app-state.js";
import { tabs } from "./state.js";

let paneBarPos = (() => {
  try {
    const v = JSON.parse(store.get("myttty.paneBar") || "null");
    if (!v || !Number.isFinite(v.x) || !Number.isFinite(v.y)) return { x: 1, y: 0 };
    return { x: Math.min(1, Math.max(0, v.x)), y: Math.min(1, Math.max(0, v.y)) };
  } catch (_) {
    return { x: 1, y: 0 };
  }
})();

export function positionPaneBar(pane) {
  const bar = pane.bar;
  if (!bar || !pane.el.isConnected) return;
  const w = pane.el.clientWidth;
  const h = pane.el.clientHeight;
  const bw = bar.offsetWidth;
  const bh = bar.offsetHeight;
  if (!w || !h || !bw || !bh) return;
  const maxX = Math.max(0, w - bw - 6);
  const maxY = Math.max(0, h - bh - 6);
  const x = Math.min(maxX, Math.max(0, paneBarPos.x * maxX));
  const y = Math.min(maxY, Math.max(0, paneBarPos.y * maxY));
  bar.style.left = `${Math.round(x)}px`;
  bar.style.top = `${Math.round(y)}px`;
  bar.style.right = "auto";
}

export function startPaneBarDrag(ev, pane) {
  if (ev.button !== 0 || !pane.bar) return;
  if (getComputedStyle(pane.bar).position === "static") return;
  const handle = ev.currentTarget;
  const bar = pane.bar;
  const pr = pane.el.getBoundingClientRect();
  const br = bar.getBoundingClientRect();
  const grabX = ev.clientX - br.left;
  const grabY = ev.clientY - br.top;
  let moved = false;

  const move = (e) => {
    if (!moved && Math.hypot(e.clientX - ev.clientX, e.clientY - ev.clientY) < 3) return;
    moved = true;
    bar.classList.add("dragging");
    const maxX = Math.max(0, pr.width - bar.offsetWidth - 6);
    const maxY = Math.max(0, pr.height - bar.offsetHeight - 6);
    const left = Math.min(maxX, Math.max(0, e.clientX - pr.left - grabX));
    const top = Math.min(maxY, Math.max(0, e.clientY - pr.top - grabY));
    bar.style.left = `${Math.round(left)}px`;
    bar.style.top = `${Math.round(top)}px`;
    bar.style.right = "auto";
    paneBarPos = { x: maxX ? left / maxX : 0, y: maxY ? top / maxY : 0 };
  };
  const up = () => {
    handle.removeEventListener("pointermove", move);
    handle.removeEventListener("pointerup", up);
    handle.removeEventListener("pointercancel", up);
    bar.classList.remove("dragging");
    try {
      handle.releasePointerCapture(ev.pointerId);
    } catch (_) {}
    if (!moved) return;
    store.set("myttty.paneBar", JSON.stringify(paneBarPos));
    for (const t of tabs) {
      for (const p of t.panes) positionPaneBar(p);
    }
  };

  try {
    handle.setPointerCapture(ev.pointerId);
  } catch (_) {}
  handle.addEventListener("pointermove", move);
  handle.addEventListener("pointerup", up);
  handle.addEventListener("pointercancel", up);
}
