// Run with node ocaml/test/studio_fifo.js after building the Studio bundle.
// Isolate each case so a blocked RX drain fails instead of hanging the test run.
// SPDX-License-Identifier: Apache-2.0
"use strict";

const assert = require("node:assert/strict");
const { spawnSync } = require("node:child_process");

function simulate(studio, cores, maxCycles) {
  const r = studio.simulateMultiCore({ cores, maxCycles, sampleStride: 1 });
  assert.ok(r.ok, JSON.stringify(r.errors));
  assert.equal(r.summary.cyclesRun, maxCycles);
  assert.equal(r.samples.cycle.at(-1), maxCycles - 1);
  return r.cores;
}

const cases = {
  snapshot(studio) {
    const [writer, timer] = simulate(studio, [
      { source: "in ticks, 32\npush block\nhalt" },
      { source: "mov r0, ticks" },
    ], 10);
    assert.deepEqual(writer.rxFifoU32, [0]);
    assert.equal(writer.finalState.ticks, 10);
    assert.equal(timer.finalState.ticks, 10);
    assert.equal(timer.finalState.r0, 9);
    assert.equal(timer.finalState.r0, timer.r0.at(-1));
  },
  continuous(studio) {
    const [c] = simulate(studio, [
      { source: ".shift_in left autopush 32\nin ticks, 32" },
    ], 50);
    assert.deepEqual(c.rxFifoU32, [0, 1, 2, 3, 4, 5, 6, 7]);
    assert.equal(c.finalState.ticks, 50);
    assert.equal(c.finalState.stalled, 1);
  },
  joined(studio) {
    const [c] = simulate(studio, [
      { source: ".fifo join_tx\nhalt", txFifo: [11, 22] },
    ], 20);
    assert.equal(c.rxCount.at(-1), 2); // STATUS includes the second TX stage
    assert.deepEqual(c.rxFifoU32, []); // the host cannot pop it
    assert.equal(c.finalState.ticks, 20);
  },
  refill(studio) {
    for (const joined of [false, true]) {
      const txFifo = Array.from({ length: 32 }, (_, i) => i + 1);
      const source = (joined ? ".fifo join_tx\n" : "") + "pull block\nmov r0, osr\nadd r1, 1";
      const [c] = simulate(studio, [{ source, txFifo }], 150);
      assert.equal(c.finalState.r1, txFifo.length);
      assert.deepEqual(txFifo.map((_, i) => c.r0[3 * i + 1]), txFifo);
    }
  },
  openDrain(studio) {
    const r = studio.exportHostWrites({ cores: [{ source: "halt" }], pinOutInit: 3, odMask: 3 });
    assert.ok(r.ok, JSON.stringify(r.errors));
    for (const writes of [r.globalWrites, r.writes]) {
      const preset = writes.findIndex(w => w.addr === 0x809 && w.dataU32 === 3);
      const enable = writes.findIndex(w => w.addr === 0x807 && w.dataU32 === 3);
      assert.ok(preset >= 0 && preset < enable, "release both lines before enabling open drain");
    }
  },
};

if (process.argv[2]) {
  const { WirelingoCore } = require("../../web/studio/wirelingo_core.js");
  cases[process.argv[2]](WirelingoCore.studio);
} else {
  for (const name of Object.keys(cases)) {
    const result = spawnSync(process.execPath, [__filename, name], { timeout: 5000, stdio: "inherit" });
    if (result.status !== 0) {
      console.error("FAIL", name, result.error?.code || result.status);
      process.exitCode = 1;
    } else {
      console.log("PASS", name);
    }
  }
}
