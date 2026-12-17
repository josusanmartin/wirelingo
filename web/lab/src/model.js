// EP1 transaction model. Independent reflected CRC implementations.
function checksum(v, n, poly, mask) {
  let c = mask
  for (let j = 0; j < n; j++) {
    let feedback = (c ^ v) & 1
    v >>>= 1
    c >>>= 1
    if (feedback) c ^= poly
  }
  return c ^ mask
}
function poll(state, x, y, action) {
  const bad = action === 'fault',
    ack = action === 'ack',
    input = x | (y << 8)
  let token = 135 | ((checksum(135, 11, 20, 31) ^ Number(bad)) << 11)
  let res = {
    input,
    token: '69' + hex(token & 255) + hex(token >> 8),
    action,
    reply: '',
    reuse: !!state.r1,
    d: state.d,
  }
  if (!bad) {
    if (!state.r1) state.r1 = 65535 ^ input
    let word = state.r1 ^ 65535,
      crc = checksum(word, 16, 0xa001, 65535)
    res.reply =
      (state.d ? '4B' : 'C3') + hex(word & 255) + hex(word >> 8) + hex(crc & 255) + hex(crc >> 8)
    if (ack) {
      state.r1 = 0
      state.d ^= 1
    }
  }
  return { ...res, after: state.r1, next: state.d }
}
function crosscheck() {
  let count = 0
  for (let [id, rec] of Object.entries(data.runs)) {
    if (id.endsWith('descriptor')) continue
    let st = { d: 0, r1: 0 }
    rec.packs
      .filter((q) => q.tag === 'IN')
      .forEach((q, i) => {
        let r = rec.rows[q.a],
          j = rec.packs.indexOf(q)
        if (r[7] !== st.r1 || ((r[5] >> 6) & 1) !== st.d) throw Error('Mismatch at IN ' + id)
        let out = poll(
          st,
          r[3] & 31,
          r[4] >>> 24,
          i === 0 && id.endsWith('loss') ? 'drop' : i === 0 && id.endsWith('crc') ? 'fault' : 'ack',
        )
        let resp = rec.packs[j + 1]
        if (
          out.token !== q.hex.toUpperCase() ||
          out.reply !== (resp?.side === 'device' ? resp.hex.toUpperCase() : '')
        )
          throw Error('Model packet mismatch ' + id)
        count++
      })
    let final = rec.rows.at(-1)
    if (final[7] !== st.r1 || st.d !== ((final[5] >> 6) & 1)) throw Error('Final state mismatch ' + id)
  }
  for (let speed of ['full', 'low']) {
    for (let [i, k] of ['loss', 'ack'].entries()) {
      let v = data.runs[speed + '-' + k],
        t = data.runs[speed + '-loss'].packs.find((p) => p.a > v.marks.second && p.side === 'device').a
      if (
        !v.packs.some((q) => q.a === t && q.side === 'device') ||
        v.rows[t + 9][6] !== 115 ||
        (v.rows[t + 9][19] & 65535) !== [0xa505, 0x5a16][i] ||
        v.rows[t + 7 - i][6] !== 112 ||
        v.rows[t + 7][6] !== 112 + i
      )
        throw Error('Branch mismatch')
    }
  }
  if (count !== 18) throw Error('Missing polls')
  return count
}
let sandbox, historyRows
function lab() {
  sandbox = { r1: 0, d: 0 }
  historyRows = []
  modal(
    title('Interactive model  ·  EP1  ·  address 7', 'Can you make a retry change?') +
      '<p>Choose two hexadecimal bytes and poll the device. Drop the first ACK, change the inputs, then poll again. Predict the reply before you click.</p>' +
      '<div class="fields"><label>UI[4:0] · 00–1F<input id="ui" value="05" maxlength="2"></label><label>V[7:0] · 00–FF<input id="virt" value="A5" maxlength="2"></label><button class="quiet" id="flip">Swap example</button></div>' +
      '<div class="actions"><button id="drop">IN · drop ACK</button><button id="ack">IN · send ACK</button><button id="fault">Bad token</button><button id="restart">Reset</button></div><div id="report" aria-live="polite"></div>' +
      '<p class="short">Live transaction model · ' +
      crosscheck() +
      '/18 captured EP1 polls match across both speeds. This model computes CRC5, CRC16, the toggle and the held report. It assumes stable inputs during each poll. It omits timing, control traffic and electrical behavior.</p>',
  )
  $('restart').onclick = lab
  $('flip').onclick = () => {
    let high = $('ui').value !== '16'
    $('ui').value = high ? '16' : '05'
    $('virt').value = high ? '5A' : 'A5'
  }
  for (let a of ['drop', 'ack', 'fault'])
    $(a).onclick = () => {
      for (let id of ['ui', 'virt']) {
        let el = $(id)
        if (!/^[0-9a-f]{1,2}$/i.test(el.value) || parseInt(el.value, 16) > (id === 'ui' ? 31 : 255)) {
          el.setCustomValidity(id === 'ui' ? 'Enter 00 to 1F.' : 'Enter 00 to FF.')
          el.reportValidity()
          el.oninput = () => el.setCustomValidity('')
          return
        }
      }
      historyRows.unshift(poll(sandbox, parseInt($('ui').value, 16), parseInt($('virt').value, 16), a))
      renderLab()
    }
  renderLab()
}
function renderLab() {
  let h = historyRows[0]
  $('report').innerHTML =
    stats(
      ['R1 now', hex(sandbox.r1, 4), 'orange'],
      ['Next PID', 'DATA' + sandbox.d],
      ['Polls', historyRows.length, 'violet'],
    ) +
    (h
      ? '<p>' +
        (h.reply
          ? (h.reuse ? 'Reused the held report. ' : 'Sampled both inputs. ') +
            (h.action === 'ack'
              ? 'ACK released R1 and flipped the toggle.'
              : 'R1 and the toggle are held for the retry.')
          : 'CRC5 rejected. The device stays silent and keeps its state.') +
        '</p><table class="results"><tr><th>Poll</th><th>Input</th><th>Token</th><th>Device · PID / bytes / CRC</th><th>ACK</th></tr>' +
        historyRows
          .slice(0, 5)
          .map(
            (r, j) =>
              '<tr class="' +
              (!j ? 'active' : '') +
              '"><td>' +
              (historyRows.length - j) +
              '</td><td>' +
              hex(r.input & 255) +
              ' ' +
              hex(r.input >> 8) +
              '</td><td>' +
              bytes(r.token) +
              '</td><td>' +
              (bytes(r.reply) || '—') +
              '</td><td>' +
              (r.action === 'ack' ? 'D2' : '—') +
              '</td></tr>',
          )
          .join('') +
        '</table>'
      : '<p>The endpoint starts configured with no pending report.</p>')
}

function fork() {
  const pair = ['loss', 'ack'].map((k) => data.runs[rate + '-' + k])
  const [d, e] = pair,
    t = d.packs.find((p) => p.a > d.marks.second && p.side === 'device').a
  const prev = d.packs.find((p) => p.a === d.marks.second)
  let table = '<table class="results split"><tr><th>SYNC +</th><th>Drop ACK</th><th>Send ACK</th></tr>'
  for (let j = 5; j <= 10; j++) {
    table +=
      '<tr class="' +
      (j === 9 ? 'active' : '') +
      '"><td>+' +
      j +
      '</td>' +
      pair
        .map((rec, k) => {
          let r = rec.rows[t + j]
          return (
            '<td>' +
            btn('PC ' + r[6] + ' · ' + hex(r[19] & 65535, 4), 'forktick' + k + '-' + (t + j)) +
            '</td>'
          )
        })
        .join('') +
      '</tr>'
  }
  modal(
    title(
      'Experiment · second IN · ' + d.bit + ' clocks / bit',
      'The wire starts before the decision',
    ) +
      '<p>Both runs start device SYNC at T' +
      t +
      ', ' +
      (t - prev.b + d.bit) +
      ' clocks after the host returns to J. While the LINE unit transmits SYNC, Core 0 can still choose the payload. Select any cell to inspect its PC and output shift register (OSR).</p>' +
      table +
      '</table><p>Each entry shows the PC in decimal and OSR[15:0] in hex. The retry takes PC 112 → 114. The acknowledged path reaches 112 one tick earlier and visits 113 to read the pins.</p><p>At <code>T' +
      (t + 9) +
      '</code> both are at PC 115. One OSR contains A505 and the other 5A16. With least significant byte first, those become <code>05 A5</code> and <code>16 5A</code>.</p>' +
      '<p class="short">Two recorded runs with matched stimulus timing. This alignment is an observation for these polls.</p>',
  )
}
