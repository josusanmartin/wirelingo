// node ocaml/test/studio_origin.js [path/to/wirelingo_core.bc.js]
// SPDX-License-Identifier: Apache-2.0
"use strict";

const assert = require("node:assert/strict");
const { studio, project, loader } = require("./studio_app")(process.argv[2]);

for (let id = 0; id < 3; id++) {
  const bank = id * 256;
  const base = bank + 17;
  // MOV PC takes a bank-relative offset. Loading this image at offset zero
  // instead would execute an uninitialized word at offset 19.
  const c = studio.compileWld(`protocol p { clk 50 MHz; origin ${base}; }
    reg last @ r0 = 19; pc = last; halt;`, "{}", id);
  assert.ok(c.ok, JSON.stringify(c.errors));
  assert.equal(c.baseAddress, base);
  const built = project(c);
  assert.ok(built.ok, built.error);
  const sim = studio.simulateMultiCore(built.spec);
  assert.ok(sim.ok, JSON.stringify(sim.errors));
  const t = sim.cores[id];
  assert.equal(t.base, base);
  assert.deepEqual(t.pc.slice(0, 4), [base, base + 1, base + 2, base + 2]);
  assert.equal(t.finalState.halted, 1);
  assert.equal(t.finalState.fault, 0);
  const gen = loader();
  assert.ok(gen.ok, gen.error);
  const out = gen.exp.cores[0];
  assert.equal(out.base, base);
  assert.ok(gen.text.includes("CORE" + id + "_BASE = 0x" + base.toString(16).padStart(3, "0")));
  assert.deepEqual(out.wordsHex, c.wordsHex);
  assert.deepEqual(out.configWrites.slice(-2).map(w => w.dataU32), [base, base | ((base + 2) << 16)]);
  assert.deepEqual(gen.exp.writes.filter(w => w.addr < 1024).map(w => w.addr), [base, base + 1, base + 2]);

  for (const origin of [bank, base, bank + 255]) {
    const source = ".origin " + origin + "\nspin: jmp spin";
    const spec = { cores: [{ id, source }], maxCycles: 4 };
    const r = studio.simulateMultiCore(spec);
    const w = studio.exportHostWrites(spec);
    assert.ok(r.ok && w.ok);
    assert.deepEqual(r.cores[id].pc, Array(4).fill(origin));
    assert.equal(w.cores[0].base, origin);
    assert.deepEqual(w.cores[0].wordsHex, studio.assemble(source, "{}", origin).relocatedHex);
  }
  for (const source of [".origin " + (bank + 255) + "\nnop\nhalt",
                        ".origin " + ((id + 1) % 3) * 256 + "\nhalt"]) {
    const spec = { cores: [{ id, source }] };
    assert.equal(studio.simulateMultiCore(spec).ok, false);
    assert.equal(studio.exportHostWrites(spec).ok, false);
  }
}
// An invalid dynamic target fetches an unwritten zero in the software model,
// which jumps out of core 1's bank. Report the bank fault separately from HALT.
const r = studio.simulateMultiCore({ cores: [{ id: 1, source: "ldi r0, 19\nmov pc, r0" }], maxCycles: 10 });
assert.ok(r.ok);
assert.equal(r.cores[1].base, 256);
assert.equal(r.cores[1].fault[0], 0);
assert.equal(r.cores[1].fault.at(-1), 1);
assert.equal(r.cores[1].finalState.fault, 1);
console.log("PASS Studio program origin, PC trace, loader addresses and bank faults");
