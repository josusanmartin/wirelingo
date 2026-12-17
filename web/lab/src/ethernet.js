// Two different programs receive the same four frames. One tick is 20 ns.
let fast = true,
  trial = 0
const kinds = ['match', 'low', 'fcs', 'type']
const cases = ['Match', 'Below threshold', 'Bad FCS', 'Wrong type']
const ethKey = () => (fast ? 'rmii-' : 'checked-') + kinds[trial]
const crc32 = (raw) => {
  let c = -1
  for (const b of raw.match(/../g)) {
    c ^= parseInt(b, 16)
    for (let j = 0; j < 8; j++) c = (c >>> 1) ^ (c & 1 ? 0xedb88320 : 0)
  }
  return ~c >>> 0
}
const wire32 = (v) => hex(v, 8).match(/../g).reverse().join('').toLowerCase()
function ethSetup(at) {
  const compare = trial === 2
  $('kicker').textContent = '02   /   Ethernet  ·  50 MHz RTL replay  ·  Core 0'
  $('title').textContent = compare
    ? 'Can a corrupt frame trigger a match?'
    : fast
      ? 'Two bits per clock. When can we act?'
      : 'What earns a reply?'
  $('settings').innerHTML = '<div class="pills" id="etherRates"></div>'
  group('etherRates', ['100 Mb/s · RMII', '10 Mb/s · Manchester'], 'phy', fast ? 0 : 1)
  group('modes', cases, 'case', trial)
  $('extra').innerHTML = link('Compare the two programs', 'ethcmp')
  $('corner').textContent = 'Logic + GDS SRAM · drag to orbit'
  $('legend').innerHTML = [
    ['pads', fast ? 'PHY input' : 'Comparator', 'amber'],
    ['line', fast ? 'Synchronizer' : 'LINE', 'blue'],
    ['core0', 'Core 0', 'mint'],
    ['cache', fast ? 'Field' : 'CRC-32', 'lilac'],
    ['bank', 'SRAM', 'mint'],
  ]
    .map(
      ([id, s, c]) =>
        '<button style="--sw:' + col[c] + '" data-act="pick' + id + '">' + s + '</button>',
    )
    .join('')
  $('foot').textContent = fast
    ? 'RMII digital input · external PHY assumed · SPI idle'
    : '10BASE-T digital model · one request at a time · SPI idle'
  group('sides', ['Story', 'Firmware', 'Frame'], 'pane', pane)
  group(
    'zooms',
    ['Full trace', fast ? '32 clocks' : '2 µs', fast ? '8 clocks' : '8 bits'],
    'zoom',
    zoom,
  )
  run = data.eth[ethKey()]
  n = run.rows.length
  steps = fast
    ? [[0], [44], [124], [139], [149], [316], [332]]
    : [[0], [50], [1010], [2770], [2931], [2969], [3426], [6321]]
  seek(at ?? (fast ? 149 : 2931))
}
function ethPanel() {
  const r = row(),
    pc = r[3],
    idx = steps.findLastIndex((s) => tick >= s[0]),
    raw = run.raw
  if (pane === 1) {
    const start = clamp(pc - 2, 0, run.prog.length - 5)
    return (
      title(
        'Core 0 · ' + run.prog.length + ' words',
        'PC ' + pc + ' &nbsp; <span class="teal mono">' + hex(r[8], 8) + '</span>',
      ) +
      run.prog
        .slice(start, start + 5)
        .map(
          (s, j) =>
            '<div class="pc ' +
            (start + j === pc ? 'on' : '') +
            '"><span>' +
            pad(start + j) +
            '</span>' +
            s.replaceAll('<', '&lt;') +
            '</div>',
        )
        .join('') +
      regs([
        ['R1', hex(r[4], 4)],
        ['R2', hex(r[5], 4)],
        [fast ? 'ISR' : 'CRC eff', hex(fast ? r[6] : r[7], 8)],
      ]) +
      '<p class="short">' +
      (r[9]
        ? 'SRAM is returning data for the reply. The bus word above is table data.'
        : 'Falling-edge snapshot. PC points to the next instruction. Repeated samples can include stalls.') +
      '</p>' +
      link('Next PC', 'ethpc')
    )
  }
  if (pane === 2)
    return (
      title('64 bytes · incoming frame', 'Inspect the bytes') +
      ethFields(raw) +
      link('Check FCS and flip bits', 'ethraw')
    )
  let [head, body] = fast
    ? [
        [
          'Before carrier',
          'The SPI loader supplies a threshold of 1,000, then leaves Core 0 alone. HIT is latched. A previous match may still be visible until the next carrier.',
        ],
        [
          'Find the delimiter',
          'An external PHY presents two bits per 20 ns clock. After the last preamble byte, the D5 delimiter ends in 11. Firmware uses a fixed offset to skip 12 address bytes.',
        ],
        [
          'Capture 16 dibits',
          'Sixteen consecutive IN instructions collect the two EtherType bytes and the two field bytes. Each byte arrives least significant pair first on RXD[1:0].',
        ],
        [
          'Start the stopwatch',
          'T139 is the last field dibit at the input. Two clocks of input synchronization and eight clocks from the last IN to the output instruction account for ten clocks on the match path.',
        ],
        [
          trial === 1
            ? '999 misses by one'
            : trial === 3
              ? 'Different EtherType'
              : trial === 2
                ? 'A hit on a damaged frame'
                : 'HIT after 200 ns',
          trial === 1
            ? 'The field falls just below 1,000. There is no rising edge on HIT for this frame.'
            : trial === 3
              ? '88 B4 differs from the programmed 88 B5. Even with a field of 2,000 the program rejects it.'
              : 'T149 is ten clocks after the last field dibit. HIT rises 167 clocks before the first FCS dibit. ' +
                (trial === 2
                  ? 'The later error cannot undo it.'
                  : 'Treat it as a speculative signal.'),
        ],
        [
          'The FCS arrives now',
          'The last four bytes carry the Ethernet checksum. The matcher has already acted. It does not validate frame integrity. Try the identical frame in the 10 Mb/s responder.',
        ],
        [
          'Carrier drops',
          'HIT retains its state until the next carrier. A nonblocking FIFO push can lose a record when full, even if HIT rose. Monitor the pin for the immediate decision.',
        ],
      ][idx]
    : [
        [
          'A different contract',
          'One core runs a stop-and-wait responder. The peer sends a request, then stays off the wire while the responder transmits.',
        ],
        [
          'Five clocks per bit',
          'A digital comparator feeds UI0. The LINE unit recovers Manchester bits. The core starts its CRC after the preamble and delimiter.',
        ],
        [
          'Filter the header',
          trial === 1
            ? 'The field is 999. The responder discards it before the end of the frame.'
            : trial === 3
              ? 'The EtherType is 88 B4. The responder rejects it before the FCS.'
              : 'The responder recognizes 88 B5 and a little-endian field of 2,000. It still needs the frame length, CRC residue and a clean ending.',
        ],
        [
          'Count through the FCS',
          'The comparator still supplies data. At 10 Mb/s four FCS bytes take 3.2 µs. Watch CRC eff in the Firmware tab.',
        ],
        [
          trial === 0
            ? 'The residue matches'
            : trial === 2
              ? 'One bit changes the residue'
              : 'Already rejected',
          trial === 0
            ? 'At T2931 the CRC is C704DD7B. Firmware checks both halves, the ending and a quiet interval before asserting BUSY.'
            : trial === 2
              ? 'At T2931 the CRC is ' +
                hex(run.rows[2931][7], 8) +
                '. It must be C704DD7B. The responder leaves both transmit pins idle.'
              : 'The filter rejected this header. No checksum decision is needed.',
        ],
        [
          trial ? 'No acceptance' : 'BUSY rises',
          trial
            ? 'BUSY stays low. The peer receives no response during the recorded window.'
            : 'The request passed. BUSY marks acceptance, while the transmitter waits for a quiet interval.',
        ],
        [
          trial ? 'Transmit pair stays idle' : 'Reply after 9.617 µs',
          trial
            ? 'Neither TD pin drives a pulse. Compare the bad-FCS case with the cut-through matcher.'
            : 'The pair starts at T3426. The reply uses 88 B6 and echoes the field. Its 40 ns and 60 ns half-cells together carry one bit in 100 ns.',
        ],
        [
          'Return to idle',
          trial
            ? 'No response was emitted in this capture.'
            : 'The verifier decodes the transmitted Manchester waveform and checks all 64 bytes, including the new FCS.',
        ],
      ][idx]
  return (
    title(
      'Step ' +
        pad(idx + 1) +
        ' / ' +
        pad(steps.length) +
        ' · ' +
        (fast ? 'Cut-through' : 'Checked reply'),
      head,
    ) +
    (fast
      ? stats(
          ['RXD', r[0].toString(2).padStart(2, '0'), 'orange'],
          ['CRS_DV', r[1], 'violet'],
          ['HIT', r[2]],
        )
      : stats(
          ['RXP', r[0], 'orange'],
          ['BUSY', r[1], 'violet'],
          ['TD pair', r[2].toString(2).padStart(2, '0')],
        )) +
    '<p>' +
    body +
    '</p><div class="seq">' +
    steps.map(([s], j) => btn(pad(j + 1), 'go' + s, j === idx, 'Tick ' + s)).join('') +
    '</div><div class="row">' +
    link('From start', 'start') +
    link('Change one bit', 'ethraw') +
    '</div>'
  )
}
function ethFields(raw) {
  return [
    [0, 6, 'Destination'],
    [6, 12, 'Source'],
    [12, 14, 'EtherType'],
    [14, 16, 'Field · LE'],
    [16, 60, 'Rest of data'],
    [60, 64, 'FCS'],
  ]
    .map(
      ([a, b, l]) =>
        '<button class="row listrow" data-act="byte' +
        a +
        '">' +
        l +
        ' <b style="float:right">' +
        (a === 16 ? '44 bytes' : bytes(raw.slice(2 * a, 2 * b))) +
        '</b></button>',
    )
    .join('')
}
function ethCompare() {
  modal(
    title('Same 64 bytes · two firmware contracts', 'What did the core know at the time?') +
      '<p>At 100 Mb/s a digital PHY delivers two bits per clock. The fixed-offset matcher raises UO3 on the header alone. At 10 Mb/s the LINE unit handles Manchester coding, and the responder checks the complete request before replying.</p>' +
      '<table class="results"><tr><th>Request</th><th>RMII · 100 Mb/s</th><th>Checked · 10 Mb/s</th></tr>' +
      cases
        .map(
          (s, i) =>
            '<tr class="' +
            (trial === i ? 'active' : '') +
            '"><td>' +
            s +
            '</td><td>' +
            btn(data.eth['rmii-' + kinds[i]].hit.length ? 'HIT ↑' : 'No rise', 'jumpR' + i) +
            '</td><td>' +
            btn(data.eth['checked-' + kinds[i]].reply ? 'Reply' : 'Silent', 'jumpC' + i) +
            '</td></tr>',
        )
        .join('') +
      '</table>' +
      '<p>Click any result. The corrupted request changes only one bit in the last FCS byte. Its first 60 bytes match the accepted frame. A speculative match can start reversible work. Wait for integrity checks before committing a side effect.</p><p class="short">Two separate RTL simulations. The RMII matcher assumes an external PHY, a fixed untagged header and a synchronous input. It implements neither a full MAC nor a 100 Mb/s responder.</p>',
  )
}
function ethRaw() {
  let raw = run.raw
  modal(
    title('Ethernet · computed in this browser', 'Flip a bit after the decision') +
      '<p>Frame offsets are zero-based. Change a field or the final FCS byte. The model applies the fixed header test and recomputes CRC-32. The recorded waveforms stay unchanged.</p><pre id="hexdump"></pre><div class="actions"><button id="flipField">Flip field bit 10</button><button id="flipFcs">Flip FCS bit 24</button><button id="repair">Recompute FCS</button><button id="original">Reset</button></div><div id="verdict"></div>' +
      '<p class="short">Frame-level prediction only. Assumes this length, proper framing, line timing and quiet bus. No RTL is executed by these buttons.</p>' +
      (run.reply
        ? '<h3>Recorded reply · original case</h3><pre>' +
          run.reply.match(/.{32}/g).map(bytes).join('\n') +
          '</pre>'
        : ''),
  )
  function refresh() {
    $('hexdump').textContent = raw
      .match(/.{32}/g)
      .map((s, i) => hex(i * 16) + '   ' + bytes(s))
      .join('\n')
    let field = parseInt(raw.slice(30, 32) + raw.slice(28, 30), 16),
      ok = raw.slice(24, 28) === '88b5' && field >= 1000,
      valid = wire32(crc32(raw.slice(0, -8))) === raw.slice(-8)
    $('verdict').innerHTML =
      regs([
        ['Field', field],
        ['Header', ok ? 'HIT' : 'Miss'],
        ['FCS', valid ? 'Valid' : 'Invalid'],
      ]) +
      '<p>Predicted checked response &nbsp; <strong class="teal">' +
      (ok && valid ? 'Reply' : 'Silent') +
      '</strong></p>'
  }
  function flip(i, k) {
    raw =
      raw.slice(0, i) + hex(parseInt(raw.slice(i, i + 2), 16) ^ k).toLowerCase() + raw.slice(i + 2)
    refresh()
  }
  $('flipField').onclick = () => flip(30, 4)
  $('flipFcs').onclick = () => flip(126, 1)
  $('repair').onclick = () => {
    raw = raw.slice(0, -8) + wire32(crc32(raw.slice(0, -8)))
    refresh()
  }
  $('original').onclick = () => {
    raw = run.raw
    refresh()
  }
  refresh()
}
function ethInspect(id) {
  if (id === 'core1' || id === 'core2') {
    modal(
      title('Core ' + id.slice(-1), 'Unused in this capture') +
        '<p>Only Core 0 runs the Ethernet firmware. The other two cores and their SRAM banks remain available.</p>' +
        link('See three cores', 'tri'),
    )
    return
  }
  let r = row()
  let [name, body] = {
    pads: fast
      ? [
          'External PHY',
          'UIO0 and UIO1 carry the two data bits. UIO4 carries CRS_DV. The testbench changes its digital PHY values on falling edges.',
        ]
      : [
          'Digital line boundary',
          'UI0 receives the comparator signal. UIO5 and UIO6 carry the transmit pair. This simulation excludes magnetics, cables and analog circuitry.',
        ],
    line: fast
      ? [
          'Two clocks of synchronization',
          'The matcher uses ordinary digital inputs. It bypasses the shared LINE engine and samples two bits per instruction.',
        ]
      : [
          'Manchester clock recovery',
          'LINE decodes Manchester and supplies bits to the core. The transmit pair alternates 40 ns and 60 ns half-cells at the nominal 50 MHz clock.',
        ],
    core0: [
      'One active core',
      'The SPI host loads firmware and configuration before this trace. The other cores are unused. Inspect the program at T' +
        tick +
        '.',
    ],
    bank: [
      'Private SRAM',
      'The program occupies ' +
        run.prog.length +
        ' of 256 words. ' +
        (fast
          ? 'A fixed delay skips the MAC addresses.'
          : 'The reply template shares the instruction bank. Table reads temporarily put data on the instruction bus.'),
    ],
    cache: fast
      ? [
          'What triggers HIT?',
          'The fixed EtherType is 88 B5, followed by a little-endian 16-bit field. The threshold comes from the host and is 1,000 for these frames.',
        ]
      : [
          'CRC-32',
          'The CRC unit sees each incoming bit, including FCS. The full register at this cursor is ' +
            hex(r[7], 8) +
            '. The expected internal residue is C704DD7B.',
        ],
  }[id] || ['Spare cores', 'The Ethernet experiments run on Core 0.']
  modal(
    title('Core 0 · ' + (fast ? 'RMII' : '10BASE-T'), name) +
      '<p>' +
      body +
      '</p>' +
      link('Firmware', 'pane1'),
  )
}
