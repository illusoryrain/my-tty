// 主题切换：默认深色、切换浅色、终端同步、刷新后保持。
const { chromium } = require("playwright");

const BASE = process.env.BASE;
const PASSWORD = process.env.PASSWORD;
const CHROME = process.env.CHROME || undefined;
const assert = (c, m) => { if (!c) throw new Error("ASSERT: " + m); };

(async () => {
  const browser = await chromium.launch({ executablePath: CHROME, args: ["--no-sandbox"] });
  const page = await browser.newPage({ viewport: { width: 1280, height: 800 } });
  const errors = [];
  page.on("console", (m) => { if (m.type() === "error" && !m.text().includes("401")) errors.push(m.text()); });
  page.on("pageerror", (e) => errors.push(String(e)));

  await page.goto(BASE + "/");
  await page.waitForSelector("#login-overlay:not([hidden])");
  await page.fill("#login-password", PASSWORD);
  await page.click("#login-submit");
  await page.waitForSelector(".pane .xterm");
  await page.waitForFunction(() => document.querySelector("#status").textContent.includes("已连接"), null, { timeout: 10000 });

  const theme = () => page.evaluate(() => document.documentElement.dataset.theme);
  const bodyBg = () => page.evaluate(() => getComputedStyle(document.body).backgroundColor);
  const termBg = () => page.evaluate(() => getComputedStyle(document.querySelector(".pane .xterm")).backgroundColor);

  assert((await theme()) === "dark", "default theme is dark");
  assert((await bodyBg()) === "rgb(16, 19, 25)", "dark page background");
  assert((await termBg()) === "rgb(16, 19, 25)", "dark terminal background");

  await page.click("#toggle-theme");
  await page.waitForFunction(() => document.documentElement.dataset.theme === "light");
  assert((await bodyBg()) === "rgb(246, 245, 242)", "light page background");
  assert((await termBg()) === "rgb(251, 250, 248)", "light terminal background");

  await page.reload();
  await page.waitForSelector(".pane .xterm");
  assert((await theme()) === "light", "light theme survives reload");
  assert((await termBg()) === "rgb(251, 250, 248)", "light terminal theme survives reload");

  await page.click("#toggle-theme");
  await page.waitForFunction(() => document.documentElement.dataset.theme === "dark");
  await page.reload();
  await page.waitForSelector(".pane .xterm");
  assert((await theme()) === "dark", "dark theme survives reload");

  assert(errors.length === 0, "console errors: " + errors.join(" | "));
  console.log("theme: PASS");
  await browser.close();
})().catch((e) => { console.error(e.message || e); process.exit(1); });
