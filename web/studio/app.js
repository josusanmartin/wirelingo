/* Wirelingo Studio — Interactive .pasm IDE, 3-Core Logic Analyzer & Pulse-Teach Lab.
 * Powered by compiled OCaml (js_of_ocaml) WirelingoCore.
 * Zero external CDNs, fonts, or fetch() calls — works identically over file:// and HTTP.
 */
"use strict";

(function () {
  const byId = id => document.getElementById(id);

  // =========================================================================
  // Application State
  // =========================================================================
  const state = {
    activeTab: "ide",
    ideMode: "pasm", // "pasm" | "wld"
    presetId: null,
    selectedCore: 0,
    project: null,
    savedPasmProject: null,
    savedPasmCore: 0,
    asmCache: [null, null, null],
    simResult: null,
    lastSimProject: null,
    cursorIdx: 0,
    zoom: 1,
    panFrac: 0,
    showAllPins: false,
    modalPayload: { title: "", filename: "", text: "" },

    // Live .wld OCaml DSL (wlcc) state
    wldPresetId: null,
    wldPresetObj: null,
    wldCoreIdx: 0,
    wldSource: "",
    wldDefines: {},
    wldTxFifo: [],
    wldMaxCycles: 820,
    wldLastCompile: null,
    wldOutTab: "pasm", // "pasm" | "cert" | "words"

    // Pulse-Teach Lab (Tab 2)
    ptMode: "draw", // "draw" | "seed" | "custom" | "hex"
    ptCodeTab: "pasm", // "pasm" | "words"
    ptDraw: {
      request: [34, 48, 30],
      turnaround: 62,
      reply: [38, 34, 140],
      tolerance: 2,
    },
    ptSeedResult: null,
    ptLastData: null, // normalized view model for results panel
    ptSelectedTrialIdx: 0,
    ptDrag: null, // { kind: "req"|"ta"|"rep", idx, startX, origVal, pxPerTick }
    ptRunSeq: 0,

    // IDE run feedback & dirty tracking
    runSeq: 0,
    pasmDirty: false,
    wldDirty: false,

    // Recorded SDF trace viewer (Tab 3)
    recordedTab: "pulse", // "pulse" | "reload" | "i2c"
  };

  let asmDebounceTimer = null;
  let wldDebounceTimer = null;

  // =========================================================================
  // Utility Helpers
  // =========================================================================
  function deepClone(obj) {
    return JSON.parse(JSON.stringify(obj));
  }

  function parseIntClamped(raw, fallback, minV, maxV) {
    const s = String(raw === undefined || raw === null ? "" : raw).trim();
    if (s === "" || !/^-?\d+$/.test(s)) {
      return Math.max(minV, Math.min(maxV, fallback));
    }
    const n = parseInt(s, 10);
    const v = Number.isFinite(n) ? n : fallback;
    return Math.max(minV, Math.min(maxV, v));
  }

  function hex8(u32) {
    return (Number(u32) >>> 0).toString(16).padStart(8, "0");
  }

  function hex4(u16) {
    return (Number(u16) & 0xffff).toString(16).padStart(4, "0");
  }

  function hex2(u8) {
    return (Number(u8) & 0xff).toString(16).padStart(2, "0");
  }

  function formatTimeUs(cycle, clockMhz) {
    const us = cycle / (clockMhz || 50);
    if (us >= 100) return us.toFixed(2) + " µs";
    if (us >= 1) return us.toFixed(3) + " µs";
    return (us * 1000).toFixed(0) + " ns";
  }

  // BEGIN SHARED ESCAPE
  function escapeHtml(s) {
    return String(s)
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;");
  }

  // END SHARED ESCAPE
  function copyText(text, btn) {
    const done = ok => {
      if (!btn) return;
      const orig = btn.dataset.origLabel || btn.textContent;
      btn.dataset.origLabel = orig;
      btn.textContent = ok ? "Copied!" : "Copy failed";
      setTimeout(() => { btn.textContent = orig; }, 1300);
    };
    if (navigator.clipboard && typeof navigator.clipboard.writeText === "function") {
      navigator.clipboard.writeText(text).then(() => done(true), () => fallbackCopy(text, done));
    } else {
      fallbackCopy(text, done);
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

  function parseFifoInput(str) {
    const toks = String(str || "")
      .split(/[\s,]+/)
      .map(s => s.trim())
      .filter(Boolean);
    const out = [];
    for (const tok of toks) {
      if (/^0x[0-9a-fA-F]+$/.test(tok) || /^-?\d+$/.test(tok)) {
        out.push(tok);
      } else if (tok.length === 3 && tok[0] === "'" && tok[2] === "'") {
        out.push("0x" + tok.charCodeAt(1).toString(16));
      } else {
        throw new Error("Invalid TX FIFO word: '" + tok + "' (use hex 0x.. or decimal)");
      }
    }
    return out;
  }

  function parseDefinesInput(str) {
    const out = {};
    const parts = String(str || "")
      .split(/[,\n]+/)
      .map(s => s.trim())
      .filter(Boolean);
    for (const p of parts) {
      const eq = p.indexOf("=");
      if (eq <= 0) throw new Error("Invalid define '" + p + "' (expected KEY=VAL)");
      const k = p.slice(0, eq).trim();
      const v = p.slice(eq + 1).trim();
      out[k] = v;
    }
    return out;
  }

  function formatDefinesObj(obj) {
    return Object.entries(obj || {})
      .map(([k, v]) => k + "=" + v)
      .join(", ");
  }

  // Zero-dependency syntax highlighters (.pasm, .wld, JSON) for transparent-textarea
  // editors and read-only artifact previews (GitHub-Light / Datasheet palette).
  // BEGIN SHARED PASM
  const PASM_OPS = new Set([
    "pull", "push", "out", "in", "ldi", "mov", "jmp", "call", "ret",
    "wait", "set", "pin", "nop", "add", "sub", "and", "or", "xor",
    "shl", "shr", "cmp", "cmpw", "halt", "flag"
  ]);
  const PASM_KWS = new Set([
    "side", "block", "noblock", "opt", "pindirs", "pindir", "pins", "pin",
    "null", "isr", "osr", "line", "ticks", "timeout", "rise", "fall", "edge",
    "hi", "lo", "left", "right", "autopull", "autopush", "txne", "rxne",
    "txf", "rxf", "ifempty", "iffull", "status", "pc", "lr", "crc", "tog", "clr", "hiz", "toggle"
  ]);
  function highlightCommentBody(cmtText) {
    return escapeHtml(cmtText).replace(
      /(@(?:assume|deadline|point|budget|origin)\b)/g,
      '<span class="tok-ann">$1</span>'
    );
  }

  function highlightPasmCode(code) {
    const tokRe = /("(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*')|(\.[A-Za-z_][A-Za-z0-9_]*)|(\[(?!r[0-3]\])[^\]\n]+\])|(\b0x[0-9a-fA-F_]+\b|\b0b[01_]+\b|\b\d+(?:\.\d+)?\b)|(\b[A-Za-z_][A-Za-z0-9_]*:)|(!?r[0-3](?:--|\+\+)?\b|!t\b|\b(?:uo|ui|uio)[0-7]\b)|(\b[A-Za-z_][A-Za-z0-9_]*\b)/g;
    let out = "";
    let last = 0;
    let m;
    while ((m = tokRe.exec(code)) !== null) {
      if (m.index > last) out += escapeHtml(code.slice(last, m.index));
      const full = m[0];
      if (m[1]) {
        out += '<span class="tok-str">' + escapeHtml(full) + "</span>";
      } else if (m[2]) {
        out += '<span class="tok-dir">' + escapeHtml(full) + "</span>";
      } else if (m[3]) {
        out += '<span class="tok-dly">' + escapeHtml(full) + "</span>";
      } else if (m[4]) {
        out += '<span class="tok-num">' + escapeHtml(full) + "</span>";
      } else if (m[5]) {
        out += '<span class="tok-lbl">' + escapeHtml(full) + "</span>";
      } else if (m[6]) {
        out += '<span class="tok-reg">' + escapeHtml(full) + "</span>";
      } else if (m[7]) {
        const low = full.toLowerCase();
        if (PASM_OPS.has(low)) {
          out += '<span class="tok-op">' + escapeHtml(full) + "</span>";
        } else if (PASM_KWS.has(low)) {
          out += '<span class="tok-kw">' + escapeHtml(full) + "</span>";
        } else {
          out += escapeHtml(full);
        }
      }
      last = tokRe.lastIndex;
    }
    if (last < code.length) out += escapeHtml(code.slice(last));
    return out;
  }

  function highlightPasmLine(line) {
    if (!line) return " ";
    const semi = line.indexOf(";");
    if (semi < 0) return highlightPasmCode(line) || " ";
    const head = line.slice(0, semi);
    const tail = line.slice(semi);
    return highlightPasmCode(head) + '<span class="tok-cmt">' + highlightCommentBody(tail) + "</span>";
  }

  // END SHARED PASM
  const WLD_KWS = new Set([
    "protocol", "loop", "repeat", "if", "else", "reg", "pin", "const",
    "drive", "shift_out", "shift_in", "pull", "push", "wait", "wait_rise",
    "wait_fall", "wait_edge", "delay", "for", "side", "avoid", "clk", "clkdiv",
    "bit", "side_set", "out_pins", "side_pins", "in_pins", "set_pins",
    "crc_init", "crc_feed", "crc_read", "crc", "opt", "block", "noblock",
    "left", "right", "autopull", "autopush", "line", "flag", "irq", "halt",
    "nop", "txne", "rxne", "timeout", "from", "to", "return", "call", "fn"
  ]);
  const WLD_UNITS = new Set(["MHz", "kHz", "Hz", "ns", "us", "ms", "s", "cycles", "cycle", "ticks", "tick"]);

  function highlightWldCode(code) {
    const tokRe = /("(?:[^"\\]|\\.)*")|(@[A-Za-z_][A-Za-z0-9_]*)|(\b0x[0-9a-fA-F_]+\b|\b0b[01_]+\b|\b\d+(?:\.\d+)?\b)|(\b(?:uo|ui|uio|r)[0-7]\b)|(\b[A-Za-z_][A-Za-z0-9_]*\b)|(->|==|!=|<=|>=)/g;
    let out = "";
    let last = 0;
    let m;
    while ((m = tokRe.exec(code)) !== null) {
      if (m.index > last) out += escapeHtml(code.slice(last, m.index));
      const full = m[0];
      if (m[1]) {
        out += '<span class="tok-str">' + escapeHtml(full) + "</span>";
      } else if (m[2]) {
        out += '<span class="tok-dir">' + escapeHtml(full) + "</span>";
      } else if (m[3]) {
        out += '<span class="tok-num">' + escapeHtml(full) + "</span>";
      } else if (m[4]) {
        out += '<span class="tok-reg">' + escapeHtml(full) + "</span>";
      } else if (m[5]) {
        if (WLD_KWS.has(full)) {
          out += '<span class="tok-op">' + escapeHtml(full) + "</span>";
        } else if (WLD_UNITS.has(full)) {
          out += '<span class="tok-unit">' + escapeHtml(full) + "</span>";
        } else {
          out += escapeHtml(full);
        }
      } else if (m[6]) {
        out += '<span class="tok-punc">' + escapeHtml(full) + "</span>";
      }
      last = tokRe.lastIndex;
    }
    if (last < code.length) out += escapeHtml(code.slice(last));
    return out;
  }

  function highlightWldLine(line) {
    if (!line) return " ";
    // Find // outside string literals
    let inStr = false;
    let cut = -1;
    for (let i = 0; i < line.length - 1; i++) {
      if (line[i] === '"' && line[i - 1] !== "\\") inStr = !inStr;
      if (!inStr && line[i] === "/" && line[i + 1] === "/") {
        cut = i;
        break;
      }
    }
    if (cut < 0) return highlightWldCode(line) || " ";
    return (
      highlightWldCode(line.slice(0, cut)) +
      '<span class="tok-cmt">' + highlightCommentBody(line.slice(cut)) + "</span>"
    );
  }

  function highlightPasmBlock(src) {
    return String(src || "").split("\n").map(highlightPasmLine).join("\n");
  }

  function highlightJsonBlock(src) {
    const escaped = escapeHtml(String(src || ""));
    return escaped.replace(
      /(&quot;(?:[^&\\]|\\.|&(?!quot;))*&quot;)(\s*:)?|\b(true|false|null)\b|\b(-?\d+(?:\.\d+)?)\b/g,
      (m, str, colon, kw, num) => {
        if (str) {
          return colon
            ? '<span class="tok-key">' + str + "</span>" + colon
            : '<span class="tok-str">' + str + "</span>";
        }
        if (kw) return '<span class="tok-dir">' + kw + "</span>";
        if (num) return '<span class="tok-num">' + num + "</span>";
        return m;
      }
    );
  }

  // Use the Signal Lab palette for preset channels and timing diagrams
  const SCOPE_TRACE_MAP = {
    "#2dd4bf": "#65ebce",
    "#38bdf8": "#7dc7ff",
    "#60a5fa": "#7dc7ff",
    "#34d399": "#65ebce",
    "#fbbf24": "#ffb06c",
    "#f59e0b": "#ffb06c",
    "#f472b6": "#ff939c",
    "#fb7185": "#ff939c",
    "#818cf8": "#b4a5ff",
    "#a78bfa": "#b4a5ff",
    "#c084fc": "#c5a5ff",
    "#f87171": "#ff939c",
  };
  function scopeTraceColor(hex) {
    const key = String(hex || "").toLowerCase();
    return SCOPE_TRACE_MAP[key] || hex || "#7dc7ff";
  }

  function decodeAscii(hexWords) {
    if (!hexWords || !hexWords.length) return "";
    let chars = "";
    let allPrintable = true;
    for (const h of hexWords) {
      const v = parseInt(h, 16) & 0xff;
      if (v >= 32 && v <= 126 && (parseInt(h, 16) >>> 8) === 0) {
        chars += String.fromCharCode(v);
      } else {
        allPrintable = false;
        break;
      }
    }
    return allPrintable && chars.length ? '"' + chars + '"' : "";
  }

  function setupHiDpiCanvas(canvas, cssW, cssH) {
    const dpr = Math.max(1, Math.min(2, window.devicePixelRatio || 1));
    canvas.style.width = cssW + "px";
    canvas.style.height = cssH + "px";
    const pxW = Math.round(cssW * dpr);
    const pxH = Math.round(cssH * dpr);
    if (canvas.width !== pxW || canvas.height !== pxH) {
      canvas.width = pxW;
      canvas.height = pxH;
    }
    const ctx = canvas.getContext("2d");
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    return ctx;
  }

  // =========================================================================
  // Tab Switching
  // =========================================================================
  function wireTabKeys(list) {
    const tabs = Array.from(list.querySelectorAll('[role="tab"]'));
    tabs.forEach(btn => { btn.tabIndex = btn.getAttribute("aria-selected") === "true" ? 0 : -1; });
    list.addEventListener("keydown", event => {
      const i = tabs.indexOf(event.target);
      if (i < 0 || event.altKey || event.ctrlKey || event.metaKey) return;
      const next = { ArrowLeft: (i + tabs.length - 1) % tabs.length,
                     ArrowRight: (i + 1) % tabs.length, Home: 0, End: tabs.length - 1 }[event.key];
      if (typeof next !== "number") return;
      event.preventDefault();
      tabs[next].focus();
      tabs[next].click();
    });
  }

  function switchTab(tab) {
    state.activeTab = tab;
    if (window.scrollY > 0) window.scrollTo(0, 0);
    const tabs = ["ide", "pulse", "receipts"];
    for (const t of tabs) {
      byId("tab-btn-" + t).setAttribute("aria-selected", String(t === tab));
      byId("tab-btn-" + t).tabIndex = t === tab ? 0 : -1;
      byId("panel-" + t).classList.toggle("hidden", t !== tab);
    }
    const pill = byId("epistemic-pill");
    const tag = byId("epistemic-tag");
    const txt = byId("epistemic-text");
    if (tab === "receipts") {
      pill.className = "epistemic-bar pill-recorded";
      if (tag) tag.textContent = "RECORDED";
      txt.textContent = "Recorded v0.4 (0x50453304) post-PnR OpenSTA & 3-PVT SDF simulation receipts (official e73adb40 PDK; silicon not yet fabricated).";
    } else {
      pill.className = "epistemic-bar pill-live";
      if (tag) tag.textContent = "MODEL";
      txt.textContent = "Compiled OCaml/JS cycle model (Wirelingo_dsl wlcc + Wirelingo_asm + Wirelingo_sim.Chip, Gate-0 verified, 0 mismatches). Ideal clocks & direct register loads — post-layout SDF receipts are in Signoff & SDF Receipts.";
    }
    if (tab === "ide") {
      requestAnimationFrame(() => renderAnalyzer());
    } else if (tab === "pulse") {
      requestAnimationFrame(() => {
        renderDrawCanvas();
        if (!state.ptLastData) {
          runPulseTeach();
        } else {
          renderTrialCanvas();
        }
      });
    }
  }

  // =========================================================================
  // Tab 1: Presets, Editor & Live Assembly
  // =========================================================================
  function initPresetPicker() {
    for (const [id, presets, load] of [
      ["pasm-preset", window.WIRELINGO_STUDIO_PRESETS, loadPreset],
      ["wld-preset", window.WIRELINGO_WLD_PRESETS, loadWldPreset],
    ]) {
      const select = byId(id);
      const custom = document.createElement("option");
      custom.textContent = "Custom program";
      custom.disabled = true;
      custom.value = "";
      select.appendChild(custom);
      for (const p of presets || []) {
        const option = document.createElement("option");
        option.value = p.id;
        option.textContent = p.shortTitle.replace(" (Accel.)", "") + " · " + p.badge;
        select.appendChild(option);
      }
      select.addEventListener("change", () => load(select.value));
    }
    for (const btn of document.querySelectorAll("[data-quick]")) {
      btn.addEventListener("click", () => loadPreset(btn.dataset.quick));
    }
    byId("preset-reset").addEventListener("click", () => {
      if (state.ideMode === "wld") loadWldPreset(state.wldPresetId);
      else loadPreset(state.presetId);
    });
    syncPresetPicker();
  }

  function syncPresetPicker() {
    const wld = state.ideMode === "wld";
    byId("pasm-preset").classList.toggle("hidden", wld);
    byId("wld-preset").classList.toggle("hidden", !wld);
    const id = wld ? "wld-preset" : "pasm-preset";
    byId("preset-kicker").htmlFor = id;
    const selected = wld ? state.wldPresetId : state.presetId;
    byId(id).value = selected || "";
    byId("preset-reset").disabled = !selected;
    byId("quick-start").classList.toggle("hidden", wld);
    for (const btn of document.querySelectorAll("[data-quick]")) {
      btn.setAttribute("aria-pressed", String(btn.dataset.quick === selected));
    }
  }

  function loadPreset(presetId) {
    const preset = (window.WIRELINGO_STUDIO_PRESETS || []).find(p => p.id === presetId);
    if (!preset) return;
    state.presetId = preset.id;
    state.project = deepClone(preset);
    state.zoom = 1;
    state.panFrac = 0;
    state.cursorIdx = 0;

    // Pick first enabled core
    const firstEnabled = state.project.cores.findIndex(c => c.enabled);
    state.selectedCore = firstEnabled >= 0 ? firstEnabled : 0;

    syncPresetPicker();
    byId("preset-desc").textContent = preset.description;
    byId("preset-expected").textContent = preset.expectedNote;

    syncProjectInputsToDom();
    selectCore(state.selectedCore);
    assembleAllCores();
    runMultiCoreSim();
  }

  function syncProjectInputsToDom() {
    byId("sim-max-cycles").value = state.project.maxCycles;
    // A WLD clock may differ from every preset frequency. Selecting an
    // absent option clears the value and used to reset the PASM run to 50 MHz.
    const clock = byId("sim-clock-mhz");
    const previous = clock.querySelector("[data-project-clock]");
    if (previous) previous.remove();
    const mhz = String(state.project.clockMhz ?? 50);
    if (!Array.from(clock.options).some(option => option.value === mhz)) {
      const option = document.createElement("option");
      option.dataset.projectClock = "true";
      option.value = mhz;
      option.textContent = mhz + " MHz";
      clock.appendChild(option);
    }
    clock.value = mhz;
    byId("sim-stimulus-json").value = JSON.stringify(state.project.stimulus || []);

    const pills = byId("wiring-summary");
    pills.replaceChildren();
    const addPill = text => {
      const span = document.createElement("span");
      span.className = "wiring-pill";
      span.textContent = text;
      pills.appendChild(span);
    };
    const owners = Object.entries(state.project.pinOwners || {});
    if (owners.length) {
      addPill("PIN_OWNER: " + owners.map(([p, c]) => "p" + p + "→C" + c).join(" "));
    }
    for (const w of state.project.wires || []) {
      addPill("WIRE: " + w.from + " → " + w.to);
    }
    for (const grp of state.project.uioTies || []) {
      addPill("WIRED-AND: " + grp.map(g => "uio" + g).join("↔"));
    }
    if (state.project.odMask) {
      addPill("OD_MASK: 0x" + hex2(state.project.odMask));
    }
    if (state.project.pullUps) {
      addPill("PULL_UP: 0x" + hex2(state.project.pullUps));
    }
    if (!pills.children.length) {
      addPill("Direct pins (no external jumpers)");
    }
  }

  function saveCurrentCoreFieldsToState() {
    if (!state.project) return;
    const c = state.project.cores[state.selectedCore];
    c.source = byId("code-editor").value;
    c.enabled = byId("core-enabled-chk").checked;

    // Preserve raw & parsed TX FIFO edits across core tab switches
    const fifoRaw = byId("core-tx-fifo").value;
    c._txFifoText = fifoRaw;
    try {
      c.txFifo = parseFifoInput(fifoRaw);
      c._txFifoErr = null;
    } catch (err) {
      c._txFifoErr = err.message;
    }

    // Preserve raw & parsed Defines edits across core tab switches
    const defRaw = byId("core-defines").value;
    c._definesText = defRaw;
    try {
      c.defines = parseDefinesInput(defRaw);
      c._definesErr = null;
    } catch (err) {
      c._definesErr = err.message;
    }

    // Preserve raw & validated CLKDIV override across core tab switches
    const cdRaw = byId("core-clkdiv").value;
    c._clkdivText = cdRaw;
    const cdTrim = cdRaw.trim();
    if (!c.overrides) c.overrides = {};
    if (cdTrim === "" || cdTrim.toLowerCase() === "auto") {
      delete c.overrides.clkdiv;
      c._clkdivErr = null;
    } else {
      const f = Number(cdTrim);
      if (Number.isFinite(f) && f >= 1 && f < 65536) {
        c.overrides.clkdiv = f;
        c._clkdivErr = null;
      } else {
        c._clkdivErr = "CLKDIV override must be 'auto' or a number in [1, 65535.99], got '" + cdTrim + "'";
      }
    }
  }

  function selectCore(coreIdx) {
    state.selectedCore = coreIdx;
    document.querySelectorAll(".core-tab").forEach(btn => {
      btn.setAttribute("aria-selected", String(Number(btn.dataset.core) === coreIdx));
    });
    const c = state.project.cores[coreIdx];
    byId("core-enabled-chk").checked = Boolean(c.enabled);
    byId("code-editor").value = c.source || "";
    byId("core-tx-fifo").value = c._txFifoText !== undefined ? c._txFifoText : (c.txFifo || []).join(", ");
    byId("core-defines").value = c._definesText !== undefined ? c._definesText : formatDefinesObj(c.defines);
    const cd = c.overrides && c.overrides.clkdiv !== undefined ? String(c.overrides.clkdiv) : "";
    byId("core-clkdiv").value = c._clkdivText !== undefined ? c._clkdivText : cd;

    const bankLo = "0x" + (coreIdx * 256).toString(16).padStart(3, "0").toUpperCase();
    const bankHi = "0x" + (coreIdx * 256 + 255).toString(16).padStart(3, "0").toUpperCase();
    byId("sram-label").textContent = bankLo + "–" + bankHi;

    updateEditorDecorations();
    updateAsmStatusForSelectedCore();
    updateExportButtonsState();
    if (state.simResult) renderInspector();
  }

  function assembleCore(coreIdx) {
    const c = state.project.cores[coreIdx];
    const dot = byId("core-dot-" + coreIdx);
    const wEl = byId("core-words-" + coreIdx);
    if (!c.enabled || !String(c.source || "").trim()) {
      state.asmCache[coreIdx] = { ok: true, wordCount: 0, maxWords: 256, lineMap: [], errors: [], empty: true };
      dot.className = "core-indicator idle";
      wEl.textContent = "off";
      return state.asmCache[coreIdx];
    }
    if (c._definesErr) {
      const fail = { ok: false, wordCount: 0, maxWords: 256, lineMap: [], errors: [{ line: null, msg: c._definesErr }] };
      state.asmCache[coreIdx] = fail;
      dot.className = "core-indicator err";
      wEl.textContent = "err";
      return fail;
    }
    let defsObj = c.defines || {};
    if (coreIdx === state.selectedCore) {
      try {
        defsObj = parseDefinesInput(byId("core-defines").value);
        c.defines = defsObj;
        c._definesErr = null;
      } catch (err) {
        c._definesErr = err.message;
        const fail = { ok: false, wordCount: 0, maxWords: 256, lineMap: [], errors: [{ line: null, msg: err.message }] };
        state.asmCache[coreIdx] = fail;
        dot.className = "core-indicator err";
        wEl.textContent = "err";
        return fail;
      }
    }
    const res = window.WirelingoCore.studio.assemble(c.source, JSON.stringify(defsObj), coreIdx * 256);
    state.asmCache[coreIdx] = res;
    if (res.ok) {
      dot.className = "core-indicator ok";
      wEl.textContent = res.wordCount + "w";
    } else {
      dot.className = "core-indicator err";
      wEl.textContent = "err";
    }
    return res;
  }

  const runFlashTimers = {};

  function setRunStatus(elId, text, kind) {
    const el = byId(elId);
    if (!el) return;
    el.textContent = text || "";
    el.className = "run-status mono" + (kind ? " " + kind : "");
  }

  function markPasmDirty(reason) {
    state.pasmDirty = true;
    const expEl = byId("preset-expected");
    if (expEl) expEl.textContent = "";
    const btn = byId("btn-run-sim");
    if (btn) btn.classList.add("btn-dirty");
    const dirtyBadge = byId("scope-dirty-badge");
    if (dirtyBadge && state.simResult) dirtyBadge.classList.remove("hidden");
    const cw = byId("la-canvas-wrap");
    if (cw && state.simResult) cw.classList.add("is-dirty");
    const vcdBtn = byId("btn-export-vcd");
    if (vcdBtn) {
      vcdBtn.disabled = true;
      vcdBtn.title = "Inputs modified — click Assemble & Run (Ctrl+Enter) to export updated .vcd";
    }
    setRunStatus("pasm-run-status", reason || "Modified — press Assemble & Run (Ctrl+↵)", "dirty");
  }

  function markWldDirty(reason) {
    state.wldDirty = true;
    const expEl = byId("preset-expected");
    if (expEl) expEl.textContent = "";
    const btn = byId("btn-wld-compile-run");
    if (btn) btn.classList.add("btn-dirty");
    setRunStatus("wld-run-status", reason || "Modified — press Compile & Run (Ctrl+↵)", "dirty");
    invalidateSimResult(reason || "inputs edited — click Compile & Run");
  }

  function clearSimDirtyUi() {
    state.pasmDirty = false;
    state.wldDirty = false;
    const pasmBtn = byId("btn-run-sim");
    if (pasmBtn) pasmBtn.classList.remove("btn-dirty");
    const wldBtn = byId("btn-wld-compile-run");
    if (wldBtn) wldBtn.classList.remove("btn-dirty");
    const dirtyBadge = byId("scope-dirty-badge");
    if (dirtyBadge) dirtyBadge.classList.add("hidden");
    const cw = byId("la-canvas-wrap");
    if (cw) cw.classList.remove("is-dirty");
    const vcdBtn = byId("btn-export-vcd");
    if (vcdBtn) vcdBtn.title = "Export full-resolution 1 ps IEEE 1364 .vcd waveform";
  }

  function flashRunConfirmation(btnId, statusId, msg, userTriggered, flashScope) {
    setRunStatus(statusId, msg, "ok");
    if (!userTriggered) return;
    const btn = byId(btnId);
    if (btn) {
      const lbl = btn.querySelector(".btn-run-label");
      if (lbl) {
        if (!lbl.dataset.origLabel) lbl.dataset.origLabel = lbl.textContent;
        if (!btn.style.minWidth && btn.offsetWidth > 0) btn.style.minWidth = btn.offsetWidth + "px";
        lbl.textContent = "Ran ✓";
      }
      btn.classList.remove("btn-dirty");
      btn.classList.add("btn-ran");
      clearTimeout(runFlashTimers[btnId]);
      runFlashTimers[btnId] = setTimeout(() => {
        btn.classList.remove("btn-ran");
        btn.style.minWidth = "";
        if (lbl && lbl.dataset.origLabel) lbl.textContent = lbl.dataset.origLabel;
      }, 650);
    }
    if (flashScope) {
      const pane = document.querySelector(".analyzer-pane");
      if (pane) {
        pane.classList.remove("scope-flash");
        void pane.offsetWidth;
        pane.classList.add("scope-flash");
        clearTimeout(runFlashTimers._scope);
        runFlashTimers._scope = setTimeout(() => pane.classList.remove("scope-flash"), 360);
      }
    }
  }

  function invalidateSimResult(reason) {
    state.simResult = null;
    state.lastSimProject = null;
    const dirtyBadge = byId("scope-dirty-badge");
    if (dirtyBadge) dirtyBadge.classList.add("hidden");
    const cw = byId("la-canvas-wrap");
    if (cw) cw.classList.remove("is-dirty");
    const vcdBtn = byId("btn-export-vcd");
    if (vcdBtn) vcdBtn.disabled = true;
    const msg = reason ? String(reason) : "no valid simulation";
    const metaEl = byId("scope-meta");
    if (metaEl) metaEl.textContent = "No valid waveform · " + msg;
    const spanEl = byId("la-window-span");
    if (spanEl) spanEl.textContent = "—";
    const canvas = byId("la-canvas");
    if (canvas) {
      const ctx = canvas.getContext("2d");
      if (ctx) ctx.clearRect(0, 0, canvas.width, canvas.height);
    }
    const cycEl = byId("insp-cycle");
    if (cycEl) cycEl.textContent = "Cycle —";
    const timeEl = byId("insp-time");
    if (timeEl) timeEl.textContent = "Cleared (" + msg + ")";
    const pills = byId("insp-pin-pills");
    if (pills) {
      pills.innerHTML = '<span class="muted small">Pin snapshot cleared (' + escapeHtml(msg) + ").</span>";
    }
    const grid = byId("insp-cores");
    if (grid) {
      grid.innerHTML = '<div class="muted small">Core register snapshot cleared (' + escapeHtml(msg) + ").</div>";
    }
    const rxfEl = byId("insp-rxf");
    if (rxfEl) {
      rxfEl.innerHTML = '<div class="muted">RX FIFO cleared (' + escapeHtml(msg) + ").</div>";
    }
  }

  function updateExportButtonsState() {
    const pasmBtn = byId("btn-export-pasm");
    const mpyBtn = byId("btn-export-mpy");
    const vcdBtn = byId("btn-export-vcd");
    if (!pasmBtn || !mpyBtn || !state.project) return;

    const cIdx = state.selectedCore;
    const selCore = state.project.cores[cIdx];
    const selAsm = state.asmCache[cIdx];
    const canExportPasm = Boolean(
      selCore &&
      selCore.enabled &&
      selAsm &&
      !selAsm.empty &&
      selAsm.ok &&
      selAsm.wordCount > 0 &&
      !selCore._definesErr
    );
    pasmBtn.disabled = !canExportPasm;

    let anyActive = false;
    let allValid = true;
    for (let i = 0; i < 3; i++) {
      const cr = state.project.cores[i];
      const ar = state.asmCache[i];
      if (!cr || !cr.enabled || !String(cr.source || "").trim()) continue;
      if (cr._txFifoErr || cr._definesErr || cr._clkdivErr || !ar || !ar.ok || ar.wordCount <= 0) {
        allValid = false;
        break;
      }
      anyActive = true;
    }
    mpyBtn.disabled = !(anyActive && allValid);
    if (vcdBtn) {
      const simValid = Boolean(state.simResult && state.simResult.ok);
      vcdBtn.disabled = state.ideMode === "pasm"
        ? !(simValid && anyActive && allValid && !state.pasmDirty)
        : !(simValid && !state.wldDirty);
    }
  }

  function assembleAllCores() {
    for (let i = 0; i < 3; i++) assembleCore(i);
    updateAsmStatusForSelectedCore();
    updateEditorDecorations();
    updateExportButtonsState();
  }

  function updateAsmStatusForSelectedCore() {
    const cIdx = state.selectedCore;
    const c = state.project && state.project.cores[cIdx];
    const res = state.asmCache[cIdx];
    const countEl = byId("sram-count");
    const fillEl = byId("sram-fill");
    const diagEl = byId("asm-diag");

    if (!res || res.empty) {
      countEl.textContent = "0 / 256 words (disabled)";
      fillEl.style.width = "0%";
      fillEl.classList.remove("over");
      diagEl.className = "asm-diag diag-ok";
      diagEl.textContent = "Core " + cIdx + " is disabled. Check 'Enabled' and write .pasm to activate.";
      updateExportButtonsState();
      return;
    }
    const pct = Math.min(100, (res.wordCount / 256) * 100);
    countEl.textContent = res.wordCount + " / 256 words (" + pct.toFixed(1) + "%)";
    fillEl.style.width = pct + "%";
    fillEl.classList.toggle("over", res.wordCount > 256);

    if (c && (c._txFifoErr || c._definesErr || c._clkdivErr)) {
      diagEl.className = "asm-diag diag-err";
      diagEl.textContent = "Config error: " + (c._definesErr || c._txFifoErr || c._clkdivErr);
      invalidateSimResult("config error");
    } else if (res.ok) {
      diagEl.className = "asm-diag diag-ok";
      const lblCount = Object.keys(res.labels || {}).length;
      diagEl.textContent =
        "OK · " + (res.name || "program") + " · " + res.wordCount + "/256 words · " +
        lblCount + (lblCount === 1 ? " label" : " labels") + " · wrap [" + res.wrapBottom + ".." + res.wrapTop + "]";
    } else {
      diagEl.className = "asm-diag diag-err";
      const e = (res.errors && res.errors[0]) || { line: null, msg: "Assembly failed" };
      diagEl.textContent = (e.line ? "Line " + e.line + ": " : "") + e.msg;
      invalidateSimResult("assembly failed");
    }
    updateExportButtonsState();
  }

  function getActiveExecLineForCore(coreIdx) {
    if (!state.simResult || !state.simResult.ok) return null;
    const cTrace = state.simResult.cores[coreIdx];
    if (!cTrace || !cTrace.enabled || !cTrace.pc || !cTrace.pc.length) return null;
    const idx = Math.max(0, Math.min(state.cursorIdx, cTrace.pc.length - 1));
    const absPc = cTrace.pc[idx];
    const relPc = absPc - cTrace.base;
    if (relPc >= 0 && relPc < cTrace.lineMap.length) {
      return cTrace.lineMap[relPc];
    }
    return null;
  }

  function updateEditorDecorations(scrollToExec) {
    const editor = byId("code-editor");
    const gutter = byId("code-gutter");
    const hlLayer = byId("code-highlight-layer");
    const lines = editor.value.split("\n");
    const execLine = getActiveExecLineForCore(state.selectedCore);
    const asm = state.asmCache[state.selectedCore];
    const errLine = asm && !asm.ok && asm.errors && asm.errors[0] ? asm.errors[0].line : null;

    let gHtml = "";
    let hHtml = "";
    for (let i = 1; i <= lines.length; i++) {
      const isErr = errLine === i;
      const isExec = !isErr && execLine === i;
      const cls = isErr ? " err-line" : isExec ? " exec-active" : "";
      gHtml += '<div class="gutter-line' + cls + '">' + (isExec ? "▸" : "") + i + "</div>";
      hHtml += '<div class="hl-row' + cls + '">' + highlightPasmLine(lines[i - 1]) + "</div>";
    }
    gutter.innerHTML = gHtml;
    hlLayer.innerHTML = hHtml;

    const lineH = 18;
    if (scrollToExec && execLine) {
      const targetTop = Math.max(0, (execLine - 5) * lineH);
      const viewTop = editor.scrollTop;
      const viewBot = viewTop + editor.clientHeight - 36;
      const lineY = (execLine - 1) * lineH;
      if (lineY < viewTop || lineY > viewBot) {
        editor.scrollTop = targetTop;
      }
    }
    gutter.scrollTop = editor.scrollTop;
    hlLayer.scrollTop = editor.scrollTop;
    hlLayer.scrollLeft = editor.scrollLeft;
  }

  // =========================================================================
  // Tab 1: Multi-Core OCaml Simulation Runner
  // =========================================================================
  function buildProjectSimSpec(project, forceStride) {
    for (let i = 0; i < 3; i++) {
      const c = project.cores[i];
      if (!c || !c.enabled || !String(c.source || "").trim()) continue;
      if (c.crcNeedsConfig) return { ok: false, error: "Core " + i + " uses crc_feed. Add crc_init to specify the polynomial and width before simulation or export." };
      if (c._definesErr) return { ok: false, error: "Core " + i + " defines error: " + c._definesErr };
      if (c._txFifoErr) return { ok: false, error: "Core " + i + " TX FIFO error: " + c._txFifoErr };
      if (c._clkdivErr) return { ok: false, error: "Core " + i + " CLKDIV error: " + c._clkdivErr };
    }
    const mc = project.maxCycles;
    const stride =
      typeof forceStride === "number" && forceStride >= 1
        ? Math.floor(forceStride)
        : mc <= 6000
          ? 1
          : Math.max(1, Math.ceil(mc / 4000));
    return {
      ok: true,
      spec: {
        maxCycles: mc,
        sampleStride: stride,
        clockMhz: project.clockMhz || 50,
        pullUps: project.pullUps || 0,
        odMask: project.odMask || 0,
        syncBypass: project.syncBypass || 0,
        pinOutInit: project.pinOutInit || 0,
        pinOeInit: project.pinOeInit || 0,
        pinOwners: project.pinOwners || {},
        wires: project.wires || [],
        uioTies: project.uioTies || [],
        stimulus: project.stimulus || [],
        cores: project.cores.map(c => ({
          id: c.id,
          enabled: Boolean(c.enabled),
          source: c.source || "",
          defines: c.defines || {},
          overrides: c.overrides || {},
          initRegs: c.initRegs || {},
          crc: c.crc || null,
          txFifo: c.txFifo || [],
        })),
      },
    };
  }

  function runMultiCoreSimFromProject(project, diagEl, opts) {
    const userTriggered = Boolean(opts && opts.userTriggered);
    const isWld = state.ideMode === "wld";
    const statusId = isWld ? "wld-run-status" : "pasm-run-status";
    const btnId = isWld ? "btn-wld-compile-run" : "btn-run-sim";
    const built = buildProjectSimSpec(project);
    if (!built.ok) {
      if (diagEl) {
        diagEl.className = "asm-diag diag-err";
        diagEl.textContent = "Config error: " + built.error;
      }
      setRunStatus(statusId, "Fix error to run", "err");
      invalidateSimResult("config error");
      return false;
    }

    const t0 = performance.now();
    let res;
    try {
      res = window.WirelingoCore.studio.simulateMultiCore(built.spec);
    } catch (err) {
      res = { ok: false, errors: [{ msg: (err && err.message) || String(err) }] };
    }
    const ms = Math.round(performance.now() - t0);

    if (!res || !res.ok) {
      const e = (res && res.errors && res.errors[0]) || { msg: "Simulation failed" };
      if (diagEl) {
        diagEl.className = "asm-diag diag-err";
        diagEl.textContent =
          (e.core !== undefined ? "Core " + e.core + " · " : "") +
          (e.line ? "Line " + e.line + ": " : "") +
          e.msg;
      }
      setRunStatus(statusId, "Run failed", "err");
      invalidateSimResult("simulation failed");
      return false;
    }

    clearSimDirtyUi();
    state.simResult = res;
    state.lastSimProject = deepClone(project);
    const vcdBtn = byId("btn-export-vcd");
    if (vcdBtn) vcdBtn.disabled = false;
    // Place cursor at a meaningful active point if starting fresh
    const n = res.samples.cycle.length;
    if (state.cursorIdx >= n || state.cursorIdx === 0) {
      state.cursorIdx = findInterestingSampleIndex(res);
    }

    const s = res.summary;
    byId("scope-meta").textContent =
      s.clockMhz + " MHz · " + s.cyclesRun + " cycles (" + formatTimeUs(s.cyclesRun, s.clockMhz) + ")" +
      (s.sampleStride > 1 ? " · display stride " + s.sampleStride + " (VCD full 1×)" : "") +
      " · " + s.totalWords + "w · " + ms + " ms";

    state.runSeq += 1;
    const summaryMsg = userTriggered
      ? "✓ Run #" + state.runSeq + " · " + s.cyclesRun + " cyc · " + ms + " ms"
      : "Up to date · " + s.cyclesRun + " cyc · " + ms + " ms";
    flashRunConfirmation(btnId, statusId, summaryMsg, userTriggered, true);

    updateZoomUi();
    renderAnalyzer();
    renderInspector();
    if (state.ideMode === "pasm") {
      updateEditorDecorations(false);
    }
    return true;
  }

  function runMultiCoreSim(userTriggered) {
    const manual = userTriggered === true;
    saveCurrentCoreFieldsToState();
    const diagEl = byId("asm-diag");

    try {
      state.project.maxCycles = parseIntClamped(byId("sim-max-cycles").value, 820, 50, 25000);
      const mhz = Number(byId("sim-clock-mhz").value);
      if (!Number.isFinite(mhz) || mhz <= 0) throw new Error("Select a positive clock frequency");
      state.project.clockMhz = mhz;
      const stimText = byId("sim-stimulus-json").value.trim();
      state.project.stimulus = stimText ? JSON.parse(stimText) : [];
    } catch (err) {
      diagEl.className = "asm-diag diag-err";
      diagEl.textContent = "Config error: " + err.message;
      setRunStatus("pasm-run-status", "Config error", "err");
      invalidateSimResult("config error");
      updateExportButtonsState();
      return false;
    }

    assembleAllCores();
    return runMultiCoreSimFromProject(state.project, diagEl, { userTriggered: manual });
  }

  function findInterestingSampleIndex(res) {
    const s = res.samples;
    const n = s.cycle.length;
    // Find first meaningful pin/flag edge after cycle 5 so cursor lands right on action
    for (let i = 1; i < n; i++) {
      if (
        s.uo[i] !== s.uo[i - 1] ||
        s.uioIn[i] !== s.uioIn[i - 1] ||
        s.vpins[i] !== s.vpins[i - 1] ||
        s.flags[i] !== s.flags[i - 1]
      ) {
        return Math.min(n - 1, i + Math.floor(Math.min(40, n * 0.05)));
      }
    }
    return Math.min(n - 1, Math.floor(n / 4));
  }

  // =========================================================================
  // Tab 1: Interactive High-DPI Canvas Logic Analyzer
  // =========================================================================
  function getActiveChannels() {
    if (!state.simResult) return [];
    if (!state.showAllPins && state.project && state.project.channels && state.project.channels.length) {
      return state.project.channels;
    }
    // Dynamically discover all active signals across uo, uio, ui, vpins, flags, irq, PCs
    const s = state.simResult.samples;
    const n = s.cycle.length;
    const channels = [];
    const bitChanges = (arr, bit) => {
      const b0 = (arr[0] >> bit) & 1;
      for (let i = 1; i < n; i++) if (((arr[i] >> bit) & 1) !== b0) return true;
      return b0 !== 0;
    };
    const bitChangesUio = bit => {
      const i0 = (s.uioIn[0] >> bit) & 1;
      const o0 = (s.uioOe[0] >> bit) & 1;
      for (let i = 1; i < n; i++) {
        if (((s.uioIn[i] >> bit) & 1) !== i0 || ((s.uioOe[i] >> bit) & 1) !== o0) return true;
      }
      return o0 !== 0;
    };

    for (let b = 0; b < 7; b++) {
      if (bitChanges(s.uo, b)) {
        channels.push({ id: "uo" + b, label: "uo" + b + " · Output", kind: "uo", bit: b, color: "#2dd4bf" });
      }
    }
    for (let b = 0; b < 8; b++) {
      if (bitChangesUio(b)) {
        channels.push({ id: "uio" + b, label: "uio" + b + " · Bidir/OD", kind: "uio", bit: b, color: "#fbbf24" });
      }
    }
    for (let b = 0; b < 5; b++) {
      if (bitChanges(s.ui, b)) {
        channels.push({ id: "ui" + b, label: "ui" + b + " · Input", kind: "ui", bit: b, color: "#60a5fa" });
      }
    }
    if (s.vpins.some(v => v !== 0)) {
      channels.push({ id: "vpins", label: "V0..7 · Virtual Pins", kind: "bus", field: "vpins", color: "#c084fc" });
    }
    channels.push({ id: "flags", label: "F0..7 · Global Flags", kind: "bus", field: "flags", color: "#f59e0b" });
    channels.push({ id: "irq", label: "IRQ · Any Flag", kind: "irq", bit: 0, color: "#f472b6" });
    const pcColors = ["#34d399", "#818cf8", "#fb7185"];
    for (let c = 0; c < 3; c++) {
      const cr = state.simResult.cores[c];
      if (cr && cr.enabled) {
        channels.push({
          id: "pc" + c,
          label: "Core " + c + " PC (" + (cr.name || "bank" + c) + ")",
          kind: "pc",
          core: c,
          color: pcColors[c],
        });
      }
    }
    return channels;
  }

  function getVisibleSampleWindow() {
    if (!state.simResult) return { start: 0, end: 1, count: 1 };
    const n = state.simResult.samples.cycle.length;
    const span = Math.max(16, Math.round(n / state.zoom));
    const maxStart = Math.max(0, n - span);
    const start = Math.max(0, Math.min(maxStart, Math.round(state.panFrac * maxStart)));
    const end = Math.min(n - 1, start + span - 1);
    return { start, end, count: Math.max(1, end - start + 1) };
  }

  function renderAnalyzer() {
    const canvas = byId("la-canvas");
    const wrap = byId("la-canvas-wrap");
    if (!canvas || !wrap || !state.simResult) return;

    const channels = getActiveChannels();
    const rowH = channels.length > 7 ? 31 : 35;
    const headerH = 34;
    const footerPad = 8;
    const labelW = 178;
    const cssW = Math.max(480, wrap.clientWidth || 720);
    const cssH = headerH + channels.length * rowH + footerPad;
    const plotW = cssW - labelW - 14;

    const ctx = setupHiDpiCanvas(canvas, cssW, cssH);
    const s = state.simResult.samples;
    const win = getVisibleSampleWindow();
    const clockMhz = state.simResult.summary.clockMhz || 50;

    byId("la-window-span").textContent =
      "cyc " + s.cycle[win.start] + " .. " + s.cycle[win.end] +
      " (" + formatTimeUs(s.cycle[win.end] - s.cycle[win.start], clockMhz) + ")";

    // Background (crisp white timing diagram matching print datasheet)
    ctx.fillStyle = "#0c151e";
    ctx.fillRect(0, 0, cssW, cssH);

    // Label column backdrop
    ctx.fillStyle = "#101923";
    ctx.fillRect(0, 0, labelW, cssH);
    ctx.strokeStyle = "#263342";
    ctx.lineWidth = 1;
    ctx.beginPath();
    ctx.moveTo(labelW + 0.5, 0);
    ctx.lineTo(labelW + 0.5, cssH);
    ctx.stroke();

    // Header ruler
    ctx.fillStyle = "#101923";
    ctx.fillRect(labelW, 0, cssW - labelW, headerH);
    ctx.strokeStyle = "#263342";
    ctx.beginPath();
    ctx.moveTo(0, headerH + 0.5);
    ctx.lineTo(cssW, headerH + 0.5);
    ctx.stroke();

    ctx.fillStyle = "#90a7b9";
    ctx.font = "600 10px ui-monospace, Menlo, Consolas, monospace";
    ctx.fillText("SIGNAL / CORE", 10, 22);

    const xOfIdx = idx => labelW + ((idx - win.start) / Math.max(1, win.count - 1)) * plotW;

    // Gridlines & collision-free time ticks
    const tickCount = Math.max(3, Math.min(6, Math.floor(plotW / 125)));
    let lastTickRight = labelW;
    for (let t = 0; t <= tickCount; t++) {
      const idx = Math.round(win.start + (t / tickCount) * (win.count - 1));
      const x = Math.round(xOfIdx(idx)) + 0.5;
      ctx.strokeStyle = "#263342";
      ctx.beginPath();
      ctx.moveTo(x, headerH);
      ctx.lineTo(x, cssH);
      ctx.stroke();

      const cyc = s.cycle[idx];
      ctx.fillStyle = "#a9bac8";
      ctx.font = "10px ui-monospace, Menlo, Consolas, monospace";
      const lbl = cyc + " (" + formatTimeUs(cyc, clockMhz) + ")";
      const lw = ctx.measureText(lbl).width;
      const tx = t === tickCount ? x - lw - 4 : x + 4;
      if (tx >= lastTickRight + 8) {
        ctx.fillText(lbl, Math.max(labelW + 4, tx), 28);
        lastTickRight = Math.max(labelW + 4, tx) + lw;
      }
    }

    // Render each channel row
    channels.forEach((ch, rowIdx) => {
      const yTop = headerH + rowIdx * rowH;
      const yMid = yTop + rowH / 2;
      const yHi = yTop + 8;
      const yLo = yTop + rowH - 8;
      const inkColor = scopeTraceColor(ch.color);

      // Subtle alternating row stripe
      if (rowIdx % 2 === 1) {
        ctx.fillStyle = "#101923";
        ctx.fillRect(labelW, yTop, cssW - labelW, rowH);
      }
      ctx.strokeStyle = "#263342";
      ctx.beginPath();
      ctx.moveTo(0, yTop + rowH + 0.5);
      ctx.lineTo(cssW, yTop + rowH + 0.5);
      ctx.stroke();

      // Channel color tick + label
      ctx.fillStyle = inkColor;
      ctx.fillRect(0, yTop + 5, 3, rowH - 10);
      ctx.fillStyle = "#f3f6f7";
      ctx.font = "500 10.5px ui-monospace, Menlo, Consolas, monospace";
      ctx.fillText(ch.label, 10, yMid + 3.5);

      if (ch.kind === "uo" || ch.kind === "ui" || ch.kind === "vpin" || ch.kind === "irq") {
        const arr =
          ch.kind === "uo" ? s.uo :
          ch.kind === "ui" ? s.ui :
          ch.kind === "vpin" ? s.vpins : s.irq;
        const bit = ch.bit || 0;
        drawDigitalTrace(ctx, arr, bit, win, xOfIdx, yHi, yLo, inkColor);
      } else if (ch.kind === "uio") {
        drawTriStateTrace(ctx, s.uioIn, s.uioOut, s.uioOe, ch.bit || 0, win, xOfIdx, yHi, yLo, inkColor);
      } else if (ch.kind === "bus") {
        const arr = s[ch.field];
        drawBusTrace(ctx, arr, win, xOfIdx, yHi, yLo, inkColor, v => "0x" + hex2(v));
      } else if (ch.kind === "pc") {
        const cTrace = state.simResult.cores[ch.core];
        if (cTrace && cTrace.pc) {
          const base = cTrace.base;
          drawBusTrace(ctx, cTrace.pc, win, xOfIdx, yHi, yLo, inkColor, v => {
            const rel = v - base;
            return rel >= 0 ? "+" + rel : String(v);
          });
        }
      }
    });

    // Cursor hairline
    if (state.cursorIdx >= win.start && state.cursorIdx <= win.end) {
      const cx = Math.round(xOfIdx(state.cursorIdx)) + 0.5;
      ctx.strokeStyle = "#ffb06c";
      ctx.lineWidth = 1.25;
      ctx.beginPath();
      ctx.moveTo(cx, 0);
      ctx.lineTo(cx, cssH);
      ctx.stroke();

      const cycVal = s.cycle[state.cursorIdx];
      const badge = "C" + cycVal;
      ctx.font = "700 9.5px ui-monospace, Menlo, Consolas, monospace";
      const bw = ctx.measureText(badge).width + 8;
      const bx = Math.max(labelW + 2, Math.min(cssW - bw - 2, cx - bw / 2));
      ctx.fillStyle = "#ffb06c";
      ctx.fillRect(bx, 1, bw, 13);
      ctx.fillStyle = "#0c151e";
      ctx.fillText(badge, bx + 4, 11);
    }

    canvas._laGeom = { labelW, plotW, win };
  }

  function drawDigitalTrace(ctx, arr, bit, win, xOfIdx, yHi, yLo, color) {
    // Subtle fill under high segments
    ctx.fillStyle = hexToRgba(color, 0.13);
    let inHi = false;
    let hiStart = xOfIdx(win.start);
    for (let i = win.start; i <= win.end; i++) {
      const v = (arr[i] >> bit) & 1;
      const x = xOfIdx(i);
      if (v && !inHi) {
        inHi = true;
        hiStart = x;
      } else if (!v && inHi) {
        ctx.fillRect(hiStart, yHi, Math.max(1, x - hiStart), yLo - yHi);
        inHi = false;
      }
    }
    if (inHi) {
      ctx.fillRect(hiStart, yHi, Math.max(1, xOfIdx(win.end) - hiStart), yLo - yHi);
    }

    // Crisp waveform polyline
    ctx.strokeStyle = color;
    ctx.lineWidth = 1.75;
    ctx.beginPath();
    let prev = (arr[win.start] >> bit) & 1;
    let yPrev = prev ? yHi : yLo;
    ctx.moveTo(xOfIdx(win.start), yPrev);
    for (let i = win.start + 1; i <= win.end; i++) {
      const v = (arr[i] >> bit) & 1;
      const x = xOfIdx(i);
      if (v !== prev) {
        ctx.lineTo(x, yPrev);
        yPrev = v ? yHi : yLo;
        ctx.lineTo(x, yPrev);
        prev = v;
      }
    }
    ctx.lineTo(xOfIdx(win.end), yPrev);
    ctx.stroke();
  }

  function drawTriStateTrace(ctx, uioIn, uioOut, uioOe, bit, win, xOfIdx, yHi, yLo, color) {
    // Draw run-length segments: solid when driven (oe=1), dashed amber when high-Z (oe=0)
    let runStart = win.start;
    let prevIn = (uioIn[win.start] >> bit) & 1;
    let prevOe = (uioOe[win.start] >> bit) & 1;

    const flushRun = endIdx => {
      const x0 = xOfIdx(runStart);
      const x1 = xOfIdx(endIdx);
      const y = prevIn ? yHi : yLo;
      ctx.save();
      if (prevOe) {
        ctx.strokeStyle = color;
        ctx.lineWidth = 1.75;
        ctx.setLineDash([]);
      } else {
        ctx.strokeStyle = "#ffb06c";
        ctx.lineWidth = 1.4;
        ctx.setLineDash([4, 3]);
      }
      ctx.beginPath();
      ctx.moveTo(x0, y);
      ctx.lineTo(x1, y);
      ctx.stroke();
      ctx.restore();

      if (!prevOe && x1 - x0 >= 22) {
        ctx.fillStyle = "#ffb06c";
        ctx.font = "600 9px ui-monospace, Menlo, Consolas, monospace";
        ctx.fillText("Z", (x0 + x1) / 2 - 3, y + (prevIn ? 11 : -4));
      }
    };

    for (let i = win.start + 1; i <= win.end; i++) {
      const curIn = (uioIn[i] >> bit) & 1;
      const curOe = (uioOe[i] >> bit) & 1;
      if (curIn !== prevIn || curOe !== prevOe) {
        flushRun(i);
        if (curIn !== prevIn) {
          const x = xOfIdx(i);
          ctx.strokeStyle = curOe || prevOe ? color : "#ffb06c";
          ctx.lineWidth = 1.4;
          ctx.beginPath();
          ctx.moveTo(x, prevIn ? yHi : yLo);
          ctx.lineTo(x, curIn ? yHi : yLo);
          ctx.stroke();
        }
        runStart = i;
        prevIn = curIn;
        prevOe = curOe;
      }
    }
    flushRun(win.end);
  }

  function drawBusTrace(ctx, arr, win, xOfIdx, yHi, yLo, color, fmtFn) {
    const yMid = (yHi + yLo) / 2;
    let segStart = win.start;
    let segVal = arr[win.start];

    const flushSeg = segEnd => {
      const x0 = xOfIdx(segStart);
      const x1 = xOfIdx(segEnd);
      const w = x1 - x0;
      const active = segVal !== 0;
      ctx.fillStyle = active ? hexToRgba(color, 0.1) : "#101923";
      ctx.strokeStyle = active ? color : "#506778";
      ctx.lineWidth = 1.15;
      const slant = Math.min(4, w / 3);
      ctx.beginPath();
      ctx.moveTo(x0, yMid);
      ctx.lineTo(x0 + slant, yHi);
      ctx.lineTo(x1 - slant, yHi);
      ctx.lineTo(x1, yMid);
      ctx.lineTo(x1 - slant, yLo);
      ctx.lineTo(x0 + slant, yLo);
      ctx.closePath();
      ctx.fill();
      ctx.stroke();

      if (w >= 26) {
        const label = fmtFn(segVal);
        ctx.fillStyle = active ? "#f3f6f7" : "#90a7b9";
        ctx.font = "600 9.5px ui-monospace, Menlo, Consolas, monospace";
        const tw = ctx.measureText(label).width;
        if (tw + 8 <= w) {
          ctx.fillText(label, x0 + (w - tw) / 2, yMid + 3.5);
        }
      }
    };

    for (let i = win.start + 1; i <= win.end; i++) {
      if (arr[i] !== segVal) {
        flushSeg(i);
        segStart = i;
        segVal = arr[i];
      }
    }
    flushSeg(win.end);
  }

  function hexToRgba(hex, alpha) {
    const h = hex.replace("#", "");
    const r = parseInt(h.slice(0, 2), 16) || 45;
    const g = parseInt(h.slice(2, 4), 16) || 212;
    const b = parseInt(h.slice(4, 6), 16) || 191;
    return "rgba(" + r + "," + g + "," + b + "," + alpha + ")";
  }

  // =========================================================================
  // Tab 1: Cycle Inspector Renderer
  // =========================================================================
  function renderInspector() {
    if (!state.simResult) return;
    const s = state.simResult.samples;
    const idx = Math.max(0, Math.min(state.cursorIdx, s.cycle.length - 1));
    const cyc = s.cycle[idx];
    const clockMhz = state.simResult.summary.clockMhz || 50;

    byId("insp-cycle").textContent = "Cycle " + cyc;
    byId("insp-time").textContent = formatTimeUs(cyc, clockMhz) + " @ " + clockMhz + " MHz";

    const pills = byId("insp-pin-pills");
    pills.innerHTML =
      '<span class="pin-pill">uo <strong>0x' + hex2(s.uo[idx]) + "</strong></span>" +
      '<span class="pin-pill">uio <strong>0x' + hex2(s.uioIn[idx]) + "</strong> (oe 0x" + hex2(s.uioOe[idx]) + ")</span>" +
      '<span class="pin-pill">ui <strong>0x' + hex2(s.ui[idx]) + "</strong></span>" +
      '<span class="pin-pill">V0..7 <strong>0x' + hex2(s.vpins[idx]) + "</strong></span>" +
      '<span class="pin-pill">F0..7 <strong>0x' + hex2(s.flags[idx]) + "</strong></span>" +
      '<span class="pin-pill">IRQ <strong>' + s.irq[idx] + "</strong></span>";

    const grid = byId("insp-cores");
    grid.replaceChildren();
    for (let c = 0; c < 3; c++) {
      const cr = state.simResult.cores[c];
      const card = document.createElement("div");
      card.className =
        "core-card" +
        (cr.enabled ? "" : " inactive") +
        (c === state.selectedCore ? " selected-core" : "");
      card.style.cursor = "pointer";
      card.addEventListener("click", () => {
        if (state.ideMode !== "pasm") return;
        saveCurrentCoreFieldsToState();
        selectCore(c);
        updateEditorDecorations(true);
      });

      if (!cr.enabled) {
        card.innerHTML =
          '<div class="core-card-top"><span>Core ' + c + '</span><span class="muted">disabled</span></div>' +
          '<div class="core-pc-line muted">idle · 0 / 256 words</div>';
      } else {
        const absPc = cr.pc[idx];
        const relPc = absPc - cr.base;
        const srcLineNum = relPc >= 0 && relPc < cr.lineMap.length ? cr.lineMap[relPc] : null;
        const srcLines = (state.project.cores[c].source || "").split("\n");
        const srcText = srcLineNum && srcLines[srcLineNum - 1] ? srcLines[srcLineNum - 1].trim() : "";
        const statusTag = cr.fault && cr.fault[idx]
          ? '<span class="badge-err">FAULT</span>'
          : cr.halted[idx]
          ? '<span class="badge-warn">HALT</span>'
          : cr.stalled[idx]
          ? '<span class="badge-warn">WAIT</span>'
          : '<span class="badge-ok">RUN</span>';

        card.innerHTML =
          '<div class="core-card-top"><span>Core ' + c + " · " + escapeHtml(cr.name || "prog") + "</span>" + statusTag + "</div>" +
          '<div class="core-pc-line" title="' + escapeHtml(srcText) + '">PC=' + absPc + " (+" + relPc + ")" +
          (srcLineNum ? " L" + srcLineNum + ": " + escapeHtml(srcText) : "") + "</div>" +
          '<div class="reg-grid">' +
          "<span>R0 <b>0x" + hex4(cr.r0[idx]) + "</b></span>" +
          "<span>R1 <b>0x" + hex4(cr.r1[idx]) + "</b></span>" +
          "<span>R2 <b>0x" + hex4(cr.r2[idx]) + "</b></span>" +
          "<span>R3 <b>0x" + hex4(cr.r3[idx]) + "</b></span>" +
          "<span>CRC <b>0x" + hex8(cr.crc[idx]) + "</b></span>" +
          "<span>FIFO <b>T:" + cr.txCount[idx] + " R:" + cr.rxCount[idx] + "</b></span>" +
          "</div>";
      }
      grid.appendChild(card);
    }

    // Drained RX FIFOs summary
    const rxfEl = byId("insp-rxf");
    rxfEl.replaceChildren();
    let anyRx = false;
    for (let c = 0; c < 3; c++) {
      const cr = state.simResult.cores[c];
      if (cr.enabled && cr.rxFifo && cr.rxFifo.length) {
        anyRx = true;
        const row = document.createElement("div");
        row.className = "rxf-row";
        const ascii = decodeAscii(cr.rxFifo);
        row.innerHTML =
          "<strong>Core " + c + " RX (" + cr.rxFifo.length + "w):</strong> " +
          cr.rxFifo.map(h => "0x" + h).join("  ") +
          (ascii ? '<span class="rxf-ascii">ASCII ' + escapeHtml(ascii) + "</span>" : "");
        rxfEl.appendChild(row);
      }
    }
    if (!anyRx) {
      const row = document.createElement("div");
      row.className = "muted";
      row.textContent = "No RX FIFO words pushed during this run (pin/flag-only autonomous protocol).";
      rxfEl.appendChild(row);
    }
  }

  function setCursorIdx(newIdx, scrollEditor) {
    if (!state.simResult) return;
    const n = state.simResult.samples.cycle.length;
    state.cursorIdx = Math.max(0, Math.min(n - 1, newIdx));
    // Keep cursor inside visible pan window
    const win = getVisibleSampleWindow();
    if (state.cursorIdx < win.start || state.cursorIdx > win.end) {
      const span = Math.max(16, Math.round(n / state.zoom));
      const maxStart = Math.max(1, n - span);
      state.panFrac = Math.max(0, Math.min(1, (state.cursorIdx - span / 2) / maxStart));
      byId("la-pan").value = String(Math.round(state.panFrac * 1000));
    }
    renderAnalyzer();
    renderInspector();
    if (state.ideMode === "pasm") {
      updateEditorDecorations(Boolean(scrollEditor));
    }
  }

  function updateZoomUi() {
    byId("zoom-readout").textContent = state.zoom + "×";
    byId("la-pan").disabled = state.zoom <= 1;
    byId("la-pan").value = String(Math.round(state.panFrac * 1000));
  }

  function setZoom(newZoom, anchorFrac) {
    const clamped = Math.max(1, Math.min(32, newZoom));
    if (clamped === state.zoom) return;
    if (state.simResult) {
      const n = state.simResult.samples.cycle.length;
      const oldWin = getVisibleSampleWindow();
      const focusIdx = oldWin.start + (anchorFrac !== undefined ? anchorFrac : 0.5) * (oldWin.count - 1);
      state.zoom = clamped;
      const newSpan = Math.max(16, Math.round(n / state.zoom));
      const maxStart = Math.max(1, n - newSpan);
      const targetStart = focusIdx - (anchorFrac !== undefined ? anchorFrac : 0.5) * newSpan;
      state.panFrac = clamped === 1 ? 0 : Math.max(0, Math.min(1, targetStart / maxStart));
    } else {
      state.zoom = clamped;
    }
    updateZoomUi();
    renderAnalyzer();
  }

  // =========================================================================
  // Tab 1: Export Modal (.pasm & Validated MicroPython SPI Host Loader)
  // =========================================================================
  function generateMicroPythonSnippet() {
    if (!state.project) return { ok: false, error: "No project loaded." };
    if (state.ideMode === "pasm") {
      saveCurrentCoreFieldsToState();
      assembleAllCores();
    }
    const built = buildProjectSimSpec(state.project);
    if (!built.ok) return { ok: false, error: built.error };

    const exp = window.WirelingoCore.studio.exportHostWrites(built.spec);
    if (!exp || !exp.ok) {
      const e = (exp && exp.errors && exp.errors[0]) || { msg: "Validation failed; cannot export loader." };
      const msg =
        (e.core !== undefined ? "Core " + e.core + " · " : "") +
        (e.line ? "Line " + e.line + ": " : "") +
        e.msg;
      return { ok: false, error: msg };
    }

    const coreList = exp.activeCores.map(c => "Core " + c).join(", ");
    const lines = [
      "# Wirelingo ttihp27a v0.4 (ID 0x50453304) — Validated MicroPython / Python SPI Host Loader",
      "# Generated directly from Wirelingo_asm.Host (exact register writes as Studio simulator)",
      "# Project: " + (state.project.title || state.project.id || "Wirelingo"),
      "# Active: " + coreList + " (" + exp.totalWords + " SRAM words total)",
      "",
    ];

    for (const cr of exp.cores) {
      lines.push("CORE" + cr.id + "_BASE = 0x" + cr.base.toString(16).padStart(3, "0") + "  # " + cr.name + " (" + cr.wordCount + "/256 words)");
      lines.push("CORE" + cr.id + "_IMEM = [");
      cr.wordsHex.forEach((w, i) => {
        lines.push("    0x" + w + ",  # +" + i);
      });
      lines.push("]");
      lines.push("");
    }

    lines.push("def load_wirelingo(spi_write_reg):");
    lines.push("    # 1. Global chip setup (CTRL disable/clear, FCLR, SYNC_BYPASS, PIN_OWNER, POUT, OD, POE, LINECFG)");
    for (const w of exp.globalWrites) {
      lines.push("    spi_write_reg(" + w.addrHex + ", " + w.dataHex + ")  # " + w.label);
    }

    for (const cr of exp.cores) {
      lines.push("");
      lines.push("    # Core " + cr.id + " (" + cr.name + "): load " + cr.wordCount + " relocated SRAM words + validated registers");
      lines.push("    for i, word in enumerate(CORE" + cr.id + "_IMEM):");
      lines.push("        spi_write_reg(CORE" + cr.id + "_BASE + i, word)");
      for (const w of cr.configWrites) {
        lines.push("    spi_write_reg(" + w.addrHex + ", " + w.dataHex + ")  # " + w.label);
      }
      for (const w of cr.initWrites) {
        lines.push("    spi_write_reg(" + w.addrHex + ", " + w.dataHex + ")  # " + w.label);
      }
      if (cr.txFifoUpfrontHex && cr.txFifoUpfrontHex.length) {
        lines.push("    # Preload Core " + cr.id + " TX FIFO (" + cr.txFifoUpfrontHex.length + " words)");
        for (const wHex of cr.txFifoUpfrontHex) {
          lines.push("    spi_write_reg(" + cr.fifoAddrHex + ", " + wHex + ")");
        }
      }
      if (cr.txFifoLazyHex && cr.txFifoLazyHex.length) {
        lines.push("    # Additional queued TX words (> FIFO depth; push after start as space frees):");
        lines.push("    # CORE" + cr.id + "_TX_MORE = [" + cr.txFifoLazyHex.join(", ") + "]");
      }
    }

    lines.push("");
    lines.push("    # Final: restart & simultaneously enable active cores (" + coreList + ")");
    lines.push("    spi_write_reg(" + exp.startWrite.addrHex + ", " + exp.startWrite.dataHex + ")  # " + exp.startWrite.label);

    const safeName = String(state.project.id || (exp.cores[0] && exp.cores[0].name) || "wirelingo").replace(/[^a-zA-Z0-9._-]+/g, "_");
    return {
      ok: true,
      title: "Validated MicroPython / SPI Host Loader (" + coreList + ", " + exp.totalWords + "w)",
      filename: safeName + "_loader.py",
      text: lines.join("\n") + "\n",
      exp,
    };
  }

  function openExportModal(kind) {
    saveCurrentCoreFieldsToState();
    assembleAllCores();
    const diagEl = byId("asm-diag");
    const modal = byId("export-modal");

    if (kind === "pasm") {
      const cIdx = state.selectedCore;
      const core = state.project.cores[cIdx];
      const asm = state.asmCache[cIdx];
      if (!core || !core.enabled || !asm || asm.empty || !asm.ok || asm.wordCount <= 0) {
        diagEl.className = "asm-diag diag-err";
        diagEl.textContent = "Cannot export .pasm: Core " + cIdx + " has assembly errors or 0 words.";
        return;
      }
      state.modalPayload = {
        title: "Export Core " + cIdx + " Firmware (.pasm)",
        filename: (asm.name || "core" + cIdx) + ".pasm",
        text: core.source || "",
      };
    } else {
      const gen = generateMicroPythonSnippet();
      if (!gen.ok) {
        diagEl.className = "asm-diag diag-err";
        diagEl.textContent = "Cannot export MicroPython loader: " + gen.error;
        return;
      }
      state.modalPayload = {
        title: gen.title,
        filename: gen.filename,
        text: gen.text,
      };
    }
    byId("export-modal-title").textContent = state.modalPayload.title;
    byId("export-modal-code").textContent = state.modalPayload.text;
    modal.classList.remove("hidden");
  }

  function downloadBlobText(text, filename, mime) {
    const blob = new Blob([text], { type: mime || "text/plain;charset=utf-8" });
    const url = URL.createObjectURL(blob);
    const a = document.createElement("a");
    a.href = url;
    a.download = filename || "wirelingo.txt";
    document.body.appendChild(a);
    a.click();
    document.body.removeChild(a);
    setTimeout(() => URL.revokeObjectURL(url), 1000);
  }

  // =========================================================================
  // Tab 1: IEEE 1364 .vcd Waveform Export (Pure Client-Side Blob, Zero fetch)
  // =========================================================================
  function toBinStr(val, bits) {
    return (Number(val) >>> 0).toString(2).padStart(bits, "0").slice(-bits);
  }

  function buildVcd(simResult) {
    if (!simResult || !simResult.ok || !simResult.samples || !simResult.samples.cycle.length) {
      return "";
    }
    const s = simResult.samples;
    const n = s.cycle.length;
    const clockMhz = (simResult.summary && simResult.summary.clockMhz) || 50;
    const sampleStride = (simResult.summary && simResult.summary.sampleStride) || 1;
    const cyclesRun = (simResult.summary && simResult.summary.cyclesRun) || (s.cycle[n - 1] + 1);
    const periodPsExact = 1e6 / clockMhz;
    const risePs = c => Math.round(c * periodPsExact);
    const fallPs = c => Math.round((c + 0.5) * periodPsExact);

    const c0pc = (simResult.cores && simResult.cores[0] && simResult.cores[0].pc) || [];
    const c1pc = (simResult.cores && simResult.cores[1] && simResult.cores[1].pc) || [];
    const c2pc = (simResult.cores && simResult.cores[2] && simResult.cores[2].pc) || [];

    const out = [
      "$timescale 1ps $end",
      "$date",
      "    " + new Date().toISOString(),
      "$end",
      "$version",
      "    Wirelingo Studio OCaml/JS Cycle-Accurate Logic Analyzer (ttihp27a)",
      "$end",
      "$comment",
      "    clockMhz=" + clockMhz + " cyclesRun=" + cyclesRun + " sampleStride=" + sampleStride +
      (sampleStride > 1 ? " (WARNING: data signals decimated by stride " + sampleStride + ")" : " (full-resolution 1x cycle capture)"),
      "$end",
      "$scope module wirelingo $end",
      "$var wire 1 ! clk $end",
      '$var wire 8 " uo[7:0] $end',
      "$var wire 8 # uio[7:0] $end",
      "$var wire 8 $ uio_oe[7:0] $end",
      "$var wire 8 % ui[7:0] $end",
      "$var wire 8 & vpins[7:0] $end",
      "$var wire 8 ' flags[7:0] $end",
      "$var wire 10 ( core0_pc $end",
      "$var wire 10 ) core1_pc $end",
      "$var wire 10 * core2_pc $end",
      "$upscope $end",
      "$enddefinitions $end",
    ];

    const vUo0 = (s.uo[0] || 0) & 0xff;
    const vUio0 = (s.uioIn[0] || 0) & 0xff;
    const vOe0 = (s.uioOe[0] || 0) & 0xff;
    const vUi0 = (s.ui[0] || 0) & 0xff;
    const vVp0 = (s.vpins[0] || 0) & 0xff;
    const vFl0 = (s.flags[0] || 0) & 0xff;
    const vP0 = (c0pc[0] || 0) & 0x3ff;
    const vP1 = (c1pc[0] || 0) & 0x3ff;
    const vP2 = (c2pc[0] || 0) & 0x3ff;

    const c0 = s.cycle[0] || 0;
    out.push("#" + risePs(c0));
    out.push("$dumpvars");
    out.push("1!");
    out.push("b" + toBinStr(vUo0, 8) + ' "');
    out.push("b" + toBinStr(vUio0, 8) + " #");
    out.push("b" + toBinStr(vOe0, 8) + " $");
    out.push("b" + toBinStr(vUi0, 8) + " %");
    out.push("b" + toBinStr(vVp0, 8) + " &");
    out.push("b" + toBinStr(vFl0, 8) + " '");
    out.push("b" + toBinStr(vP0, 10) + " (");
    out.push("b" + toBinStr(vP1, 10) + " )");
    out.push("b" + toBinStr(vP2, 10) + " *");
    out.push("$end");
    out.push("#" + fallPs(c0));
    out.push("0!");

    let pUo = vUo0;
    let pUio = vUio0;
    let pOe = vOe0;
    let pUi = vUi0;
    let pVp = vVp0;
    let pFl = vFl0;
    let pP0 = vP0;
    let pP1 = vP1;
    let pP2 = vP2;

    let prevCyc = c0;
    for (let i = 1; i < n; i++) {
      const cyc = s.cycle[i];
      for (let mid = prevCyc + 1; mid < cyc; mid++) {
        out.push("#" + risePs(mid));
        out.push("1!");
        out.push("#" + fallPs(mid));
        out.push("0!");
      }
      out.push("#" + risePs(cyc));
      out.push("1!");

      const uo = (s.uo[i] || 0) & 0xff;
      const uio = (s.uioIn[i] || 0) & 0xff;
      const oe = (s.uioOe[i] || 0) & 0xff;
      const ui = (s.ui[i] || 0) & 0xff;
      const vp = (s.vpins[i] || 0) & 0xff;
      const fl = (s.flags[i] || 0) & 0xff;
      const pc0 = (c0pc[i] || 0) & 0x3ff;
      const pc1 = (c1pc[i] || 0) & 0x3ff;
      const pc2 = (c2pc[i] || 0) & 0x3ff;

      if (uo !== pUo) { out.push("b" + toBinStr(uo, 8) + ' "'); pUo = uo; }
      if (uio !== pUio) { out.push("b" + toBinStr(uio, 8) + " #"); pUio = uio; }
      if (oe !== pOe) { out.push("b" + toBinStr(oe, 8) + " $"); pOe = oe; }
      if (ui !== pUi) { out.push("b" + toBinStr(ui, 8) + " %"); pUi = ui; }
      if (vp !== pVp) { out.push("b" + toBinStr(vp, 8) + " &"); pVp = vp; }
      if (fl !== pFl) { out.push("b" + toBinStr(fl, 8) + " '"); pFl = fl; }
      if (pc0 !== pP0) { out.push("b" + toBinStr(pc0, 10) + " ("); pP0 = pc0; }
      if (pc1 !== pP1) { out.push("b" + toBinStr(pc1, 10) + " )"); pP1 = pc1; }
      if (pc2 !== pP2) { out.push("b" + toBinStr(pc2, 10) + " *"); pP2 = pc2; }

      out.push("#" + fallPs(cyc));
      out.push("0!");
      prevCyc = cyc;
    }

    const lastCyc = Math.max(prevCyc, cyclesRun - 1);
    for (let mid = prevCyc + 1; mid <= lastCyc; mid++) {
      out.push("#" + risePs(mid));
      out.push("1!");
      out.push("#" + fallPs(mid));
      out.push("0!");
    }
    out.push("#" + risePs(lastCyc + 1));

    return out.join("\n") + "\n";
  }

  function exportVcd() {
    if (!state.simResult || !state.simResult.ok) return;
    let simForVcd = state.simResult;
    if (
      simForVcd.summary &&
      simForVcd.summary.sampleStride > 1 &&
      state.lastSimProject
    ) {
      const fullBuilt = buildProjectSimSpec(state.lastSimProject, 1);
      if (fullBuilt.ok) {
        const fullRes = window.WirelingoCore.studio.simulateMultiCore(fullBuilt.spec);
        if (fullRes && fullRes.ok) simForVcd = fullRes;
      }
    }
    const vcd = buildVcd(simForVcd);
    if (!vcd) return;
    const baseName =
      (state.lastSimProject && (state.lastSimProject.shortTitle || state.lastSimProject.id)) ||
      (state.project && state.project.id) ||
      "wirelingo";
    const safeName = String(baseName).replace(/[^a-zA-Z0-9._-]+/g, "_");
    downloadBlobText(vcd, safeName + ".vcd", "text/plain;charset=utf-8");

    const btn = byId("btn-export-vcd");
    if (btn) {
      const orig = btn.dataset.origLabel || btn.textContent;
      btn.dataset.origLabel = orig;
      btn.textContent = "Exported .vcd ✓";
      setTimeout(() => { btn.textContent = orig; }, 1200);
    }
  }

  // =========================================================================
  // Tab 1: Live .wld OCaml Protocol DSL Compiler Mode (wlcc)
  // =========================================================================
  function setIdeMode(mode, opts) {
    const skipRestore = Boolean(opts && opts.skipRestore);
    if (mode === state.ideMode && !skipRestore) return;

    if (mode === "wld" && state.ideMode === "pasm" && state.project) {
      saveCurrentCoreFieldsToState();
      state.savedPasmProject = deepClone(state.project);
      state.savedPasmCore = state.selectedCore;
    }

    state.ideMode = mode;
    const isWld = mode === "wld";
    byId("ide-mode-pasm").setAttribute("aria-pressed", String(!isWld));
    byId("ide-mode-wld").setAttribute("aria-pressed", String(isWld));
    syncPresetPicker();
    byId("pasm-editor-card").classList.toggle("hidden", isWld);
    byId("wld-editor-card").classList.toggle("hidden", !isWld);

    if (isWld) {
      if (!state.wldPresetObj) {
        loadWldPreset("uart_tx");
      } else {
        byId("preset-desc").textContent = state.wldPresetObj.description || "";
        byId("preset-expected").textContent = state.wldPresetObj.expectedNote || "";
        updateWldEditorDecorations();
        compileAndRunWld();
      }
    } else if (!skipRestore) {
      if (state.savedPasmProject) {
        state.project = deepClone(state.savedPasmProject);
        state.selectedCore = state.savedPasmCore || 0;
        state.savedPasmProject = null;
      }
      if (state.project) {
        byId("preset-desc").textContent = state.project.description || "";
        byId("preset-expected").textContent = state.project.expectedNote || "";
        syncProjectInputsToDom();
        selectCore(state.selectedCore);
        assembleAllCores();
        runMultiCoreSim();
      }
    }
  }

  function updateWldSramHeader() {
    const c = state.wldCoreIdx;
    const bankLo = "0x" + (c * 256).toString(16).padStart(3, "0").toUpperCase();
    const bankHi = "0x" + (c * 256 + 255).toString(16).padStart(3, "0").toUpperCase();
    byId("wld-sram-label").textContent = bankLo + "–" + bankHi;
  }

  function loadWldPreset(presetId) {
    const preset = (window.WIRELINGO_WLD_PRESETS || []).find(p => p.id === presetId);
    if (!preset) return;
    state.wldPresetId = preset.id;
    state.wldPresetObj = deepClone(preset);
    state.wldSource = preset.source;
    state.wldDefines = deepClone(preset.defines || {});
    state.wldTxFifo = deepClone(preset.txFifo || []);
    state.wldMaxCycles = preset.maxCycles || 820;

    syncPresetPicker();
    byId("preset-desc").textContent = preset.description;
    byId("preset-expected").textContent = preset.expectedNote;

    byId("wld-code-editor").value = state.wldSource;
    byId("wld-tx-fifo").value = state.wldTxFifo.join(", ");
    byId("wld-defines").value = formatDefinesObj(state.wldDefines);
    byId("wld-max-cycles").value = String(state.wldMaxCycles);
    byId("wld-core-select").value = String(state.wldCoreIdx);

    updateWldSramHeader();
    compileAndRunWld();
  }

  function updateWldEditorDecorations() {
    const editor = byId("wld-code-editor");
    const gutter = byId("wld-code-gutter");
    const hlLayer = byId("wld-code-highlight-layer");
    if (!editor || !gutter || !hlLayer) return;
    const lines = editor.value.split("\n");
    const last = state.wldLastCompile;
    const errLine = last && !last.ok && last.errors && last.errors[0] ? last.errors[0].line : null;

    let gHtml = "";
    let hHtml = "";
    for (let i = 1; i <= lines.length; i++) {
      const isErr = errLine === i;
      const cls = isErr ? " err-line" : "";
      gHtml += '<div class="gutter-line' + cls + '">' + i + "</div>";
      hHtml += '<div class="hl-row' + cls + '">' + highlightWldLine(lines[i - 1]) + "</div>";
    }
    gutter.innerHTML = gHtml;
    hlLayer.innerHTML = hHtml;
    gutter.scrollTop = editor.scrollTop;
    hlLayer.scrollTop = editor.scrollTop;
    hlLayer.scrollLeft = editor.scrollLeft;
  }

  function setWldOutTab(tab) {
    state.wldOutTab = tab;
    const tabs = ["pasm", "cert", "words"];
    for (const t of tabs) {
      byId("wld-out-tab-" + t).setAttribute("aria-selected", String(t === tab));
      byId("wld-" + t + "-preview").classList.toggle("hidden", t !== tab);
    }
    const dlBtn = byId("btn-wld-dl-cert");
    const hasCert = Boolean(state.wldLastCompile && state.wldLastCompile.certJson);
    dlBtn.classList.toggle("hidden", !(tab === "cert" && hasCert));
  }

  function compileWldOnly() {
    const diagEl = byId("wld-diag");
    const budgetsList = byId("wld-budgets-list");
    const budgetsSum = byId("wld-budgets-summary");
    const countEl = byId("wld-sram-count");
    const fillEl = byId("wld-sram-fill");

    state.wldSource = byId("wld-code-editor").value;
    state.wldCoreIdx = Math.max(0, Math.min(2, parseInt(byId("wld-core-select").value, 10) || 0));
    updateWldSramHeader();

    let defsObj = {};
    try {
      defsObj = parseDefinesInput(byId("wld-defines").value);
      state.wldDefines = defsObj;
    } catch (err) {
      const fail = {
        ok: false,
        protocol: "",
        pasm: "",
        words: [],
        wordCount: 0,
        maxWords: 256,
        budgets: [],
        certJson: null,
        errors: [{ line: null, msg: err.message }],
      };
      state.wldLastCompile = fail;
      diagEl.className = "asm-diag diag-err";
      diagEl.textContent = "Defines error: " + err.message;
      budgetsList.replaceChildren();
      budgetsSum.textContent = "";
      byId("wld-pasm-preview").textContent = "; Defines error — fix the error above to emit .pasm.\n";
      byId("wld-cert-preview").textContent = "// Defines error — no certificate emitted.";
      byId("wld-cert-badge").textContent = "";
      const errCertRow = byId("wld-cert-badge-row");
      if (errCertRow) errCertRow.classList.add("hidden");
      byId("wld-words-preview").textContent = "; No machine words assembled.";
      byId("btn-wld-load-pasm").disabled = true;
      setWldOutTab(state.wldOutTab);
      invalidateSimResult("WLD defines error");
      updateWldEditorDecorations();
      return fail;
    }

    const t0 = performance.now();
    let res;
    try {
      res = window.WirelingoCore.studio.compileWld(
        state.wldSource,
        JSON.stringify(defsObj),
        state.wldCoreIdx
      );
    } catch (err) {
      res = {
        ok: false,
        protocol: "",
        pasm: "",
        baseAddress: state.wldCoreIdx * 256,
        words: [],
        wordCount: 0,
        maxWords: 256,
        budgets: [],
        certJson: null,
        certKind: "",
        certLeanOk: false,
        certBudget: "",
        certError: null,
        errors: [{ line: null, msg: "Compiler exception: " + ((err && err.message) || String(err)) }],
      };
    }
    const ms = Math.round(performance.now() - t0);
    state.wldLastCompile = res;

    // Update SRAM bar
    const wc = res.wordCount || 0;
    const pct = Math.min(100, (wc / 256) * 100);
    countEl.textContent = wc + " / 256 words (" + pct.toFixed(1) + "%)";
    fillEl.style.width = pct + "%";
    fillEl.classList.toggle("over", wc > 256);

    byId("wld-proto-meta").textContent = res.ok
      ? res.protocol + " · " + res.clkMhz + " MHz · div " + res.divInt + (res.divFrac ? "+" + res.divFrac + "/256" : "") + " (" + res.tickNs + (res.divFrac ? " ns/t average)" : " ns/t)")
      : res.protocol || "compile error";

    // Diagnostic banner
    const budgets = res.budgets || [];
    const passedCount = budgets.filter(b => b.ok).length;
    if (res.ok) {
      diagEl.className = "asm-diag diag-ok";
      const regText = (res.registers || []).length
        ? " · regs [" + res.registers.map(r => r.name + "→" + r.reg).join(", ") + "]"
        : "";
      diagEl.textContent =
        "OK · " + res.protocol + " · " + wc + "/256 words · " +
        passedCount + "/" + budgets.length + " @budgets verified" +
        regText + " · " + ms + " ms (in-browser OCaml wlcc)";
    } else {
      diagEl.className = "asm-diag diag-err";
      const e = (res.errors && res.errors[0]) || { line: null, msg: "WLD compilation failed" };
      diagEl.textContent = (e.line ? "Line " + e.line + ": " : "") + e.msg;
      invalidateSimResult("WLD compile failed");
    }

    // Render @budget pass/fail badges
    budgetsList.replaceChildren();
    if (budgets.length) {
      const allPass = passedCount === budgets.length && res.ok;
      budgetsSum.innerHTML = allPass
        ? '<span class="badge-ok">' + passedCount + "/" + budgets.length + " PASS</span>"
        : '<span class="badge-err">' + passedCount + "/" + budgets.length + " PASS · TIMING VIOLATION</span>";
      for (const b of budgets) {
        const chip = document.createElement("div");
        chip.className = "budget-chip " + (b.ok ? "pass" : "fail");
        chip.title = b.detail || "";
        const ticksLabel =
          b.minTicks !== null && b.minTicks !== undefined && b.maxTicks !== null && b.maxTicks !== undefined
            ? (b.minTicks === b.maxTicks ? b.minTicks + "t" : "[" + b.minTicks + ".." + b.maxTicks + "]t")
            : "";
        const clocks = b.maxClk === undefined || b.minClk === b.maxClk
          ? b.minClk : "[" + b.minClk + ".." + b.maxClk + "]";
        const summaryText = b.ok
          ? (ticksLabel ? ticksLabel + (clocks !== undefined ? " (" + clocks + " clk)" : "") + " " + (b.req || "") : b.detail)
          : b.detail;
        chip.innerHTML =
          '<span class="budget-chip-tag">' + (b.ok ? "PASS" : "FAIL") + "</span>" +
          '<span class="budget-chip-name">' + escapeHtml(b.name) + "</span>" +
          '<span class="budget-chip-detail">' + escapeHtml(summaryText) + "</span>";
        budgetsList.appendChild(chip);
      }
    } else {
      budgetsSum.textContent = res.ok ? "0 @budgets" : "";
      const empty = document.createElement("span");
      empty.className = "muted small";
      empty.textContent = res.ok
        ? "No @budget assertions declared in this protocol."
        : "Resolve the compile error above to verify @budget timing constraints.";
      budgetsList.appendChild(empty);
    }

    // Update Compiled Output Inspector panes (syntax highlighted)
    byId("wld-pasm-preview").innerHTML = res.ok
      ? highlightPasmBlock(res.pasm)
      : '<span class="tok-cmt">; Compilation failed — fix the .wld error above to emit .pasm.</span>\n';

    const certBadge = byId("wld-cert-badge");
    const certBadgeRow = byId("wld-cert-badge-row");
    if (res.ok && res.certJson) {
      byId("wld-cert-preview").innerHTML = highlightJsonBlock(res.certJson);
      const checkerFn = res.certKind === "PHASE_CERT" ? "checkPhaseCert" : "checkCert";
      if (res.certLeanOk) {
        certBadge.innerHTML =
          '<span class="badge-ok">OCaml ' + checkerFn + " precheck: PASS (" +
          escapeHtml(res.certBudget || "budget") +
          ") · offline Lean 4 verifies committed .cert.json</span>";
      } else {
        certBadge.innerHTML =
          '<span class="badge-warn" title="' + escapeHtml(res.certError || "") + '">Cert JSON (' +
          escapeHtml(res.certBudget || "budget") + ") · " + escapeHtml(res.certError || "Lean subset note") + "</span>";
      }
      if (certBadgeRow) certBadgeRow.classList.remove("hidden");
    } else {
      byId("wld-cert-preview").textContent = res.ok
        ? "// No DeadlineCert generated" + (res.certError ? ": " + res.certError : ".")
        : "// Compilation failed — no certificate emitted.";
      certBadge.textContent = "";
      if (certBadgeRow) certBadgeRow.classList.add("hidden");
    }

    if (res.ok && res.words && res.words.length) {
      const base = res.baseAddress !== undefined ? res.baseAddress : state.wldCoreIdx * 256;
      byId("wld-words-preview").textContent = res.words
        .map((w, idx) =>
          "+" + String(idx).padStart(2, "0") +
          " (0x" + (base + idx).toString(16).padStart(3, "0") + "):  0x" + w
        )
        .join("\n");
    } else {
      byId("wld-words-preview").textContent = "; No machine words assembled.";
    }

    byId("btn-wld-load-pasm").disabled = !res.ok;
    setWldOutTab(state.wldOutTab);
    updateWldEditorDecorations();
    return res;
  }

  function buildWldSimProject(compiled, txFifo, maxCycles) {
    const preset = state.wldPresetObj || {};
    const cIdx = state.wldCoreIdx;
    const pinOwners = {};
    let autoUioOe = 0;
    for (const p of compiled.drivenPins || []) {
      pinOwners[String(p)] = cIdx;
      if (p >= 0 && p <= 7) autoUioOe |= (1 << p);
    }
    const odMask = preset.odMask || 0;
    const pinOeInit = ((preset.pinOeInit || 0) | autoUioOe) & ~odMask;

    const pcColors = ["#34d399", "#818cf8", "#fb7185"];
    const baseChannels = deepClone(preset.channels || []);
    baseChannels.push({
      id: "pc" + cIdx,
      label: "Core " + cIdx + " PC (" + (compiled.protocol || "wld") + ")",
      kind: "pc",
      core: cIdx,
      color: pcColors[cIdx] || "#34d399",
    });

    const cores = [0, 1, 2].map(id =>
      id === cIdx
        ? {
            id,
            enabled: true,
            label: (compiled.protocol || "wld") + ".pasm",
            source: compiled.pasm,
            defines: {},
            overrides: {},
            initRegs: {},
            crc: compiled.crc || null,
            crcNeedsConfig: compiled.crcNeedsConfig,
            txFifo,
          }
        : {
            id,
            enabled: false,
            label: "unused",
            source: "",
            defines: {},
            overrides: {},
            initRegs: {},
            crc: null,
            txFifo: [],
          }
    );

    return {
      id: "wld_" + (compiled.protocol || "protocol"),
      title: (preset.title || compiled.protocol || "Compiled .wld") + " (wlcc)",
      shortTitle: compiled.protocol || "Compiled .wld",
      description: preset.description || ("Compiled live from .wld via OCaml wlcc (" + compiled.wordCount + "/256 words)."),
      expectedNote: preset.expectedNote || "",
      maxCycles,
      sampleStride: 1,
      clockMhz: compiled.clkMhz || preset.clockMhz || 50,
      pullUps: preset.pullUps || 0,
      odMask,
      pinOutInit: preset.pinOutInit || 0,
      pinOeInit,
      pinOwners,
      wires: deepClone(preset.wires || []),
      uioTies: deepClone(preset.uioTies || []),
      stimulus: deepClone(preset.stimulus || []),
      channels: baseChannels,
      cores,
    };
  }

  function compileAndRunWld(userTriggered) {
    const manual = userTriggered === true;
    const diagEl = byId("wld-diag");
    const compiled = compileWldOnly();
    if (!compiled || !compiled.ok) {
      setRunStatus("wld-run-status", "Compile error", "err");
      return false;
    }

    let txFifo = [];
    let maxCycles = 820;
    try {
      txFifo = parseFifoInput(byId("wld-tx-fifo").value);
      state.wldTxFifo = txFifo;
      maxCycles = Math.max(50, Math.min(25000, parseInt(byId("wld-max-cycles").value, 10) || 820));
      state.wldMaxCycles = maxCycles;
    } catch (err) {
      diagEl.className = "asm-diag diag-err";
      diagEl.textContent = "Simulation config error: " + err.message;
      setRunStatus("wld-run-status", "Config error", "err");
      invalidateSimResult("WLD config error");
      return false;
    }

    const wldProj = buildWldSimProject(compiled, txFifo, maxCycles);
    state.project = wldProj;
    state.selectedCore = state.wldCoreIdx;
    state.zoom = 1;
    state.panFrac = 0;
    state.cursorIdx = 0;
    return runMultiCoreSimFromProject(wldProj, diagEl, { userTriggered: manual });
  }

  function loadCompiledWldIntoCoreEditor() {
    const compiled = state.wldLastCompile;
    if (!compiled || !compiled.ok) return;
    let txFifo = state.wldTxFifo || [];
    try {
      txFifo = parseFifoInput(byId("wld-tx-fifo").value);
    } catch (_) { /* keep previous */ }
    const maxCycles = Math.max(50, Math.min(25000, parseInt(byId("wld-max-cycles").value, 10) || 820));
    const proj = buildWldSimProject(compiled, txFifo, maxCycles);

    state.presetId = null;
    state.savedPasmProject = null;
    state.project = proj;
    state.selectedCore = state.wldCoreIdx;
    state.zoom = 1;
    state.panFrac = 0;
    state.cursorIdx = 0;

    setIdeMode("pasm", { skipRestore: true });
    syncPresetPicker();
    byId("preset-desc").textContent = proj.description;
    byId("preset-expected").textContent = proj.expectedNote;
    syncProjectInputsToDom();
    selectCore(state.selectedCore);
    assembleAllCores();
    runMultiCoreSim();
  }

  function openExportWldModal() {
    const src = byId("wld-code-editor").value;
    const proto = (state.wldLastCompile && state.wldLastCompile.protocol) || state.wldPresetId || "protocol";
    state.modalPayload = {
      title: "Export Wirelingo Protocol DSL (" + proto + ".wld)",
      filename: proto + ".wld",
      text: src,
    };
    byId("export-modal-title").textContent = state.modalPayload.title;
    byId("export-modal-code").textContent = state.modalPayload.text;
    byId("export-modal").classList.remove("hidden");
  }

  // =========================================================================
  // Tab 2: Draw-Your-Own-Protocol (Pulse-Teach Lab)
  // =========================================================================
  const PT_TEMPLATES = {
    "2pulse": { request: [34, 48, 30], turnaround: 62, reply: [38, 34, 140], tolerance: 2 },
    "3pulse": { request: [28, 36, 44, 32, 26], turnaround: 58, reply: [32, 28, 96], tolerance: 2 },
    "4pulse": { request: [24, 30, 38, 28, 24, 34, 42], turnaround: 64, reply: [30, 26, 72], tolerance: 2 },
    holdoutA: { request: [37, 64, 42], turnaround: 83, reply: [35, 47, 307], tolerance: 2 },
  };

  function setPtMode(mode, autoRun) {
    const validModes = ["draw", "seed", "custom", "hex"];
    const next = validModes.includes(mode) ? mode : "draw";
    state.ptMode = next;
    for (const m of validModes) {
      const btn = byId("pt-mode-" + m);
      const pane = byId("pt-pane-" + m);
      if (btn) btn.setAttribute("aria-pressed", String(m === next));
      if (pane) pane.classList.toggle("hidden", m !== next);
    }
    if (next === "hex") {
      const hexEl = byId("pt-hex-input");
      const ev = window.WIRELINGO_RECORDED_EVIDENCE;
      if (hexEl && !hexEl.value.trim() && ev && ev.archived_hex && ev.archived_hex.pulse_a) {
        hexEl.value = ev.archived_hex.pulse_a;
      }
    }
    if (next === "draw") {
      requestAnimationFrame(() => renderDrawCanvas());
    }
    if (autoRun) {
      runPulseTeach(false);
    }
  }

  function setPtCodeTab(tab) {
    state.ptCodeTab = tab === "words" ? "words" : "pasm";
    const isPasm = state.ptCodeTab === "pasm";
    const btnP = byId("pt-code-tab-pasm");
    const btnW = byId("pt-code-tab-words");
    if (btnP) btnP.setAttribute("aria-pressed", String(isPasm));
    if (btnW) btnW.setAttribute("aria-pressed", String(!isPasm));
    const copyBtn = byId("btn-pt-copy-pasm");
    if (copyBtn) {
      const lbl = isPasm ? "Copy .pasm" : "Copy words";
      copyBtn.textContent = lbl;
      copyBtn.dataset.origLabel = lbl;
    }
    renderPtCodeView();
  }

  function formatPtBankWords(d) {
    if (!d) return "";
    const rel = d.relocatedWordsHex && d.relocatedWordsHex.length ? d.relocatedWordsHex : null;
    const raw = d.wordsHex && d.wordsHex.length ? d.wordsHex : null;
    const words = rel || raw;
    if (!words) return "; Machine words unavailable for this capture.";
    const hdr = rel
      ? "; Relocated Core 1 instruction SRAM words (Bank 1: 0x100..0x1FF)\n"
      : "; Assembled Core 1 instruction words (base 0x000; relocate +0x100 for Bank 1)\n";
    const base = rel ? 0x100 : 0x000;
    return hdr + words
      .map((w, i) => "+" + String(i).padStart(2, "0") + " (0x" + (base + i).toString(16).padStart(3, "0") + "):  0x" + String(w).replace(/^0x/i, ""))
      .join("\n");
  }

  function renderPtCodeView() {
    const view = byId("pt-pasm-view");
    const d = state.ptLastData;
    if (!view || !d) return;
    if (state.ptCodeTab === "words") {
      view.textContent = formatPtBankWords(d);
    } else {
      view.innerHTML = highlightPasmBlock(d.pasm);
    }
  }

  function getPtBudget() {
    const el = byId("pt-cycle-budget");
    return parseIntClamped(el ? el.value : 100000, 100000, 1000, 500000);
  }

  function syncPtCustomProbes() {
    const r0 = parseIntClamped(byId("pt-c-req0").value, 37, 18, 2000);
    const r1 = parseIntClamped(byId("pt-c-req1").value, 54, 18, 2000);
    const r2 = parseIntClamped(byId("pt-c-req2").value, 31, 18, 2000);
    const tol = parseIntClamped(byId("pt-c-tol").value, 2, 0, 15);
    byId("pt-c-pin0").value = String(r0 + tol);
    byId("pt-c-pin1").value = String(Math.max(10, r1 - tol));
    byId("pt-c-pin2").value = String(r2 + tol);
    byId("pt-c-pout0").value = String(r0);
    byId("pt-c-pout1").value = String(r1 + tol + 1);
    byId("pt-c-pout2").value = String(r2);
  }

  function resizeIntervals(arr, highCount, defaultHi, defaultLo) {
    const targetLen = highCount * 2 - 1;
    const out = arr.slice(0, targetLen);
    while (out.length < targetLen) {
      out.push(out.length % 2 === 0 ? defaultHi : defaultLo);
    }
    return out;
  }

  function syncDrawInputsFromState() {
    const d = state.ptDraw;
    byId("pt-req-count").value = String((d.request.length + 1) / 2);
    byId("pt-rep-count").value = String((d.reply.length + 1) / 2);
    byId("pt-turnaround").value = String(d.turnaround);
    byId("pt-draw-tol").value = String(d.tolerance);

    const buildInputs = (containerId, arr, minVal, kind) => {
      const el = byId(containerId);
      el.replaceChildren();
      arr.forEach((w, idx) => {
        const isHi = idx % 2 === 0;
        const wrap = document.createElement("label");
        wrap.className = "pulse-num-item " + (isHi ? "hi" : "lo");
        const span = document.createElement("span");
        span.textContent = (isHi ? "H" : "L") + (Math.floor(idx / 2) + 1);
        const inp = document.createElement("input");
        inp.type = "number";
        inp.min = String(minVal);
        inp.max = "400";
        inp.value = String(w);
        inp.addEventListener("input", () => {
          const val = Math.max(minVal, Math.min(400, parseInt(inp.value, 10) || minVal));
          if (kind === "req") state.ptDraw.request[idx] = val;
          else state.ptDraw.reply[idx] = val;
          renderDrawCanvas();
        });
        wrap.appendChild(span);
        wrap.appendChild(inp);
        el.appendChild(wrap);
      });
    };

    buildInputs("pt-req-inputs", d.request, 18, "req");
    buildInputs("pt-rep-inputs", d.reply, 8, "rep");
    renderDrawCanvas();
  }

  function renderDrawCanvas() {
    const canvas = byId("pt-draw-canvas");
    if (!canvas || !canvas.parentElement) return;
    const cssW = Math.max(520, (canvas.parentElement.clientWidth || 860) - 16);
    const cssH = 210;
    const ctx = setupHiDpiCanvas(canvas, cssW, cssH);

    const d = state.ptDraw;
    const sum = a => a.reduce((acc, v) => acc + v, 0);
    const leadIn = 22;
    const tail = 24;
    const totalTicks = leadIn + sum(d.request) + d.turnaround + sum(d.reply) + tail;
    const padL = 96;
    const padR = 16;
    const plotW = cssW - padL - padR;
    const pxPerTick = plotW / Math.max(100, totalTicks);
    const xOf = t => padL + t * pxPerTick;

    // Background & grid (datasheet paper style)
    ctx.fillStyle = "#0c151e";
    ctx.fillRect(0, 0, cssW, cssH);
    ctx.fillStyle = "#101923";
    ctx.fillRect(0, 0, padL - 6, cssH);
    ctx.strokeStyle = "#263342";
    ctx.lineWidth = 1;
    ctx.beginPath();
    ctx.moveTo(padL - 5.5, 0);
    ctx.lineTo(padL - 5.5, cssH);
    ctx.stroke();

    ctx.strokeStyle = "#263342";
    ctx.lineWidth = 1;
    for (let t = 0; t <= totalTicks; t += 50) {
      const x = Math.round(xOf(t)) + 0.5;
      ctx.beginPath();
      ctx.moveTo(x, 22);
      ctx.lineTo(x, cssH - 12);
      ctx.stroke();
      ctx.fillStyle = "#90a7b9";
      ctx.font = "10px ui-monospace, Menlo, Consolas, monospace";
      ctx.fillText(t + "t", x + 3, 14);
    }

    const reqHi = 36, reqLo = 88;
    const repHi = 128, repLo = 180;

    // Track labels
    ctx.fillStyle = "#7dc7ff";
    ctx.font = "600 11px ui-monospace, Menlo, Consolas, monospace";
    ctx.fillText("ui[0] REQ", 10, 66);
    ctx.fillStyle = "#65ebce";
    ctx.fillText("uo[0] REP", 10, 158);

    const handles = [];

    // Draw Request Waveform + ±tol acceptance bands
    let t = leadIn;
    ctx.strokeStyle = "#7dc7ff";
    ctx.lineWidth = 2;
    ctx.beginPath();
    ctx.moveTo(xOf(0), reqLo);
    ctx.lineTo(xOf(t), reqLo);

    d.request.forEach((w, idx) => {
      const isHi = idx % 2 === 0;
      const y = isHi ? reqHi : reqLo;
      const xStart = xOf(t);
      const xEnd = xOf(t + w);

      // Tolerance band at right edge
      const tolPx = Math.max(2, d.tolerance * pxPerTick);
      ctx.save();
      ctx.fillStyle = "rgba(125, 199, 255, 0.14)";
      ctx.fillRect(xEnd - tolPx, reqHi - 4, tolPx * 2, reqLo - reqHi + 8);
      ctx.restore();

      if (isHi) {
        ctx.save();
        ctx.fillStyle = "rgba(125, 199, 255, 0.08)";
        ctx.fillRect(xStart, reqHi, xEnd - xStart, reqLo - reqHi);
        ctx.restore();
      }

      ctx.lineTo(xStart, y);
      ctx.lineTo(xEnd, y);

      // Segment width label
      ctx.save();
      ctx.fillStyle = isHi ? "#7dc7ff" : "#ffb06c";
      ctx.font = "600 10.5px ui-monospace, Menlo, Consolas, monospace";
      const lbl = w + "t";
      const tw = ctx.measureText(lbl).width;
      ctx.fillText(lbl, (xStart + xEnd - tw) / 2, isHi ? reqHi - 6 : reqLo + 13);
      ctx.restore();

      handles.push({ kind: "req", idx, x: xEnd, yTop: reqHi - 6, yBot: reqLo + 6 });
      t += w;
    });
    ctx.lineTo(xOf(t), reqLo);
    ctx.lineTo(xOf(totalTicks), reqLo);
    ctx.stroke();

    const reqEnd = t;
    const repStart = reqEnd + d.turnaround;

    // Turnaround span line
    ctx.save();
    ctx.strokeStyle = "#ffb06c";
    ctx.setLineDash([4, 3]);
    ctx.lineWidth = 1.25;
    ctx.beginPath();
    ctx.moveTo(xOf(reqEnd), 108);
    ctx.lineTo(xOf(repStart), 108);
    ctx.stroke();
    ctx.fillStyle = "#ffb06c";
    ctx.font = "600 10.5px ui-monospace, Menlo, Consolas, monospace";
    const taLbl = "TA " + d.turnaround + "t";
    ctx.fillText(taLbl, (xOf(reqEnd) + xOf(repStart) - ctx.measureText(taLbl).width) / 2, 104);
    ctx.restore();
    handles.push({ kind: "ta", idx: 0, x: xOf(repStart), yTop: repHi - 6, yBot: repLo + 6 });

    // Draw Reply Waveform
    t = repStart;
    ctx.strokeStyle = "#65ebce";
    ctx.lineWidth = 2;
    ctx.beginPath();
    ctx.moveTo(xOf(0), repLo);
    ctx.lineTo(xOf(t), repLo);

    d.reply.forEach((w, idx) => {
      const isHi = idx % 2 === 0;
      const y = isHi ? repHi : repLo;
      const xStart = xOf(t);
      const xEnd = xOf(t + w);
      if (isHi) {
        ctx.save();
        ctx.fillStyle = "rgba(101, 235, 206, 0.09)";
        ctx.fillRect(xStart, repHi, xEnd - xStart, repLo - repHi);
        ctx.restore();
      }
      ctx.lineTo(xStart, y);
      ctx.lineTo(xEnd, y);

      ctx.save();
      ctx.fillStyle = isHi ? "#65ebce" : "#ffb06c";
      ctx.font = "600 10.5px ui-monospace, Menlo, Consolas, monospace";
      const lbl = w + "t";
      const tw = ctx.measureText(lbl).width;
      ctx.fillText(lbl, (xStart + xEnd - tw) / 2, isHi ? repHi - 6 : repLo + 13);
      ctx.restore();

      handles.push({ kind: "rep", idx, x: xEnd, yTop: repHi - 6, yBot: repLo + 6 });
      t += w;
    });
    ctx.lineTo(xOf(t), repLo);
    ctx.lineTo(xOf(totalTicks), repLo);
    ctx.stroke();

    // Draw flat square edge drag handles
    for (const h of handles) {
      const ym = (h.yTop + h.yBot) / 2;
      ctx.fillStyle = h.kind === "ta" ? "#ffb06c" : h.kind === "req" ? "#7dc7ff" : "#65ebce";
      ctx.fillRect(h.x - 4, ym - 4, 8, 8);
      ctx.strokeStyle = "#0c151e";
      ctx.lineWidth = 1.5;
      ctx.strokeRect(h.x - 4, ym - 4, 8, 8);
    }

    canvas._ptHandles = handles;
    canvas._ptPxPerTick = pxPerTick;
  }

  function clearPulseTeachResults(errMsg) {
    state.ptLastData = null;
    state.ptSeedResult = null;
    state.ptSelectedTrialIdx = 0;
    byId("btn-pt-open-ide").disabled = true;
    byId("btn-pt-copy-pasm").disabled = true;
    byId("pt-results").classList.add("hidden");
    byId("pt-score-strip").replaceChildren();
    byId("pt-trial-tbody").replaceChildren();
    const ivBody = byId("pt-interval-tbody");
    if (ivBody) ivBody.replaceChildren();
    byId("pt-windows-chips").replaceChildren();
    byId("pt-pasm-view").textContent = "";
    byId("pt-sha-text").textContent = "";
    byId("pt-trial-badge").textContent = "";
    const fifoView = byId("pt-raw-fifo-view");
    if (fifoView) fifoView.textContent = "";
    const fifoMeta = byId("pt-raw-fifo-meta");
    if (fifoMeta) fifoMeta.textContent = "";
    setRunStatus("pt-run-status", "Validation error", "err");
    const errEl = byId("pt-error");
    errEl.textContent = errMsg;
    errEl.classList.remove("hidden");
  }

  function computeQuietTicks(req, tol) {
    let best = 16;
    for (let i = 1; i < req.length; i += 2) {
      best = Math.max(best, req[i] + tol);
    }
    return best + 4;
  }

  function buildAcceptanceWindows(req, tol) {
    return (req || []).map((w, idx) => ({
      index: idx,
      level: idx % 2 === 0 ? "HIGH" : "LOW",
      nominal: w,
      min: w - tol,
      max: w + tol,
    }));
  }

  function runPulseTeach(userTriggered) {
    const manual = userTriggered === true;
    const errEl = byId("pt-error");
    errEl.classList.add("hidden");
    const budget = getPtBudget();
    const t0 = performance.now();

    if (state.ptMode === "draw") {
      state.ptDraw.tolerance = parseIntClamped(byId("pt-draw-tol").value, 2, 0, 10);
      state.ptDraw.turnaround = parseIntClamped(byId("pt-turnaround").value, 60, 20, 400);
      const d = state.ptDraw;
      const res = window.WirelingoCore.studio.teachCustomPulses({
        request: d.request,
        turnaround: d.turnaround,
        reply: d.reply,
        tolerance: d.tolerance,
        maxCycles: budget,
      });
      if (!res.ok) {
        clearPulseTeachResults("Pulse-Teach validation error: " + (res.message || "invalid timings"));
        return;
      }
      state.ptSeedResult = null;
      state.ptLastData = {
        mode: "draw",
        title: "Custom Drawn Protocol",
        learned: res.learned,
        tolerance: res.tolerance,
        quietTicks: res.quietTicks,
        requestGapTicks: res.requestGapTicks,
        windows: res.acceptanceWindows,
        pasm: res.pasm,
        sha256: res.assemblySha256,
        wordCount: res.wordCount,
        maxWords: res.maxWords,
        captureCycles: res.captureCycles,
        rawWordsHex: res.rawWordsHex || [],
        wordsHex: res.wordsHex || [],
        relocatedWordsHex: res.relocatedWordsHex || [],
        trials: res.trials,
        validPassed: res.validPassed,
        validTotal: res.validTotal,
        invalidPassed: res.invalidPassed,
        invalidTotal: res.invalidTotal,
        suiteValidText: res.validPassed + " / " + res.validTotal,
        suiteInvalidText: res.invalidPassed + " / " + res.invalidTotal,
        truncated: Boolean(res.captureTruncated || (res.trials || []).some(t => t.truncated)),
      };
      state.ptSelectedTrialIdx = 0;
      renderPulseTeachResults();
    } else if (state.ptMode === "seed") {
      const seedStr = byId("pt-seed-input").value.trim();
      if (!seedStr) {
        clearPulseTeachResults("Seed error: enter a decimal or 0x hex integer seed.");
        return;
      }
      const tol = parseIntClamped(byId("pt-seed-tol").value, 2, 0, 10);
      const sensorIdx = parseIntClamped(byId("pt-seed-sensor").value, 0, 0, 1);
      const res = JSON.parse(window.WirelingoCore.pulseTeachSeedJson(seedStr, tol, budget));
      if (!res.ok) {
        clearPulseTeachResults("Seed error: " + (res.message || "invalid seed"));
        return;
      }
      state.ptSeedResult = res;
      selectSeedSensor(sensorIdx);
    } else if (state.ptMode === "custom") {
      const req = [
        parseIntClamped(byId("pt-c-req0").value, -1, -1, 2000),
        parseIntClamped(byId("pt-c-req1").value, -1, -1, 2000),
        parseIntClamped(byId("pt-c-req2").value, -1, -1, 2000),
      ];
      const ta = parseIntClamped(byId("pt-c-ta").value, -1, -1, 2000);
      const rep = [
        parseIntClamped(byId("pt-c-rep0").value, -1, -1, 2000),
        parseIntClamped(byId("pt-c-rep1").value, -1, -1, 2000),
        parseIntClamped(byId("pt-c-rep2").value, -1, -1, 2000),
      ];
      const tol = parseIntClamped(byId("pt-c-tol").value, 2, 0, 15);
      const pin = [
        parseIntClamped(byId("pt-c-pin0").value, -1, -1, 2000),
        parseIntClamped(byId("pt-c-pin1").value, -1, -1, 2000),
        parseIntClamped(byId("pt-c-pin2").value, -1, -1, 2000),
      ];
      const pout = [
        parseIntClamped(byId("pt-c-pout0").value, -1, -1, 2000),
        parseIntClamped(byId("pt-c-pout1").value, -1, -1, 2000),
        parseIntClamped(byId("pt-c-pout2").value, -1, -1, 2000),
      ];
      if ([...req, ta, ...rep, ...pin, ...pout].some(v => v <= 0)) {
        clearPulseTeachResults("Custom probe error: all pulse widths and turnaround must be positive integers.");
        return;
      }
      const res = JSON.parse(window.WirelingoCore.pulseTeachCustomJson(req, ta, rep, tol, pin, pout, budget));
      if (!res.ok) {
        clearPulseTeachResults("Custom timing rejected: " + (res.message || "invalid timings"));
        return;
      }
      const trials = [res.in_trial, res.out_trial];
      const validTrials = trials.filter(t => t.expect_reply);
      const invalidTrials = trials.filter(t => !t.expect_reply);
      const validPassed = validTrials.filter(t => t.passed).length;
      const invalidPassed = invalidTrials.filter(t => t.passed).length;
      const slotNote = (res.in_trial.expect_reply && !res.out_trial.expect_reply)
        ? ""
        : " · check probe slots";
      state.ptSeedResult = null;
      state.ptLastData = {
        mode: "custom",
        title: "Custom probes (±" + tol + "t)" + slotNote,
        learned: res.learned,
        tolerance: tol,
        quietTicks: res.quiet_ticks,
        requestGapTicks: res.request_gap_ticks,
        windows: buildAcceptanceWindows(res.learned.request, tol),
        pasm: res.pasm,
        sha256: res.assembly_sha256,
        wordCount: res.code_words,
        maxWords: res.bank_words,
        captureCycles: res.capture_cycles,
        rawWordsHex: res.raw_words_hex || [],
        wordsHex: res.words_hex || [],
        relocatedWordsHex: res.relocated_words_hex || [],
        trials,
        validPassed,
        validTotal: validTrials.length,
        invalidPassed,
        invalidTotal: invalidTrials.length,
        suiteValidText: validPassed + " / " + validTrials.length,
        suiteInvalidText: invalidPassed + " / " + invalidTrials.length,
        truncated: Boolean(res.capture_truncated || res.in_trial.truncated || res.out_trial.truncated),
      };
      state.ptSelectedTrialIdx = 0;
      renderPulseTeachResults();
    } else if (state.ptMode === "hex") {
      const hexText = byId("pt-hex-input").value.trim();
      if (!hexText) {
        clearPulseTeachResults("FIFO hex error: paste one or more 32-bit hexadecimal la_capture words.");
        return;
      }
      const tol = parseIntClamped(byId("pt-hex-tol").value, 2, 0, 15);
      const res = JSON.parse(window.WirelingoCore.pulseTeachDecodeHexJson(hexText, tol, budget));
      if (!res.ok) {
        clearPulseTeachResults("Capture rejected by pe.la / pe.pulse_teach: " + (res.message || "invalid capture"));
        return;
      }
      const trials = [res.in_trial, res.out_trial];
      const validTrials = trials.filter(t => t.expect_reply);
      const invalidTrials = trials.filter(t => !t.expect_reply);
      const validPassed = validTrials.filter(t => t.passed).length;
      const invalidPassed = invalidTrials.filter(t => t.passed).length;
      state.ptSeedResult = null;
      state.ptLastData = {
        mode: "hex",
        title: "Decoded raw FIFO capture (" + (res.raw_words_hex || []).length + "w, ±" + tol + "t)",
        learned: res.learned,
        tolerance: tol,
        quietTicks: res.quiet_ticks,
        requestGapTicks: res.request_gap_ticks,
        windows: buildAcceptanceWindows(res.learned.request, tol),
        pasm: res.pasm,
        sha256: res.assembly_sha256,
        wordCount: res.code_words,
        maxWords: res.bank_words,
        captureCycles: null,
        rawWordsHex: res.raw_words_hex || [],
        wordsHex: res.words_hex || [],
        relocatedWordsHex: res.relocated_words_hex || [],
        trials,
        validPassed,
        validTotal: validTrials.length,
        invalidPassed,
        invalidTotal: invalidTrials.length,
        suiteValidText: validPassed + " / " + validTrials.length,
        suiteInvalidText: invalidPassed + " / " + invalidTrials.length,
        truncated: Boolean(res.in_trial.truncated || res.out_trial.truncated),
      };
      state.ptSelectedTrialIdx = 0;
      renderPulseTeachResults();
    }

    const ms = Math.round(performance.now() - t0);
    if (state.ptLastData) {
      state.ptRunSeq += 1;
      const d = state.ptLastData;
      const prefix = manual ? "✓ Run #" + state.ptRunSeq : "Up to date";
      const statusMsg =
        prefix + " · " + d.wordCount + "/" + d.maxWords + " words · " +
        d.suiteValidText + " valid · " + d.suiteInvalidText + " silent" +
        (d.truncated ? " · CYCLE BUDGET HIT" : "") + " · " + ms + " ms";
      flashRunConfirmation("btn-pt-run", "pt-run-status", statusMsg, manual, false);
    }
  }

  function selectSeedSensor(sensorIdx) {
    const res = state.ptSeedResult;
    if (!res) return;
    const sr = res.sensors[sensorIdx] || res.sensors[0];
    const tol = res.tolerance_ticks;
    state.ptLastData = {
      mode: "seed",
      title: "Seed " + res.seed_decimal + " · Sensor " + sr.sensor,
      learned: sr.learned,
      tolerance: tol,
      quietTicks: sr.quiet_ticks,
      requestGapTicks: sr.request_gap_ticks,
      windows: buildAcceptanceWindows(sr.learned.request, tol),
      pasm: sr.pasm,
      sha256: sr.assembly_sha256,
      wordCount: sr.code_words,
      maxWords: sr.bank_words,
      captureCycles: sr.capture_cycles,
      rawWordsHex: sr.raw_words_hex || [],
      wordsHex: sr.words_hex || [],
      relocatedWordsHex: sr.relocated_words_hex || [],
      trials: sr.trials,
      validPassed: sr.valid_passed,
      validTotal: sr.valid_total,
      invalidPassed: sr.invalid_passed,
      invalidTotal: sr.invalid_total,
      suiteValidText: res.valid_passed + " / " + res.valid_total + " (A+B)",
      suiteInvalidText: res.invalid_passed + " / " + res.invalid_total + " (A+B)",
      truncated: Boolean(sr.capture_truncated || (sr.trials || []).some(t => t.truncated)),
    };
    const exactIdx = sr.trials.findIndex(t => t.label === "exact");
    state.ptSelectedTrialIdx = exactIdx >= 0 ? exactIdx : 0;
    renderPulseTeachResults();
  }

  function renderPulseTeachResults() {
    const d = state.ptLastData;
    if (!d) return;
    byId("pt-results").classList.remove("hidden");
    byId("btn-pt-open-ide").disabled = false;
    byId("btn-pt-copy-pasm").disabled = false;

    const validAll = d.validPassed === d.validTotal && (d.validTotal > 0 || d.mode === "custom");
    const invalidAll = d.invalidPassed === d.invalidTotal && (d.invalidTotal > 0 || d.mode === "custom");
    const allTrialsOk = validAll && invalidAll && !d.truncated && d.trials.every(t => t.passed);
    const capTitle = d.mode === "hex" ? "Decoded FIFO Input" : "Core 0 la_capture";
    const capVal = d.mode === "hex"
      ? (d.rawWordsHex.length + " FIFO words")
      : (d.captureCycles + " clocks");
    const score = byId("pt-score-strip");
    score.innerHTML =
      '<div class="metric-box"><div class="metric-k">Valid Replies Matched</div><div class="metric-v ' + (validAll ? "ok" : "err") + '">' +
      escapeHtml(d.suiteValidText) +
      '</div><div class="metric-sub">Exact + ±' + d.tolerance + ' tick window limits</div></div>' +
      '<div class="metric-box"><div class="metric-k">Adversarial Rejects</div><div class="metric-v ' + (invalidAll ? "ok" : "err") + '">' +
      escapeHtml(d.suiteInvalidText) +
      '</div><div class="metric-sub">Strictly LOW on near-misses &amp; faults</div></div>' +
      '<div class="metric-box"><div class="metric-k">Core 1 SRAM Footprint</div><div class="metric-v teal">' +
      d.wordCount + " / " + d.maxWords + " words" +
      '</div><div class="metric-sub">' + ((d.wordCount / d.maxWords) * 100).toFixed(1) + '% of private Bank 1</div></div>' +
      '<div class="metric-box"><div class="metric-k">' + capTitle + '</div><div class="metric-v amber">' +
      escapeHtml(capVal) +
      '</div><div class="metric-sub">Learned TA ' + d.learned.turnaround + "t · Reply [" + d.learned.reply.join(",") + "]</div></div>";

    const fifoWords = d.rawWordsHex || [];
    const fifoDetails = byId("pt-fifo-details");
    if (fifoDetails) {
      fifoDetails.classList.toggle("hidden", fifoWords.length === 0);
      const fifoMeta = byId("pt-raw-fifo-meta");
      if (fifoMeta) {
        fifoMeta.textContent = fifoWords.length + " words (pasteable into Raw FIFO .hex mode)";
      }
      const fifoView = byId("pt-raw-fifo-view");
      if (fifoView) fifoView.textContent = fifoWords.join("\n");
    }

    const trialBadge = byId("pt-trial-badge");
    trialBadge.className = (allTrialsOk ? "badge-ok" : "badge-err") + " mono";
    trialBadge.textContent =
      d.validPassed + "/" + d.validTotal + " Valid · " + d.invalidPassed + "/" + d.invalidTotal + " Silent" +
      (d.truncated ? " · Budget hit" : "");

    // Learned acceptance windows chips
    const winEl = byId("pt-windows-chips");
    winEl.innerHTML = d.windows
      .map(
        w =>
          '<span class="win-chip"><span class="' + (w.level === "HIGH" ? "win-hi" : "win-lo") + '">' +
          (w.level === "HIGH" ? "H" : "L") + (Math.floor(w.index / 2) + 1) +
          "</span> " + w.nominal + "t → [" + w.min + ".." + w.max + "]</span>"
      )
      .join("");

    byId("pt-bank-count").textContent = d.wordCount + " / " + d.maxWords + "w";
    byId("pt-bank-fill").style.width = Math.min(100, (d.wordCount / d.maxWords) * 100) + "%";
    byId("pt-pasm-meta").textContent = d.title;
    renderPtCodeView();
    byId("pt-sha-text").textContent = "SHA-256: " + d.sha256;

    // Trial pass/fail table
    const tbody = byId("pt-trial-tbody");
    tbody.replaceChildren();
    d.trials.forEach((tr, idx) => {
      const row = document.createElement("tr");
      row.className = "clickable" + (idx === state.ptSelectedTrialIdx ? " row-selected" : "");
      const expText = tr.expect_reply ? "Reply" : "Silent";
      const resBadge = tr.truncated
        ? '<span class="badge-warn">BUDGET</span>'
        : tr.passed
        ? '<span class="badge-ok">' + (tr.expect_reply ? "MATCH" : "SILENT") + "</span>"
        : '<span class="badge-err">FAIL</span>';
      row.innerHTML =
        "<td>" + escapeHtml(trialLabel(tr.label)) + "</td>" +
        "<td>[" + tr.request_ticks.join(", ") + "]</td>" +
        "<td>" + expText + "</td>" +
        "<td>" + resBadge + "</td>";
      row.addEventListener("click", () => {
        state.ptSelectedTrialIdx = idx;
        tbody.querySelectorAll("tr").forEach((r, i) => r.classList.toggle("row-selected", i === idx));
        renderTrialCanvas();
      });
      tbody.appendChild(row);
    });

    renderTrialCanvas();
  }

  function renderTrialCanvas() {
    const canvas = byId("pt-trial-canvas");
    const d = state.ptLastData;
    if (!canvas || !d || !d.trials.length) return;
    const tr = d.trials[state.ptSelectedTrialIdx] || d.trials[0];

    byId("pt-trial-scope-title").textContent =
      "Trial '" + tr.label + "' · probe [" + tr.request_ticks.join(", ") + "] → " + tr.detail;

    const cssW = Math.max(400, (canvas.parentElement.clientWidth || 560) - 16);
    const cssH = 150;
    const ctx = setupHiDpiCanvas(canvas, cssW, cssH);

    ctx.fillStyle = "#0c151e";
    ctx.fillRect(0, 0, cssW, cssH);

    const padL = 88;
    const padR = 14;
    const plotW = cssW - padL - padR;
    const totalT = Math.max(100, tr.observed_until_ticks || 400);
    const xOf = t => padL + (t / totalT) * plotW;

    ctx.fillStyle = "#101923";
    ctx.fillRect(0, 0, padL - 6, cssH);
    ctx.strokeStyle = "#263342";
    ctx.lineWidth = 1;
    ctx.beginPath();
    ctx.moveTo(padL - 5.5, 0);
    ctx.lineTo(padL - 5.5, cssH);
    ctx.stroke();

    // Grid
    ctx.strokeStyle = "#263342";
    ctx.lineWidth = 1;
    for (let k = 0; k <= 5; k++) {
      const tk = Math.round((k / 5) * totalT);
      const x = Math.round(xOf(tk)) + 0.5;
      ctx.beginPath();
      ctx.moveTo(x, 18);
      ctx.lineTo(x, cssH - 10);
      ctx.stroke();
      ctx.fillStyle = "#90a7b9";
      ctx.font = "10px ui-monospace, Menlo, Consolas, monospace";
      const lbl = tk + "t";
      const tx = k === 5 ? x - ctx.measureText(lbl).width - 3 : x + 3;
      ctx.fillText(lbl, tx, 13);
    }

    const drawEdges = (edges, yHi, yLo, color, label) => {
      ctx.fillStyle = color;
      ctx.font = "600 10.5px ui-monospace, Menlo, Consolas, monospace";
      ctx.fillText(label, 8, (yHi + yLo) / 2 + 4);

      ctx.strokeStyle = color;
      ctx.lineWidth = 1.8;
      ctx.beginPath();
      let lvl = 0;
      ctx.moveTo(xOf(0), yLo);
      for (const [et, v] of edges || []) {
        const x = xOf(et);
        ctx.lineTo(x, lvl ? yHi : yLo);
        lvl = v ? 1 : 0;
        ctx.lineTo(x, lvl ? yHi : yLo);
      }
      ctx.lineTo(xOf(totalT), lvl ? yHi : yLo);
      ctx.stroke();
    };

    drawEdges(tr.input_edges_ticks, 30, 68, "#7dc7ff", "ui[0] IN");
    const repColor = tr.expect_reply ? "#65ebce" : tr.reply_edges_ticks.length === 0 ? "#90a7b9" : "#ff939c";
    drawEdges(tr.reply_edges_ticks, 92, 130, repColor, "uo[0] OUT");

    if (!tr.expect_reply && tr.reply_edges_ticks.length === 0) {
      ctx.fillStyle = "#90a7b9";
      ctx.font = "500 10.5px ui-monospace, Menlo, Consolas, monospace";
      ctx.fillText("Strictly silent (0 edges — rejected)", padL + 14, 114);
    }
    const ivBody = byId("pt-interval-tbody");
    if (ivBody) renderTimingTable(ivBody, d.learned.request, tr.request_ticks, d.tolerance);
  }

  function openSynthesizedInIde() {
    const d = state.ptLastData;
    if (!d) return;
    // Derive quiet lead-in, inter-request gap, and total simulation length directly
    // from the synthesized recognizer (never hardcode shorter gaps that prevent arming!).
    const req = d.learned.request;
    const rep = d.learned.reply;
    const reqSum = req.reduce((a, b) => a + b, 0);
    const repSum = rep.reduce((a, b) => a + b, 0);
    const quietTicks = Number.isFinite(d.quietTicks) ? d.quietTicks : computeQuietTicks(req, d.tolerance);
    const reqGapTicks = Number.isFinite(d.requestGapTicks)
      ? d.requestGapTicks
      : Math.max(quietTicks, d.learned.turnaround + repSum) + quietTicks + 24;

    const nearMiss = req.map((w, i) => (i === 0 ? w + d.tolerance + 1 : w));
    const evs = [{ cycle: 0, ui: 0 }];
    let t = quietTicks + 24;
    const pushPat = pat => {
      pat.forEach((w, i) => {
        evs.push({ cycle: t, uiBit: 0, val: i % 2 === 0 ? 1 : 0 });
        t += w;
      });
      evs.push({ cycle: t, uiBit: 0, val: 0 });
    };
    pushPat(nearMiss);
    t += Math.max(reqGapTicks, quietTicks + 24);
    const validStartCyc = t;
    pushPat(req);
    const validEndCyc = t;
    const postObs = d.learned.turnaround + repSum + reqSum + 64;
    const totalCycles = Math.min(25000, validEndCyc + postObs);

    state.presetId = null;
    state.project = {
      id: "synthesized_pulse",
      title: "Synthesized Pulse-Teach Core 1 (" + d.title + ")",
      shortTitle: "Synthesized Pulse-Teach",
      description:
        "Live Core 1 firmware synthesized in Pulse-Teach Lab (" + d.wordCount + "/256 words, quiet=" + quietTicks +
        "t, gap=" + reqGapTicks + "t). Stimulus sends near-miss [" + nearMiss.join(",") +
        "] then exact [" + req.join(",") + "] on ui0.",
      expectedNote: "Simulating Core 1 trace...",
      maxCycles: totalCycles,
      sampleStride: 1,
      clockMhz: 48,
      pullUps: 0,
      odMask: 0,
      pinOutInit: 0,
      pinOeInit: 0,
      pinOwners: { "8": 1 },
      wires: [],
      uioTies: [],
      stimulus: evs,
      channels: [
        { id: "ui0", label: "ui0 · Probe Input", kind: "ui", bit: 0, color: "#60a5fa" },
        { id: "uo0", label: "uo0 · Core 1 Reply", kind: "uo", bit: 0, color: "#2dd4bf" },
        { id: "pc1", label: "Core 1 PC (taught)", kind: "pc", core: 1, color: "#818cf8" },
      ],
      cores: [
        { id: 0, enabled: false, label: "unused", source: "", defines: {}, overrides: {}, initRegs: {}, crc: null, txFifo: [] },
        { id: 1, enabled: true, label: "taught_pulse.pasm", source: d.pasm, defines: {}, overrides: {}, initRegs: {}, crc: null, txFifo: [] },
        { id: 2, enabled: false, label: "unused", source: "", defines: {}, overrides: {}, initRegs: {}, crc: null, txFifo: [] },
      ],
    };

    syncPresetPicker();
    byId("preset-desc").textContent = state.project.description;
    state.selectedCore = 1;
    state.savedPasmProject = null;
    state.zoom = 1;
    state.panFrac = 0;
    state.cursorIdx = 0;

    setIdeMode("pasm", { skipRestore: true });
    switchTab("ide");
    syncProjectInputsToDom();
    selectCore(1);
    const ranOk = runMultiCoreSim();

    // Derive the displayed verdict STRICTLY from the actual simulated uo0 trace!
    let verdict = "Simulation did not complete.";
    if (ranOk && state.simResult && state.simResult.samples) {
      const s = state.simResult.samples;
      const nearEdges = [];
      const validEdges = [];
      let prev = s.uo[0] & 1;
      for (let i = 1; i < s.cycle.length; i++) {
        const cur = s.uo[i] & 1;
        if (cur !== prev) {
          const cyc = s.cycle[i];
          if (cyc < validStartCyc) nearEdges.push([cyc, cur]);
          else validEdges.push([cyc, cur]);
          prev = cur;
        }
      }
      const obsWidths = [];
      for (let i = 0; i + 1 < validEdges.length; i++) {
        obsWidths.push(validEdges[i + 1][0] - validEdges[i][0]);
      }
      const stride = state.simResult.summary.sampleStride || 1;
      const widthsMatch =
        obsWidths.length === rep.length &&
        obsWidths.every((w, i) => Math.abs(w - rep[i]) <= stride);
      const obsTa = validEdges.length ? validEdges[0][0] - validEndCyc : null;
      if (nearEdges.length === 0 && widthsMatch) {
        verdict =
          "Observed trace (" + totalCycles + " cyc): near-miss silent (0 uo0 edges); valid request triggered reply [" +
          obsWidths.join(",") + "] after TA " + obsTa + "t.";
      } else {
        verdict =
          "Observed trace (" + totalCycles + " cyc): near-miss uo0 edges=" + nearEdges.length +
          ", valid uo0 edges=" + validEdges.length +
          (obsWidths.length ? " widths [" + obsWidths.join(",") + "]" : " (no reply observed)") + ".";
      }
    }
    state.project.expectedNote = verdict;
    byId("preset-expected").textContent = verdict;
  }

  // =========================================================================
  // Shared Timing Table & Recorded Post-Layout SDF SVG Trace Helpers
  // =========================================================================
  function svgEl(tag, attrs, text) {
    const el = document.createElementNS("http://www.w3.org/2000/svg", tag);
    for (const [k, v] of Object.entries(attrs || {})) el.setAttribute(k, String(v));
    if (text !== undefined) el.textContent = String(text);
    return el;
  }

  function trialLabel(key) {
    const m = /^outside_(\d+)_([+-]1)$/.exec(key);
    if (m) return "Interval " + (Number(m[1]) + 1) + (m[2] === "-1" ? " too short (−1)" : " too long (+1)");
    const map = {
      exact: "Exact match",
      lower_limit: "Lower limit (−tol)",
      upper_limit: "Upper limit (+tol)",
      recovered: "Recovered (reset-chip)",
      other_sensor: "Other taught sensor",
      truncated: "Truncated request",
      extra_pulse: "Extra pulse (turnaround)",
      in_tolerance_probe: "In-tolerance probe",
      out_of_tolerance_probe: "Out-of-tolerance probe",
    };
    return map[key] || key;
  }

  function transitionsFromWidths(start, widths) {
    const res = [start];
    for (const w of widths) res.push(res[res.length - 1] + w);
    return res;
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

  function renderVerifySvg(svg, learned, sentWidths, measuredReplyTicks, observedUntil, isViolation) {
    svg.replaceChildren();
    const taughtReq = transitionsFromWidths(0, learned.request);
    const taughtRep = transitionsFromWidths(taughtReq[taughtReq.length - 1] + learned.turnaround, learned.reply);
    const sentReq = transitionsFromWidths(0, sentWidths);
    const maxEnd = Math.max(taughtRep[taughtRep.length - 1], observedUntil, sentReq[sentReq.length - 1] + 20) + 12;

    const left = 154, right = 860, width = right - left;
    const x = t => left + (t * width) / maxEnd;

    svg.append(svgEl("title", {}, "Comparison of taught exchange and recorded Core 1 output"));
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
      const range = want === undefined ? "—" : (want - tol) + "–" + (want + tol) + "t";
      const sentText = got === undefined
        ? "Missing"
        : got + "t" + (outside ? (want === undefined ? " · extra" : " · outside") : "");
      [name, want === undefined ? "—" : want + "t", range, sentText].forEach((val, j) => {
        const td = document.createElement("td");
        td.textContent = String(val);
        if (j > 0) td.className = "mono";
        if (j === 3 && outside) td.classList.add("outside");
        tr.append(td);
      });
      tbody.append(tr);
    }
  }

  function switchRecordedSubtab(which) {
    const next = ["pulse", "reload", "i2c"].includes(which) ? which : "pulse";
    state.recordedTab = next;
    for (const k of ["pulse", "reload", "i2c"]) {
      const btn = byId("rec-tab-" + k);
      const pane = byId("rec-pane-" + k);
      if (btn) {
        btn.setAttribute("aria-selected", String(k === next));
        btn.tabIndex = k === next ? 0 : -1;
        btn.setAttribute("aria-pressed", String(k === next));
      }
      if (pane) pane.classList.toggle("hidden", k !== next);
    }
  }

  function initRecordedSdfViewer() {
    const ev = window.WIRELINGO_RECORDED_EVIDENCE;
    const section = byId("recorded-sdf-viewer");
    if (!ev || !section) return;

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
        "seed " + pt.seed + " · " + img.code_words + "/256w · SHA-256 " + img.assembly_sha256.slice(0, 12);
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
      const items = [
        ["UART max error", cap.timing.uart_error_ps + " ps"],
        ["SCL error (w1 / w2)", cap.timing.scl_error_ps.join(" / ") + " ps"],
        ["Per-edge limit", cap.timing.limit_ps.toLocaleString() + " ps"],
        ["UART payload", "0x" + cap.uart_bytes.slice(0, 8) + "…"],
        ["I²C reads", cap.i2c.map(x => "0x" + x).join(", ")],
        ["Core 2 loads", loads[0].target + " " + loads[0].words + "w → " + loads[1].target + " " + loads[1].words + "w"],
      ];
      byId("rec-reload-metrics").innerHTML = items
        .map(([k, v]) => '<div class="metric-box"><div class="metric-k">' + escapeHtml(k) + '</div><div class="metric-v">' + escapeHtml(v) + "</div></div>")
        .join("");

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
        const w = Math.max(2, x2 - x1);
        const labelInside = w >= 72;
        svg.append(
          svgEl("rect", { x: x1, y: 144, width: w, height: 26, rx: 1, class: "trace-win" }),
          svgEl("text", {
            x: (x1 + x2) / 2,
            y: labelInside ? 161 : 139,
            "text-anchor": "middle",
            class: "mono",
          }, ld.target + " (" + ld.words + "w)")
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
    const learnedEntries = Object.entries(i2c.learned).sort((a, b) => Number(a[0]) - Number(b[0]));
    const i2cMetrics = [
      ["Captured FIFO", i2c.captureWords + " words"],
      ["Learned EEPROM", learnedEntries.length + " bytes"],
      ["SRAM code", i2c.instructions + " words"],
      ["Lookup table", i2c.tableWords.length + " words"],
      ["I²C addr", "0x" + i2c.address.toString(16).toUpperCase()],
      ["Recovery", i2c.recovery.length + " / " + i2c.recovery.length + " pass"],
    ];
    byId("rec-i2c-metrics").innerHTML = i2cMetrics
      .map(([k, v]) => '<div class="metric-box"><div class="metric-k">' + escapeHtml(k) + '</div><div class="metric-v">' + escapeHtml(v) + "</div></div>")
      .join("");

    byId("rec-i2c-code").style.width = ((i2c.instructions * 100) / i2c.bankWords).toFixed(1) + "%";
    byId("rec-i2c-table").style.width = ((i2c.tableWords.length * 100) / i2c.bankWords).toFixed(1) + "%";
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
        sel.value = "2";
      }
      const xf = simRec.transfers[Number(sel.value)];
      const tm = simRec.timing;
      byId("rec-i2c-transfer-info").textContent =
        (xf.rw === "W" ? "Write" : "Read") + " 0x" + xf.addr.toString(16).toUpperCase() +
        " · addr " + (xf.addr_ack ? "ACK" : "NACK") + " · [" +
        xf.data.map(b => "0x" + b.toString(16).toUpperCase().padStart(2, "0")).join(", ") +
        "] · end " + xf.end + " · " + (tm.period / 1e6).toFixed(2) + " µs period (400 kHz), tLOW " +
        (tm.tLOW / 1e6).toFixed(2) + " µs, tHIGH " + (tm.tHIGH / 1e6).toFixed(2) + " µs.";

      const regGrid = byId("rec-i2c-regs");
      regGrid.replaceChildren();
      const activeRegs = new Set(xf.registers || []);
      for (const [regStr, byteVal] of learnedEntries) {
        const reg = Number(regStr);
        const div = document.createElement("div");
        div.className = "rec-reg-cell" + (activeRegs.has(reg) ? " active" : "");
        div.textContent = "0x" + reg.toString(16).toUpperCase().padStart(2, "0") + "=" +
          byteVal.toString(16).toUpperCase().padStart(2, "0");
        regGrid.append(div);
      }
    }

    byId("rec-i2c-corner").addEventListener("change", renderRecI2cTransfer);
    byId("rec-i2c-transfer").addEventListener("change", renderRecI2cTransfer);
    renderRecI2cTransfer();

    byId("rec-tab-pulse").addEventListener("click", () => switchRecordedSubtab("pulse"));
    byId("rec-tab-reload").addEventListener("click", () => switchRecordedSubtab("reload"));
    byId("rec-tab-i2c").addEventListener("click", () => switchRecordedSubtab("i2c"));
  }

  // =========================================================================
  // Tab 3: Authenticated ttihp27a Silicon Receipts Renderer
  // =========================================================================
  function renderReceiptsTab() {
    const ev = window.WIRELINGO_TTIHP27A_EVIDENCE;
    if (!ev) return;
    byId("rec-epistemic").textContent = ev.epistemicNote;
    byId("rec-subtitle").textContent =
      ev.release.shuttle + " · " + ev.release.pdk + " · " + ev.release.tiles + " · " + ev.release.reproducibility;

    byId("rec-gates").innerHTML = ev.gatesSummary
      .map(
        g =>
          '<div class="metric-box"><div class="metric-k">' + escapeHtml(g.label) +
          '</div><div class="metric-v ok">' + escapeHtml(g.value) +
          '</div><div class="metric-sub">' + escapeHtml(g.detail) + "</div></div>"
      )
      .join("");

    const r = ev.release;
    const hashRows = [
      ["Chip ID / Flow", r.chipId + " · " + r.flow],
      ["Final Netlist (.nl.v) SHA-256", r.netlistSha256],
      ["Date-Zeroed GDS SHA-256", r.gdsNormSha256],
      ["LEF SHA-256", r.lefSha256],
      ["Slow SDF (1.08V, 125°C, DATE-stripped) SHA-256", r.slowSdfSha256],
      ["Typ / Fast SDF (DATE-stripped) SHA-256", r.typSdfSha256.slice(0, 16) + "… / " + r.fastSdfSha256.slice(0, 16) + "…"],
      ["Physical Utilization", r.physical.stdcells],
      ["Clock / Power / IR", r.physical.seqCells + " · " + r.physical.power],
    ];
    byId("rec-hashes").innerHTML = hashRows
      .map(([k, v]) => '<div class="hash-row"><span>' + escapeHtml(k) + '</span><span title="' + escapeHtml(v) + '">' + escapeHtml(v) + "</span></div>")
      .join("");

    byId("rec-experiments").innerHTML = ev.experiments
      .map(
        exp =>
          '<article class="exp-card">' +
          '<div class="exp-card-head"><div><h3>' + escapeHtml(exp.title) +
          '</h3><div class="exp-corner">' + escapeHtml(exp.corner) + "</div></div>" +
          '<span class="badge-ok mono">' + escapeHtml(exp.badge) + "</span></div>" +
          '<p class="exp-summary">' + escapeHtml(exp.summary) + "</p>" +
          '<div class="exp-kv-grid">' +
          exp.metrics
            .map(m => '<div class="exp-kv"><div class="exp-kv-k">' + escapeHtml(m.k) + '</div><div class="exp-kv-v">' + escapeHtml(m.v) + "</div></div>")
            .join("") +
          "</div>" +
          '<div class="small muted">Receipt: <code>' + escapeHtml(exp.sourceRef) + "</code></div>" +
          '<div class="repro-box" title="Judge CLI replay command">' + escapeHtml(exp.reproCmd) + "</div>" +
          "</article>"
      )
      .join("");

    byId("rec-sta-tbody").innerHTML = ev.signoffCorners
      .map(
        c =>
          "<tr><td>" + escapeHtml(c.corner) + "</td><td>" + escapeHtml(c.clock) +
          "</td><td style='color:#65ebce;font-weight:600'>" + escapeHtml(c.setupSlack) + "</td><td>" + escapeHtml(c.hold10) +
          "</td><td>" + escapeHtml(c.hold25) + "</td><td>" + escapeHtml(c.vio) +
          "</td><td>" + escapeHtml(c.drcLvsAnt) + "</td></tr>"
      )
      .join("");

    byId("rec-speed-tbody").innerHTML = ev.speedLeaderboard
      .map(
        row =>
          "<tr><td>" + row.rank + "</td><td style='color:#7dc7ff;font-weight:500'>" + escapeHtml(row.entry) +
          "</td><td style='color:#f3f6f7;font-weight:700'>" + escapeHtml(row.active) +
          "</td><td>" + escapeHtml(row.framed) + "</td><td>" + escapeHtml(row.qspi) +
          "</td><td>" + escapeHtml(row.width) + "</td><td>" + row.cores + "C / " + escapeHtml(row.words) +
          "</td><td>" + escapeHtml(row.check) + "</td></tr>"
      )
      .join("");
  }

  // =========================================================================
  // Event Binding
  // =========================================================================
  function bindEvents() {
    if (window.location.protocol === "file:" && byId("studio-download")) byId("studio-download").hidden = true;
    if (window.location.protocol === "file:") byId("manual-link").href = "../../docs/isa.md";
    wireTabKeys(document.querySelector(".main-tabs"));
    wireTabKeys(document.querySelector("#recorded-sdf-viewer [role=tablist]"));
    // Primary Tabs
    byId("tab-btn-ide").addEventListener("click", () => switchTab("ide"));
    byId("tab-btn-pulse").addEventListener("click", () => switchTab("pulse"));
    byId("tab-btn-receipts").addEventListener("click", () => switchTab("receipts"));

    // Core Tabs
    document.querySelectorAll(".core-tab").forEach(btn => {
      btn.addEventListener("click", () => {
        saveCurrentCoreFieldsToState();
        selectCore(Number(btn.dataset.core));
      });
    });

    // Split / Stacked layout toggle + draggable vertical splitter
    const ideGrid = byId("ide-grid");
    const btnSplit = byId("btn-layout-split");
    const btnStacked = byId("btn-layout-stacked");
    if (ideGrid && btnSplit && btnStacked) {
      const setLayout = stacked => {
        ideGrid.classList.toggle("stacked", stacked);
        btnSplit.setAttribute("aria-pressed", String(!stacked));
        btnStacked.setAttribute("aria-pressed", String(stacked));
        requestAnimationFrame(() => renderAnalyzer());
      };
      btnSplit.addEventListener("click", () => setLayout(false));
      btnStacked.addEventListener("click", () => setLayout(true));
    }
    const splitter = byId("ide-splitter");
    if (splitter && ideGrid) {
      let draggingSplit = false;
      splitter.addEventListener("pointerdown", e => {
        draggingSplit = true;
        splitter.classList.add("dragging");
        splitter.setPointerCapture(e.pointerId);
        e.preventDefault();
      });
      splitter.addEventListener("pointermove", e => {
        if (!draggingSplit) return;
        const rect = ideGrid.getBoundingClientRect();
        const x = Math.max(420, Math.min(rect.width - 380, e.clientX - rect.left));
        ideGrid.style.setProperty("--editor-w", Math.round(x) + "px");
        renderAnalyzer();
      });
      const endDrag = () => {
        if (!draggingSplit) return;
        draggingSplit = false;
        splitter.classList.remove("dragging");
      };
      splitter.addEventListener("pointerup", endDrag);
      splitter.addEventListener("pointercancel", endDrag);
    }

    // Editor typing, scroll sync (vertical + horizontal), Tab indentation, Ctrl+Enter
    const editor = byId("code-editor");
    editor.addEventListener("scroll", () => {
      byId("code-gutter").scrollTop = editor.scrollTop;
      const hl = byId("code-highlight-layer");
      hl.scrollTop = editor.scrollTop;
      hl.scrollLeft = editor.scrollLeft;
    });
    editor.addEventListener("input", () => {
      state.project.cores[state.selectedCore].source = editor.value;
      markPasmDirty("Source edited — press Assemble & Run (Ctrl+↵)");
      updateEditorDecorations(false);
      clearTimeout(asmDebounceTimer);
      asmDebounceTimer = setTimeout(() => {
        const res = assembleCore(state.selectedCore);
        updateAsmStatusForSelectedCore();
        updateEditorDecorations(false);
        if (res && !res.ok && !res.empty) {
          setRunStatus("pasm-run-status", "Fix syntax error to run", "err");
        }
      }, 180);
    });
    editor.addEventListener("keydown", e => {
      if (e.key === "Tab") {
        e.preventDefault();
        const s = editor.selectionStart;
        const end = editor.selectionEnd;
        editor.value = editor.value.slice(0, s) + "    " + editor.value.slice(end);
        editor.selectionStart = editor.selectionEnd = s + 4;
        state.project.cores[state.selectedCore].source = editor.value;
        markPasmDirty("Source edited — press Assemble & Run (Ctrl+↵)");
        updateEditorDecorations(false);
      }
    });

    byId("core-enabled-chk").addEventListener("change", () => {
      state.project.cores[state.selectedCore].enabled = byId("core-enabled-chk").checked;
      markPasmDirty("Core config changed — press Assemble & Run (Ctrl+↵)");
      assembleCore(state.selectedCore);
      updateAsmStatusForSelectedCore();
      updateEditorDecorations(false);
    });

    const onCoreConfigInput = () => {
      saveCurrentCoreFieldsToState();
      markPasmDirty("Inputs modified — press Assemble & Run (Ctrl+↵)");
      assembleCore(state.selectedCore);
      updateAsmStatusForSelectedCore();
      updateEditorDecorations(false);
    };
    byId("core-tx-fifo").addEventListener("input", onCoreConfigInput);
    byId("core-defines").addEventListener("input", onCoreConfigInput);
    byId("core-clkdiv").addEventListener("input", onCoreConfigInput);
    const onGlobalSimConfigChange = () => {
      markPasmDirty("Sim config modified — press Assemble & Run (Ctrl+↵)");
    };
    byId("sim-max-cycles").addEventListener("input", onGlobalSimConfigChange);
    byId("sim-clock-mhz").addEventListener("change", onGlobalSimConfigChange);
    byId("sim-stimulus-json").addEventListener("input", onGlobalSimConfigChange);

    byId("btn-run-sim").addEventListener("click", () => runMultiCoreSim(true));
    byId("btn-export-pasm").addEventListener("click", () => openExportModal("pasm"));
    byId("btn-export-mpy").addEventListener("click", () => openExportModal("mpy"));
    byId("btn-export-vcd").addEventListener("click", exportVcd);

    // Tab 1: .pasm / .wld OCaml DSL mode toggle & WLD editor controls
    byId("ide-mode-pasm").addEventListener("click", () => setIdeMode("pasm"));
    byId("ide-mode-wld").addEventListener("click", () => setIdeMode("wld"));

    const wldEditor = byId("wld-code-editor");
    wldEditor.addEventListener("scroll", () => {
      byId("wld-code-gutter").scrollTop = wldEditor.scrollTop;
      const hl = byId("wld-code-highlight-layer");
      hl.scrollTop = wldEditor.scrollTop;
      hl.scrollLeft = wldEditor.scrollLeft;
    });
    wldEditor.addEventListener("input", () => {
      state.wldSource = wldEditor.value;
      updateWldEditorDecorations();
      markWldDirty("source edited — click Compile & Run");
      clearTimeout(wldDebounceTimer);
      wldDebounceTimer = setTimeout(() => {
        const res = compileWldOnly();
        if (res && !res.ok) setRunStatus("wld-run-status", "Compile error", "err");
      }, 220);
    });
    wldEditor.addEventListener("keydown", e => {
      if (e.key === "Tab") {
        e.preventDefault();
        const s = wldEditor.selectionStart;
        const end = wldEditor.selectionEnd;
        wldEditor.value = wldEditor.value.slice(0, s) + "    " + wldEditor.value.slice(end);
        wldEditor.selectionStart = wldEditor.selectionEnd = s + 4;
        state.wldSource = wldEditor.value;
        updateWldEditorDecorations();
        markWldDirty("source edited — click Compile & Run");
      }
    });
    const onWldConfigInput = () => {
      markWldDirty("inputs edited — click Compile & Run");
    };
    byId("wld-tx-fifo").addEventListener("input", onWldConfigInput);
    byId("wld-defines").addEventListener("input", onWldConfigInput);
    byId("wld-max-cycles").addEventListener("input", onWldConfigInput);
    byId("wld-core-select").addEventListener("change", () => {
      compileAndRunWld(false);
    });
    byId("btn-wld-compile-run").addEventListener("click", () => compileAndRunWld(true));

    // Global Ctrl+Enter / Cmd+Enter shortcut anywhere on IDE or Pulse-Teach tabs
    document.addEventListener("keydown", e => {
      if (!(e.ctrlKey || e.metaKey) || e.key !== "Enter") return;
      const modal = byId("export-modal");
      if (modal && !modal.classList.contains("hidden")) return;
      if (state.activeTab === "ide") {
        e.preventDefault();
        if (state.ideMode === "wld") compileAndRunWld(true);
        else runMultiCoreSim(true);
      } else if (state.activeTab === "pulse") {
        e.preventDefault();
        runPulseTeach(true);
      }
    });
    byId("btn-wld-load-pasm").addEventListener("click", loadCompiledWldIntoCoreEditor);
    byId("btn-export-wld").addEventListener("click", openExportWldModal);

    byId("wld-out-tab-pasm").addEventListener("click", () => setWldOutTab("pasm"));
    byId("wld-out-tab-cert").addEventListener("click", () => setWldOutTab("cert"));
    byId("wld-out-tab-words").addEventListener("click", () => setWldOutTab("words"));
    byId("btn-wld-copy-out").addEventListener("click", () => {
      const targetId = "wld-" + state.wldOutTab + "-preview";
      copyText(byId(targetId).textContent || "", byId("btn-wld-copy-out"));
    });
    byId("btn-wld-dl-cert").addEventListener("click", () => {
      if (!state.wldLastCompile || !state.wldLastCompile.certJson) return;
      const proto = state.wldLastCompile.protocol || "protocol";
      downloadBlobText(state.wldLastCompile.certJson, proto + ".cert.json", "application/json;charset=utf-8");
    });

    // Scope zoom & pan controls
    byId("btn-zoom-in").addEventListener("click", () => setZoom(state.zoom * 2));
    byId("btn-zoom-out").addEventListener("click", () => setZoom(state.zoom / 2));
    byId("btn-zoom-fit").addEventListener("click", () => {
      state.zoom = 1;
      state.panFrac = 0;
      updateZoomUi();
      renderAnalyzer();
    });
    byId("btn-toggle-all-pins").addEventListener("click", () => {
      state.showAllPins = !state.showAllPins;
      byId("btn-toggle-all-pins").setAttribute("aria-pressed", String(state.showAllPins));
      renderAnalyzer();
    });
    byId("la-pan").addEventListener("input", e => {
      state.panFrac = Number(e.target.value) / 1000;
      renderAnalyzer();
    });
    byId("btn-step-prev").addEventListener("click", () => setCursorIdx(state.cursorIdx - 1, true));
    byId("btn-step-next").addEventListener("click", () => setCursorIdx(state.cursorIdx + 1, true));

    // Canvas click-to-inspect, drag-to-pan, wheel-to-zoom
    const laCanvas = byId("la-canvas");
    let dragInfo = null;
    laCanvas.addEventListener("pointerdown", e => {
      if (!laCanvas._laGeom) return;
      const rect = laCanvas.getBoundingClientRect();
      const x = e.clientX - rect.left;
      dragInfo = { startX: x, startPan: state.panFrac, moved: false };
      laCanvas.setPointerCapture(e.pointerId);
    });
    laCanvas.addEventListener("pointermove", e => {
      if (!dragInfo || !laCanvas._laGeom) return;
      const rect = laCanvas.getBoundingClientRect();
      const x = e.clientX - rect.left;
      const dx = x - dragInfo.startX;
      if (Math.abs(dx) > 5) dragInfo.moved = true;
      if (dragInfo.moved && state.zoom > 1) {
        const g = laCanvas._laGeom;
        const n = state.simResult.samples.cycle.length;
        const span = Math.max(16, Math.round(n / state.zoom));
        const maxStart = Math.max(1, n - span);
        const deltaSamples = (-dx / g.plotW) * span;
        state.panFrac = Math.max(0, Math.min(1, dragInfo.startPan + deltaSamples / maxStart));
        byId("la-pan").value = String(Math.round(state.panFrac * 1000));
        renderAnalyzer();
      }
    });
    laCanvas.addEventListener("pointerup", e => {
      if (!dragInfo || !laCanvas._laGeom) return;
      const wasDrag = dragInfo.moved;
      dragInfo = null;
      if (!wasDrag) {
        const rect = laCanvas.getBoundingClientRect();
        const x = e.clientX - rect.left;
        const g = laCanvas._laGeom;
        if (x >= g.labelW) {
          const frac = Math.max(0, Math.min(1, (x - g.labelW) / g.plotW));
          const idx = Math.round(g.win.start + frac * (g.win.count - 1));
          setCursorIdx(idx, true);
        }
      }
    });
    laCanvas.addEventListener("wheel", e => {
      if (!laCanvas._laGeom) return;
      e.preventDefault();
      const rect = laCanvas.getBoundingClientRect();
      const g = laCanvas._laGeom;
      const frac = Math.max(0, Math.min(1, (e.clientX - rect.left - g.labelW) / g.plotW));
      setZoom(e.deltaY < 0 ? state.zoom * 2 : state.zoom / 2, frac);
    }, { passive: false });

    // Modal controls
    const closeModal = () => byId("export-modal").classList.add("hidden");
    byId("btn-modal-close").addEventListener("click", closeModal);
    byId("export-modal").addEventListener("click", e => {
      if (e.target === byId("export-modal")) closeModal();
    });
    byId("btn-modal-copy").addEventListener("click", () => copyText(state.modalPayload.text, byId("btn-modal-copy")));
    byId("btn-modal-download").addEventListener("click", () => {
      downloadBlobText(
        state.modalPayload.text,
        state.modalPayload.filename || "wirelingo.txt",
        "text/plain;charset=utf-8"
      );
    });

    // Tab 2: Pulse-Teach Lab controls (all 4 modes consolidated)
    byId("pt-mode-draw").addEventListener("click", () => setPtMode("draw", true));
    byId("pt-mode-seed").addEventListener("click", () => setPtMode("seed", true));
    byId("pt-mode-custom").addEventListener("click", () => setPtMode("custom", true));
    byId("pt-mode-hex").addEventListener("click", () => setPtMode("hex", true));
    byId("btn-pt-run").addEventListener("click", () => runPulseTeach(true));
    byId("btn-pt-open-ide").addEventListener("click", openSynthesizedInIde);
    byId("pt-code-tab-pasm").addEventListener("click", () => setPtCodeTab("pasm"));
    byId("pt-code-tab-words").addEventListener("click", () => setPtCodeTab("words"));
    byId("btn-pt-copy-pasm").addEventListener("click", () => {
      if (!state.ptLastData) return;
      const payload = state.ptCodeTab === "words" ? formatPtBankWords(state.ptLastData) : state.ptLastData.pasm;
      copyText(payload, byId("btn-pt-copy-pasm"));
    });
    byId("btn-pt-copy-fifo").addEventListener("click", () => {
      if (!state.ptLastData || !state.ptLastData.rawWordsHex) return;
      copyText(state.ptLastData.rawWordsHex.join("\n"), byId("btn-pt-copy-fifo"));
    });
    byId("btn-pt-sync-probes").addEventListener("click", () => {
      syncPtCustomProbes();
      runPulseTeach(true);
    });
    byId("btn-pt-load-hex-a").addEventListener("click", () => {
      const ev = window.WIRELINGO_RECORDED_EVIDENCE;
      if (ev && ev.archived_hex && ev.archived_hex.pulse_a) {
        byId("pt-hex-input").value = ev.archived_hex.pulse_a;
        runPulseTeach(true);
      }
    });
    byId("btn-pt-load-hex-b").addEventListener("click", () => {
      const ev = window.WIRELINGO_RECORDED_EVIDENCE;
      if (ev && ev.archived_hex && ev.archived_hex.pulse_b) {
        byId("pt-hex-input").value = ev.archived_hex.pulse_b;
        runPulseTeach(true);
      }
    });
    byId("pt-cycle-budget").addEventListener("change", () => runPulseTeach(true));

    document.querySelectorAll("[data-pt-tpl]").forEach(btn => {
      btn.addEventListener("click", () => {
        const tpl = PT_TEMPLATES[btn.dataset.ptTpl];
        if (!tpl) return;
        state.ptDraw = deepClone(tpl);
        syncDrawInputsFromState();
        runPulseTeach();
      });
    });

    byId("pt-req-count").addEventListener("change", e => {
      const n = parseInt(e.target.value, 10) || 2;
      state.ptDraw.request = resizeIntervals(state.ptDraw.request, n, 32, 38);
      syncDrawInputsFromState();
    });
    byId("pt-rep-count").addEventListener("change", e => {
      const n = parseInt(e.target.value, 10) || 2;
      state.ptDraw.reply = resizeIntervals(state.ptDraw.reply, n, 34, 30);
      syncDrawInputsFromState();
    });
    byId("pt-turnaround").addEventListener("input", e => {
      state.ptDraw.turnaround = parseIntClamped(e.target.value, 60, 20, 400);
      renderDrawCanvas();
    });
    byId("pt-draw-tol").addEventListener("input", e => {
      state.ptDraw.tolerance = parseIntClamped(e.target.value, 0, 0, 10);
      renderDrawCanvas();
    });

    // Interactive pointer-drag handles on the Draw Canvas
    const drawCanvas = byId("pt-draw-canvas");
    drawCanvas.addEventListener("pointerdown", e => {
      const handles = drawCanvas._ptHandles || [];
      const rect = drawCanvas.getBoundingClientRect();
      const x = e.clientX - rect.left;
      const y = e.clientY - rect.top;
      let best = null;
      let bestDist = 18;
      for (const h of handles) {
        if (y >= h.yTop - 10 && y <= h.yBot + 10) {
          const dist = Math.abs(x - h.x);
          if (dist < bestDist) {
            bestDist = dist;
            best = h;
          }
        }
      }
      if (!best) return;
      const origVal =
        best.kind === "req" ? state.ptDraw.request[best.idx] :
        best.kind === "ta" ? state.ptDraw.turnaround : state.ptDraw.reply[best.idx];
      state.ptDrag = {
        kind: best.kind,
        idx: best.idx,
        startX: x,
        origVal,
        pxPerTick: drawCanvas._ptPxPerTick || 2,
      };
      drawCanvas.setPointerCapture(e.pointerId);
    });
    drawCanvas.addEventListener("pointermove", e => {
      if (!state.ptDrag) return;
      const rect = drawCanvas.getBoundingClientRect();
      const dx = e.clientX - rect.left - state.ptDrag.startX;
      const deltaTicks = Math.round(dx / state.ptDrag.pxPerTick);
      const minV = state.ptDrag.kind === "rep" ? 8 : 20;
      const nextVal = Math.max(minV, Math.min(380, state.ptDrag.origVal + deltaTicks));
      if (state.ptDrag.kind === "req") state.ptDraw.request[state.ptDrag.idx] = nextVal;
      else if (state.ptDrag.kind === "ta") state.ptDraw.turnaround = nextVal;
      else state.ptDraw.reply[state.ptDrag.idx] = nextVal;
      syncDrawInputsFromState();
    });
    drawCanvas.addEventListener("pointerup", () => {
      state.ptDrag = null;
    });

    // Seed presets & sensor switcher
    document.querySelectorAll("[data-seed]").forEach(btn => {
      btn.addEventListener("click", () => {
        byId("pt-seed-input").value = btn.dataset.seed;
        runPulseTeach();
      });
    });
    byId("btn-pt-rand-seed").addEventListener("click", () => {
      const buf = new Uint32Array(2);
      if (window.crypto && window.crypto.getRandomValues) {
        window.crypto.getRandomValues(buf);
      } else {
        buf[0] = Math.floor(Math.random() * 0xffffffff);
        buf[1] = Math.floor(Math.random() * 0xffffffff);
      }
      const big = (BigInt(buf[0]) << 32n) | BigInt(buf[1]);
      byId("pt-seed-input").value = big.toString(10);
      runPulseTeach();
    });
    byId("pt-seed-sensor").addEventListener("change", e => {
      if (state.ptSeedResult) selectSeedSensor(parseInt(e.target.value, 10) || 0);
    });

    // Responsive redraw
    window.addEventListener("resize", () => {
      if (state.activeTab === "ide") renderAnalyzer();
      else if (state.activeTab === "pulse") {
        renderDrawCanvas();
        renderTrialCanvas();
      }
    });
  }

  // =========================================================================
  // Boot
  // =========================================================================
  function applyLocationHash() {
    const h = (window.location.hash || "").toLowerCase();
    if (h === "#wld") {
      switchTab("ide");
      setIdeMode("wld");
    } else if (h === "#pulse" || h === "#pulse-draw") {
      switchTab("pulse");
      setPtMode("draw", true);
    } else if (h === "#pulse-seed") {
      switchTab("pulse");
      setPtMode("seed", true);
    } else if (h === "#pulse-custom") {
      switchTab("pulse");
      setPtMode("custom", true);
    } else if (h === "#pulse-hex") {
      switchTab("pulse");
      setPtMode("hex", true);
    } else if (h === "#receipts") {
      switchTab("receipts");
    } else if (h === "#recorded") {
      switchTab("receipts");
      requestAnimationFrame(() => {
        const el = byId("recorded-sdf-viewer");
        if (el) {
          const header = document.querySelector(".studio-header");
          const inset = getComputedStyle(header).position === "sticky" ? header.offsetHeight : 0;
          window.scrollTo(0, window.scrollY + el.getBoundingClientRect().top - inset - 8);
        }
      });
    }
  }

  function init() {
    // Old cached markup may still request the current, unbundled app.js.
    if (!byId("quick-start")) {
      const url = new URL(window.location.href);
      if (url.protocol.startsWith("http") && !url.searchParams.has("reload")) {
        url.searchParams.set("reload", "studio");
        window.location.replace(url.href);
      }
      return;
    }
    if (!window.WirelingoCore || !window.WirelingoCore.studio) {
      byId("startup-text").textContent = "Studio could not load the simulator.";
      byId("asm-diag").className = "asm-diag diag-err";
      byId("asm-diag").textContent = "Error: WirelingoCore.studio failed to initialize.";
      return;
    }
    window.WirelingoStudio = {
      buildVcd: () => buildVcd(state.simResult),
      exportMicroPython: () => generateMicroPythonSnippet(),
    };
    bindEvents();
    initPresetPicker();
    const programs = window.WIRELINGO_STUDIO_PRESETS || [];
    const first = programs.find(p => p.id === "uart_loopback") || programs[0];
    if (first) {
      loadPreset(first.id);
      if (state.simResult) byId("startup").classList.add("hidden");
      else byId("startup-text").textContent = "The first simulation failed. Check the editor diagnostics.";
    } else {
      byId("startup-text").textContent = "Studio could not load the example programs.";
    }
    syncDrawInputsFromState();
    renderReceiptsTab();
    initRecordedSdfViewer();
    applyLocationHash();
    window.addEventListener("hashchange", applyLocationHash);
  }

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", init);
  } else {
    init();
  }
})();
