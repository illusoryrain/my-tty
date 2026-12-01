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

  // 深色是默认主题；只有明确选过浅色才记住浅色。
  const terminalThemes = {
    light: {
      background: "#fbfaf8",
      foreground: "#33373c",
      cursor: "#0969da",
      cursorAccent: "#fbfaf8",
      selectionBackground: "#dbe4eb",
      black: "#24292f",
      red: "#cf222e",
      green: "#116329",
      yellow: "#4d2d00",
      blue: "#0969da",
      magenta: "#8250df",
      cyan: "#1b7c83",
      white: "#6e7781",
      brightBlack: "#57606a",
      brightRed: "#a40e26",
      brightGreen: "#1a7f37",
      brightYellow: "#633c01",
      brightBlue: "#218bff",
      brightMagenta: "#a475f9",
      brightCyan: "#3192aa",
      brightWhite: "#8c959f",
    },
    dark: {
      background: "#101319",
      foreground: "#c8cdd8",
      cursor: "#58a6ff",
      cursorAccent: "#101319",
      selectionBackground: "#2b3444",
      black: "#484f58",
      red: "#ff7b72",
      green: "#3fb950",
      yellow: "#d29922",
      blue: "#58a6ff",
      magenta: "#bc8cff",
      cyan: "#39c5cf",
      white: "#b1bac4",
      brightBlack: "#6e7681",
      brightRed: "#ffa198",
      brightGreen: "#56d364",
      brightYellow: "#e3b341",
      brightBlue: "#79c0ff",
      brightMagenta: "#d2a8ff",
      brightCyan: "#56d4dd",
      brightWhite: "#f0f6fc",
    },
  };
  let theme = store.get("myttty.theme") === "light" ? "light" : "dark";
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
        if (!pane.term) continue;
        pane.term.options.theme = terminalTheme;
        pane.term.options.minimumContrastRatio = theme === "light" ? 4.5 : 1;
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

