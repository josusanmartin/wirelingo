// Optional offline UI test. Run with Playwright and its Chromium installed.
// SPDX-License-Identifier: Apache-2.0
"use strict";
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const { pathToFileURL } = require("node:url");
const { chromium } = require("playwright");

(async () => {
  const browser = await chromium.launch({ executablePath: process.env.WL_BROWSER || undefined });
  try {
    const context = await browser.newContext({ offline: true, reducedMotion: "reduce" });
    const errors = [];
    await context.route(/^https?:/i, route => {
      errors.push("external request from offline page");
      return route.abort();
    });
    const page = await context.newPage();
    page.on("pageerror", error => errors.push(error.message));
    page.setDefaultTimeout(5000);
    const open = async hash => {
      await page.goto(pathToFileURL(path.resolve(__dirname, "../../web/studio/index.html")).href + hash);
      await page.evaluate(() => document.fonts.ready);
    };
    const fit = async label => {
      const overflow = await page.evaluate(() => document.documentElement.scrollWidth - innerWidth);
      assert.ok(overflow <= 1, label + " exceeds viewport by " + overflow + "px");
    };
    async function key(from, press, to) {
      await page.locator(from).focus();
      await page.keyboard.press(press);
      assert.equal(await page.locator(to).getAttribute("aria-selected"), "true");
      assert.equal(await page.locator(to).getAttribute("tabindex"), "0");
      assert.ok(await page.locator(to).evaluate(el => document.activeElement === el));
    }

    // The published page must boot even when the browser cannot load any
    // sibling resources. Assert the actual editor and RX result before input.
    async function checkInitialProgram() {
      assert.ok(await page.locator("#startup").isHidden());
      assert.equal(await page.inputValue("#pasm-preset"), "uart_loopback");
      assert.match(await page.inputValue("#code-editor"), /\.program uart_tx/);
      assert.match(await page.innerText("#scope-meta"), /820 cycles/);
      assert.match(await page.innerText("#panel-ide"), /0x00000057/);
    }
    const dir = fs.mkdtempSync(path.join(require("node:os").tmpdir(), "studio-start-"));
    try {
      const html = path.join(dir, "index.html");
      require("node:child_process").execFileSync("python3", [
        path.resolve(__dirname, "../../web/studio/standalone.py"), html,
      ]);
      await page.goto(pathToFileURL(html).href);
      await checkInitialProgram();
      for (const id of ["spi_mode0", "i2c_2core", "uart_loopback"]) {
        await page.click('[data-quick="' + id + '"]');
        assert.equal(await page.inputValue("#pasm-preset"), id);
        assert.ok(await page.locator("#pasm-run-status").evaluate(el => el.classList.contains("ok")));
      }
    } finally {
      fs.rmSync(dir, {recursive:true, force:true});
    }
    await open("");
    await checkInitialProgram();
    await open("#receipts");
    const manual = await page.locator("#manual-link").evaluate(el => el.href);
    assert.ok(fs.existsSync(new URL(manual)), "manual link works over file URLs");
    for (const width of [320, 360, 390, 480, 600, 700, 720, 768, 831, 900, 970, 971, 1024, 1239, 1240, 1360]) {
      await page.setViewportSize({ width, height: 812 });
      for (const tab of ["ide", "pulse", "receipts"]) {
        await page.locator("#tab-btn-" + tab).click();
        await page.locator("#panel-" + tab).waitFor({ state: "visible" });
        await fit(tab + " at " + width);
      }
    }
    await key("#tab-btn-receipts", "Home", "#tab-btn-ide");
    for (const [lang, count] of [["pasm", 8], ["wld", 4]]) {
      await page.click("#ide-mode-" + lang);
      const picker = page.locator("#" + lang + "-preset");
      assert.ok(await picker.isVisible());
      const ids = await picker.locator("option:enabled").evaluateAll(opts => opts.map(o => o.value));
      assert.equal(ids.length, count);
      for (const id of ids) {
        await picker.selectOption(id);
        assert.equal(await picker.inputValue(), id);
        assert.ok(await page.locator("#" + lang + "-run-status").evaluate(el => el.classList.contains("ok")), id);
        await fit(id);
      }
      await page.click("#preset-reset");
      assert.equal(await picker.inputValue(), ids.at(-1));
    }
    await page.click("#ide-mode-pasm");
    assert.equal(await page.inputValue("#pasm-preset"), "ws2812_scratchpad");
    await key("#tab-btn-ide", "End", "#tab-btn-receipts");
    await open("#recorded");
    await page.waitForFunction(() => {
      const y = document.querySelector("#recorded-sdf-viewer").getBoundingClientRect().top;
      return y >= document.querySelector(".studio-header").offsetHeight && y < innerHeight;
    });
    await key("#rec-tab-pulse", "ArrowRight", "#rec-tab-reload");
    await page.locator("#rec-pane-reload").waitFor({ state: "visible" });
    await key("#rec-tab-reload", "End", "#rec-tab-i2c");
    await key("#rec-tab-i2c", "ArrowRight", "#rec-tab-pulse");
    await page.setViewportSize({width: 390, height: 844});
    for (const hash of ["#wld", "#pulse-seed", "#recorded"]) {
      await open(hash);
      await fit(hash);
    }
    assert.deepEqual(errors, []);
    console.log("Studio offline navigation, keyboard and viewport checks passed");
  } finally {
    await browser.close();
  }
})().catch(error => { console.error(error); process.exitCode = 1; });
