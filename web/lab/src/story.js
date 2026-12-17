const pcTick = (pc, start = 0) => run.rows.findIndex((v, i) => i >= start && v[6] === pc)
function chapters() {
  let p = run.packs,
    m = run.marks
  if (mode === 'descriptor')
    return [
      [
        0,
        'Ask for the device descriptor',
        'The device already has address 7. A SETUP token selects endpoint 0. The host asks for 18 bytes with GET_DESCRIPTOR.',
      ],
      [
        p[1].a,
        'Read the request',
        'Read the bytes after the DATA0 PID. 80 06 selects GET_DESCRIPTOR. The little-endian length is 12 00, or 18 bytes. The device acknowledges the request.',
      ],
      [
        p[3].a,
        'First eight bytes',
        'Core 0 reads two 32-bit words from its program SRAM. The first DATA1 payload begins 12 01. Its last byte, 08, advertises the EP0 packet size.',
      ],
      [
        p[6].a,
        'The next eight bytes',
        'After ACK the PID changes to DATA0. Bytes 09 12 and 34 56 encode vendor 1209 and product 5634 in little-endian order.',
      ],
      [
        p[9].a,
        'Two bytes remain',
        'The last DATA1 contains 00 01. Together the three replies carry all 18 bytes. The host acknowledges the final data packet.',
      ],
      [
        p[12].a,
        'Reverse direction for status',
        'The host sends OUT and an empty DATA1. The device replies ACK. This completes one control read.',
      ],
    ]
  let bad = mode === 'crc',
    lost = mode === 'loss',
    second = pcTick(112, m.second),
    first = p[1],
    toggle = pcTick(130, m.second)
  return [
    [
      0,
      bad ? 'A one-bit error' : 'Poll endpoint 1',
      bad
        ? 'The host changes the final token byte from D8 to D0. Address 7 and endpoint 1 survive. The CRC5 field changes by one bit.'
        : 'The host asks address 7 for an interrupt report. UI[4:0] supplies 05. Core 1 supplies A5 through eight internal virtual pins.',
    ],
    [
      bad ? p[0].b : first.a,
      bad ? 'No response on the bus' : 'Sample once',
      bad
        ? 'The endpoint filter compares the whole token, including CRC5. No device drive appears before the next IN. A corrupt token gets silence.'
        : 'With R1 empty the firmware samples the pins. It stores the complement, 5AFA, and sends DATA0 with 05 A5 and the two CRC bytes 3D 64.',
    ],
    ...(bad
      ? []
      : [
          [
            first.b,
            lost ? 'Withhold the ACK' : 'Acknowledge DATA0',
            lost
              ? 'The host lets the ACK slot pass in silence. The device keeps 5AFA in R1. It still owes the host DATA0.'
              : 'The host sends D2. After validating the handshake the firmware advances the toggle and clears R1, releasing the saved report.',
          ],
        ]),
    [
      m.change,
      'Change both sources',
      'The testbench changes UI from 05 to 16. UI4 wakes Core 1, which changes the virtual byte from A5 to 5A and halts. The SPI control port stays idle.',
    ],
    [
      second,
      lost ? 'Same report, new inputs' : 'Take a fresh sample',
      lost
        ? 'R1 still holds 5AFA. At PC 112 the branch skips the pin read at 113. The host gets 05 A5 again, including the original CRC.'
        : bad
          ? 'The new IN passes the filter. No report was held, so Core 0 samples 16 5A and sends DATA0.'
          : 'The first ACK cleared R1. This time PC 112 falls through to 113. The host gets the new bytes 16 5A in DATA1.',
    ],
    [
      toggle,
      'Commit on ACK',
      'At PC 130 the firmware toggles F_T1. PC 131 clears R1. Step forward two clocks to see both changes.',
    ],
    [
      m.third,
      'Poll once more',
      lost
        ? 'Only now does the host receive 16 5A as DATA1. The pending report survived both a missing ACK and a change at its source.'
        : 'The next IN gets 16 5A again with the opposite data PID. A successful ACK advances the toggle even if the payload stays constant.',
    ],
  ]
}
const isTemp = (r) => r[6] >= 97 && r[6] <= 101
function usbPanel() {
  const r = row(),
    pc = r[6],
    pr = data.core[rate].prog,
    desc = mode === 'descriptor',
    temp = isTemp(r),
    cur = steps.findLastIndex((a) => a[0] <= tick)
  if (pane === 0) {
    let seq =
      '<div class="seq">' +
      steps.map(([t, l], i) => btn(pad(i + 1), 'go' + t, cur === i, l)).join('') +
      '</div>'
    let active = steps[cur],
      live = hex(r[3] & 31) + ' ' + hex(r[4] >>> 24),
      stored = temp ? r[18] & 65535 : r[7]
    return (
      title(
        'Step ' +
          pad(cur + 1) +
          ' / ' +
          pad(steps.length) +
          ' &nbsp; · &nbsp; ' +
          (desc ? 'Control read' : 'Interrupt IN'),
        active[1],
      ) +
      (desc
        ? stats(
            ['Request', '18 B'],
            ['EP0 max', '8 B', 'violet'],
            ['Reads', run.rows.slice(0, tick + 1).filter((v) => v[22]).length + ' / 5', 'orange'],
          )
        : stats(
            ['Inputs', live, 'violet'],
            [
              temp ? 'Via ISR' : 'Saved bytes',
              stored ? hex(~stored & 255) + ' ' + hex((~stored >> 8) & 255) : '—',
            ],
            ['Toggle', 'D' + ((r[5] >> 6) & 1), 'orange'],
          )) +
      '<p>' +
      active[2] +
      '</p>' +
      seq +
      '<div class="row">' +
      link('From start', 'start') +
      link(desc ? 'Inspect table' : 'Trace the branch', desc ? 'table' : 'branch') +
      '</div>' +
      (!desc && mode !== 'crc' ? link('Compare both paths, clock by clock', 'fork') : '')
    )
  }
  if (pane === 1) {
    let a = clamp(pc - 2, 0, 251),
      note = r[22]
        ? 'Table word ' + hex(r[10], 8) + ' appears on the shared instruction bus.'
        : temp
          ? 'R1 holds CRC scratch. ISR retains ' + hex(r[18] & 65535, 4) + '. PC 101 restores R1.'
          : pc === 112
            ? r[7]
              ? 'Nonzero R1 jumps to 114.'
              : 'R1 is empty. The next PC is 113.'
            : 'The highlighted PC is sampled before the next rising edge. Stalls can repeat a PC.'
    return (
      title(
        'Core 0 · program SRAM',
        'PC ' + pc + ' &nbsp; <span class="mono teal">0x' + hex(r[10], 8) + '</span>',
      ) +
      pr
        .slice(a, a + 5)
        .map(
          ([v, s], i) =>
            '<div class="pc ' +
            (a + i === pc ? 'on' : '') +
            '"><span>' +
            String(a + i).padStart(3, '0') +
            '</span>' +
            s.replaceAll('<', '&lt;') +
            '</div>',
        )
        .join('') +
      regs([
        ['R1', hex(r[7], 4)],
        ['ISR low', hex(r[18] & 65535, 4)],
        ['OSR low', hex(r[19] & 65535, 4)],
      ]) +
      '<p class="short">' +
      note +
      '</p><div class="row">' +
      link(desc ? 'Table read' : 'Borrow R1', desc ? 'tbl' : 'borrow') +
      link('Next PC', 'nextpc') +
      '</div>'
    )
  }
  return (
    title('Falling edge · tick ' + tick, 'Register snapshot') +
    regs([
      ['PC', pc],
      ['R0', hex(r[20], 4)],
      ['R1', hex(r[7], 4)],
      ['R2', hex(r[21], 4)],
      ['R3', hex(r[11], 4)],
      ['CRC eff.', hex(r[8], 4)],
      ['ISR', hex(r[18], 8)],
      ['OSR', hex(r[19], 8)],
      ['Flags', hex(r[5])],
      ['RX count', r[14]],
      ['End count', r[15]],
      ['V[7:0]', hex(r[4] >>> 24)],
    ]) +
    '<p class="short">Flags [7:5] &nbsp; SENT1 ' +
    ((r[5] >> 7) & 1) +
    ' · T1 ' +
    ((r[5] >> 6) & 1) +
    ' · configured ' +
    ((r[5] >> 5) & 1) +
    '. SENT1 tracks the immediate ACK context. R1 holds the pending report.</p>' +
    link('Export capture', 'save')
  )
}
function triPanel() {
  const o = run.sd_cmd,
    a = run.arinc_429,
    t = run.tamagawa
  if (pane === 1)
    return (
      title('50 MHz · RTL pins', 'At ' + us(tick) + ' µs') +
      regs(
        sigs
          .map(([s, k, j]) => [s, (pinsAt(k, tick) >> j) & 1])
          .concat([['CMD', pinsAt('uio_in', tick) & 1]]),
      ) +
      '<p>Drag over the pin traces. SD OE and encoder DE mark the two transmit enables. The RZ pair carries the incoming ARINC word.</p>' +
      link('Pin map', 'map')
    )
  if (pane === 2)
    return (
      title('Epoch ' + epoch + ' · decoded from pins', 'Reply bytes') +
      '<div class="mono">' +
      [
        ['SD CMD', o.resp_hex],
        ['ARINC word', a.tx_hex],
        ['T-Format', t.resp_hex],
      ]
        .map(([k, v]) => '<p>' + cap(k) + (v ? bytes(v) : 'Silent') + '</p>')
        .join('') +
      '</div><p class="short">ARINC words use the decoder’s packed notation. Only the indicated protocol profiles were exercised.</p>' +
      link('Export epoch', 'save')
    )
  const [name, story] = [
    [
      'Two transmitters, one listener',
      'At 50 µs the SD card drives CMD while the encoder enables its transmitter. Core 1 is still receiving a 320 µs return-to-zero word. Each core runs its own program.',
    ],
    [
      'Parity alone would pass',
      'The word has 17 ones, yet bit index 14 stays high through its NULL interval. Core 1 rejects it. A wrong direction bit and a bad stop bit silence the other two ports.',
    ],
    [
      'Check the retained value',
      'The next ARINC reply carries 9BD9, the value seen in epoch 6. The malformed word in epoch 7 did not replace it. This is a readback check across three epochs.',
    ],
  ][epoch - 6]
  return (
    title('Triad-Drand · aligned / #' + epoch, name) +
    stats(
      ['Replies', [o.resp_hex, a.tx_hex, t.resp_hex].filter(Boolean).length + ' / 3'],
      ['3-way overlap', (run.ov / 1000).toFixed(3) + ' µs', 'violet'],
    ) +
    '<p>' +
    story +
    '</p><p class="short">Overlap measures the intersection of the three transaction windows. Color indicates the window for each core.</p>' +
    (epoch === 7 ? link('Zoom into the missing NULL', 'missing') : link('Inspect pins', 'map'))
  )
}
