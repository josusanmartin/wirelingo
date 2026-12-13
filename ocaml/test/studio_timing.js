// Exercise the public compiler API exported by the built browser bundle.
// SPDX-License-Identifier: Apache-2.0
"use strict";

const assert = require("node:assert/strict");
const { WirelingoCore } = require(process.argv[2] || "../../web/studio/wirelingo_core.js");

function compile(source) {
  return WirelingoCore.studio.compileWld(source, "{}", 0);
}

function repeatedPulse(branch, limit) {
  return compile(`
protocol reentry { clk 50 MHz; clkdiv 1; pin tx = uio0; shift_out right; }
reg sel @ r0 = 0;
reg target @ r1 = 2;
loop {
    @point rise;
    drive tx = 1;
    if (sel != 0) { delay 20 cycles; }
    @point fall;
    drive tx = 0;
    sel = 1;
    ${branch}
}
@budget width: rise.enter -> fall.enter ${limit};`);
}

for (const branch of ["pc = target;", "osr = target; shift_out 8 -> pc;"]) {
  const bad = repeatedPulse(branch, "<= 5 cycles");
  assert.equal(bad.ok, false);
  assert.match(bad.errors[0].msg, /actual \[2, 22\]/);
  const valid = repeatedPulse(branch, "in 2 cycles..22 cycles");
  assert.equal(valid.ok, true);
  assert.deepEqual(valid.budgets.map(b => [b.minTicks, b.maxTicks]), [[2, 22]]);
}

const stop = `protocol stop { clk 50 MHz; }
loop { @point a; nop; @point b; halt; }
@budget stop: a.enter -> b.`;
assert.equal(compile(stop + "enter == 1 cycles;").ok, true);
const bad = compile(stop + "done == 1 cycles;");
assert.equal(bad.ok, false);
assert.match(bad.errors[0].msg, /HALT never completes/);
console.log("PASS browser timing bounds for re-entry and halt");

function interval(body, limit, divider = 1) {
  return compile(`protocol long_period { clk 50 MHz; clkdiv ${divider}; }
loop { @point a; ${body} @point b; nop; }
@budget duration: a.enter -> b.enter ${limit};`);
}

// Six words. One loop initialization tick plus 2^11 iterations of 2^21 ticks.
const repeat = "repeat 2048 { delay 2097152 cycles; }";
const over = interval(repeat, "<= 2 cycles");
assert.equal(over.ok, false);
assert.match(over.errors[0].msg, /actual \[4294967297, 4294967297\] ticks/);
assert.equal(over.budgets[0].maxTicks, 4294967297);
const exact = interval(repeat, "== 4294967297 cycles", 1.5);
assert.ok(exact.ok, JSON.stringify(exact.errors));
const [wide] = exact.budgets;
assert.deepEqual([wide.minTicks, wide.maxTicks, wide.minClk, wide.maxClk],
  [4294967297, 4294967297, 6442450945, 6442450946]);
assert.equal(exact.certLeanOk, false);
assert.match(exact.certError, /nested countdown/);
assert.equal(interval(repeat, "== 85899345940 ns").ok, true);
assert.equal(interval(repeat, "<= 85899345939 ns").ok, false);
assert.equal(interval("nop;", ">= (1 << 32) cycles").ok, false);
assert.equal(interval("delay (1 << 32) cycles;", "<= 1 cycles").ok, false);

for (const [ticks, div, lo, hi] of [
  [65536, 65535, 4294901760, 4294901760],
  [65535, 65535.5, 4294868992, 4294868993],
]) {
  const c = interval(`delay ${ticks} cycles;`, `== ${ticks} cycles`, div);
  assert.ok(c.ok, JSON.stringify(c.errors));
  assert.deepEqual([c.budgets[0].minClk, c.budgets[0].maxClk], [lo, hi]);
  assert.ok(c.pasm.includes(`[${lo}, ${hi}] clk`));
  assert.equal(c.certLeanOk, true, c.certError);
  const cert = JSON.parse(c.certJson);
  assert.deepEqual([cert.claimedMinClk, cert.claimedMaxClk], [lo, hi]);
}
// Keep adjacent clock bounds distinct even above Number.MAX_SAFE_INTEGER.
const huge = interval("repeat 16384 { delay 16777216 cycles; }", ">= 1 cycles", 65535.5);
assert.ok(huge.ok, JSON.stringify(huge.errors));
assert.deepEqual([huge.budgets[0].minClk, huge.budgets[0].maxClk],
  ["18014261070594047", "18014261070594048"]);
console.log("PASS browser wide tick and clock bounds with certificate counts");

function operands(body, defines = {}) {
  return WirelingoCore.studio.compileWld(
    "protocol narrow { clk 50 MHz; } " + body + " halt;", JSON.stringify(defines), 0);
}
for (const body of [
  "drive (1 << 32) = 1;",
  "reg x = 4294967295;",
  "reg x = 65536 * 65536 + 5;",
  "reg x = 0x7fffffffffffffff;",
  "repeat (1 << 32) { nop; }",
  "wait_high ui0 timeout (1 << 32);",
  "const N = 1 << 32; drive N = 1;",
  "reg x = 2; x += 65536 * 65536;",
]) assert.equal(operands(body).ok, false, body);
assert.equal(operands("drive N = 1;", { N: "-0xffffffff" }).ok, false);
const same = operands("reg x = -1; osr = 0xffffffff;");
assert.ok(same.ok && same.wordsHex.length === 3);
for (const c of [
  operands("const N = 1 << 32; reg x = (N >> 16) - 1; osr = N - 1;"),
  operands("reg x = N >> 16; osr = N;", { N: "0xffffffff" }),
  operands("reg x = N; osr = N;", { N: "-1" }),
]) {
  assert.ok(c.ok, JSON.stringify(c.errors));
  assert.deepEqual(c.wordsHex, same.wordsHex);
}
console.log("PASS browser constant operands checked before narrowing");

for (const body of [
  "reg v2 @ r0 = 7; reg x @ r1 = v2;",
  "reg t @ r0 = 1; if (!t) { flag set 0; }",
  "reg T @ r0 = 1; while (!T) { nop; }",
]) assert.equal(operands(body).ok, false, body);
assert.equal(operands("reg n = 7; repeat n { nop; }", { n: 2 }).ok, false);
function taken(cond) {
  const c = operands("reg t @ r0 = 1; if (" + cond + ") { flag set 0; }");
  assert.ok(c.ok, JSON.stringify(c.errors));
  const r = WirelingoCore.studio.simulateMultiCore({ cores: [{ id: 0, source: c.pasm }], maxCycles: 8 });
  assert.ok(r.ok);
  return r.cores[0].pc.includes(2);
}
assert.equal(taken("t == 0"), false);
assert.equal(taken("!timeout"), true);
console.log("PASS browser DSL register and timeout disambiguation");

const branch = `protocol branch { clk 50 MHz; }
reg x @ r0 = 0;
loop { @point a; if (x) { delay 20 cycles; } @point b; nop; }
@budget known: a.enter -> b.enter `;
for (const limit of ["<= 1 cycles;", "<= 419 ns;"]) {
  const c = compile(branch + limit);
  assert.ok(c.ok && c.budgets[0].maxTicks === 1);
  assert.equal(c.certLeanOk, false);
  assert.match(c.certError, /interval \[1, 21\] ticks.*does not prove/);
}
const broad = compile(branch + "in 20 ns..420 ns;");
assert.ok(broad.ok && broad.certLeanOk);
assert.equal(JSON.parse(broad.certJson).claimedMaxTicks, 21);
const fallback = compile(branch + "== 1 cycles; @budget other: b.enter -> a.enter == 1 cycles;");
assert.ok(fallback.ok && fallback.certLeanOk);
assert.equal(JSON.parse(fallback.certJson).budget, "other");
const stall = interval("nop;", "== 1 cycles");
assert.ok(stall.ok && stall.certLeanOk);
const moment = compile("protocol q {clk 50 MHz;} loop { @point a; nop; nop; } " +
  "@budget same: a.enter -> a.done == 0 cycles;");
assert.ok(moment.ok && moment.budgets[0].maxTicks === 0);
assert.equal(moment.certLeanOk, false);
assert.match(moment.certError, /same-instruction/);
console.log("PASS browser certificate interval and event binding");
