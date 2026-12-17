"""Run against file:/// or a private preview in Chromium, with Playwright installed."""

import os, sys
from pathlib import Path
from playwright.sync_api import sync_playwright

target = sys.argv[1]
url = target if "://" in target else (Path(target) / "index.html").resolve().as_uri()
with sync_playwright() as pw:
    b = pw.chromium.launch(
        executable_path=os.environ.get("BROWSER_BIN"), args=["--no-proxy-server"]
    )
    p = b.new_page(viewport=dict(width=1366, height=768))
    errors = []
    requests = []
    p.on("pageerror", lambda e: errors.append(str(e)))
    p.on("request", lambda req: requests.append(req.url))
    p.set_default_timeout(15000)
    p.goto(url)
    p.wait_for_selector("#main")
    ev = p.evaluate

    def click(selector):
        p.locator(selector).first.click()

    def action(name):
        click('[data-act="' + name + '"]')

    def tab(name):
        click('[data-tab="' + name + '"]')

    def check(expr):
        assert ev(expr), expr

    check("crosscheck()===18 && tick===712 && row()[6]===112")
    # Compare projected macro outlines after a camera change across all tabs.
    check("data.geo.bankIds.join()==='0,2,1'")
    ev("()=>{cam.yaw=-.17;cam.tilt=.88;scene()}")
    banks = "hit.filter(t=>t.id.startsWith('sram'))"
    original = ev(banks)
    assert len(original) == 3
    for view in ["eth", "tri", "die", "usb"]:
        tab(view)
        assert ev(banks) == original, view
        if view != "die":
            for bank in original:
                ev("id=>inspect(id)", bank["id"])
                assert "Word addresses" in p.inner_text("#detail")
                click("#close")
    click("#home")
    action("fork")
    assert "T714" in p.inner_text("#detail")
    action("forktick1-714")
    check('mode==="ack" && row()[6]===115 && (row()[19]&65535)===0x5a16')
    action("pane0")
    action("mode0")
    action("branch")
    click("#after")
    check("row()[6]===114")
    action("borrow")
    check("row()[6]===97 && (row()[18]&65535)===0x5afa")
    action("nextpc")
    check("row()[6]===98")
    action("lab")
    click("#drop")
    click("#flip")
    click("#fault")
    click("#ack")
    click("#ack")
    check("historyRows.map(x=>x.reply).join('/')==='4B165A7014/C305A53D64//C305A53D64'")
    click("#restart")
    p.fill("#ui", "FF")
    click("#drop")
    check("historyRows.length===0")
    p.fill("#ui", "00")
    p.fill("#virt", "00")
    click("#drop")
    check("sandbox.r1===65535")
    click("#close")
    action("compare")
    click("#detail .results button")
    check("pane===0")
    action("decode")
    click("#detail .bits button")
    check("zoom===2")
    for rate in (0, 1):
        action("rate" + str(rate))
        for m in range(4):
            action("mode" + str(m))
            if m == 3:
                action("table")
                action("tbl")
                check("row()[22]===1")
            check("run.packs.every(p=>cells(p).length*run.bit===p.b-p.a)")
            ev(
                """()=>{for(let i of [0,1,2]){pane=i;zoom=i;setup();for(let s of steps)seek(s[0]);seek(n-1)}}"""
            )
            if m == 1:
                action("pane0")
                action("fork")
                click("#close")
            if m == 2:
                check("run.packs[0].bad")
            if m == 3:
                action("pane0")
    click("#play")
    p.wait_for_timeout(300)
    click("#play")
    check("tick>0&&!playing")
    click("#evidence")
    with p.expect_download() as down:
        action("save")
    assert down.value.suggested_filename.endswith(".json")
    click("#close")
    tab("eth")
    check("fast && tick===149 && row()[2]===1")
    action("case2")
    action("ethraw")
    assert "Invalid" in p.inner_text("#verdict")
    click("#flipFcs")
    assert "Valid" in p.inner_text("#verdict")
    click("#flipField")
    click("#repair")
    assert "Miss" in p.inner_text("#verdict")
    click("#close")
    action("ethcmp")
    action("jumpC2")
    check("!fast && row()[7]===0xae083d95 && run.tx.length===0")
    for speed in (0, 1):
        action("phy" + str(speed))
        for case in range(4):
            action("case" + str(case))
            action("pane1")
            action("ethpc")
            action("pane2")
            action("byte60")
            action("pane0")
            action("zoom0")
            ev("()=>{for(let [t] of steps) seek(t)}")
    tab("tri")
    for i in range(3):
        action("mode" + str(i))
        for j in range(3):
            action("pane" + str(j))
            action("pickcore" + str(j))
            click("#close")
        action("zoom2")
        click("#jump")
    tab("die")
    p.locator("#gap").fill("10")
    check("spread===.1")
    action("top")
    check("""footprint().banks.every(({x,y,id})=>{
      const b=$('chip').getBoundingClientRect()
      const [u,v]=projection(x,y,26)
      return locate(b.left+u,b.top+v)==='sram'+id
    })""")
    action("pane2")
    assert "uio_in[1]" in p.inner_text("#panel")
    for i in range(4):
        action("mode" + str(i))
    tab("usb")
    for w in (390, 768, 900, 1366, 1600):
        p.set_viewport_size(dict(width=w, height=844))
        for name in ("eth", "tri", "die", "usb"):
            tab(name)
            check("document.documentElement.scrollWidth<=innerWidth")
        action("lab")
        click("#drop")
        check(
            "document.querySelector('#modal').scrollWidth<=document.querySelector('#modal').clientWidth+1"
        )
        click("#close")
    check("!playing")
    assert not errors, errors
    assert len([r for r in requests if not r.startswith(("data:", "blob:"))]) == 1, len(
        requests
    )
    requests.clear()
    click('[data-page="workbench"]')
    p.wait_for_selector("#shorten")
    assert "received A5" in p.inner_text("#result")
    assert "Auto-run" in p.inner_text("#run-note")
    click("#compile")
    assert "Run #1" in p.inner_text("#run-note")
    assert "6,000 cycles" in p.inner_text("#run-note")
    p.press("#source", "Control+Enter")
    assert "Run #2" in p.inner_text("#run-note")
    assert "received A5" in p.inner_text("#run-note")
    check("document.querySelectorAll('.tok-op').length===4")
    check("layer.children.length===source.value.split('\\n').length")
    p.locator("#cursor").fill("0")
    check("activeLine===18 && txCore.pc[0]===0")
    p.locator("#cursor").fill("833")
    check("activeLine===21 && txCore.pc[833]===2")
    click('[data-layout="stack"]')
    check("get('panes').classList.contains('stacked')")
    click('[data-layout="split"]')
    click("#shorten")
    check("document.querySelectorAll('.listing.changed').length===1")
    assert "received FC" in p.inner_text("#result")
    assert "mismatch" in p.inner_text("#run-note")
    check("get('run-note').dataset.kind==='warning'")
    p.select_option("#recipes", "spi_master")
    click("#compile")
    assert "Assembly #1" in p.inner_text("#run-note")
    assert "no simulation" in p.inner_text("#run-note")
    p.select_option("#recipes", "uart_tx")
    assert "mismatch" in p.inner_text("#run-note")
    click("#restore")
    check(
        "recipes.every((r,i)=>{choose(i);return JSON.stringify(r.words)===JSON.stringify(assembled)})"
    )
    ev("()=>{source.scrollTop=99999;source.scrollLeft=99999;sync()}")
    check(
        "source.scrollTop>0 && layer.scrollTop===source.scrollTop && gutter.scrollTop===source.scrollTop && layer.scrollLeft===source.scrollLeft"
    )
    for w in (360, 768, 980, 1440):
        p.set_viewport_size(dict(width=w, height=844))
        check("document.documentElement.scrollWidth<=innerWidth")
    p.fill("#source", "; <b>literal</b>\nnop")
    check("!layer.querySelector('b') && !assembled && !trace && get('hex').disabled")
    p.press("#source", "Control+Enter")
    check("assembled.length===1 && !get('hex').disabled")
    p.fill("#source", "unknown_instruction")
    click("#compile")
    check("layer.children[0].classList.contains('err-line')")
    assert p.is_disabled("#hex") and "failed" in p.inner_text("#state")
    assert "Assembly failed" in p.inner_text("#run-note")
    with p.expect_download() as down:
        click("#agent")
    assert "Example index" in down.value.path().read_text()
    assert not errors, errors
    assert len([r for r in requests if not r.startswith(("data:", "blob:"))]) == 1, len(
        requests
    )
    requests.clear()
    click('[data-page="guide"]')
    p.wait_for_selector(".booknav")
    assert p.locator("article table tr").count() == 11
    click('a[href="#3-load-and-run-a-minimal-model"]')
    assert p.locator("article pre").count() == 3
    assert not errors, errors
    assert len([r for r in requests if not r.startswith(("data:", "blob:"))]) == 1, (
        requests
    )
    print(
        "PASS. 16 USB/Ethernet records, sandbox, 3 epochs, GDS, 5 widths, 10 programs and live UART mutation."
    )
    b.close()
