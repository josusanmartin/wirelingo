const recipes = __RECIPES__,
  guide = __GUIDE__,
  get = (id) => document.getElementById(id)
let selected = 0,
  assembled = null,
  trace = null
const source = get('source'),
  gutter = get('code-gutter'),
  layer = get('code-highlight-layer')
let cursor = 833,
  txCore = null,
  details = null,
  activeLine = 0
function sync() {
  gutter.scrollTop = layer.scrollTop = source.scrollTop
  layer.scrollLeft = source.scrollLeft
}
source.addEventListener('scroll', sync)
function highlight() {
  const lines = source.value.split('\n')
  layer.innerHTML = lines
    .map((t) => '<div class="hl-row">' + highlightPasmLine(t) + '</div>')
    .join('')
  gutter.innerHTML = lines.map((_, i) => '<div class="gutter-line">' + (i + 1) + '</div>').join('')
  activeLine = 0
  sync()
}
function mark(line, error = false, reveal = false) {
  for (const root of [layer, gutter]) {
    if (activeLine) root.children[activeLine - 1]?.classList.remove('exec-active', 'err-line')
    root.children[line - 1]?.classList.add(error ? 'err-line' : 'exec-active')
  }
  activeLine = line
  if (reveal && line) {
    const y = (line - 1) * 18
    if (y < source.scrollTop || y + 38 > source.scrollTop + source.clientHeight)
      source.scrollTop = Math.max(0, y - 4 * 18)
    sync()
  }
}
function inspectCycle() {
  cursor = Number(get('cursor').value)
  if (!trace) return
  const pc = txCore.pc[cursor],
    line = txCore.lineMap[pc]
  get('readout').textContent =
    'C' +
    cursor +
    '   ' +
    (cursor / 48).toFixed(3) +
    ' µs   V0 ' +
    (trace[cursor] & 1) +
    '   PC ' +
    pc +
    (line ? '   L' + line : '')
  mark(line, false, true)
  draw()
}
get('cursor').oninput = inspectCycle
get('trace').onclick = (e) => {
  const rect = e.currentTarget.getBoundingClientRect()
  get('cursor').value = Math.floor((6000 * (e.clientX - rect.left)) / rect.width)
  inspectCycle()
}
function draw() {
  const canvas = get('trace'),
    w = canvas.clientWidth,
    h = canvas.clientHeight
  canvas.width = 2 * w
  canvas.height = 2 * h
  const ctx = canvas.getContext('2d')
  ctx.scale(2, 2)
  if (!trace || !w) return
  const bit = 8 * (52 + 21 / 256),
    x = (t) => (t * w) / 6000,
    y = (v) => (v & 1 ? 12 : 43)
  ctx.font = '11px monospace'
  ctx.textAlign = 'center'
  ctx.fillStyle = '#a2b8c9'
  for (let i = 0; i <= 10; i++) {
    ctx.fillStyle = '#334b5e'
    ctx.fillRect(x((i + 1) * bit), 2, 1, 50)
    if (i < 10) {
      ctx.fillStyle = '#a2b8c9'
      ctx.fillText(i === 0 ? 'S' : i === 9 ? 'Stop' : 'D' + (i - 1), x((i + 1.5) * bit), 68)
    }
  }
  ctx.beginPath()
  ctx.moveTo(0, y(trace[0]))
  ctx.lineWidth = 2
  ctx.strokeStyle = '#63f4cf'
  for (let i = 1; i < trace.length; i++)
    if ((trace[i] & 1) !== (trace[i - 1] & 1)) {
      ctx.lineTo(x(i), y(trace[i - 1]))
      ctx.lineTo(x(i), y(trace[i]))
    }
  ctx.lineTo(w, y(trace.at(-1)))
  ctx.stroke()
  ctx.fillStyle = '#ffb06c'
  ctx.fillRect(x(cursor), 0, 1, 56)
}
function loopback() {
  const clkdiv = 52 + 21 / 256
  trace = null
  let text = 'No simulation yet',
    kind = 'error'
  if (assembled) {
    try {
      const r = WirelingoCore.studio.simulateMultiCore({
        maxCycles: 6000,
        sampleStride: 1,
        clockMhz: 48,
        cores: [
          {
            id: 0,
            source: get('source').value,
            overrides: { outPins: [24, 1], sidePins: 24, clkdiv },
            txFifo: [165],
          },
          { id: 1, source: __RX__, defines: { RX: 24 }, overrides: { inPins: 24, clkdiv } },
        ],
      })
      if (!r.ok) throw Error(r.errors[0]?.msg || 'Check the program')
      txCore = r.cores[0]
      trace = r.samples.vpins
      const got = r.cores[1].rxFifoU32,
        ok = got.length === 1 && got[0] === 165
      text =
        'TX FIFO A5 · received ' +
        (got.map((b) => b.toString(16).padStart(2, '0').toUpperCase()).join(' ') || 'nothing') +
        (ok ? ' · match' : ' · mismatch')
      kind = ok ? 'ok' : 'warning'
      get('result').style.color = ok ? 'var(--ok)' : 'var(--warn)'
    } catch (e) {
      trace = txCore = null
      get('result').style.color = 'var(--danger)'
      text = 'Simulation failed · ' + e.message
    }
  }
  get('result').textContent = text
  get('cursor').disabled = !trace
  if (trace) inspectCycle()
  else draw()
  return { kind, text }
}
window.addEventListener('resize', draw)
get('shorten').onclick = () => {
  const input = get('source')
  input.value = input.value.replace(/(bitloop\s+)\[6\]/, '$1[2]')
  input.dispatchEvent(new Event('input'))
  compile()
}
const edits = recipes.map((x) => x.src)
function saveFile(name, contents) {
  let a = document.createElement('a')
  a.href = URL.createObjectURL(new Blob([contents], { type: 'text/plain' }))
  a.download = name
  a.click()
  setTimeout(() => URL.revokeObjectURL(a.href), 4000)
}
function showWords() {
  const body = get('words')
  body.replaceChildren()
  if (!assembled) return
  const text = source.value.split('\n')
  assembled.forEach((word, i) => {
    const line = details.lineMap[i],
      b = document.createElement('button')
    b.className = 'listing'
    const changed = word !== recipes[selected].words[i]
    b.classList.toggle('changed', changed)
    b.textContent = [
      String(i).padStart(3, '0'),
      word,
      line ? 'L' + line : '—',
      changed ? 'Δ' : '',
      line ? text[line - 1]?.split(';')[0].trim() : '',
    ].join('  ')
    b.title = changed ? 'Changed from reference' : 'Jump to source'
    b.disabled = !line
    b.onclick = () => {
      const start = text.slice(0, line - 1).reduce((n, t) => n + t.length + 1, 0)
      source.focus({ preventScroll: true })
      source.setSelectionRange(start, start + text[line - 1].length)
      mark(line, false, true)
    }
    body.append(b)
  })
}
function clearTrace() {
  trace = txCore = null
  get('readout').textContent = ''
  get('cursor').disabled = true
  get('result').textContent = 'Assemble to run the updated source'
  get('result').style.color = 'var(--muted)'
  draw()
}
let runNumber = 0,
  assemblyNumber = 0
function notifyRun(message, kind = '') {
  const note = get('run-note')
  note.dataset.kind = get('run-bar').dataset.kind = kind
  note.textContent = message
  note.classList.remove('fresh')
  void note.offsetWidth
  note.classList.add('fresh')
}
function compile(preview = false) {
  const item = recipes[selected]
  let res
  try {
    res = WirelingoCore.studio.assemble(source.value, JSON.stringify(item.defs), 0)
  } catch (e) {
    res = { ok: false, errors: [{ msg: e.message }] }
  }
  const ok = res.ok && res.wordsHex.length > 0 && res.wordsHex.length <= 256
  details = ok ? res : null
  assembled = ok ? res.wordsHex : null
  get('hex').disabled = !ok
  const used = ok ? assembled.length : 0
  get('usage').textContent = ok
    ? used + ' / 256 words  ·  ' + (256 - used) + ' free'
    : '— / 256 words'
  get('fill').style.width = used / 2.56 + '%'
  get('fill').style.background = used === 256 ? 'var(--warn)' : 'var(--accent)'
  get('state').className = 'diag-bar mono ' + (ok ? 'diag-ok' : 'diag-err')
  get('state').textContent = ok
    ? 'Assembled  ·  ' +
      Object.keys(res.labels).length +
      (Object.keys(res.labels).length === 1 ? ' label' : ' labels') +
      '  ·  wrap [' +
      res.wrapBottom +
      '…' +
      res.wrapTop +
      ']' +
      (selected ? '  ·  behavior untested' : '')
    : 'Assembly failed'
  get('status').textContent = ok
    ? ''
    : res.errors.map((e) => e.raw || e.msg).join('\n') || 'Expected 1–256 words.'
  get('compile').classList.remove('btn-dirty')
  showWords()
  mark(ok ? 0 : res.errors[0]?.line, true, true)
  if (selected === 0) {
    clearTrace()
    get('shorten').disabled = !ok || !/bitloop\s+\[6\]/.test(source.value)
    if (ok) {
      const result = loopback()
      const label = preview ? 'Auto-run' : 'Run #' + ++runNumber
      const count = trace ? trace.length.toLocaleString('en-US') + ' cycles · ' : ''
      notifyRun(label + ' · ' + count + result.text, result.kind)
      return
    }
  }
  if (!ok) {
    notifyRun(
      'Assembly failed · ' + (res.errors[0]?.raw || res.errors[0]?.msg || 'Expected 1–256 words.'),
      'error',
    )
    return
  }
  const prefix = preview ? 'Auto-assembled' : 'Assembly #' + ++assemblyNumber
  notifyRun(prefix + ' · ' + used + ' words · no simulation', 'ok')
}
function choose(i) {
  selected = i
  clearTrace()
  get('loop').hidden = i !== 0
  let r = recipes[i]
  source.value = edits[i]
  source.scrollTop = source.scrollLeft = 0
  source.setSelectionRange(0, 0)
  get('words').scrollTop = 0
  get('listing').open = i !== 0
  get('compile-label').textContent = i === 0 ? 'Assemble & Run' : 'Assemble'
  get('defines').textContent =
    Object.entries(r.defs)
      .map(([k, v]) => k + '=' + v)
      .join('  ') || 'none'
  highlight()
  get('pname').textContent = r.name + '.pasm'
  get('example').textContent = 'Example ' + (i + 1) + ' / ' + recipes.length
  get('what').textContent = r.label
  for (let k of ['behavior', 'pins', 'budget', 'experiment']) get(k).textContent = r[k]
  get('testlink').href =
    'https://github.com/josusanmartin/wirelingo/blob/main/test/model/test_' +
    r.test.split('::')[0] +
    '.py'
  get('cmd').textContent = 'python3 web/lab/check.py ' + r.name + ' ./' + r.name + '.pasm'
  get('recipes').value = r.name
  compile(true)
}
recipes.forEach((r) => {
  const option = document.createElement('option')
  option.value = r.name
  option.textContent = r.label + ' · ' + r.words.length + ' words'
  get('recipes').append(option)
})
get('recipes').onchange = (e) => {
  const name = e.target.value
  if (location.protocol !== 'file:') history.replaceState(null, '', '#' + name)
  choose(recipes.findIndex((r) => r.name === name))
}
source.oninput = (e) => {
  edits[selected] = e.target.value
  highlight()
  clearTrace()
  assembled = details = null
  get('shorten').disabled = get('hex').disabled = true
  get('state').className = 'diag-bar mono'
  get('state').textContent = 'Edited · assemble to check'
  notifyRun(selected ? 'Assemble to update the listing' : 'Run to update the UART trace')
  get('compile').classList.add('btn-dirty')
  get('usage').textContent = '— / 256 words'
  get('fill').style.width = '0'
  get('status').textContent = ''
  showWords()
}
document.addEventListener('keydown', (e) => {
  if ((e.ctrlKey || e.metaKey) && e.key === 'Enter' && !e.isComposing) {
    e.preventDefault()
    compile()
  }
})
for (const b of document.querySelectorAll('[data-layout]'))
  b.onclick = () => {
    get('panes').classList.toggle('stacked', b.dataset.layout === 'stack')
    for (const btn of document.querySelectorAll('[data-layout]'))
      btn.setAttribute('aria-pressed', String(btn === b))
    draw()
  }
get('restore').onclick = () => {
  edits[selected] = recipes[selected].src
  choose(selected)
}
get('compile').onclick = () => compile()
get('hex').onclick = () => {
  if (assembled) saveFile(recipes[selected].name + '.hex', assembled.join('\n') + '\n')
}
get('download').onclick = () => saveFile(recipes[selected].name + '.pasm', get('source').value)

get('agent').onclick = () =>
  saveFile(
    'Wirelingo-protocol-guide.md',
    guide +
      '\n\n## Example index\n\n' +
      recipes
        .map(
          (r) =>
            '### ' +
            r.label +
            '\n\nReference file `firmware/' +
            r.name +
            '.pasm` with defines `' +
            JSON.stringify(r.defs) +
            '`.\n\n' +
            r.pins +
            ' ' +
            r.budget +
            '\n\n' +
            r.behavior +
            '\n\n' +
            r.experiment +
            '\n\n`python3 web/lab/check.py ' +
            r.name +
            ' ./' +
            r.name +
            '.pasm`',
        )
        .join('\n\n'),
  )

choose(
  Math.max(
    0,
    recipes.findIndex((r) => r.name === location.hash.slice(1)),
  ),
)
