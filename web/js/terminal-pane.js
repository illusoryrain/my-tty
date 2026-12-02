import { MAX_PANES, clampFont, coarsePointer, findBar, interruptBtn, keysBar, statusEl, store } from "./app-state.js";
import { started } from "./authentication.js";
import { copyText } from "./clipboard.js";
import { cwdSyncEnabled, syncFilesToCwd } from "./file-browser.js";
import { fitPane, layout } from "./pane-layout.js";
import { activateTab, activeTab, tabs } from "./tab-bar.js";
import { connectPane, sendInput, sendResize, stopHeartbeat } from "./terminal-connection.js";
import { closeFind, openFind, runFind } from "./terminal-search.js";
import { currentMinContrast, currentTerminalTheme, theme } from "./theme.js";

export let panes = [];
export let activePane = null;
// 终端内悬浮状态栏的位置（0..1，按可移动空间归一化），所有分屏共用。
let paneBarPos = (() => {
  try {
    const v = JSON.parse(store.get("myttty.paneBar") || "null");
    if (!v || !Number.isFinite(v.x) || !Number.isFinite(v.y)) return { x: 1, y: 0 };
    return { x: Math.min(1, Math.max(0, v.x)), y: Math.min(1, Math.max(0, v.y)) };
  } catch (_) {
    return { x: 1, y: 0 };
  }
})();
export let fontsize = clampFont(parseInt(store.get("myttty.fontsize") || "14", 10) || 14);

/// 切标签时由 tab-bar 调用：只在这里改 panes/activePane。
export function switchPanes(tab) {
  panes = tab ? tab.panes : [];
  activePane = tab
    ? tab.activePane && tab.panes.includes(tab.activePane)
      ? tab.activePane
      : tab.panes[tab.panes.length - 1] || null
    : null;
}

export function captureActivePane(tab) {
  if (tab && tab.kind === "terminal") tab.activePane = activePane;
}

/// 恢复保存的标签页时使用：按索引取回 activePane，越界或未保存时落到最后一个分屏。
export function restoreActivePane(tab, index) {
  if (!tab) return;
  const i = Number.isInteger(index) ? index : tab.panes.length - 1;
  tab.activePane = tab.panes[Math.min(Math.max(i, 0), tab.panes.length - 1)] || null;
}

export function clearPanes() {
  panes = [];
  activePane = null;
}

export function createPane(initialSession = "", tab = activeTab) {
  if (!tab || tab.panes.length >= MAX_PANES) return;

  const el = document.createElement("section");
  el.className = "pane";
  el.innerHTML = `
    <div class="pane-bar">
      <span class="pane-grip" title="拖动调整位置" aria-hidden="true"></span>
      <span class="pane-dot"></span>
      <span class="pane-status">连接中…</span>
      <button class="pane-close" type="button" title="关闭此分屏" aria-label="关闭此分屏"><svg class="ico" viewBox="0 0 16 16" aria-hidden="true"><path d="M4 4l8 8"/><path d="M12 4l-8 8"/></svg></button>
    </div>
    <div class="pane-term"></div>`;
  tab.el.appendChild(el);

  const termEl = el.querySelector(".pane-term");
  const bar = el.querySelector(".pane-bar");
  const status = el.querySelector(".pane-status");
  const dot = el.querySelector(".pane-dot");

  const term = new Terminal({
    cursorBlink: true,
    cursorStyle: "block",
    fontFamily:
      '"JetBrains Mono", ui-monospace, SFMono-Regular, Menlo, Consolas, "Liberation Mono", monospace',
    fontSize: fontsize,
    scrollback: 5000,
    allowProposedApi: false,
    macOptionIsMeta: true,
    minimumContrastRatio: currentMinContrast(),
    theme: currentTerminalTheme(),
  });
  const fit = new FitAddon.FitAddon();
  term.loadAddon(fit);
  const search = new SearchAddon.SearchAddon();
  term.loadAddon(search);
  term.loadAddon(new WebLinksAddon.WebLinksAddon());
  term.open(termEl);

  // xterm 的 DOM renderer 把 .xterm-screen 和 .xterm-viewport 放在同一层，
  // 触摸落在 screen 上不会滚动 viewport。把单指纵向拖动换算成 scrollLines。
  let touchY = 0;
  let touchScrolling = false;
  termEl.addEventListener(
    "touchstart",
    (ev) => {
      touchScrolling = false;
      if (ev.touches.length === 1) touchY = ev.touches[0].clientY;
    },
    { passive: true }
  );
  termEl.addEventListener(
    "touchmove",
    (ev) => {
      if (ev.touches.length !== 1) return;
      const screen = termEl.querySelector(".xterm-screen");
      const cell = screen && term.rows ? screen.getBoundingClientRect().height / term.rows : 0;
      if (!cell) return;
      const y = ev.touches[0].clientY;
      if (!touchScrolling) {
        if (Math.abs(y - touchY) < 4) return;
        touchScrolling = true;
      }
      const lines = Math.trunc((touchY - y) / cell);
      if (lines === 0) return;
      term.scrollLines(lines);
      touchY -= lines * cell;
      ev.preventDefault();
    },
    { passive: false }
  );

  // xterm 6.0 用 _keyDownSeen 去重：composed 的 insertText 只要该标记为真
  // 就会被忽略。Safari/输入法会出现 keydown 是 229/Process、字符只能靠随后的
  // input 送达；移动端浏览器又可能在 keydown/keypress 已经发出字符后，再派发
  // 一次 composed insertText——无条件清标记会让同一个字符发两遍（ls → llss）。
  //
  // 不猜“哪个键发出了字符”，而是记录 xterm 在键盘事件里实际发出的数据：
  // 只有 input 的数据与刚才键盘路径发出的不一致时，才清标记让 input 补发。
  // xterm 的 keydown/keypress/input 以及 229 keydown 额外安排的 textarea
  // 差分发送都会经过 term.onData，可据此判断这个字符是否已经发过。
  const helperTextarea = term.textarea;
  if (helperTextarea && term._core) {
    let keyEventActive = false;
    let sentThisKeyEvent = false;
    let lastKeySent = null;
    let lastKeySentAt = 0;
    let swallowInput = false;
    let lastBeforeInputData = null;
    let lastBeforeInputAt = 0;
    let imeKeyDownAt = 0;
    let pendingIME = null;
    let lastSentData = null;
    let lastSentAt = 0;

    term.onData((data) => {
      lastSentData = data;
      lastSentAt = performance.now();
      if (!keyEventActive) return;
      sentThisKeyEvent = true;
      lastKeySent = data;
      lastKeySentAt = lastSentAt;
    });

    const beginKey = (event) => {
      if (event.type === "keydown") {
        imeKeyDownAt = event.keyCode === 229 ? performance.now() : 0;
      }
      keyEventActive = true;
      sentThisKeyEvent = false;
    };
    const endKey = (event) => {
      keyEventActive = false;
      // keydown 已经发过字符时压掉紧随其后的 keypress，避免第二条键盘路径重复。
      if (event.type === "keydown" && sentThisKeyEvent) {
        term._core._keyDownHandled = true;
      }
    };

    const letInputThrough = (event) => {
      if (event.target !== helperTextarea) return;
      if (!event.data) return;
      if (event.inputType !== "insertText" || event.isComposing) return;

      const now = performance.now();
      const data = event.data;

      if (event.type === "beforeinput") {
        lastBeforeInputData = data;
        lastBeforeInputAt = now;
      } else if (
        pendingIME &&
        pendingIME.data === data &&
        now - pendingIME.at < 100
      ) {
        // beforeinput 已决定走 textarea 差分发送，这次 input 必须挡住：有些
        // 设备（keyup 先于 input、input 非 composed）会让 xterm 的 _inputEvent
        // 抢在差分之前再发一次，l 就变成 ll。兜底已在 beforeinput 里排好。
        pendingIME = null;
        term._core._keyDownSeen = true;
        event.stopPropagation();
        return;
      } else if (lastBeforeInputData === data && now - lastBeforeInputAt < 100) {
        // 同一个数据已经由 beforeinput 处理过，input 只做兜底，不能重复决定。
        lastBeforeInputData = null;
        return;
      }

      const imeAt = imeKeyDownAt;
      if (imeAt && now - imeAt < 500) {
        // 软键盘的 229 keydown 会让 xterm 在 keydown 里为 textarea 的后续变化
        // 安排一次差分发送。吞掉这次 input，让差分成为唯一发送者；差分定时器
        // 比这里先注册，它已经发过就不再补发。若 input 晚于差分触发、差分没
        // 东西可发，由下面的兜底补发，保证字符不丢。
        imeKeyDownAt = 0;
        term._core._keyDownSeen = true;
        event.stopPropagation();
        if (event.type === "beforeinput") pendingIME = { data, at: now };
        setTimeout(() => {
          if (lastSentData === data && lastSentAt >= imeAt) return;
          sendInput(pane, data);
        }, 0);
        return;
      }

      keyEventActive = false;
      const alreadySent =
        lastKeySent !== null &&
        event.data === lastKeySent &&
        now - lastKeySentAt < 500;
      lastKeySent = null;

      if (alreadySent) {
        // 键盘路径已经发过：阻止 input 再发一次。极少数移动浏览器即使取消
        // beforeinput 仍会派发 input，下面的捕获监听会把它挡住。
        if (event.cancelable) event.preventDefault();
        swallowInput = true;
        setTimeout(() => {
          swallowInput = false;
        }, 0);
        return;
      }
      term._core._keyDownSeen = false;
    };

    const swallowIfNeeded = (event) => {
      if (!swallowInput) return;
      swallowInput = false;
      event.stopPropagation();
    };

    termEl.addEventListener("keydown", beginKey, true);
    termEl.addEventListener("keypress", beginKey, true);
    // endKey 必须挂在 textarea 本身且用捕获阶段：xterm 处理 Enter 等键时会
    // stopPropagation()，挂在上层冒泡阶段收不到；同阶段的捕获监听仍会执行。
    helperTextarea.addEventListener("keydown", endKey, true);
    helperTextarea.addEventListener("keypress", endKey, true);
    // beforeinput 是最早的时机；input 捕获阶段始终保留兜底（在 xterm 自己的
    // textarea 监听器之前执行），并用 lastBeforeInputData 避免同一事件处理两次。
    if ("onbeforeinput" in helperTextarea) {
      helperTextarea.addEventListener("beforeinput", letInputThrough);
    }
    termEl.addEventListener("input", letInputThrough, true);
    termEl.addEventListener("input", swallowIfNeeded, true);

    // 排查用：URL 加 ?debug-input=1 时把原始事件打到控制台，默认不输出。
    if (new URLSearchParams(location.search).has("debug-input")) {
      const types = [
        "keydown",
        "keypress",
        "beforeinput",
        "input",
        "compositionstart",
        "compositionend",
      ];
      for (const type of types) {
        helperTextarea.addEventListener(
          type,
          (event) => {
            console.log("[my-tty input]", type, {
              key: event.key,
              code: event.code,
              keyCode: event.keyCode,
              charCode: event.charCode,
              data: event.data,
              inputType: event.inputType,
              composed: event.composed,
              isComposing: event.isComposing,
            });
          },
          true
        );
      }
    }
  }

  const pane = {
    el,
    tab,
    termEl,
    term,
    fit,
    search,
    bar,
    status,
    dot,
    sessionId: initialSession,
    offset: 0,
    cwd: null,
    ws: null,
    alive: false,
    opens: 0,
    reconnect: null,
    // 心跳/自动重连状态。
    lastRx: 0,
    hbTimer: null,
    retryTimer: null,
    retryAttempt: 0,
    retryable: true,
    authStopped: false,
    // 终端输出写队列：xterm 还在解析上一批时到达的帧先攒起来，下一批合成一次 write。
    outQueue: [],
    outQueued: 0,
    dropping: false,
    outWriting: false,
  };
  tab.panes.push(pane);
  tab.activePane = pane;
  if (tab === activeTab) panes = tab.panes;

  term.attachCustomKeyEventHandler((event) => handleTermKey(event, pane));
  term.onData((data) => sendInput(pane, data));
  term.onResize(() => sendResize(pane));

  el.addEventListener("mousedown", (ev) => {
    // 拖动悬浮状态栏时不要把焦点打到终端上（移动端会弹出软键盘）。
    if (ev.target.closest(".pane-bar")) return;
    focusPane(pane);
  });
  termEl.addEventListener("focusin", () => focusPane(pane));
  el.querySelector(".pane-close").addEventListener("click", (ev) => {
    ev.stopPropagation();
    removePane(pane);
  });
  el.querySelector(".pane-grip").addEventListener("pointerdown", (ev) => startPaneBarDrag(ev, pane));
  status.addEventListener("click", () => {
    if (!pane.alive && pane.reconnect) pane.reconnect();
  });

  connectPane(pane);
  layout(tab);
  if (tab === activeTab) focusPane(pane);
  requestAnimationFrame(() => positionPaneBar(pane));
  saveSessions();
}

function focusPane(pane) {
  if (!pane) return;
  if (pane.tab && pane.tab !== activeTab) activateTab(pane.tab);
  activePane = pane;
  if (pane.tab) pane.tab.activePane = pane;
  for (const p of panes) p.el.classList.toggle("active", p === pane);
  if (cwdSyncEnabled && pane.cwd) syncFilesToCwd(pane.cwd);
  pane.term.focus();
}

export function removePane(pane, respawn = true) {
  const tab = pane.tab;
  const list = tab ? tab.panes : panes;
  const idx = list.indexOf(pane);
  if (idx === -1) return;
  pane.retryable = false;
  stopHeartbeat(pane);
  if (pane.retryTimer) {
    clearTimeout(pane.retryTimer);
    pane.retryTimer = null;
  }
  if (pane.ws) {
    // 显式关闭分屏 = 结束这个会话；页面刷新/断网不会发这条消息。
    try {
      if (pane.ws.readyState === WebSocket.OPEN) {
        pane.ws.send(JSON.stringify({ t: "close" }));
      }
    } catch (_) {}
    try {
      pane.ws.close();
    } catch (_) {}
    pane.ws = null;
  }
  pane.term.dispose();
  pane.el.remove();
  list.splice(idx, 1);

  if (tab && tab.activePane === pane) tab.activePane = null;
  if (tab === activeTab && activePane === pane) {
    activePane = list[Math.min(idx, list.length - 1)] || null;
    if (tab) tab.activePane = activePane;
    if (activePane) focusPane(activePane);
    else for (const p of panes) p.el.classList.remove("active");
  }

  pane.sessionId = "";
  saveSessions();
  if (list.length === 0) {
    if (respawn && started && tab) createPane("", tab);
  } else if (tab === activeTab) {
    layout(tab);
  }
  if (tab === activeTab) updateSummary();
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
        })),
      })
    );
  } catch (_) {}
}

export function markAuthStopped() {
  for (const t of tabs) for (const p of t.panes) p.authStopped = true;
}
export function positionPaneBar(pane) {
  const bar = pane.bar;
  if (!bar || !pane.el.isConnected) return;
  const w = pane.el.clientWidth;
  const h = pane.el.clientHeight;
  const bw = bar.offsetWidth;
  const bh = bar.offsetHeight;
  if (!w || !h || !bw || !bh) return;
  // 状态栏位置按“可移动空间”归一化（0..1），窗口/分屏尺寸变化后仍然成立。
  const maxX = Math.max(0, w - bw - 6);
  const maxY = Math.max(0, h - bh - 6);
  const x = Math.min(maxX, Math.max(0, paneBarPos.x * maxX));
  const y = Math.min(maxY, Math.max(0, paneBarPos.y * maxY));
  bar.style.left = `${Math.round(x)}px`;
  bar.style.top = `${Math.round(y)}px`;
  bar.style.right = "auto";
}

function startPaneBarDrag(ev, pane) {
  if (ev.button !== 0 || !pane.bar) return;
  // 触摸布局里状态栏固定在 pane 顶部（position: static），不需要也不能拖。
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

export function setPaneStatus(pane, text, kind) {
  pane.status.textContent = text;
  pane.status.className = `pane-status ${kind || ""}`;
  pane.dot.className = `pane-dot ${kind || ""}`;
  // 悬浮标题栏默认隐藏；出错时常驻，方便点击重连/关闭。
  pane.bar.classList.toggle("attention", kind === "error");
  positionPaneBar(pane);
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
    statusEl.textContent = ed ? (ed.dirty ? `${ed.name} · 未保存` : ed.name) : "文件";
    statusEl.title = ed ? ed.path : "";
    statusEl.className = ed && ed.dirty ? "pending" : "";
    return;
  }
  keysBar.hidden = false;
  interruptBtn.disabled = false;
  const total = panes.length;
  const alive = panes.filter((p) => p.alive).length;
  // 全部正常时只显示“已连接”；只有分屏掉线时才显示 alive/total，
  // 避免出现 1/1、2/2 这种没有信息量的分数。
  statusEl.textContent =
    total === 0 ? "无会话" : alive === total ? "已连接" : `${alive}/${total} 已连接`;
  statusEl.title = statusEl.textContent;
  statusEl.className = alive === total && total > 0 ? "ok" : total ? "pending" : "";
}

function consumeKey(event) {
  event.preventDefault();
  event.stopPropagation();
}

// 可打印字符（不含 Ctrl/Alt/Meta、组合输入和功能键）。
function isPrintableKeyEvent(event) {
  if (event.ctrlKey || event.altKey || event.metaKey) return false;
  if (event.isComposing || event.keyCode === 229) return false;
  if (event.key && event.key.length === 1) return true;
  const code = event.keyCode || event.charCode;
  return (
    (code >= 48 && code <= 57) ||
    (code >= 65 && code <= 90) ||
    (code >= 97 && code <= 122) ||
    code === 32
  );
}

// 复制/粘贴只处理 Ctrl（Linux/Windows）：
//   Ctrl+C  有选区 → 复制；没有选区 → 原样交给 shell（SIGINT）
//   Ctrl+Insert / Ctrl+Shift+C → 复制（后者挡掉 Chrome 的 DevTools 快捷键）
//   Ctrl+V / Ctrl+Shift+V / Shift+Insert → 不拦，交给浏览器原生 paste 事件，
//   xterm 自己处理 bracketed paste，也不需要 clipboard-read 权限。
// macOS 的 Cmd+C / Cmd+V 不在这里处理：xterm 本来就不会拦截它们，浏览器的
// 原生 copy/paste 事件会照常触发，由 xterm 自己完成复制和粘贴。
function handleTermKey(event, pane) {
  // 触摸设备：可打印字符只走 input 路径；keydown/keypress 交给浏览器默认行为
  // 产生 input，避免 xterm 在键盘事件里先发一次、input 再发一次。
  if (coarsePointer && event.type !== "keyup" && isPrintableKeyEvent(event)) {
    return false;
  }
  if (event.type !== "keydown") return true;
  if (event.key === "Escape" && !findBar.hidden) {
    closeFind();
    return false;
  }

  // 系统注入的快捷键可能没有 event.code，用 key/keyCode 兜底识别。
  const key = event.key && event.key.toLowerCase();
  const isC = event.code === "KeyC" || key === "c" || event.keyCode === 67;
  const isInsert = event.code === "Insert" || key === "insert" || event.keyCode === 45;

  // Ctrl+C / Ctrl+Insert / Ctrl+Shift+C 共用一个复制入口。
  // Ctrl+C 无选区时交回 xterm，正常发送 SIGINT。
  if (event.ctrlKey && !event.altKey && (isC || isInsert)) {
    const explicit = isInsert || event.shiftKey;
    const selection = pane.term.getSelection();
    if (!explicit && !selection) return true;
    consumeKey(event);
    // 写成功才清选区；失败保留，下一次可以重试。
    if (copyText(selection)) pane.term.clearSelection();
    return false;
  }

  // 粘贴交回浏览器原生 paste；系统注入的 Ctrl+V 可能没有 code，也要识别。
  if (event.ctrlKey && (event.code === "KeyV" || key === "v" || event.keyCode === 86)) return false;
  if (event.shiftKey && !event.ctrlKey && !event.altKey && isInsert) return false;

  if (event.ctrlKey && event.shiftKey && event.code === "KeyF") {
    consumeKey(event);
    openFind();
    return false;
  }
  if (event.key === "F3") {
    consumeKey(event);
    if (findBar.hidden) openFind();
    else runFind(event.shiftKey, false);
    return false;
  }
  return true;
}

export function setFontSize(next) {
  fontsize = clampFont(next);
  store.set("myttty.fontsize", String(fontsize));
  for (const tab of tabs) {
    for (const p of tab.panes) {
      p.term.options.fontSize = fontsize;
      if (tab === activeTab) fitPane(p);
    }
  }
}
