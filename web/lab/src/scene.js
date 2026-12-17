// One orthographic camera and one GDS coordinate transform across every view.
// Logic tiles and interconnect are functional annotations, not cell placements.
const dieWidth = 798
function footprint() {
  const g = data.geo
  const scale = dieWidth / g.size[0],
    height = g.size[1] * scale
  return {
    height,
    banks: g.banks.map(([[a, b], [d, e]], j) => ({
      id: g.bankIds[j],
      x: ((a + d) * scale) / 2 - dieWidth / 2,
      y: height / 2 - ((b + e) * scale) / 2,
      w: (d - a) * scale,
      h: (e - b) * scale,
    })),
  }
}
function programWords() {
  if (tab === 'die') return []
  if (tab === 'tri') return [241, 154, 227]
  if (tab === 'eth') return [run.prog.length, 0, 0]
  return [data.core[rate].prog.length, data.core[rate].source.length, 0]
}
const col = {
  mint: '#63f4cf',
  amber: '#ffb068',
  blue: '#72c3ff',
  lilac: '#b49cff',
  steel: '#81a0b5',
  ink: '#0a141d',
}
const cam = { yaw: -0.29, tilt: 0.78, zoom: 1 },
  textures = []
let ctx,
  W,
  H,
  sc,
  projection,
  hit = [],
  hot = '',
  picked = '',
  spread = 0.84,
  layer = 'all',
  yaw0 = -0.29
const rgba = (c, a) =>
  'rgba(' +
  [
    parseInt(c.slice(1, 3), 16),
    parseInt(c.slice(3, 5), 16),
    parseInt(c.slice(5, 7), 16),
    a,
  ].join() +
  ')'
function size(canvas) {
  const box = canvas.getBoundingClientRect(),
    k = Math.min(2, devicePixelRatio || 1)
  if (canvas.width !== Math.round(box.width * k) || canvas.height !== Math.round(box.height * k)) {
    canvas.width = box.width * k
    canvas.height = box.height * k
  }
  let g = canvas.getContext('2d')
  g.setTransform(k, 0, 0, k, 0, 0)
  return [g, box.width, box.height]
}
function path(points, fill, stroke, width = 1, closed = true) {
  ctx.beginPath()
  points.forEach(([x, y], i) => (i ? ctx.lineTo(x, y) : ctx.moveTo(x, y)))
  if (closed) ctx.closePath()
  if (fill) {
    ctx.fillStyle = fill
    ctx.fill()
  }
  if (stroke) {
    ctx.strokeStyle = stroke
    ctx.lineWidth = width
    ctx.stroke()
  }
}
function grad(a, b, c, d) {
  const g = ctx.createLinearGradient(...a, ...b)
  g.addColorStop(0, c)
  g.addColorStop(1, d)
  return g
}
function box(x, y, z, w, h, t, top, side, stroke, corner = 4, id = '') {
  let e = Math.min(corner, w / 3, h / 3),
    x0 = x - w / 2,
    x1 = x + w / 2,
    y0 = y - h / 2,
    y1 = y + h / 2
  const ps = [
    [x0 + e, y0],
    [x1 - e, y0],
    [x1, y0 + e],
    [x1, y1 - e],
    [x1 - e, y1],
    [x0 + e, y1],
    [x0, y1 - e],
    [x0, y0 + e],
  ]
  const a = ps.map((p) => projection(...p, z)),
    b = ps.map((p) => projection(...p, z + t))
  for (let k = 0; k < a.length; k++) {
    const j = (k + 1) % a.length
    if (a[j][0] > a[k][0]) continue
    const g = grad(b[k], a[k], side, '#07131e')
    path([a[k], a[j], b[j], b[k]], g, stroke[0] === '#' ? rgba(stroke, 0.4) : stroke, 0.7)
    if (t > 12) path([a[k], a[j]], null, stroke[0] === '#' ? rgba(stroke, 0.75) : stroke, 1, false)
  }
  path(b, top, stroke, 1)
  if (id) hit.push({ id, poly: b })
  return b
}
function line(pts, c, w = 1) {
  path(
    pts.map((p) => projection(...p)),
    null,
    c,
    w,
    false,
  )
}
function lamp(x, y, z, color, r = 3) {
  let [a, b] = projection(x, y, z)
  ctx.save()
  ctx.shadowColor = color
  ctx.shadowBlur = 12
  ctx.fillStyle = color
  ctx.beginPath()
  ctx.arc(a, b, Math.max(1, r * sc), 0, 7)
  ctx.fill()
  ctx.restore()
}
function plane(pic, x, y, z, w, h, opacity, mode = 'screen') {
  const p = projection(x, y, z),
    q = projection(x + w, y, z),
    r = projection(x, y + h, z)
  ctx.save()
  ctx.transform(q[0] - p[0], q[1] - p[1], r[0] - p[0], r[1] - p[1], ...p)
  ctx.globalAlpha = opacity
  ctx.globalCompositeOperation = mode
  ctx.drawImage(pic, 0, 0, 1, 1)
  ctx.restore()
}
function label(x, y, z, c, txt, sz, weight = 600, angle = false) {
  let [a, b] = projection(x, y, z)
  ctx.save()
  ctx.translate(a, b)
  if (angle) ctx.rotate(Math.atan(Math.tan(cam.yaw) * Math.sin(cam.tilt)))
  ctx.fillStyle = c
  ctx.font =
    weight +
    ' ' +
    Math.max(sz > 14 ? 10 : 8, Math.min(sz * 1.2, sz * sc)) +
    'px ' +
    (sz > 17 ? 'Arial, sans-serif' : '"Liberation Mono", monospace')
  ctx.textAlign = 'center'
  ctx.textBaseline = 'middle'
  ctx.shadowColor = '#03101b'
  ctx.shadowBlur = 4
  ctx.fillText(txt, 0, 0)
  ctx.restore()
}
function tracks(points, c, on, n = 5, pulse = 0) {
  for (let j = 0; j < n; j++) {
    const off = (j - (n - 1) / 2) * 5,
      pts = points.map(([x, y, z]) => [x + off, y + off, z])
    line(pts, rgba(c, on ? 0.86 : 0.27), Math.max(0.75, sc * 1.7))
    if (on) {
      const d = ((pulse + j * 0.137) % 1) * (pts.length - 1),
        i = Math.floor(d),
        v = pts[i].map((q, k) => q + (pts[i + 1][k] - q) * (d - i))
      lamp(...v, c, 2.6)
    }
  }
}
function scene() {
  const cv = $('chip')
  ;[ctx, W, H] = size(cv)
  if (!W) return
  hit = []
  ctx.clearRect(0, 0, W, H)
  ctx.lineJoin = 'round'
  const { yaw, tilt } = cam,
    cy = Math.cos(yaw),
    sy = Math.sin(yaw),
    st = Math.sin(tilt),
    ct = Math.cos(tilt)
  const physical = tab === 'die',
    { height, banks } = footprint(),
    yspan = height + 12
  // Keep the same view volume even when the layer separation changes.
  const high = 148
  const sx = 820 * Math.abs(cy) + yspan * Math.abs(sy),
    syy = (820 * Math.abs(sy) + yspan * Math.abs(cy)) * st + high * ct
  sc = Math.min((W - 38) / sx, (H - (W < 510 ? 95 : 55)) / syy) * cam.zoom
  projection = (x, y, z = 0) => [
    W / 2 + sc * (x * cy - y * sy),
    H / 2 + sc * ((x * sy + y * cy) * st - (z - (high / 2 - 30)) * ct) - (W < 510 ? 12 : 0),
  ]
  for (let i = -32; i <= 32; i++) {
    line(
      [
        [-1600, i * 44, -65],
        [1600, i * 44, -65],
      ],
      '#8ec7f00c',
    )
    line(
      [
        [i * 44, -1600, -65],
        [i * 44, 1600, -65],
      ],
      '#8ec7f00c',
    )
  }
  ctx.save()
  ctx.shadowColor = '#000'
  ctx.shadowBlur = 33
  ctx.shadowOffsetY = 16
  box(0, 0, -46, 810, yspan, 5, '#050d14', '#041015', '#081722', 12)
  ctx.restore()
  for (let j = 0; j < 3; j++)
    box(
      0,
      0,
      -41 + j * 11,
      808,
      yspan,
      10,
      '#15222c',
      '#203544',
      ['#4c6576', '#b07746', '#446476'][j],
      9,
    )
  box(
    0,
    0,
    -8,
    810,
    yspan,
    10,
    grad(projection(-400, -160), projection(400, 180), '#203345', '#101f2b'),
    '#233847',
    '#648395',
    9,
  )
  if (!physical) {
    plane(textures[0], -399, -height / 2, 3, dieWidth, height, 0.15)
    plane(textures[1], -399, -height / 2, 4, dieWidth, height, 0.18)
  }
  const words = programWords(),
    colors = [col.mint, col.lilac, col.amber]
  for (const { x, y, w, h, id } of banks) {
    const c = physical || words[id] ? colors[id] : col.steel
    const key = 'sram' + id
    box(x, y, 5, w, h, 21, '#102331', '#264657', hot === key || picked === key ? '#fff' : c, 2, key)
    for (let u = 6; u < w - 4; u += 4)
      line(
        [
          [x - w / 2 + u, y - h / 2 + 3, 27],
          [x - w / 2 + u, y + h / 2 - 3, 27],
        ],
        rgba(c, 0.24),
      )
    const suffix = physical ? '256 × 32' : words[id] ? words[id] + ' / 256' : 'UNUSED'
    label(
      x,
      y - 2,
      28,
      '#effaff',
      'SRAM ' + id + (sc > 0.62 ? '  ·  ' + suffix : ''),
      14,
      650,
      true,
    )
    if (!physical) {
      const start = x - w / 2 + 7,
        end = x + w / 2 - 7
      line(
        [
          [start, y + 18, 28],
          [end, y + 18, 28],
        ],
        '#415969',
        3,
      )
      if (words[id])
        line(
          [
            [start, y + 18, 28],
            [start + ((end - start) * words[id]) / 256, y + 18, 28],
          ],
          c,
          3,
        )
    }
  }
  if (physical) {
    layout(height)
    // On the top view the transparent mask covers the whole tile.
    // Give the SRAM footprints priority over the layer selection.
    hit.sort((a, b) => Number(a.id.startsWith('sram')) - Number(b.id.startsWith('sram')))
    return
  }
  const r = row(),
    tri = tab === 'tri',
    usb = tab === 'usb',
    { mint, amber, blue, lilac } = col
  const active = tri
    ? [run.sd_cmd, run.arinc_429, run.tamagawa].map((t) => inWin(t.active_window_ps))
    : [true, usb && !r[13], false]
  const flow = (tick % 64) / 64
  const bodies = []
  function block(id, x, y, z, w, h, c, name, sub, on, value = '') {
    bodies.push({
      depth: x * sy + y * cy,
      render() {
        let selected = id === hot || id === picked
        let k = on || selected,
          clr = k ? c : '#8199aa'
        if (k) {
          ctx.save()
          ctx.shadowColor = rgba(c, 0.7)
          ctx.shadowBlur = selected ? 27 : 14
          box(x, y, 5, w + 4, h + 4, 3, '#172736', c, rgba(c, 0.7), 9)
          ctx.restore()
        }
        box(x, y, 6, w + 1, h + 1, 7, '#09141b', '#162935', rgba(clr, 0.48), 7)
        const top = grad(
          projection(x - w / 2, y - h / 2),
          projection(x + w / 2, y + h / 2),
          k ? rgba(c, 0.38) : '#233242',
          '#10212f',
        )
        box(
          x,
          y,
          13,
          w,
          h,
          z - 13,
          top,
          rgba(clr, k ? 0.68 : 0.32),
          selected ? '#fff' : rgba(clr, k ? 0.97 : 0.58),
          8,
          id,
        )
        for (let i = 0; i < 3; i++)
          line(
            [
              [x - w / 2 + 10, y + h / 2, 17 + i * 3],
              [x + w / 2 - 10, y + h / 2, 17 + i * 3],
            ],
            rgba(clr, 0.48),
            0.85,
          )
        for (let j = -1; j <= 1; j += 2)
          for (let i = -w / 2 + 15; i < w / 2 - 10; i += 6)
            line(
              [
                [x + i, y + j * (h / 2 - 11), z + 1],
                [x + i, y + j * (h / 2 - 6), z + 1],
              ],
              rgba(clr, 0.54),
              1,
            )
        if (w > 77 && h > 77 && sc > 0.62) label(x, y - 28, z + 2, clr, sub, 12, 500, true)
        label(
          x,
          y + (value ? 0 : 2),
          z + 1,
          k ? '#f3fffe' : '#a9bece',
          name,
          w < 130 ? 15 : 20,
          620,
          true,
        )
        if (value && sc > 0.52) label(x, y + 28, z + 1, clr, value, 14, 600, true)
        lamp(x - w / 2 + 8, y, z, clr, 2.5)
      },
    })
  }
  // Every core stays above its private bank, including unused cores.
  for (const { id: i, x } of banks) {
    const c = colors[i],
      on = active[i],
      key = 'core' + i
    const role = tri
      ? ['SD CMD', 'ARINC 429', 'T-FORMAT'][i]
      : !words[i]
        ? 'UNUSED'
        : i === 1
          ? 'SOURCE'
          : usb
            ? 'USB'
            : fast
              ? 'RMII'
              : '10BASE-T'
    const value = tri
      ? on
        ? 'IN WINDOW'
        : 'OUTSIDE'
      : !words[i]
        ? '—'
        : i === 1
          ? r[13]
            ? 'HALTED'
            : 'PC ' + r[12]
          : 'PC ' + r[usb ? 6 : 3]
    // Program use is static. The traces do not measure SRAM port activity.
    tracks(
      [
        [x, 5, 7],
        [x, 107, 7],
      ],
      c,
      false,
      5,
    )
    block(key, x, 0, 68, 168, 112, c, 'CORE ' + i, role, on, value)
    if (tri) {
      tracks(
        [
          [x, -133, 8],
          [x, -36, 8],
        ],
        c,
        on,
        4,
        flow,
      )
      block(key, x, -121, 45, 162, 53, c, ['CMD ↔', 'RZ PAIR', '8N1 ↔'][i], '', on)
    }
  }
  if (!tri) {
    const rx = usb ? !!(r[2] & 3) : fast ? !!r[1] : tick >= 50 && tick < 2930
    const tx = usb ? !!(r[1] & 3) : !fast && !!r[2]
    const bus = usb
      ? rx
        ? 'HOST → IN'
        : tx
          ? 'OUT → HOST'
          : 'BUS IDLE'
      : fast
        ? 'RXD ' + r[0].toString(2).padStart(2, '0')
        : 'RX ' + r[0]
    const detail = usb
      ? mode === 'descriptor'
        ? 'EP0 TABLE'
        : isTemp(r)
          ? 'ISR ' + hex(r[18] & 65535, 4)
          : 'R1 ' + hex(r[7], 4)
      : fast
        ? 'R1 ' + hex(r[4], 4)
        : 'CRC ' + hex(r[7], 8)
    tracks(
      [
        [-310, -165, 7],
        [-310, -116, 7],
        [-150, -116, 7],
        [-150, -7, 7],
        [-295, -7, 7],
      ],
      blue,
      rx || tx,
      3,
      flow,
    )
    tracks(
      [
        [-296, -36, 7],
        [-296, -77, 7],
        [40, -77, 7],
        [40, -122, 7],
      ],
      usb ? amber : lilac,
      true,
      3,
      flow,
    )
    if (usb)
      tracks(
        [
          [300, 4, 7],
          [300, -116, 7],
          [154, -116, 7],
          [154, 75, 7],
          [-300, 75, 7],
          [-300, 4, 7],
        ],
        lilac,
        active[1],
        3,
        flow,
      )
    block('pads', -301, -121, 45, 164, 53, amber, bus, '', rx || tx)
    block(
      'line',
      -150,
      0,
      48,
      103,
      103,
      blue,
      usb || !fast ? 'LINE' : 'SYNC',
      usb ? 'NRZI' : fast ? 'TWO FLOPS' : 'MANCHESTER',
      rx || tx,
      rx ? 'RX' : tx ? 'TX' : 'IDLE',
    )
    block('cache', -75, -121, 45, 216, 53, usb ? amber : lilac, detail, '', true)
    if (usb) block('core1', 300, -121, 45, 162, 53, lilac, 'V[7:0] ' + hex(r[4] >>> 24), '', true)
    else {
      const flag = fast ? r[2] : r[1]
      block(
        'core0',
        175,
        -121,
        45,
        202,
        53,
        mint,
        (fast ? 'UO3 HIT ' : 'UO2 BUSY ') + (flag ? '1' : '0'),
        '',
        !!flag,
      )
    }
  }
  bodies.sort((a, b) => a.depth - b.depth).forEach((v) => v.render())
}
function layout(height) {
  const colors = [col.amber, col.mint, col.lilac]
  const g = data.geo
  const show = [0, 1, 2].filter((i) => layer === 'all' || i === +layer)
  for (let i of show) {
    const z = layer === 'all' ? 33 + (49 + i * 25) * spread : 33 + spread * 55
    const c = colors[i]
    box(0, 0, z, dieWidth, height, 2, '#101c2b42', '#243547', rgba(c, 0.63), 2, 'mask' + i)
    plane(textures[i], -399, -height / 2, z + 2, dieWidth, height, 0.96)
    label(-272 + i * 273, 82, z + 6, c, 'GDS ' + g.layers[i][0] + '/0', 16, 700, true)
  }
}
function locate(x, y) {
  const { left, top } = $('chip').getBoundingClientRect()
  x -= left
  y -= top
  for (let j = hit.length - 1; j >= 0; j--) {
    const p = hit[j].poly
    let inside = false
    for (let m = 0, n = p.length - 1; m < p.length; n = m++) {
      const [a, b] = p[m],
        [d, e] = p[n]
      if (b > y !== e > y && x < ((d - a) * (y - b)) / (e - b) + a) inside = !inside
    }
    if (inside) return hit[j].id
  }
  return ''
}
let gesture = null
$('chip').onpointerdown = (e) => {
  gesture = { x: e.clientX, y: e.clientY, a: cam.yaw, b: cam.tilt }
  e.target.setPointerCapture(e.pointerId)
}
$('chip').onpointermove = (e) => {
  if (gesture) {
    cam.yaw = gesture.a + (e.clientX - gesture.x) * 0.007
    cam.tilt = clamp(gesture.b + (e.clientY - gesture.y) * 0.006, 0.27, 1.48)
    scene()
  } else {
    let h = locate(e.clientX, e.clientY)
    if (h !== hot) {
      hot = h
      e.target.style.cursor = h ? 'pointer' : 'grab'
      scene()
    }
  }
}
$('chip').onpointerup = (e) => {
  if (gesture && Math.hypot(e.clientX - gesture.x, e.clientY - gesture.y) < 5) {
    let h = locate(e.clientX, e.clientY)
    if (h) inspect(h)
  }
  gesture = null
}
$('chip').onpointercancel = () => (gesture = null)
$('chip').onpointerleave = () => {
  hot = ''
  if (data) scene()
}
function resetCam() {
  Object.assign(cam, { yaw: yaw0, tilt: 0.78, zoom: 1 })
  scene()
}
$('home').onclick = resetCam
$('minus').onclick = () => {
  cam.zoom = Math.max(cam.zoom - 0.15, 0.62)
  scene()
}
$('plus').onclick = () => {
  cam.zoom = Math.min(cam.zoom + 0.15, 2.5)
  scene()
}
