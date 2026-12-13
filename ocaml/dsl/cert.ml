(* DeadlineCert / PhaseCert synthesizer, Lean checkCert & checkPhaseCert mirror verifiers,
   JSON emitter, and Lean protocol_cert_check wire formatter.
   Schema and verification rules match formal/lean/Wirelingo/DeadlineCert.lean field-for-field. *)

open Ast
open Ir
open Wirelingo_asm

type cert_kind =
  | Cert
  | PhaseCert

let cert_kind_to_string = function
  | Cert -> "CERT"
  | PhaseCert -> "PHASE_CERT"
;;

type event_kind =
  | EvAttempt
  | EvComplete

type event_spec =
  { ev_pc : int
  ; ev_kind : event_kind
  }

type cert_node =
  { pc : int
  ; is_end : bool
  ; loop_reg : int
  ; reg_unconstrained : bool
  ; reg_lo : int
  ; reg_hi : int
  ; rank_slope : int
  ; rank_const : int
  ; rem_min_slope : int
  ; rem_min_const : int
  ; rem_max_slope : int
  ; rem_max_const : int
  ; next_taken : int
  ; next_fallthrough : int
  }

type program_image =
  { words : int list
  ; core_idx : int
  ; entry : int
  ; wrap_bottom : int
  ; wrap_top : int
  }

type core_config =
  { div_int : int
  ; div_frac : int
  ; out_base : int
  ; out_count : int
  ; side_base : int
  ; side_count : int
  ; side_opt : bool
  ; side_pindir : bool
  ; out_shr : bool
  ; autopull : bool
  ; pull_thresh : int
  ; fifo_depth : int
  ; tx_pin : int
  ; owner_lo : int
  ; owner_hi : int
  }

type deadline_cert =
  { cert_kind : cert_kind
  ; protocol : string
  ; budget_name : string
  ; prog : program_image
  ; cfg : core_config
  ; start_ev : event_spec
  ; end_ev : event_spec
  ; start_node_idx : int
  ; claimed_min_ticks : int
  ; claimed_max_ticks : int
  ; claimed_min_clk : int64
  ; claimed_max_clk : int64
  ; nodes : cert_node list
  ; lean_check_cert_ok : bool
  ; lean_check_cert_error : string option
  }

let uniform_owner_word core_idx =
  let c = core_idx land 3 in
  let acc = ref 0 in
  for i = 0 to 15 do
    acc := !acc lor (c lsl (2 * i))
  done;
  !acc
;;

(* --- Exact OCaml mirror of formal/lean/Wirelingo/DeadlineCert.lean --- *)

type lean_jmp_cond =
  | LJAlways
  | LJRegZero of int
  | LJRegNonZero of int
  | LJRegDec of int
  | LJUnsupported of int * int

type lean_decoded =
  | LDJmp of lean_jmp_cond * int * int
  | LDInPins of int * int
  | LDOutPins of int * int
  | LDOutReg of int * int * int
  | LDOutNull of int * int
  | LDPull of bool * bool * int
  | LDMovReg of int * int * int * int
  | LDMovOsr of int * int * int
  | LDLdi of int * int * int
  | LDAlu of int * int * bool * int * int
  | LDPin of int * int * int
  | LDNop of int
  | LDTableRead of int
  | LDHalt of int
  | LDWait of int
  | LDUnsupported of int * int * int

let lean_decode_word w =
  let op = (w lsr 27) land 31 in
  let sd = (w lsr 19) land 255 in
  let x = w land 0x7FFFF in
  match op with
  | 0 ->
    let cond = (x lsr 15) land 15 in
    let sel = (x lsr 10) land 31 in
    let tgt = x land 1023 in
    let rd = sel land 3 in
    let jcond =
      match cond with
      | 0 -> if sel = 1 then LJUnsupported (0, 1) else LJAlways
      | 1 -> LJRegZero rd
      | 2 -> LJRegNonZero rd
      | 3 -> LJRegDec rd
      | _ -> LJUnsupported (cond, sel)
    in
    LDJmp (jcond, tgt, sd)
  | 1 -> LDWait sd
  | 2 ->
    let src = (x lsr 15) land 15 in
    let cnt_raw = x land 31 in
    let n = if cnt_raw = 0 then 32 else cnt_raw in
    if src = 4 then LDInPins (n, sd) else LDUnsupported (op, x, sd)
  | 3 ->
    let dst = (x lsr 15) land 15 in
    let cnt_raw = x land 31 in
    let n = if cnt_raw = 0 then 32 else cnt_raw in
    if dst = 4
    then LDOutPins (n, sd)
    else if dst < 4
    then LDOutReg (dst, n, sd)
    else if dst = 8
    then LDOutNull (n, sd)
    else LDUnsupported (op, x, sd)
  | 5 ->
    let ifempty = ((x lsr 18) land 1) = 1 in
    let block = ((x lsr 17) land 1) = 1 in
    LDPull (ifempty, block, sd)
  | 6 ->
    let dst = (x lsr 15) land 15 in
    let mop = (x lsr 13) land 3 in
    let src = (x lsr 9) land 15 in
    if mop = 3
    then LDTableRead sd
    else if dst = 8 && mop = 0 && src = 8
    then LDNop sd
    else if dst < 4
    then LDMovReg (dst, mop, src, sd)
    else if dst = 7
    then LDMovOsr (mop, src, sd)
    else LDUnsupported (op, x, sd)
  | 8 ->
    if ((x lsr 18) land 1) = 1
    then LDUnsupported (op, x, sd)
    else (
      let rd = (x lsr 16) land 3 in
      let imm = x land 0xFFFF in
      LDLdi (rd, imm, sd))
  | 9 ->
    let aop = (x lsr 16) land 7 in
    let rd = (x lsr 14) land 3 in
    let use_imm = ((x lsr 13) land 1) = 1 in
    let imm_or_rs = x land 8191 in
    LDAlu (aop, rd, use_imm, imm_or_rs, sd)
  | 10 ->
    let action = (x lsr 17) land 3 in
    let pin_idx = x land 31 in
    LDPin (pin_idx, action, sd)
  | 12 -> LDHalt sd
  | _ -> LDUnsupported (op, x, sd)
;;

let lean_is_supported = function
  | LDJmp (LJUnsupported _, _, _) -> false
  | LDJmp _ | LDOutPins _ | LDPull _ | LDLdi _ | LDNop _ -> true
  | LDInPins _
  | LDOutReg _
  | LDOutNull _
  | LDMovReg _
  | LDMovOsr _
  | LDAlu _
  | LDPin _
  | LDTableRead _
  | LDHalt _
  | LDWait _
  | LDUnsupported _ -> false
;;

let lean_is_phase_supported = function
  | LDJmp (LJUnsupported _, _, _) -> false
  | LDJmp _
  | LDOutPins _
  | LDOutReg _
  | LDOutNull _
  | LDPull _
  | LDMovReg _
  | LDMovOsr _
  | LDLdi _
  | LDAlu _
  | LDPin _
  | LDNop _ -> true
  | LDInPins _ | LDTableRead _ | LDHalt _ | LDWait _ | LDUnsupported _ -> false
;;

let lean_is_in_pins = function
  | LDInPins _ -> true
  | _ -> false
;;

let lean_instr_sd = function
  | LDJmp (_, _, sd)
  | LDInPins (_, sd)
  | LDOutPins (_, sd)
  | LDOutReg (_, _, sd)
  | LDOutNull (_, sd)
  | LDPull (_, _, sd)
  | LDMovReg (_, _, _, sd)
  | LDMovOsr (_, _, sd)
  | LDLdi (_, _, sd)
  | LDAlu (_, _, _, _, sd)
  | LDPin (_, _, sd)
  | LDNop sd
  | LDTableRead sd
  | LDHalt sd
  | LDWait sd
  | LDUnsupported (_, _, sd) -> sd
;;

let lean_instr_delay (cfg : core_config) instr =
  let sd = lean_instr_sd instr in
  let dbits = 8 - min cfg.side_count 4 - if cfg.side_opt then 1 else 0 in
  sd land ((1 lsl dbits) - 1)
;;

let lean_owner_at lo hi pin =
  if pin < 16 then (lo lsr (2 * pin)) land 3 else (hi lsr (2 * (pin - 16))) land 3
;;

let affine_le_on a1 b1 a2 b2 lo hi =
  (a1 * lo) + b1 <= (a2 * lo) + b2 && (a1 * hi) + b1 <= (a2 * hi) + b2
;;

let affine_lt_on a1 b1 a2 b2 lo hi =
  (a1 * lo) + b1 < (a2 * lo) + b2 && (a1 * hi) + b1 < (a2 * hi) + b2
;;

let eval_rank u r = (u.rank_slope * r) + u.rank_const
let eval_rem_min u r = (u.rem_min_slope * r) + u.rem_min_const
let eval_rem_max u r = (u.rem_max_slope * r) + u.rem_max_const

let guard b msg = if b then Ok () else Error msg

let check_shift_edge idx u v cost dec r_lo r_hi =
  let ( let* ) = Result.bind in
  let lo' = r_lo - dec in
  let hi' = r_hi - dec in
  let* () =
    guard
      (v.reg_unconstrained || ((not u.reg_unconstrained) && u.loop_reg = v.loop_reg))
      (Printf.sprintf "regMismatch(node=%d)" idx)
  in
  let* () =
    guard
      (v.reg_unconstrained || (v.reg_lo <= lo' && hi' <= v.reg_hi))
      (Printf.sprintf "invariantNotPreserved(node=%d)" idx)
  in
  let* () =
    guard
      (affine_lt_on v.rank_slope v.rank_const u.rank_slope ((u.rank_slope * dec) + u.rank_const) lo' hi')
      (Printf.sprintf "measureNotDecreasing(node=%d)" idx)
  in
  let* () =
    guard
      (affine_le_on
         u.rem_min_slope
         ((u.rem_min_slope * dec) + u.rem_min_const)
         v.rem_min_slope
         (cost + v.rem_min_const)
         lo'
         hi')
      (Printf.sprintf "tickBoundMismatch(min, node=%d)" idx)
  in
  guard
    (affine_le_on
       v.rem_max_slope
       (cost + v.rem_max_const)
       u.rem_max_slope
       ((u.rem_max_slope * dec) + u.rem_max_const)
       lo'
       hi')
    (Printf.sprintf "tickBoundMismatch(max, node=%d)" idx)
;;

let check_const_edge idx u v rd cost new_val r_lo r_hi =
  let ( let* ) = Result.bind in
  let r_target = eval_rank v new_val in
  let rem_min_target = cost + eval_rem_min v new_val in
  let rem_max_target = cost + eval_rem_max v new_val in
  let* () =
    guard (v.reg_unconstrained || v.loop_reg = rd) (Printf.sprintf "regMismatch(node=%d)" idx)
  in
  let* () =
    guard
      (v.reg_unconstrained || (v.reg_lo <= new_val && new_val <= v.reg_hi))
      (Printf.sprintf "invariantNotPreserved(node=%d)" idx)
  in
  let* () =
    guard
      (affine_lt_on 0 r_target u.rank_slope u.rank_const r_lo r_hi)
      (Printf.sprintf "measureNotDecreasing(node=%d)" idx)
  in
  let* () =
    guard
      (affine_le_on u.rem_min_slope u.rem_min_const 0 rem_min_target r_lo r_hi)
      (Printf.sprintf "tickBoundMismatch(min, node=%d)" idx)
  in
  guard
    (affine_le_on 0 rem_max_target u.rem_max_slope u.rem_max_const r_lo r_hi)
    (Printf.sprintf "tickBoundMismatch(max, node=%d)" idx)
;;

let check_common_config (cert : deadline_cert) =
  let ( let* ) = Result.bind in
  let p = cert.prog in
  let c = cert.cfg in
  let base = p.core_idx * 256 in
  let nwords = List.length p.words in
  let* () = guard (p.core_idx >= 0 && p.core_idx < 4) "invalidCoreIdx" in
  (* The affine verifier uses machine ints for slopes and node constants.
     Only certify natural-number calculations which fit, including a one-tick
     decrement substitution and the largest 256-tick instruction cost. *)
  let node_fits u =
    let fits slope offset =
      slope >= 0 && offset >= 0 && offset <= max_int - 256
      && slope <= (max_int - 256 - offset) / (u.reg_hi + 1)
    in
    u.reg_lo >= 0 && u.reg_lo <= u.reg_hi && u.reg_hi <= 65535
    && fits u.rank_slope u.rank_const
    && fits u.rem_min_slope u.rem_min_const
    && fits u.rem_max_slope u.rem_max_const
  in
  let* () = guard (List.for_all node_fits cert.nodes) "affineRangeExceeded" in
  let* () =
    guard
      (cert.claimed_min_ticks >= 0 && cert.claimed_min_ticks <= cert.claimed_max_ticks
       && Int64.of_int cert.claimed_max_ticks <= Int64.div Int64.max_int 65536L
       && cert.claimed_min_clk >= 0L && cert.claimed_min_clk <= cert.claimed_max_clk)
      "invalidTimingBounds"
  in
  let* () = guard (nwords > 0) "emptyProgram" in
  let* () = guard (nwords <= 256) "programTooLarge" in
  let* () = guard (base <= p.entry && p.entry < base + nwords) "invalidEntry" in
  let* () =
    guard (base <= p.wrap_bottom && p.wrap_bottom <= p.wrap_top && p.wrap_top < base + nwords)
      "invalidWrap"
  in
  let* () =
    guard (1 <= c.div_int && c.div_int < 65536 && 0 <= c.div_frac && c.div_frac < 256)
      "invalidDivider"
  in
  let* () =
    guard
      (c.out_base < 32 && c.out_count <= 32 && c.side_base < 32 && c.side_count <= 4 && c.tx_pin < 32)
      "invalidPinConfig"
  in
  guard (lean_owner_at c.owner_lo c.owner_hi c.tx_pin = p.core_idx) "txPinNotOwned"
;;

let check_start_and_bounds (cert : deadline_cert) nodes_arr =
  let ( let* ) = Result.bind in
  let c = cert.cfg in
  let* st =
    if cert.start_node_idx >= 0 && cert.start_node_idx < Array.length nodes_arr
    then Ok nodes_arr.(cert.start_node_idx)
    else Error "invalidStartNode"
  in
  let* () =
    guard ((not st.is_end) && st.pc = cert.start_ev.ev_pc && st.reg_unconstrained) "invalidStartNode"
  in
  let* () =
    guard
      (cert.claimed_min_ticks <= st.rem_min_const && st.rem_max_const <= cert.claimed_max_ticks)
      "startTickBoundMismatch"
  in
  let min_clk = Timing.tick_to_clk_min c.div_int c.div_frac cert.claimed_min_ticks in
  let max_clk = Timing.tick_to_clk_max c.div_int c.div_frac cert.claimed_max_ticks in
  guard (cert.claimed_min_clk <= min_clk && max_clk <= cert.claimed_max_clk) "clockBoundTooTight"
;;

(* Mirror of Lean 4 `Wirelingo.checkCert` (`CERT` command). *)
let verify_lean_cert (cert : deadline_cert) : (unit, string) result =
  let ( let* ) = Result.bind in
  let p = cert.prog in
  let c = cert.cfg in
  let base = p.core_idx * 256 in
  let words_arr = Array.of_list p.words in
  let nwords = Array.length words_arr in
  let fetch pc = if pc / 256 = p.core_idx && pc mod 256 < nwords then words_arr.(pc mod 256) else 0 in
  let pc_seq pc = if pc = p.wrap_top then p.wrap_bottom else (pc + 1) mod 1024 in
  let nodes_arr = Array.of_list cert.nodes in
  let get_node idx t =
    if t >= 0 && t < Array.length nodes_arr
    then Ok nodes_arr.(t)
    else Error (Printf.sprintf "invalidTargetNode(node=%d, target=%d)" idx t)
  in
  let* () = check_common_config cert in
  let* () =
    guard ((not c.autopull) && not c.side_pindir) "unsupportedConfig (autopull or sidePindir)"
  in
  let rec check_words i =
    if i >= nwords
    then Ok ()
    else if lean_is_supported (lean_decode_word words_arr.(i))
    then check_words (i + 1)
    else Error (Printf.sprintf "unsupportedInstruction(pc=%d)" (base + i))
  in
  let* () = check_words 0 in
  let check_node idx u =
    let instr = lean_decode_word (fetch u.pc) in
    let* () =
      guard (base <= u.pc && u.pc < base + nwords) (Printf.sprintf "pcOutOfBankOrBounds(node=%d)" idx)
    in
    let* () =
      if u.reg_unconstrained
      then
        guard
          (u.rank_slope = 0 && u.rem_min_slope = 0 && u.rem_max_slope = 0)
          (Printf.sprintf "unconstrainedSlopeNonZero(node=%d)" idx)
      else
        guard
          (u.reg_lo <= u.reg_hi && u.reg_hi < 65536)
          (Printf.sprintf "invalidRegRange(node=%d)" idx)
    in
    let* () =
      guard (lean_is_supported instr) (Printf.sprintf "unsupportedInstruction(pc=%d)" u.pc)
    in
    if u.is_end
    then (
      let* () = guard (u.pc = cert.end_ev.ev_pc) (Printf.sprintf "endPcMismatch(node=%d)" idx) in
      let* () =
        guard
          (u.rem_min_slope = 0 && u.rem_min_const = 0 && u.rem_max_slope = 0 && u.rem_max_const = 0)
          (Printf.sprintf "invalidEndNode(node=%d)" idx)
      in
      if cert.end_ev.ev_kind = EvComplete
      then (
        match instr with
        | LDPull (_, true, _) -> Error (Printf.sprintf "blockingInstrInsideTx(node=%d)" idx)
        | _ -> Ok ())
      else Ok ())
    else (
      let* () =
        guard (u.pc <> cert.end_ev.ev_pc) (Printf.sprintf "nonEndAtEndPc(node=%d)" idx)
      in
      let cost = 1 + lean_instr_delay c instr in
      let r_lo = if u.reg_unconstrained then 0 else u.reg_lo in
      let r_hi = if u.reg_unconstrained then 65535 else u.reg_hi in
      match instr with
      | LDLdi (rd, imm, _) ->
        let* v = get_node idx u.next_taken in
        let* () = guard (v.pc = pc_seq u.pc) (Printf.sprintf "targetPcMismatch(node=%d)" idx) in
        if rd = v.loop_reg
        then check_const_edge idx u v rd cost (imm land 0xFFFF) r_lo r_hi
        else check_shift_edge idx u v cost 0 r_lo r_hi
      | LDOutPins _ | LDNop _ ->
        let* v = get_node idx u.next_taken in
        let* () = guard (v.pc = pc_seq u.pc) (Printf.sprintf "targetPcMismatch(node=%d)" idx) in
        check_shift_edge idx u v cost 0 r_lo r_hi
      | LDPull (_, block, _) ->
        let* () = guard (not block) (Printf.sprintf "blockingInstrInsideTx(node=%d)" idx) in
        let* v = get_node idx u.next_taken in
        let* () = guard (v.pc = pc_seq u.pc) (Printf.sprintf "targetPcMismatch(node=%d)" idx) in
        check_shift_edge idx u v cost 0 r_lo r_hi
      | LDJmp (LJAlways, target, _) ->
        let* v = get_node idx u.next_taken in
        let* () =
          guard (v.pc = target mod 1024) (Printf.sprintf "targetPcMismatch(node=%d)" idx)
        in
        check_shift_edge idx u v cost 0 r_lo r_hi
      | LDJmp (LJRegDec rd, target, _) ->
        let* () =
          guard ((not u.reg_unconstrained) && u.loop_reg = rd) (Printf.sprintf "regMismatch(node=%d)" idx)
        in
        let* () =
          if 0 < u.reg_hi
          then (
            let* vt = get_node idx u.next_taken in
            let* () =
              guard (vt.pc = target mod 1024) (Printf.sprintf "targetPcMismatch(node=%d)" idx)
            in
            check_shift_edge idx u vt cost 1 (max u.reg_lo 1) u.reg_hi)
          else Ok ()
        in
        if u.reg_lo = 0
        then (
          let* vf = get_node idx u.next_fallthrough in
          let* () = guard (vf.pc = pc_seq u.pc) (Printf.sprintf "targetPcMismatch(node=%d)" idx) in
          check_const_edge idx u vf rd cost 65535 0 0)
        else Ok ()
      | LDJmp (LJRegNonZero rd, target, _) ->
        let* () =
          guard ((not u.reg_unconstrained) && u.loop_reg = rd) (Printf.sprintf "regMismatch(node=%d)" idx)
        in
        let* () =
          if 0 < u.reg_hi
          then (
            let* vt = get_node idx u.next_taken in
            let* () =
              guard (vt.pc = target mod 1024) (Printf.sprintf "targetPcMismatch(node=%d)" idx)
            in
            check_shift_edge idx u vt cost 0 (max u.reg_lo 1) u.reg_hi)
          else Ok ()
        in
        if u.reg_lo = 0
        then (
          let* vf = get_node idx u.next_fallthrough in
          let* () = guard (vf.pc = pc_seq u.pc) (Printf.sprintf "targetPcMismatch(node=%d)" idx) in
          check_const_edge idx u vf rd cost 0 0 0)
        else Ok ()
      | LDJmp (LJRegZero rd, target, _) ->
        let* () =
          guard ((not u.reg_unconstrained) && u.loop_reg = rd) (Printf.sprintf "regMismatch(node=%d)" idx)
        in
        let* () =
          if u.reg_lo = 0
          then (
            let* vt = get_node idx u.next_taken in
            let* () =
              guard (vt.pc = target mod 1024) (Printf.sprintf "targetPcMismatch(node=%d)" idx)
            in
            check_const_edge idx u vt rd cost 0 0 0)
          else Ok ()
        in
        if 0 < u.reg_hi
        then (
          let* vf = get_node idx u.next_fallthrough in
          let* () = guard (vf.pc = pc_seq u.pc) (Printf.sprintf "targetPcMismatch(node=%d)" idx) in
          check_shift_edge idx u vf cost 0 (max u.reg_lo 1) u.reg_hi)
        else Ok ()
      | _ -> Error (Printf.sprintf "unsupportedInstruction(pc=%d)" u.pc))
  in
  let rec check_all i =
    if i >= Array.length nodes_arr
    then Ok ()
    else
      let* () = check_node i nodes_arr.(i) in
      check_all (i + 1)
  in
  let* () = check_all 0 in
  check_start_and_bounds cert nodes_arr
;;

(* Mirror of Lean 4 `Wirelingo.checkPhaseCert` (`PHASE_CERT` command). *)
let verify_lean_phase_cert (cert : deadline_cert) : (unit, string) result =
  let ( let* ) = Result.bind in
  let p = cert.prog in
  let c = cert.cfg in
  let base = p.core_idx * 256 in
  let words_arr = Array.of_list p.words in
  let nwords = Array.length words_arr in
  let fetch pc = if pc / 256 = p.core_idx && pc mod 256 < nwords then words_arr.(pc mod 256) else 0 in
  let pc_seq pc = if pc = p.wrap_top then p.wrap_bottom else (pc + 1) mod 1024 in
  let nodes_arr = Array.of_list cert.nodes in
  let get_phase_node idx t =
    if t = cert.start_node_idx
    then Error (Printf.sprintf "invalidTargetNode(node=%d, target=%d)" idx t)
    else if t >= 0 && t < Array.length nodes_arr
    then Ok nodes_arr.(t)
    else Error (Printf.sprintf "invalidTargetNode(node=%d, target=%d)" idx t)
  in
  let* () = check_common_config cert in
  let* () = guard (not c.side_pindir) "unsupportedConfig (sidePindir)" in
  let check_node idx u =
    let instr = lean_decode_word (fetch u.pc) in
    let* () =
      guard (base <= u.pc && u.pc < base + nwords) (Printf.sprintf "pcOutOfBankOrBounds(node=%d)" idx)
    in
    let* () =
      if u.reg_unconstrained
      then
        guard
          (u.rank_slope = 0 && u.rem_min_slope = 0 && u.rem_max_slope = 0)
          (Printf.sprintf "unconstrainedSlopeNonZero(node=%d)" idx)
      else
        guard
          (u.reg_lo <= u.reg_hi && u.reg_hi < 65536)
          (Printf.sprintf "invalidRegRange(node=%d)" idx)
    in
    if u.is_end
    then (
      let* () =
        guard
          (lean_is_phase_supported instr || (cert.end_ev.ev_kind = EvAttempt && lean_is_in_pins instr))
          (Printf.sprintf "unsupportedInstruction(pc=%d)" u.pc)
      in
      let* () = guard (u.pc = cert.end_ev.ev_pc) (Printf.sprintf "endPcMismatch(node=%d)" idx) in
      let* () =
        guard
          (u.rem_min_slope = 0 && u.rem_min_const = 0 && u.rem_max_slope = 0 && u.rem_max_const = 0)
          (Printf.sprintf "invalidEndNode(node=%d)" idx)
      in
      if cert.end_ev.ev_kind = EvComplete
      then (
        match instr with
        | LDPull (_, true, _) -> Error (Printf.sprintf "blockingInstrInsideTx(node=%d)" idx)
        | LDOutPins _ | LDOutReg _ | LDOutNull _ ->
          if c.autopull then Error (Printf.sprintf "blockingInstrInsideTx(node=%d)" idx) else Ok ()
        | _ -> Ok ())
      else Ok ())
    else (
      let* () =
        guard (lean_is_phase_supported instr) (Printf.sprintf "unsupportedInstruction(pc=%d)" u.pc)
      in
      let* () =
        guard
          (idx = cert.start_node_idx || u.pc <> cert.end_ev.ev_pc)
          (Printf.sprintf "nonEndAtEndPc(node=%d)" idx)
      in
      let cost = 1 + lean_instr_delay c instr in
      let r_lo = if u.reg_unconstrained then 0 else u.reg_lo in
      let r_hi = if u.reg_unconstrained then 65535 else u.reg_hi in
      let out_ok =
        (not c.autopull) || (idx = cert.start_node_idx && cert.start_ev.ev_kind = EvComplete)
      in
      match instr with
      | LDLdi (rd, imm, _) ->
        let* v = get_phase_node idx u.next_taken in
        let* () = guard (v.pc = pc_seq u.pc) (Printf.sprintf "targetPcMismatch(node=%d)" idx) in
        if rd = v.loop_reg
        then check_const_edge idx u v rd cost (imm land 0xFFFF) r_lo r_hi
        else check_shift_edge idx u v cost 0 r_lo r_hi
      | LDOutPins _ | LDOutNull _ ->
        let* () = guard out_ok (Printf.sprintf "blockingInstrInsideTx(node=%d)" idx) in
        let* v = get_phase_node idx u.next_taken in
        let* () = guard (v.pc = pc_seq u.pc) (Printf.sprintf "targetPcMismatch(node=%d)" idx) in
        check_shift_edge idx u v cost 0 r_lo r_hi
      | LDOutReg (rd, _, _) ->
        let* () = guard out_ok (Printf.sprintf "blockingInstrInsideTx(node=%d)" idx) in
        let* v = get_phase_node idx u.next_taken in
        let* () = guard (v.pc = pc_seq u.pc) (Printf.sprintf "targetPcMismatch(node=%d)" idx) in
        let* () =
          guard (v.reg_unconstrained || rd <> v.loop_reg) (Printf.sprintf "regMismatch(node=%d)" idx)
        in
        check_shift_edge idx u v cost 0 r_lo r_hi
      | LDMovReg (rd, _, _, _) ->
        let* v = get_phase_node idx u.next_taken in
        let* () = guard (v.pc = pc_seq u.pc) (Printf.sprintf "targetPcMismatch(node=%d)" idx) in
        let* () =
          guard (v.reg_unconstrained || rd <> v.loop_reg) (Printf.sprintf "regMismatch(node=%d)" idx)
        in
        check_shift_edge idx u v cost 0 r_lo r_hi
      | LDAlu (aop, rd, _, _, _) ->
        let* v = get_phase_node idx u.next_taken in
        let* () = guard (v.pc = pc_seq u.pc) (Printf.sprintf "targetPcMismatch(node=%d)" idx) in
        let* () =
          guard
            (aop mod 8 = 7 || v.reg_unconstrained || rd <> v.loop_reg)
            (Printf.sprintf "regMismatch(node=%d)" idx)
        in
        check_shift_edge idx u v cost 0 r_lo r_hi
      | LDMovOsr _ | LDPin _ | LDNop _ ->
        let* v = get_phase_node idx u.next_taken in
        let* () = guard (v.pc = pc_seq u.pc) (Printf.sprintf "targetPcMismatch(node=%d)" idx) in
        check_shift_edge idx u v cost 0 r_lo r_hi
      | LDPull (_, block, _) ->
        let* () = guard (not block) (Printf.sprintf "blockingInstrInsideTx(node=%d)" idx) in
        let* v = get_phase_node idx u.next_taken in
        let* () = guard (v.pc = pc_seq u.pc) (Printf.sprintf "targetPcMismatch(node=%d)" idx) in
        check_shift_edge idx u v cost 0 r_lo r_hi
      | LDJmp (LJAlways, target, _) ->
        let* v = get_phase_node idx u.next_taken in
        let* () =
          guard (v.pc = target mod 1024) (Printf.sprintf "targetPcMismatch(node=%d)" idx)
        in
        check_shift_edge idx u v cost 0 r_lo r_hi
      | LDJmp (LJRegDec rd, target, _) ->
        let* () =
          guard ((not u.reg_unconstrained) && u.loop_reg = rd) (Printf.sprintf "regMismatch(node=%d)" idx)
        in
        let* () =
          if 0 < u.reg_hi
          then (
            let* vt = get_phase_node idx u.next_taken in
            let* () =
              guard (vt.pc = target mod 1024) (Printf.sprintf "targetPcMismatch(node=%d)" idx)
            in
            check_shift_edge idx u vt cost 1 (max u.reg_lo 1) u.reg_hi)
          else Ok ()
        in
        if u.reg_lo = 0
        then (
          let* vf = get_phase_node idx u.next_fallthrough in
          let* () = guard (vf.pc = pc_seq u.pc) (Printf.sprintf "targetPcMismatch(node=%d)" idx) in
          check_const_edge idx u vf rd cost 65535 0 0)
        else Ok ()
      | LDJmp (LJRegNonZero rd, target, _) ->
        if (not u.reg_unconstrained) && u.loop_reg = rd
        then (
          let* () =
            if 0 < u.reg_hi
            then (
              let* vt = get_phase_node idx u.next_taken in
              let* () =
                guard (vt.pc = target mod 1024) (Printf.sprintf "targetPcMismatch(node=%d)" idx)
              in
              check_shift_edge idx u vt cost 0 (max u.reg_lo 1) u.reg_hi)
            else Ok ()
          in
          if u.reg_lo = 0
          then (
            let* vf = get_phase_node idx u.next_fallthrough in
            let* () = guard (vf.pc = pc_seq u.pc) (Printf.sprintf "targetPcMismatch(node=%d)" idx) in
            check_const_edge idx u vf rd cost 0 0 0)
          else Ok ())
        else (
          let* () =
            let* vt = get_phase_node idx u.next_taken in
            let* () =
              guard (vt.pc = target mod 1024) (Printf.sprintf "targetPcMismatch(node=%d)" idx)
            in
            check_shift_edge idx u vt cost 0 r_lo r_hi
          in
          let* vf = get_phase_node idx u.next_fallthrough in
          let* () = guard (vf.pc = pc_seq u.pc) (Printf.sprintf "targetPcMismatch(node=%d)" idx) in
          check_shift_edge idx u vf cost 0 r_lo r_hi)
      | LDJmp (LJRegZero rd, target, _) ->
        if (not u.reg_unconstrained) && u.loop_reg = rd
        then (
          let* () =
            if u.reg_lo = 0
            then (
              let* vt = get_phase_node idx u.next_taken in
              let* () =
                guard (vt.pc = target mod 1024) (Printf.sprintf "targetPcMismatch(node=%d)" idx)
              in
              check_const_edge idx u vt rd cost 0 0 0)
            else Ok ()
          in
          if 0 < u.reg_hi
          then (
            let* vf = get_phase_node idx u.next_fallthrough in
            let* () = guard (vf.pc = pc_seq u.pc) (Printf.sprintf "targetPcMismatch(node=%d)" idx) in
            check_shift_edge idx u vf cost 0 (max u.reg_lo 1) u.reg_hi)
          else Ok ())
        else (
          let* () =
            let* vt = get_phase_node idx u.next_taken in
            let* () =
              guard (vt.pc = target mod 1024) (Printf.sprintf "targetPcMismatch(node=%d)" idx)
            in
            check_shift_edge idx u vt cost 0 r_lo r_hi
          in
          let* vf = get_phase_node idx u.next_fallthrough in
          let* () = guard (vf.pc = pc_seq u.pc) (Printf.sprintf "targetPcMismatch(node=%d)" idx) in
          check_shift_edge idx u vf cost 0 r_lo r_hi)
      | _ -> Error (Printf.sprintf "unsupportedInstruction(pc=%d)" u.pc))
  in
  let rec check_all i =
    if i >= Array.length nodes_arr
    then Ok ()
    else
      let* () = check_node i nodes_arr.(i) in
      check_all (i + 1)
  in
  let* () = check_all 0 in
  check_start_and_bounds cert nodes_arr
;;

let verify_cert (cert : deadline_cert) : (unit, string) result =
  match cert.cert_kind with
  | Cert -> verify_lean_cert cert
  | PhaseCert -> verify_lean_phase_cert cert
;;

(* --- Automatic Certificate Synthesizer --- *)

type loop_info =
  { l_reg : int
  ; l_hdr : int
  ; l_backedge : int
  ; l_exit : int
  ; l_max_r : int
  ; l_body : int list (* all PCs in loop body *)
  }

type cert_kind_pref =
  | PreferAuto
  | RequireCert
  | RequirePhaseCert

let nop_word = 0x30041000 (* mov null, null — valid in both checkCert and checkPhaseCert *)

type solve_task =
  | TNodeEnter of int
  | TNodeFinish of int * int * int (* node_idx, n_taken, n_fall *)
  | TLoopFinish of loop_info * int (* li, ex_idx *)

type body_task =
  | BEnter of int
  | BFinish of int * int list

let max_synth_work = 10_000

let synth_span
    ~(p : Ir.program)
    ~(pl : Ir.placement)
    ~(words : int list)
    ~(lbl_tbl : (string, int) Hashtbl.t)
    ~(reach_tbl : (int, Timing.state list) Hashtbl.t)
    ~(cert_kind_pref : cert_kind_pref)
    ~(chosen_name : string)
    ~(start_pc : int)
    ~(from_ph : Ast.event_phase)
    ~(end_pc : int)
    ~(to_ph : Ast.event_phase)
    ~(avoid_pcs : int list)
  : (deadline_cert, string) result
  =
  let base = pl.base in
  let pc_seq pc = if pc = p.wrap_top then p.wrap_bottom else pc + 1 in
  let is_avoid pc = List.mem pc avoid_pcs in
  (* CFG successor edges of relative PC `u` (taken, fallthrough) *)
  let cfg_succs u =
    let ins = p.instrs.(u) in
    let seq = pc_seq u in
    match ins.op with
    | IHalt -> []
    | IJmp (JAlways, lbl) -> [ Hashtbl.find lbl_tbl lbl ]
    | IJmp (_, lbl) ->
      let tgt = Hashtbl.find lbl_tbl lbl in
      [ tgt; seq ]
    | _ -> [ seq ]
  in
  (* Discover reachable PCs from start_pc (stopping at end_pc or avoid_pcs) *)
  let reach_order = ref [] in
  let seen = Hashtbl.create 32 in
  let end_reached = ref false in
  let q = Queue.create () in
  let add_pc pc =
    if not (Hashtbl.mem seen pc)
    then (
      Hashtbl.replace seen pc ();
      reach_order := pc :: !reach_order;
      Queue.push pc q)
  in
  let start_is_end = start_pc = end_pc in
  add_pc start_pc;
  while not (Queue.is_empty q) do
    let u = Queue.pop q in
    if u <> end_pc || (start_is_end && u = start_pc && List.length !reach_order = 1)
    then
      List.iter
        (fun v ->
           if not (is_avoid v)
           then (
             if v = end_pc
             then (
               end_reached := true;
               if not (Hashtbl.mem seen v)
               then (
                 Hashtbl.replace seen v ();
                 reach_order := v :: !reach_order))
             else add_pc v))
        (cfg_succs u)
  done;
  if not !end_reached
  then Error "emit-cert: end point is not reachable from start point"
  else (
    let all_pcs = List.rev !reach_order in
    let non_end_pcs =
      if start_is_end then all_pcs else List.filter (fun pc -> pc <> end_pc) all_pcs
    in
    let exception Synth_fail of string in
    try
      (* Reject any span that executes a potentially blocking/stalling instruction
         (explicit pull/push block, unbounded wait, autopull out, autopush in, or line
         I/O), except at start_pc when starting at .done (post-completion). *)
      List.iter
        (fun u ->
           if not (u = start_pc && from_ph = Ast.Done)
           then (
             match Timing.blocking_reason p p.instrs.(u).op with
             | Some why ->
               raise
                 (Synth_fail
                    (Printf.sprintf
                       "emit-cert: budget '%s' crosses %s at [%02d] '%s' and cannot be certified without an external stall bound"
                       chosen_name
                       why
                       u
                       (Ir.string_of_op p.instrs.(u).op)))
             | None -> ()))
        non_end_pcs;
      if to_ph = Ast.Done
      then (
        match Timing.blocking_reason p p.instrs.(end_pc).op with
        | Some why ->
          raise
            (Synth_fail
               (Printf.sprintf
                  "emit-cert: budget '%s' ends at .done of %s at [%02d] '%s' and cannot be certified without an external stall bound"
                  chosen_name
                  why
                  end_pc
                  (Ir.string_of_op p.instrs.(end_pc).op)))
        | None -> ());
      if start_is_end && from_ph = Ast.Enter && to_ph = Ast.Done
      then
        raise
          (Synth_fail
             (Printf.sprintf
                "emit-cert: '%s' asks for same-instruction .enter -> .done which this format cannot encode"
                chosen_name));
      (* Precompute predecessors inside the reachable subgraph *)
      let pred_tbl = Hashtbl.create 32 in
      List.iter
        (fun x ->
           if x <> end_pc || start_is_end
           then
             List.iter
               (fun y ->
                  if Hashtbl.mem seen y
                  then (
                    let ps = Option.value (Hashtbl.find_opt pred_tbl y) ~default:[] in
                    if not (List.mem x ps) then Hashtbl.replace pred_tbl y (x :: ps)))
               (cfg_succs x))
        all_pcs;
      (* Identify natural JDec loops inside all_pcs; reject overlapping/nested countdown loops
         cleanly since single-register affine CertNodes track one loop register per node. *)
      let pc_to_loop : (int, loop_info) Hashtbl.t = Hashtbl.create 32 in
      List.iter
        (fun u ->
           if u <> end_pc || start_is_end
           then (
             match p.instrs.(u).op with
             | IJmp (JDec r, lbl) ->
               let hdr = Hashtbl.find lbl_tbl lbl in
               if Hashtbl.mem seen hdr && hdr <> end_pc
               then (
                 let body_set = Hashtbl.create 16 in
                 let bq = Queue.create () in
                 Hashtbl.replace body_set hdr ();
                 if not (Hashtbl.mem body_set u)
                 then (
                   Hashtbl.replace body_set u ();
                   Queue.push u bq);
                 while not (Queue.is_empty bq) do
                   let cur = Queue.pop bq in
                   let ps = Option.value (Hashtbl.find_opt pred_tbl cur) ~default:[] in
                   List.iter
                     (fun pr ->
                        if not (Hashtbl.mem body_set pr)
                        then (
                          Hashtbl.replace body_set pr ();
                          Queue.push pr bq))
                     ps
                 done;
                 let l_body =
                   Hashtbl.fold (fun k () acc -> k :: acc) body_set [] |> List.sort compare
                 in
                 List.iter
                   (fun bpc ->
                      if Hashtbl.mem pc_to_loop bpc
                      then
                        raise
                          (Synth_fail
                             (Printf.sprintf
                                "emit-cert: nested countdown loops overlapping at pc %d cannot be certified with a single-register affine invariant"
                                bpc)))
                   l_body;
                 let max_r =
                   let st_list = Option.value (Hashtbl.find_opt reach_tbl hdr) ~default:[] in
                   let found =
                     List.fold_left
                       (fun acc st ->
                          match Timing.get_reg st r with
                          | Timing.Known v -> max acc v
                          | Timing.Unknown -> acc)
                       (-1)
                       st_list
                   in
                   if found >= 0
                   then found
                   else (
                     let preds = Option.value (Hashtbl.find_opt pred_tbl hdr) ~default:[] in
                     List.fold_left
                       (fun acc pr ->
                          match p.instrs.(pr).op with
                          | ILdi (rd, imm) when rd = r -> max acc imm
                          | _ -> acc)
                       0
                       preds)
                 in
                 let li =
                   { l_reg = r
                   ; l_hdr = hdr
                   ; l_backedge = u
                   ; l_exit = pc_seq u
                   ; l_max_r = max_r
                   ; l_body
                   }
                 in
                 List.iter (fun bpc -> Hashtbl.replace pc_to_loop bpc li) l_body)
             | _ -> ()))
        all_pcs;
      let non_end_arr = Array.of_list non_end_pcs in
      let pc_to_node_idx : (int, int) Hashtbl.t = Hashtbl.create 32 in
      Array.iteri (fun idx pc -> Hashtbl.replace pc_to_node_idx pc idx) non_end_arr;
      let end_node_idx = Array.length non_end_arr in
      let get_target_exn pc =
        if pc = end_pc
        then end_node_idx
        else (
          match Hashtbl.find_opt pc_to_node_idx pc with
          | Some idx -> idx
          | None -> raise (Synth_fail (Printf.sprintf "emit-cert: missing node for pc %d" pc)))
      in
      let solved : (int, cert_node) Hashtbl.t = Hashtbl.create 32 in
      let end_node =
        { pc = base + end_pc
        ; is_end = true
        ; loop_reg = 0
        ; reg_unconstrained = true
        ; reg_lo = 0
        ; reg_hi = 0
        ; rank_slope = 0
        ; rank_const = 0
        ; rem_min_slope = 0
        ; rem_min_const = 0
        ; rem_max_slope = 0
        ; rem_max_const = 0
        ; next_taken = end_node_idx
        ; next_fallthrough = end_node_idx
        }
      in
      Hashtbl.replace solved end_node_idx end_node;
      let solving_node : (int, unit) Hashtbl.t = Hashtbl.create 32 in
      let solving_loop : (int, unit) Hashtbl.t = Hashtbl.create 16 in
      let work_steps = ref 0 in
      let tick_work () =
        incr work_steps;
        if !work_steps > max_synth_work
        then raise (Synth_fail "emit-cert: certificate synthesis work limit exceeded")
      in
      (* Iterative post-order DAG evaluator for a single countdown loop body,
         with explicit cycle detection so nested/inner loops never hang or overflow. *)
      let compute_body_metrics (li : loop_info) =
        let steps_memo = Hashtbl.create 16 in
        let min_memo = Hashtbl.create 16 in
        let max_memo = Hashtbl.create 16 in
        let visiting = Hashtbl.create 16 in
        let in_body = Hashtbl.create 16 in
        List.iter (fun w -> Hashtbl.replace in_body w ()) li.l_body;
        let eval_from start_w =
          let stk : body_task Stack.t = Stack.create () in
          Stack.push (BEnter start_w) stk;
          while not (Stack.is_empty stk) do
            tick_work ();
            match Stack.pop stk with
            | BEnter w ->
              if Hashtbl.mem steps_memo w
              then ()
              else if Hashtbl.mem visiting w
              then
                raise
                  (Synth_fail
                     (Printf.sprintf
                        "emit-cert: cyclic or nested loop inside countdown loop body at pc %d cannot be certified"
                        w))
              else (
                let cost = 1 + p.instrs.(w).delay in
                if w = li.l_backedge
                then (
                  Hashtbl.replace steps_memo w 0;
                  Hashtbl.replace min_memo w cost;
                  Hashtbl.replace max_memo w cost)
                else (
                  let succs =
                    cfg_succs w
                    |> List.filter (fun s -> Hashtbl.mem in_body s && not (is_avoid s))
                  in
                  if succs = []
                  then
                    raise
                      (Synth_fail
                         (Printf.sprintf "emit-cert: loop body pc %d exits unexpectedly" w));
                  Hashtbl.replace visiting w ();
                  Stack.push (BFinish (w, succs)) stk;
                  List.iter (fun s -> Stack.push (BEnter s) stk) succs))
            | BFinish (w, succs) ->
              Hashtbl.remove visiting w;
              if not (Hashtbl.mem steps_memo w)
              then (
                let cost = 1 + p.instrs.(w).delay in
                let max_st =
                  List.fold_left (fun a s -> max a (Hashtbl.find steps_memo s)) 0 succs
                in
                let min_t =
                  List.fold_left (fun a s -> min a (Hashtbl.find min_memo s)) max_int succs
                in
                let max_t =
                  List.fold_left (fun a s -> max a (Hashtbl.find max_memo s)) 0 succs
                in
                Hashtbl.replace steps_memo w (1 + max_st);
                Hashtbl.replace min_memo w (cost + min_t);
                Hashtbl.replace max_memo w (cost + max_t))
          done
        in
        eval_from li.l_hdr;
        List.iter eval_from li.l_body;
        steps_memo, min_memo, max_memo
      in
      (* Iterative node & loop solver with explicit work stack, cycle detection, and step cap. *)
      let solve_root root_idx =
        let work : solve_task Stack.t = Stack.create () in
        Stack.push (TNodeEnter root_idx) work;
        while not (Stack.is_empty work) do
          tick_work ();
          match Stack.pop work with
          | TNodeEnter node_idx ->
            if Hashtbl.mem solved node_idx
            then ()
            else if Hashtbl.mem solving_node node_idx
            then
              raise
                (Synth_fail
                   (Printf.sprintf
                      "emit-cert: cyclic non-countdown loop at node %d cannot be certified"
                      node_idx))
            else (
              let pc = non_end_arr.(node_idx) in
              match Hashtbl.find_opt pc_to_loop pc with
              | Some li ->
                let be_idx = get_target_exn li.l_backedge in
                if Hashtbl.mem solved be_idx
                then ()
                else if Hashtbl.mem solving_loop li.l_backedge
                then
                  raise
                    (Synth_fail
                       (Printf.sprintf
                          "emit-cert: cyclic loop exit dependency at pc %d cannot be certified"
                          pc))
                else (
                  let ex_idx = get_target_exn li.l_exit in
                  Hashtbl.replace solving_loop li.l_backedge ();
                  Stack.push (TLoopFinish (li, ex_idx)) work;
                  Stack.push (TNodeEnter ex_idx) work)
              | None ->
                Hashtbl.replace solving_node node_idx ();
                let succs = List.filter (fun s -> not (is_avoid s)) (cfg_succs pc) in
                let n_taken, n_fall =
                  match succs with
                  | [] -> end_node_idx, end_node_idx
                  | [ s ] ->
                    let ti = get_target_exn s in
                    ti, ti
                  | s1 :: s2 :: _ -> get_target_exn s1, get_target_exn s2
                in
                Stack.push (TNodeFinish (node_idx, n_taken, n_fall)) work;
                if n_fall <> n_taken then Stack.push (TNodeEnter n_fall) work;
                Stack.push (TNodeEnter n_taken) work)
          | TNodeFinish (node_idx, n_taken, n_fall) ->
            Hashtbl.remove solving_node node_idx;
            if not (Hashtbl.mem solved node_idx)
            then (
              let pc = non_end_arr.(node_idx) in
              let ins = p.instrs.(pc) in
              let cost = 1 + ins.delay in
              let nt = Hashtbl.find solved n_taken in
              let nf = Hashtbl.find solved n_fall in
              let eval_succ v =
                match ins.op with
                | ILdi (rd, imm) when (not v.reg_unconstrained) && v.loop_reg = rd ->
                  eval_rank v imm, eval_rem_min v imm, eval_rem_max v imm
                | _ -> eval_rank v 0, eval_rem_min v 0, eval_rem_max v 0
              in
              let rt, mint, maxt = eval_succ nt in
              let rf, minf, maxf = eval_succ nf in
              let node =
                { pc = base + pc
                ; is_end = false
                ; loop_reg = 0
                ; reg_unconstrained = true
                ; reg_lo = 0
                ; reg_hi = 0
                ; rank_slope = 0
                ; rank_const = 1 + max rt rf
                ; rem_min_slope = 0
                ; rem_min_const = cost + min mint minf
                ; rem_max_slope = 0
                ; rem_max_const = cost + max maxt maxf
                ; next_taken = n_taken
                ; next_fallthrough = n_fall
                }
              in
              Hashtbl.replace solved node_idx node)
          | TLoopFinish (li, ex_idx) ->
            Hashtbl.remove solving_loop li.l_backedge;
            let be_idx = get_target_exn li.l_backedge in
            if not (Hashtbl.mem solved be_idx)
            then (
              let ex = Hashtbl.find solved ex_idx in
              let r_ex = eval_rank ex 0 in
              let m_ex = eval_rem_min ex 0 in
              let x_ex = eval_rem_max ex 0 in
              let steps_memo, min_memo, max_memo = compute_body_metrics li in
              let hdr_steps = Hashtbl.find steps_memo li.l_hdr in
              let body_min = Hashtbl.find min_memo li.l_hdr in
              let body_max = Hashtbl.find max_memo li.l_hdr in
              let body_steps = 1 + hdr_steps in
              List.iter
                (fun w ->
                   let st = Hashtbl.find steps_memo w in
                   let mn = Hashtbl.find min_memo w in
                   let mx = Hashtbl.find max_memo w in
                   let w_idx = get_target_exn w in
                   let succs = List.filter (fun s -> not (is_avoid s)) (cfg_succs w) in
                   let n_taken, n_fall =
                     if w = li.l_backedge
                     then get_target_exn li.l_hdr, ex_idx
                     else (
                       match succs with
                       | [] -> ex_idx, ex_idx
                       | [ s ] ->
                         let ti = get_target_exn s in
                         ti, ti
                       | s1 :: s2 :: _ -> get_target_exn s1, get_target_exn s2)
                   in
                   let node =
                     { pc = base + w
                     ; is_end = false
                     ; loop_reg = li.l_reg
                     ; reg_unconstrained = false
                     ; reg_lo = 0
                     ; reg_hi = li.l_max_r
                     ; rank_slope = body_steps
                     ; rank_const = r_ex + st + 1
                     ; rem_min_slope = body_min
                     ; rem_min_const = m_ex + mn
                     ; rem_max_slope = body_max
                     ; rem_max_const = x_ex + mx
                     ; next_taken = n_taken
                     ; next_fallthrough = n_fall
                     }
                   in
                   Hashtbl.replace solved w_idx node)
                li.l_body)
        done
      in
      solve_root 0;
      let start_node = Hashtbl.find solved 0 in
      let nodes =
        List.init (end_node_idx + 1) (fun i ->
          match Hashtbl.find_opt solved i with
          | Some n -> n
          | None ->
            solve_root i;
            Hashtbl.find solved i)
      in
      let out_base, out_count = Option.value p.out_pins ~default:(0, 0) in
      let side_base = Option.value p.side_pins ~default:0 in
      let tx_pin =
        match p.side_pins with
        | Some sp -> sp
        | None -> out_base
      in
      let out_shr, autopull, pull_thresh =
        match p.shift_out with
        | Some (dir, ap, th) -> dir = Ast.Right, ap, if th = 32 then 0 else th
        | None -> false, false, 0
      in
      let owner = uniform_owner_word p.core in
      let claimed_min_ticks = start_node.rem_min_const in
      let claimed_max_ticks = start_node.rem_max_const in
      let claimed_min_clk = Timing.tick_to_clk_min p.div_int p.div_frac claimed_min_ticks in
      let claimed_max_clk = Timing.tick_to_clk_max p.div_int p.div_frac claimed_max_ticks in
      let phase_to_kind = function
        | Ast.Enter -> EvAttempt
        | Ast.Done -> EvComplete
      in
      let prog_img =
        { words
        ; core_idx = p.core
        ; entry = pl.entry
        ; wrap_bottom = pl.wrap_bottom
        ; wrap_top = pl.wrap_top
        }
      in
      let cfg =
        { div_int = p.div_int
        ; div_frac = p.div_frac
        ; out_base
        ; out_count
        ; side_base
        ; side_count = p.side_count
        ; side_opt = p.side_opt
        ; side_pindir = p.side_pindirs
        ; out_shr
        ; autopull
        ; pull_thresh
        ; fifo_depth = 8
        ; tx_pin
        ; owner_lo = owner
        ; owner_hi = owner
        }
      in
      let raw_cert =
        { cert_kind = Cert
        ; protocol = p.name
        ; budget_name = chosen_name
        ; prog = prog_img
        ; cfg
        ; start_ev = { ev_pc = base + start_pc; ev_kind = phase_to_kind from_ph }
        ; end_ev = { ev_pc = base + end_pc; ev_kind = phase_to_kind to_ph }
        ; start_node_idx = 0
        ; claimed_min_ticks
        ; claimed_max_ticks
        ; claimed_min_clk
        ; claimed_max_clk
        ; nodes
        ; lean_check_cert_ok = false
        ; lean_check_cert_error = None
        }
      in
      let finalized =
        match cert_kind_pref with
        | RequireCert ->
          (match verify_lean_cert raw_cert with
           | Ok () -> { raw_cert with cert_kind = Cert; lean_check_cert_ok = true; lean_check_cert_error = None }
           | Error msg -> { raw_cert with cert_kind = Cert; lean_check_cert_ok = false; lean_check_cert_error = Some msg })
        | RequirePhaseCert ->
          (match verify_lean_phase_cert raw_cert with
           | Ok () -> { raw_cert with cert_kind = PhaseCert; lean_check_cert_ok = true; lean_check_cert_error = None }
           | Error msg -> { raw_cert with cert_kind = PhaseCert; lean_check_cert_ok = false; lean_check_cert_error = Some msg })
        | PreferAuto ->
          (match verify_lean_cert raw_cert with
           | Ok () -> { raw_cert with cert_kind = Cert; lean_check_cert_ok = true; lean_check_cert_error = None }
           | Error _ ->
             (match verify_lean_phase_cert raw_cert with
              | Ok () -> { raw_cert with cert_kind = PhaseCert; lean_check_cert_ok = true; lean_check_cert_error = None }
              | Error msg -> { raw_cert with cert_kind = PhaseCert; lean_check_cert_ok = false; lean_check_cert_error = Some msg }))
      in
      if finalized.lean_check_cert_ok
      then Ok finalized
      else
        Error
          (Printf.sprintf
             "emit-cert: budget '%s' failed Lean certificate check: %s"
             chosen_name
             (Option.value finalized.lean_check_cert_error ~default:"verification failed"))
    with
    | Synth_fail msg -> Error msg)
;;

(* Strictly bind every certificate candidate to the exact requested source events
   (never silently substituting different start/end PCs or phases under the budget's name). *)
let synth_budget_candidate
    ~(p : Ir.program)
    ~(pl : Ir.placement)
    ~(words : int list)
    ~(lbl_tbl : (string, int) Hashtbl.t)
    ~(pt_tbl : (string, int list) Hashtbl.t)
    ~(reach_tbl : (int, Timing.state list) Hashtbl.t)
    ~(cert_kind_pref : cert_kind_pref)
    ~chosen_name
    ~from_pt
    ~from_ph
    ~to_pt
    ~to_ph
    ~avoid_pts
  =
  let resolve_pt_exn role pt =
    if pt = ""
    then if role = "start" then 0 else p.wrap_top
    else (
      match Hashtbl.find_opt pt_tbl pt with
      | Some (pc :: _) -> pc
      | _ -> error "emit-cert: unknown %s point '%s'" role pt)
  in
  let multiple pt =
    match Hashtbl.find_opt pt_tbl pt with
    | Some (_ :: _ :: _) -> true
    | _ -> false
  in
  if multiple from_pt || multiple to_pt
  then Error (Printf.sprintf "emit-cert: '%s' uses a point with multiple addresses" chosen_name)
  else (
    let start_pc = resolve_pt_exn "start" from_pt in
    let end_pc = resolve_pt_exn "end" to_pt in
    let avoid_pcs =
      List.concat_map
        (fun nm -> Option.value (Hashtbl.find_opt pt_tbl nm) ~default:[])
        avoid_pts
    in
    synth_span
      ~p
      ~pl
      ~words
      ~lbl_tbl
      ~reach_tbl
      ~cert_kind_pref
      ~chosen_name
      ~start_pc
      ~from_ph
      ~end_pc
      ~to_ph
      ~avoid_pcs)
;;

let synth_cert
    ?(env : Sema.env option)
    ~(asm_prog : Asm.program)
    ~(p : Ir.program)
    ~(budgets : (Ast.loc * Ast.budget_spec) list)
    ?(budget_name : string option)
    ?(from_ev : (string * Ast.event_phase) option)
    ?(to_ev : (string * Ast.event_phase) option)
    ?(cert_kind_pref : cert_kind_pref = PreferAuto)
    ()
  : deadline_cert
  =
  let pl = Ir.compute_placement p in
  let lbl_tbl = Ir.label_table p in
  let pt_tbl = Ir.point_table p in
  let reach_tbl = Timing.reachable_states p lbl_tbl in
  let relocated = Asm.relocate asm_prog pl.base in
  let words = List.init pl.bank_offset (fun _ -> nop_word) @ relocated in
  let unwrap_or_err = function
    | Ok c -> c
    | Error msg -> error "%s" msg
  in
  let named_candidate nm (loc, b) =
    match
      synth_budget_candidate
        ~p
        ~pl
        ~words
        ~lbl_tbl
        ~pt_tbl
        ~reach_tbl
        ~cert_kind_pref
        ~chosen_name:nm
        ~from_pt:(fst b.b_from)
        ~from_ph:(snd b.b_from)
        ~to_pt:(fst b.b_to)
        ~to_ph:(snd b.b_to)
        ~avoid_pts:b.b_avoid
    with
    | Error _ as e -> e
    | Ok c ->
      let consts, pins =
        match env with
        | Some e -> e.consts, e.pins
        | None -> Hashtbl.create 0, Sema.builtin_pin_aliases ()
      in
      let (passed, req), _, _ =
        Timing.check_requirement
          ~consts
          ~pins
          p
          loc
          b
          ~min_t:(Int64.of_int c.claimed_min_ticks)
          ~max_t:(Int64.of_int c.claimed_max_ticks)
      in
      if passed
      then Ok c
      else
        Error
          (Printf.sprintf
             "emit-cert: certificate interval [%d, %d] ticks for budget '%s' does not prove %s"
             c.claimed_min_ticks
             c.claimed_max_ticks
             nm
             req)
  in
  match from_ev, to_ev with
  | Some (from_pt, from_ph), Some (to_pt, to_ph) ->
    if budget_name <> None then error "emit-cert: use either --budget or --from and --to";
    if from_pt = "" || to_pt = "" then error "emit-cert: expected non-empty endpoint names";
    let nm =
      Printf.sprintf
        "%s.%s->%s.%s"
        from_pt
        (Ir.format_phase from_ph)
        to_pt
        (Ir.format_phase to_ph)
    in
    synth_budget_candidate
      ~p
      ~pl
      ~words
      ~lbl_tbl
      ~pt_tbl
      ~reach_tbl
      ~cert_kind_pref
      ~chosen_name:nm
      ~from_pt
      ~from_ph
      ~to_pt
      ~to_ph
      ~avoid_pts:[]
    |> unwrap_or_err
  | Some _, None | None, Some _ ->
    error "emit-cert: --from and --to must be supplied together"
  | None, None ->
    let names = Hashtbl.create 16 in
    List.iteri
      (fun idx (_, b) ->
         let nm = Option.value b.b_name ~default:(Printf.sprintf "budget_%d" idx) in
         if Hashtbl.mem names nm then error "emit-cert: duplicate budget name '%s'" nm;
         Hashtbl.add names nm ())
      budgets;
    (match budget_name with
     | Some wanted ->
       (match List.find_opt (fun (_, b) -> b.b_name = Some wanted) budgets with
        | Some spec -> named_candidate wanted spec |> unwrap_or_err
        | None -> error "emit-cert: no @budget named '%s'" wanted)
     | None ->
       if budgets = []
       then
         synth_budget_candidate
           ~p
           ~pl
           ~words
           ~lbl_tbl
           ~pt_tbl
           ~reach_tbl
           ~cert_kind_pref
           ~chosen_name:"program_span"
           ~from_pt:""
           ~from_ph:Ast.Enter
           ~to_pt:""
           ~to_ph:(if p.wrap_top = 0 then Ast.Enter else Ast.Done)
           ~avoid_pts:[]
         |> unwrap_or_err
       else (
         (* Evaluate every declared @budget using its exact source events and choose the
            strongest Lean-verified cert:
            1. CERT (checkCert) > PHASE_CERT (checkPhaseCert)
            2. Longer verified tick span > shorter span
            3. Larger CFG coverage (more nodes) > smaller coverage *)
         let scored =
           List.mapi
             (fun idx ((_, b) as spec) ->
                let nm = Option.value b.b_name ~default:(Printf.sprintf "budget_%d" idx) in
                idx, named_candidate nm spec)
             budgets
         in
         let rank_cert idx (c : deadline_cert) =
           let tier =
             match c.cert_kind with
             | Cert -> 3
             | PhaseCert -> 2
           in
           tier, c.claimed_max_ticks, List.length c.nodes, idx
         in
         let best =
           List.fold_left
             (fun acc (idx, res) ->
                match res, acc with
                | Ok c, None -> Some (rank_cert idx c, c)
                | Ok c, Some (best_r, _) ->
                  let r = rank_cert idx c in
                  if compare r best_r > 0 then Some (r, c) else acc
                | Error _, _ -> acc)
             None
             scored
         in
         match best with
         | Some (_, c) -> c
         | None ->
           let first_err =
             List.find_map (fun (_, r) -> match r with Error m -> Some m | Ok _ -> None) scored
             |> Option.value ~default:"emit-cert: no certifiable budget found"
           in
           error "%s" first_err))
;;

let to_lean_wire (c : deadline_cert) =
  let b x = if x then "1" else "0" in
  let k = function
    | EvAttempt -> "0"
    | EvComplete -> "1"
  in
  let p = c.prog in
  let cfg = c.cfg in
  let toks = ref [ cert_kind_to_string c.cert_kind ] in
  let push s = toks := s :: !toks in
  let push_int n = push (string_of_int n) in
  push_int p.core_idx;
  push_int p.entry;
  push_int p.wrap_bottom;
  push_int p.wrap_top;
  push_int cfg.div_int;
  push_int cfg.div_frac;
  push_int cfg.out_base;
  push_int cfg.out_count;
  push_int cfg.side_base;
  push_int cfg.side_count;
  push (b cfg.side_opt);
  push (b cfg.side_pindir);
  push (b cfg.out_shr);
  push (b cfg.autopull);
  push_int cfg.pull_thresh;
  push_int cfg.fifo_depth;
  push_int cfg.tx_pin;
  push (Isa.u32_to_string cfg.owner_lo);
  push (Isa.u32_to_string cfg.owner_hi);
  push_int c.start_ev.ev_pc;
  push (k c.start_ev.ev_kind);
  push_int c.end_ev.ev_pc;
  push (k c.end_ev.ev_kind);
  push_int c.start_node_idx;
  push_int c.claimed_min_ticks;
  push_int c.claimed_max_ticks;
  push (Int64.to_string c.claimed_min_clk);
  push (Int64.to_string c.claimed_max_clk);
  push_int (List.length p.words);
  List.iter (fun w -> push (Isa.u32_to_string w)) p.words;
  push_int (List.length c.nodes);
  List.iter
    (fun u ->
       push_int u.pc;
       push (b u.is_end);
       push_int u.loop_reg;
       push (b u.reg_unconstrained);
       push_int u.reg_lo;
       push_int u.reg_hi;
       push_int u.rank_slope;
       push_int u.rank_const;
       push_int u.rem_min_slope;
       push_int u.rem_min_const;
       push_int u.rem_max_slope;
       push_int u.rem_max_const;
       push_int u.next_taken;
       push_int u.next_fallthrough)
    c.nodes;
  String.concat " " (List.rev !toks) ^ "\n"
;;

let json_escape s =
  let b = Buffer.create (String.length s + 4) in
  String.iter
    (function
      | '"' -> Buffer.add_string b "\\\""
      | '\\' -> Buffer.add_string b "\\\\"
      | '\n' -> Buffer.add_string b "\\n"
      | '\r' -> Buffer.add_string b "\\r"
      | '\t' -> Buffer.add_string b "\\t"
      | c -> Buffer.add_char b c)
    s;
  Buffer.contents b
;;

let to_json (c : deadline_cert) =
  let b = Buffer.create 4096 in
  let pr fmt = Printf.bprintf b fmt in
  let jbool x = if x then "true" else "false" in
  let kind_s = function
    | EvAttempt -> "attempt"
    | EvComplete -> "complete"
  in
  pr "{\n";
  pr "  \"schema\": \"wirelingo.deadline_cert.v1\",\n";
  pr "  \"certKind\": \"%s\",\n" (cert_kind_to_string c.cert_kind);
  pr "  \"protocol\": \"%s\",\n" (json_escape c.protocol);
  pr "  \"budget\": \"%s\",\n" (json_escape c.budget_name);
  pr "  \"lean_check_cert_ok\": %s,\n" (jbool c.lean_check_cert_ok);
  (match c.lean_check_cert_error with
   | None -> pr "  \"lean_check_cert_error\": null,\n"
   | Some e -> pr "  \"lean_check_cert_error\": \"%s\",\n" (json_escape e));
  pr "  \"prog\": {\n";
  pr
    "    \"words\": [%s],\n"
    (c.prog.words |> List.map Isa.u32_to_string |> String.concat ", ");
  pr
    "    \"wordsHex\": [%s],\n"
    (c.prog.words |> List.map (fun w -> Printf.sprintf "\"0x%s\"" (Isa.u32_hex8 w)) |> String.concat ", ");
  pr "    \"coreIdx\": %d,\n" c.prog.core_idx;
  pr "    \"entry\": %d,\n" c.prog.entry;
  pr "    \"wrapBottom\": %d,\n" c.prog.wrap_bottom;
  pr "    \"wrapTop\": %d\n" c.prog.wrap_top;
  pr "  },\n";
  pr "  \"cfg\": {\n";
  pr "    \"divInt\": %d,\n" c.cfg.div_int;
  pr "    \"divFrac\": %d,\n" c.cfg.div_frac;
  pr "    \"outBase\": %d,\n" c.cfg.out_base;
  pr "    \"outCount\": %d,\n" c.cfg.out_count;
  pr "    \"sideBase\": %d,\n" c.cfg.side_base;
  pr "    \"sideCount\": %d,\n" c.cfg.side_count;
  pr "    \"sideOpt\": %s,\n" (jbool c.cfg.side_opt);
  pr "    \"sidePindir\": %s,\n" (jbool c.cfg.side_pindir);
  pr "    \"outShr\": %s,\n" (jbool c.cfg.out_shr);
  pr "    \"autopull\": %s,\n" (jbool c.cfg.autopull);
  pr "    \"pullThresh\": %d,\n" c.cfg.pull_thresh;
  pr "    \"fifoDepth\": %d,\n" c.cfg.fifo_depth;
  pr "    \"txPin\": %d,\n" c.cfg.tx_pin;
  pr "    \"ownerLo\": %s,\n" (Isa.u32_to_string c.cfg.owner_lo);
  pr "    \"ownerHi\": %s\n" (Isa.u32_to_string c.cfg.owner_hi);
  pr "  },\n";
  pr "  \"startEv\": { \"pc\": %d, \"kind\": \"%s\" },\n" c.start_ev.ev_pc (kind_s c.start_ev.ev_kind);
  pr "  \"endEv\": { \"pc\": %d, \"kind\": \"%s\" },\n" c.end_ev.ev_pc (kind_s c.end_ev.ev_kind);
  pr "  \"startNodeIdx\": %d,\n" c.start_node_idx;
  pr "  \"claimedMinTicks\": %d,\n" c.claimed_min_ticks;
  pr "  \"claimedMaxTicks\": %d,\n" c.claimed_max_ticks;
  pr "  \"claimedMinClk\": %Ld,\n" c.claimed_min_clk;
  pr "  \"claimedMaxClk\": %Ld,\n" c.claimed_max_clk;
  pr "  \"nodes\": [\n";
  let n_nodes = List.length c.nodes in
  List.iteri
    (fun i u ->
       pr
         "    { \"idx\": %d, \"pc\": %d, \"isEnd\": %s, \"loopReg\": %d, \"regUnconstrained\": %s, \"regLo\": %d, \"regHi\": %d, \"rankSlope\": %d, \"rankConst\": %d, \"remMinSlope\": %d, \"remMinConst\": %d, \"remMaxSlope\": %d, \"remMaxConst\": %d, \"nextTaken\": %d, \"nextFallthrough\": %d }%s\n"
         i
         u.pc
         (jbool u.is_end)
         u.loop_reg
         (jbool u.reg_unconstrained)
         u.reg_lo
         u.reg_hi
         u.rank_slope
         u.rank_const
         u.rem_min_slope
         u.rem_min_const
         u.rem_max_slope
         u.rem_max_const
         u.next_taken
         u.next_fallthrough
         (if i + 1 < n_nodes then "," else ""))
    c.nodes;
  pr "  ]\n";
  pr "}\n";
  Buffer.contents b
;;
