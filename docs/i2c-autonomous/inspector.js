"use strict";

const trace = snapshotTrace;
const element = (id) => document.getElementById(id);
const hex = (value, width = 2) => value.toString(16).toUpperCase().padStart(width, "0");
const address = (value) => "0x" + hex(value);
const map = element("registers");
const registerSelect = element("register");
const simulation = element("simulation");
const transferSelect = element("transfer");
const resultBytes = element("transfer-bytes");
const recoveryField = element("recovery-field");
const recoveryPrefix = element("recovery-prefix");
const recoveryEnding = element("recovery-ending");
const registerButtons = [];
const learned = new Set(Object.keys(trace.learned).map(Number));
let selected = 0;

function byteValue(register) {
  const packed = trace.tableWords[Math.floor(register / 4)];
  return packed.slice(2 * (register % 4), 2 * (register % 4 + 1));
}

function labelFor(transfer) {
  const {addr, addr_ack, rw, data, registers} = transfer;
  if (!addr_ack) return "Address " + address(addr) + " NACKed";
  if (rw === "W") {
    if (!data.length) return "Address " + address(addr) + " ACKed";
    return (data.length > 1 ? "Set pointer, reject data · " : "Set pointer · ") + address(data[0]);
  }
  if (registers.length === 1) return "Read " + address(registers[0]);
  if (registers.length > 1) {
    const low = registers[0];
    const high = registers.at(-1);
    return "Read " + address(low) + "–" + address(high) + (high < low ? " · wrap" : "");
  }
  return "Read from " + address(addr);
}

function displayByte(value, annotation, register) {
  const chip = document.createElement(register === undefined ? "span" : "button");
  chip.className = "byte";
  chip.append(value);
  if (annotation) {
    const caption = document.createElement("small");
    caption.textContent = annotation;
    chip.append(caption);
  }
  if (register !== undefined) {
    chip.type = "button";
    chip.dataset.register = register;
    chip.setAttribute("aria-label", "Inspect " + address(register) + ", value " + value);
    chip.addEventListener("click", () => chooseRegister(register));
  }
  return chip;
}

function chooseRegister(register) {
  registerButtons[selected].tabIndex = -1;
  registerButtons[selected].setAttribute("aria-pressed", "false");
  selected = register;
  registerButtons[selected].tabIndex = 0;
  registerButtons[selected].setAttribute("aria-pressed", "true");
  registerSelect.value = selected;
  for (const button of resultBytes.querySelectorAll("button")) {
    const current = Number(button.dataset.register) === selected;
    button.classList.toggle("chosen", current);
    button.setAttribute("aria-pressed", String(current));
  }
  const wordIndex = Math.floor(selected / 4);
  const lane = selected % 4;
  const source = learned.has(selected) ? "Captured value " : "Unseen register returns ";
  element("register-summary").textContent = address(selected) + " · " + source + byteValue(selected) +
    " · byte " + (lane + 1) + " of 4, MSB first";
  element("word-title").textContent = "SRAM word 0x" + hex(trace.tableBase + wordIndex, 3);
  const packed = element("packed");
  packed.replaceChildren();
  for (let i = 0; i < 4; i++) {
    const chip = displayByte(byteValue(4 * wordIndex + i));
    chip.classList.toggle("chosen", i === lane);
    packed.append(chip);
  }
}

function renderTransfer(selectByte) {
  const record = trace.simulations[simulation.value];
  const transfer = record.transfers[Number(transferSelect.value)];
  const activeRegisters = new Set(transfer.registers);
  if (transfer.rw === "W" && transfer.acks[0]) activeRegisters.add(transfer.data[0]);
  for (const [register, button] of registerButtons.entries()) {
    const active = activeRegisters.has(register);
    button.classList.toggle("in-transfer", active);
    button.textContent = active || learned.has(register) ? byteValue(register) : "";
  }
  resultBytes.replaceChildren();
  for (const [index, value] of transfer.data.entries()) {
    const register = transfer.registers[index];
    const isWrite = transfer.rw === "W";
    const annotation = isWrite ? (transfer.acks[index] ? "ACK" : "NACK") : address(register);
    const chip = displayByte(hex(value), annotation, register);
    chip.classList.toggle("refused", isWrite && !transfer.acks[index]);
    resultBytes.append(chip);
  }
  let summary = labelFor(transfer);
  if (transfer.addr_ack && transfer.rw === "R" && transfer.acks.at(-1) === false) {
    summary += ". Controller NACKed the final byte.";
  }
  element("transfer-summary").textContent = summary;
  element("transfer-timing").textContent = "Address sampled at " + (transfer.t / 1e6).toFixed(3) +
    " µs · " + (transfer.end === "Sr" ? "repeated START" : "STOP") + " follows";
  chooseRegister(selectByte && activeRegisters.size ? activeRegisters.values().next().value : selected);
}

function renderSimulation(preferredTransfer) {
  const record = trace.simulations[simulation.value];
  transferSelect.replaceChildren();
  for (const [index, transfer] of record.transfers.entries()) {
    transferSelect.add(new Option(labelFor(transfer), index));
  }
  const wrap = record.transfers.findIndex((transfer) => transfer.registers.includes(0xff) && transfer.registers.includes(0));
  transferSelect.selectedIndex = preferredTransfer ?? Math.max(0, wrap);
  const timing = element("timing");
  timing.replaceChildren();
  for (const [key, label] of [["period", "SCL period"], ["tLOW", "SCL low"], ["tHIGH", "SCL high"], ["tSU;DAT", "Minimum SDA setup"]]) {
    const line = document.createElement("div");
    const name = document.createElement("dt");
    const value = document.createElement("dd");
    name.textContent = label;
    value.textContent = (record.timing[key] / 1e6).toFixed(3) + " µs";
    line.append(name, value);
    timing.append(line);
  }
  renderTransfer(preferredTransfer === undefined);
}

function renderRecovery() {
  const bits = Number(recoveryPrefix.value);
  const record = trace.recovery.find(row => row.field === recoveryField.value &&
    row.prefix_bits === bits && row.ending === recoveryEnding.value);
  element("recovery-byte").textContent = "The next read returned " + address(record.read_byte) +
    " from register 0x12.";
  const addressClocks = record.field === "pointer" ? "9 for the address and ACK, " : "";
  element("recovery-clocks").textContent = "The pins recorded " + record.observed_clocks_before_boundary +
    " SCL rising edges before " + record.ending + " (" + addressClocks + bits +
    " for the partial byte and 1 to signal the boundary).";
}

function addAxis(label, classes = "") {
  const marker = document.createElement("span");
  marker.className = "axis " + classes;
  marker.textContent = label;
  marker.setAttribute("aria-hidden", "true");
  map.append(marker);
}

addAxis("");
for (let column = 0; column < 16; column++) {
  addAxis("+" + hex(column, 1), column < 8 ? "column" : "column wide-axis");
}
for (let register = 0; register < 4 * trace.tableWords.length; register++) {
  if (register % 8 === 0) {
    addAxis(address(register), register % 16 === 0 ? "" : "narrow-axis");
  }
  const button = document.createElement("button");
  const source = learned.has(register) ? "captured" : "fallback";
  button.type = "button";
  button.tabIndex = -1;
  button.title = address(register) + " · " + byteValue(register) + " (" + source + ")";
  button.setAttribute("aria-label", button.title);
  button.setAttribute("aria-pressed", "false");
  button.classList.toggle("learned", learned.has(register));
  button.addEventListener("click", () => chooseRegister(register));
  map.append(button);
  registerButtons.push(button);
  registerSelect.add(new Option(address(register), register));
}

map.addEventListener("keydown", (event) => {
  const columns = Number(getComputedStyle(map).getPropertyValue("--columns"));
  const moves = {ArrowLeft: -1, ArrowRight: 1, ArrowUp: -columns, ArrowDown: columns};
  if (!(event.key in moves)) return;
  event.preventDefault();
  const register = selected + moves[event.key];
  if (register >= 0 && register < registerButtons.length) {
    chooseRegister(register);
    registerButtons[register].focus();
  }
});

for (const transfer of trace.captureTransfers) {
  const line = document.createElement("li");
  const operation = transfer.rw === "W" ? "Pointer write to " : "Read from ";
  const payload = document.createElement("code");
  payload.textContent = transfer.data.map((value) => hex(value)).join(" ");
  line.append(operation + address(transfer.addr) + " · ", payload,
    transfer.end === "Sr" ? " · repeated START follows" : " · STOP follows");
  element("original").append(line);
}

element("capture-count").textContent = trace.captureWords;
element("observed-count").textContent = learned.size;
element("table-count").textContent = trace.tableWords.length;
element("bank-heading").textContent = "Core " + trace.core + " instruction bank";
const freeWords = trace.bankWords - trace.instructions - trace.tableWords.length;
const bank = [["code", trace.instructions, "instruction words"], ["table", trace.tableWords.length, "table words"],
  ["free", freeWords, "unused words"]];
for (const [key, length, label] of bank) {
  element(key + "-area").style.flexGrow = length;
  element(key + "-label").textContent = length + " " + label;
}

simulation.addEventListener("change", () => renderSimulation(transferSelect.selectedIndex));
transferSelect.addEventListener("change", () => renderTransfer(true));
registerSelect.addEventListener("change", () => chooseRegister(Number(registerSelect.value)));
renderSimulation();
for (let bits = 1; bits <= 7; bits++) recoveryPrefix.add(new Option(bits, bits));
recoveryPrefix.value = "7";
for (const control of [recoveryField, recoveryPrefix, recoveryEnding]) {
  control.addEventListener("change", renderRecovery);
  control.disabled = false;
}
renderRecovery();
for (const input of [simulation, transferSelect, registerSelect]) input.disabled = false;
