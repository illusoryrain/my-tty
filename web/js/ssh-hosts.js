import {
  sshAdd,
  sshAddCancel,
  sshAddError,
  sshAddForm,
  sshAddSave,
  sshClose,
  sshCommand,
  sshConnect,
  sshConnectBack,
  sshConnectForm,
  sshConnectTitle,
  sshEmpty,
  sshError,
  sshHostsBtn,
  sshList,
  sshListError,
  sshOverlay,
  sshPassword,
  sshPicker,
} from "./app-state.js";
import { fetchJsonWithTimeout } from "./http-client.js";
import { newRemoteTab } from "./tab-bar.js";

let hosts = [];
let selectedHost = "";
let pendingMessage = "";

function showPicker() {
  selectedHost = "";
  sshPicker.hidden = false;
  sshAddForm.hidden = true;
  sshConnectForm.hidden = true;
  sshAddError.textContent = "";
  sshError.textContent = "";
  sshPassword.value = "";
}

function showAdd() {
  sshPicker.hidden = true;
  sshConnectForm.hidden = true;
  sshAddForm.hidden = false;
  sshAddError.textContent = "";
  sshCommand.value = "";
  sshCommand.focus();
}

function showConnect(host) {
  selectedHost = host;
  sshConnectTitle.textContent = `连接到 ${host}`;
  sshPicker.hidden = true;
  sshAddForm.hidden = true;
  sshConnectForm.hidden = false;
  sshError.textContent = "";
  sshPassword.value = "";
  sshPassword.focus();
}

function renderHosts() {
  sshList.replaceChildren();
  sshEmpty.hidden = hosts.length > 0;
  for (const host of hosts) {
    const button = document.createElement("button");
    button.type = "button";
    button.className = "ssh-host";
    button.textContent = host;
    button.addEventListener("click", () => showConnect(host));
    sshList.append(button);
  }
}

async function loadHosts() {
  sshListError.textContent = "";
  try {
    const { res, data } = await fetchJsonWithTimeout(
      "/api/ssh/hosts",
      { cache: "no-store" },
      10000
    );
    if (res.status === 401) {
      sshListError.textContent = "登录已失效，请刷新页面后重试。";
      return;
    }
    if (!res.ok || !Array.isArray(data)) {
      sshListError.textContent = `读取 ~/.ssh/config 失败（HTTP ${res.status}）。`;
      return;
    }
    hosts = data.filter((host) => typeof host === "string" && host.length > 0);
    renderHosts();
    if (pendingMessage) {
      sshListError.textContent = pendingMessage;
      pendingMessage = "";
    }
  } catch (_) {
    sshListError.textContent = "读取 ~/.ssh/config 失败，请检查网络。";
  }
}

async function openModal(message = "") {
  pendingMessage = message;
  sshOverlay.hidden = false;
  showPicker();
  renderHosts();
  sshListError.textContent = "";
  await loadHosts();
}

function closeModal() {
  sshOverlay.hidden = true;
  sshPassword.value = "";
}

async function saveHost(event) {
  event.preventDefault();
  const command = sshCommand.value.trim();
  if (!command) {
    sshAddError.textContent = "请输入 SSH 命令。";
    sshCommand.focus();
    return;
  }

  sshAddSave.disabled = true;
  sshAddError.textContent = "";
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
      sshAddError.textContent = "登录已失效，请刷新页面后重试。";
      return;
    }
    if (res.status === 400) {
      sshAddError.textContent = "命令格式应为 ssh user@host -p 22。";
      return;
    }
    if (res.status === 409) {
      sshAddError.textContent = "该主机已存在。";
      return;
    }
    if (!res.ok) {
      sshAddError.textContent = "写入 ~/.ssh/config 失败。";
      return;
    }
    sshCommand.value = "";
    await loadHosts();
    showPicker();
  } catch (_) {
    sshAddError.textContent = "保存失败，请检查网络。";
  } finally {
    sshAddSave.disabled = false;
  }
}

function connect(event) {
  event.preventDefault();
  if (!selectedHost) return;
  const host = selectedHost;
  const password = sshPassword.value;
  closeModal();
  newRemoteTab(host, password);
}

sshHostsBtn.addEventListener("click", () => openModal());
sshClose.addEventListener("click", closeModal);
sshAdd.addEventListener("click", showAdd);
sshAddCancel.addEventListener("click", () => {
  showPicker();
  sshAdd.focus();
});
sshConnectBack.addEventListener("click", () => {
  showPicker();
});
sshAddForm.addEventListener("submit", saveHost);
sshConnectForm.addEventListener("submit", connect);
sshOverlay.addEventListener("click", (event) => {
  if (event.target === sshOverlay) closeModal();
});

document.addEventListener(
  "keydown",
  (event) => {
    if (event.key !== "Escape" || sshOverlay.hidden) return;
    event.preventDefault();
    event.stopPropagation();
    closeModal();
  },
  true
);

window.addEventListener("myttty:ssh-open", () => openModal());
window.addEventListener("myttty:remote-expired", () => {
  openModal("远程会话已失效，请重新连接。");
});
