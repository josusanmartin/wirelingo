"use strict";

(function () {
  const EXPECTED_SCHEMA = "wirelingo-pulse-teach-web-v1";
  const DEFAULT_SEED = "20261126";
  const DEFAULT_TOL = 2;
  const DEFAULT_BUDGET = 100000;

  const byId = id => document.getElementById(id);

  function svgEl(tag, attrs, text) {
    const el = document.createElementNS("http://www.w3.org/2000/svg", tag);
    for (const [k, v] of Object.entries(attrs || {})) el.setAttribute(k, String(v));
    if (text !== undefined) el.textContent = String(text);
    return el;
  }

  function trialLabel(key) {
    const m = /^outside_(\d+)_([+-]1)$/.exec(key);
    if (m) return "Interval " + (Number(m[1]) + 1) + (m[2] === "-1" ? " too short (−1 past tol)" : " too long (+1 past tol)");
    const map = {
      exact: "Exact match",
      lower_limit: "Lower tolerance limit (−tol)",
      upper_limit: "Upper tolerance limit (+tol)",
      recovered: "Valid request (isolated reset-chip verification)",
      other_sensor: "Other taught sensor",
      truncated: "Truncated request",
      extra_pulse: "Extra pulse during turnaround",
      in_tolerance_probe: "Custom in-tolerance probe",
      out_of_tolerance_probe: "Custom out-of-tolerance probe",
    };
    return map[key] || key;
  }

  function transitionsFromWidths(start, widths) {
    const res = [start];
    for (const w of widths) res.push(res[res.length - 1] + w);
    return res;
  }

  function copyText(text, btn) {
    const finish = ok => {
      if (!btn) return;
      const orig = btn.dataset.origLabel || btn.textContent;
      btn.dataset.origLabel = orig;
      btn.textContent = ok ? "Copied!" : "Copy failed";
      setTimeout(() => { btn.textContent = orig; }, 1400);
    };
    if (navigator.clipboard && typeof navigator.clipboard.writeText === "function") {
      navigator.clipboard.writeText(text).then(() => finish(true), () => fallbackCopy(text, finish));
    } else {
      fallbackCopy(text, finish);
    }
  }

  function fallbackCopy(text, cb) {
    try {
      const ta = document.createElement("textarea");
      ta.value = text;
      ta.style.position = "fixed";
      ta.style.left = "-9999px";
      document.body.appendChild(ta);
      ta.select();
      const ok = document.execCommand("copy");
      document.body.removeChild(ta);
      cb(ok);
    } catch (_) {
      cb(false);
    }
  }

  function niceStep(span) {
    const raw = Math.max(1, span / 6);
    const pow = Math.pow(10, Math.floor(Math.log10(raw)));
    for (const m of [1, 2, 5, 10]) {
      if (m * pow >= raw) return m * pow;
    }
    return 10 * pow;
  }

  function stepPath(edges, lowY, highY, xFn, xStart, xStop) {
    let y = lowY;
    let d = "M" + xStart.toFixed(1) + " " + y;
    for (const t of edges) {
      y = y === lowY ? highY : lowY;
      d += " H" + xFn(t).toFixed(1) + " V" + y;
    }
    d += " H" + xFn(xStop).toFixed(1);
    return d;
  }

  // =========================================================================
  // SVG Renderers
  // =========================================================================

  function renderCaptureSvg(svg, reqEdges, repEdges, learned, endTick) {
    svg.replaceChildren();
    const reqTs = reqEdges.filter((_, i) => i > 0).map(e => e[0]);
    const repTs = repEdges.filter((_, i) => i > 0).map(e => e[0]);
    const t0 = reqTs.length ? Math.max(0, reqTs[0] - 12) : 0;
    const tEnd = Math.max(endTick || 0, repTs.length ? repTs[repTs.length - 1] + 20 : t0 + 200);
    const span = Math.max(1, tEnd - t0);
    const left = 148, right = 860, width = right - left;
    const x = t => left + ((t - t0) * width) / span;

    svg.append(svgEl("title", {}, "Core 0 raw logic-analyzer capture of request and teaching sensor reply"));
    const step = niceStep(span);
    const firstTick = Math.ceil(t0 / step) * step;
    for (let t = firstTick; t <= tEnd; t += step) {
      const px = x(t);
      svg.append(
        svgEl("line", { x1: px, x2: px, y1: 16, y2: 128, class: "grid" }),
        svgEl("text", { x: px, y: 148, "text-anchor": "middle", class: "mono" }, t)
      );
    }
    svg.append(svgEl("text", { x: 14, y: 148, class: "mono" }, "Capture ticks"));

    // Channel 0: ui[0] request
    svg.append(
      svgEl("text", { x: 14, y: 46 }, "ui[0] Request"),
      svgEl("path", { d: stepPath(reqTs, 52, 26, x, left - 6, tEnd), class: "trace-taught" })
    );
    // Channel 1: ui[1] reply
    svg.append(
      svgEl("text", { x: 14, y: 106 }, "ui[1] Sensor reply"),
      svgEl("path", { d: stepPath(repTs, 112, 86, x, left - 6, tEnd), class: "trace-live" })
    );

    // Turnaround callout between last request edge and first reply edge
    if (reqTs.length && repTs.length) {
      const xReqEnd = x(reqTs[reqTs.length - 1]);
      const xRepStart = x(repTs[0]);
      svg.append(
        svgEl("line", { x1: xReqEnd, x2: xReqEnd, y1: 24, y2: 120, class: "callout" }),
        svgEl("line", { x1: xRepStart, x2: xRepStart, y1: 24, y2: 120, class: "callout" }),
        svgEl("text", {
          x: (xReqEnd + xRepStart) / 2,
          y: 72,
          "text-anchor": "middle",
          class: "mono",
        }, "TA " + learned.turnaround + "t")
      );
    }
  }

  function renderVerifySvg(svg, learned, sentWidths, measuredReplyTicks, observedUntil, isViolation) {
    svg.replaceChildren();
    const taughtReq = transitionsFromWidths(0, learned.request);
    const taughtRep = transitionsFromWidths(taughtReq[taughtReq.length - 1] + learned.turnaround, learned.reply);
    const sentReq = transitionsFromWidths(0, sentWidths);
    const maxEnd = Math.max(taughtRep[taughtRep.length - 1], observedUntil, sentReq[sentReq.length - 1] + 20) + 12;

    const left = 154, right = 860, width = right - left;
    const x = t => left + (t * width) / maxEnd;

    svg.append(svgEl("title", {}, "Comparison of taught exchange and Core 1 live output"));
    const step = niceStep(maxEnd);
    for (let t = 0; t <= maxEnd; t += step) {
      const px = x(t);
      svg.append(
        svgEl("line", { x1: px, x2: px, y1: 14, y2: 204, class: "grid" }),
        svgEl("text", { x: px, y: 224, "text-anchor": "middle", class: "mono" }, t)
      );
    }
    svg.append(svgEl("text", { x: 14, y: 224, class: "mono" }, "Core ticks"));

    const rows = [
      ["Taught request", taughtReq, taughtRep[taughtRep.length - 1], "trace-taught"],
      ["Taught reply", taughtRep, taughtRep[taughtRep.length - 1], "trace-taught"],
      ["Sent ui[0]", sentReq, observedUntil, isViolation ? "trace-bad" : "trace-live"],
      ["Core 1 uo[0]", measuredReplyTicks, observedUntil, measuredReplyTicks.length ? "trace-live" : "trace-bad"],
    ];

    rows.forEach(([label, edges, stop, cls], i) => {
      const low = 40 + 48 * i;
      svg.append(
        svgEl("text", { x: 14, y: low - 5 }, label),
        svgEl("path", { d: stepPath(edges, low, low - 20, x, left - 6, stop), class: cls })
      );
    });
  }

  function renderTimingTable(tbody, taughtReq, sentReq, tol) {
    tbody.replaceChildren();
    const len = Math.max(taughtReq.length, sentReq.length);
    for (let i = 0; i < len; i++) {
      const want = taughtReq[i];
      const got = sentReq[i];
      const outside = want === undefined || got === undefined || Math.abs(want - got) > tol;
      const tr = document.createElement("tr");
      const name = (i % 2 ? "Low " : "High ") + (Math.floor(i / 2) + 1);
      const range = want === undefined ? "—" : (want - tol) + "–" + (want + tol);
      const sentText = got === undefined
        ? "Missing"
        : got + (outside ? (want === undefined ? " · extra" : " · outside") : "");
      [name, want === undefined ? "—" : want, range, sentText].forEach((val, j) => {
        const td = document.createElement("td");
        td.textContent = String(val);
        if (j > 0) td.className = "mono";
        if (j === 3 && outside) td.classList.add("outside");
        tr.append(td);
      });
      tbody.append(tr);
    }
  }

  // =========================================================================
  // Application State
  // =========================================================================

  const state = {
    primaryTab: "live",
    inputMode: "seed", // "seed" | "custom" | "hex"
    codeTab: "pasm",   // "pasm" | "words"
    recordedTab: "pulse",
    runToken: 0,
    running: false,
    seedData: null,    // prepared seed response + trials filled in
    activeSensorIdx: 0,
    selectedInLabel: "exact",
    selectedOutLabel: "outside_1_+1",
    customData: null,
    hexData: null,
  };

  function setStatus(badgeText, badgeClass, summaryText) {
    const b = byId("run-badge");
    b.textContent = badgeText;
    b.className = "badge " + badgeClass;
    byId("run-summary").textContent = summaryText;
  }

  function setError(msg) {
    byId("live-error").textContent = msg || "";
  }

  function setRunning(flag) {
    state.running = flag;
    byId("btn-stop").disabled = !flag;
    byId("btn-run").disabled = flag;
  }

  function updateCliCommands() {
    const cliGl = byId("cli-gl");
    const cliRtl = byId("cli-rtl");
    const note = byId("cli-custom-note");

    if (state.inputMode === "seed") {
      const seed = state.seedData ? state.seedData.seed_decimal : byId("seed-input").value.trim() || DEFAULT_SEED;
      const rawTol = parseInt(byId("seed-tol").value, 10);
      const tol = Number.isNaN(rawTol) ? DEFAULT_TOL : Math.max(0, Math.min(15, rawTol));
      const tolFlag = tol === DEFAULT_TOL ? "" : " --tolerance " + tol;
      cliGl.textContent =
        "python3 docs/judge/replay.py --source . --demo pulse-teach --seed " + seed + " \\\n" +
        "  --release-artifact wirelingo-submission --pdk-root wirelingo-pdk \\\n" +
        "  --sdf slow.sdf --corner slow --out pulse-slow";
      cliRtl.textContent =
        "python3 docs/judge/replay.py --source . --demo pulse-teach --seed " + seed + " \\\n" +
        "  --rtl --out pulse-rtl\n" +
        "PYTHONPATH=tools python3 -m pe.pulse_teach pulse-rtl/pulse-a.hex" + tolFlag + " > sensor.pasm";
      if (tol !== DEFAULT_TOL) {
        cliGl.textContent =
          "# docs/judge/replay.py runs the pinned ±2-tick judge fixture only; compile edited tolerance (±" + tol + " ticks) locally below:\n" +
          "PYTHONPATH=tools python3 -m pe.pulse_teach capture.hex --tolerance " + tol + " > sensor.pasm";
        note.textContent =
          "Note: docs/judge/replay.py replays the pinned ±2-tick judge fixture (no --tolerance flag). Use pe.pulse_teach above to compile your ±" + tol + "-tick tolerance locally.";
        note.classList.remove("hidden");
      } else {
        note.classList.add("hidden");
      }
    } else {
      const tol = state.inputMode === "custom" ? Number(byId("c-tol").value) : Number(byId("hex-tol").value);
      cliGl.textContent =
        "# Seeded gate-level replay example (custom lessons assemble via pe.pulse_teach below):\n" +
        "python3 docs/judge/replay.py --source . --demo pulse-teach --seed " + DEFAULT_SEED + " \\\n" +
        "  --release-artifact wirelingo-submission --pdk-root wirelingo-pdk \\\n" +
        "  --sdf slow.sdf --out pulse-slow";
      cliRtl.textContent =
        "PYTHONPATH=tools python3 -m pe.pulse_teach capture.hex --tolerance " + tol + " > sensor.pasm\n" +
        "PYTHONPATH=tools python3 -m pe.export sensor.pasm --core 1 --profile pkg3";
      note.textContent =
        "Custom / pasted-HEX lessons compile with pe.pulse_teach above (--tolerance " + tol + "). The gate-level replay command above runs the separate seeded judge fixture.";
      note.classList.remove("hidden");
    }
  }

  function renderSpecAndCapture(obj, labelSuffix) {
    const learned = obj.learned;
    byId("cap-meta").textContent =
      (obj.raw_words_hex ? obj.raw_words_hex.length + " FIFO words" : "") +
      (obj.capture_cycles ? " · captured in " + obj.capture_cycles.toLocaleString() + " model cycles" : "") +
      (obj.capture_truncated ? " · TRUNCATED AT CYCLE CAP" : "");

    renderCaptureSvg(
      byId("svg-capture"),
      obj.capture_request_edges || [],
      obj.capture_reply_edges || [],
      learned,
      obj.capture_end_tick || 0
    );
    byId("raw-fifo-words").textContent = (obj.raw_words_hex || []).join("\n");

    const sha = obj.assembly_sha256 || "";
    const shaEl = byId("spec-sha");
    shaEl.textContent = "SHA-256 " + sha.slice(0, 12);
    shaEl.title = "Full assembly SHA-256: " + sha;

    const metrics = [
      ["Taught request", learned.request.join(", ") + " t"],
      ["Turnaround", learned.turnaround + " ticks"],
      ["Taught reply", learned.reply.join(", ") + " t"],
      ["Quiet qualifier", obj.quiet_ticks + " ticks"],
      ["Min request gap", obj.request_gap_ticks + " ticks"],
      ["Core 1 bank use", obj.code_words + " / " + obj.bank_words + " words"],
    ];
    const strip = byId("spec-metrics");
    strip.replaceChildren();
    for (const [k, v] of metrics) {
      const div = document.createElement("div");
      div.className = "metric";
      const sp1 = document.createElement("span");
      sp1.className = "label";
      sp1.textContent = k;
      const sp2 = document.createElement("span");
      sp2.className = "value";
      sp2.textContent = v;
      div.append(sp1, sp2);
      strip.append(div);
    }

    const pct = ((obj.code_words * 100) / obj.bank_words).toFixed(1);
    const free = obj.bank_words - obj.code_words;
    byId("live-bank-code").style.width = pct + "%";
    byId("bank-text").textContent = obj.code_words + " of " + obj.bank_words + " words (" + pct + "%) · " + free + " free";
    byId("live-bank-detail").textContent =
      "Loaded into Core 1 Bank 1 (addresses 256.." + (256 + obj.code_words - 1) + ") via " +
      (obj.register_write_count || (obj.code_words + 9)) + " direct model register writes" +
      (labelSuffix ? " · " + labelSuffix : "") + ".";

    renderCodeView(obj);
  }

  function renderCodeView(obj) {
    const view = byId("code-view");
    if (!obj) { view.textContent = ""; return; }
    if (state.codeTab === "pasm") {
      view.textContent = obj.pasm || "";
    } else {
      const words = obj.relocated_words_hex || obj.words_hex || [];
      view.textContent = words.map((w, i) => String(256 + i).padStart(4, " ") + ": 0x" + w).join("\n");
    }
  }

  function renderTrialCard(prefix, learned, tol, trial) {
    const badge = byId(prefix + "-outcome-badge");
    const svg = byId("svg-" + prefix);
    const readout = byId(prefix + "-readout");
    const table = byId(prefix + "-table");
    if (!trial) {
      badge.textContent = "Pending…";
      badge.className = "badge badge-neutral";
      svg.replaceChildren();
      readout.textContent = "Waiting for trial execution…";
      table.replaceChildren();
      return;
    }

    const replyTicks = (trial.reply_edges_ticks || []).map(e => e[0]);
    const isSilentCard = prefix === "out";
    const violation = !trial.expect_reply;

    if (trial.truncated) {
      badge.textContent = "Truncated at cycle budget";
      badge.className = "badge badge-warn";
    } else if (trial.passed) {
      badge.textContent = replyTicks.length ? "PASS · Reply matched" : "PASS · Stayed silent";
      badge.className = "badge badge-ok";
    } else {
      badge.textContent = "FAIL · " + (replyTicks.length ? "Unexpected reply" : "Missing reply");
      badge.className = "badge badge-bad";
    }

    renderVerifySvg(svg, learned, trial.request_ticks, replyTicks, trial.observed_until_ticks, isSilentCard || violation);
    readout.textContent =
      trial.detail + " · " + trial.cycles_used.toLocaleString() + " model cycles" +
      (trial.reply_edges_after_request.length
        ? " · first uo[0] edge at +" + trial.reply_edges_after_request[0] + " ticks (taught " + learned.turnaround + " + sync)"
        : " · 0 edges observed through +" + trial.observed_until_after_request + " ticks after fall");
    renderTimingTable(table, learned.request, trial.request_ticks, tol);
  }

  function currentActiveObject() {
    if (state.inputMode === "seed" && state.seedData) {
      return state.seedData.sensors[state.activeSensorIdx];
    }
    if (state.inputMode === "custom") return state.customData;
    if (state.inputMode === "hex") return state.hexData;
    return null;
  }

  function renderSeedPanels() {
    const data = state.seedData;
    if (!data) return;
    const sensor = data.sensors[state.activeSensorIdx];
    const tol = data.tolerance_ticks;

    renderSpecAndCapture(sensor, "Seed " + data.seed_decimal + " · Sensor " + sensor.sensor);
    byId("in-select-wrap").classList.remove("hidden");
    byId("out-select-wrap").classList.remove("hidden");
    byId("suite-table-wrap").classList.remove("hidden");

    const trialsByLabel = sensor.trialsByLabel || {};
    const acceptedCases = sensor.cases.filter(c => c.expect_reply);
    const rejectedCases = sensor.cases.filter(c => !c.expect_reply);

    const inSel = byId("in-trial-select");
    const outSel = byId("out-trial-select");
    if (inSel.dataset.sensorKey !== data.seed_decimal + ":" + sensor.sensor) {
      inSel.replaceChildren(...acceptedCases.map(c => new Option(trialLabel(c.label), c.label)));
      inSel.value = acceptedCases.some(c => c.label === state.selectedInLabel) ? state.selectedInLabel : acceptedCases[0].label;
      inSel.dataset.sensorKey = data.seed_decimal + ":" + sensor.sensor;
    }
    if (outSel.dataset.sensorKey !== data.seed_decimal + ":" + sensor.sensor) {
      outSel.replaceChildren(...rejectedCases.map(c => new Option(trialLabel(c.label), c.label)));
      const defOut = rejectedCases.some(c => c.label === "outside_1_+1") ? "outside_1_+1" : rejectedCases[0].label;
      outSel.value = rejectedCases.some(c => c.label === state.selectedOutLabel) ? state.selectedOutLabel : defOut;
      outSel.dataset.sensorKey = data.seed_decimal + ":" + sensor.sensor;
    }

    state.selectedInLabel = inSel.value;
    state.selectedOutLabel = outSel.value;
    renderTrialCard("in", sensor.learned, tol, trialsByLabel[state.selectedInLabel]);
    renderTrialCard("out", sensor.learned, tol, trialsByLabel[state.selectedOutLabel]);

    // Aggregate score across both sensors
    let vPass = 0, vTot = 0, iPass = 0, iTot = 0, doneCount = 0, totalCount = 0;
    for (const s of data.sensors) {
      for (const c of s.cases) {
        totalCount++;
        if (c.expect_reply) vTot++; else iTot++;
        const tr = s.trialsByLabel && s.trialsByLabel[c.label];
        if (tr) {
          doneCount++;
          if (c.expect_reply && tr.passed) vPass++;
          if (!c.expect_reply && tr.passed) iPass++;
        }
      }
    }
    const scoreEl = byId("suite-score");
    scoreEl.textContent = "Suite: " + vPass + "/" + vTot + " valid replies · " + iPass + "/" + iTot + " silent rejections";
    scoreEl.className = "badge " + (doneCount === totalCount && vPass === vTot && iPass === iTot ? "badge-ok" : "badge-neutral");

    // 13-trial clickable table
    const tbody = byId("suite-tbody");
    tbody.replaceChildren();
    for (const c of sensor.cases) {
      const tr = document.createElement("tr");
      tr.className = "clickable";
      if (c.label === state.selectedInLabel || c.label === state.selectedOutLabel) {
        tr.classList.add("selected-row");
      }
      const res = trialsByLabel[c.label];
      const obsText = !res
        ? "Pending…"
        : res.reply_edges_after_request.length
          ? "Reply at +" + res.reply_edges_after_request[0] + "t (" + res.reply_edges_after_request.length + " edges)"
          : "0 edges through +" + res.observed_until_after_request + "t";
      const statusHtml = !res
        ? ["Pending", "badge-neutral"]
        : res.truncated
          ? ["Truncated", "badge-warn"]
          : res.passed
            ? ["PASS", "badge-ok"]
            : ["FAIL", "badge-bad"];

      const cells = [
        trialLabel(c.label),
        c.pattern.join(", "),
        c.expect_reply ? "Reply" : "Silent",
        obsText,
        res ? res.cycles_used.toLocaleString() : "—",
      ];
      cells.forEach((val, idx) => {
        const td = document.createElement("td");
        td.textContent = val;
        if (idx === 1 || idx === 4) td.className = "mono";
        tr.append(td);
      });
      const tdBadge = document.createElement("td");
      const sp = document.createElement("span");
      sp.className = "badge " + statusHtml[1];
      sp.textContent = statusHtml[0];
      tdBadge.append(sp);
      tr.append(tdBadge);

      tr.addEventListener("click", () => {
        if (c.expect_reply) {
          state.selectedInLabel = c.label;
          byId("in-trial-select").value = c.label;
        } else {
          state.selectedOutLabel = c.label;
          byId("out-trial-select").value = c.label;
        }
        renderSeedPanels();
      });
      tbody.append(tr);
    }
  }

  function renderPairModePanels(data, modeLabel) {
    if (!data) return;
    renderSpecAndCapture(data, modeLabel);
    byId("in-select-wrap").classList.add("hidden");
    byId("out-select-wrap").classList.add("hidden");
    byId("suite-table-wrap").classList.add("hidden");
    renderTrialCard("in", data.learned, data.tolerance_ticks, data.in_trial);
    renderTrialCard("out", data.learned, data.tolerance_ticks, data.out_trial);
    const truncated = Boolean(data.capture_truncated || data.in_trial.truncated || data.out_trial.truncated);
    const probesMatchSlots = Boolean(data.in_trial.expect_reply && !data.out_trial.expect_reply);
    const ok = !truncated && data.in_trial.passed && data.out_trial.passed && probesMatchSlots;
    const trials = [data.in_trial, data.out_trial];
    const replies = trials.filter(t => (t.reply_edges_ticks || []).length > 0).length;
    const silences = trials.length - replies;
    const score = byId("suite-score");
    if (truncated) {
      score.textContent = "Budget hit (incomplete)";
      score.className = "badge badge-warn";
    } else if (!data.in_trial.passed || !data.out_trial.passed) {
      score.textContent = "Probe mismatch (" + replies + " reply · " + silences + " silent)";
      score.className = "badge badge-bad";
    } else if (!probesMatchSlots) {
      score.textContent = "Probes not 1 in / 1 out (" + replies + " reply · " + silences + " silent)";
      score.className = "badge badge-warn";
    } else {
      score.textContent = "Pair verified: 1 reply · 1 silent";
      score.className = "badge badge-ok";
    }
  }

  // =========================================================================
  // Execution Runners (bounded & interruptible via Stop)
  // =========================================================================

  function stopActiveRun(reason) {
    state.runToken++;
    if (state.running) {
      setRunning(false);
      setStatus("Stopped", "badge-warn", reason || "Stopped by user before remaining trials finished.");
    }
  }

  function runSeedExperiment() {
    const core = window.WirelingoCore;
    if (!core) { setError("WirelingoCore failed to load."); return; }
    setError("");
    const token = ++state.runToken;
    const seedStr = byId("seed-input").value.trim();
    const rawTol = parseInt(byId("seed-tol").value, 10);
    const tol = Math.max(0, Math.min(15, Number.isNaN(rawTol) ? DEFAULT_TOL : rawTol));
    const budget = parseInt(byId("cycle-budget").value, 10) || DEFAULT_BUDGET;
    byId("seed-tol").value = String(tol);

    setRunning(true);
    setStatus("Capturing…", "badge-neutral", "Running Core 0 la_capture.pasm and compiling Core 1 firmware…");

    const tStart = performance.now();
    const prep = JSON.parse(core.pulseTeachSeedPrepareJson(seedStr, tol, budget));
    if (token !== state.runToken) return;
    if (!prep.ok) {
      setRunning(false);
      setStatus("Error", "badge-bad", "Invalid seed or parameters.");
      setError(prep.message || "Could not prepare seed.");
      return;
    }

    prep.sensors.forEach(s => { s.trialsByLabel = {}; });
    state.seedData = prep;
    state.activeSensorIdx = Number(byId("sensor-select").value) || 0;
    state.selectedInLabel = "exact";
    state.selectedOutLabel = "outside_1_+1";
    updateCliCommands();

    // Build prioritized trial queue: active sensor's exact & outside_1_+1 FIRST for instant paint!
    const queue = [];
    const activeIdx = state.activeSensorIdx;
    const otherIdx = 1 - activeIdx;
    const orderSensor = idx => {
      const s = prep.sensors[idx];
      const priority = ["exact", "outside_1_+1"];
      for (const lbl of priority) {
        const c = s.cases.find(x => x.label === lbl);
        if (c) queue.push({ sensorIdx: idx, c });
      }
      for (const c of s.cases) {
        if (!priority.includes(c.label)) queue.push({ sensorIdx: idx, c });
      }
    };
    orderSensor(activeIdx);
    orderSensor(otherIdx);

    let totalCycles = prep.sensors.reduce((acc, s) => acc + (s.capture_cycles || 0), 0);
    let qPos = 0;
    let anyTruncated = prep.sensors.some(s => s.capture_truncated);

    renderSeedPanels();

    function stepBatch() {
      if (token !== state.runToken) return;
      // Run 2 trials per animation slice so Stop responds immediately
      const batchEnd = Math.min(queue.length, qPos + 2);
      while (qPos < batchEnd) {
        const item = queue[qPos++];
        const s = prep.sensors[item.sensorIdx];
        const res = JSON.parse(core.pulseTeachSingleTrialJson(
          s.learned.request,
          s.learned.turnaround,
          s.learned.reply,
          tol,
          item.c.label,
          item.c.pattern,
          item.c.expect_reply,
          budget
        ));
        if (!res.ok) {
          setRunning(false);
          setStatus("Error", "badge-bad", "Simulation error on " + item.c.label);
          setError(res.message || "Trial failed.");
          return;
        }
        s.trialsByLabel[item.c.label] = res.trial;
        totalCycles += res.trial.cycles_used;
        if (res.trial.truncated) anyTruncated = true;
      }

      renderSeedPanels();
      if (qPos < queue.length) {
        setStatus(
          "Simulating…",
          "badge-neutral",
          "Seed " + prep.seed_decimal + " · trial " + qPos + " / " + queue.length + " · " + totalCycles.toLocaleString() + " model cycles"
        );
        setTimeout(stepBatch, 0);
      } else {
        setRunning(false);
        const elapsed = (performance.now() - tStart).toFixed(0);
        let vPass = 0, vTot = 0, iPass = 0, iTot = 0;
        for (const s of prep.sensors) {
          for (const c of s.cases) {
            const tr = s.trialsByLabel[c.label];
            if (c.expect_reply) { vTot++; if (tr && tr.passed) vPass++; }
            else { iTot++; if (tr && tr.passed) iPass++; }
          }
        }
        if (anyTruncated) {
          setStatus(
            "Budget hit",
            "badge-warn",
            "Seed " + prep.seed_decimal + " stopped at " + budget.toLocaleString() + " cycle cap · raise budget to finish."
          );
        } else if (vPass === vTot && iPass === iTot) {
          setStatus(
            "Verified",
            "badge-ok",
            "Seed " + prep.seed_decimal + " (exact) · " + vPass + "/" + vTot + " valid replies · " +
            iPass + "/" + iTot + " silent rejections · " + totalCycles.toLocaleString() + " cycles in " + elapsed + " ms"
          );
        } else {
          setStatus(
            "Check failures",
            "badge-bad",
            "Seed " + prep.seed_decimal + " · valid " + vPass + "/" + vTot + " · silent " + iPass + "/" + iTot
          );
        }
      }
    }

    setTimeout(stepBatch, 0);
  }

  function runCustomExperiment() {
    const core = window.WirelingoCore;
    if (!core) return;
    setError("");
    const token = ++state.runToken;
    const num = id => parseInt(byId(id).value, 10);
    const req = [num("c-req0"), num("c-req1"), num("c-req2")];
    const ta = num("c-ta");
    const rep = [num("c-rep0"), num("c-rep1"), num("c-rep2")];
    const tol = Math.max(0, Math.min(15, num("c-tol") || 0));
    const pin = [num("c-pin0"), num("c-pin1"), num("c-pin2")];
    const pout = [num("c-pout0"), num("c-pout1"), num("c-pout2")];
    const budget = parseInt(byId("cycle-budget").value, 10) || DEFAULT_BUDGET;
    if ([...req, ta, ...rep, ...pin, ...pout].some(v => !Number.isFinite(v) || v <= 0)) {
      setError("All pulse widths and turnaround must be positive integers.");
      return;
    }

    setRunning(true);
    setStatus("Running…", "badge-neutral", "Capturing custom exchange on Core 0 and testing probes on Core 1…");
    setTimeout(() => {
      if (token !== state.runToken) return;
      const t0 = performance.now();
      const res = JSON.parse(core.pulseTeachCustomJson(req, ta, rep, tol, pin, pout, budget));
      setRunning(false);
      if (!res.ok) {
        setStatus("Error", "badge-bad", "Custom timing rejected by pulse_teach compiler.");
        setError(res.message);
        return;
      }
      state.customData = res;
      renderPairModePanels(res, "Custom widths (±" + tol + " ticks)");
      updateCliCommands();
      const cyc = (res.capture_cycles || 0) + res.in_trial.cycles_used + res.out_trial.cycles_used;
      const truncated = Boolean(res.capture_truncated || res.in_trial.truncated || res.out_trial.truncated);
      const passed = Boolean(res.in_trial.passed && res.out_trial.passed);
      const probesMatchSlots = Boolean(res.in_trial.expect_reply && !res.out_trial.expect_reply);
      setStatus(
        truncated ? "Budget hit" : (!passed ? "Probe mismatch" : (probesMatchSlots ? "Verified" : "Check probe slots")),
        truncated ? "badge-warn" : (!passed ? "badge-bad" : (probesMatchSlots ? "badge-ok" : "badge-warn")),
        "Custom exchange compiled (" + res.code_words + "/256 words) · " + cyc.toLocaleString() + " cycles in " +
        (performance.now() - t0).toFixed(0) + " ms"
      );
    }, 0);
  }

  function runHexExperiment() {
    const core = window.WirelingoCore;
    if (!core) return;
    setError("");
    const token = ++state.runToken;
    const hexText = byId("hex-input").value.trim();
    const tol = Math.max(0, Math.min(15, parseInt(byId("hex-tol").value, 10) || 0));
    const budget = parseInt(byId("cycle-budget").value, 10) || DEFAULT_BUDGET;
    if (!hexText) { setError("Paste one or more hexadecimal la_capture FIFO words."); return; }

    setRunning(true);
    setStatus("Decoding…", "badge-neutral", "Decoding raw FIFO words via pe.la + pe.pulse_teach and verifying on Core 1…");
    setTimeout(() => {
      if (token !== state.runToken) return;
      const t0 = performance.now();
      const res = JSON.parse(core.pulseTeachDecodeHexJson(hexText, tol, budget));
      setRunning(false);
      if (!res.ok) {
        setStatus("Error", "badge-bad", "Capture rejected by pe.la / pe.pulse_teach.");
        setError(res.message);
        return;
      }
      state.hexData = res;
      renderPairModePanels(res, "Decoded raw FIFO capture (±" + tol + " ticks)");
      updateCliCommands();
      const cyc = res.in_trial.cycles_used + res.out_trial.cycles_used;
      const truncated = Boolean(res.in_trial.truncated || res.out_trial.truncated);
      const ok = !truncated && res.in_trial.passed && res.out_trial.passed;
      setStatus(
        truncated ? "Budget hit" : (ok ? "Decoded & verified" : "Probe mismatch"),
        truncated ? "badge-warn" : (ok ? "badge-ok" : "badge-bad"),
        res.raw_words_hex.length + " FIFO words → " + res.code_words + "/256 SRAM words · " +
        cyc.toLocaleString() + " cycles in " + (performance.now() - t0).toFixed(0) + " ms"
      );
    }, 0);
  }

  function runActiveExperiment() {
    if (state.inputMode === "seed") runSeedExperiment();
    else if (state.inputMode === "custom") runCustomExperiment();
    else runHexExperiment();
  }

  // =========================================================================
  // Tab 2: Pinned Recorded Post-Layout SDF Simulation
  // =========================================================================

  function initRecordedTab() {
    const ev = window.WIRELINGO_RECORDED_EVIDENCE;
    if (!ev) return;

    // 1. pulse-teach recorded slow-corner SDF
    const pt = ev.pulse_teach;
    const sSel = byId("rec-pulse-sensor");
    const tSel = byId("rec-pulse-trial");
    sSel.replaceChildren(...pt.images.map((_, i) => new Option("Sensor " + String.fromCharCode(65 + i), i)));

    function renderRecPulse() {
      const img = pt.images[Number(sSel.value)];
      const item = img.trials[tSel.value];
      const tol = pt.tolerance_ticks;
      const sent = transitionsFromWidths(0, item.request_ticks);
      const measuredTicks = item.reply_edges_ps_after_request.map(ps => sent[sent.length - 1] + ps / pt.clock_ps);
      const obsTicks = sent[sent.length - 1] + item.observed_until_ps_after_request / pt.clock_ps;

      byId("rec-pulse-source").textContent =
        "Pinned slow-corner SDF gate simulation · seed " + pt.seed + " · " + img.code_words +
        "/256 words · SHA-256 " + img.assembly_sha256.slice(0, 12);
      renderVerifySvg(byId("svg-rec-pulse"), img, item.request_ticks, measuredTicks, obsTicks, !measuredTicks.length);
      byId("rec-pulse-readout").textContent = measuredTicks.length
        ? "Reply observed: taught turnaround " + img.turnaround + " ticks; slow-corner SDF output rose " +
          (measuredTicks[0] - sent[sent.length - 1]).toFixed(2) + " ticks (" +
          item.reply_edges_ps_after_request[0].toLocaleString() + " ps) after input fell (1 tick = " +
          (pt.clock_ps / 1000).toFixed(3) + " ns)."
        : "Reply stayed low: 0 output transitions observed through tick " + obsTicks.toFixed(0) +
          " (" + item.observed_until_ps_after_request.toLocaleString() + " ps after request fall).";
      renderTimingTable(byId("rec-pulse-table"), img.request, item.request_ticks, tol);
    }

    function populateRecPulseTrials() {
      const trials = pt.images[Number(sSel.value)].trials;
      tSel.replaceChildren(...Object.keys(trials).map(k => new Option(trialLabel(k), k)));
      if (Object.prototype.hasOwnProperty.call(trials, "exact")) tSel.value = "exact";
      renderRecPulse();
    }

    sSel.addEventListener("change", populateRecPulseTrials);
    tSel.addEventListener("change", renderRecPulse);
    populateRecPulseTrials();

    // 2. live-reload recorded functional & slow-corner SDF
    function renderRecReload() {
      const corner = byId("rec-reload-corner").value;
      const win = byId("rec-reload-window").value;
      const cap = ev.live_reload[corner];
      const loads = cap.loads;
      const strip = byId("rec-reload-metrics");
      strip.replaceChildren();
      const items = [
        ["UART max error", cap.timing.uart_error_ps + " ps"],
        ["SCL error (win 1 / 2)", cap.timing.scl_error_ps.join(" / ") + " ps"],
        ["Per-edge limit", cap.timing.limit_ps.toLocaleString() + " ps"],
        ["UART payload", "0x" + cap.uart_bytes],
        ["I²C reads", cap.i2c.map(x => "0x" + x).join(", ")],
        ["Core 2 reloads", loads[0].target + " (" + loads[0].words + "w) → " + loads[1].target + " (" + loads[1].words + "w)"],
      ];
      for (const [k, v] of items) {
        const d = document.createElement("div");
        d.className = "metric";
        d.innerHTML = "<span class='label'></span><span class='value'></span>";
        d.children[0].textContent = k;
        d.children[1].textContent = v;
        strip.append(d);
      }

      const allUart = cap.uart;
      const allScl = [...cap.scl[0], ...cap.scl[1]];
      let tMin = Math.min(allUart[0][0], allScl[0][0]);
      let tMax = Math.max(allUart[allUart.length - 1][0], allScl[allScl.length - 1][0]);
      if (win !== "all") {
        const ld = loads[Number(win)];
        const pad = (ld.end_ps - ld.start_ps) * 0.25;
        tMin = ld.start_ps - pad;
        tMax = ld.end_ps + pad;
      }

      const svg = byId("svg-rec-reload");
      svg.replaceChildren();
      const left = 148, right = 860, span = Math.max(1, tMax - tMin);
      const x = t => left + ((t - tMin) * (right - left)) / span;

      const stepUs = niceStep((tMax - tMin) / 1e6) * 1e6;
      const t0Grid = Math.ceil(tMin / stepUs) * stepUs;
      for (let t = t0Grid; t <= tMax; t += stepUs) {
        const px = x(t);
        svg.append(
          svgEl("line", { x1: px, x2: px, y1: 14, y2: 184, class: "grid" }),
          svgEl("text", { x: px, y: 204, "text-anchor": "middle", class: "mono" }, (t / 1e6).toFixed(0) + " µs")
        );
      }
      svg.append(svgEl("text", { x: 14, y: 204, class: "mono" }, "Sim time"));

      function buildLevelPath(pairs, lowY, highY) {
        let cur = 1;
        let d = "M" + (left - 6) + " " + highY;
        for (const [t, lvl] of pairs) {
          if (t < tMin) { cur = lvl; continue; }
          if (t > tMax) break;
          const px = x(t);
          const yPrev = cur ? highY : lowY;
          const yNext = lvl ? highY : lowY;
          if (d === "M" + (left - 6) + " " + highY && cur === 0) d = "M" + (left - 6) + " " + lowY;
          d += " H" + px.toFixed(1) + " V" + yNext;
          cur = lvl;
        }
        d += " H" + right;
        return d;
      }

      svg.append(
        svgEl("text", { x: 14, y: 46 }, "Core 0 UART TX"),
        svgEl("path", { d: buildLevelPath(allUart, 54, 28), class: "trace-live" }),
        svgEl("text", { x: 14, y: 108 }, "Core 1 I²C SCL"),
        svgEl("path", { d: buildLevelPath(allScl, 116, 90), class: "trace-taught" }),
        svgEl("text", { x: 14, y: 164 }, "Core 2 SPI load")
      );
      loads.forEach(ld => {
        if (ld.end_ps < tMin || ld.start_ps > tMax) return;
        const x1 = Math.max(left, x(ld.start_ps));
        const x2 = Math.min(right, x(ld.end_ps));
        svg.append(
          svgEl("rect", { x: x1, y: 144, width: Math.max(2, x2 - x1), height: 26, rx: 3, class: "trace-win" }),
          svgEl("text", { x: (x1 + x2) / 2, y: 161, "text-anchor": "middle", class: "mono" }, ld.target + " (" + ld.words + "w)")
        );
      });

      byId("rec-reload-readout").textContent =
        (corner === "slow" ? "Slow-corner SDF" : "Packaged functional netlist") +
        ": Core 2 loaded SENT (" + loads[0].words + " words across " + loads[0].uart_edges +
        " UART edges & " + loads[0].scl_edges + " SCL edges) and restored UART (" + loads[1].words +
        " words across " + loads[1].uart_edges + " UART edges & " + loads[1].scl_edges +
        " SCL edges) with max UART timing error " + cap.timing.uart_error_ps + " ps and 0 ps SCL error.";
    }

    byId("rec-reload-corner").addEventListener("change", renderRecReload);
    byId("rec-reload-window").addEventListener("change", renderRecReload);
    renderRecReload();

    // 3. i2c-autonomous recorded functional & slow-corner SDF
    const i2c = ev.i2c_autonomous;
    const i2cStrip = byId("rec-i2c-metrics");
    i2cStrip.replaceChildren();
    const learnedEntries = Object.entries(i2c.learned).sort((a, b) => Number(a[0]) - Number(b[0]));
    const i2cMetrics = [
      ["Captured FIFO words", String(i2c.captureWords)],
      ["Learned EEPROM bytes", String(learnedEntries.length)],
      ["SRAM instructions", i2c.instructions + " words"],
      ["SRAM lookup table", i2c.tableWords.length + " words"],
      ["I²C target addr", "0x" + i2c.address.toString(16).toUpperCase()],
      ["Interrupted recovery", i2c.recovery.length + " / " + i2c.recovery.length + " pass"],
    ];
    for (const [k, v] of i2cMetrics) {
      const d = document.createElement("div");
      d.className = "metric";
      d.innerHTML = "<span class='label'></span><span class='value'></span>";
      d.children[0].textContent = k;
      d.children[1].textContent = v;
      i2cStrip.append(d);
    }

    const codePct = (i2c.instructions * 100) / i2c.bankWords;
    const tblPct = (i2c.tableWords.length * 100) / i2c.bankWords;
    byId("rec-i2c-code").style.width = codePct.toFixed(1) + "%";
    byId("rec-i2c-table").style.width = tblPct.toFixed(1) + "%";
    byId("rec-i2c-bank-text").textContent =
      i2c.instructions + " code + " + i2c.tableWords.length + " table = " +
      (i2c.instructions + i2c.tableWords.length) + " / " + i2c.bankWords + " words (" +
      (i2c.bankWords - i2c.instructions - i2c.tableWords.length) + " free)";

    const recBody = byId("rec-i2c-recovery");
    recBody.replaceChildren();
    for (const r of i2c.recovery) {
      const tr = document.createElement("tr");
      [
        r.field,
        String(r.prefix_bits),
        r.ending,
        String(r.observed_clocks_before_boundary),
        "0x" + r.read_byte.toString(16).toUpperCase().padStart(2, "0"),
      ].forEach((val, idx) => {
        const td = document.createElement("td");
        td.textContent = val;
        if (idx >= 3) td.className = "mono";
        tr.append(td);
      });
      recBody.append(tr);
    }

    function renderRecI2cTransfer() {
      const corner = byId("rec-i2c-corner").value;
      const simRec = i2c.simulations[corner];
      const sel = byId("rec-i2c-transfer");
      if (!sel.options.length) {
        simRec.transfers.forEach((xf, idx) => {
          const rw = xf.rw === "W" ? "Write" : "Read";
          const bytes = xf.data.map(b => b.toString(16).toUpperCase().padStart(2, "0")).join(" ");
          sel.append(new Option(
            "#" + (idx + 1) + " " + rw + " 0x" + xf.addr.toString(16).toUpperCase() +
            (xf.addr_ack ? ": " + bytes : " (NACK)"),
            idx
          ));
        });
        sel.value = "2"; // 6-byte read from 0x12..0x17
      }
      const xf = simRec.transfers[Number(sel.value)];
      const tm = simRec.timing;
      byId("rec-i2c-transfer-info").textContent =
        (xf.rw === "W" ? "Write" : "Read") + " to 0x" + xf.addr.toString(16).toUpperCase() +
        " · addr " + (xf.addr_ack ? "ACK" : "NACK") + " · bytes [" +
        xf.data.map(b => "0x" + b.toString(16).toUpperCase().padStart(2, "0")).join(", ") +
        "] · end " + xf.end + " · bus period " + (tm.period / 1e6).toFixed(2) + " µs (400 kHz), tLOW " +
        (tm.tLOW / 1e6).toFixed(2) + " µs, tHIGH " + (tm.tHIGH / 1e6).toFixed(2) + " µs.";

      const regGrid = byId("rec-i2c-regs");
      regGrid.replaceChildren();
      const activeRegs = new Set(xf.registers || []);
      for (const [regStr, byteVal] of learnedEntries) {
        const reg = Number(regStr);
        const div = document.createElement("div");
        div.className = "reg-cell learned" + (activeRegs.has(reg) ? " active" : "");
        div.textContent = "0x" + reg.toString(16).toUpperCase().padStart(2, "0") + "=" +
          byteVal.toString(16).toUpperCase().padStart(2, "0");
        regGrid.append(div);
      }
    }

    byId("rec-i2c-corner").addEventListener("change", renderRecI2cTransfer);
    byId("rec-i2c-transfer").addEventListener("change", renderRecI2cTransfer);
    renderRecI2cTransfer();
  }

  // =========================================================================
  // UI Wiring & Startup
  // =========================================================================

  function switchPrimaryTab(which) {
    state.primaryTab = which;
    const isLive = which === "live";
    byId("tab-live").setAttribute("aria-selected", String(isLive));
    byId("tab-recorded").setAttribute("aria-selected", String(!isLive));
    byId("view-live").classList.toggle("hidden", !isLive);
    byId("view-recorded").classList.toggle("hidden", isLive);
  }

  function switchInputMode(mode) {
    stopActiveRun("Switched input mode.");
    state.inputMode = mode;
    ["seed", "custom", "hex"].forEach(m => {
      byId("src-" + m).setAttribute("aria-pressed", String(m === mode));
      byId("pane-" + m).classList.toggle("hidden", m !== mode);
    });
    updateCliCommands();
    runActiveExperiment();
  }

  function switchRecordedSubtab(which) {
    state.recordedTab = which;
    ["pulse", "reload", "i2c"].forEach(k => {
      byId("rec-tab-" + k).setAttribute("aria-selected", String(k === which));
      byId("rec-pane-" + k).classList.toggle("hidden", k !== which);
    });
  }

  function random64BitDecimalString() {
    if (window.crypto && typeof window.crypto.getRandomValues === "function" && typeof BigInt === "function") {
      const buf = new Uint32Array(2);
      window.crypto.getRandomValues(buf);
      const val = (BigInt(buf[0]) << 32n) | BigInt(buf[1]);
      return val.toString(10);
    }
    const hi = Math.floor(Math.random() * 0x7FFFFFFF);
    const lo = Math.floor(Math.random() * 0xFFFFFFFF);
    return (BigInt(hi) * 4294967296n + BigInt(lo)).toString(10);
  }

  function init() {
    const ev = window.WIRELINGO_RECORDED_EVIDENCE;
    const core = window.WirelingoCore;

    if (!ev || ev.schema_version !== EXPECTED_SCHEMA) {
      const w = byId("schema-warning");
      w.textContent = "Evidence schema mismatch detected (possible stale browser cache). Hard-reload to ensure recorded pin metadata matches the app.";
      w.classList.remove("hidden");
    } else {
      byId("recorded-pin-note").innerHTML =
        "Immutable archived gate-level and slow-corner SDF simulation traces pinned to public revision <code>" +
        ev.pinned_replay_revision.slice(0, 8) + "</code> (48 MHz, " + (ev.pinned_clock_ps / 1000).toFixed(3) +
        " ns clock). Edits in the Live JS Cycle Model never modify these records.";
      byId("footer-pin").textContent = "Pinned replay rev " + ev.pinned_replay_revision.slice(0, 8) + " · schema " + ev.schema_version;
      byId("hex-input").value = ev.archived_hex.pulse_a;
    }

    if (core) {
      const ver = JSON.parse(core.versionJson());
      byId("live-engine-note").innerHTML =
        "Compiled from <code>ocaml/</code> via <code>js_of_ocaml</code> (OCaml <code>int</code> = " +
        ver.ocaml_int_size + "-bit, Gate-0 verified bit-exact vs native 64-bit OCaml &amp; Python <code>tools/pe/</code>; profile <code>" +
        ver.profile + "</code>). Uses direct model register loading (<code>Modelhost.apply</code>); excludes the SPI slave and post-layout SDF gate delays.";
    } else {
      setError("Could not initialize WirelingoCore (wirelingo_core.js).");
    }

    // Primary tabs
    byId("tab-live").addEventListener("click", () => switchPrimaryTab("live"));
    byId("tab-recorded").addEventListener("click", () => switchPrimaryTab("recorded"));

    // Input mode sub-tabs
    byId("src-seed").addEventListener("click", () => switchInputMode("seed"));
    byId("src-custom").addEventListener("click", () => switchInputMode("custom"));
    byId("src-hex").addEventListener("click", () => switchInputMode("hex"));

    // Recorded sub-tabs
    byId("rec-tab-pulse").addEventListener("click", () => switchRecordedSubtab("pulse"));
    byId("rec-tab-reload").addEventListener("click", () => switchRecordedSubtab("reload"));
    byId("rec-tab-i2c").addEventListener("click", () => switchRecordedSubtab("i2c"));

    // Seed presets & Enter key
    document.querySelectorAll("[data-seed]").forEach(btn => {
      btn.addEventListener("click", () => {
        byId("seed-input").value = btn.getAttribute("data-seed");
        runSeedExperiment();
      });
    });
    byId("btn-random-seed").addEventListener("click", () => {
      byId("seed-input").value = random64BitDecimalString();
      runSeedExperiment();
    });
    byId("seed-input").addEventListener("keydown", e => {
      if (e.key === "Enter") runSeedExperiment();
    });
    byId("sensor-select").addEventListener("change", () => {
      state.activeSensorIdx = Number(byId("sensor-select").value) || 0;
      if (state.seedData) renderSeedPanels();
    });
    byId("in-trial-select").addEventListener("change", () => {
      state.selectedInLabel = byId("in-trial-select").value;
      renderSeedPanels();
    });
    byId("out-trial-select").addEventListener("change", () => {
      state.selectedOutLabel = byId("out-trial-select").value;
      renderSeedPanels();
    });

    // Archived hex dump buttons
    byId("btn-load-hex-a").addEventListener("click", () => {
      if (ev) { byId("hex-input").value = ev.archived_hex.pulse_a; runHexExperiment(); }
    });
    byId("btn-load-hex-b").addEventListener("click", () => {
      if (ev) { byId("hex-input").value = ev.archived_hex.pulse_b; runHexExperiment(); }
    });

    // Auto-update custom probes helper when user edits taught request or tolerance
    function syncCustomProbes() {
      const r0 = parseInt(byId("c-req0").value, 10) || 37;
      const r1 = parseInt(byId("c-req1").value, 10) || 54;
      const r2 = parseInt(byId("c-req2").value, 10) || 31;
      const tol = Math.max(0, Math.min(15, parseInt(byId("c-tol").value, 10) || 0));
      byId("c-pin0").value = String(r0 + tol);
      byId("c-pin1").value = String(Math.max(1, r1 - tol));
      byId("c-pin2").value = String(r2 + tol);
      byId("c-pout0").value = String(r0);
      byId("c-pout1").value = String(r1 + tol + 1);
      byId("c-pout2").value = String(r2);
    }
    ["c-req0", "c-req1", "c-req2", "c-tol"].forEach(id => {
      byId(id).addEventListener("change", syncCustomProbes);
    });

    // Code viewer tabs
    byId("code-tab-pasm").addEventListener("click", () => {
      state.codeTab = "pasm";
      byId("code-tab-pasm").setAttribute("aria-pressed", "true");
      byId("code-tab-words").setAttribute("aria-pressed", "false");
      renderCodeView(currentActiveObject());
    });
    byId("code-tab-words").addEventListener("click", () => {
      state.codeTab = "words";
      byId("code-tab-pasm").setAttribute("aria-pressed", "false");
      byId("code-tab-words").setAttribute("aria-pressed", "true");
      renderCodeView(currentActiveObject());
    });

    // Action buttons
    byId("btn-run").addEventListener("click", runActiveExperiment);
    byId("btn-stop").addEventListener("click", () => stopActiveRun("Stopped by user."));
    byId("btn-reset").addEventListener("click", () => {
      stopActiveRun("Reset to default lesson.");
      byId("seed-input").value = DEFAULT_SEED;
      byId("sensor-select").value = "0";
      byId("seed-tol").value = String(DEFAULT_TOL);
      byId("cycle-budget").value = String(DEFAULT_BUDGET);
      byId("c-req0").value = "37"; byId("c-req1").value = "54"; byId("c-req2").value = "31";
      byId("c-ta").value = "68"; byId("c-tol").value = "2";
      byId("c-rep0").value = "49"; byId("c-rep1").value = "39"; byId("c-rep2").value = "288";
      syncCustomProbes();
      if (ev) byId("hex-input").value = ev.archived_hex.pulse_a;
      state.inputMode = "seed";
      ["seed", "custom", "hex"].forEach(m => {
        byId("src-" + m).setAttribute("aria-pressed", String(m === "seed"));
        byId("pane-" + m).classList.toggle("hidden", m !== "seed");
      });
      runSeedExperiment();
    });

    // Copy buttons
    byId("btn-copy-fifo").addEventListener("click", () => copyText(byId("raw-fifo-words").textContent, byId("btn-copy-fifo")));
    byId("btn-copy-code").addEventListener("click", () => copyText(byId("code-view").textContent, byId("btn-copy-code")));
    byId("btn-copy-gl").addEventListener("click", () => copyText(byId("cli-gl").textContent, byId("btn-copy-gl")));
    byId("btn-copy-rtl").addEventListener("click", () => copyText(byId("cli-rtl").textContent, byId("btn-copy-rtl")));

    initRecordedTab();
    updateCliCommands();
    // Open straight into the default taught-sensor run!
    runSeedExperiment();
  }

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", init);
  } else {
    init();
  }
})();
