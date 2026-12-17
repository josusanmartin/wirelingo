let range = [0, 1, 0, 1],
  dragRange
const sigs = [
  ['SD OE', 'uio_oe', 0, 'mint'],
  ['RX A', 'ui_in', 1, 'lilac'],
  ['RX B', 'ui_in', 2, 'lilac'],
  ['TX A', 'uio_out', 2, 'blue'],
  ['TX B', 'uio_out', 3, 'blue'],
  ['ENC DE', 'uio_out', 6, 'amber'],
  ['ENC TX', 'uio_out', 5, 'amber'],
]
function wave() {
  const eth = tab === 'eth',
    tri = tab === 'tri',
    cv = $('wave'),
    [g, w, h] = size(cv),
    l = w < 600 ? 60 : 86,
    r = w - 14
  const p = tri || eth ? null : nearest(),
    want = !zoom
      ? n
      : eth
        ? (fast ? [0, 32, 8] : [0, 100, 40])[zoom]
        : tri
          ? zoom === 1
            ? 5000
            : 500
          : zoom === 1
            ? p.b - p.a + run.bit * 8
            : 16 * run.bit
  const width = Math.min(want, n),
    a = dragRange
      ? dragRange[0]
      : clamp(
          p && zoom === 1 && tick >= p.a && tick <= p.b ? p.a - 4 * run.bit : tick - width * 0.5,
          0,
          n - width,
        ),
    b = a + width
  range = [a, b, l, r]
  const X = (t) => l + ((t - a) / width) * (r - l)
  cv.setAttribute('aria-valuenow', tick)
  cv.setAttribute('aria-valuemax', n - 1)
  function write(s, x, y, c, align = 'left', sz = 11) {
    g.textAlign = align
    g.fillStyle = c
    g.font = sz + 'px "Liberation Mono",monospace'
    g.fillText(s, x, y)
  }
  function line(x, y, u, v, c) {
    g.strokeStyle = c
    g.beginPath()
    g.moveTo(x, y)
    g.lineTo(u, v)
    g.stroke()
  }
  function rect(a1, b1, y, ht, c, s) {
    let x = Math.max(l, X(a1)),
      dx = Math.min(r, X(b1)) - x
    if (dx <= 0) return
    g.fillStyle = rgba(c, 0.15)
    g.strokeStyle = rgba(c, 0.45)
    g.beginPath()
    g.roundRect(x + 0.6, y, Math.max(0.7, dx - 1.2), ht, 3)
    g.fill()
    g.stroke()
    if (dx > s.length * 6.6 + 6) write(s, x + dx / 2, y + ht / 2 + 4, c, 'center')
  }
  g.clearRect(0, 0, w, h)
  const grid = w < 560 ? 3 : 8
  for (let j = 0; j <= grid; j++) {
    const t = a + (j / grid) * width,
      x = X(t)
    line(x, 2, x, h - 20, '#263442')
    write(us(t) + 'µs', x, h - 7, '#92a9bc', j === grid ? 'right' : j ? 'center' : 'left', 10)
  }
  if (eth) {
    write('FIELD', l - 9, 24, col.steel, 'right', 10)
    const start = fast ? 44 : 50,
      step = fast ? 4 : 40
    for (const [from, to, label, c] of [
      [0, 8, 'SYNC + SFD', col.steel],
      [8, 20, 'MAC', col.blue],
      [20, 22, 'TYPE', col.mint],
      [22, 24, 'FIELD', col.amber],
      [24, 68, 'PAYLOAD', col.blue],
      [68, 72, 'FCS', trial === 2 ? '#ff8d86' : col.lilac],
    ]) {
      rect(start + from * step, start + to * step, 7, 24, c, label)
    }
    if (fast && zoom)
      for (let i = Math.max(44, Math.floor(a)); i < Math.min(332, b); i++)
        rect(i, i + 1, 33, 15, col.steel, run.rows[i][0].toString(2).padStart(2, '0'))
    if (!fast && run.tx.length) rect(run.tx[0], run.tx[0] + 2895, 7, 24, col.mint, 'REPLY · 64 B')
    if (fast && !zoom) {
      for (let [t, colr] of [
        [139, col.amber],
        [149, col.mint],
        [316, col.lilac],
      ])
        line(X(t), 32, X(t), h - 20, colr)
    }
  } else if (tri) {
    if (epoch === 7 && b > 7250 && a < 7500) {
      g.fillStyle = '#ff885938'
      g.fillRect(
        X(Math.max(a, 7250)),
        36,
        Math.max(1, X(Math.min(b, 7500)) - X(Math.max(a, 7250))),
        h - 57,
      )
      if (zoom === 2) write('Expected NULL', X(7375), 25, '#ffb491', 'center', 10)
    }
    write('WINDOW', l - 9, 24, col.steel, 'right', 10)
    ;[run.sd_cmd, run.arinc_429, run.tamagawa].forEach((o, i) => {
      if (o.active_window_ps)
        rect(...o.active_window_ps, 5 + 9 * i, 6, [col.mint, col.lilac, col.amber][i], '')
    })
  } else {
    write(zoom ? 'FIELD' : 'PACKET', l - 9, 25, col.steel, 'right', 10)
    for (let q of run.packs) {
      if (q.b < a || q.a > b) continue
      let c = q.bad ? '#ff818c' : q.side === 'host' ? col.amber : col.mint
      if (!zoom) {
        let s = q.bad ? 'IN ×' : q.tag
        if (s.startsWith('DATA') && X(q.b) - X(q.a) > 116) s += '  ' + onwire(q)
        rect(q.a, q.b, 8, 24, c, s)
      } else {
        let groups = []
        for (let bit of cells(q)) {
          if (groups.at(-1)?.field === bit.field) groups.at(-1).b = bit.b
          else groups.push({ ...bit })
          if (zoom === 2) {
            rect(
              bit.a,
              bit.b,
              32,
              16,
              bit.stuff ? '#ff8098' : col.steel,
              bit.stuff ? 'S' : String(bit.val),
            )
          }
        }
        groups.forEach((v) =>
          rect(
            v.a,
            v.b,
            6,
            22,
            v.field.startsWith('CRC') ? (q.bad ? '#ff818c' : col.lilac) : c,
            v.field,
          ),
        )
      }
    }
  }
  const dp = rate === 'full' ? 1 : 0,
    lines = eth
      ? fast
        ? [
            ['RXD0', 0, 0, 'blue'],
            ['RXD1', 0, 1, 'blue'],
            ['CRS_DV', 1, 0, 'amber'],
            ['HIT', 2, 0, 'mint'],
          ]
        : [
            ['RXP', 0, 0, 'blue'],
            ['BUSY', 1, 0, 'amber'],
            ['TD+', 2, 0, 'mint'],
            ['TD−', 2, 1, 'lilac'],
          ]
      : tri
        ? sigs
        : [
            ['D+', 0, dp, 'mint'],
            ['D−', 0, 1 - dp, 'blue'],
            ['Host OE', 2, 0, 'amber'],
            ['Chip OE', 1, 0, 'lilac'],
          ]
  let top = (eth ? zoom && fast : zoom === 2 && !tri) ? 51 : 37,
    step = (h - top - 23) / lines.length
  lines.forEach(([label, k, j, color], i) => {
    let y = top + (i + 0.82) * step,
      c = col[color],
      Y = (v) => y - ((v >> j) & 1) * step * 0.63
    write(label, l - 9, y - step * 0.32 + 4, c, 'right', 11)
    line(l, y, r, y, '#23303b')
    let last = Y(tri ? pinsAt(k, a) : run.rows[Math.floor(a)][k])
    g.strokeStyle = c
    g.lineWidth = 1.35
    g.beginPath()
    g.moveTo(l, last)
    function draw(t, v) {
      if (Y(v) === last) return
      g.lineTo(X(t), last)
      last = Y(v)
      g.lineTo(X(t), last)
    }
    if (tri) {
      for (let [t, v] of run.events[k]) if (t > a && t < b) draw(t, v)
    } else for (let t = Math.floor(a) + 1; t < b; t++) draw(t, run.rows[t][k])
    g.lineTo(r, last)
    g.stroke()
    g.lineWidth = 1
  })
  const x = X(tick)
  line(x, 3, x, h - 20, '#fff')
  g.fillStyle = '#fff'
  g.beginPath()
  g.moveTo(x - 5, 1)
  g.lineTo(x, 8)
  g.lineTo(x + 5, 1)
  g.fill()
  $('stamp').textContent = 'T ' + String(tick).padStart(5, '0') + '  ·  ' + us(tick) + ' µs'
  if (eth)
    $('readout').innerHTML =
      (fast
        ? '<span class="orange">T139 · final field dibit</span><span class="teal">' +
          (run.hit.length ? 'T149 · HIT ↑' : 'No HIT rise') +
          '</span><span class="violet">T316 · FCS begins</span>'
        : '<span>CRC <code>' +
          hex(row()[7], 8) +
          '</code></span> <span class="teal">' +
          (run.reply ? 'T3426 · TX starts' : 'No reply') +
          '</span>') + link('Inspect frame', 'ethraw')
  else if (tri)
    $('readout').innerHTML =
      sigs
        .map(([s, k, j]) => '<span>' + s + ' <code>' + ((pinsAt(k, tick) >> j) & 1) + '</code></span>')
        .join('') + link('Pin map', 'map')
  else {
    let q = packet(),
      v = q && cells(q).find((f) => inWin([f.a, f.b])),
      state = ['SE0', 'K', 'J', 'SE1'][row()[0] & 3]
    $('readout').innerHTML =
      '<span class="' +
      (q?.side === 'host' ? 'orange' : 'teal') +
      '">' +
      (q ? q.side.toUpperCase() + ' · ' + q.tag : 'IDLE · released') +
      '</span><code>' +
      state +
      '</code>' +
      (q
        ? '<code>' +
          bytes(q.hex) +
          '</code> <span>' +
          v.field +
          (v.stuff ? ' · stuffed 0' : v.field === 'EOP' ? '' : ' · bit ' + v.val) +
          '</span>'
        : '') +
      link('Decode ' + p.tag, 'decode')
  }
}
function scrub(e) {
  const [a, b, l, r] = dragRange
  seek(
    Math.floor(
      a + clamp((e.clientX - e.target.getBoundingClientRect().left - l) / (r - l), 0, 1) * (b - a),
    ),
  )
}
$('wave').onpointerdown = (e) => {
  pause()
  dragRange = range
  e.target.setPointerCapture(e.pointerId)
  scrub(e)
}
$('wave').onpointermove = (e) => {
  if (dragRange) scrub(e)
}
$('wave').onpointerup = $('wave').onpointercancel = () => {
  dragRange = null
  wave()
}
