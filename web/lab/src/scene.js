// Orthographic 3D scene. All geometry shares one camera. The logical block placement
// is deliberately independent of the foundry geometry in layout mode.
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
  [parseInt(c.slice(1, 3), 16), parseInt(c.slice(3, 5), 16), parseInt(c.slice(5, 7), 16), a].join() +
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
    yspan = physical ? 342 : 387,
    high = physical ? 56 + spread * 167 : 105
  const sx = 820 * Math.abs(cy) + yspan * Math.abs(sy),
    syy = (820 * Math.abs(sy) + yspan * Math.abs(cy)) * st + high * ct
  sc = Math.min((W - 38) / sx, (H - (W < 510 ? 95 : physical ? 76 : 44)) / syy) * cam.zoom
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
  if (physical) {
    layout()
    return
  }
  let r = row(),
    isTri = tab === 'tri',
    rx = !isTri && r[2] & 3,
    tx = !isTri && r[1] & 3,
    cache = !isTri && mode != 'descriptor' && r[7] !== 0
  let { mint, amber, blue, lilac, steel } = col
  const active0 = !isTri || inWin(run.sd_cmd.active_window_ps),
    active1 = isTri ? inWin(run.arinc_429.active_window_ps) : !r[13],
    active2 = isTri && inWin(run.tamagawa.active_window_ps)
  const flow = (tick % 64) / 64
  plane(textures[0], -390, -177, 3, 780, 355, 0.15)
  plane(textures[1], -390, -177, 4, 780, 355, 0.18)
  // Bond-like edge contacts are diagrammatic in this view.
  for (let side of [-1, 1]) {
    for (let x = -375; x < 380; x += 13)
      line(
        [
          [x, side * 181, 4],
          [x, side * 190, 4],
        ],
        '#daae73',
        Math.max(1.5, sc * 6),
      )
    for (let y = -161; y <= 161; y += 14)
      line(
        [
          [389 * side, y, 4],
          [401 * side, y, 4],
        ],
        '#b8986b',
        Math.max(1.5, sc * 5),
      )
  }
  const bodies = []
  function block(id, x, y, z, w, h, c, name, sub, on, value = '', type = 'logic') {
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
        if (type === 'ram') {
          for (let i = -w / 2 + 10; i < w / 2 - 6; i += 4)
            line(
              [
                [x + i, y - h / 2 + 6, z + 1],
                [x + i, y + h / 2 - 6, z + 1],
              ],
              rgba(clr, 0.3),
              1,
            )
          label(x, y, z + 1, '#e4f4ff', name, 14, 650, true)
        } else {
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
            w < 117 ? 16 : 21,
            620,
            true,
          )
          if (value && sc > 0.52) label(x, y + 28, z + 1, clr, value, 14, 600, true)
          lamp(x - w / 2 + 8, y, z, clr, 2.5)
        }
      },
    })
  }
  if (tab === 'eth') {
    const valid = fast ? r[1] : tick >= 50 && tick < 2945,
      active = fast ? r[2] : r[1],
      sending = !fast && r[2]
    tracks(
      [
        [-393, -40, 6],
        [-340, -40, 6],
        [-210, -40, 6],
      ],
      amber,
      valid,
      fast ? 3 : 2,
      flow,
    )
    tracks(
      [
        [-211, -40, 8],
        [-32, -40, 8],
      ],
      blue,
      valid || sending,
      5,
      flow,
    )
    tracks(
      [
        [-31, -40, 8],
        [130, -40, 8],
        [315, -40, 8],
        [389, -40, 8],
      ],
      mint,
      active,
      5,
      flow,
    )
    tracks(
      [
        [-31, -40, 8],
        [-31, 100, 8],
      ],
      mint,
      true,
      4,
      flow,
    )
    tracks(
      [
        [140, -40, 8],
        [140, 118, 8],
        [303, 118, 8],
      ],
      lilac,
      true,
      4,
      flow,
    )
    block(
      'pads',
      -337,
      -40,
      38,
      92,
      102,
      amber,
      fast ? 'RXD' : 'RXP',
      'INPUT',
      !!valid,
      fast ? r[0].toString(2).padStart(2, '0') : String(r[0]),
    )
    block(
      'line',
      -206,
      -40,
      56,
      129,
      111,
      blue,
      fast ? 'SYNC' : 'LINE',
      fast ? 'TWO FLOPS' : 'MANCHESTER',
      !!(valid || sending),
      fast ? '2 BITS' : sending ? 'TX' : valid ? 'RX' : 'IDLE',
    )
    block('core0', -27, -40, 78, 155, 139, mint, 'CORE 0', 'FIRMWARE', true, 'PC ' + r[3])
    block(
      'cache',
      149,
      -40,
      54,
      139,
      114,
      lilac,
      fast ? 'COMPARE' : 'CRC-32',
      fast ? 'LIMIT 1000' : 'RESIDUE',
      true,
      fast ? 'R1 ' + hex(r[4], 4) : hex(r[7], 8),
    )
    block(
      'core0',
      314,
      -40,
      45,
      112,
      105,
      mint,
      fast ? 'HIT' : 'BUSY',
      fast ? 'UO3' : 'UO2',
      !!active,
      active ? 'HIGH' : 'LOW',
    )
    block(
      'bank',
      -173,
      111,
      38,
      378,
      71,
      mint,
      'SRAM 0   /   ' + run.prog.length + ' WORDS',
      '',
      true,
      '',
      'ram',
    )
    block(
      'cache',
      192,
      111,
      40,
      332,
      68,
      lilac,
      fast
        ? 'RX FIFO  /  LOG'
        : sending
          ? 'TD PAIR   /   ' + r[2].toString(2).padStart(2, '0')
          : 'TD PAIR   /   IDLE',
      '',
      !!(fast ? active : sending),
    )
  } else if (!isTri) {
    tracks(
      [
        [-397, -44, 6],
        [-340, -44, 7],
        [-300, -38, 7],
        [-228, -38, 7],
      ],
      tx ? mint : amber,
      rx || tx,
      2,
      flow,
    )
    tracks(
      [
        [-219, -38, 8],
        [-135, -38, 8],
        [-99, -38, 8],
        [-29, -38, 8],
      ],
      mint,
      active0,
      6,
      flow,
    )
    tracks(
      [
        [148, -60, 8],
        [148, -128, 8],
        [112, -149, 8],
        [6, -149, 8],
        [-29, -118, 8],
        [-29, -55, 8],
      ],
      lilac,
      true,
      6,
      flow,
    )
    tracks(
      [
        [-218, 34, 9],
        [-218, 77, 9],
        [-43, 77, 9],
        [-43, 22, 9],
      ],
      amber,
      cache,
      4,
      flow,
    )
    block(
      'line',
      -222,
      -38,
      61,
      133,
      122,
      blue,
      'LINE',
      'NRZI',
      true,
      rx ? 'RECEIVE' : tx ? 'TRANSMIT' : 'LISTEN',
    )
    block('core0', -35, -38, 85, 155, 134, mint, 'CORE 0', 'USB / FW', true, 'PC ' + r[6])
    block('core1', 155, -38, 65, 131, 115, lilac, 'CORE 1', 'SOURCE', true, 'V ' + hex(r[4] >>> 24))
    block('core2', 309, -38, 44, 115, 107, steel, 'CORE 2', 'SPARE', false, 'PARKED')
    block('pads', -348, -42, 36, 64, 96, amber, 'I/O', '', !!(rx || tx), rx ? 'IN' : tx ? 'OUT' : 'Z')
    block(
      'cache',
      -213,
      128,
      43,
      277,
      59,
      amber,
      mode === 'descriptor'
        ? 'EP0  /  TABLE'
        : isTemp(r)
          ? 'ISR  /  ' + hex(r[18] & 65535, 4)
          : cache
            ? 'R1  /  ' + hex(r[7], 4)
            : 'R1  /  EMPTY',
      '',
      true,
    )
    block('bank', -15, 128, 41, 99, 60, mint, 'RAM 0', '', active0, '', 'ram')
    block('core1', 144, 128, 37, 137, 60, lilac, 'RAM 1', '', active1, '', 'ram')
    block('core2', 302, 128, 32, 120, 60, steel, 'RAM 2', '', false, '', 'ram')
    tracks(
      [
        [-10, 5, 8],
        [-10, 102, 8],
      ],
      mint,
      true,
      5,
      flow,
    )
    tracks(
      [
        [146, 5, 8],
        [146, 102, 8],
      ],
      lilac,
      active1,
      4,
      flow,
    )
    tracks(
      [
        [307, 5, 8],
        [307, 102, 8],
      ],
      steel,
      false,
      4,
    )
  } else {
    const cs = [mint, lilac, amber],
      active = [active0, active1, active2]
    cs.forEach((c, i) => {
      let x = -247 + 247 * i,
        id = 'core' + i
      tracks(
        [
          [x, -185, 7],
          [x, -44, 7],
          [x, 100, 7],
        ],
        c,
        active[i],
        8,
        flow,
      )
      block(id, x, -126, 34, 149, 47, c, ['SD CMD', 'RZ PAIR', 'ENCODER'][i], '', active[i])
      block(
        id,
        x,
        0,
        78,
        185,
        125,
        c,
        'CORE ' + i,
        ['CRC-7', 'PARITY', 'CRC-8'][i],
        active[i],
        active[i] ? 'IN WINDOW' : 'IDLE',
      )
      block(
        id,
        x,
        129,
        42,
        170,
        60,
        c,
        ['241 WORDS', '154 WORDS', '227 WORDS'][i],
        '',
        active[i],
        '',
        'ram',
      )
    })
  }
  bodies.sort((a, b) => a.depth - b.depth).forEach((v) => v.render())
  if (
    tab === 'usb' &&
    W > 760 &&
    cam.zoom === 1 &&
    Math.abs(cam.yaw - yaw0) < 0.14 &&
    Math.abs(cam.tilt - 0.78) < 0.16
  ) {
    callout(
      -348,
      -72,
      38,
      23,
      H * 0.29,
      tx ? mint : amber,
      rx ? 'HOST → CHIP' : tx ? 'CHIP → HOST' : 'BUS IDLE',
      packet()?.tag || 'J',
    )
    callout(155, 0, 68, W - 120, H * 0.71, lilac, 'VIRTUAL PINS', '0x' + hex(r[4] >>> 24))
  }
}
function layout() {
  const colors = [col.amber, col.mint, col.lilac],
    g = data.geo
  const show = [0, 1, 2].filter((i) => layer === 'all' || i === +layer)
  for (let j = 0; j < 3; j++) {
    let [[a, b], [d, e]] = g.banks[j],
      x = ((a + d) * 399) / g.size[0] - 399,
      y = 165 - ((b + e) * 165) / g.size[1]
    box(
      x,
      y,
      4,
      ((d - a) * 798) / g.size[0],
      ((e - b) * 330) / g.size[1],
      6,
      '#284d52',
      '#18414a',
      '#75cdca',
      2,
    )
    label(x, y, 12, '#aaffee', 'SRAM ' + [0, 2, 1][j], 15, 600, true)
  }
  for (let i of show) {
    const z = layer === 'all' ? 17 + (i + 1) * spread * 62 : 23 + spread * 66
    const c = colors[i]
    box(0, 0, z, 798, 330, 2, '#101c2b42', '#243547', rgba(c, 0.63), 2, 'mask' + i)
    plane(textures[i], -399, -165, z + 2, 798, 330, 0.96)
    label(-340, 139, z + 6, c, 'GDS ' + g.layers[i][0] + '/0', 16, 700, true)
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

function callout(x, y, z, px, py, c, desc, val) {
  let [a, b] = projection(x, y, z),
    left = px < W / 2
  let edge = left ? px + 86 : px
  path(
    [
      [a, b],
      [a + (left ? -26 : 26), py + 32],
      [edge, py + 32],
    ],
    null,
    rgba(c, 0.63),
    1,
    false,
  )
  lamp(x, y, z, c, 3)
  ctx.textAlign = 'left'
  ctx.fillStyle = c
  ctx.font = '11px monospace'
  ctx.fillText(desc, px, py)
  ctx.font = 'bold 16px monospace'
  ctx.fillStyle = '#f0fafc'
  ctx.fillText(val, px, py + 23)
}
