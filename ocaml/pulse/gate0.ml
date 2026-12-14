(* Shared JSON encoders and Gate-0 / browser-API entrypoints.
   Runs identically on native 64-bit OCaml and 32-bit js_of_ocaml. *)

open Wirelingo_asm
open Wirelingo_sim

let json_escape s =
  let b = Buffer.create (String.length s + 8) in
  Buffer.add_char b '"';
  String.iter
    (fun c ->
       match c with
       | '"' -> Buffer.add_string b "\\\""
       | '\\' -> Buffer.add_string b "\\\\"
       | '\n' -> Buffer.add_string b "\\n"
       | '\r' -> Buffer.add_string b "\\r"
       | '\t' -> Buffer.add_string b "\\t"
       | c when Char.code c < 0x20 ->
         Buffer.add_string b (Printf.sprintf "\\u%04x" (Char.code c))
       | c -> Buffer.add_char b c)
    s;
  Buffer.add_char b '"';
  Buffer.contents b
;;

let j_str s = json_escape s
let j_int n = string_of_int n
let j_bool b = if b then "true" else "false"
let j_arr xs = "[" ^ String.concat "," xs ^ "]"
let j_obj kvs = "{" ^ String.concat "," (List.map (fun (k, v) -> j_str k ^ ":" ^ v) kvs) ^ "}"
let j_int_list l = j_arr (List.map j_int l)
let j_str_list l = j_arr (List.map j_str l)
let j_u32_num w = Isa.u32_to_string w
let j_u32_hex w = j_str (Isa.u32_hex8 w)

let version_json () =
  j_obj
    [ "ocaml_int_size", j_int Sys.int_size
    ; "zarith", j_str "zarith"
    ; "profile", j_str Host.pkg3.pname
    ; "bank_words", j_int Host.pkg3.bank_words
    ]
;;

let assemble_json ?(defines = []) ?(base = 0) source =
  try
    let prog = Asm.assemble source ~defines in
    let b = Buffer.create 1024 in
    Asm.dump b prog;
    let relocated =
      try Some (Asm.relocate prog base) with
      | Invalid_argument _ -> None
    in
    let listing =
      try Some (Asm.listing prog base) with
      | Invalid_argument _ -> None
    in
    j_obj
      [ "ok", j_bool true
      ; "name", j_str prog.name
      ; "words_hex", j_arr (List.map j_u32_hex prog.words)
      ; "words_u32", j_arr (List.map j_u32_num prog.words)
      ; "reloc", j_int_list prog.reloc
      ; "data", j_int_list prog.data
      ; "wrap_bottom", j_int prog.wrap_bottom
      ; "wrap_top", j_int (Option.get prog.wrap_top)
      ; "dump", j_str (Buffer.contents b)
      ; ( "relocated_hex"
        , match relocated with
          | None -> "null"
          | Some ws -> j_arr (List.map j_u32_hex ws) )
      ; ( "listing"
        , match listing with
          | None -> "null"
          | Some s -> j_str s )
      ]
  with
  | Asm.Asm_error msg -> j_obj [ "ok", j_bool false; "kind", j_str "error"; "message", j_str msg ]
  | Asm.Crash t -> j_obj [ "ok", j_bool false; "kind", j_str "crash"; "message", j_str t ]
  | Invalid_argument msg ->
    j_obj [ "ok", j_bool false; "kind", j_str "invalid_arg"; "message", j_str msg ]
;;

let load_program_json ?(defines = []) ?(core = 0) ?base source =
  try
    let prog = Asm.assemble source ~defines in
    let writes = Host.load_program ~profile:Host.pkg3 ?base core prog Host.no_overrides in
    let cfg = Host.core_config prog Host.no_overrides in
    let j_write (a, d) =
      j_obj
        [ "addr", j_int (Z.to_int a)
        ; "data_dec", j_str (Z.to_string d)
        ; "data_hex", j_str (Isa.u32_hex8 (Isa.u32_of_z d))
        ]
    in
    j_obj
      [ "ok", j_bool true
      ; "writes", j_arr (List.map j_write writes)
      ; ( "config"
        , j_obj
            [ "clkdiv", j_str (Z.to_string cfg.clkdiv)
            ; "pinctrl0", j_str (Z.to_string cfg.pinctrl0)
            ; "pinctrl1", j_str (Z.to_string cfg.pinctrl1)
            ; "shiftctrl", j_str (Z.to_string cfg.shiftctrl)
            ] )
      ]
  with
  | Asm.Asm_error msg ->
    j_obj [ "ok", j_bool false; "kind", j_str "asm_error"; "message", j_str msg ]
  | Host.Value_error msg ->
    j_obj [ "ok", j_bool false; "kind", j_str "value_error"; "message", j_str msg ]
  | Invalid_argument msg ->
    j_obj [ "ok", j_bool false; "kind", j_str "invalid_arg"; "message", j_str msg ]
;;

(* Gate-0 arithmetic / chip semantics self-test vector runner:
   exercises every 32-bit hazard in native OCaml and js_of_ocaml identically. *)
let run_chip_vectors_json () =
  (* 1. Assembler .data / .word 32-bit edge values and out-of-range diagnostics *)
  let asm_cases =
    [ "data_msb", ".program t\n.data 0x80000000\n"
    ; "data_all1", ".program t\n.data 0xFFFFFFFF\n"
    ; "word_neg1", ".program t\n.word -1\n"
    ; "word_i32min", ".program t\n.word -0x80000000\n"
    ; "data_expr_shift", ".program t\n.data (1 << 31) | 0x55AA\n"
    ; "err_u32_overflow", ".program t\n.data 0x100000000\n"
    ; "err_i32_underflow", ".program t\n.data -0x80000001\n"
    ; "err_word_huge", ".program t\n.word 1 << 40\n"
    ]
    |> List.map (fun (k, src) -> k, assemble_json src)
  in
  (* 2. Host.load_program with .data 0x80000000 / 0xFFFFFFFF and pin_owner bit 31 *)
  let host_data_load =
    load_program_json
      ~core:0
      ".program t\n    nop\n.data 0x80000000\n.data 0xFFFFFFFF\n"
  in
  let pown = Host.pin_owner_writes ~profile:Host.pkg3 [ 15, 2; 31, 2; 8, 1 ] in
  let host_pown_json =
    j_arr
      (List.map
         (fun (a, d) ->
            j_obj
              [ "addr", j_int a
              ; "data_hex", j_u32_hex d
              ; "data_dec", j_str (Isa.u32_to_string d)
              ])
         pown)
  in
  (* 3. 31/32-bit shifts, IN/OUT 32, MOV ~ / ::, rotr32, table read of 0xFFFFFFFF, state_line/load_state roundtrip *)
  let shift_src =
    {|.program shift32
.shift_out right 32
.shift_in left 32
    pull block
    out r0, 16
    out r1, 16
    mov osr, [r2]
    mov isr, ~osr
    push noblock
    mov isr, ::osr
    push noblock
    in osr, 32
    push noblock
    out isr, 31
    push noblock
    ldi r3, 0
    halt
.data 0xFFFFFFFF
.data 0x80000001
|}
  in
  let shift_prog = Asm.assemble shift_src ~defines:[] in
  let mh_shift = Modelhost.create ~bank_words:256 ~fifo_depth:8 ~ncores:3 ~nbanks:3 () in
  let shift_writes =
    Host.load_program ~profile:Host.pkg3 ~base:0 0 shift_prog Host.no_overrides
    |> List.map (fun (a, d) -> Z.to_int a, Isa.u32_of_z d)
  in
  Modelhost.apply mh_shift shift_writes;
  (* Set r2 = index of .data 0xFFFFFFFF (word 13) *)
  let tbl_idx = List.hd shift_prog.data in
  Modelhost.write mh_shift (Chip.core_base + Chip.c_r0 + 2) tbl_idx;
  Modelhost.push mh_shift 0 (Isa.u32_of_z (Z.of_string "0x80000001"));
  Modelhost.start mh_shift 1;
  (* Run until table read is in flight (c.tbl = Some 0xFFFFFFFF) to test state_line/load_state *)
  let saw_tbl_all1 = ref false in
  let tbl_roundtrip_ok = ref false in
  let b = Buffer.create 4096 in
  for _ = 1 to 80 do
    Modelhost.step_chip mh_shift;
    let c0 = mh_shift.chip.cores.(0) in
    match c0.tbl with
    | Some w when w = Isa.m32 ->
      saw_tbl_all1 := true;
      Buffer.clear b;
      Chip.state_line b mh_shift.chip;
      let line1 = Buffer.contents b in
      let chip2 = Chip.create ~bank_words:256 ~ncores:3 ~nbanks:3 ~fifo_depth:8 in
      Chip.load_state chip2 line1;
      Buffer.clear b;
      Chip.state_line b chip2;
      let line2 = Buffer.contents b in
      tbl_roundtrip_ok := line1 = line2 && chip2.cores.(0).tbl = Some Isa.m32
    | _ -> ()
  done;
  let c0s = mh_shift.chip.cores.(0) in
  let shift_res =
    j_obj
      [ "r0", j_int c0s.r.(0)
      ; "r1", j_int c0s.r.(1)
      ; "osr_hex", j_u32_hex c0s.osr
      ; "rxf_hex", j_arr (List.map j_u32_hex c0s.rxf)
      ; "rxf_dec", j_arr (List.map (fun w -> j_str (Isa.u32_to_string w)) c0s.rxf)
      ; "saw_tbl_all1", j_bool !saw_tbl_all1
      ; "tbl_roundtrip_ok", j_bool !tbl_roundtrip_ok
      ; "halted", j_int c0s.halted
      ]
  in
  (* 4. CRC-32 with standard polynomial 0x04C11DB7 AND high-bit polynomial 0xEDB88320 *)
  let run_crc32 poly_str init_str msg =
    let poly_z = Z.of_string poly_str in
    let poly_lo = Z.to_int (Z.logand poly_z (Z.of_int 0xFFFF)) in
    let poly_hi = Z.to_int (Z.logand (Z.shift_right poly_z 16) (Z.of_int 0xFFFF)) in
    let init_w = Isa.u32_of_z (Z.of_string init_str) in
    (* CRCCTRL: poly[15:0] | (crc_w[3:0] << 16) | (in_tap << 20) | (out_tap << 21) | (crc_w[4] << 23)
       For width=32: crc_w = 31 = 0b11111 -> low4=15, hi1=1, out_tap=1 *)
    let crcctrl = poly_lo lor (15 lsl 16) lor (1 lsl 21) lor (1 lsl 23) in
    let crc_src =
      {|.program crc32_test
.shift_out left 8
    ldi r0, NBYTES
byte_loop:
    pull block
    ldi r1, 7
bit_loop:
    out null, 1
    jmp r1--, bit_loop
    jmp r0--, byte_loop
    halt
|}
    in
    let n = String.length msg in
    let prog = Asm.assemble crc_src ~defines:[ "NBYTES", string_of_int (n - 1) ] in
    let mh = Modelhost.create ~bank_words:256 ~fifo_depth:16 ~ncores:3 ~nbanks:3 () in
    let writes =
      Host.load_program ~profile:Host.pkg3 ~base:0 0 prog Host.no_overrides
      |> List.map (fun (a, d) -> Z.to_int a, Isa.u32_of_z d)
    in
    Modelhost.apply mh writes;
    Modelhost.write mh (Chip.core_base + Chip.c_crcctrl) crcctrl;
    Modelhost.write mh (Chip.core_base + Chip.c_poly_hi) poly_hi;
    Modelhost.write mh (Chip.core_base + Chip.c_crc) init_w;
    for i = 0 to n - 1 do
      let byte = Char.code msg.[i] in
      Modelhost.push mh 0 (byte lsl 24)
    done;
    Modelhost.start mh 1;
    Modelhost.step ~n:400 mh;
    let crc_val = Chip.read mh.chip (Chip.core_base + Chip.c_crc) in
    Isa.u32_hex8 crc_val
  in
  let crc_ieee = run_crc32 "0x04C11DB7" "0xFFFFFFFF" "123456789" in
  let crc_msb_poly = run_crc32 "0xEDB88320" "0x80000001" "123456789" in
  (* 5. Unsigned 16-bit compares (CMP + CMPW), ADD carry, SUB borrow, counter wrap (ticks & r3--) *)
  let alu_src =
    {|.program alu_wrap
    ldi r0, 0xFFFF
    ldi r1, 0x8000
    cmp r1, 0x7FFF
    mov r2, status
    in r2, 16
    cmpw r0, 0xFFFF
    mov r2, status
    in r2, 16
    push noblock
    cmpw r1, 0x8001
    mov r2, status
    in r2, 16
    add r0, 1
    mov r2, status
    in r2, 16
    push noblock
    ldi r3, 0
    sub r3, 1
    mov r2, status
    in r2, 16
    in r3, 16
    push noblock
    halt
|}
  in
  let alu_prog = Asm.assemble alu_src ~defines:[] in
  let mh_alu = Modelhost.create ~bank_words:256 ~fifo_depth:8 ~ncores:3 ~nbanks:3 () in
  Modelhost.apply
    mh_alu
    (Host.load_program ~profile:Host.pkg3 ~base:0 0 alu_prog Host.no_overrides
     |> List.map (fun (a, d) -> Z.to_int a, Isa.u32_of_z d));
  Modelhost.start mh_alu 1;
  Modelhost.step ~n:80 mh_alu;
  let alu_res =
    j_obj
      [ "rxf_hex", j_arr (List.map j_u32_hex mh_alu.chip.cores.(0).rxf)
      ; "r0", j_int mh_alu.chip.cores.(0).r.(0)
      ; "r3", j_int mh_alu.chip.cores.(0).r.(3)
      ; "z", j_int mh_alu.chip.cores.(0).z
      ; "c", j_int mh_alu.chip.cores.(0).c
      ]
  in
  (* 6. Fractional divider carry (1.5 and 1.99609375) + 16-bit ticks counter wrap 0xFFFF -> 0 *)
  let div_src =
    {|.program div_ticks
.clkdiv 1.5
.wrap_target
    pin 8, toggle
.wrap
|}
  in
  let div_prog = Asm.assemble div_src ~defines:[] in
  let mh_div = Modelhost.create ~bank_words:256 ~fifo_depth:8 ~ncores:3 ~nbanks:3 () in
  Modelhost.apply mh_div (Host.pin_owner_writes ~profile:Host.pkg3 [ 8, 0 ]);
  Modelhost.apply
    mh_div
    (Host.load_program ~profile:Host.pkg3 ~base:0 0 div_prog Host.no_overrides
     |> List.map (fun (a, d) -> Z.to_int a, Isa.u32_of_z d));
  Modelhost.start mh_div 1;
  let toggle_cycles = ref [] in
  let prev_uo = ref (-1) in
  for cyc = 0 to 29 do
    Modelhost.step_chip mh_div;
    let uo, _, _ = Chip.outputs mh_div.chip in
    let bit = uo land 1 in
    if bit <> !prev_uo
    then (
      toggle_cycles := (cyc + 1, bit) :: !toggle_cycles;
      prev_uo := bit)
  done;
  (* Check ticks wrap around 0xFFFF -> 0 -> 1 *)
  let mh_wrap = Modelhost.create ~bank_words:256 ~fifo_depth:8 ~ncores:3 ~nbanks:3 () in
  let wrap_prog = Asm.assemble ".program w\n    mov r0, ticks\n    mov r1, ticks\n    mov r2, ticks\n    halt\n" ~defines:[] in
  Modelhost.apply
    mh_wrap
    (Host.load_program ~profile:Host.pkg3 ~base:0 0 wrap_prog Host.no_overrides
     |> List.map (fun (a, d) -> Z.to_int a, Isa.u32_of_z d));
  Modelhost.start mh_wrap 1;
  Modelhost.step_chip mh_wrap; (* latch ctrl_pend *)
  mh_wrap.chip.cores.(0).ticks <- 0xFFFE;
  Modelhost.step ~n:10 mh_wrap;
  let wrap_ticks =
    [ mh_wrap.chip.cores.(0).r.(0)
    ; mh_wrap.chip.cores.(0).r.(1)
    ; mh_wrap.chip.cores.(0).r.(2)
    ; mh_wrap.chip.cores.(0).ticks
    ]
  in
  (* 7. rotr32 via IN PINS with in_base=31 and pin 31 toggled *)
  let rot_src =
    {|.program rot_test
.in_pins 31
    pin 31, hi
    in pins, 32
    push noblock
    halt
|}
  in
  let rot_prog = Asm.assemble rot_src ~defines:[] in
  let mh_rot = Modelhost.create ~bank_words:256 ~fifo_depth:8 ~ncores:3 ~nbanks:3 () in
  Modelhost.apply mh_rot (Host.pin_owner_writes ~profile:Host.pkg3 [ 31, 0 ]);
  Modelhost.apply
    mh_rot
    (Host.load_program ~profile:Host.pkg3 ~base:0 0 rot_prog Host.no_overrides
     |> List.map (fun (a, d) -> Z.to_int a, Isa.u32_of_z d));
  Modelhost.start mh_rot 1;
  Modelhost.step ~n:20 mh_rot;
  let rot_rxf = List.map j_u32_hex mh_rot.chip.cores.(0).rxf in
  let rot_pout = j_u32_hex mh_rot.chip.pin_out in
  (* 8. v0.4 architectural contract: ID 0x50453304, 8-bit PIN_OE, 32-bit PIN_OUT,
        and LINE RX remap guard / abort flags LINESTAT[21:20]. *)
  let mh_v4 = Modelhost.create ~bank_words:256 ~fifo_depth:8 ~ncores:3 ~nbanks:3 () in
  let v4_id = Chip.read mh_v4.chip Chip.a_id in
  let mask81 = Isa.u32_of_z (Z.of_string "0x80000081") in
  Modelhost.write mh_v4 Chip.a_pout mask81;
  Modelhost.write mh_v4 Chip.a_poe mask81;
  let v4_pout = Chip.read mh_v4.chip Chip.a_pout in
  let v4_poe = Chip.read mh_v4.chip Chip.a_poe in
  (* Idle remap (pad 2 -> pad 3): RX_WAIT stays high for 2 cycles [1; 1; 0; 0]. *)
  Modelhost.write mh_v4 0x80D (8 lsl 16);
  Modelhost.write mh_v4 Chip.a_linepins (2 lsl 8);
  Modelhost.write mh_v4 Chip.a_linecfg 0x4001;
  Modelhost.step ~n:4 mh_v4;
  Modelhost.write mh_v4 Chip.a_linepins (3 lsl 8);
  let idle_wait_seq = ref [] in
  for _ = 1 to 4 do
    let st = Chip.read mh_v4.chip Chip.a_linestat in
    idle_wait_seq := ((st lsr 21) land 1) :: !idle_wait_seq;
    Modelhost.step_chip mh_v4
  done;
  (* Active-frame remap (edge on pad 3 starts RX, remap pad 3 -> pad 4 truncates):
     RX_ABORT (bit 20) and END_PEND (bit 18) set; RX_WAIT stays high until end consumed;
     disabling EN=0 clears RX_ABORT. *)
  mh_v4.ext_oe <- 1 lsl 3;
  mh_v4.uio <- 1 lsl 3;
  Modelhost.step ~n:4 mh_v4;
  let stat_before_remap = Chip.read mh_v4.chip Chip.a_linestat in
  Modelhost.write mh_v4 Chip.a_linepins (4 lsl 8);
  let active_wait_seq = ref [] in
  for _ = 1 to 4 do
    let st = Chip.read mh_v4.chip Chip.a_linestat in
    active_wait_seq := ((st lsr 21) land 1) :: !active_wait_seq;
    Modelhost.step_chip mh_v4
  done;
  let stat_after_remap = Chip.read mh_v4.chip Chip.a_linestat in
  Modelhost.write mh_v4 Chip.a_linecfg 0;
  let stat_after_disable = Chip.read mh_v4.chip Chip.a_linestat in
  let v04_contract =
    j_obj
      [ "id_hex", j_u32_hex v4_id
      ; "pout_hex", j_u32_hex v4_pout
      ; "poe_hex", j_u32_hex v4_poe
      ; "idle_wait_seq", j_int_list (List.rev !idle_wait_seq)
      ; "rx_on_before_remap", j_int ((stat_before_remap lsr 17) land 1)
      ; "active_wait_seq", j_int_list (List.rev !active_wait_seq)
      ; "rx_abort_after_remap", j_int ((stat_after_remap lsr 20) land 1)
      ; "end_pend_after_remap", j_int ((stat_after_remap lsr 18) land 1)
      ; "rx_abort_after_disable", j_int ((stat_after_disable lsr 20) land 1)
      ]
  in
  j_obj
    [ "asm_cases", j_obj asm_cases
    ; "host_data_load", host_data_load
    ; "host_pown", host_pown_json
    ; "shift32", shift_res
    ; "crc32_ieee_123456789", j_str crc_ieee
    ; "crc32_msb_poly_123456789", j_str crc_msb_poly
    ; "alu_wrap", alu_res
    ; ( "div15_toggles"
      , j_arr
          (List.map
             (fun (c, b) -> j_arr [ j_int c; j_int b ])
             (List.rev !toggle_cycles)) )
    ; "ticks_wrap", j_int_list wrap_ticks
    ; "rot31_rxf_hex", j_arr rot_rxf
    ; "rot31_pout_hex", rot_pout
    ; "v04_contract", v04_contract
    ]
;;

let j_exchange (ex : Pulse_teach.exchange) =
  j_obj
    [ "request", j_int_list ex.request
    ; "turnaround", j_int ex.turnaround
    ; "reply", j_int_list ex.reply
    ]
;;

let j_edges edges =
  j_arr (List.map (fun (t, v) -> j_arr [ j_int t; j_int v ]) edges)
;;

let j_capture_edges edges =
  j_arr (List.map (fun (t, v) -> j_arr [ Int64.to_string t; j_int v ]) edges)
;;

let j_trial (t : Pulse_teach.trial_result) =
  j_obj
    [ "label", j_str t.label
    ; "request_ticks", j_int_list t.request_ticks
    ; "expect_reply", j_bool t.expect_reply
    ; "input_edges_ticks", j_edges t.input_edges_ticks
    ; "reply_edges_ticks", j_edges t.reply_edges_ticks
    ; "reply_edges_after_request", j_int_list t.reply_edges_after_request
    ; "observed_until_after_request", j_int t.observed_until_after_request
    ; "observed_until_ticks", j_int t.observed_until_ticks
    ; "cycles_used", j_int t.cycles_used
    ; "truncated", j_bool t.truncated
    ; "passed", j_bool t.passed
    ; "detail", j_str t.detail
    ]
;;

let j_sensor_run (r : Pulse_teach.sensor_run) =
  let req_cap = La.channel_edges r.capture.capture 0 in
  let rep_cap = La.channel_edges r.capture.capture 1 in
  j_obj
    [ "sensor", j_str r.sensor_name
    ; "learned", j_exchange r.capture.learned
    ; "raw_words_hex", j_arr (List.map j_u32_hex r.capture.raw_words)
    ; "capture_end_tick", Int64.to_string r.capture.capture.end_tick
    ; "capture_cycles", j_int r.capture.cycles_used
    ; "capture_truncated", j_bool r.capture.truncated
    ; "capture_request_edges", j_capture_edges req_cap
    ; "capture_reply_edges", j_capture_edges rep_cap
    ; "pasm", j_str r.compiled.source
    ; "assembly_sha256", j_str r.compiled.sha256
    ; "code_words", j_int r.compiled.code_words
    ; "bank_words", j_int r.compiled.bank_words
    ; "quiet_ticks", j_int r.compiled.quiet_ticks
    ; "request_gap_ticks", j_int r.compiled.request_gap_ticks
    ; "words_hex", j_arr (List.map j_u32_hex r.compiled.program.words)
    ; "relocated_words_hex", j_arr (List.map j_u32_hex r.compiled.relocated_words)
    ; ( "register_writes"
      , j_arr
          (List.map
             (fun (a, d) -> j_obj [ "addr", j_int a; "data_hex", j_u32_hex d ])
             r.compiled.register_writes) )
    ; "trials", j_arr (List.map j_trial r.trials)
    ; "valid_passed", j_int r.valid_passed
    ; "valid_total", j_int r.valid_total
    ; "invalid_passed", j_int r.invalid_passed
    ; "invalid_total", j_int r.invalid_total
    ]
;;

let pulse_teach_seed_json ?(tolerance = 2) ?(max_cycles = 100_000) seed_str =
  try
    let max_cycles = max 1000 (min 500_000 max_cycles) in
    let seed, run_a, run_b =
      Pulse_teach.run_seed_suite ~tolerance ~max_cycles_per_trial:max_cycles seed_str
    in
    j_obj
      [ "ok", j_bool true
      ; "seed_input", j_str seed_str
      ; "seed_decimal", j_str (Z.to_string seed)
      ; "tolerance_ticks", j_int tolerance
      ; "max_cycles_per_trial", j_int max_cycles
      ; "valid_passed", j_int (run_a.valid_passed + run_b.valid_passed)
      ; "valid_total", j_int (run_a.valid_total + run_b.valid_total)
      ; "invalid_passed", j_int (run_a.invalid_passed + run_b.invalid_passed)
      ; "invalid_total", j_int (run_a.invalid_total + run_b.invalid_total)
      ; "sensors", j_arr [ j_sensor_run run_a; j_sensor_run run_b ]
      ]
  with
  | Host.Value_error msg | Asm.Asm_error msg | Invalid_argument msg ->
    j_obj [ "ok", j_bool false; "message", j_str msg ]
;;

let pulse_teach_custom_json
      ~request
      ~turnaround
      ~reply
      ~tolerance
      ~probe_in
      ~probe_out
      ~max_cycles
  =
  try
    let max_cycles = max 1000 (min 500_000 max_cycles) in
    let ex = { Pulse_teach.request; turnaround; reply } in
    (* Validate early before teaching *)
    ignore (Pulse_teach.assembly ~tolerance ex);
    let capture = Pulse_teach.teach_on_chip ~max_cycles ex in
    let compiled = Pulse_teach.compile_exchange ~tolerance capture.learned in
    let mh = Pulse_teach.create_loaded_chip compiled in
    let check_in_tol pat =
      List.length pat = List.length capture.learned.request
      && List.for_all2 (fun a b -> abs (a - b) <= tolerance) pat capture.learned.request
    in
    let t_in =
      Pulse_teach.run_trial_on_mh
        ~max_cycles
        ~mh
        ~ex:capture.learned
        ~tolerance
        ~label:"in_tolerance_probe"
        ~pattern:probe_in
        ~expect_reply:(check_in_tol probe_in)
        ()
    in
    let t_out =
      Pulse_teach.run_trial_on_mh
        ~max_cycles
        ~mh
        ~ex:capture.learned
        ~tolerance
        ~label:"out_of_tolerance_probe"
        ~pattern:probe_out
        ~expect_reply:(check_in_tol probe_out)
        ()
    in
    let req_cap = La.channel_edges capture.capture 0 in
    let rep_cap = La.channel_edges capture.capture 1 in
    j_obj
      [ "ok", j_bool true
      ; "tolerance_ticks", j_int tolerance
      ; "max_cycles", j_int max_cycles
      ; "learned", j_exchange capture.learned
      ; "raw_words_hex", j_arr (List.map j_u32_hex capture.raw_words)
      ; "capture_end_tick", Int64.to_string capture.capture.end_tick
      ; "capture_cycles", j_int capture.cycles_used
      ; "capture_truncated", j_bool capture.truncated
      ; "capture_request_edges", j_capture_edges req_cap
      ; "capture_reply_edges", j_capture_edges rep_cap
      ; "pasm", j_str compiled.source
      ; "assembly_sha256", j_str compiled.sha256
      ; "code_words", j_int compiled.code_words
      ; "bank_words", j_int compiled.bank_words
      ; "quiet_ticks", j_int compiled.quiet_ticks
      ; "request_gap_ticks", j_int compiled.request_gap_ticks
      ; "words_hex", j_arr (List.map j_u32_hex compiled.program.words)
      ; "relocated_words_hex", j_arr (List.map j_u32_hex compiled.relocated_words)
      ; "in_trial", j_trial t_in
      ; "out_trial", j_trial t_out
      ]
  with
  | Host.Value_error msg | Asm.Asm_error msg | Invalid_argument msg ->
    j_obj [ "ok", j_bool false; "message", j_str msg ]
;;

let pulse_teach_decode_hex_json ?(tolerance = 2) ?(max_cycles = 100_000) hex_text =
  try
    let max_cycles = max 1000 (min 500_000 max_cycles) in
    let tokens = Pyre.split_ws hex_text in
    let words =
      List.map
        (fun tok ->
           let clean =
             if Pyre.starts_with ~prefix:"0x" tok || Pyre.starts_with ~prefix:"0X" tok
             then String.sub tok 2 (String.length tok - 2)
             else tok
           in
           let z =
             try Z.of_string_base 16 clean with
             | Invalid_argument _ ->
               Host.value_error (Printf.sprintf "invalid hex FIFO word: '%s'" tok)
           in
           if Z.sign z < 0 || Z.geq z Isa.z_u32_limit
           then Host.value_error (Printf.sprintf "FIFO word out of 32-bit range: '%s'" tok);
           Isa.u32_of_z z)
        tokens
    in
    let capture = La.decode_records ~mask:3 words in
    let learned = Pulse_teach.from_decoded_capture capture in
    let compiled = Pulse_teach.compile_exchange ~tolerance learned in
    let mh = Pulse_teach.create_loaded_chip compiled in
    let t_exact =
      Pulse_teach.run_trial_on_mh
        ~max_cycles
        ~mh
        ~ex:learned
        ~tolerance
        ~label:"exact"
        ~pattern:learned.request
        ~expect_reply:true
        ()
    in
    let outside_pat =
      match learned.request with
      | a :: b :: rest -> a :: (b + tolerance + 1) :: rest
      | a :: rest -> (a + tolerance + 1) :: rest
      | [] -> []
    in
    let t_outside =
      Pulse_teach.run_trial_on_mh
        ~max_cycles
        ~mh
        ~ex:learned
        ~tolerance
        ~label:"outside_1_+1"
        ~pattern:outside_pat
        ~expect_reply:false
        ()
    in
    j_obj
      [ "ok", j_bool true
      ; "tolerance_ticks", j_int tolerance
      ; "learned", j_exchange learned
      ; "raw_words_hex", j_arr (List.map j_u32_hex words)
      ; "capture_end_tick", Int64.to_string capture.end_tick
      ; "capture_request_edges", j_capture_edges (La.channel_edges capture 0)
      ; "capture_reply_edges", j_capture_edges (La.channel_edges capture 1)
      ; "pasm", j_str compiled.source
      ; "assembly_sha256", j_str compiled.sha256
      ; "code_words", j_int compiled.code_words
      ; "bank_words", j_int compiled.bank_words
      ; "quiet_ticks", j_int compiled.quiet_ticks
      ; "request_gap_ticks", j_int compiled.request_gap_ticks
      ; "words_hex", j_arr (List.map j_u32_hex compiled.program.words)
      ; "relocated_words_hex", j_arr (List.map j_u32_hex compiled.relocated_words)
      ; "register_write_count", j_int (List.length compiled.register_writes)
      ; "in_trial", j_trial t_exact
      ; "out_trial", j_trial t_outside
      ]
  with
  | Host.Value_error msg | Asm.Asm_error msg | Invalid_argument msg ->
    j_obj [ "ok", j_bool false; "message", j_str msg ]
;;

(* Incremental/interruptible UI helpers: prepare seed + capture + compile without
   running all 26 trials synchronously, then run one trial per UI tick so Stop
   immediately halts in-flight suites. *)
let pulse_teach_seed_prepare_json ?(tolerance = 2) ?(max_cycles = 100_000) seed_str =
  try
    let max_cycles = max 1000 (min 500_000 max_cycles) in
    let seed = Pyrandom.seed_of_string seed_str in
    let ex_a, ex_b = Pulse_teach.examples_of_seed_z seed in
    let prep name other_req ex =
      let cap = Pulse_teach.teach_on_chip ~max_cycles ex in
      let comp = Pulse_teach.compile_exchange ~tolerance cap.learned in
      let cases = Pulse_teach.canonical_cases ~other_request:other_req ~tolerance cap.learned in
      let j_case (label, pat, expect_reply) =
        j_obj
          [ "label", j_str label
          ; "pattern", j_int_list pat
          ; "expect_reply", j_bool expect_reply
          ]
      in
      j_obj
        [ "sensor", j_str name
        ; "learned", j_exchange cap.learned
        ; "raw_words_hex", j_arr (List.map j_u32_hex cap.raw_words)
        ; "capture_end_tick", Int64.to_string cap.capture.end_tick
        ; "capture_cycles", j_int cap.cycles_used
        ; "capture_truncated", j_bool cap.truncated
        ; "capture_request_edges", j_capture_edges (La.channel_edges cap.capture 0)
        ; "capture_reply_edges", j_capture_edges (La.channel_edges cap.capture 1)
        ; "pasm", j_str comp.source
        ; "assembly_sha256", j_str comp.sha256
        ; "code_words", j_int comp.code_words
        ; "bank_words", j_int comp.bank_words
        ; "quiet_ticks", j_int comp.quiet_ticks
        ; "request_gap_ticks", j_int comp.request_gap_ticks
        ; "words_hex", j_arr (List.map j_u32_hex comp.program.words)
        ; "relocated_words_hex", j_arr (List.map j_u32_hex comp.relocated_words)
        ; "register_write_count", j_int (List.length comp.register_writes)
        ; "cases", j_arr (List.map j_case cases)
        ]
    in
    j_obj
      [ "ok", j_bool true
      ; "seed_input", j_str seed_str
      ; "seed_decimal", j_str (Z.to_string seed)
      ; "tolerance_ticks", j_int tolerance
      ; "max_cycles", j_int max_cycles
      ; "sensors", j_arr [ prep "A" ex_b.request ex_a; prep "B" ex_a.request ex_b ]
      ]
  with
  | Host.Value_error msg | Asm.Asm_error msg | Invalid_argument msg ->
    j_obj [ "ok", j_bool false; "message", j_str msg ]
;;

let pulse_teach_single_trial_json
      ~request
      ~turnaround
      ~reply
      ~tolerance
      ~label
      ~pattern
      ~expect_reply
      ~max_cycles
  =
  try
    let max_cycles = max 1000 (min 500_000 max_cycles) in
    let ex = { Pulse_teach.request; turnaround; reply } in
    let comp = Pulse_teach.compile_exchange ~tolerance ex in
    let mh = Pulse_teach.create_loaded_chip comp in
    let tr =
      Pulse_teach.run_trial_on_mh
        ~max_cycles
        ~mh
        ~ex
        ~tolerance
        ~label
        ~pattern
        ~expect_reply
        ()
    in
    j_obj [ "ok", j_bool true; "trial", j_trial tr ]
  with
  | Host.Value_error msg | Asm.Asm_error msg | Invalid_argument msg ->
    j_obj [ "ok", j_bool false; "message", j_str msg ]
;;
