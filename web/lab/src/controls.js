function compare() {
  let s =
    title(
      'Controlled experiment · ' + (rate === 'full' ? '12' : '1.5') + ' Mb/s',
      'One decision changes the next reply',
    ) +
    '<p>Both sources change between polls 1 and 2. Compare the payload and the DATA toggle. Click a reply to open its capture.</p><table class="results"><tr><th>Host action</th><th>Poll 1</th><th>Poll 2</th><th>Poll 3</th></tr>'
  for (let [i, k] of modes.slice(0, 3).entries()) {
    let d = data.runs[rate + '-' + k],
      p = d.packs.filter((q) => q.side === 'device')
    if (i === 2) p.unshift(null)
    s +=
      '<tr class="' +
      (k === mode ? 'active' : '') +
      '"><td>' +
      ['Drop ACK', 'Send ACK', 'Bad CRC5'][i] +
      '</td>' +
      p
        .map(
          (q) =>
            '<td>' +
            (q ? btn(q.tag + '<br>' + onwire(q), 'open' + i + '-' + q.a) : 'Silent') +
            '</td>',
        )
        .join('') +
      '</tr>'
  }
  modal(
    s +
      '</table>' +
      link('See both branches on the same clock', 'fork') +
      '<p>With the ACK withheld, the first two device packets are byte-identical. Both contain <code>C3 05 A5 3D 64</code>. Send the ACK and the second packet becomes <code>4B 16 5A 70 14</code>.</p><p class="short">Separate top-level RTL runs. The CRC fault shortens the first exchange. Poll number aligns the rows.</p>',
  )
}
function decode() {
  let q = nearest(),
    s = cells(q),
    fields = [...new Set(s.map((v) => v.field))]
  let token = parseInt(q.hex.slice(4, 6) + q.hex.slice(2, 4), 16)
  let sub = q.tag.startsWith('DATA')
    ? 'Payload ' + (onwire(q) || 'empty') + ' · CRC16 bytes ' + bytes(q.hex.slice(-4))
    : q.hex.length === 6
      ? 'Address ' +
        (token & 127) +
        ' · EP ' +
        ((token >> 7) & 15) +
        ' · CRC5 ' +
        hex(token >> 11) +
        (q.bad ? ' (expected 1B)' : '')
      : 'Handshake · PID only'
  let timing = ''
  if (q.side === 'device') {
    const prev = run.packs[run.packs.indexOf(q) - 1],
      t0 = prev.b - run.bit,
      clks = q.a - t0
    timing =
      '<p>From host EOP returning to J at T' +
      t0 +
      ' to device SYNC at T' +
      q.a +
      ' the bus takes <code>' +
      clks +
      ' clocks / ' +
      run.bit +
      ' = ' +
      clks / run.bit +
      ' bit times</code>. This includes the host’s final J cell.</p>'
  }
  modal(
    title(
      q.side + ' · ticks ' + q.a + '–' + (q.b - 1),
      q.tag + ' &nbsp; <code>' + bytes(q.hex) + '</code>',
    ) +
      '<p>' +
      sub +
      '</p>' +
      timing +
      '<p>Read left to right in transmission order. Each tile shows the decoded bit above the line state. Select it to inspect ' +
      run.bit +
      ' clock ticks. S marks a stuffed zero. EOP ends with two SE0 cells and J.</p>' +
      fields
        .map(
          (f) =>
            cap(f) +
            '<div class="bits">' +
            s
              .filter((b) => b.field === f)
              .map((b) =>
                btn(
                  (b.stuff ? 'S' : b.val) +
                    '<br><small>' +
                    (b.state === '0' ? 'SE0' : b.state) +
                    '</small>',
                  'bit' + b.a,
                  inWin([b.a, b.b]),
                ),
              )
              .join('') +
            '</div>',
        )
        .join(''),
  )
}
function evidence() {
  const u = tab === 'usb',
    key = rate + '-' + mode
  modal(
    title('Reference RTL · v0.4.0 · 8458cc5', 'Where the evidence comes from') +
      '<p>Signal Lab replays recorded digital simulations. Changing a scenario selects a separate run. Play advances a slowed clock. Each tick remains available with the arrow keys. SRAM locations follow the GDS. The bars show program size. Core positions and moving lights illustrate logical roles and connections. They do not measure memory activity.</p>' +
      '<h3>USB · eight simulations</h3><p>Icarus 13 and cocotb drive the three-core top with SRAM at 20.834 ns per clock. Firmware runs on the RTL. The test host configures address 7 before capture, then uses compressed poll intervals. SPI stays deselected. The viewer samples falling edges, including the PC for the next rising edge. A PC sample alone does not prove retirement.</p>' +
      '<p>The packer decodes pin levels, checks re-encoding, compares the host log, verifies CRCs and checks bus ownership. The one intentional CRC5 fault is marked. This experiment covers digital behavior only. Electrical compliance, operating-system interoperability and silicon timing require separate evidence.</p>' +
      '<h3>Ethernet · 50 MHz</h3><p>The testbench sends the same four 64-byte frames to two different Core 0 programs through idealized digital interfaces. Falling-edge rows show the result of the preceding rising edge. RMII HIT is a latch. Compare rising edges after carrier. The 10BASE-T responder receives one request at a time. FCS corruption changes bit 24 of the little-endian FCS.</p>' +
      '<h3>Three cores · independent capture</h3><p>Triad-Drand, aligned revision, RTL epochs 6–8 at 50 MHz. Timing comes from pin transitions and the original decoder. Windows include receive and response intervals. They do not measure instruction utilization. These are limited protocol profiles.</p>' +
      '<h3>Layout · physical data</h3><p>Only direct top-cell polygons for 10/0, 30/0 and 50/0 and SRAM bounding boxes are shown. The colors, separation and package base are illustrative. The logical views do not locate placed cells.</p>' +
      '<h3>SHA-256 fingerprints</h3>' +
      [
        ...(u
          ? [
              [key + ' raw JSON', data.sha[key]],
              ['usb_enum_ep1.pasm', data.fw],
            ]
          : tab === 'eth'
            ? [[ethKey() + ' raw JSON', run.sha]]
            : tab === 'tri'
              ? [['Triad aligned RTL pins', data.triadSha]]
              : []),
        ['GDS', data.geo.sha],
      ]
        .map(([l, v]) => cap(l) + '<code>' + v + '</code>')
        .join('<br>') +
      '<p>' +
      link('Export ' + (tab === 'die' ? 'layout metadata' : 'selected trace'), 'save') +
      '</p>',
  )
}
function save() {
  let d = { release: '8458cc535c8a49440900c176a89f03ba683f8f88', tab }
  if (tab === 'eth')
    Object.assign(d, {
      program: ethKey(),
      period_ns: 20,
      columns: [
        ...(fast ? ['RXD', 'CRS_DV', 'HIT'] : ['RXP', 'BUSY', 'TD']),
        'pc',
        'r1',
        'r2',
        'isr',
        'crc_eff',
        'instr',
        'tbl_pend',
      ],
      trace: run,
    })
  else if (tab === 'usb')
    Object.assign(d, {
      rate,
      mode,
      period_ns: 20.834,
      columns:
        'uio_in uio_oe ext_oe ui_in pin_out flags pc r1 crc_eff stalled instr r3 core1_pc core1_halted rcount e_cnt rx_on tx_on isr osr r0 r2 tbl_pend'.split(
          ' ',
        ),
      trace: run,
      program: data.core[rate],
      rtl: data.rtl,
      raw_sha256: data.sha[rate + '-' + mode],
    })
  else if (tab === 'tri')
    Object.assign(d, {
      epoch,
      period_ns: 20,
      note: 'Event timestamps and all *_window_ps arrays converted to epoch-relative clock ticks.',
      trace: run,
      source_sha256: data.triadSha,
    })
  else d.geo = data.geo
  let a = document.createElement('a')
  a.href = URL.createObjectURL(new Blob([JSON.stringify(d)], { type: 'application/json' }))
  a.download =
    'Wirelingo-' +
    (tab === 'eth'
      ? ethKey()
      : tab === 'usb'
        ? rate + '-' + mode
        : tab === 'tri'
          ? 'epoch-' + epoch
          : 'gds') +
    '.json'
  a.click()
  setTimeout(() => URL.revokeObjectURL(a.href), 5000)
}
function icon() {
  $('play').innerHTML =
    '<svg width="15" height="16" viewBox="0 0 16 16" fill="currentColor"><path d="' +
    (playing ? 'M2 1h4v14H2z M10 1h4v14h-4z' : 'M3 1L15 8L3 15Z') +
    '"/></svg>'
  $('play').setAttribute('aria-label', playing ? 'Pause' : 'Play')
}
let raf, prev, carry
function pause() {
  playing = false
  cancelAnimationFrame(raf)
  icon()
}
function frame(time) {
  if (!playing) return
  carry += (Math.min(time - prev, 100) * n * pace) / 19000
  prev = time
  if (carry >= 1) {
    seek(tick + Math.floor(carry))
    carry %= 1
  }
  if (tick === n - 1) pause()
  else raf = requestAnimationFrame(frame)
}
function play() {
  if (playing) return pause()
  if (tick >= n - 1) seek(0)
  prev = performance.now()
  carry = 0
  playing = true
  icon()
  raf = requestAnimationFrame(frame)
}
$('play').onclick = play
$('before').onclick = () => {
  pause()
  seek(tick - 1)
}
$('after').onclick = () => {
  pause()
  seek(tick + 1)
}
$('speed').onclick = () => {
  pace = pace === 1 ? 2 : pace === 2 ? 0.25 : 1
  $('speed').textContent = pace + '×'
}
$('jump').onclick = () => {
  pause()
  seek(steps.find((s) => s[0] > tick)?.[0] ?? 0)
}
$('evidence').onclick = evidence
document.addEventListener('click', (e) => {
  let b = e.target.closest('button')
  if (!b) return
  let a = b.dataset.act
  if (b.dataset.tab) {
    tab = b.dataset.tab
    if (location.protocol !== 'file:') history.replaceState(null, '', '#' + tab)
    zoom = pane = 0
    setup()
    return
  }
  if (!a) return
  if (a === 'lab') {
    lab()
    return
  }
  if (a === 'save') {
    save()
    return
  }
  let i = +a.at(-1)
  if ($('modal').open) $('modal').close()
  pause()
  if (a.startsWith('phy')) {
    fast = i === 0
    setup()
  } else if (a.startsWith('case')) {
    trial = i
    setup()
  } else if (a.startsWith('jumpR') || a.startsWith('jumpC')) {
    trial = i
    fast = a[4] === 'R'
    pane = zoom = 0
    setup()
  } else if (a === 'ethcmp') ethCompare()
  else if (a === 'ethraw') ethRaw()
  else if (a === 'ethpc') {
    let j = run.rows.findIndex((r, k) => k > tick && r[3] !== row()[3])
    seek(j < 0 ? 0 : j)
  } else if (a.startsWith('byte')) {
    zoom = 1
    setup((fast ? 76 : 370) + Number(a.slice(4)) * (fast ? 4 : 40))
  } else if (a.startsWith('mode')) {
    if (tab === 'usb') mode = modes[i]
    else if (tab === 'tri') epoch = i + 6
    else layer = i ? String(i - 1) : 'all'
    setup()
  } else if (a.startsWith('rate')) {
    rate = i ? 'low' : 'full'
    setup()
  } else if (a.startsWith('pane')) {
    pane = i
    setup(tick)
    $('panel').scrollTop = 0
  } else if (a.startsWith('zoom')) {
    zoom = i
    setup(tick)
  } else if (a.startsWith('pick')) inspect(a.slice(4))
  else if (a.startsWith('mask')) inspect(a)
  else if (a.startsWith('go')) seek(+a.slice(2))
  else if (a.startsWith('bit')) {
    zoom = 2
    setup(+a.slice(3))
    $('wave').focus({ preventScroll: true })
  } else if (a.startsWith('open')) {
    mode = modes[+a[4]]
    pane = 0
    setup(+a.split('-')[1])
  } else if (a === 'start') {
    seek(0)
    play()
  } else if (a === 'top') {
    Object.assign(cam, { yaw: 0, tilt: Math.PI / 2, zoom: 1 })
    scene()
  } else if (a === 'tri') document.querySelector('[data-tab=tri]').click()
  else if (a === 'missing') {
    zoom = 2
    setup(7375)
  } else if (a === 'fork') fork()
  else if (a.startsWith('forktick')) {
    mode = modes[+a[8]]
    pane = 1
    zoom = 2
    setup(+a.slice(10))
  } else if (a === 'compare') compare()
  else if (a === 'decode') decode()
  else if (a === 'branch' || a === 'borrow' || a === 'tbl') {
    pane = 1
    setup(
      a === 'branch'
        ? pcTick(112, run.marks.second)
        : a === 'tbl'
          ? run.rows.findIndex((r) => r[22])
          : pcTick(97, run.marks.second),
    )
  } else if (a === 'nextpc') {
    let j = run.rows.findIndex((r, i) => i > tick && r[6] !== row()[6])
    seek(j === -1 ? 0 : j)
  } else if (a === 'table') {
    modal(
      title('Endpoint 0 · SRAM words 244–248', 'A descriptor in five words') +
        '<p>The table shares the 256-word program bank with the instructions. Each 32-bit value is read least significant byte first. Only two bytes of the last word go on the wire.</p><pre>' +
        data.core[rate].prog
          .slice(244, 249)
          .map(
            ([v], j) =>
              244 +
              j +
              '    ' +
              hex(Number(v), 8) +
              '    ' +
              bytes(
                hex(Number(v), 8)
                  .match(/../g)
                  .reverse()
                  .join('')
                  .slice(0, j === 4 ? 4 : 8),
              ),
          )
          .join('\n') +
        '</pre>' +
        (mode === 'descriptor' ? link('Jump to first read', 'tbl') : ''),
    )
  } else if (a === 'map')
    modal(
      title('Pin assignments · 50 MHz', 'Three independent interfaces') +
        '<pre>0   SD CMD      UIO0  ↔ CMD\n                OE0   → drive\n1   ARINC 429   UI1/2 ← rails A/B\n                UIO2/3 → rails A/B\n2   T-Format    UIO5  → serial TX\n                UIO6  → driver enable</pre><p>The digital boundary excludes the line drivers. Click a core for its received word and response. Use the 10 µs window to inspect individual symbols.</p>',
    )
})
document.addEventListener('input', (e) => {
  if (e.target.id === 'gap') {
    spread = e.target.value / 100
    scene()
  }
})
window.addEventListener('keydown', (e) => {
  if ($('modal').open || !data || tab === 'die' || e.target.tagName === 'INPUT') return
  if (e.key === 'ArrowRight' || e.key === 'ArrowLeft') {
    e.preventDefault()
    pause()
    seek(tick + (e.key === 'ArrowRight' ? 1 : -1) * (e.shiftKey ? run.bit || 50 : 1))
  }
  if (e.code === 'Space' && e.target.tagName !== 'BUTTON') {
    e.preventDefault()
    play()
  }
})
async function launch() {
  if (location.protocol === 'file:') document.querySelector('.kit').hidden = true
  let compressed = Uint8Array.from(atob($('data').textContent.trim()), (c) => c.charCodeAt(0))
  data = await new Response(
    new Blob([compressed]).stream().pipeThrough(new DecompressionStream('deflate')),
  ).json()
  await Promise.all(
    masks.map((s, i) => {
      let img = (textures[i] = new Image())
      img.src = s
      return img.decode()
    }),
  )
  for (let item of Object.values(data.runs)) {
    run = item
    for (let p of run.packs) cells(p)
  }
  for (let [key, rec] of Object.entries(data.eth)) {
    if ((wire32(crc32(rec.raw.slice(0, -8))) === rec.raw.slice(-8)) !== !key.endsWith('-fcs'))
      throw Error('FCS mismatch')
  }
  const route = location.hash.slice(1)
  if (['eth', 'ethernet', 'fcs', 'checked'].includes(route)) {
    tab = 'eth'
    fast = route !== 'checked'
    trial = route === 'fcs' ? 2 : 0
  } else if (tabs.includes(route)) tab = route
  crosscheck()
  $('main').hidden = false
  $('loading').hidden = true
  setup()
  new ResizeObserver(() => {
    scene()
    if (tab !== 'die') wave()
  }).observe($('stage'))
}
launch().catch((e) => {
  $('loading').hidden = false
  $('loading').textContent = 'Capture could not open. ' + e.message
  console.error(e)
})
