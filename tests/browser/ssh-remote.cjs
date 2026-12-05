// Remote SSH: add a host by writing ~/.ssh/config, then connect through the
// existing terminal WebSocket. The test host points at 127.0.0.1:1 so ssh
// exits immediately; this checks the sidebar list, the add flow and session
// wiring, not a real SSH server.
const fs = require("fs");
const { BASE, launch, login, watchErrors, assert } = require("./test-harness.cjs");

(async () => {
  const browser = await launch();
  const ctx = await browser.newContext({ viewport: { width: 1200, height: 800 } });
  const page = await ctx.newPage();
  const errors = watchErrors(page);

  await login(page, BASE + "/?debug=1");
  assert(await page.locator("#remote").isHidden(), "remote sidebar must stay closed after login");

  await page.click("#ssh-hosts");
  await page.waitForSelector("#remote:not([hidden])");
  await page.waitForSelector("#remote-empty:not([hidden])");

  await page.click("#remote-add");
  await page.fill("#remote-command", "ssh root@127.0.0.1 -p 1");
  await page.click("#remote-add-save");
  await page.waitForSelector(".remote-host");
  const host = await page.locator(".remote-host").textContent();
  assert(host === "127.0.0.1", "host list: " + host);

  const config = fs.readFileSync(process.env.ROOT + "/.ssh/config", "utf8");
  assert(config.includes("Host 127.0.0.1"), config);
  assert(config.includes("HostName 127.0.0.1"), config);
  assert(config.includes("User root"), config);
  assert(config.includes("Port 1"), config);

  await page.click(".remote-host");
  await page.waitForSelector("#remote-password:not([hidden])");
  await page.fill("#remote-password-input", "wrong");

  const remoteWs = page.waitForEvent(
    "websocket",
    (ws) => ws.url().includes("ssh=127.0.0.1"),
    { timeout: 10000 }
  );
  await page.click("#remote-password-connect");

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

  // 侧栏重新打开时能看到刚写入的主机；连接后侧栏已经关闭。
  assert(await page.locator("#remote").isHidden(), "sidebar closes after connect");
  await page.click("#ssh-hosts");
  await page.waitForSelector("#remote:not([hidden])");
  const saved = await page.locator(".remote-host").allTextContents();
  assert(saved.includes("127.0.0.1"), "saved host: " + JSON.stringify(saved));

  // 关掉远程 tab 的最后一个分屏：只关标签页，不自动打开侧栏或生成本地远程 pane。
  await page.click("#ssh-hosts");
  await page.click(".tab-workspace:not([hidden]) .pane-close");
  await page.waitForFunction(
    () => ![...document.querySelectorAll(".tab-label")].some((el) => el.textContent === "127.0.0.1"),
    null,
    { timeout: 5000 }
  );
  assert(await page.locator("#remote").isHidden(), "sidebar must not auto-open after closing a pane");

  assert(errors.length === 0, "page errors: " + JSON.stringify(errors));
  console.log("ssh-remote: PASS");
  await browser.close();
})().catch((err) => {
  console.error(err);
  process.exit(1);
});
