(() => {
  "use strict";

  const MAX_PANES = 4;
  const MAX_TABS = 8;

  const workspace = document.getElementById("workspace");
  const tabStripEl = document.getElementById("tab-strip");
  const tabListEl = document.getElementById("tab-list");
  const tabMoreBtn = document.getElementById("tab-more");
  const tabMenuEl = document.getElementById("tab-menu");
  const tabAddBtn = document.getElementById("tab-add");
  const addPaneBtn = document.getElementById("add-pane");
  const filesBtn = document.getElementById("toggle-files");
  const filesEl = document.getElementById("files");
  const filesResizeEl = document.getElementById("files-resize");
  const cwdSyncBtn = document.getElementById("files-cwd-sync");
  const crumbEl = document.getElementById("crumb");
  const uploadBtn = document.getElementById("files-upload");
  const uploadInput = document.getElementById("upload-input");
  const fileList = document.getElementById("file-list");
  const noticeEl = document.getElementById("notice");
  const statusEl = document.getElementById("status");
  const hintEl = document.getElementById("hint");

  const themeBtn = document.getElementById("toggle-theme");
  const logoutBtn = document.getElementById("logout");
  const loginOverlay = document.getElementById("login-overlay");
  const loginForm = document.getElementById("login-form");
  const loginPassword = document.getElementById("login-password");
  const loginError = document.getElementById("login-error");
  const loginSubmit = document.getElementById("login-submit");
  const promptOverlay = document.getElementById("prompt-overlay");
  const promptForm = document.getElementById("prompt-form");
  const promptTitle = document.getElementById("prompt-title");
  const promptInput = document.getElementById("prompt-input");
  const promptError = document.getElementById("prompt-error");
  const promptCancel = document.getElementById("prompt-cancel");
  const promptOk = document.getElementById("prompt-ok");
  const promptMessage = document.getElementById("prompt-message");
  const findBar = document.getElementById("find-bar");
  const findInput = document.getElementById("find-input");
  const findCount = document.getElementById("find-count");
  const interruptBtn = document.getElementById("send-interrupt");
  const fontDecBtn = document.getElementById("font-dec");
  const fontIncBtn = document.getElementById("font-inc");
  const keysBar = document.getElementById("keys");
  const uploadProgress = document.getElementById("upload-progress");
  const uprogFill = document.getElementById("uprog-fill");
  const uprogText = document.getElementById("uprog-text");
  const uprogCancel = document.getElementById("uprog-cancel");

  const scheme = location.protocol === "https:" ? "wss:" : "ws:";
  const wsBase = `${scheme}//${location.host}/ws`;

  // 触摸设备把可打印字符统一交给浏览器的 input 事件：xterm 的 keydown/keypress
  // 和 input 各发一次，是手机端 ls → llss 的根因。桌面（细指针）完全不受影响。
  const coarsePointer =
    typeof window.matchMedia === "function" &&
    window.matchMedia("(pointer: coarse)").matches;

  // localStorage 在隐私模式、禁用站点数据或配额满时会抛异常；偏好设置
  // 只是锦上添花，读写失败一律当作“没有存过”，绝不能让页面启动失败。
  const store = {
    get(key) {
      try {
        return localStorage.getItem(key);
      } catch (_) {
        return null;
      }
    },
    set(key, value) {
      try {
        localStorage.setItem(key, value);
      } catch (_) {}
    },
  };

  // 浅色是默认主题；只有明确选过深色才记住深色。
  const terminalThemes = {
    light: {
      background: "#fbfaf8",
      foreground: "#33373c",
      cursor: "#5b7185",
      cursorAccent: "#fbfaf8",
      selectionBackground: "#dbe4eb",
      black: "#2b2f34",
      red: "#9a5a5a",
      green: "#587552",
      yellow: "#7a643b",
      blue: "#526b82",
      magenta: "#755a75",
      cyan: "#4f7373",
      // 浅色终端里 white/brightWhite 必须压暗：TUI 常用白色前景和
      // bright 系列做语法/状态高亮，保留浅色会直接在浅底上消失。
      white: "#7a8087",
      brightBlack: "#666b72",
      brightRed: "#8f4f4f",
      brightGreen: "#4f6b4a",
      brightYellow: "#6f5b35",
      brightBlue: "#4a627a",
      brightMagenta: "#6a4f6a",
      brightCyan: "#446666",
      brightWhite: "#555a60",
    },
    dark: {
      background: "#101319",
      foreground: "#c8cdd8",
      cursor: "#8ea3c0",
      cursorAccent: "#101319",
      selectionBackground: "#2b3444",
      black: "#191d25",
      red: "#c18d92",
      green: "#9fb392",
      yellow: "#c2b18c",
      blue: "#8ba1bf",
      magenta: "#b09eb4",
      cyan: "#8fafb2",
      white: "#c2c7d1",
      brightBlack: "#4a5262",
      brightRed: "#d0a0a5",
      brightGreen: "#b2c5a6",
      brightYellow: "#d3c39f",
      brightBlue: "#a3b7d1",
      brightMagenta: "#c2b1c5",
      brightCyan: "#a2c0c2",
      brightWhite: "#e0e4ec",
    },
  };
  let theme = store.get("myttty.theme") === "dark" ? "dark" : "light";
  let terminalTheme = terminalThemes[theme];
  const schemeMeta = document.querySelector('meta[name="color-scheme"]');
  document.documentElement.dataset.theme = theme;

  function setTheme(next, persist = true) {
    theme = next === "dark" ? "dark" : "light";
    terminalTheme = terminalThemes[theme];
    document.documentElement.dataset.theme = theme;
    if (schemeMeta) schemeMeta.content = theme;
    for (const tab of tabs) {
      for (const pane of tab.panes) {
        if (pane.term) pane.term.options.theme = terminalTheme;
      }
    }
    if (themeBtn) {
      const light = theme === "light";
      themeBtn.title = light ? "切换主题：当前浅色" : "切换主题：当前深色";
      themeBtn.setAttribute("aria-pressed", light ? "true" : "false");
    }
    if (persist) store.set("myttty.theme", theme);
  }

  // 每个标签页有自己的 pane 数组；`panes` 始终指向当前标签页的数组。
  const tabs = [];
  let activeTab = null;
  let tabSeq = 0;
  let panes = [];
  let activePane = null;
  let currentDir = "";
  const treeExpanded = new Set([""]);
  const treeChildren = new Map();
  const treeLoading = new Set();
  /// 正在加载的目录 -> 该次加载的 Promise；同一目录被同时点开时只发一个请求，
  /// 并且调用方（例如 applyDir）能等它真正结束再判断成功与否。
  const treeLoads = new Map();
  let treeRootError = false;
  let cwdSyncEnabled = store.get("myttty.cwdSync") !== "0";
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
  let started = false;
  let fontsize = clampFont(parseInt(store.get("myttty.fontsize") || "14", 10) || 14);
  let splitX = parseFloat(store.get("myttty.splitX") || "0.5") || 0.5;
  let splitY = parseFloat(store.get("myttty.splitY") || "0.5") || 0.5;
  let filesWidth = parseInt(store.get("myttty.filesWidth") || "300", 10);
  if (!Number.isFinite(filesWidth)) filesWidth = 300;
  let uploader = null; // { xhr, url, cancelled }

  function clampFont(n) {
    return Math.min(24, Math.max(10, n));
  }

