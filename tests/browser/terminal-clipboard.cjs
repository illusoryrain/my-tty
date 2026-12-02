// 终端复制/粘贴：Ctrl+C 有选区复制、无选区中断；Ctrl+V / Ctrl+Shift+V /
// Shift+Insert 粘贴；Ctrl+Shift+C 复制且挡掉浏览器 DevTools 快捷键。
const { BASE, launch, login, watchErrors, assert } = require("./test-harness.cjs");
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

(async () => {
  const browser = await launch();
  const context = await browser.newContext({
    viewport: { width: 1100, height: 700 },
    permissions: ["clipboard-read", "clipboard-write"],
  });
  const page = await context.newPage();
  const errors = watchErrors(page);

  await login(page, BASE + "/?debug=1");

  // 所有终端粘贴都必须经过同一个 term.paste() 入口；记录实际路由。
  await page.evaluate(() => {
    const pane = window.__myttyDebug.panes[0];
    const orig = pane.term.paste;
    window.__termPasteCalls = [];
    pane.term.paste = function (text) {
      window.__termPasteCalls.push(text);
      return orig.call(this, text);
    };
  });

  const readClipboard = () => page.evaluate(() => navigator.clipboard.readText());
  const writeClipboard = (text) => page.evaluate((t) => navigator.clipboard.writeText(t), text);
  const termText = () => page.locator(".xterm-rows").innerText();

  const selectAllWithMouse = async () => {
    const box = await page.locator(".xterm-screen").boundingBox();
    await page.mouse.move(box.x + 5, box.y + 5);
    await page.mouse.down();
    await page.mouse.move(box.x + box.width - 5, box.y + box.height - 5, { steps: 8 });
    await page.mouse.up();
    await page.waitForTimeout(200);
  };

  await page.locator(".pane-term").click();
  await page.keyboard.type("echo COPY_TOKEN_123\r");
  await page.waitForTimeout(600);

  await page.evaluate(() => {
    window.__keys = [];
    window.addEventListener("keydown", (e) => {
      if (e.code === "KeyC" && e.shiftKey) {
        setTimeout(() => window.__keys.push({ prevented: e.defaultPrevented }), 0);
      }
    }, true);
  });

  // 有选区时 Ctrl+C = 复制
  await selectAllWithMouse();
  await writeClipboard("SENTINEL_1");
  await page.keyboard.press("Control+C");
  await page.waitForTimeout(300);
  const copied = await readClipboard();
  assert(copied !== "SENTINEL_1", "Ctrl+C with selection wrote clipboard");
  assert(copied.includes("COPY_TOKEN_123"), "Ctrl+C copied selection: " + JSON.stringify(copied.slice(0, 100)));
  assert((await page.evaluate(() => document.querySelectorAll(".xterm-selection div").length)) === 0, "copy clears selection");

  // Ctrl+Shift+C 也复制，并且 preventDefault（不会落到浏览器的 DevTools 快捷键）
  await selectAllWithMouse();
  await writeClipboard("SENTINEL_2");
  await page.keyboard.press("Control+Shift+C");
  await page.waitForTimeout(300);
  const copied2 = await readClipboard();
  assert(copied2 !== "SENTINEL_2" && copied2.includes("COPY_TOKEN_123"), "Ctrl+Shift+C copies");
  const prevented = await page.evaluate(() => window.__keys);
  assert(prevented.length > 0 && prevented.every((k) => k.prevented), "Ctrl+Shift+C preventDefault: " + JSON.stringify(prevented));
  await page.evaluate(() => { window.__keys = []; });

  // Ctrl+Insert 也走原生 copy 事件
  await selectAllWithMouse();
  await writeClipboard("SENTINEL_INSERT_COPY");
  await page.keyboard.press("Control+Insert");
  await page.waitForTimeout(300);
  const copiedInsert = await readClipboard();
  assert(copiedInsert !== "SENTINEL_INSERT_COPY" && copiedInsert.includes("COPY_TOKEN_123"), "Ctrl+Insert copies");

  // Win+V/远程桌面注入的快捷键可能没有 code，只带 key/keyCode；
  // 不能因此把 Ctrl+V 当成普通控制字符交给 xterm。
  assert(
    !(await page.evaluate(() => {
      const ta = document.querySelector(".pane .xterm-helper-textarea");
      ta.focus();
      const ev = new KeyboardEvent("keydown", {
        key: "v",
        code: "",
        ctrlKey: true,
        bubbles: true,
        cancelable: true,
      });
      Object.defineProperty(ev, "keyCode", { get: () => 86 });
      Object.defineProperty(ev, "which", { get: () => 86 });
      ta.dispatchEvent(ev);
      return ev.defaultPrevented;
    })),
    "Ctrl+V without code is left to native paste"
  );

  assert(
    !(await page.evaluate(() => {
      const pane = window.__myttyDebug.panes[0];
      pane.term.selectAll();
      const ev = new KeyboardEvent("keydown", {
        key: "c",
        code: "",
        ctrlKey: true,
        bubbles: true,
        cancelable: true,
      });
      Object.defineProperty(ev, "keyCode", { get: () => 67 });
      Object.defineProperty(ev, "which", { get: () => 67 });
      pane.term.textarea.dispatchEvent(ev);
      const prevented = ev.defaultPrevented;
      pane.term.clearSelection();
      return prevented;
    })),
    "Ctrl+C with selection and no code uses native copy"
  );

  // 无选区时 Ctrl+C = ^C
  await page.locator(".pane-term").click({ position: { x: 10, y: 10 } });
  await page.keyboard.type("sleep 30\r");
  await sleep(400);
  await page.keyboard.press("Control+C");
  await page.waitForTimeout(400);
  await page.keyboard.type("echo AFTER_INTERRUPT\r");
  await page.waitForTimeout(500);
  assert((await termText()).includes("AFTER_INTERRUPT"), "Ctrl+C without selection interrupts");
  await page.keyboard.press("Control+U");

  // 粘贴：Ctrl+V / Ctrl+Shift+V / Shift+Insert
  await writeClipboard("PASTE_V_TOKEN");
  await page.keyboard.press("Control+V");
  await page.waitForTimeout(400);
  assert((await termText()).includes("PASTE_V_TOKEN"), "Ctrl+V pastes");
  await page.keyboard.press("Control+U");

  await writeClipboard("PASTE_CSV_TOKEN");
  await page.keyboard.press("Control+Shift+V");
  await page.waitForTimeout(400);
  assert((await termText()).includes("PASTE_CSV_TOKEN"), "Ctrl+Shift+V pastes");
  await page.keyboard.press("Control+U");

  await writeClipboard("PASTE_INSERT_TOKEN");
  await page.keyboard.press("Shift+Insert");
  await page.waitForTimeout(400);
  assert((await termText()).includes("PASTE_INSERT_TOKEN"), "Shift+Insert pastes");
  await page.keyboard.press("Control+U");

  // Win+V 面板关闭后事件可能落在 body；document 兜底必须把文本送进当前终端。
  await page.evaluate(() => {
    const dt = new DataTransfer();
    dt.setData("text/plain", "PASTE_BODY_TOKEN");
    document.body.dispatchEvent(new ClipboardEvent("paste", { clipboardData: dt, bubbles: true, cancelable: true }));
  });
  await page.waitForTimeout(400);
  assert((await termText()).includes("PASTE_BODY_TOKEN"), "body-target paste reaches terminal");
  await page.keyboard.press("Control+U");

  // Win+V 关闭面板时 xterm textarea 可能已经失焦，paste 事件却落在 .xterm 区域；
  // 这种情况也必须送到当前终端，不能因为 target.closest('.xterm') 就跳过。
  await page.evaluate(() => document.querySelector(".pane .xterm-helper-textarea").blur());
  await page.evaluate(() => {
    const dt = new DataTransfer();
    dt.setData("text/plain", "PASTE_BLURRED_XTERM_TOKEN");
    document.querySelector(".xterm-screen").dispatchEvent(
      new ClipboardEvent("paste", { clipboardData: dt, bubbles: true, cancelable: true })
    );
  });
  await page.waitForTimeout(400);
  assert((await termText()).includes("PASTE_BLURRED_XTERM_TOKEN"), "paste inside .xterm after focus loss reaches terminal");
  await page.keyboard.press("Control+U");

  // Win+V 也可能把 paste 直接投给已经失焦的 xterm textarea；这时不能因为
  // target 是 textarea 就假设 xterm 会处理，必须主动调用 term.paste()。
  assert(
    await page.evaluate(() => {
      const pane = window.__myttyDebug.panes[0];
      const orig = pane.term.paste;
      window.__pasteCalled = null;
      pane.term.paste = function (text) {
        window.__pasteCalled = text;
        return orig.call(this, text);
      };
      pane.term.textarea.blur();
      const dt = new DataTransfer();
      dt.setData("text/plain", "PASTE_BLURRED_TEXTAREA_TOKEN");
      pane.term.textarea.dispatchEvent(
        new ClipboardEvent("paste", { clipboardData: dt, bubbles: true, cancelable: true })
      );
      return true;
    })
  );
  await page.waitForTimeout(400);
  assert(
    (await page.evaluate(() => window.__pasteCalled)) === "PASTE_BLURRED_TEXTAREA_TOKEN",
    "paste targeted at a blurred xterm textarea is routed to term.paste"
  );
  assert((await termText()).includes("PASTE_BLURRED_TEXTAREA_TOKEN"), "blurred textarea paste reaches terminal");
  await page.keyboard.press("Control+U");

  const pastedText = await page.evaluate(() => window.__termPasteCalls.join("\u0000"));
  for (const token of [
    "PASTE_V_TOKEN",
    "PASTE_CSV_TOKEN",
    "PASTE_INSERT_TOKEN",
    "PASTE_BODY_TOKEN",
    "PASTE_BLURRED_XTERM_TOKEN",
    "PASTE_BLURRED_TEXTAREA_TOKEN",
  ]) {
    assert(pastedText.includes(token), `paste routed through term.paste: ${token}`);
  }

  // 普通输入框不能被终端粘贴入口劫持：查找框仍走浏览器原生粘贴。
  await page.locator(".pane-term").click();
  await page.keyboard.press("Control+Shift+F");
  await page.waitForSelector("#find-bar:not([hidden])");
  await page.locator("#find-input").focus();
  await writeClipboard("FIND_INPUT_PASTE_TOKEN");
  await page.keyboard.press("Control+V");
  await page.waitForTimeout(300);
  assert(
    (await page.locator("#find-input").inputValue()).includes("FIND_INPUT_PASTE_TOKEN"),
    "paste into the find input stays native"
  );
  await page.keyboard.press("Escape");
  await page.locator(".pane-term").click();

  // Ctrl+Shift+C 必须走同步 execCommand，不依赖 Clipboard API；复制后焦点回终端。
  await page.evaluate(() => {
    Object.defineProperty(navigator, "clipboard", { value: undefined, configurable: true });
  });
  await page.locator(".pane .xterm-helper-textarea").focus();
  await page.evaluate(() => window.__myttyDebug.panes[0].term.selectAll());
  assert((await page.evaluate(() => window.__myttyDebug.panes[0].term.getSelection().length)) > 0, "sync copy has selection");
  await page.keyboard.press("Control+Shift+C");
  await page.waitForTimeout(300);
  const focusBack = await page.evaluate(() =>
    document.activeElement === document.querySelector(".pane .xterm-helper-textarea")
  );
  assert(focusBack, "sync copy restores terminal focus");

  // 同步复制失败时，选区必须保留，否则用户没有重试机会。
  await page.evaluate(() => {
    document.execCommand = () => false;
    window.__myttyDebug.panes[0].term.selectAll();
  });
  await page.keyboard.press("Control+Shift+C");
  await page.waitForTimeout(300);
  assert(
    (await page.evaluate(() => window.__myttyDebug.panes[0].term.getSelection().length)) > 0,
    "failed sync copy keeps the selection for retry"
  );

  // 系统剪贴板面板/Alt+Tab 让窗口失焦再回来时，终端焦点应自动恢复。
  await page.evaluate(() => {
    const ta = document.querySelector(".pane .xterm-helper-textarea");
    ta.focus();
    ta.blur();
    window.dispatchEvent(new Event("focus"));
  });
  assert(
    await page.evaluate(() => document.activeElement === document.querySelector(".pane .xterm-helper-textarea")),
    "terminal focus restored after window focus"
  );

  assert(errors.length === 0, "console errors: " + errors.join(" | "));
  console.log("terminal-clipboard: PASS");
  await browser.close();
})().catch((e) => { console.error(e.message || e); process.exit(1); });
