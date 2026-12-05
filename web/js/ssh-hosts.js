import {
  filesEl,
  filesResizeEl,
  remoteAdd,
  remoteAddCancel,
  remoteAddError,
  remoteAddForm,
  remoteAddSave,
  remoteCommand,
  remoteEl,
  remoteEmpty,
  remoteError,
  remoteList,
  remotePassword,
  remotePasswordBack,
  remotePasswordConnect,
  remotePasswordError,
  remotePasswordInput,
  remotePasswordTitle,
  remoteRefresh,
  sshHostsBtn,
} from "./app-state.js";
import { fetchJsonWithTimeout } from "./http-client.js";
import { newRemoteTab } from "./tab-bar.js";

let hosts = [];
let selectedHost = "";

function showList() {
  selectedHost = "";
  remotePassword.hidden = true;
  remoteList.hidden = false;
  remoteEmpty.hidden = hosts.length > 0;
  remotePasswordInput.value = "";
  remotePasswordError.textContent = "";
}

function showPassword(host) {
  selectedHost = host;
  remotePasswordTitle.textContent = `连接到 ${host}`;
  remotePassword.hidden = false;
  remoteList.hidden = true;
  remoteEmpty.hidden = true;
  remotePasswordInput.value = "";
  remotePasswordError.textContent = "";
  remotePasswordInput.focus();
}

function showAdd() {
  selectedHost = "";
  remoteAddForm.hidden = false;
  remoteAddError.textContent = "";
  remoteCommand.value = "";
  remoteCommand.focus();
}

function hideAdd() {
  remoteAddForm.hidden = true;
  remoteAddError.textContent = "";
}

function renderHosts() {
  remoteList.replaceChildren();
  for (const host of hosts) {
    const button = document.createElement("button");
    button.type = "button";
    button.className = "remote-host";
    button.textContent = host;
    button.addEventListener("click", () => showPassword(host));
    remoteList.append(button);
  }
  remoteEmpty.hidden = hosts.length > 0;
}

async function loadHosts() {
  remoteError.textContent = "";
  try {
    const { res, data } = await fetchJsonWithTimeout(
      "/api/ssh/hosts",
      { cache: "no-store" },
      10000
    );
    if (res.status === 401) {
      remoteError.textContent = "登录已失效，请刷新页面后重试。";
      return;
    }
    if (!res.ok || !Array.isArray(data)) {
      remoteError.textContent = `读取 ~/.ssh/config 失败（HTTP ${res.status}）。`;
      return;
    }
    hosts = data.filter((host) => typeof host === "string" && host.length > 0);
    renderHosts();
    if (!remotePassword.hidden) showPassword(selectedHost);
    else showList();
  } catch (_) {
    remoteError.textContent = "读取 ~/.ssh/config 失败，请检查网络。";
  }
}

function openSidebar() {
  remoteEl.hidden = false;
  filesEl.hidden = true;
  filesResizeEl.hidden = true;
  hideAdd();
  showList();
  loadHosts();
}

function closeSidebar() {
  remoteEl.hidden = true;
}

async function saveHost() {
  const command = remoteCommand.value.trim();
  if (!command) {
    remoteAddError.textContent = "请输入 SSH 命令。";
    remoteCommand.focus();
    return;
  }

  remoteAddSave.disabled = true;
  remoteAddError.textContent = "";
  try {
    const { res } = await fetchJsonWithTimeout(
      "/api/ssh/hosts",
      {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ command }),
      },
      15000
    );
    if (res.status === 401) {
      remoteAddError.textContent = "登录已失效，请刷新页面后重试。";
      return;
    }
    if (res.status === 400) {
      remoteAddError.textContent = "命令格式应为 ssh user@host -p 22。";
      return;
    }
    if (res.status === 409) {
      remoteAddError.textContent = "该主机已存在。";
      return;
    }
    if (!res.ok) {
      remoteAddError.textContent = "写入 ~/.ssh/config 失败。";
      return;
    }
    hideAdd();
    await loadHosts();
  } catch (_) {
    remoteAddError.textContent = "保存失败，请检查网络。";
  } finally {
    remoteAddSave.disabled = false;
  }
}

function connect() {
  if (!selectedHost) return;
  const host = selectedHost;
  const password = remotePasswordInput.value;
  closeSidebar();
  newRemoteTab(host, password);
}

sshHostsBtn.addEventListener("click", () => {
  if (remoteEl.hidden) openSidebar();
  else closeSidebar();
});
remoteRefresh.addEventListener("click", loadHosts);
remoteAdd.addEventListener("click", showAdd);
remoteAddCancel.addEventListener("click", hideAdd);
remoteAddSave.addEventListener("click", saveHost);
remotePasswordBack.addEventListener("click", showList);
remotePasswordConnect.addEventListener("click", connect);

remoteCommand.addEventListener("keydown", (event) => {
  if (event.key === "Enter") {
    event.preventDefault();
    saveHost();
  }
});
remotePasswordInput.addEventListener("keydown", (event) => {
  if (event.key === "Enter") {
    event.preventDefault();
    connect();
  }
});

document.addEventListener("keydown", (event) => {
  if (event.key !== "Escape" || remoteEl.hidden) return;
  event.preventDefault();
  event.stopPropagation();
  if (!remoteAddForm.hidden) hideAdd();
  else if (!remotePassword.hidden) showList();
  else closeSidebar();
});

// “+ 分屏”和失效会话的状态点击会显式打开侧栏；登录时不自动打开。
window.addEventListener("myttty:ssh-open", openSidebar);
