// 全站文案翻译：默认中文；英文由浏览器语言或 ?lang=en / localStorage 触发。
// 中文原文作为 msgid；模板占位符统一写成 {0}、{1}。
const messages = {
  "无结果": "No results",
  "连接中…": "Connecting…",
  "拖动调整位置": "Drag to move",
  "搜索当前分屏": "Search this pane",
  "搜索": "Search",
  "上一个": "Previous",
  "下一个": "Next",
  "关闭搜索": "Close search",
  "关闭此分屏": "Close this pane",
  "xterm.js 未加载": "xterm.js failed to load",
  "远程 {0}": "Remote {0}",
  "目录跟随：开（点击关闭）": "Follow cwd: on (click to disable)",
  "目录跟随：关（点击开启）": "Follow cwd: off (click to enable)",
  "目录已不存在: {0}": "Directory no longer exists: {0}",
  "列目录失败: {0}": "Failed to list directory: {0}",
  "部分目录条目过多，仅显示前 1 万项": "Some directories have too many entries; showing only the first 10,000",
  "目录 {0} 条目过多，仅显示前 1 万项": "Directory {0} has too many entries; showing only the first 10,000",
  "无法读取目录": "Unable to read directory",
  "加载中…": "Loading…",
  "（空目录）": "(empty directory)",
  "（未加载）": "(not loaded)",
  "折叠": "Collapse",
  "展开": "Expand",
  "下载目录（tar）": "Download directory (tar)",
  "下载": "Download",
  "重命名": "Rename",
  "删除": "Delete",
  "删除主机": "Delete host",
  "删除 {0}？": "Delete {0}?",
  "主机已不存在。": "Host no longer exists.",
  "删除失败（HTTP {0}）。": "Delete failed (HTTP {0}).",
  "删除失败，请检查网络。": "Delete failed. Check your network.",
  "登录已失效，请刷新页面后重试。": "Session expired. Refresh the page and try again.",
  "读取 ~/.ssh/config 失败（HTTP {0}）。": "Failed to read ~/.ssh/config (HTTP {0}).",
  "读取 ~/.ssh/config 失败，请检查网络。": "Failed to read ~/.ssh/config. Check your network.",
  "添加连接": "Add connection",
  "连接到 {0}": "Connect to {0}",
  "请输入主机。": "Enter a host.",
  "主机、用户或端口不合法。": "Invalid host, user, or port.",
  "该主机已存在。": "Host already exists.",
  "写入 ~/.ssh/config 失败。": "Failed to write ~/.ssh/config.",
  "保存失败，请检查网络。": "Save failed. Check your network.",
  "请输入密码。": "Enter a password.",
  "正在测试连接…": "Testing connection…",
  "测试失败（HTTP {0}）。": "Test failed (HTTP {0}).",
  "连接成功": "Connection succeeded",
  "连接失败。": "Connection failed.",
  "测试失败，请检查网络。": "Test failed. Check your network.",
  "保存 (Ctrl+S)": "Save (Ctrl+S)",
  "保存": "Save",
  "未保存的修改": "Unsaved changes",
  "打开失败: {0}": "Open failed: {0}",
  "{0} 字节 · 未修改": "{0} bytes · unchanged",
  "没有修改": "No changes",
  "{0} 字节 · 已保存": "{0} bytes · saved",
  "已保存 {0}": "Saved {0}",
  "文件元数据无法安全保留": "File metadata cannot be preserved safely",
  "该文件有硬链接，或属主/扩展属性无法保留，编辑器不能安全覆盖": "This file has hard links, or its owner/extended attributes cannot be preserved; the editor cannot overwrite it safely",
  "文件已在别处被修改": "File was modified elsewhere",
  "{0} 在打开之后被其他程序改过（或已被删除）。覆盖会丢掉那些修改。": "{0} was changed by another program (or deleted) after it was opened. Overwriting will lose those changes.",
  "仍然覆盖": "Overwrite anyway",
  "保存失败: {0}": "Save failed: {0}",
  "左右拖动或方向键调整": "Drag left/right or use arrow keys",
  "上下拖动或方向键调整": "Drag up/down or use arrow keys",
  "登录已失效，请重新登录": "Session expired. Please sign in again.",
  "远程会话已失效（点击重连）": "Remote session expired (click to reconnect)",
  "已连接": "Connected",
  "警告：{0} 的主机密钥已变化。\n新指纹：{1}\n继续可能连到冒充的服务器。": "Warning: the host key for {0} has changed.\nNew fingerprint: {1}\nContinuing may connect to an impersonating server.",
  "首次连接 {0}\n指纹：{1}": "First connection to {0}\nFingerprint: {1}",
  "确认主机密钥": "Confirm host key",
  "仍然信任": "Trust anyway",
  "信任并连接": "Trust and connect",
  "已拒绝主机密钥": "Host key rejected",
  "SSH 认证": "SSH authentication",
  "设置新密码": "Set new password",
  "密码已过期，请输入新密码": "Password expired; enter a new password",
  "再次输入新密码": "Re-enter new password",
  "两次输入的新密码不一致": "The new passwords do not match",
  "私钥口令": "Private key passphrase",
  "跳板机 SSH 密码": "Jump host SSH password",
  "SSH 密码": "SSH password",
  "输入跳板机 {0} 的密码": "Enter password for jump host {0}",
  "输入 {0} 的密码": "Enter password for {0}",
  "请输入密码": "Enter password",
  "已连接 · 原会话已失效": "Connected · previous session expired",
  "缓冲区已满，丢弃了 {0} 字节历史输出": "Output buffer full; dropped {0} bytes of scrollback",
  "Shell 已退出（点击重连）": "Shell exited (click to reconnect)",
  "Shell 已退出（退出码 {0}，点击重连）": "Shell exited with code {0} (click to reconnect)",
  "会话数已满（点击重试）": "Session limit reached (click to retry)",
  "会话正忙（点击重试）": "Session busy (click to retry)",
  "服务器没有可用的 ssh（点击重试）": "No SSH available on server (click to retry)",
  "SSH 算法不兼容（服务器版本过旧）": "Incompatible SSH algorithms (server too old)",
  "远程通道打开失败（服务器可能未启用 SFTP/PTY）": "Failed to open remote channel (server may not enable SFTP/PTY)",
  "SSH 启动失败（点击重试）": "SSH startup failed (click to retry)",
  "已拒绝主机密钥（点击重试）": "Host key rejected (click to retry)",
  "SSH 认证失败（点击重试）": "SSH authentication failed (click to retry)",
  "SSH 连接失败（点击重试）": "SSH connection failed (click to retry)",
  "SSH 配置包含不支持的选项（点击重试）": "SSH config contains unsupported options (click to retry)",
  "终端启动失败（点击重试）": "Terminal failed to start (click to retry)",
  "登录已失效（点击重试）": "Session expired (click to retry)",
  "会话异常（点击重连）": "Session error (click to reconnect)",
  "已被其他窗口接管（点击重连）": "Taken over by another window (click to reconnect)",
  "已断开（点击重连）": "Disconnected (click to reconnect)",
  "连接被拒绝": "Connection refused",
  "输出过快，正在重连": "Output too fast; reconnecting",
  "已断开，正在重连…": "Disconnected; reconnecting…",
  "确定": "OK",
  "不能为空": "Cannot be empty",
  "名字不能为空": "Name cannot be empty",
  "切换主题：当前浅色": "Switch theme: currently light",
  "切换主题：当前深色": "Switch theme: currently dark",
  "{0} · 未保存": "{0} · Unsaved",
  "文件": "File",
  "无会话": "No sessions",
  "{0}/{1} 已连接": "{0}/{1} connected",
  "重命名失败: 目标目录不是空的": "Rename failed: target directory is not empty",
  "重命名失败: 不能跨文件系统移动": "Rename failed: cannot move across filesystems",
  "重命名失败: {0}": "Rename failed: {0}",
  "目标已存在": "Target already exists",
  "{0} 已存在，要覆盖吗？": "{0} already exists. Overwrite?",
  "覆盖": "Overwrite",
  "此操作不可撤销。": "This action cannot be undone.",
  "删除失败: {0}": "Delete failed: {0}",
  "新建文件": "New file",
  "新建失败: {0}": "Create failed: {0}",
  "文件已存在": "File already exists",
  "新建目录": "New directory",
  "新建目录失败: {0}": "Create directory failed: {0}",
  "远程目录暂不支持打包下载，请进入目录后逐个下载": "Remote directories cannot be archived yet; enter the directory and download files individually",
  "已有一个上传任务在进行": "An upload is already in progress",
  "准备上传…": "Preparing upload…",
  "{0} 超过 64 MiB 上限": "{0} exceeds the 64 MiB limit",
  "上传 {0} 失败: {1}": "Upload {0} failed: {1}",
  "上传已取消": "Upload canceled",
  "已上传 {0} 个文件": "Uploaded {0} files",
  "上传完成 {0} 个，失败 {1} 个": "Upload complete: {0} succeeded, {1} failed",
  "关闭标签页": "Close tab",
  "还有 {0} 个标签页": "{0} more tabs",
  "终端 {0}": "Terminal {0}",
  "放弃未保存的修改？": "Discard unsaved changes?",
  "{0} 有未保存的修改，关闭后会丢失。": "{0} has unsaved changes that will be lost when closed.",
  "放弃并关闭": "Discard and close",
  "服务端错误（HTTP {0}），正在重试…": "Server error (HTTP {0}); retrying…",
  "无法连接服务端，正在自动重试…": "Cannot reach server; retrying automatically…",
  "密码不正确": "Incorrect password",
  "登录失败（HTTP {0}）": "Sign-in failed (HTTP {0})",
  "网络错误，请重试": "Network error. Please try again.",
  "退出登录？": "Sign out?",
  "有 {0} 个未保存的编辑页，退出后会丢失。": "{0} editor tabs have unsaved changes that will be lost after signing out.",
  "退出并丢弃": "Sign out and discard",
  "注销失败，请检查网络后重试": "Sign-out failed. Check your network and try again.",
  "已注销": "Signed out",
  "Ctrl+C 复制选中 / 中断 · Ctrl+V 粘贴": "Ctrl+C copies selection / interrupts · Ctrl+V pastes",
  "SSH 主机": "SSH hosts",
  "没有可用的 SSH 主机。": "No SSH hosts available.",
  "密码": "Password",
  "密码（留空使用密钥 / agent）": "Password (leave blank to use key / agent)",
  "密钥 / agent": "Key / agent",
  "新建": "New",
  "取消": "Cancel",
  "登录 my-tty": "Sign in to my-tty",
  "所有终端与文件功能都需要登录后使用": "Sign in to use terminals and files",
  "登录": "Sign in",
  "登录状态默认保持 7 天": "Signed in for 7 days by default",
  "远程主机": "Remote hosts",
  "新建分屏": "New pane",
  "发送 Ctrl+C（中断，适用于 RDP 等 Ctrl 不可用的环境）": "Send Ctrl+C (interrupt; useful when Ctrl is unavailable, e.g. over RDP)",
  "字号": "Font size",
  "切换主题": "Toggle theme",
  "注销": "Sign out",
  "缩小字号": "Decrease font size",
  "放大字号": "Increase font size",
  "隐藏的标签页": "Hidden tabs",
  "终端标签页": "Terminal tabs",
  "新建标签页": "New tab",
  "刷新": "Refresh",
  "编辑 SSH 配置": "Edit SSH config",
  "添加主机": "Add host",
  "目录跟随": "Follow cwd",
  "上传文件（也可直接拖入）": "Upload files (or drag and drop)",
  "上传文件": "Upload files",
  "取消上传": "Cancel upload",
  "拖动或左右方向键调整文件面板宽度": "Drag or use left/right arrow keys to resize the file panel",
  "移动端快捷键": "Mobile shortcut keys",
  "测试连接": "Test connection",
  "连接": "Connect",
  "主机": "Host",
  "用户（可选）": "User (optional)",
  "端口（默认 22）": "Port (default 22)",
  "认证方式": "Authentication",
  "访问密码": "Access password",
  "主机不能为空": "Host cannot be empty",
  "ssh_config 包含不支持的选项": "ssh_config contains unsupported options",
  "无法读取 ~/.ssh/config": "Unable to read ~/.ssh/config",
  "连接失败": "Connection failed",
  "主机密钥尚未确认；点击“连接”后会显示指纹，由你确认。": "Host key not confirmed yet; click Connect to display the fingerprint for confirmation.",
  "主机密钥已变化；点击“连接”后会显示警告，确认后才能继续。": "Host key changed; click Connect to see the warning and confirm before continuing.",
  "主机密钥已被 known_hosts 标记为 @revoked，连接被拒绝。": "Host key is marked @revoked in known_hosts; connection refused.",
  "私钥已加密；点击“连接”后会提示输入口令。": "Private key is encrypted; click Connect to enter its passphrase.",
  "服务器需要交互式认证（OTP/二次验证）；点击“连接”后按提示输入。": "Server requires interactive authentication (OTP/2FA); click Connect and follow the prompts.",
  "密码已过期；点击“连接”后可设置新密码。": "Password expired; click Connect to set a new password.",
  "认证成功，但服务器拒绝执行测试命令；点击“连接”继续，终端可能仍可用。": "Authentication succeeded but the server refused the test command; click Connect to continue; the terminal may still work.",
  "该主机配置了 ProxyJump；点击“连接”由实际连接流程测试跳板和认证。": "This host uses ProxyJump; click Connect to test the jump host and authentication in the real connection flow.",
  "认证失败：服务器没有接受密码或密钥": "Authentication failed: server rejected password or keys",
  "密钥交换失败": "Key exchange failed",
  "无法读取 ~/.ssh": "Unable to read ~/.ssh",
  "认证服务不可用": "Authentication service unavailable",
  "认证失败": "Authentication failed"
};

function readStoredLang() {
  try {
    return localStorage.getItem("myttty.lang");
  } catch (_) {
    return null;
  }
}

export const locale = (() => {
  let query = null;
  try {
    query = new URLSearchParams(location.search).get("lang");
  } catch (_) {}
  if (query === "zh" || query === "en") {
    try {
      localStorage.setItem("myttty.lang", query);
    } catch (_) {}
    return query;
  }
  const stored = readStoredLang();
  if (stored === "zh" || stored === "en") return stored;
  const browser = (navigator.language || "zh-CN").toLowerCase();
  return browser.startsWith("zh") ? "zh" : "en";
})();

export const isEnglish = locale === "en";

const patterns = [
  [/^认证失败：(.+)@(.+)（服务器没有接受密码或密钥）$/, "Authentication failed: $1@$2 (server rejected password or keys)"],
  [/^认证失败：(.+)@(.+) 未通过（服务器允许：(.+)）$/, "Authentication failed: $1@$2 rejected (server allows: $3)"],
];

function translateSource(source) {
  if (!isEnglish) return source;
  if (messages[source]) return messages[source];
  for (const [re, repl] of patterns) {
    if (re.test(source)) return source.replace(re, repl);
  }
  return source;
}

export function t(source, args) {
  let text = translateSource(source);
  if (args) {
    for (let i = 0; i < args.length; i += 1) {
      text = text.replaceAll(`{${i}}`, args[i] == null ? "" : String(args[i]));
    }
  }
  return text;
}

function translateTextNode(node) {
  if (!isEnglish || !node.nodeValue) return;
  const raw = node.nodeValue;
  const trimmed = raw.trim();
  if (!trimmed || !messages[trimmed]) return;
  const start = raw.indexOf(trimmed);
  node.nodeValue = raw.slice(0, start) + messages[trimmed] + raw.slice(start + trimmed.length);
}

const attrNames = ["title", "placeholder", "aria-label", "alt"];

function translateElementAttrs(el) {
  if (!isEnglish || !el.getAttribute) return;
  for (const name of attrNames) {
    const v = el.getAttribute(name);
    if (v && messages[v]) el.setAttribute(name, messages[v]);
  }
}

function translateTree(root) {
  if (!isEnglish || !root) return;
  if (root.nodeType === Node.TEXT_NODE) {
    translateTextNode(root);
    return;
  }
  if (root.nodeType !== Node.ELEMENT_NODE && root.nodeType !== Node.DOCUMENT_NODE) return;
  if (root.querySelectorAll) {
    for (const el of root.querySelectorAll("[title], [placeholder], [aria-label], [alt]")) {
      translateElementAttrs(el);
    }
  }
  const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
  let node;
  while ((node = walker.nextNode())) translateTextNode(node);
}

export function translateDom(root = document) {
  translateTree(root);
}

document.documentElement.lang = locale === "en" ? "en" : "zh-CN";
translateTree(document);

if (isEnglish && typeof MutationObserver !== "undefined") {
  const observer = new MutationObserver((mutations) => {
    for (const m of mutations) {
      if (m.type === "childList") {
        for (const node of m.addedNodes) translateTree(node);
      } else if (m.type === "characterData") {
        translateTextNode(m.target);
      }
    }
  });
  observer.observe(document.documentElement, { childList: true, subtree: true, characterData: true });
}
