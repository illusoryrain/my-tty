// Windows ConPTY smoke test (also runs on POSIX to validate the script itself):
// starts my-tty, logs in, opens several real terminal sessions over WebSocket,
// sends a shell command and waits for its output. Fails if any ConPTY session
// stays silent (the microsoft/terminal#20970 startup-race symptom).
import { spawn } from "node:child_process";
import { existsSync } from "node:fs";

const isWindows = process.platform === "win32";
const bin = process.env.MYTTY_BIN || (isWindows ? "zig-out/bin/my-tty.exe" : "zig-out/bin/my-tty");
if (!existsSync(bin)) {
  console.error(`missing binary: ${bin}`);
  process.exit(2);
}

const port = Number(process.env.PORT || (isWindows ? 17431 : 17432));
const password = "windows-conpty-smoke-pass";
const base = `http://127.0.0.1:${port}`;
const shell = process.env.MYTTY_SHELL || (isWindows ? "C:\\Windows\\System32\\cmd.exe" : "/bin/sh");
const sessionCount = Number(process.env.SESSIONS || 4);

const child = spawn(bin, ["--host", "127.0.0.1", "--port", String(port), "--password", password, "--shell", shell], {
  stdio: ["ignore", "pipe", "pipe"],
});
let serverLog = "";
child.stdout.on("data", (d) => { serverLog += d.toString(); });
child.stderr.on("data", (d) => { serverLog += d.toString(); });

const delay = (ms) => new Promise((r) => setTimeout(r, ms));

async function waitServer() {
  for (let i = 0; i < 100; i++) {
    if (child.exitCode !== null) throw new Error(`server exited early (${child.exitCode})`);
    try {
      const res = await fetch(base + "/");
      if (res.ok) return;
    } catch {}
    await delay(100);
  }
  throw new Error("server did not start");
}

async function login() {
  const res = await fetch(base + "/api/auth/login", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ password }),
  });
  if (!res.ok) throw new Error(`login failed: HTTP ${res.status}`);
  const cookies = typeof res.headers.getSetCookie === "function"
    ? res.headers.getSetCookie()
    : [res.headers.get("set-cookie")];
  const cookie = String(cookies.find((c) => c && c.startsWith("my_tty_session=")) || "").split(";")[0];
  if (!cookie) throw new Error("login did not return session cookie");
  return cookie;
}

async function ticket(cookie) {
  const res = await fetch(base + "/api/auth/ticket", { method: "POST", headers: { cookie } });
  if (!res.ok) throw new Error(`ticket failed: HTTP ${res.status}`);
  const data = await res.json();
  if (!data.ticket) throw new Error("ticket response missing ticket");
  return data.ticket;
}

function runSession(t, index) {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(`ws://127.0.0.1:${port}/?ticket=${encodeURIComponent(t)}&offset=0&cols=80&rows=24`);
    ws.binaryType = "arraybuffer";
    let text = "";
    let gotReady = false;
    let settled = false;
    const done = (fn) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      try { ws.close(); } catch {}
      fn();
    };
    const timer = setTimeout(() => {
      done(() => reject(new Error(`session ${index} timed out; output=${JSON.stringify(text.slice(-300))}`)));
    }, 15000);
    ws.onerror = () => done(() => reject(new Error(`session ${index} websocket error`)));
    ws.onclose = () => {
      if (!settled) done(() => reject(new Error(`session ${index} closed early; output=${JSON.stringify(text.slice(-300))}`)));
    };
    ws.onmessage = (event) => {
      if (typeof event.data === "string") {
        let msg = null;
        try { msg = JSON.parse(event.data); } catch {}
        if (msg?.t === "ready") {
          gotReady = true;
          ws.send(new TextEncoder().encode(isWindows ? "ver\r\n" : "printf 'MTTY_SMOKE_%s\\n' \"$((40+2))\"\n"));
        } else if (msg?.t === "exit") {
          done(() => reject(new Error(`session ${index} exited early; output=${JSON.stringify(text.slice(-300))}`)));
        }
        return;
      }
      const bytes = event.data instanceof ArrayBuffer
        ? new Uint8Array(event.data)
        : new Uint8Array(event.data.buffer, event.data.byteOffset, event.data.byteLength);
      text += new TextDecoder().decode(bytes, { stream: true });
      const marker = isWindows ? "Microsoft Windows [Version" : "MTTY_SMOKE_42";
      if (gotReady && text.includes(marker)) done(resolve);
    };
  });
}

let exitCode = 0;
try {
  await waitServer();
  const cookie = await login();
  const tickets = await Promise.all(Array.from({ length: sessionCount }, () => ticket(cookie)));
  await Promise.all(tickets.map((t, i) => runSession(t, i)));
  console.log(`windows-conpty-smoke: PASS (${sessionCount} sessions)`);
} catch (err) {
  exitCode = 1;
  console.error("windows-conpty-smoke: FAIL:", err?.message || err);
  console.error("--- server log ---\n" + serverLog);
} finally {
  try { child.kill(); } catch {}
  await delay(100);
}
process.exit(exitCode);
