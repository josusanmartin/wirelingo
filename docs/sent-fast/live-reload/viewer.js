"use strict";

const element = (id) => document.getElementById(id);
const simulation = element("simulation");
const chart = element("waveform");
const slider = element("transition");
const windowButtons = document.querySelectorAll("[data-window]");
const psPerUs = 1e6;

let selectedWindow = "all";
let selectedEdge = null;
let visibleEdges = [];
let scale;

function appendSvg(name, attrs, text) {
  const node = document.createElementNS("http://www.w3.org/2000/svg", name);
  for (const [key, value] of Object.entries(attrs)) node.setAttribute(key, value);
  if (text !== undefined) node.textContent = text;
  chart.append(node);
  return node;
}

function captures() {
  return reloadCaptures[simulation.value];
}

function comparedEdges(record) {
  const traces = [
    {id: "uart", name: "UART TX", observed: record.uart, reference: record.uart_reference,
      referenceName: "baud schedule"},
    ...record.scl.map((observed, index) => ({
      id: "scl-" + index, name: "I2C SCL", observed, reference: record.scl_reference,
      referenceName: "control read",
    })),
  ];
  return traces.flatMap((trace) => trace.observed.map(([time, level], index) => {
    const elapsed = time - trace.observed[0][0];
    const expected = trace.reference[index][0] - trace.reference[0][0];
    return {key: trace.id + "-" + index, time, level, elapsed, expected,
      error: elapsed - expected, name: trace.name, referenceName: trace.referenceName};
  }));
}

function span(record) {
  const origin = record.uart[0][0];
  const endOfUart = origin + record.uart_bytes.length / 2 * 10 * record.uart_bit_clocks * record.clock_ps;
  const end = Math.max(endOfUart, record.scl.at(-1).at(-1)[0]);
  if (selectedWindow === "all") return [origin, end];
  const load = record.loads[Number(selectedWindow)];
  const padding = Math.ceil((load.end_ps - load.start_ps) * .12);
  return [Math.max(origin, load.start_ps - padding), Math.min(end, load.end_ps + padding)];
}

function drawLane(edges, label, css, idle, high, low, left, right, start, stop) {
  const y = (level) => level ? high : low;
  let level = idle;
  for (const [time, value] of edges) {
    if (time >= start) break;
    level = value;
  }
  let path = "M" + left + " " + y(level);
  for (const [time, value] of edges) {
    if (time < start) continue;
    if (time > stop) break;
    path += "H" + scale(time).toFixed(2) + "V" + y(value);
  }
  appendSvg("line", {x1: left, x2: right, y1: low, y2: low, class: "baseline"});
  appendSvg("text", {x: 3, y: (high + low) / 2 + 4, class: "label"}, label);
  appendSvg("path", {d: path + "H" + right, class: "wave " + css});
}

function updateEdge() {
  const edge = visibleEdges[Number(slider.value)];
  selectedEdge = edge.key;
  const record = captures();
  const at = ((edge.time - record.uart[0][0]) / psPerUs).toFixed(6);
  const summary = edge.name + " → " + (edge.level ? "high" : "low") + " at " + at + " µs";
  element("edge").value = summary;
  slider.setAttribute("aria-valuetext", summary);
  const signed = edge.error > 0 ? "+" + edge.error : String(edge.error);
  element("edge-comparison").textContent = (edge.elapsed / psPerUs).toFixed(6) + " µs elapsed · " +
    (edge.expected / psPerUs).toFixed(6) + " µs " + edge.referenceName + " · " + signed + " ps";
  const load = record.loads.find((item) => item.start_ps < edge.time && edge.time < item.end_ps);
  element("edge-window").textContent = load ? "During the " + load.target + " bank write" : "Outside the bank writes";
  const x = scale(edge.time);
  element("cursor-line").setAttribute("x1", x);
  element("cursor-line").setAttribute("x2", x);
}

function redraw() {
  const record = captures();
  const origin = record.uart[0][0];
  const [start, stop] = span(record);
  const width = Math.round(chart.getBoundingClientRect().width);
  const left = 77, right = width - 17, axis = 192;
  scale = (time) => left + (time - start) * (right - left) / (stop - start);
  chart.setAttribute("viewBox", "0 0 " + width + " 238");
  chart.querySelectorAll(":scope > :not(title, desc)").forEach((item) => item.remove());

  for (const [index, load] of record.loads.entries()) {
    const x0 = scale(Math.max(start, load.start_ps));
    const x1 = scale(Math.min(stop, load.end_ps));
    if (x0 < x1) appendSvg("rect", {x: x0, y: 13, width: x1 - x0, height: axis - 13,
      class: index === 0 ? "sent" : "restore"});
    const duration = ((load.end_ps - load.start_ps) / psPerUs).toFixed(3);
    element(index === 0 ? "sent-metrics" : "uart-metrics").textContent =
      load.words + " words · " + duration + " µs · " + load.uart_edges + " UART / " + load.scl_edges + " SCL edges";
  }
  for (const button of windowButtons) {
    button.setAttribute("aria-pressed", String(button.dataset.window === selectedWindow));
  }

  const roughStep = (stop - start) / (width >= 650 ? 8 : 4);
  const decade = 10 ** Math.floor(Math.log10(roughStep));
  const step = [1, 2, 5, 10].find((multiple) => multiple * decade >= roughStep) * decade;
  for (let tick = Math.ceil((start - origin) / step) * step; tick <= stop - origin; tick += step) {
    const x = scale(origin + tick);
    appendSvg("line", {x1: x, x2: x, y1: 13, y2: axis, class: "grid"});
    appendSvg("text", {x, y: axis + 15, "text-anchor": "middle"}, String(tick / psPerUs));
  }
  appendSvg("text", {x: (right + left) / 2, y: 228, "text-anchor": "middle"}, "Time from first UART edge (µs)");
  drawLane(record.uart, "UART TX", "uart", 1, 33, 60, left, right, start, stop);
  drawLane(record.scl.flat(), "I2C SCL", "scl", 1, 90, 117, left, right, start, stop);
  const writeWindows = record.loads.flatMap((load) => [[load.start_ps, 1], [load.end_ps, 0]]);
  drawLane(writeWindows, "Core 2 write", "write", 0, 147, 174, left, right, start, stop);
  appendSvg("line", {id: "cursor-line", y1: 13, y2: axis, class: "cursor"});

  visibleEdges = comparedEdges(record).filter(({time}) => time >= start && time <= stop)
    .sort((a, b) => a.time - b.time);
  slider.max = visibleEdges.length - 1;
  slider.value = Math.max(0, visibleEdges.findIndex(({key}) => key === selectedEdge));
  element("uart-check").textContent = record.timing.uart_error_ps + " ps max · " + record.uart.length + " edges";
  element("scl-check").textContent = Math.max(...record.timing.scl_error_ps) + " ps max · " +
    record.scl.reduce((count, read) => count + read.length, 0) + " edges";
  element("limit").textContent = record.timing.limit_ps ? (record.timing.limit_ps / 1000).toFixed(3) + " ns" : "Exact match";
  updateEdge();
}

for (const button of windowButtons) {
  button.disabled = false;
  button.addEventListener("click", () => {
    selectedWindow = button.dataset.window;
    redraw();
  });
}
simulation.disabled = false;
slider.disabled = false;
simulation.addEventListener("change", redraw);
slider.addEventListener("input", updateEdge);
chart.addEventListener("click", (event) => {
  const position = event.clientX - chart.getBoundingClientRect().left;
  const index = visibleEdges.reduce((nearest, edge, i) => {
    return Math.abs(scale(edge.time) - position) < Math.abs(scale(visibleEdges[nearest].time) - position) ? i : nearest;
  }, 0);
  slider.value = index;
  updateEdge();
});
element("largest").disabled = false;
element("largest").addEventListener("click", () => {
  const uart = comparedEdges(captures()).filter(({name}) => name === "UART TX");
  const largest = uart.reduce((best, edge) => Math.abs(edge.error) > Math.abs(best.error) ? edge : best);
  selectedWindow = "all";
  selectedEdge = largest.key;
  redraw();
  slider.focus();
});
new ResizeObserver(redraw).observe(chart);
redraw();
