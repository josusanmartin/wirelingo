(* Comprehensive unit and expect tests for the Wirelingo Protocol DSL (wlcc). *)

open Base
open Stdio
open Wirelingo_dsl
open Wirelingo_asm

let example_path name = "../examples/" ^ name ^ ".wld"

let expect_error ~substr src =
  match Compiler.compile_string ~file:"<test>" src with
  | _ -> failwith (Printf.sprintf "expected compile error containing %S, but succeeded" substr)
  | exception Ast.Dsl_error (_, msg) ->
    if not (String.is_substring msg ~substring:substr)
    then
      failwith
        (Printf.sprintf
           "error message mismatch:\n  expected substring: %S\n  actual message:     %S"
           substr
           msg)
;;

let%expect_test "compile uart_tx.wld and verify exact parity with firmware/uart_tx.pasm" =
  let c = Compiler.compile_file (example_path "uart_tx") in
  (* Exact 32-bit machine words of firmware/uart_tx.pasm and formal/lean/Wirelingo/UartTx.lean *)
  let ref_words = [ 0x2e3a0000; 0x44380007; 0x18020001; 0x00318002 ] in
  assert (List.equal Int.equal c.asm_prog.words ref_words);
  print_string (Compiler.format_check_report c);
  let cert = Compiler.emit_cert c in
  assert cert.lean_check_cert_ok;
  assert (cert.claimed_min_ticks = 72 && cert.claimed_max_ticks = 72);
  assert (Int64.equal cert.claimed_min_clk 144L && Int64.equal cert.claimed_max_clk 144L);
  [%expect
    {|
    OK uart_tx: 4 / 256 words | clk=50 MHz | clkdiv=2+0/256 (1 tick = 40 ns)
      [PASS] start_bit      start.enter -> bit.done : [8, 8] ticks ([16, 16] clk)  req == 8 ticks
      [PASS] data_bit       bit.done -> bit.done : [8, 8] ticks ([16, 16] clk)  req == 8 ticks
      [PASS] last_bit       bit.done -> stop.enter : [8, 8] ticks ([16, 16] clk)  req == 8 ticks
      [PASS] frame          start.enter -> stop.enter : [72, 72] ticks ([144, 144] clk)  req == 72 ticks
    |}]
;;

let%expect_test "compile spi_master.wld and verify exact parity with firmware/spi_master.pasm" =
  let c = Compiler.compile_file (example_path "spi_master") in
  (* Exact 32-bit machine words of firmware/spi_master.pasm *)
  let ref_words = [ 0x180a0001; 0x140a0001 ] in
  assert (List.equal Int.equal c.asm_prog.words ref_words);
  let reassembled = Asm.assemble c.pasm ~defines:[] in
  assert (List.equal Int.equal reassembled.words ref_words);
  print_string (Compiler.format_check_report c);
  [%expect
    {|
    OK spi_master: 2 / 256 words | clk=50 MHz | clkdiv=2+0/256 (1 tick = 40 ns)
      [PASS] sck_lo         sck_low.done -> sck_high.enter : [2, 2] ticks ([4, 4] clk)  req == 2 ticks
      [PASS] sck_hi         sck_high.done -> sck_low.enter : [2, 2] ticks ([4, 4] clk)  req == 2 ticks
    |}]
;;

let%expect_test "compile ws2812.wld exact 50 MHz 20ns pulse widths" =
  let c = Compiler.compile_file (example_path "ws2812") in
  let ref_words = [ 0x18a80001; 0x04988003; 0x04980000; 0x309c1000 ] in
  assert (List.equal Int.equal c.asm_prog.words ref_words);
  print_string (Compiler.format_check_report c);
  [%expect
    {|
    OK ws2812: 4 / 256 words | clk=50 MHz | clkdiv=1+0/256 (1 tick = 20 ns)
      registers: bit->r0
      [PASS] t0h            rise.enter -> zero_lo.enter : [20, 20] ticks ([20, 20] clk)  req == 20 ticks
      [PASS] t1h            rise.enter -> bit_low.enter : [40, 40] ticks ([40, 40] clk)  req == 40 ticks
      [PASS] t0l_pre_refill zero_lo.enter -> bit_low.enter : [20, 20] ticks ([20, 20] clk)  req == 20 ticks
      [PASS] t1l            bit_low.done -> rise.enter : [22, 22] ticks ([22, 22] clk)  req == 22 ticks
      [PASS] bit_loop_post_refill bit_low.done -> bit_low.enter : [62, 62] ticks ([62, 62] clk)  req == 62 ticks
    |}]
;;

let%expect_test "compile dshot600.wld with checksum, liveness reuse, and 2-word gap synthesis" =
  let c = Compiler.compile_file (example_path "dshot600") in
  assert (List.length c.asm_prog.words = 24);
  print_string (Compiler.format_check_report c);
  [%expect
    {|
    OK dshot600: 24 / 256 words | clk=50 MHz | clkdiv=1+0/256 (1 tick = 20 ns)
      registers: last->r0, frame->r2, tmp->r1, scratch->r3
      [PASS] t0h            rise.enter -> fall0.enter : [31, 31] ticks ([31, 31] clk)  req == 31 ticks
      [PASS] t1h            rise.enter -> fall1.enter : [62, 62] ticks ([62, 62] clk)  req == 62 ticks
      [PASS] bit_period     rise.enter -> rise.enter : [83, 83] ticks ([83, 83] clk)  req == 83 ticks
      [PASS] frame_total    frame_start.enter -> frame_start.enter : [1844, 1844] ticks ([1844, 1844] clk)  req == 1844 ticks
    |}]
;;

let%test_unit "DeadlineCert accepted for uart_tx across all 4 cores and fractional divider" =
  let src =
    {|
protocol uart_tx_frac {
    clk 48 MHz;
    clkdiv 52.083;
    side_set 1 opt;
    shift_out right;
    pin tx = uo0;
    out_pins tx 1;
    side_pins tx;
}
loop {
    @point stop;
    pull block side 1 for 8 cycles;
    @point start;
    drive tx = 0 for 8 cycles;
    repeat 8 {
        @point bit;
        shift_out 1 for 8 cycles;
    }
}
@budget frame: start.enter -> stop.enter == 72 cycles;
|}
  in
  for core = 0 to 3 do
    let c = Compiler.compile_string ~core_override:(Some core) src in
    let cert = Compiler.emit_cert c in
    assert cert.lean_check_cert_ok;
    assert (cert.prog.core_idx = core);
    assert (cert.start_ev.ev_pc = (core * 256) + 1);
    assert (cert.end_ev.ev_pc = core * 256);
    assert (cert.claimed_min_ticks = 72 && cert.claimed_max_ticks = 72);
    (* 52 + 21/256 * 72: floor = 3749, ceil = 3750 — matches UartTx.lean! *)
    assert (Int64.equal cert.claimed_min_clk 3749L && Int64.equal cert.claimed_max_clk 3750L)
  done
;;

let%test_unit "long delay synthesis splits >31 cycles cleanly with and without free reg" =
  (* Case A: side_set 2 opt -> dbits=5 -> max_delay=31 -> max single step=32.
     A 100-cycle delay with a free reg synthesizes into a 2-word countdown loop! *)
  let src_loop =
    {|
protocol delay_loop {
    clk 50 MHz;
    clkdiv 1;
    side_set 2 opt;
    pin p = uo0;
    side_pins p;
}
loop {
    @point a;
    drive side 1 for 100 cycles;
    @point b;
    drive side 0 for 40 cycles;
}
@budget seg_a: a.enter -> b.enter == 100 cycles;
@budget seg_b: b.enter -> a.enter == 40 cycles;
@budget total: a.enter -> a.enter == 140 cycles;
|}
  in
  let c1 = Compiler.compile_string src_loop in
  (* 100 cycles = 2 words (ldi+jmp), 40 cycles (<= 2*32) = 2 nops -> 4 words total *)
  assert (List.length c1.asm_prog.words = 4);
  (* Case B: all 4 regs live across delay -> splits cleanly into chained nops *)
  let src_chained =
    {|
protocol delay_chained {
    clk 50 MHz;
    clkdiv 1;
    side_set 2 opt;
}
reg a = 1;
reg b = 2;
reg c = 3;
reg d = 4;
loop {
    @point start;
    delay 90 cycles side 0;
    @point end_pt;
    a += b;
    c += d;
    b += a;
    d += c;
}
@budget wait_exact: start.enter -> end_pt.enter == 90 cycles;
|}
  in
  let c2 = Compiler.compile_string src_chained in
  assert (List.length c2.budgets = 1)
;;

let%test_unit "wait, crc, pindir, emit, while, dynamic repeat, and compare lowering" =
  let src =
    {|
protocol full_features {
    clk 50 MHz;
    clkdiv 1;
    shift_out left;
    shift_in left;
    pin sda = uio0;
    pin scl = uio1;
    pin irq = ui0;
    set_pins sda 2;
    in_pins sda;
}
reg cnt;
reg val;
set_pindir sda, out;
set_pindir 0x3;
crc_init 0x1021 16 preset 1;
loop {
    @point top;
    wait_rise scl if sda == 1 timeout 100;
    if (timeout) {
        flag set 0;
    } else {
        flag clr 0;
        flag tog 1;
    }
    wait_fall scl;
    wait_edge irq;
    wait_high sda;
    wait_low scl;
    wait_flag 0 == 1 clear;
    emit 2 over 4 cycles;
    crc_feed out;
    cnt = 4;
    while (cnt != 0) {
        val = cnt;
        if (val < 3) {
            drive sda = toggle;
        }
        if (val >= 2) {
            drive scl = hiz;
        }
        cnt -= 1;
    }
    cnt = 3;
    repeat cnt {
        shift_in 1;
    }
    push iffull noblock;
    pull ifempty block;
}
|}
  in
  let c = Compiler.compile_string src in
  assert (List.length c.asm_prog.words > 10);
  assert (List.length c.asm_prog.words <= 256)
;;

let%test_unit "negative control: impossible timing budget rejected loudly" =
  let bad_uart =
    {|
protocol bad_uart {
    clk 50 MHz;
    clkdiv 2;
    side_set 1 opt;
    shift_out right;
    pin tx = uo0;
    out_pins tx 1;
    side_pins tx;
}
loop {
    @point stop;
    pull block side 1 for 8 cycles;
    @point start;
    drive tx = 0 for 8 cycles;
    repeat 8 {
        @point bit;
        shift_out 1 for 8 cycles;
    }
}
@budget impossible: start.enter -> stop.enter == 70 cycles;
|}
  in
  expect_error ~substr:"timing budget 'impossible'" bad_uart;
  expect_error ~substr:"actual [72, 72] ticks" bad_uart
;;

let%test_unit "negative control: fractional nanosecond duration rejected by timing type checker" =
  let bad_ns =
    {|
protocol bad_ns {
    clk 50 MHz;
    clkdiv 1;
    side_set 1;
}
loop {
    drive side 1 for 15 ns;
}
|}
  in
  expect_error ~substr:"timing type error" bad_ns
;;

let%test_unit "negative control: register overflow (>4 simultaneously live registers) rejected" =
  let reg_overflow =
    {|
protocol reg_overflow {
    clk 50 MHz;
    clkdiv 1;
}
reg a = 1;
reg b = 2;
reg c = 3;
reg d = 4;
reg e = 5;
loop {
    a += b;
    b += c;
    c += d;
    d += e;
    e += a;
}
|}
  in
  expect_error ~substr:"register allocation failed" reg_overflow
;;

let%test_unit "negative control: program exceeding 256-word bank limit rejected" =
  let buf = Buffer.create 4096 in
  Buffer.add_string buf "protocol too_big {\n  clk 50 MHz;\n  clkdiv 1;\n}\nloop {\n";
  for _ = 1 to 260 do
    Buffer.add_string buf "  nop;\n"
  done;
  Buffer.add_string buf "}\n";
  expect_error ~substr:"exceeds 256-word" (Buffer.contents buf)
;;

let%test_unit "negative control: mandatory side-set omitted rejected" =
  let bad_side =
    {|
protocol bad_side {
    clk 50 MHz;
    clkdiv 1;
    side_set 1;
}
loop {
    nop;
}
|}
  in
  expect_error ~substr:"side-set is mandatory" bad_side
;;

let%test_unit "negative control: unbounded loop inside @budget rejected" =
  let bad_loop =
    {|
protocol bad_loop {
    clk 50 MHz;
    clkdiv 1;
}
reg x = 1;
loop {
    @point a;
    while (pin p0) {
        nop;
    }
    @point b;
    nop;
}
@budget bound: a.enter -> b.enter <= 50 cycles;
|}
  in
  expect_error ~substr:"unbounded cycle" bad_loop
;;

let%test_unit "CLI -D define override scales dshot600 GAP and updates verified budget" =
  let c1 = Compiler.compile_file ~defines:[ "GAP", 100 ] (example_path "dshot600") in
  let ft1 = List.find_exn c1.budgets ~f:(fun b -> String.equal b.bs_name "frame_total") in
  assert (Int64.equal ft1.bs_min_ticks 1444L && Int64.equal ft1.bs_max_ticks 1444L);
  let c2 = Compiler.compile_file ~defines:[ "GAP", 4906 ] (example_path "dshot600") in
  let ft2 = List.find_exn c2.budgets ~f:(fun b -> String.equal b.bs_name "frame_total") in
  (* 6250 cycles at 50 MHz = exact 125.000 us (8.000 kHz DShot600 refresh rate) *)
  assert (Int64.equal ft2.bs_min_ticks 6250L && Int64.equal ft2.bs_max_ticks 6250L)
;;

let%test_unit "negative control: conflicting pinned registers rejected" =
  let bad_pin =
    {|
protocol bad_pin {
    clk 50 MHz;
    clkdiv 1;
}
reg a @ r0 = 1;
reg b @ r0 = 2;
loop {
    a += b;
    b += a;
}
|}
  in
  expect_error ~substr:"register pinning conflict" bad_pin
;;

let%test_unit "negative control: tampered DeadlineCert rejected by checkCert mirror" =
  let c = Compiler.compile_file (example_path "uart_tx") in
  let cert = Compiler.emit_cert c in
  assert (Result.is_ok (Cert.verify_lean_cert cert));
  (* Tightening claimedMaxClk by 1 clock must be rejected *)
  let bad_clk = { cert with claimed_max_clk = Int64.(cert.claimed_max_clk - 1L) } in
  assert (Result.is_error (Cert.verify_lean_cert bad_clk));
  (* Breaking rank decrease on node 1 must be rejected *)
  let bad_nodes =
    List.mapi cert.nodes ~f:(fun i n -> if i = 1 then { n with rank_const = 0 } else n)
  in
  let bad_rank = { cert with nodes = bad_nodes } in
  assert (Result.is_error (Cert.verify_lean_cert bad_rank))
;;

let%test_unit "CERT and PHASE_CERT synthesized and verified for all 4 shipped .wld protocols" =
  (* 1. uart_tx -> CERT *)
  let c_uart = Compiler.compile_file (example_path "uart_tx") in
  let cert_uart = Compiler.emit_cert c_uart in
  assert (Poly.equal cert_uart.cert_kind Cert.Cert);
  assert cert_uart.lean_check_cert_ok;
  assert (Result.is_ok (Cert.verify_lean_cert cert_uart));
  assert (String.is_prefix (Cert.to_lean_wire cert_uart) ~prefix:"CERT ");
  assert (cert_uart.claimed_min_ticks = 72 && cert_uart.claimed_max_ticks = 72);
  assert (Int64.equal cert_uart.claimed_min_clk 144L && Int64.equal cert_uart.claimed_max_clk 144L);
  (* 2. spi_master -> PHASE_CERT (autopull start .complete + inPins end .attempt) *)
  let c_spi = Compiler.compile_file (example_path "spi_master") in
  let cert_spi = Compiler.emit_cert c_spi in
  assert (Poly.equal cert_spi.cert_kind Cert.PhaseCert);
  assert cert_spi.lean_check_cert_ok;
  assert (Result.is_ok (Cert.verify_lean_phase_cert cert_spi));
  assert (Result.is_error (Cert.verify_lean_cert cert_spi));
  assert (String.is_prefix (Cert.to_lean_wire cert_spi) ~prefix:"PHASE_CERT ");
  assert (String.equal cert_spi.budget_name "sck_lo");
  assert (cert_spi.claimed_min_ticks = 2 && cert_spi.claimed_max_ticks = 2);
  assert (Int64.equal cert_spi.claimed_min_clk 4L && Int64.equal cert_spi.claimed_max_clk 4L);
  (* Negative control on spi_master: endEv.kind = EvComplete on inPins must reject *)
  let bad_spi = { cert_spi with end_ev = { cert_spi.end_ev with ev_kind = Cert.EvComplete } } in
  assert (Result.is_error (Cert.verify_lean_phase_cert bad_spi));
  (* 3. ws2812 -> PHASE_CERT (explicit post-refill bit_loop_post_refill = 62 ticks + post_rise = 40 ticks) *)
  let c_ws = Compiler.compile_file (example_path "ws2812") in
  let cert_ws = Compiler.emit_cert c_ws in
  assert (Poly.equal cert_ws.cert_kind Cert.PhaseCert);
  assert cert_ws.lean_check_cert_ok;
  assert (Result.is_ok (Cert.verify_lean_phase_cert cert_ws));
  assert (String.is_prefix (Cert.to_lean_wire cert_ws) ~prefix:"PHASE_CERT ");
  assert (String.equal cert_ws.budget_name "bit_loop_post_refill");
  assert (cert_ws.start_ev.ev_pc = 0 && Poly.equal cert_ws.start_ev.ev_kind Cert.EvComplete);
  assert (cert_ws.end_ev.ev_pc = 0 && Poly.equal cert_ws.end_ev.ev_kind Cert.EvAttempt);
  assert (cert_ws.claimed_min_ticks = 62 && cert_ws.claimed_max_ticks = 62);
  assert (Int64.equal cert_ws.claimed_min_clk 62L && Int64.equal cert_ws.claimed_max_clk 62L);
  (* Negative control on ws2812: startEv.kind = EvAttempt under autopull must reject *)
  let bad_ws = { cert_ws with start_ev = { cert_ws.start_ev with ev_kind = Cert.EvAttempt } } in
  assert (Result.is_error (Cert.verify_lean_phase_cert bad_ws));
  (* Explicit sub-phase post_rise: rise.enter -> bit_low.enter == 40 ticks *)
  let cert_ws_pr =
    Compiler.emit_cert ~from_ev:("rise", Ast.Enter) ~to_ev:("bit_low", Ast.Enter) c_ws
  in
  assert (Poly.equal cert_ws_pr.cert_kind Cert.PhaseCert);
  assert cert_ws_pr.lean_check_cert_ok;
  assert (cert_ws_pr.claimed_min_ticks = 40 && cert_ws_pr.claimed_max_ticks = 40);
  (* 4. dshot600 -> PHASE_CERT (full 24-word frame_total = 1844 ticks, + GAP=4906 -> 6250 ticks) *)
  let c_ds = Compiler.compile_file (example_path "dshot600") in
  let cert_ds = Compiler.emit_cert c_ds in
  assert (Poly.equal cert_ds.cert_kind Cert.PhaseCert);
  assert cert_ds.lean_check_cert_ok;
  assert (Result.is_ok (Cert.verify_lean_phase_cert cert_ds));
  assert (String.is_prefix (Cert.to_lean_wire cert_ds) ~prefix:"PHASE_CERT ");
  assert (String.equal cert_ds.budget_name "frame_total");
  assert (cert_ds.claimed_min_ticks = 1844 && cert_ds.claimed_max_ticks = 1844);
  assert (Int64.equal cert_ds.claimed_min_clk 1844L && Int64.equal cert_ds.claimed_max_clk 1844L);
  let bad_ds_clk = { cert_ds with claimed_max_clk = Int64.(cert_ds.claimed_max_clk - 1L) } in
  assert (Result.is_error (Cert.verify_lean_phase_cert bad_ds_clk));
  let c_ds_8k = Compiler.compile_file ~defines:[ "GAP", 4906 ] (example_path "dshot600") in
  let cert_ds_8k = Compiler.emit_cert c_ds_8k in
  assert cert_ds_8k.lean_check_cert_ok;
  assert (cert_ds_8k.claimed_min_ticks = 6250 && cert_ds_8k.claimed_max_ticks = 6250)
;;

let%test_unit "B2 soundness: reject unbounded wait, computed pc jump, blocking FIFO, and state limit" =
  (* 1. Unbounded wait_high inside @budget *)
  let bad_wait =
    {|
protocol bad_wait {
    clk 50 MHz;
    clkdiv 1;
    pin irq = ui0;
}
loop {
    @point a;
    wait_high irq;
    @point b;
    nop;
}
@budget bound: a.enter -> b.enter <= 10 cycles;
|}
  in
  expect_error ~substr:"unbounded 'wait'" bad_wait;
  (* 2. Computed jump `pc = null;` inside @budget *)
  let bad_pc =
    {|
protocol bad_pc {
    clk 50 MHz;
    clkdiv 1;
}
loop {
    @point a;
    pc = null;
    @point b;
    nop;
}
@budget bound: a.enter -> b.enter == 1 cycles;
|}
  in
  expect_error ~substr:"computed jump" bad_pc;
  (* 3. Blocking pull block inside @budget *)
  let bad_pull =
    {|
protocol bad_pull {
    clk 50 MHz;
    clkdiv 1;
}
loop {
    @point a;
    pull block;
    @point b;
    nop;
}
@budget bound: a.enter -> b.enter == 1 cycles;
|}
  in
  expect_error ~substr:"blocking 'pull block'" bad_pull;
  (* 4. Blocking push block inside @budget *)
  let bad_push =
    {|
protocol bad_push {
    clk 50 MHz;
    clkdiv 1;
}
loop {
    @point a;
    push block;
    @point b;
    nop;
}
@budget bound: a.enter -> b.enter == 1 cycles;
|}
  in
  expect_error ~substr:"blocking 'push block'" bad_push;
  (* 5. Distinguish .enter vs .done on blocking pull block endpoint *)
  let end_done_bad =
    {|
protocol end_done_bad {
    clk 50 MHz;
    clkdiv 1;
}
loop {
    @point a;
    nop;
    @point b;
    pull block;
}
@budget bad_end: a.enter -> b.done == 1 cycles;
|}
  in
  expect_error ~substr:"blocking 'pull block'" end_done_bad;
  let endpoints_ok =
    {|
protocol endpoints_ok {
    clk 50 MHz;
    clkdiv 1;
    pin irq = ui0;
}
reg t;
loop {
    t = 10;
    @point a;
    nop;
    @point b;
    pull block;
    @point w;
    wait_high irq timeout t;
    @point c;
    nop;
}
@budget to_pull_enter:   a.enter -> b.enter == 1 cycles;
@budget from_pull_done:  b.done  -> w.enter == 1 cycles;
@budget to_wait_done:    b.done  -> w.done  in 1 cycles..11 cycles;
@budget from_wait_done:  w.done  -> c.enter == 1 cycles;
|}
  in
  let c_ok = Compiler.compile_string endpoints_ok in
  assert (List.length c_ok.budgets = 4);
  (* Exact == 1 cycles to w.done must fail because w.done includes up to 10 timeout ticks *)
  let endpoints_bad_done =
    String.substr_replace_first
      endpoints_ok
      ~pattern:"b.done  -> w.done  in 1 cycles..11 cycles;"
      ~with_:"b.done  -> w.done  == 1 cycles;"
  in
  expect_error ~substr:"actual [1, 11] ticks" endpoints_bad_done;
  (* 6. State-limit exhaustion (> 200,000 reachable control-flow states) must error inconclusively *)
  let state_blowup =
    {|
protocol state_blowup {
    clk 50 MHz;
    clkdiv 1;
}
loop {
    @point a;
    repeat 500 {
        repeat 500 {
            nop;
        }
    }
    @point b;
    nop;
}
@budget span: a.enter -> b.enter <= 1000000 cycles;
|}
  in
  expect_error ~substr:"inconclusive" state_blowup
;;

let%test_unit "B3 fractional clkdiv physical time checks full 256-phase worst-case envelope" =
  (* 50 MHz (20 ns clk), clkdiv 1.5 (1 + 128/256): 1 tick spans [1, 2] clk = [20, 40] ns.
     Claiming exact 30 ns in a statement must be rejected! *)
  let bad_stmt_30ns =
    {|
protocol frac_stmt {
    clk 50 MHz;
    clkdiv 1.5;
    side_set 1;
}
loop {
    drive side 1 for 30 ns;
}
|}
  in
  expect_error ~substr:"timing type error" bad_stmt_30ns;
  (* Claiming exact 30 ns in a @budget for a 1-tick step must be rejected! *)
  let bad_budget_30ns =
    {|
protocol frac_budget_eq {
    clk 50 MHz;
    clkdiv 1.5;
}
loop {
    @point a;
    nop;
    @point b;
    nop;
}
@budget exact_mean: a.enter -> b.enter == 30 ns;
|}
  in
  expect_error ~substr:"FAILED" bad_budget_30ns;
  (* Claiming <= 35 ns for a 1-tick step under clkdiv 1.5 must also be rejected (worst phase = 40 ns) *)
  let bad_budget_le35 =
    {|
protocol frac_budget_le {
    clk 50 MHz;
    clkdiv 1.5;
}
loop {
    @point a;
    nop;
    @point b;
    nop;
}
@budget tight_le: a.enter -> b.enter <= 35 ns;
|}
  in
  expect_error ~substr:"FAILED" bad_budget_le35;
  (* Phase-exact 2 ticks (3 clk = 60 ns on ALL 256 phases), range [20, 40] ns, and tick-count budget all pass *)
  let good_frac =
    {|
protocol frac_valid {
    clk 50 MHz;
    clkdiv 1.5;
    side_set 1;
}
loop {
    @point a;
    drive side 1 for 1 cycles;
    @point b;
    drive side 0 for 60 ns;
    @point c;
    nop side 0;
}
@budget one_tick_cycles: a.enter -> b.enter == 1 cycles;
@budget one_tick_env:    a.enter -> b.enter in 20 ns..40 ns;
@budget two_tick_exact:  b.enter -> c.enter == 60 ns;
|}
  in
  let c = Compiler.compile_string good_frac in
  assert (List.length c.budgets = 3)
;;

let%test_unit "B4 data correctness: aliased x = y - x lowering and conflicting crc_init rejection" =
  (* 1. Aliased x = y - x with x @ r0, y @ r1 must preserve r0 via scratch reg (NOT mov r0, r1; sub r0, r0!) *)
  let aliased_sub =
    {|
protocol aliased_sub {
    clk 50 MHz;
    clkdiv 1;
}
reg x @ r0 = 2;
reg y @ r1 = 5;
loop {
    x = y - x;
    osr = x;
}
|}
  in
  let c = Compiler.compile_string aliased_sub in
  (* Inspect lowered IR ops inside loop: must be mov r2, r0; mov r0, r1; sub r0, r2 (never sub r0, r0) *)
  let ops = Array.to_list c.ir.instrs |> List.map ~f:(fun i -> i.Ir.op) in
  assert (
    not
      (List.exists ops ~f:(function
         | Ir.IAlu (Ir.ASub, 0, Ir.RReg 0) -> true
         | _ -> false)));
  assert (
    List.exists ops ~f:(function
      | Ir.IMov ("r2", Ir.MNone, "r0") -> true
      | _ -> false));
  assert (
    List.exists ops ~f:(function
      | Ir.IMov ("r0", Ir.MNone, "r1") -> true
      | _ -> false));
  assert (
    List.exists ops ~f:(function
      | Ir.IAlu (Ir.ASub, 0, Ir.RReg 2) -> true
      | _ -> false));
  (* Verify assembled words reassemble cleanly with Wirelingo_asm *)
  let reasm = Asm.assemble c.pasm ~defines:[] in
  assert (List.equal Int.equal reasm.words c.asm_prog.words);
  (* 2. Aliased x = y - x with all 4 regs live must fail cleanly (no silent clobber!) *)
  let aliased_no_scratch =
    {|
protocol aliased_no_scratch {
    clk 50 MHz;
    clkdiv 1;
}
reg a @ r0 = 2;
reg b @ r1 = 5;
reg c @ r2 = 7;
reg d @ r3 = 9;
loop {
    a = b - a;
    c += d;
    b += c;
    d += a;
}
|}
  in
  expect_error ~substr:"scratch register" aliased_no_scratch;
  (* 3. Conflicting crc_init widths/polynomials in one program must be rejected *)
  let bad_crc =
    {|
protocol bad_crc {
    clk 50 MHz;
    clkdiv 1;
}
loop {
    crc_init 0x07 8 preset 0;
    crc_feed out;
    crc_init 0x1021 16 preset 1;
    crc_feed out;
}
|}
  in
  expect_error ~substr:"conflicting crc_init" bad_crc
;;

let%test_unit "B4a unified placement: origin 4 valid cert and origin 255 out-of-bank rejected" =
  let valid_origin4 =
    {|
protocol uart_origin4 {
    clk 50 MHz;
    clkdiv 2;
    origin 4;
    side_set 1 opt;
    shift_out right;
    pin tx = uo0;
    out_pins tx 1;
    side_pins tx;
}
loop {
    @point stop;
    pull block side 1 for 8 cycles;
    @point start;
    drive tx = 0 for 8 cycles;
    repeat 8 {
        @point bit;
        shift_out 1 for 8 cycles;
    }
}
@budget frame: start.enter -> stop.enter == 72 cycles;
|}
  in
  let c = Compiler.compile_string valid_origin4 in
  assert (String.is_substring c.pasm ~substring:".origin 4");
  let cert = Compiler.emit_cert c in
  assert (Poly.equal cert.cert_kind Cert.Cert);
  assert cert.lean_check_cert_ok;
  assert (Result.is_ok (Cert.verify_lean_cert cert));
  assert (cert.prog.entry = 4 && cert.prog.wrap_bottom = 4 && cert.prog.wrap_top = 7);
  assert (cert.start_ev.ev_pc = 5 && cert.end_ev.ev_pc = 4);
  assert (List.length cert.prog.words = 8);
  (* Out-of-bank origin 255 on a 4-word program (255 + 4 = 259 > 256) must be rejected *)
  let bad_origin255 =
    {|
protocol uart_origin255 {
    clk 50 MHz;
    clkdiv 2;
    origin 255;
    side_set 1 opt;
    shift_out right;
    pin tx = uo0;
    out_pins tx 1;
    side_pins tx;
}
loop {
    @point stop;
    pull block side 1 for 8 cycles;
    @point start;
    drive tx = 0 for 8 cycles;
    repeat 8 {
        @point bit;
        shift_out 1 for 8 cycles;
    }
}
@budget frame: start.enter -> stop.enter == 72 cycles;
|}
  in
  expect_error ~substr:"exceeds 256-word" bad_origin255;
  (* Wrong-bank origin 4 on core 1 must be rejected *)
  expect_error ~substr:"lies outside core 1" (String.substr_replace_first valid_origin4 ~pattern:"origin 4;" ~with_:"core 1;\n    origin 4;")
;;

let%test_unit "nested repeat preserves inner jump delay" =
  let src =
    {|
protocol nested_rep {
    clk 50 MHz;
    clkdiv 1;
    pin tx = uo0;
    out_pins tx 1;
    shift_out right;
}
loop {
    @point start;
    repeat 3 {
        repeat 4 {
            @point bit;
            shift_out 1 for 8 cycles;
        }
    }
    @point stop;
    nop;
}
@budget total: start.enter -> stop.enter == 103 cycles;
|}
  in
  let c = Compiler.compile_string src in
  (* Inner repeat backedge must keep its [6] delay (1 shift_out + 7 jmp = 8 cycles/bit),
     not have it stolen by the outer repeat backedge! *)
  assert (String.is_substring c.pasm ~substring:"[6]")
;;

let%test_unit "long delay inside repeat preserves 16-bit loop delay" =
  let src =
    {|
protocol long_delay_rep {
    clk 50 MHz;
    clkdiv 1;
}
loop {
    @point start;
    repeat 2 {
        delay 131073 cycles;
    }
    @point stop;
    nop;
}
@budget total: start.enter -> stop.enter == 262149 cycles;
|}
  in
  let c = Compiler.compile_string src in
  match c.budgets with
  | [ b ] -> assert (Int64.equal b.bs_min_ticks 262149L && Int64.equal b.bs_max_ticks 262149L)
  | _ -> assert false
;;

let%test_unit "if (txne) without else at loop tail resolves cleanly" =
  let src =
    {|
protocol txne_tail {
    clk 50 MHz;
    clkdiv 1;
    pin tx = uo0;
    out_pins tx 1;
}
loop {
    if (txne) {
        pull noblock;
        shift_out 1;
    }
}
|}
  in
  let c = Compiler.compile_string src in
  assert (List.length c.asm_prog.words >= 3)
;;

let%test_unit "implicit stalls: autopull, autopush, and line I/O rejected on .enter and accepted after .done" =
  (* 1. autopull: a.enter -> b.enter must reject; a.done -> b.enter must pass *)
  let autopull_bad =
    {|
protocol autopull { clk 50 MHz; clkdiv 1; shift_out right autopull 1; }
loop { @point a; shift_out 1; @point b; nop; }
@budget bound: a.enter -> b.enter == 1 cycles;
|}
  in
  expect_error ~substr:"implicit blocking 'out' with autopull" autopull_bad;
  let autopull_ok =
    String.substr_replace_first autopull_bad ~pattern:"a.enter -> b.enter" ~with_:"a.done -> b.enter"
  in
  let c_ap = Compiler.compile_string autopull_ok in
  assert (List.length c_ap.budgets = 1);
  (* 2. autopush: a.enter -> b.enter must reject; a.done -> b.enter must pass *)
  let autopush_bad =
    {|
protocol autopush { clk 50 MHz; clkdiv 1; shift_in left autopush 1; }
loop { @point a; shift_in 1; @point b; nop; }
@budget bound: a.enter -> b.enter == 1 cycles;
|}
  in
  expect_error ~substr:"implicit blocking 'in' with autopush" autopush_bad;
  let autopush_ok =
    String.substr_replace_first autopush_bad ~pattern:"a.enter -> b.enter" ~with_:"a.done -> b.enter"
  in
  let c_push = Compiler.compile_string autopush_ok in
  assert (List.length c_push.budgets = 1);
  (* 3. line input and output: a.enter -> b.enter must reject; a.done -> b.enter must pass *)
  let line_in_bad =
    {|
protocol line_in { clk 50 MHz; clkdiv 1; }
loop { @point a; shift_in 1 from line; @point b; nop; }
@budget bound: a.enter -> b.enter == 1 cycles;
|}
  in
  expect_error ~substr:"blocking 'in line'" line_in_bad;
  let line_in_ok =
    String.substr_replace_first line_in_bad ~pattern:"a.enter -> b.enter" ~with_:"a.done -> b.enter"
  in
  let c_lin = Compiler.compile_string line_in_ok in
  assert (List.length c_lin.budgets = 1);
  let line_out_bad =
    {|
protocol line_out { clk 50 MHz; clkdiv 1; }
loop { @point a; shift_out 1 -> line; @point b; nop; }
@budget bound: a.enter -> b.enter == 1 cycles;
|}
  in
  expect_error ~substr:"blocking 'out line'" line_out_bad;
  let line_out_ok =
    String.substr_replace_first line_out_bad ~pattern:"a.enter -> b.enter" ~with_:"a.done -> b.enter"
  in
  let c_lout = Compiler.compile_string line_out_ok in
  assert (List.length c_lout.budgets = 1)
;;

let%test_unit "timed wait success range bounds late match up to timeout expiration and preserves branch correlation" =
  let base_src budget =
    Printf.sprintf
      {|
protocol timed { clk 50 MHz; clkdiv 1; }
reg limit @ r0;
loop {
    limit = 12;
    @point a;
    wait_high ui0 timeout limit;
    if (timeout) { delay 1 cycles; } else { delay 20 cycles; }
    @point b;
    nop;
}
@budget result: %s;
|}
      budget
  in
  (* Timeout branch: 12 stalls + 1 wait + 1 jmp + 1 jmp = 15 ticks.
     Success branch: 0..12 stalls + 1 wait + 1 jmp + 20 delay = 22..34 ticks.
     Combined exact RTL interval: [15, 34] ticks. *)
  expect_error ~substr:"actual [15, 34] ticks" (base_src "a.enter -> b.enter <= 25 cycles");
  expect_error ~substr:"actual [15, 34] ticks" (base_src "a.enter -> b.enter <= 33 cycles");
  expect_error ~substr:"actual [15, 34] ticks" (base_src "a.enter -> b.enter >= 16 cycles");
  let c_exact = Compiler.compile_string (base_src "a.enter -> b.enter in 15 cycles..34 cycles") in
  (match c_exact.budgets with
   | [ b ] -> assert (Int64.equal b.bs_min_ticks 15L && Int64.equal b.bs_max_ticks 34L)
   | _ -> assert false);
  let c_le = Compiler.compile_string (base_src "a.enter -> b.enter <= 34 cycles") in
  assert (List.length c_le.budgets = 1);
  (* Edge wait (wait_rise) cannot succeed on attempt 0: w.enter -> w.done is [1, 12] *)
  let edge_src =
    {|
protocol timed_edge { clk 50 MHz; clkdiv 1; }
reg limit @ r0;
loop {
    limit = 12;
    @point a;
    wait_rise ui0 timeout limit;
    if (timeout) { delay 1 cycles; } else { delay 20 cycles; }
    @point b;
    nop;
}
@budget stall_win: a.enter -> a.done in 1 cycles..12 cycles;
@budget full_span: a.enter -> b.enter in 15 cycles..34 cycles;
|}
  in
  let c_edge = Compiler.compile_string edge_src in
  assert (List.length c_edge.budgets = 2)
;;

let%test_unit "exact rational physical budget rejects single-clock differences at 1e6 ticks" =
  let mk_phys bound =
    Printf.sprintf
      {|
protocol phys_exact { clk 50 MHz; clkdiv 1.5; }
loop {
    @point a;
    delay 1000000 cycles;
    @point b;
    nop;
}
@budget bound: a.enter -> b.enter %s;
|}
      bound
  in
  (* 1,000,000 ticks at 50 MHz / div 1.5 = exact 1,500,000 clocks = 30,000,000 ns across all 256 phases.
     Off by a single 20 ns project clock (29,999,980 ns or 30,000,020 ns) must reject! *)
  expect_error ~substr:"30000000" (mk_phys "== 29999980 ns");
  expect_error ~substr:"29999980 ns" (mk_phys "<= 29999980 ns");
  expect_error ~substr:"30000020 ns" (mk_phys ">= 30000020 ns");
  let c_eq = Compiler.compile_string (mk_phys "== 30000000 ns") in
  assert (List.length c_eq.budgets = 1);
  let c_le = Compiler.compile_string (mk_phys "<= 30000000 ns") in
  assert (List.length c_le.budgets = 1);
  let c_ms = Compiler.compile_string (mk_phys "== 30 ms") in
  assert (List.length c_ms.budgets = 1);
  let c_s = Compiler.compile_string (mk_phys "== 0.03 s") in
  assert (List.length c_s.budgets = 1);
  (* 48 MHz exact fractional-ns duration: 3 clocks = 62.5 ns exact *)
  let src_48 =
    {|
protocol clk48 { clk 48 MHz; clkdiv 1; }
loop { @point a; delay 3 cycles; @point b; nop; }
@budget exact: a.enter -> b.enter == 62.5 ns;
|}
  in
  let c48 = Compiler.compile_string src_48 in
  assert (List.length c48.budgets = 1);
  expect_error
    ~substr:"FAILED"
    (String.substr_replace_first src_48 ~pattern:"62.5 ns" ~with_:"62.499999 ns")
;;

let%test_unit "nested loops and repeat 3000 terminate cleanly without hang or Stack_overflow" =
  let expect_cert_error ~substr c =
    match Compiler.emit_cert c with
    | _ -> failwith (Printf.sprintf "expected emit_cert error containing %S, but succeeded" substr)
    | exception Ast.Dsl_error (_, msg) ->
      if not (String.is_substring msg ~substring:substr)
      then
        failwith
          (Printf.sprintf
             "emit_cert error mismatch:\n  expected: %S\n  actual:   %S"
             substr
             msg)
  in
  (* 1. Nested repeat followed by trailing code *)
  let nested_1 =
    {|
protocol nested_1 { clk 50 MHz; clkdiv 1; side_set 1 opt; }
loop { repeat 2 { repeat 3 { drive side 1 for 2 cycles; } } drive side 0 for 4 cycles; }
|}
  in
  let c1 = Compiler.compile_string nested_1 in
  expect_cert_error ~substr:"nested countdown loops" c1;
  (* 2. Repeat containing synthesized long-delay loop followed by trailing code *)
  let nested_2 =
    {|
protocol nested_2 { clk 50 MHz; clkdiv 1; side_set 1 opt; }
loop { repeat 2 { delay 200 cycles side 1; } drive side 0 for 4 cycles; }
|}
  in
  let c2 = Compiler.compile_string nested_2 in
  expect_cert_error ~substr:"nested countdown loops" c2;
  (* 3. Single repeat 3000 under exact @budget: iterative verifier + valid Lean CERT *)
  let rep_3000 =
    {|
protocol rep_3000 { clk 50 MHz; clkdiv 1; }
loop {
    @point a;
    repeat 3000 {
        nop;
    }
    @point b;
    nop;
}
@budget exact_3000: a.enter -> b.enter == 6001 cycles;
|}
  in
  let c3 = Compiler.compile_string rep_3000 in
  let cert3 = Compiler.emit_cert c3 in
  assert (Poly.equal cert3.cert_kind Cert.Cert);
  assert cert3.lean_check_cert_ok;
  assert (Result.is_ok (Cert.verify_lean_cert cert3));
  assert (cert3.claimed_min_ticks = 6001 && cert3.claimed_max_ticks = 6001)
;;

let%test_unit "named-budget binding rejects stall-crossing spans instead of remapping endpoints" =
  let c_ws = Compiler.compile_file (example_path "ws2812") in
  (* Explicitly requesting bit_loop_post_refill binds to exact PC0.complete -> PC0.attempt *)
  let cert_named = Compiler.emit_cert ~budget_name:"bit_loop_post_refill" c_ws in
  assert cert_named.lean_check_cert_ok;
  assert (String.equal cert_named.budget_name "bit_loop_post_refill");
  assert (cert_named.start_ev.ev_pc = 0 && Poly.equal cert_named.start_ev.ev_kind Cert.EvComplete);
  assert (cert_named.end_ev.ev_pc = 0 && Poly.equal cert_named.end_ev.ev_kind Cert.EvAttempt);
  (* Requesting rise.enter -> rise.enter crosses bit_low's autopull stall and MUST reject *)
  (match Compiler.emit_cert ~from_ev:("rise", Ast.Enter) ~to_ev:("rise", Ast.Enter) c_ws with
   | _ -> failwith "expected stall-crossing rise.enter -> rise.enter cert request to reject"
   | exception Ast.Dsl_error (_, msg) ->
     assert (String.is_substring msg ~substring:"autopull"));
  (* Calling Cert.synth_cert with a named budget spanning rise.enter -> rise.enter MUST reject,
     never silently remapping to PC0.complete -> PC0.attempt under the requested name *)
  let dummy_loc : Ast.loc = { file = "<test>"; line = 1; col = 1 } in
  let fake_budget : Ast.budget_spec =
    { b_name = Some "bit_period"
    ; b_from = "rise", Ast.Enter
    ; b_to = "rise", Ast.Enter
    ; b_op = Ast.BEq (Ast.Cycles (Ast.EInt 62))
    ; b_avoid = []
    }
  in
  (match
     Cert.synth_cert
       ~asm_prog:c_ws.asm_prog
       ~p:c_ws.ir
       ~budgets:[ dummy_loc, fake_budget ]
       ~budget_name:"bit_period"
       ()
   with
   | _ -> failwith "expected named budget 'bit_period' spanning autopull to reject"
   | exception Ast.Dsl_error (_, msg) ->
     assert (String.is_substring msg ~substring:"autopull"));
  (* Verify placed certificates for actual SDF harness banks: spi_master core 2, dshot600 core 1 *)
  let c_spi2 = Compiler.compile_file ~core_override:(Some 2) (example_path "spi_master") in
  let cert_spi2 = Compiler.emit_cert c_spi2 in
  assert cert_spi2.lean_check_cert_ok;
  assert (cert_spi2.prog.core_idx = 2 && cert_spi2.prog.entry = 512);
  assert (cert_spi2.start_ev.ev_pc = 512 && cert_spi2.end_ev.ev_pc = 513);
  let c_ds1 = Compiler.compile_file ~core_override:(Some 1) (example_path "dshot600") in
  let cert_ds1 = Compiler.emit_cert c_ds1 in
  assert cert_ds1.lean_check_cert_ok;
  assert (cert_ds1.prog.core_idx = 1 && cert_ds1.prog.entry = 256);
  assert (cert_ds1.start_ev.ev_pc = 256 && cert_ds1.end_ev.ev_pc = 256)
;;

let%test_unit "a computed jump after a budget can enter it with different registers" =
  let open Wirelingo_sim in
  let src back contract =
    Printf.sprintf
      {|
protocol reentry { clk 50 MHz; clkdiv 1; pin tx = uio0; shift_out right; }
reg sel @ r0 = 0;
reg target @ r1 = 2;
loop {
    @point rise;
    drive tx = 1;
    if (sel != 0) { delay 20 cycles; }
    @point fall;
    drive tx = 0;
    sel = 1;
    %s
}
@budget width: rise.enter -> fall.enter %s;
|}
      back
      contract
  in
  List.iter [ "pc = target;"; "osr = target; shift_out 8 -> pc;" ] ~f:(fun back ->
    let c = Compiler.compile_string (src back "in 2 cycles..22 cycles") in
    let mh = Modelhost.create ~ncores:3 ~nbanks:3 ~fifo_depth:8 () in
    let writes =
      Host.load_program ~profile:Host.pkg3 ~base:0 0 c.asm_prog Host.no_overrides
      |> List.map ~f:(fun (a, d) -> Z.to_int a, Isa.u32_of_z d)
    in
    Modelhost.apply mh writes;
    Modelhost.start mh 1;
    let rise = ref None in
    let widths = ref [] in
    for k = 0 to 109 do
      Modelhost.step mh;
      let _, pins, oe = Chip.outputs mh.chip in
      match !rise, pins land oe land 1 with
      | None, 1 -> rise := Some k
      | Some t, 0 ->
        assert (oe land 1 = 1);
        widths := (k - t) :: !widths;
        rise := None
      | _ -> ()
    done;
    assert (List.equal Int.equal (List.rev !widths) [ 2; 22; 22; 22; 22 ]);
    expect_error ~substr:"actual [2, 22]" (src back "<= 5 cycles");
    let b = List.hd_exn c.budgets in
    assert (Int64.equal b.bs_min_ticks 2L && Int64.equal b.bs_max_ticks 22L))
;;

let%test_unit "HALT has an attempt but no completion event" =
  let src contract =
    {|
protocol stop { clk 50 MHz; }
loop { @point a; nop; @point b; halt; }
@budget stop: |} ^ contract ^ ";"
  in
  ignore (Compiler.compile_string (src "a.enter -> b.enter == 1 cycles") : Compiler.compiled);
  expect_error ~substr:"HALT never completes" (src "a.enter -> b.done == 1 cycles");
  expect_error ~substr:"HALT never completes" (src "b.enter -> b.done == 0 cycles")
;;

let%test_unit "cycle-model witness: WS2812 delayed-refill trace and late-match timed WAIT" =
  let open Wirelingo_sim in
  (* 1. WS2812 two 24-bit words with delayed second refill -> 48 rises, intra-word 62 clk,
        inter-word gap > 2000 clk across autopull stall (matching frozen RTL behavior). *)
  let c_ws = Compiler.compile_file (example_path "ws2812") in
  let mh = Modelhost.create ~ncores:3 ~nbanks:3 ~fifo_depth:8 () in
  let load_writes =
    Host.load_program ~profile:Host.pkg3 ~base:0 0 c_ws.asm_prog Host.no_overrides
    |> List.map ~f:(fun (a, d) -> Z.to_int a, Isa.u32_of_z d)
  in
  Modelhost.apply mh load_writes;
  Modelhost.push mh 0 0xFFFFFF00;
  Modelhost.start mh 1;
  let rises = ref [] in
  let prev = ref 0 in
  for k = 0 to 6799 do
    if k = 4000 then Modelhost.push mh 0 0xFFFFFF00;
    Modelhost.step mh;
    let uo, _, _ = Chip.outputs mh.chip in
    let pin = uo land 1 in
    if pin = 1 && !prev = 0 then rises := k :: !rises;
    prev := pin
  done;
  let rises = List.rev !rises in
  assert (List.length rises = 48);
  let gaps =
    let rec pairs acc = function
      | a :: (b :: _ as tl) -> pairs ((b - a) :: acc) tl
      | _ -> List.rev acc
    in
    pairs [] rises
  in
  let max_gap = List.fold gaps ~init:0 ~f:Int.max in
  let min_gap = List.fold gaps ~init:Int.max_value ~f:Int.min in
  assert (min_gap = 62);
  assert (max_gap > 2000);
  (* All 46 intra-word gaps are exact 62 clocks; the single inter-word refill gap is > 2000 *)
  let non_62 = List.filter gaps ~f:(fun g -> g <> 62) in
  assert (List.length non_62 = 1);
  (* 2. Timed WAIT with timeout 12 + 20-cycle success path: late UI0 match on attempt 7 takes
        > 25 clocks and attempt 12 takes exact 34 clocks (confirming tight static bound [15, 34]). *)
  let timed_src =
    {|
protocol timed_sim { clk 50 MHz; clkdiv 1; }
reg limit @ r0;
loop {
    limit = 12;
    @point a;
    wait_high ui0 timeout limit;
    if (timeout) { delay 1 cycles; } else { delay 20 cycles; }
    @point b;
    nop;
}
@budget exact: a.enter -> b.enter in 15 cycles..34 cycles;
|}
  in
  let c_timed = Compiler.compile_string timed_src in
  let run_with_raise raise_after =
    let mh2 = Modelhost.create ~ncores:3 ~nbanks:3 ~fifo_depth:8 () in
    let ws =
      Host.load_program ~profile:Host.pkg3 ~base:0 0 c_timed.asm_prog Host.no_overrides
      |> List.map ~f:(fun (a, d) -> Z.to_int a, Isa.u32_of_z d)
    in
    Modelhost.apply mh2 ws;
    Modelhost.start mh2 1;
    let start_cyc = ref None in
    let dt = ref None in
    for k = 0 to 120 do
      if Option.is_none !dt
      then (
        let core = mh2.chip.cores.(0) in
        (match !start_cyc with
         | None -> if core.pc = 1 && core.dcnt = 0 then start_cyc := Some k
         | Some s ->
           if k - s = raise_after then mh2.ui <- mh2.ui lor 1;
           if core.pc = 5 && core.dcnt = 0 then dt := Some (k - s));
        Modelhost.step mh2)
    done;
    Option.value_exn !dt
  in
  let dt_late7 = run_with_raise 7 in
  assert (dt_late7 > 25 && dt_late7 <= 34);
  (* Exact worst-case success match on attempt 12 (2-flop input sync => assert ui0 at k - s = 10) *)
  let dt_max = run_with_raise 10 in
  assert (dt_max = 34);
  (* Timeout expiration (never raise ui0) takes exact 15 clocks *)
  let dt_tmo = run_with_raise 999 in
  assert (dt_tmo = 15)
;;

let%test_unit "CRC configuration preserves all polynomial bits and combines feed directions" =
  let src p =
    Printf.sprintf
      {|protocol crc_config { clk 50 MHz; shift_out right; }
reg bit @ r0 = 1;
crc_init %s 32 preset 0;
crc_feed bit;
crc_feed out;
halt;|}
      p
  in
  let check compiled =
    (match Ir.crc_config compiled.Compiler.ir with
     | Some (poly, width, in_tap, out_tap) ->
       assert (poly = 0x80000007 && width = 32 && in_tap && out_tap)
     | None -> failwith "missing CRC configuration");
    assert (String.is_substring compiled.pasm ~substring:"--crc 0x80000007,32,1,1\n")
  in
  List.iter [ "0x80000007"; "2147483655"; "((1 << 31) | 7)" ] ~f:(fun p ->
    check (Compiler.compile_string (src p)));
  check (Compiler.compile_string ~defines:[ "P", 0x80000007 ] (src "P"));
  List.iter [ "(-1)"; "(1 << 32)"; "(0xffffffff + 1)" ] ~f:(fun p ->
    expect_error ~substr:"32-bit unsigned" (src p))
;;

let%test_unit "long timing intervals and certificate clocks survive the 32-bit boundary" =
  let interval body req div =
    Printf.sprintf
      {|protocol long_period { clk 50 MHz; clkdiv %s; }
loop { @point a; %s @point b; nop; }
@budget duration: a.enter -> b.enter %s;|}
      div
      body
      req
  in
  let repeat = interval "repeat 2048 { delay 2097152 cycles; }" in
  expect_error ~substr:"actual [4294967297, 4294967297] ticks" (repeat "<= 2 cycles" "1");
  let long = Compiler.compile_string (repeat "== 4294967297 cycles" "1.5") in
  let span = List.hd_exn long.budgets in
  assert (Int64.equal span.bs_min_ticks 4294967297L);
  assert (Int64.equal span.bs_max_ticks 4294967297L);
  assert (Int64.equal span.bs_min_clk 6442450945L);
  assert (Int64.equal span.bs_max_clk 6442450946L);
  expect_error ~substr:"FAILED" (repeat "<= 85899345939 ns" "1");
  let slow =
    Compiler.compile_string (interval "delay 65535 cycles;" "== 65535 cycles" "65535.5")
  in
  let c = Compiler.emit_cert slow in
  assert c.lean_check_cert_ok;
  assert (Int64.equal c.claimed_min_clk 4294868992L);
  assert (Int64.equal c.claimed_max_clk 4294868993L);
  assert (String.is_substring (Cert.to_lean_wire c) ~substring:"4294868992 4294868993");
  let verify = Cert.verify_lean_cert in
  assert (Result.is_ok (verify c));
  assert (Result.is_error (verify { c with claimed_max_clk = 4294868992L }));
  assert (Result.is_error (verify { c with claimed_min_clk = -1L }));
  let first = List.hd_exn c.nodes in
  let invalid = { first with rem_max_const = Int.max_value } in
  let bad = { c with nodes = invalid :: List.tl_exn c.nodes } in
  assert (Result.is_error (verify bad));
  assert (Result.is_error (Cert.verify_lean_phase_cert bad))
;;

let%test_unit "constant operands are checked before narrowing" =
  let src body = "protocol narrow { clk 50 MHz; } " ^ body ^ " halt;" in
  List.iter
    [ "reg x = 4294967295;", "does not fit"
    ; "reg x = 65536 * 65536 + 5;", "does not fit"
    ; "reg x = 0x7fffffffffffffff;", "integer literal out of range"
    ; "drive (1 << 32) = 1;", "pin index"
    ; "repeat (1 << 32) { nop; }", "repeat count"
    ; "wait_high ui0 timeout (1 << 32);", "wait timeout"
    ]
    ~f:(fun (body, substr) -> expect_error ~substr (src body));
  let words body = (Compiler.compile_string (src body)).asm_prog.words in
  let exact = words "const N = 1 << 32; reg x = (N >> 16) - 1; osr = N - 1;" in
  assert (List.equal Int.equal exact (words "reg x = -1; osr = 0xffffffff;"));
  assert (Option.is_none (Lexer.parse_integer "-0x7fffffffffffffff"))
;;

let%test_unit "register names cannot silently change the meaning of an operand" =
  let src body = "protocol names { clk 50 MHz; } " ^ body ^ " halt;" in
  List.iter
    [ "reg v2 @ r0 = 7; reg x @ r1 = v2;"
    ; "pin tx = uio1; reg tx = 7; reg x = tx;"
    ; "const n = 2; reg n = 7; repeat n { nop; }"
    ; "reg timeout = 7; if (timeout) { nop; }"
    ; "reg out = 1; crc_feed out;"
    ]
    ~f:(fun body -> expect_error ~substr:"conflicts" (src body));
  List.iter [ "reg t = 1; if (!t) { nop; }"; "reg T = 1; while (!T) { nop; }" ]
    ~f:(fun body -> expect_error ~substr:"!timeout" (src body));
  let words body = (Compiler.compile_string (src body)).asm_prog.words in
  let branch cond = words ("if (" ^ cond ^ ") { flag set 0; }") in
  assert (List.equal Int.equal (branch "!t") (branch "!timeout"));
  let reg_branch cond = words ("reg t @ r0 = 1; if (" ^ cond ^ ") { flag set 0; }") in
  assert (not (List.equal Int.equal (reg_branch "t == 0") (reg_branch "!timeout")))
;;

let%test_unit "certificate bounds and event identities must prove the selected budget" =
  let reject substr f =
    match f () with
    | _ -> failwith ("unexpected certificate for " ^ substr)
    | exception Ast.Dsl_error (_, msg) -> assert (String.is_substring msg ~substring:substr)
  in
  let code =
    {|protocol branch { clk 50 MHz; }
reg x @ r0 = 0;
loop { @point a; if (x) { delay 20 cycles; } @point b; nop; }
@budget known: a.enter -> b.enter |}
  in
  (* The timing analysis knows x = 0 here. A phase certificate from an
     unconstrained start must account for both branches. *)
  let program limit = Compiler.compile_string (code ^ limit ^ ";") in
  let narrow = program "<= 1 cycles" in
  assert (Int64.equal (List.hd_exn narrow.budgets).bs_max_ticks 1L);
  reject "does not prove" (fun () -> Compiler.emit_cert narrow);
  reject "does not prove" (fun () -> Compiler.emit_cert ~budget_name:"known" narrow);
  reject "does not prove" (fun () -> Compiler.emit_cert (program "<= 419 ns"));
  let c = Compiler.emit_cert (program "in 20 ns..420 ns") in
  assert (c.lean_check_cert_ok && c.claimed_min_ticks = 1 && c.claimed_max_ticks = 21);
  let give_args ?budget_name () =
    Compiler.emit_cert ?budget_name ~from_ev:("a", Ast.Enter) ~to_ev:("b", Ast.Enter) narrow
  in
  assert ((give_args ()).claimed_max_ticks = 21);
  reject "either --budget" (give_args ~budget_name:"known");
  let pair name =
    Compiler.compile_string
      (code ^ "== 1 cycles; @budget " ^ name ^ ": b.enter -> a.enter == 1 cycles;")
  in
  assert (String.equal (Compiler.emit_cert (pair "other")).budget_name "other");
  reject "duplicate budget" (fun () -> Compiler.emit_cert (pair "known"));
  let span body =
    Compiler.compile_string ("protocol spin { clk 50 MHz; } " ^ body)
  in
  let same = span "loop { @point a; nop; nop; } @budget same: a.enter -> a.done == 0 cycles;" in
  reject "same-instruction" (fun () -> Compiler.emit_cert same);
  let multi =
    span
      {|loop { @point a; nop; @point b; nop; @point a; nop; }
@budget total: a.enter -> b.enter in 1 cycles..2 cycles;|}
  in
  reject "multiple addresses" (fun () -> Compiler.emit_cert multi);
  let single = Compiler.emit_cert (span "nop;") in
  assert (single.claimed_max_ticks = 1 && Poly.equal single.end_ev.ev_kind Cert.EvAttempt)
;;
