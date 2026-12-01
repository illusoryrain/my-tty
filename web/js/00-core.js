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

  // 256 色输出不能继续用 xterm 的固定高饱和色，否则同一个“绿色”在
  // 16 色和 256 色下会变成两种颜色。按主题降低饱和度生成 240 个扩展色。
  function rgbToHsl(r, g, b) {
    r /= 255;
    g /= 255;
    b /= 255;
    const max = Math.max(r, g, b);
    const min = Math.min(r, g, b);
    const l = (max + min) / 2;
    if (max === min) return [0, 0, l];
    const d = max - min;
    const s = l > 0.5 ? d / (2 - max - min) : d / (max + min);
    let h;
    if (max === r) h = (g - b) / d + (g < b ? 6 : 0);
    else if (max === g) h = (b - r) / d + 2;
    else h = (r - g) / d + 4;
    return [h / 6, s, l];
  }

  function hslToHex(h, s, l) {
    const hue = (p, q, t) => {
      if (t < 0) t += 1;
      if (t > 1) t -= 1;
      if (t < 1 / 6) return p + (q - p) * 6 * t;
      if (t < 1 / 2) return q;
      if (t < 2 / 3) return p + (q - p) * (2 / 3 - t) * 6;
      return p;
    };
    const q = l < 0.5 ? l * (1 + s) : l + s - l * s;
    const p = 2 * l - q;
    const channels = [hue(p, q, h + 1 / 3), hue(p, q, h), hue(p, q, h - 1 / 3)];
    return "#" + channels.map((v) => Math.round(v * 255).toString(16).padStart(2, "0")).join("");
  }

  function mutedColor(r, g, b, saturation, maxLightness) {
    const [h, s, l] = rgbToHsl(r, g, b);
    return hslToHex(h, s * saturation, maxLightness === undefined ? l : Math.min(l, maxLightness));
  }

  function buildExtendedAnsi(saturation, maxLightness) {
    const levels = [0, 95, 135, 175, 215, 255];
    const out = [];
    for (const r of levels) {
      for (const g of levels) {
        for (const b of levels) out.push(mutedColor(r, g, b, saturation, maxLightness));
      }
    }
    for (let i = 0; i < 24; i++) {
      const v = 8 + i * 10;
      out.push(mutedColor(v, v, v, saturation, maxLightness));
    }
    return out;
  }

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
      extendedAnsi: buildExtendedAnsi(0.42, 0.58),
    },
    dark: {
      background: "#101319",
      foreground: "#c8cdd8",
      cursor: "#8ea3c0",
      cursorAccent: "#101319",
      selectionBackground: "#2b3444",
      black: "#1b1f27",
      red: "#c47a7a",
      green: "#86ad72",
      yellow: "#c2aa76",
      blue: "#7e9bc4",
      magenta: "#b08bb0",
      cyan: "#7fb0b0",
      white: "#c2c7d1",
      brightBlack: "#5c6472",
      brightRed: "#d99a9a",
      brightGreen: "#9ec48a",
      brightYellow: "#d6bf8a",
      brightBlue: "#98b4d9",
      brightMagenta: "#c9a3c9",
      brightCyan: "#97c7c7",
      brightWhite: "#e0e4ec",
      extendedAnsi: buildExtendedAnsi(0.45),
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

