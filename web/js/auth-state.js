import { t } from "./i18n.js";
// 登录会话状态与登录弹窗/心跳，独立于 authentication.js 的启动编排，
// 这样 API/连接模块无需反向 import authentication.js。
import { loginError, loginOverlay, loginPassword } from "./app-state.js";
import { fetchWithTimeout } from "./http-client.js";
import { markAuthStopped } from "./state.js";

export let started = false;
export let authEpoch = 0;

export function setStarted(value) {
  started = !!value;
}

export function bumpAuthEpoch() {
  authEpoch += 1;
}

export function showLogin(message) {
  loginOverlay.hidden = false;
  loginError.textContent = message || "";
  loginPassword.value = "";
  setTimeout(() => loginPassword.focus(), 30);
}

export function hideLogin() {
  loginOverlay.hidden = true;
  loginError.textContent = "";
}

const AUTH_CHECK_MS = 5 * 60 * 1000;
const AUTH_STATUS_TIMEOUT_MS = 5000;
let authCheckTimer = null;

export function stopAuthKeepalive() {
  if (authCheckTimer) {
    clearInterval(authCheckTimer);
    authCheckTimer = null;
  }
}

/// 页面开着就一直保持登录会话活跃（HTTP 心跳，不算终端 WebSocket）。
export function startAuthKeepalive() {
  if (authCheckTimer) return;
  authCheckTimer = setInterval(async () => {
    const epoch = authEpoch;
    try {
      const res = await fetchWithTimeout("/api/auth/status", { cache: "no-store" }, AUTH_STATUS_TIMEOUT_MS);
      if (epoch !== authEpoch || !started) return;
      if (res.status === 401) {
        markAuthStopped();
        stopAuthKeepalive();
        showLogin(t("登录已失效，请重新登录"));
      }
    } catch (_) {
      // 网络抖动不代表登录失效：保持现状，下一轮再试。
    }
  }, AUTH_CHECK_MS);
}
