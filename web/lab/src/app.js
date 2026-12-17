const modes = ['loss', 'ack', 'crc', 'descriptor'],
  tabs = ['usb', 'tri', 'die']
function physical() {
  let g = data.geo
  if (pane === 0)
    return (
      title('Layout · top cell', 'Separate the masks') +
      '<p>Drag to orbit the routed tile. The stack uses actual XY geometry from three top-level GDS layers. Height and color are illustrative.</p><label class="cap" for="gap">Layer separation</label><input id="gap" class="slider" type="range" min="0" max="100" value="' +
      Math.round(spread * 100) +
      '">' +
      g.layers
        .map(
          ([k, n], i) =>
            '<button class="listrow ' +
            (layer == i ? 'on' : '') +
            '" data-act="mask' +
            i +
            '"><b>' +
            k +
            '/0</b> ' +
            n.toLocaleString('en-US') +
            ' polygons</button>',
        )
        .join('') +
      link('Top view', 'top')
    )
  if (pane === 1)
    return (
      title('SRAM macro extents', 'Three private banks') +
      '<p>The three memories occupy the same strip along the lower edge. Each holds 256 instructions or data words of 32 bits.</p>' +
      g.banks
        .map(
          ([[x, y], [u, v]], i) =>
            '<button class="listrow" data-act="picksram' +
            g.bankIds[i] +
            '"><b>SRAM ' +
            g.bankIds[i] +
            '</b> ' +
            x.toFixed(2) +
            ' – ' +
            u.toFixed(2) +
            ' µm</button>',
        )
        .join('') +
      '<p class="short">X coordinates from the macro bounding boxes. The colored masks omit internal cell polygons.</p>'
    )
  return (
    title('Layer 50 labels', 'Find the USB interface') +
    '<p>All six input, output and enable labels lie on the top edge of the tile. These are tile connections, upstream of the pad ring.</p>' +
    Object.entries(g.labels)
      .filter(([s]) => /^uio.*[01]\]$/.test(s))
      .map(
        ([s, [x, y]]) =>
          '<div class="mono listrow">' +
          s +
          ' &nbsp; ' +
          x.toFixed(2) +
          ', ' +
          y.toFixed(2) +
          '</div>',
      )
      .join('') +
    cap('X, Y in µm · bottom-left origin')
  )
}
function legend() {
  let items =
    tab === 'usb'
      ? [
          ['pads', 'Bus', 'amber'],
          ['line', 'LINE', 'blue'],
          ['core0', 'USB', 'mint'],
          ['core1', 'Source', 'lilac'],
          ['cache', mode === 'descriptor' ? 'Table' : 'R1', 'amber'],
        ]
      : tab === 'tri'
        ? [
            ['core0', 'SD CMD', 'mint'],
            ['core1', 'ARINC 429', 'lilac'],
            ['core2', 'T-Format', 'amber'],
          ]
        : [
            ['mask0', '10/0', 'amber'],
            ['mask1', '30/0', 'mint'],
            ['mask2', '50/0', 'lilac'],
          ]
  $('legend').innerHTML = items
    .map(
      ([id, s, c]) =>
        '<button style="--sw:' + col[c] + '" data-act="pick' + id + '">' + s + '</button>',
    )
    .join('')
}
function setup(at) {
  pause()
  hot = picked = ''
  let usb = tab === 'usb',
    tri = tab === 'tri',
    die = tab === 'die',
    idx = tabs.indexOf(tab)
  document
    .querySelectorAll('nav button')
    .forEach((e) => e.classList.toggle('on', e.dataset.tab === tab))
  $('wave').classList.toggle('seven', tri)
  $('scope').hidden = die
  $('physical').hidden = !die
  if (tab === 'eth') {
    ethSetup(at)
    return
  }
  $('kicker').textContent = [
    '01   /   USB  ·  48 MHz RTL replay',
    '03   /   Parallel I/O  ·  50 MHz RTL replay',
    '04   /   Physical design  ·  8 × 4 tile',
  ][idx]
  $('title').textContent = [
    [
      'What if the ACK never arrives?',
      'What changes after an ACK?',
      'What if one token bit flips?',
      'How do 18 bytes fit in 8?',
    ][modes.indexOf(mode)],
    'Three protocols on one clock',
    'Inside the routed silicon',
  ][idx]
  $('settings').innerHTML = usb
    ? '<div class="pills" id="rates"></div>'
    : tri
      ? '<span class="mono">622 words · 3 banks</span>'
      : '<span class="mono">1,724.16 × 710.64 µm</span>'
  if (usb) group('rates', ['12 Mb/s', '1.5 Mb/s'], 'rate', rate === 'full' ? 0 : 1)
  $('corner').textContent = (die ? 'GDS layers' : 'Logic + GDS SRAM') + '  ·  drag to orbit'
  $('extra').innerHTML = usb
    ? '<button class="quiet" data-act="lab">Try your own inputs</button>' +
      link(
        mode === 'descriptor' ? 'Descriptor bytes' : 'Compare outcomes',
        mode === 'descriptor' ? 'table' : 'compare',
      )
    : tri
      ? link('Pin map', 'map')
      : link('Top view', 'top')
  group(
    'modes',
    usb
      ? ['Drop ACK', 'Send ACK', 'Bad CRC5', 'Descriptor']
      : tri
        ? ['06 · Accept', '07 · Faults', '08 · Readback']
        : ['Stack', '10/0', '30/0', '50/0'],
    'mode',
    usb ? modes.indexOf(mode) : tri ? epoch - 6 : layer === 'all' ? 0 : +layer + 1,
  )
  group(
    'sides',
    usb
      ? ['Story', 'Firmware', 'Registers']
      : tri
        ? ['Story', 'Pins', 'Replies']
        : ['Layers', 'SRAM', 'Ports'],
    'pane',
    pane,
  )
  $('foot').textContent = die
    ? 'Top-level polygons · illustrative Z scale'
    : tri
      ? 'Digital pin events · aligned profiles · epoch ' + epoch
      : 'Digital simulation · 20.834 ns / tick · SPI idle'
  legend()
  if (die) {
    $('physical').innerHTML = [
      [
        'Top-level geometry',
        '62,978 polygons',
        'Three selected layer / datatype pairs. Cell interiors omitted.',
      ],
      ['Instruction storage', '3 × 256 × 32 bits', 'Each core fetches from a dedicated bank.'],
      [
        'GDS fingerprint',
        data.geo.sha.slice(0, 14) + '…',
        'The Evidence panel contains the file digest.',
      ],
    ]
      .map(([k, v, s]) => '<div>' + cap(k) + '<b>' + v + '</b><p>' + s + '</p></div>')
      .join('')
    panel()
    scene()
    return
  }
  run = usb ? data.runs[rate + '-' + mode] : data.triad[epoch]
  n = usb ? run.rows.length : run.n
  steps = usb ? chapters() : [[0], [840], [1995], [2500], [7000], [16000], [19000], [31000]]
  group(
    'zooms',
    usb ? ['Full trace', 'Packet', '16 bits'] : ['Full trace', '100 µs', '10 µs'],
    'zoom',
    zoom,
  )
  seek(
    at ??
      (usb
        ? mode === 'descriptor'
          ? run.packs[4].a
          : mode === 'crc'
            ? run.packs[0].b
            : pcTick(112, run.marks.second)
        : [2500, 7375, 20000][epoch - 6]),
  )
}
function panel() {
  let s =
    tab === 'eth'
      ? ethPanel()
      : tab === 'usb'
        ? usbPanel()
        : tab === 'tri'
          ? triPanel()
          : physical()
  if ($('panel').cache !== s) {
    $('panel').innerHTML = s
    $('panel').cache = s
  }
}
function seek(x) {
  tick = clamp(Math.round(x), 0, n - 1)
  panel()
  scene()
  wave()
}
function inspect(id) {
  if (id.startsWith('sram')) {
    pause()
    const i = Number(id.slice(-1)),
      g = data.geo,
      [[x, y], [u, v]] = g.banks[g.bankIds.indexOf(i)]
    const size = programWords()[i]
    const usage =
      tab === 'die'
        ? '256 × 32 bits'
        : size
          ? size + ' of 256 words used'
          : 'Unused in this capture'
    modal(
      title('Instruction SRAM · Core ' + i, 'Bank ' + i + ' · ' + usage) +
        '<p>Each core owns a 1 KiB bank for firmware and data. The fill bar shows the program footprint, independent of the current instruction or bus activity.</p>' +
        '<pre>Word addresses  0x' +
        hex(i * 256, 3) +
        ' – 0x' +
        hex(i * 256 + 255, 3) +
        '\nX   ' +
        x.toFixed(2) +
        ' – ' +
        u.toFixed(2) +
        ' µm\nY   ' +
        y.toFixed(3) +
        ' – ' +
        v.toFixed(3) +
        ' µm</pre>' +
        '<p>Macro bounds come from the released GDS. Logic blocks and paths are schematic.</p>',
    )
    return
  }
  if (tab === 'die') {
    layer = id.slice(-1)
    pane = 0
    setup()
    return
  }
  pause()
  picked = id
  scene()
  if (tab === 'eth') {
    ethInspect(id)
    return
  }
  if (tab === 'tri') {
    triInfo(+id.slice(-1))
    return
  }
  let r = row(),
    pr = data.core[rate],
    dp = rate === 'full' ? 1 : 0
  const details = {
    pads: [
      'Who drives the bus?',
      'UIO' +
        dp +
        ' is D+ and UIO' +
        (1 - dp) +
        ' is D− in this run. The firmware defines DP and DM as the first and second LINE pins. The testbench holds the idle line at J. Each output enable covers both pins. We check for simultaneous drive on every captured tick.',
      regs([
        ['Host OE', r[2] & 3],
        ['Chip OE', r[1] & 3],
        ['Line', ['SE0', 'K', 'J', 'SE1'][r[0] & 3]],
      ]),
    ],
    line: [
      'From transitions to bits',
      'The shared LINE unit handles NRZI and bit stuffing. A change from J to K or K to J carries a zero. A held state carries a one. After six consecutive ones, a stuffed zero forces a transition. Select a bit to put it under the scope cursor.',
      link('Inspect nearest packet', 'decode'),
    ],
    core0: [
      'Protocol in firmware',
      'Core 0 filters tokens, chooses the data PID and moves bits through the LINE unit. The control endpoint also reads its descriptor table from instruction memory. Inspect the PC and step one clock at a time.',
      link('Open firmware', 'pane1'),
    ],
    core1: [
      'Six instructions supply the second byte',
      'Core 1 owns virtual pins V[7:0]. It writes A5, waits for UI4 on logical pin 20, then writes 5A and halts. No external loopback is involved.',
      '<pre>' +
        pr.source
          .map((v, i) => (r[12] === 256 + i ? '→ ' : '  ') + (256 + i) + '    ' + v[1])
          .join('\n') +
        '</pre>' +
        cap('V = ' + hex(r[4] >>> 24) + ' · ' + (r[13] ? 'halted' : 'PC ' + r[12])),
    ],
    core2: [
      'A spare core',
      'This capture starts only cores 0 and 1. Switch to the three-core capture to see the same architecture working on three independent protocols.',
      link('Three cores', 'tri'),
    ],
    cache: [
      'Why store the complement?',
      'The low report byte uses only five bits. Its upper three bits are always zero, so the inverted 16-bit report can never be zero. Firmware uses zero for “empty” without allocating another flag.',
      '<pre>05 A5  →  A505  →  ~A505  →  5AFA\n16 5A  →  5A16  →  ~5A16  →  A5E9</pre>' +
        link('See the branch', 'branch'),
    ],
    bank: [
      'Code and data share one bank',
      'A table read briefly borrows the instruction bus. In the control read, five words at addresses 244 through 248 supply the 18 descriptor bytes.',
      link('Inspect table', 'table'),
    ],
  }
  if (id === 'cache' && mode === 'descriptor') id = 'bank'
  const [h, s, m] = details[id]
  modal(title('USB  ·  tick ' + tick, h) + '<p>' + s + '</p>' + m)
}
function triInfo(i) {
  const a = run.arinc_429,
    t = run.tamagawa,
    s = run.sd_cmd
  let [h, text, inhex, out] = [
    [
      'SD command line',
      'Core 0 uses 241 words. UIO0 is a bidirectional CMD wire. Watch its output enable to distinguish the card response from the host command.',
      s.obs_cmd_hex,
      s.resp_hex,
    ],
    [
      'ARINC 429',
      'Core 1 uses 154 words. Two digital rails encode data followed by a NULL interval. The decoder sampled ' +
        a.rx_sampled_ones +
        ' ones. ' +
        (epoch === 7
          ? 'Bit 14 lost its NULL interval despite odd parity.'
          : 'The decoded reply data is ' + a.tx_decoded_data_hex + '.'),
      a.rx_hex,
      a.tx_hex,
    ],
    [
      'Tamagawa T-Format',
      'Core 2 uses 227 words. UIO6 enables the driver and UIO5 carries 2.5 Mbaud serial data. Each 8N1 character occupies 4 µs at nominal speed.',
      t.req_hex,
      t.resp_hex,
    ],
  ][i]
  modal(
    title('Aligned · epoch ' + epoch + ' · core ' + i, h) +
      '<p>' +
      text +
      '</p><pre>RX    ' +
      (inhex || '—') +
      '\nTX    ' +
      (out || 'silent') +
      '</pre>' +
      link('Pin map', 'map'),
  )
}
