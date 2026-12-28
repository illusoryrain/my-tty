import { t } from "./i18n.js";
import { fileList } from "./app-state.js";
import { api, joinPath, notice, parentOf } from "./file-api.js";
import { applyDir, currentDir, dropTreePath, noteCreatedDir, noteCreatedFile, noteDeletedEntry, noteRenamedEntry, rebaseTree, refreshFiles, selectDir, toggleDir } from "./file-browser.js";
import { downloadArchive, downloadFile, uploadFiles } from "./file-transfer.js";
import { closeTab } from "./tab-bar.js";
import { tabs } from "./state.js";
import { fileSource, sameSource } from "./file-source.js";
import { openEditor } from "./text-editor.js";
import { baseName } from "./paths.js";
import { askConfirm, askText } from "./prompt.js";

// 文件重命名、删除、拖放、对话框与新建操作。
async function renameEntry(path, name, isDir) {
  const source = fileSource();
  const next = await askText(t("重命名"), name);
  if (!next || next === name) return;
  const parentPath = parentOf(path);
  const newPath = joinPath(parentPath, next);
  try {
    await api("POST", "rename", { from: path, to: newPath }, undefined, source);
  } catch (err) {
    if (err.code === "not_empty") {
      notice(t("重命名失败: 目标目录不是空的"), true);
      return;
    }
    if (err.code === "cross_device") {
      notice(t("重命名失败: 不能跨文件系统移动"), true);
      return;
    }
    if (err.code !== "already_exists") {
      notice(t(`重命名失败: {0}`, [err.message]), true);
      return;
    }
    if (!(await askConfirm(t("目标已存在"), t(`{0} 已存在，要覆盖吗？`, [newPath]), t("覆盖"), true))) return;
    try {
      await api("POST", "rename", { from: path, to: newPath, overwrite: "1" }, undefined, source);
    } catch (err2) {
      notice(t(`重命名失败: {0}`, [err2.message]), true);
      return;
    }
  }
  const stillCurrent = sameSource(fileSource(), source);
  if (stillCurrent && isDir) rebaseTree(path, newPath);
  const renamedCached = stillCurrent && noteRenamedEntry(path, newPath, isDir);
  for (const tab of tabs) {
    if (tab.kind !== "editor" || !tab.editor) continue;
    if (!sameSource(tab.editor.source, source)) continue;
    const old = tab.editor.path;
    if (old !== path && !(isDir && old.startsWith(`${path}/`))) continue;
    const moved = newPath + old.slice(path.length);
    tab.editor.path = moved;
    tab.editor.name = baseName(moved);
    tab.editor.pathEl.textContent = moved;
    tab.editor.pathEl.title = moved;
    tab.label.textContent = tab.editor.name;
    tab.label.title = moved;
  }
  if (stillCurrent && !renamedCached) refreshFiles([parentPath]);
}

async function deleteEntry(path, name, isDir) {
  const source = fileSource();
  if (!(await askConfirm(t(`删除 {0}？`, [name]), t("此操作不可撤销。"), t("删除"), true))) return;
  // 先处理受影响的编辑器；用户只要保留一个未保存标签，就放弃删除，
  // 避免标签在删除后还指向一个已经不存在的路径。
  for (const tab of [...tabs]) {
    if (tab.kind !== "editor" || !tab.editor) continue;
    if (!sameSource(tab.editor.source, source)) continue;
    const p = tab.editor.path;
    if (p !== path && !(isDir && p.startsWith(`${path}/`))) continue;
    await closeTab(tab);
    if (tabs.includes(tab)) return;
  }
  const parentPath = parentOf(path);
  try {
    await api("DELETE", "delete", { path }, undefined, source);
    if (!sameSource(fileSource(), source)) return;
    if (isDir) dropTreePath(path);
    if (!noteDeletedEntry(path)) refreshFiles([parentPath]);
  } catch (err) {
    notice(t(`删除失败: {0}`, [err.message]), true);
  }
}

// 文件树的所有点击都委托到 #file-list；拖放同理，只标记当前悬停的目录行。
fileList.addEventListener("click", (ev) => {
  const actEl = ev.target.closest("[data-act]");
  if (!actEl) return;
  const row = actEl.closest(".entry");
  if (!row) return;
  const path = row.dataset.path;
  const name = row.dataset.name || "";
  const isDir = row.classList.contains("directory");
  switch (actEl.dataset.act) {
    case "toggle":
      ev.stopPropagation();
      toggleDir(path);
      break;
    case "open":
      if (isDir) selectDir(path);
      else openEditor(path);
      break;
    case "download":
      ev.stopPropagation();
      if (isDir) downloadArchive(path, name);
      else downloadFile(path, name);
      break;
    case "rename":
      ev.stopPropagation();
      renameEntry(path, name, isDir);
      break;
    case "delete":
      ev.stopPropagation();
      deleteEntry(path, name, isDir);
      break;
  }
});

let dropRow = null;
function markDropRow(row) {
  if (dropRow === row) return;
  if (dropRow) dropRow.classList.remove("drop-target");
  dropRow = row;
  if (dropRow) dropRow.classList.add("drop-target");
}
fileList.addEventListener("dragover", (ev) => {
  const row = ev.target.closest?.(".entry.directory") || null;
  if (!row) return;
  ev.preventDefault();
  ev.stopPropagation();
  markDropRow(row);
});
fileList.addEventListener("dragleave", (ev) => {
  const row = ev.target.closest?.(".entry.directory");
  if (row && !row.contains(ev.relatedTarget)) markDropRow(null);
});
fileList.addEventListener("drop", (ev) => {
  const row = ev.target.closest?.(".entry.directory") || null;
  markDropRow(null);
  if (!row) return;
  ev.preventDefault();
  ev.stopPropagation();
  if (ev.dataTransfer && ev.dataTransfer.files.length) {
    uploadFiles(ev.dataTransfer.files, row.dataset.path);
  }
});

export async function newFile() {
  const source = fileSource();
  const dir = currentDir;
  const name = await askText(t("新建文件"));
  if (!name) return;
  const path = joinPath(dir, name);
  let res;
  try {
    res = await api("PUT", "write", { path, exclusive: "1" }, "", source);
  } catch (err) {
    if (err.code !== "already_exists") {
      notice(t(`新建失败: {0}`, [err.message]), true);
      return;
    }
    if (!(await askConfirm(t("文件已存在"), t(`{0} 已存在，要覆盖吗？`, [path]), t("覆盖"), true))) return;
    try {
      res = await api("PUT", "write", { path }, "", source);
    } catch (err2) {
      notice(t(`新建失败: {0}`, [err2.message]), true);
      return;
    }
  }
  if (sameSource(fileSource(), source) && !noteCreatedFile(path, 0)) refreshFiles();
  openEditor(path, { content: "", size: 0, version: (res && res.version) || "" }, source);
}

export async function newDir() {
  const source = fileSource();
  const dir = currentDir;
  const name = await askText(t("新建目录"));
  if (!name) return;
  const path = joinPath(dir, name);
  try {
    await api("POST", "mkdir", { path }, undefined, source);
    if (!sameSource(fileSource(), source)) return;
    // 允许在名字里输入多级路径；applyDir 会展开并加载所有祖先目录，
    // 否则新目录在树里不可达。
    if (noteCreatedDir(path)) applyDir(path, false, true);
    else applyDir(path, true, true);
  } catch (err) {
    notice(t(`新建目录失败: {0}`, [err.message]), true);
  }
}
