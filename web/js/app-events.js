import { addPaneBtn, cwdSyncBtn, filesBtn, filesEl, filesResizeEl, fontDecBtn, fontIncBtn, fontPopover, fontSizeBtn, fontSlider, fontValue, interruptBtn, keysBar, loginOverlay, promptOverlay, remoteEl, sshOverlay, tabAddBtn, tabMenuEl, tabMoreBtn, uploadBtn, uploadInput, uprogCancel, workspace } from "./app-state.js";
import { newDir, newFile } from "./file-actions.js";
import { filesWidth, refreshFiles, renderWindow, resetTreeViewport, scrollTreeToSelected, setCwdSync, setFilesWidth, startFilesResize, treeExpanded } from "./file-browser.js";
import { uploadFiles, uploader } from "./file-transfer.js";
import { sendKey } from "./mobile-key-bar.js";
import { fitPane } from "./pane-layout.js";
import { closeTab, closeTabMenu, layoutTabs, newTab, openTabMenu } from "./tab-bar.js";
import { flushOutput, reconnectWaitingPanes, sendPing } from "./terminal-connection.js";
import { createPane, fontsize, setFontSize } from "./terminal-pane.js";
import { activePane, activeTab, cwdSyncEnabled, panes, tabs } from "./state.js";

let resizeFrame = 0;
window.addEventListener("resize", () => {
  if (resizeFrame) return;
  resizeFrame = requestAnimationFrame(() => {
    resizeFrame = 0;
    resetTreeViewport();
    if (!filesEl.hidden) renderWindow(true);
    setFilesWidth(filesWidth);
    layoutTabs();
    positionFontPopover();
  });
});

function positionFontPopover() {
  if (fontPopover.hidden) return;
  const r = fontSizeBtn.getBoundingClientRect();
  const width = fontPopover.offsetWidth;
  const height = fontPopover.offsetHeight;
  // PC 侧栏是竖排，浮层放在按钮右侧；窄屏顶栏是横排，放在按钮下方。
  const vertical = getComputedStyle(fontSizeBtn.parentElement).flexDirection === "column";
  let left = vertical ? r.right + 6 : r.right - width;
  let top = vertical ? r.top : r.bottom + 4;
  left = Math.min(Math.max(4, left), window.innerWidth - width - 4);
  top = Math.min(Math.max(4, top), window.innerHeight - height - 4);
  fontPopover.style.left = `${Math.round(left)}px`;
  fontPopover.style.top = `${Math.round(top)}px`;
}

function syncFontPopover() {
  fontSlider.value = String(fontsize);
  fontValue.textContent = String(fontsize);
}

function openFontPopover() {
  fontPopover.hidden = false;
  fontSizeBtn.setAttribute("aria-expanded", "true");
  syncFontPopover();
  positionFontPopover();
  fontSlider.focus();
}

function closeFontPopover() {
  fontPopover.hidden = true;
  fontSizeBtn.setAttribute("aria-expanded", "false");
}

function applyFontSize(next) {
  setFontSize(next);
  if (!fontPopover.hidden) syncFontPopover();
}

fontSizeBtn.addEventListener("click", () => {
  if (fontPopover.hidden) openFontPopover();
  else closeFontPopover();
});
fontSlider.addEventListener("input", () => applyFontSize(Number(fontSlider.value)));
fontDecBtn.addEventListener("click", () => applyFontSize(fontsize - 1));
fontIncBtn.addEventListener("click", () => applyFontSize(fontsize + 1));
document.addEventListener("click", (ev) => {
  if (fontPopover.hidden) return;
  if (fontSizeBtn.contains(ev.target) || fontPopover.contains(ev.target)) return;
  closeFontPopover();
});
document.addEventListener(
  "keydown",
  (ev) => {
    if (ev.key !== "Escape" || fontPopover.hidden) return;
    ev.preventDefault();
    ev.stopPropagation();
    closeFontPopover();
  },
  true
);

addPaneBtn.addEventListener("click", () => {
  if (!activeTab || activeTab.kind !== "terminal") return;
  createPane();
});
tabAddBtn.addEventListener("click", () => newTab());
tabMoreBtn.addEventListener("click", (ev) => {
  ev.stopPropagation();
  if (tabMenuEl.hidden) openTabMenu();
  else closeTabMenu();
});
document.addEventListener("click", (ev) => {
  if (tabMenuEl.hidden) return;
  if (tabMoreBtn.contains(ev.target) || tabMenuEl.contains(ev.target)) return;
  closeTabMenu();
});
document.addEventListener(
  "keydown",
  (ev) => {
    if (ev.key !== "Escape" || tabMenuEl.hidden) return;
    ev.preventDefault();
    ev.stopPropagation();
    closeTabMenu();
  },
  true
);

interruptBtn.addEventListener("click", () => sendKey("ctrlc"));

keysBar.addEventListener("click", (ev) => {
  const btn = ev.target.closest("button[data-key]");
  if (btn) sendKey(btn.dataset.key);
});

window.addEventListener("keydown", (ev) => {
  if (!promptOverlay.hidden) return;
  if (ev.key === "Escape" && activeTab && activeTab.kind === "editor") {
    if (loginOverlay.hidden) {
      ev.preventDefault();
      closeTab(activeTab);
      return;
    }
  }
  const mod = ev.ctrlKey || ev.metaKey;
  if (mod && ev.shiftKey && (ev.key === "+" || ev.key === "=" || ev.code === "Equal")) {
    ev.preventDefault();
    applyFontSize(fontsize + 1);
    return;
  }
  if (mod && ev.shiftKey && (ev.key === "-" || ev.key === "_" || ev.code === "Minus")) {
    ev.preventDefault();
    applyFontSize(fontsize - 1);
    return;
  }
});
filesBtn.addEventListener("click", () => {
  filesEl.hidden = !filesEl.hidden;
  filesResizeEl.hidden = filesEl.hidden;
  if (!filesEl.hidden) {
    remoteEl.hidden = true;
    refreshFiles([...treeExpanded])
      .then(() => {
        if (!filesEl.hidden) scrollTreeToSelected(true);
      })
      .catch(() => {});
    requestAnimationFrame(() => panes.forEach(fitPane));
  }
});
document.getElementById("files-refresh").addEventListener("click", () => refreshFiles([...treeExpanded]));
cwdSyncBtn.addEventListener("click", () => setCwdSync(!cwdSyncEnabled));
setCwdSync(cwdSyncEnabled, false);
document.getElementById("files-new-file").addEventListener("click", newFile);
document.getElementById("files-new-dir").addEventListener("click", newDir);
filesResizeEl.addEventListener("pointerdown", startFilesResize);
filesResizeEl.addEventListener("dblclick", () => setFilesWidth(300, true));
filesResizeEl.addEventListener("keydown", (ev) => {
  const delta = ev.key === "ArrowLeft" ? -16 : ev.key === "ArrowRight" ? 16 : 0;
  if (!delta) return;
  ev.preventDefault();
  setFilesWidth(filesWidth + delta, true);
});
setFilesWidth(filesWidth);

uploadBtn.addEventListener("click", () => uploadInput.click());
uprogCancel.addEventListener("click", () => {
  if (!uploader) return;
  uploader.cancelled = true;
  for (const xhr of uploader.xhrs) {
    try {
      xhr.abort();
    } catch (_) {}
  }
});
uploadInput.addEventListener("change", () => {
  uploadFiles(uploadInput.files);
  uploadInput.value = "";
});
filesEl.addEventListener("dragover", (ev) => {
  ev.preventDefault();
  filesEl.classList.add("drop");
});
filesEl.addEventListener("dragleave", () => filesEl.classList.remove("drop"));
filesEl.addEventListener("drop", (ev) => {
  ev.preventDefault();
  filesEl.classList.remove("drop");
  if (ev.dataTransfer && ev.dataTransfer.files.length) uploadFiles(ev.dataTransfer.files);
});
// 文件拖到终端/编辑器等区域时，浏览器默认会导航离开页面。
document.addEventListener("dragover", (ev) => {
  if (ev.dataTransfer && Array.from(ev.dataTransfer.types).includes("Files")) ev.preventDefault();
});
document.addEventListener("drop", (ev) => {
  if (ev.dataTransfer && Array.from(ev.dataTransfer.types).includes("Files")) ev.preventDefault();
});

let resizeQueued = false;
const ro = new ResizeObserver(() => {
  if (resizeQueued) return;
  resizeQueued = true;
  requestAnimationFrame(() => {
    resizeQueued = false;
    for (const p of panes) fitPane(p);
  });
});
ro.observe(workspace);

// 字体加载完成后重新适配终端和标签栏。
if (document.fonts && document.fonts.ready) {
  document.fonts.ready.then(() => {
    panes.forEach(fitPane);
    layoutTabs();
  });
}
document.addEventListener("visibilitychange", () => {
  if (!document.hidden) {
    panes.forEach((p) => {
      fitPane(p);
      flushOutput(p);
    });
    // 后台时心跳暂停；回到前台先确认连接还活着，半开的连接会被心跳关掉重连。
    for (const tab of tabs) {
      for (const pane of tab.panes) {
        pane.lastRx = Date.now();
        sendPing(pane);
      }
    }
    reconnectWaitingPanes();
  }
});

// Win+V 等系统面板关闭后焦点可能落在 body/按钮上。回到页面时，只要不是真实
// 输入框或编辑器，就把焦点还给终端，让 Ctrl+V 由 xterm 的原生 paste 处理。
window.addEventListener("focus", () => {
  if (!loginOverlay.hidden || !promptOverlay.hidden || !activePane) return;
  const el = document.activeElement;
  if (el instanceof Element && el.closest("input, textarea, [contenteditable='true']")) return;
  activePane.term.focus();
});

if (window.matchMedia && window.matchMedia("(max-width: 820px)").matches) {
  filesEl.hidden = true;
}

// 弹窗焦点陷阱：Tab 只在当前最上层弹窗内循环。
const modalStacks = [loginOverlay, sshOverlay, promptOverlay];
function activeModal() {
  for (let i = modalStacks.length - 1; i >= 0; i -= 1) {
    if (!modalStacks[i].hidden) return modalStacks[i];
  }
  return null;
}
document.addEventListener(
  "keydown",
  (ev) => {
    if (ev.key !== "Tab") return;
    const overlay = activeModal();
    if (!overlay) return;
    const list = [...overlay.querySelectorAll("button, input, select, textarea, a[href], [tabindex]")]
      .filter((el) => !el.disabled && el.tabIndex >= 0 && !el.hidden && el.offsetParent !== null);
    if (list.length === 0) {
      ev.preventDefault();
      return;
    }
    const first = list[0];
    const last = list[list.length - 1];
    const idx = list.indexOf(document.activeElement);
    if (ev.shiftKey) {
      if (idx <= 0) {
        ev.preventDefault();
        last.focus();
      }
    } else if (idx === -1 || idx === list.length - 1) {
      ev.preventDefault();
      first.focus();
    }
  },
  true
);
