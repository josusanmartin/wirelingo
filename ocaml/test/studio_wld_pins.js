// Public Studio API, including the pin assignment used for a compiled WLD.
// SPDX-License-Identifier: Apache-2.0
"use strict";

const assert = require("node:assert/strict");
const { studio } = require(process.argv[2] || "../../web/studio/wirelingo_core.js").WirelingoCore;

function build(core, config, body) {
  const compiled = studio.compileWld(
    `protocol pins { clk 50 MHz; ${config} } loop { ${body} }`, {}, core);
  assert.ok(compiled.ok, JSON.stringify(compiled.errors));
  return compiled;
}

function run(compiled, initialOe) {
  const owners = Object.fromEntries(compiled.drivenPins.map(p => [p, compiled.core]));
  const result = studio.simulateMultiCore({
    cores: [{ id: compiled.core, source: compiled.pasm }],
    pinOwners: owners, pinOeInit: initialOe, maxCycles: 31,
  });
  assert.ok(result.ok, JSON.stringify(result.errors));
  return result.samples;
}

for (const core of [0, 1, 2]) {
  const body = "drive uio0 = 1 for 7 cycles; drive uio0 = 0 for 5 cycles; " +
    "drive uio0 = hiz side 0 for 3 cycles;";
  for (const config of ["side_set 1; side_pins uio0;", "side_set 1 opt; side_pins uio0;"]) {
    const compiled = build(core, config, body);
    assert.deepEqual(compiled.drivenPins, [0]);
    for (const initial of [0, 1]) {
      const samples = run(compiled, initial);
      assert.equal(samples.uioOut.join(""), "111111100000000".repeat(2) + "1");
      assert.equal(samples.uioOe.join(""), "111111111111000".repeat(2) + "1");
      assert.deepEqual(samples.uioIn, samples.uioOut);
    }
  }
  const implicit = build(core, "side_set 1;",
    "drive side 1 for 3 cycles; drive side 0 for 4 cycles;");
  assert.deepEqual(implicit.drivenPins, [0]);
  assert.equal(run(implicit, 1).uioIn.join(""), "1110000".repeat(4) + "111");
}
assert.deepEqual(build(0, "side_set 2 opt; side_pins v7;", "drive side 2;").drivenPins, [0, 31]);
assert.deepEqual(build(0, "side_set 1 opt; side_pins uio0;", "nop;").drivenPins, []);
assert.deepEqual(build(0, "out_pins uio0 0; set_pins uio1 0;", "nop;").drivenPins, []);
console.log("PASS Studio WLD pad drive, release and implicit side base on three cores");
