// Check preset claims against the examples and the bundled compiler.
// SPDX-License-Identifier: Apache-2.0
"use strict";

const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const root = path.resolve(__dirname, "../..");
const { WirelingoCore } = require(process.argv[2] || "../../web/studio/wirelingo_core.js");

global.window = {};
require("../../web/studio/presets.js");
const examples = path.join(root, "ocaml/dsl/examples");
const shipped = window.WIRELINGO_WLD_PRESETS;
assert.deepEqual(shipped.map(p => p.filename).sort(),
                 fs.readdirSync(examples).filter(f => f.endsWith(".wld")).sort());
for (const p of shipped) {
  assert.equal(p.source, fs.readFileSync(path.join(examples, p.filename), "utf8"));
  const c = WirelingoCore.studio.compileWld(p.source, JSON.stringify(p.defines), 0);
  assert.equal(c.ok, true, p.filename);
  assert.equal(c.clkMhz, p.clockMhz);
  const count = c.budgets.length;
  assert.ok(count > 0 && c.budgets.every(b => b.ok), p.filename);
  assert.ok(p.badge.startsWith(c.wordCount + "w · " + count + " @budgets"), p.badge);
  assert.ok(p.expectedNote.startsWith(count + "/" + count + " @budgets PASS"), p.expectedNote);
}
const sources = new Set();
for (const p of window.WIRELINGO_STUDIO_PRESETS) {
  for (const c of p.cores) {
    if (!c.enabled || ["heartbeat.pasm", "taught_pulse_A.pasm", "bmc8_rx.pasm", "bmc8_tx.pasm"].includes(c.label)) continue;
    assert.equal(c.source, fs.readFileSync(path.join(root, "firmware", c.label), "utf8"), c.label);
    sources.add(c.label);
  }
}
assert.ok(sources.size >= 7);
console.log("PASS", shipped.length, "compiled DSL examples and", sources.size, "assembly sources");
