// node ocaml/test/studio_crc.js [path/to/wirelingo_core.bc.js]
// SPDX-License-Identifier: Apache-2.0
"use strict";

const assert = require("node:assert/strict");
const { studio, project, loader } = require("./studio_app")(process.argv[2]);

function compile(body, core = 0, defines = {}) {
  return studio.compileWld("protocol check { clk 50 MHz; shift_out right; }\n" + body, JSON.stringify(defines), core);
}

function check(body, core, tx, expected, poly, width, inTap, outTap, defines) {
  const c = compile(body, core, defines);
  assert.ok(c.ok, JSON.stringify(c.errors));
  const built = project(c, tx);
  assert.ok(built.ok, built.error);
  const r = studio.simulateMultiCore(built.spec);
  assert.ok(r.ok, JSON.stringify(r.errors));
  const trace = r.cores[core];
  assert.equal(trace.finalState.halted, 1);
  assert.equal(trace.crc.at(-1), expected, body);
  assert.deepEqual(c.crc, { poly, width, inTap, outTap });
  const cli = [`0x${poly.toString(16)}`, width, +inTap, +outTap].join(",");
  assert.ok(c.pasm.includes("--crc " + cli + "\n"));
  const gen = loader();
  assert.ok(gen.ok, gen.error);
  const base = 0x400 + core * 32;
  const ctrl = (poly & 65535) | (((width - 1) & 15) << 16)
    | (inTap << 20) | (outTap << 21) | ((width > 16) << 23);
  const init = gen.exp.cores[0].initWrites;
  assert.deepEqual(init.map(w => [w.addr, w.dataU32]), [[base + 6, ctrl], [base + 17, poly >>> 16], [base + 7, 0]]);
  for (const w of init) assert.ok(gen.text.includes(`spi_write_reg(${w.addrHex}, ${w.dataHex})`));
}

const out = "pull block; crc_feed out; halt;";
check("crc_init 7 8 preset 0; " + out, 0, [1], 7, 7, 8, false, true);
for (const [name, defines] of [
  ["0x80000007", {}], ["2147483655", {}], ["((1 << 31) | 7)", {}],
  ["POLY", { POLY: 0x80000007 }], ["POLY", { POLY: "0x80000007" }],
]) {
  check(`crc_init ${name} 32 preset 0; ` + out, 2, [1], 0x80000007, 0x80000007, 32, false, true, defines);
}
check("const P = 0xffffffff; crc_init P 32 preset 0; " + out, 1, [1], 0xffffffff, 0xffffffff, 32, false, true);
check("reg bit @ r1 = 1; crc_init 1 1 preset 0; crc_feed bit; halt;", 1, [], 1, 1, 1, true, false);
check("reg bit @ r1 = 1; crc_init 7 8 preset 0; crc_feed bit; " + out, 2, [0], 14, 7, 8, true, true);
// The tap also sees an ordinary one-bit shift in the same direction.
check("crc_init 7 8 preset 0; pull block; crc_feed osr; shift_out 1 -> null; halt;",
  0, [1], 14, 7, 8, false, true);
check("crc_init 7 8 preset 0; crc_init 7 8 preset 1; halt;", 0, [], 255, 7, 8, false, false);
for (const poly of ["(-1)", "(~0)", "(1 << 32)", "0x100000000", "(0xffffffff + 1)"]) {
  assert.equal(compile(`crc_init ${poly} 32; halt;`).ok, false);
}
assert.equal(compile("const P = -1; crc_init P 32; halt;").ok, false);
assert.equal(compile("crc_init P 32; halt;", 1, { P: -1 }).ok, false);
const external = compile("crc_feed out; halt;");
assert.ok(external.ok); // The caller of wlcc may supply the CRC configuration.
assert.match(project(external).error, /crc_init/);
assert.match(loader().error, /crc_init/);
assert.ok(project(compile("halt;")).ok);
assert.deepEqual(loader().exp.cores[0].initWrites, []);
console.log("PASS WLD CRC config, simulated bits and exported loader");
