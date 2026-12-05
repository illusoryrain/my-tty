// Remote SSH: add a host by writing ~/.ssh/config, then connect through the
// existing terminal WebSocket. The test host points at 127.0.0.1:1 so ssh
// exits immediately; this checks the config list, the add flow and session
// wiring, not a real SSH server.
const fs = require("fs");
const { BASE, launch, login, watchErrors, assert } = require("./test-harness.cjs");

(async () => {
  const browser = await launch();
  const ctx = await browser.newContext({ viewport: { width: 1200, height: 800 } });
  const page = await ctx.newPage();
  const errors = watchErrors(page);

  await login(page, BASE + "/?debug=1");
  await page.click("#ssh-hosts");
  await page.waitForSelector("#ssh-overlay:not([hidden])");
  await page.waitForSelector("#ssh-empty:not([hidden])");

  await page.click("#ssh-add");
  await page.fill("#ssh-command", "ssh root@127.0.0.1 -p 1");
  await page.click("#ssh-add-save");
  await page.waitForSelector(".ssh-host");
  const host = await page.locator(".ssh-host").textContent();
  assert(host === "127.0.0.1", "host list: " + host);

  const config = fs.readFileSync(process.env.ROOT + "/.ssh/config", "utf8");
  assert(config.includes("Host 127.0.0.1"), config);
  assert(config.includes("HostName 127.0.0.1"), config);
  assert(config.includes("User root"), config);
  assert(config.includes("Port 1"), config);

  await page.click(".ssh-host");
  await page.waitForSelector("#ssh-connect-form:not([hidden])");
  await page.fill("#ssh-password", "wrong");

  const remoteWs = page.waitForEvent(
    "websocket",
    (ws) => ws.url().includes("ssh=127.0.0.1"),
    { timeout: 10000 }
  );
  await page.click("#ssh-connect");

  await page.waitForFunction(
    () => window.__myttyDebug.panes.some((pane) => pane.remoteTarget === "127.0.0.1"),
    null,
    { timeout: 10000 }
  );
  const label = await page.locator(".tab.active .tab-label").textContent();
  assert(label === "127.0.0.1", "remote tab label: " + label);

  const ws = await remoteWs;
  assert(ws.url().includes("ssh=127.0.0.1"), ws.url());
  assert(!ws.url().includes("password"), "password must not appear in the URL");

  await page.waitForFunction(
    () => {
      const pane = window.__myttyDebug.panes.find((item) => item.remoteTarget === "127.0.0.1");
      return pane && pane.status.textContent.includes("Shell 已退出");
    },
    null,
    { timeout: 15000 }
  );

  await page.click("#ssh-hosts");
  await page.waitForSelector("#ssh-overlay:not([hidden])");
  const saved = await page.locator(".ssh-host").allTextContents();
  assert(saved.includes("127.0.0.1"), "saved host: " + JSON.stringify(saved));

  // 关掉远程 tab 的最后一个分屏时，回到主机列表，不能生成一个没有 session 的本地 pane。
  await page.click("#ssh-close");
  await page.click(".tab-workspace:not([hidden]) .pane-close");
  await page.waitForSelector("#ssh-overlay:not([hidden])");
  await page.waitForFunction(
    () => ![...document.querySelectorAll(".tab-label")].some((el) => el.textContent === "127.0.0.1"),
    null,
    { timeout: 5000 }
  );

  assert(errors.length === 0, "page errors: " + JSON.stringify(errors));
  console.log("ssh-remote: PASS");
  await browser.close();
})().catch((err) => {
  console.error(err);
  process.exit(1);
});
