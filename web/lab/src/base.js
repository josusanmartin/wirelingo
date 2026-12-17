const $ = (id) => document.getElementById(id),
  clamp = (x, l, h) => Math.min(h, Math.max(l, x))
const hex = (x, n = 2) => (x >>> 0).toString(16).toUpperCase().padStart(n, '0')
const bytes = (s) => (s.match(/../g) || []).join(' ').toUpperCase()
const pad = (n) => String(n).padStart(2, '0')
let data,
  run,
  tick = 0,
  n = 1,
  tab = 'usb',
  mode = 'loss',
  rate = 'full',
  epoch = 6,
  pane = 0,
  zoom = 0,
  playing = false,
  steps = [],
  pace = 1
const row = () => (tab === 'usb' || tab === 'eth' ? run.rows[tick] : []),
  inWin = (w) => !!w && tick >= w[0] && tick < w[1]
const us = (t) => (t * (tab === 'usb' ? 0.020834 : 0.02)).toFixed(3)
const packet = () => run.packs.find((p) => tick >= p.a && tick < p.b)
const nearest = () =>
  packet() ||
  run.packs.reduce((best, p) =>
    Math.min(Math.abs(p.a - tick), Math.abs(p.b - tick)) <
    Math.min(Math.abs(best.a - tick), Math.abs(best.b - tick))
      ? p
      : best,
  )
const onwire = (p) => bytes(p.hex.slice(2, -4))
function pinsAt(k, t) {
  let v = 0
  for (let [a, b] of run.events[k]) {
    if (a > t) break
    v = b
  }
  return v
}
function cells(p) {
  let last = 2,
    ones = 0,
    idx = 0,
    result = []
  for (let i = p.a; i < p.b; i += run.bit) {
    let state = run.rows[i + run.bit / 2][0] & 3
    let val = state === last ? 1 : 0,
      stuff = ones === 6,
      field
    if (i >= p.b - run.bit * 3) {
      field = 'EOP'
      val = state ? 'J' : '0'
      stuff = false
    } else {
      field =
        idx < 8
          ? 'SYNC'
          : idx < 16
            ? 'PID'
            : p.tag.startsWith('DATA')
              ? idx < 8 * (p.hex.length / 2 - 1)
                ? 'DATA'
                : 'CRC16'
              : idx < 23
                ? 'ADDR'
                : idx < 27
                  ? 'EP'
                  : 'CRC5'
      if (stuff) {
        if (val) throw Error('Invalid stuff bit')
      } else idx++
      ones = val ? ones + 1 : 0
    }
    last = state
    result.push({ a: i, b: i + run.bit, field, val, stuff, state: '0KJ?'[state] })
  }
  if (idx !== 8 + p.hex.length * 4) throw Error('Packet length mismatch')
  return result
}
function btn(label, act, selected = false, title = '') {
  return (
    '<button data-act="' +
    act +
    '" class="' +
    (selected ? 'on' : '') +
    '" title="' +
    title +
    '">' +
    label +
    '</button>'
  )
}
const link = (s, a) => '<button class="link" data-act="' + a + '">' + s + ' ↗</button>'
const cap = (s) => '<div class="cap">' + s + '</div>'
const stats = (...items) =>
  '<div class="numbers">' +
  items
    .map(([a, b, c]) => '<div>' + cap(a) + '<b class="' + (c || 'teal') + '">' + b + '</b></div>')
    .join('') +
  '</div>'
const regs = (items) =>
  '<div class="reg">' +
  items.map(([a, b]) => '<div>' + cap(a) + '<b>' + b + '</b></div>').join('') +
  '</div>'
function group(id, items, act, index) {
  $(id).innerHTML = items.map((s, i) => btn(s, act + i, index === i)).join('')
}
const title = (k, h) => cap(k) + '<h2>' + h + '</h2>'
function modal(html) {
  pause()
  $('detail').innerHTML = html
  $('modal').showModal()
  $('modal').scrollTop = 0
}
$('close').onclick = () => $('modal').close()
$('modal').onclick = (e) => {
  if (e.target === $('modal') && e.offsetX < 0) $('modal').close()
}
