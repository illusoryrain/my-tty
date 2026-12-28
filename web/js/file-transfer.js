import { t } from "./i18n.js";
import { fileList, uploadProgress, uprogFill, uprogText } from "./app-state.js";
import { authEpoch, showLogin } from "./auth-state.js";
import { api, joinPath, notice } from "./file-api.js";
import { currentDir, noteCreatedFile, refreshFiles, revealTreeDir } from "./file-browser.js";
import { fileSource, sameSource } from "./file-source.js";

// 下载、归档与上传进度。
export let uploader = null; // { xhrs:Set, cancelled, loaded:Map, total, names }

function download(url, name) {
  const a = document.createElement("a");
  a.href = url;
  a.download = name;
  document.body.appendChild(a);
  a.click();
  a.remove();
}

function downloadUrl(path) {
  const src = fileSource();
  if (src.kind === "ssh") {
    return `/api/ssh/fs/download?conn=${encodeURIComponent(src.conn)}&path=${encodeURIComponent(path)}`;
  }
  return `/api/fs/download?path=${encodeURIComponent(path)}`;
}

export function downloadFile(path, name) {
  download(downloadUrl(path), name);
}

export function downloadArchive(path, name) {
  if (fileSource().kind === "ssh") {
    notice(t("远程目录暂不支持打包下载，请进入目录后逐个下载"), true);
    return;
  }
  download(`/api/fs/archive?path=${encodeURIComponent(path)}`, `${name}.tar`);
}

const upload_limit = 64 * 1024 * 1024;

/// 与服务端上传截止时间同一量级：120s + 每 32 KiB 1s，最多 1 小时。
function uploadTimeoutMs(file) {
  const seconds = Math.min(3600, 120 + Math.ceil(file.size / (32 * 1024)));
  return Math.max(30000, seconds * 1000);
}

function showUploadProgress(show, fraction, text) {
  uploadProgress.hidden = !show;
  if (!show) return;
  uprogFill.style.width = `${Math.max(0, Math.min(1, fraction)) * 100}%`;
  uprogText.textContent = text;
}

function reportUploadProgress(batch) {
  const loaded = batch.loadedTotal;
  const total = batch.total || 1;
  const pct = Math.round(Math.min(1, loaded / total) * 100);
  const label = batch.names.length === 1 ? batch.names[0] : `${batch.loaded.size}/${batch.names.length}`;
  showUploadProgress(true, loaded / total, `${label} ${pct}%`);
}

// 每个文件独立 PUT，服务端写临时文件后原子替换，断线不会留下半截目标文件。
function uploadOne(file, targetDir, batch, index, src) {
  return new Promise((resolve, reject) => {
    const epoch = authEpoch;
    const xhr = new XMLHttpRequest();
    const rel = joinPath(targetDir, file.name);
    const url =
      src.kind === "ssh"
        ? `/api/ssh/fs/upload?conn=${encodeURIComponent(src.conn)}&path=${encodeURIComponent(rel)}`
        : `/api/fs/upload?path=${encodeURIComponent(rel)}`;
    batch.xhrs.add(xhr);
    xhr.open("PUT", url);
    xhr.responseType = "text";
    xhr.timeout = uploadTimeoutMs(file);
    const total = Math.max(file.size, 1); // 0 字节文件也不能让进度变成 NaN%
    xhr.upload.onprogress = (ev) => {
      if (!ev.lengthComputable) return;
      const prev = batch.loaded.get(index) || 0;
      const next = Math.min(ev.loaded, file.size);
      if (next === prev) return;
      batch.loaded.set(index, next);
      batch.loadedTotal += next - prev;
      reportUploadProgress(batch);
    };
    const done = () => batch.xhrs.delete(xhr);
    xhr.onload = () => {
      done();
      let data = {};
      try {
        data = JSON.parse(xhr.responseText || "{}");
      } catch (_) {}
      if (xhr.status >= 200 && xhr.status < 300) {
        const prev = batch.loaded.get(index) || 0;
        batch.loaded.set(index, total);
        batch.loadedTotal += Math.max(0, total - prev);
        reportUploadProgress(batch);
        return resolve(data);
      }
      if (xhr.status === 401) {
        if (epoch === authEpoch) showLogin(t("登录已失效，请重新登录"));
        return reject(new Error("unauthorized"));
      }
      reject(new Error(data.error || `HTTP ${xhr.status}`));
    };
    xhr.onerror = () => { done(); reject(new Error("network")); };
    xhr.ontimeout = () => { done(); reject(new Error("timeout")); };
    xhr.onabort = () => { done(); reject(new Error("cancelled")); };
    xhr.send(file);
  });
}

export async function uploadFiles(fileList, targetDir = currentDir) {
  const files = Array.from(fileList || []);
  if (files.length === 0) return;
  if (uploader) {
    notice(t("已有一个上传任务在进行"), true);
    return;
  }

  const source = fileSource();
  const batch = {
    xhrs: new Set(),
    loaded: new Map(),
    loadedTotal: 0,
    names: files.map((file) => file.name),
    total: files.reduce((sum, file) => sum + Math.max(file.size, 1), 0),
    cancelled: false,
  };
  uploader = batch;
  let done = 0;
  let failed = 0;
  let cachedAll = true;
  showUploadProgress(true, 0, t("准备上传…"));

  try {
    await Promise.all(
      files.map(async (file, index) => {
        if (batch.cancelled) return;
        if (file.size > upload_limit) {
          failed++;
          notice(t(`{0} 超过 64 MiB 上限`, [file.name]), true);
          return;
        }
        try {
          await uploadOne(file, targetDir, batch, index, source);
          done++;
          if (!sameSource(fileSource(), source) || !noteCreatedFile(joinPath(targetDir, file.name), file.size))
            cachedAll = false;
        } catch (err) {
          failed++;
          if (err.message !== "cancelled") notice(t(`上传 {0} 失败: {1}`, [file.name, err.message]), true);
        }
      })
    );
  } finally {
    uploader = null;
    showUploadProgress(false, 0, "");
    if (batch.cancelled) notice(t("上传已取消"), true);
    else if (failed === 0) notice(t(`已上传 {0} 个文件`, [done]));
    else if (done > 0) notice(t(`上传完成 {0} 个，失败 {1} 个`, [done, failed]), true);
    if (sameSource(fileSource(), source)) {
      revealTreeDir(targetDir);
      // 切换到别的数据源时缓存属于新源，不能拿旧 source 的目录去刷新；
      // 只有仍停在同一个源时才更新树。
      if (!cachedAll) refreshFiles([targetDir]);
    }
  }
}
