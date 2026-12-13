// Bound execution so a compiler liveness regression cannot hang the test.
// SPDX-License-Identifier: Apache-2.0
"use strict";

const assert = require("node:assert/strict");
const path = require("node:path");
const { spawnSync } = require("node:child_process");

if (process.argv[3] !== "--child") {
  const bundle = path.resolve(process.argv[2] || path.join(__dirname, "../../web/studio/wirelingo_core.js"));
  const run = spawnSync(process.execPath, [__filename, bundle, "--child"], {
    timeout: 15000, stdio: "inherit",
  });
  if (run.error) throw run.error;
  assert.equal(run.status, 0);
} else {
  const { studio } = require(process.argv[2]).WirelingoCore;
  const program = studio.compileWld(`
    protocol latch { clk 50 MHz; side_set 1 opt; side_pins uo0; }
    reg x = 0;
    if (pin p0) {
      loop { x = 1; drive side 1 for 3 cycles; drive side 0 for 5 cycles; }
    }
    if (x) { drive side 1 for 8 cycles; }
    else { drive side 1 for 4 cycles; }
    drive side 0 for 3 cycles;`, {}, 0);
  assert.ok(program.ok, JSON.stringify(program.errors));
  for (const level of [0, 1]) {
    const result = studio.simulateMultiCore({
      cores: [{ id: 0, source: program.pasm }], maxCycles: 32, pullUps: level,
    });
    assert.ok(result.ok, JSON.stringify(result.errors));
    const period = level ? "111000000" : "1111000000";
    assert.ok(result.samples.uo.join("").includes(period.repeat(2)));
  }
  console.log("PASS Studio compiler termination and both conditional loop paths");

  const header = "protocol counts { clk 50 MHz; side_set 1 opt; side_pins uo0; } ";
  const compile = body => studio.compileWld(header + body, {}, 0);
  const groups = compile(`
    reg x = 3;
    loop {
      @point start;
      repeat x side 0 { drive side 1 for 3 cycles; drive side 0 for 2 cycles; }
      drive side 0 for 8 cycles;
    }
    @budget period: start.enter -> start.enter == 29 cycles;`);
  assert.ok(groups.ok, JSON.stringify(groups.errors));
  assert.equal(groups.budgets[0].maxTicks, 29);
  const sim = studio.simulateMultiCore({ cores: [{ source: groups.pasm }], maxCycles: 70 });
  assert.ok(sim.ok, JSON.stringify(sim.errors));
  assert.ok(sim.samples.uo.join("").includes(("111000111000111" + "0".repeat(14)).repeat(2)));
  const nested = n => compile("reg x = 2; " + "repeat x { ".repeat(n) + "nop; " + "}".repeat(n));
  assert.ok(nested(3).ok);
  const pressure = nested(4);
  assert.equal(pressure.ok, false);
  assert.match(pressure.errors[0].msg, /more than 4 simultaneous registers/);
  console.log("PASS Studio repeat count snapshots, reuse and counter pressure");
}
