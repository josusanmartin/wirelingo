// Check clock fields through Studio assembly, simulation and host register export.
// SPDX-License-Identifier: Apache-2.0
"use strict";

const assert = require("node:assert/strict");
const { studio } = require(process.argv[2] || "../../web/studio/wirelingo_core.js").WirelingoCore;

function job(overrides, clockMhz = 50) {
  return {
    maxCycles: 12, clockMhz,
    cores: [{ id: 0, source: ".program clk\n.clkdiv 4\npin 8, hi\npin 8, lo", overrides }],
  };
}

function register(spec) {
  const result = studio.exportHostWrites(spec);
  assert.ok(result.ok, JSON.stringify(result.errors));
  return result.writes.find(w => w.addr === 0x400).dataU32;
}

for (const [clock, raw] of [[50, 0xffffff], [48, 2560001], [14.31818, 257], [49.99996, 256]]) {
  const div = raw / 256;
  const c = studio.compileWld(`protocol test { clk ${clock} MHz; clkdiv ${div}; }
    loop { @point a; nop; }
    @budget period: a.enter -> a.enter == 1 cycles;`, {}, 0);
  assert.ok(c.ok, JSON.stringify(c.errors));
  assert.equal(c.clkMhz, clock);
  assert.equal(c.tickNs, (1e9 / (clock * 1e6)) * div);
  assert.deepEqual([c.budgets[0].minClk, c.budgets[0].maxClk], [Math.floor(div), Math.ceil(div)]);
  const assembled = studio.assemble(c.pasm, {}, 0);
  assert.ok(assembled.ok, JSON.stringify(assembled.errors));
  assert.equal(assembled.config.clkdiv, raw);
  assert.equal(assembled.config.clkdivFloat, div);
  const spec = job({ clkdivFloat: assembled.config.clkdivFloat }, c.clkMhz);
  assert.equal(register(spec), raw);
  const run = studio.simulateMultiCore(spec);
  assert.ok(run.ok);
  assert.equal(run.summary.clockMhz, clock);
}

for (const [overrides, raw] of [
  [{}, 1024], [{ clkdiv: "1.5" }, 384], [{ clkdivReg: "0x123" }, 291],
  [{ clkdivFloat: 2, clkdiv: 3 }, 512], [{ clkdivReg: 256, clkdivFloat: 2 }, 256],
]) assert.equal(register(job(overrides)), raw);

for (const bad of [
  { clkdivReg: 256.5 }, { clkdivReg: 2 ** 32 + 256 }, { clkdivReg: [256] },
  { clkdiv: Infinity }, { clkdiv: 0 }, { clkdiv: true }, { clkdiv: "bad" },
  { clkdivFloat: 0.5, clkdiv: 1 }, { clkdivFloat: NaN }, { clkdivFloat: 65536 },
]) {
  const item = job(bad);
  assert.equal(studio.simulateMultiCore(item).ok, false);
  assert.equal(studio.exportHostWrites(item).ok, false);
}
for (const clock of [0, -1, NaN, Infinity, true, "bad"]) {
  assert.equal(studio.simulateMultiCore(job({}, clock)).ok, false);
}
console.log("PASS Studio divider round trip, clock precision and invalid overrides");
