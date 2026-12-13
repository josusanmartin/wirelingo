// File-only Studio clock transfer test. Run with local Playwright and Chromium.
// SPDX-License-Identifier: Apache-2.0
"use strict";

const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { pathToFileURL } = require("node:url");
const { chromium } = require("playwright");

const root = path.resolve(__dirname, "../../web/studio");
const bundle = path.resolve(process.argv[2] || path.join(root, "wirelingo_core.js"));

(async () => {
  const browser = await chromium.launch({ executablePath: process.env.WL_BROWSER || undefined });
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "wld-clock-"));
  try {
    const context = await browser.newContext({ offline: true, reducedMotion: "reduce" });
    const errors = [];
    await context.route(/^https?:/i, route => {
      errors.push("unexpected external request");
      return route.abort();
    });
    const page = await context.newPage();
    page.on("pageerror", error => errors.push(error.message));
    // Exercise the real controls, app and browser compiler in isolation from
    // optional evidence assets and presets. Supply the WLD source ourselves.
    const html = fs.readFileSync(path.join(root, "index.html"), "utf8")
      .replace(/<script[^>]*>[\s\S]*?<\/script>/g, "")
      .replace(/<link[^>]*>/g, "");
    const file = path.join(dir, "index.html");
    fs.writeFileSync(file, html);
    await page.goto(pathToFileURL(file).href);
    await page.evaluate(() => {
      window.WIRELINGO_STUDIO_PRESETS = [];
      window.WIRELINGO_WLD_PRESETS = [];
      window.WirelingoTraces = { fragment: () => "#traces" };
    });
    await page.addScriptTag({ path: bundle });
    await page.addScriptTag({ path: path.join(root, "app.js") });
    assert.deepEqual(errors, []);
    for (const clock of [25, 14.31818, 48, 6.25, 50]) {
      const data = await page.evaluate(mhz => {
        const el = id => document.getElementById(id);
        el("ide-mode-wld").click();
        el("wld-max-cycles").value = "100";
        el("wld-code-editor").value = `
          protocol clock { clk ${mhz} MHz; }
          loop { @point hi; drive uo0 = 1 for 3 cycles; @point lo; drive uo0 = 0 for 2 cycles; }
          @budget high: hi.enter -> lo.enter == 3 cycles;`;
        el("btn-wld-compile-run").click();
        const wld = window.WirelingoStudio.buildVcd();
        el("btn-wld-load-pasm").click();
        const pasm = window.WirelingoStudio.buildVcd();
        const selector = el("sim-clock-mhz");
        return { wld, pasm, selected: selector.value,
          options: Array.from(selector.options, option => option.value) };
      }, clock);
      assert.deepEqual(errors, []);
      assert.equal(data.selected, String(clock));
      assert.deepEqual(data.options, [...new Set(["50", "48", String(clock)])]);
      for (const trace of [data.wld, data.pasm]) {
        assert.ok(trace.includes(`clockMhz=${clock} `));
        const rises = Array.from(trace.matchAll(/^#(\d+)\n(?:\$dumpvars\n)?1!$/gm), m => Number(m[1]));
        assert.equal(rises.length, 100);
        rises.forEach((ps, i) => assert.equal(ps, Math.round(i * (1e6 / clock))));
      }
    }
    console.log("PASS Studio clock survives WLD to PASM transfer and VCD on five clocks");
  } finally {
    await browser.close();
    fs.rmSync(dir, { recursive: true, force: true });
  }
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
