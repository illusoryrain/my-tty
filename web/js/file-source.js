// 文件面板当前操作的数据源：本地，或某个终端会话的远程主机。
// 单独成模块，避免 terminal-pane 与 file-browser 互相 import。

let current = { kind: "local" };
const listeners = new Set();

export function fileSource() {
  return current;
}

/// 两个文件源是否指向同一套数据（本地或无连接切换；SSH 看会话 conn）。
/// 路径只是当前目录，不属于源身份。
export function sameSource(a, b) {
  if (!a || !b || a.kind !== b.kind) return false;
  if (a.kind === "ssh") return !!a.conn && a.conn === b.conn;
  return true;
}

export function setFileSource(next) {
  const value = next && next.kind === "ssh" && next.conn ? next : { kind: "local", path: next && next.path };
  if (
    current.kind === value.kind &&
    current.conn === value.conn &&
    current.path === value.path
  ) {
    return;
  }
  current = value;
  for (const fn of listeners) fn(value);
}

export function onFileSource(fn) {
  listeners.add(fn);
}
