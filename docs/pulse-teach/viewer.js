"use strict";

const byId = id => document.getElementById(id);
const sensor = byId("sensor"), trial = byId("trial");
let record = pulseExample;
let origin = "v0.4 slow-corner gate simulation (netlist f774452c…)";

function validate(value) {
  const durations = a => Array.isArray(a) && a.length > 0 && a.length <= 256 &&
    a.every(n => Number.isSafeInteger(n) && n > 0 && n <= 65535);
  if (!value || !Number.isSafeInteger(value.clock_ps) || value.clock_ps <= 0 ||
      !Number.isSafeInteger(value.tolerance_ticks) || value.tolerance_ticks < 0 ||
      !Array.isArray(value.images) || !value.images.length || value.images.length > 32) throw Error();
  for (const image of value.images) {
    if (!durations(image.request) || !durations(image.reply) ||
        !Number.isSafeInteger(image.turnaround) || image.turnaround <= 0 ||
        !Number.isSafeInteger(image.code_words) || image.code_words < 1 || image.code_words > 256 ||
        !image.trials || !Object.keys(image.trials).length) throw Error();
    for (const item of Object.values(image.trials)) {
      const edges = item.reply_edges_ps_after_request;
      if (!durations(item.request_ticks) || !Array.isArray(edges) || edges.length > 256 ||
          !Number.isSafeInteger(item.observed_until_ps_after_request) || item.observed_until_ps_after_request <= 0 ||
          !edges.every((x, i) => Number.isSafeInteger(x) && x >= 0 && x <= item.observed_until_ps_after_request &&
            (!i || x > edges[i - 1]))) throw Error();
    }
  }
}

function label(key) {
  const match = /^outside_(\d+)_([+-]1)$/.exec(key);
  if (match) return "Interval " + (Number(match[1]) + 1) + (match[2] === "-1" ? " too short" : " too long");
  const names = {exact: "Exact match", lower_limit: "Lower tolerance limit", upper_limit: "Upper tolerance limit",
    recovered: "Valid request after rejections", other_sensor: "Other taught sensor", truncated: "Truncated request",
    extra_pulse: "Extra pulse before reply"};
  return names[key] || key;
}

function svgElement(tag, attrs, text) {
  const el = document.createElementNS("http://www.w3.org/2000/svg", tag);
  for (const [key, value] of Object.entries(attrs)) el.setAttribute(key, value);
  if (text !== undefined) el.textContent = text;
  return el;
}

function transitions(start, widths) {
  const result = [start];
  for (const width of widths) result.push(result[result.length - 1] + width);
  return result;
}

function render() {
  const image = record.images[Number(sensor.value)];
  const item = image.trials[trial.value], tol = record.tolerance_ticks;
  const taught = transitions(0, image.request), sent = transitions(0, item.request_ticks);
  const expected = transitions(taught.at(-1) + image.turnaround, image.reply);
  const measured = item.reply_edges_ps_after_request.map(ps => sent.at(-1) + ps / record.clock_ps);
  const observedUntil = sent.at(-1) + item.observed_until_ps_after_request / record.clock_ps;
  byId("outcome").textContent = measured.length ? "Reply observed" : "Reply stayed low";
  const seed = Number.isSafeInteger(record.seed) ? " · seed " + record.seed : "";
  byId("source").textContent = origin + seed + " · " + image.code_words + " of 256 bank words";
  byId("readout").textContent = measured.length
    ? "The taught turnaround was " + image.turnaround + " ticks. The replacement’s output rose " +
      (measured[0] - sent.at(-1)).toFixed(2) + " ticks after the input fell. One tick is " + record.clock_ps / 1000 + " ns."
    : "The replacement generated zero edges through tick " + observedUntil.toFixed(0) + ". One tick is " + record.clock_ps / 1000 + " ns.";

  const rows = [["Taught request", taught], ["Taught reply", expected], ["Request sent", sent], ["Replacement reply", measured]];
  const end = Math.max(expected.at(-1), observedUntil) + 10;
  const x = tick => 152 + tick * 700 / end;
  const plot = byId("plot");
  plot.replaceChildren(svgElement("title", {id:"plot-title"}, "Taught and replayed pin waveforms"),
    svgElement("desc", {id:"plot-desc"}, byId("readout").textContent));
  const step = Math.max(1, 10 ** Math.floor(Math.log10(end / 4)));
  const spacing = Math.ceil(end / (5 * step)) * step;
  for (let t = 0; t <= end; t += spacing) {
    plot.append(svgElement("line", {x1:x(t), x2:x(t), y1:16, y2:216, class:"grid"}),
      svgElement("text", {x:x(t), y:238, "text-anchor":"middle"}, t));
  }
  plot.append(svgElement("text", {x:16, y:238}, "Core ticks"));
  rows.forEach(([name, edges], i) => {
    const low = 43 + 52 * i;
    let y = low, path = "M145 " + y;
    for (const edge of edges) {
      y = y === low ? low - 20 : low;
      path += " H" + x(edge) + " V" + y;
    }
    const stop = i < 2 ? expected.at(-1) : observedUntil;
    plot.append(svgElement("text", {x:16, y:low - 5}, name),
      svgElement("path", {d:path + " H" + x(stop), class:i < 2 ? "taught" : "measured"}));
  });
  const body = byId("widths");
  body.replaceChildren();
  for (let i = 0; i < Math.max(image.request.length, item.request_ticks.length); i++) {
    const want = image.request[i], got = item.request_ticks[i], tr = document.createElement("tr");
    const outside = want === undefined || got === undefined || Math.abs(want - got) > tol;
    const values = [(i % 2 ? "Low " : "High ") + (Math.floor(i / 2) + 1), want ?? "—",
      want === undefined ? "—" : (want - tol) + "–" + (want + tol),
      (got ?? "Missing") + (outside ? (want === undefined ? " · extra" : got === undefined ? "" : " · outside") : "")];
    values.forEach((value, j) => {
      const td = document.createElement("td");
      td.textContent = value;
      if (j === 3 && outside) td.className = "outside";
      tr.append(td);
    });
    body.append(tr);
  }
}

function chooseSensor() {
  const trials = record.images[Number(sensor.value)].trials;
  trial.replaceChildren(...Object.keys(trials).map(key => new Option(label(key), key)));
  if (Object.hasOwn(trials, "exact")) trial.value = "exact";
  render();
}

function loadRecord(next, name) {
  validate(next);
  record = next;
  origin = name;
  sensor.replaceChildren(...record.images.map((_, i) => new Option("Sensor " + String.fromCharCode(65 + i), i)));
  chooseSensor();
}
sensor.addEventListener("change", chooseSensor);
trial.addEventListener("change", render);
byId("file").addEventListener("change", async event => {
  const file = event.target.files[0];
  if (!file) return;
  try {
    loadRecord(JSON.parse(await file.text()), "Imported recording · " + file.name);
    byId("error").textContent = "";
  } catch {
    byId("error").textContent = "Could not read this recording. Choose pulse_exchange.json from a replay run.";
  }
});
loadRecord(record, origin);
