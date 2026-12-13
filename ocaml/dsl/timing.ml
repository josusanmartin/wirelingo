(* Compile-time static timing verifier for compiled Wirelingo IR.
   Checks:
   1. Unified core bank placement & 256-word per-core SRAM bank fit (including `origin`)
   2. Per-instruction side-set and delay-bit legality
   3. Exact [min, max] ticks and worst-case 256-phase [min_clk, max_clk] bounds for every
      @budget assertion using iterative memoized abstract state-space exploration with exact
      register tracking (distinguishing .enter vs .done endpoints, rejecting unbounded
      waits, explicit/implicit blocking FIFO & line ops, computed PC jumps, and state-limit
      truncation, and comparing physical time units with exact rational arithmetic). *)

open Ast
open Ir

(* Exact floor/ceiling clock conversion matching formal/lean/Wirelingo/DeadlineCert.lean,
   using Int64 internally so intermediate products never overflow 32-bit js_of_ocaml ints. *)
let tick_to_clk_min_i64 div_int div_frac n =
  let open Int64 in
  let di = of_int div_int in
  let df = of_int div_frac in
  add (mul n di) (div (mul n df) 256L)
;;

let tick_to_clk_max_i64 div_int div_frac n =
  let open Int64 in
  let di = of_int div_int in
  let df = of_int div_frac in
  add (mul n di) (div (add (mul n df) 255L) 256L)
;;

let tick_to_clk_min div_int div_frac n = tick_to_clk_min_i64 div_int div_frac (Int64.of_int n)
let tick_to_clk_max div_int div_frac n = tick_to_clk_max_i64 div_int div_frac (Int64.of_int n)

type reg_val =
  | Unknown
  | Known of int

type state =
  { pc : int
  ; r0 : reg_val
  ; r1 : reg_val
  ; r2 : reg_val
  ; r3 : reg_val
  ; z : bool option
  ; c : bool option
  ; t : bool option
  }

let unknown_state pc =
  { pc; r0 = Unknown; r1 = Unknown; r2 = Unknown; r3 = Unknown; z = None; c = None; t = None }
;;

let get_reg s = function
  | 0 -> s.r0
  | 1 -> s.r1
  | 2 -> s.r2
  | _ -> s.r3
;;

let set_reg s rd v =
  match rd with
  | 0 -> { s with r0 = v }
  | 1 -> { s with r1 = v }
  | 2 -> { s with r2 = v }
  | _ -> { s with r3 = v }
;;

let pc_seq (p : Ir.program) pc =
  if pc = p.wrap_top then p.wrap_bottom else pc + 1
;;

let is_computed_jump = function
  | IMov (dst, _, _) -> String.lowercase_ascii dst = "pc"
  | IOut (dst, _) -> String.lowercase_ascii dst = "pc"
  | _ -> false
;;

let has_autopull (p : Ir.program) =
  match p.shift_out with
  | Some (_, true, _) -> true
  | _ -> false
;;

let has_autopush (p : Ir.program) =
  match p.shift_in with
  | Some (_, true, _) -> true
  | _ -> false
;;

(* Match every instruction that can set complete = 0 unboundedly in src/pe_core.sv:
   - explicit blocking pull / push
   - unbounded wait (no timeout)
   - out to line (line TX queue full) or any out under autopull (TX FIFO empty)
   - in from line (line RX empty) or any in under autopush (RX FIFO full) *)
let blocking_reason (p : Ir.program) = function
  | IHalt -> Some "HALT never completes (use .enter)"
  | IPull { block = true; _ } -> Some "blocking 'pull block'"
  | IPush { block = true; _ } -> Some "blocking 'push block'"
  | IWait { timeout = None; _ } -> Some "unbounded 'wait' without timeout"
  | IOut (dst, _) when String.lowercase_ascii dst = "line" ->
    Some "blocking 'out line' (line TX queue full)"
  | IOut _ when has_autopull p ->
    Some "implicit blocking 'out' with autopull (TX FIFO empty)"
  | IIn (src, _) when String.lowercase_ascii src = "line" ->
    Some "blocking 'in line' (line RX empty)"
  | IIn _ when has_autopush p ->
    Some "implicit blocking 'in' with autopush (RX FIFO full)"
  | _ -> None
;;

let is_edge_wait = function
  | WRise _ | WFall _ | WEdge _ -> true
  | WPinHigh _ | WPinLow _ | WFlagHigh _ | WFlagLow _ -> false
;;

let eval_alu_known aop a b =
  match aop with
  | AAdd ->
    let r = a + b in
    r land 0xFFFF, (r land 0xFFFF) = 0, r > 0xFFFF
  | ASub ->
    let r = (a - b) land 0xFFFF in
    r, r = 0, a < b
  | AAnd ->
    let r = a land b land 0xFFFF in
    r, r = 0, false
  | AOr ->
    let r = (a lor b) land 0xFFFF in
    r, r = 0, false
  | AXor ->
    let r = (a lxor b) land 0xFFFF in
    r, r = 0, false
  | AShl ->
    let sh = b land 15 in
    let r = (a lsl sh) land 0xFFFF in
    r, r = 0, false
  | AShr ->
    let sh = b land 15 in
    let r = (a lsr sh) land 0xFFFF in
    r, r = 0, false
  | ACmp ->
    let r = (a - b) land 0xFFFF in
    a, r = 0, a < b
;;

(* One-step abstract successor transitions: returns list of (next_state, min_ticks, max_ticks).
   When [from_done = true], the instruction at [s.pc] has already completed (its stall
   resolved before the start event), so only its post-completion duration `1 + delay` runs. *)
let step_state ?(from_done = false) (p : Ir.program) lbl_tbl s =
  let n = Array.length p.instrs in
  if s.pc < 0 || s.pc >= n
  then []
  else (
    let ins = p.instrs.(s.pc) in
    let cost = 1 + ins.delay in
    let seq = pc_seq p s.pc in
    let seq_s = { s with pc = seq } in
    match ins.op with
    | IHalt -> []
    | INop | IPin _ | IFlag _ | ISet _ | IPush _ | IPull _ -> [ seq_s, cost, cost ]
    | ILdi (rd, imm) -> [ set_reg seq_s rd (Known (imm land 0xFFFF)), cost, cost ]
    | ICmpw (rd, imm) ->
      (match get_reg s rd with
       | Known a ->
         let _, z, c = eval_alu_known ACmp a (imm land 0xFFFF) in
         [ { seq_s with z = Some z; c = Some c }, cost, cost ]
       | Unknown -> [ { seq_s with z = None; c = None }, cost, cost ])
    | IAlu (aop, rd, rhs) ->
      let b_opt =
        match rhs with
        | RImm v -> Some v
        | RReg rm ->
          (match get_reg s rm with
           | Known v -> Some v
           | Unknown -> None)
      in
      (match get_reg s rd, b_opt with
       | Known a, Some b ->
         let res, z, c = eval_alu_known aop a b in
         let s' = if aop = ACmp then seq_s else set_reg seq_s rd (Known res) in
         [ { s' with z = Some z; c = Some c }, cost, cost ]
       | _ ->
         let s' = if aop = ACmp then seq_s else set_reg seq_s rd Unknown in
         [ { s' with z = None; c = None }, cost, cost ])
    | IMov (dst, mop, src) ->
      if String.lowercase_ascii dst = "pc"
      then []
      else (
        let src_val =
          match src with
          | "null" -> Known 0
          | "r0" -> s.r0
          | "r1" -> s.r1
          | "r2" -> s.r2
          | "r3" -> s.r3
          | _ -> Unknown
        in
        let v =
          match mop, src_val with
          | MNone, x -> x
          | MInv, Known x -> Known (lnot x land 0xFFFF)
          | _ -> Unknown
        in
        let s' =
          match dst with
          | "r0" -> set_reg seq_s 0 v
          | "r1" -> set_reg seq_s 1 v
          | "r2" -> set_reg seq_s 2 v
          | "r3" -> set_reg seq_s 3 v
          | _ -> seq_s
        in
        [ s', cost, cost ])
    | IOut (dst, _) ->
      if String.lowercase_ascii dst = "pc"
      then []
      else (
        let s' =
          match dst with
          | "r0" -> set_reg seq_s 0 Unknown
          | "r1" -> set_reg seq_s 1 Unknown
          | "r2" -> set_reg seq_s 2 Unknown
          | "r3" -> set_reg seq_s 3 Unknown
          | _ -> seq_s
        in
        [ s', cost, cost ])
    | IIn (src, _) ->
      if String.lowercase_ascii src = "line"
      then [ { seq_s with t = None }, cost, cost ]
      else [ seq_s, cost, cost ]
    | IWait { spec; timeout = Some tr; _ } ->
      (* Exact RTL semantics (src/pe_core.sv OP_WAIT):
         - On attempt k = 0..v (with register = v - k):
           * If condition holds (wbase): completes with t=0 (success takes priority over timeout
             even when register reaches 0 on attempt v!).
             Edge waits (rise/fall/edge) require in_wait=1, so attempt 0 cannot match; if v=0
             they can only time out on attempt 0, and if v>0 they match on any attempt k in 1..v.
           * Else if register == 0 (k = v): completes with t=1, reg=0 (timeout expiration).
           * Else: stalls 1 tick, decrements register by 1, sets in_wait=1.
         - On completion, delay countdown runs (cost = 1 + delay ticks). *)
      let edge = is_edge_wait spec in
      let s_tmo = { (set_reg seq_s tr (Known 0)) with t = Some true } in
      if from_done
      then (
        match get_reg s tr with
        | Known 0 when edge -> [ s_tmo, cost, cost ]
        | Known 0 ->
          let s_met = { (set_reg seq_s tr (Known 0)) with t = Some false } in
          [ s_met, cost, cost; s_tmo, cost, cost ]
        | _ ->
          let s_met = { (set_reg seq_s tr Unknown) with t = Some false } in
          [ s_met, cost, cost; s_tmo, cost, cost ])
      else (
        match get_reg s tr with
        | Known 0 ->
          if edge
          then [ s_tmo, cost, cost ]
          else (
            let s_met = { (set_reg seq_s tr (Known 0)) with t = Some false } in
            [ s_met, cost, cost; s_tmo, cost, cost ])
        | Known v ->
          let met_reg = if edge && v = 1 then Known 0 else Unknown in
          let s_met = { (set_reg seq_s tr met_reg) with t = Some false } in
          let met_min = cost + if edge then 1 else 0 in
          let met_max = cost + v in
          [ s_met, met_min, met_max; s_tmo, cost + v, cost + v ]
        | Unknown ->
          let s_met = { (set_reg seq_s tr Unknown) with t = Some false } in
          let met_min = cost + if edge then 1 else 0 in
          [ s_met, met_min, cost + 65535; s_tmo, cost, cost + 65535 ])
    | IWait { timeout = None; _ } -> [ seq_s, cost, cost ]
    | IJmp (cond, lbl) ->
      let tgt =
        match Hashtbl.find_opt lbl_tbl lbl with
        | Some t -> t
        | None -> error "internal error: unresolved label '%s'" lbl
      in
      let taken_s = { s with pc = tgt } in
      (match cond with
       | JAlways -> [ taken_s, cost, cost ]
       | JZero rd ->
         (match get_reg s rd with
          | Known 0 -> [ taken_s, cost, cost ]
          | Known _ -> [ seq_s, cost, cost ]
          | Unknown -> [ set_reg taken_s rd (Known 0), cost, cost; seq_s, cost, cost ])
       | JNonZero rd ->
         (match get_reg s rd with
          | Known 0 -> [ seq_s, cost, cost ]
          | Known _ -> [ taken_s, cost, cost ]
          | Unknown -> [ taken_s, cost, cost; set_reg seq_s rd (Known 0), cost, cost ])
       | JDec rd ->
         (match get_reg s rd with
          | Known 0 -> [ set_reg seq_s rd (Known 0xFFFF), cost, cost ]
          | Known v -> [ set_reg taken_s rd (Known ((v - 1) land 0xFFFF)), cost, cost ]
          | Unknown ->
            [ set_reg taken_s rd Unknown, cost, cost; set_reg seq_s rd (Known 0xFFFF), cost, cost ])
       | JZ ->
         (match s.z with
          | Some true -> [ taken_s, cost, cost ]
          | Some false -> [ seq_s, cost, cost ]
          | None -> [ { taken_s with z = Some true }, cost, cost; { seq_s with z = Some false }, cost, cost ])
       | JNotZ ->
         (match s.z with
          | Some false -> [ taken_s, cost, cost ]
          | Some true -> [ seq_s, cost, cost ]
          | None -> [ { taken_s with z = Some false }, cost, cost; { seq_s with z = Some true }, cost, cost ])
       | JC ->
         (match s.c with
          | Some true -> [ taken_s, cost, cost ]
          | Some false -> [ seq_s, cost, cost ]
          | None -> [ { taken_s with c = Some true }, cost, cost; { seq_s with c = Some false }, cost, cost ])
       | JNotC ->
         (match s.c with
          | Some false -> [ taken_s, cost, cost ]
          | Some true -> [ seq_s, cost, cost ]
          | None -> [ { taken_s with c = Some false }, cost, cost; { seq_s with c = Some true }, cost, cost ])
       | JT ->
         (match s.t with
          | Some true -> [ taken_s, cost, cost ]
          | Some false -> [ seq_s, cost, cost ]
          | None -> [ { taken_s with t = Some true }, cost, cost; { seq_s with t = Some false }, cost, cost ])
       | JNotT ->
         (match s.t with
          | Some false -> [ taken_s, cost, cost ]
          | Some true -> [ seq_s, cost, cost ]
          | None -> [ { taken_s with t = Some false }, cost, cost; { seq_s with t = Some true }, cost, cost ])
       | JPin _ | JNotPin _ | JFlag _ | JNotFlag _ | JNotOsre | JTxne | JRxf ->
         [ taken_s, cost, cost; seq_s, cost, cost ]))
;;

(* Exact control-flow / timing relevance mask: a register or flag that never feeds
   any conditional branch, comparison, or wait timeout cannot affect path feasibility
   or tick counts. Masking irrelevant components prevents spurious state explosion
   from data-only arithmetic (e.g. counters/accumulators) with zero loss of precision. *)
type relevance =
  { rel_reg : bool array
  ; rel_z : bool
  ; rel_c : bool
  ; rel_t : bool
  }

let reg_idx_of_name = function
  | "r0" -> Some 0
  | "r1" -> Some 1
  | "r2" -> Some 2
  | "r3" -> Some 3
  | _ -> None
;;

let compute_relevance (p : Ir.program) : relevance =
  let rel_reg = Array.make 4 false in
  let rel_z = ref false in
  let rel_c = ref false in
  let rel_t = ref false in
  Array.iter
    (fun ins ->
       match ins.op with
       | IJmp ((JZero r | JNonZero r | JDec r), _) -> rel_reg.(r) <- true
       | IJmp ((JZ | JNotZ), _) -> rel_z := true
       | IJmp ((JC | JNotC), _) -> rel_c := true
       | IJmp ((JT | JNotT), _) -> rel_t := true
       | IWait { timeout = Some r; _ } -> rel_reg.(r) <- true
       | _ -> ())
    p.instrs;
  let changed = ref true in
  while !changed do
    changed := false;
    let mark r =
      if not rel_reg.(r)
      then (
        rel_reg.(r) <- true;
        changed := true)
    in
    Array.iter
      (fun ins ->
         match ins.op with
         | ICmpw (rd, _) when !rel_z || !rel_c -> mark rd
         | IAlu (aop, rd, rhs) ->
           let affects_flags = !rel_z || !rel_c in
           let affects_reg = aop <> ACmp && rel_reg.(rd) in
           if affects_flags || affects_reg
           then (
             mark rd;
             match rhs with
             | RReg rm -> mark rm
             | RImm _ -> ())
         | IMov (dst, _, src) ->
           (match reg_idx_of_name dst, reg_idx_of_name src with
            | Some rd, Some rm when rel_reg.(rd) -> mark rm
            | _ -> ())
         | _ -> ())
      p.instrs
  done;
  { rel_reg; rel_z = !rel_z; rel_c = !rel_c; rel_t = !rel_t }
;;

let mask_state (rel : relevance) s =
  { pc = s.pc
  ; r0 = if rel.rel_reg.(0) then s.r0 else Unknown
  ; r1 = if rel.rel_reg.(1) then s.r1 else Unknown
  ; r2 = if rel.rel_reg.(2) then s.r2 else Unknown
  ; r3 = if rel.rel_reg.(3) then s.r3 else Unknown
  ; z = if rel.rel_z then s.z else None
  ; c = if rel.rel_c then s.c else None
  ; t = if rel.rel_t then s.t else None
  }
;;

(* Collect reachable states at every PC from entry (pc = 0), with self-loop acceleration.
   Returns `(by_pc, truncated)` where `truncated = true` iff exploration hit [limit]. *)
let reachable_states_checked ?(limit = 200_000) (p : Ir.program) lbl_tbl =
  let rel = compute_relevance p in
  let init = mask_state rel { (unknown_state 0) with z = Some false; c = Some false; t = Some false } in
  let visited = Hashtbl.create 256 in
  let by_pc : (int, state list) Hashtbl.t = Hashtbl.create 64 in
  let q = Queue.create () in
  let push st =
    let st = mask_state rel st in
    if not (Hashtbl.mem visited st)
    then (
      Hashtbl.replace visited st ();
      let prev = Option.value (Hashtbl.find_opt by_pc st.pc) ~default:[] in
      Hashtbl.replace by_pc st.pc (st :: prev);
      Queue.push st q)
  in
  push init;
  let may_reenter = ref false in
  let steps = ref 0 in
  while (not (Queue.is_empty q)) && !steps < limit do
    incr steps;
    let s = Queue.pop q in
    let ins = p.instrs.(s.pc) in
    if is_computed_jump ins.op then may_reenter := true;
    let fast =
      match ins.op with
      | IJmp (JDec rd, lbl) when Hashtbl.find_opt lbl_tbl lbl = Some s.pc ->
        (match get_reg s rd with
         | Known v when v > 1 ->
           push (set_reg s rd (Known 0));
           true
         | _ -> false)
      | _ -> false
    in
    if not fast then List.iter (fun (ns, _, _) -> push ns) (step_state p lbl_tbl s)
  done;
  let truncated = not (Queue.is_empty q) in
  (* A computed jump after an interval may re-enter any instruction with
     different registers and flags. Keep checking intervals that are safe
     for arbitrary input states. A computed jump inside still fails. *)
  if !may_reenter
  then Array.iteri (fun pc _ -> Hashtbl.replace by_pc pc [ unknown_state pc ]) p.instrs;
  by_pc, truncated
;;

let reachable_states (p : Ir.program) lbl_tbl =
  fst (reachable_states_checked p lbl_tbl)
;;

type path_result =
  | RReach of
      { min_t : int64
      ; max_t : int64
      ; min_path : int list
      ; max_path : int list
      }
  | RAvoided
  | RUnreachable
  | RUnbounded of int list
  | RBlocking of int * string
  | RComputedJump of int
  | RInconclusive of string

let combine_results r1 r2 =
  match r1, r2 with
  | RInconclusive m, _ | _, RInconclusive m -> RInconclusive m
  | RComputedJump pc, _ | _, RComputedJump pc -> RComputedJump pc
  | RBlocking (pc, why), _ | _, RBlocking (pc, why) -> RBlocking (pc, why)
  | RUnbounded cyc, _ | _, RUnbounded cyc -> RUnbounded cyc
  | RUnreachable, _ | _, RUnreachable -> RUnreachable
  | RAvoided, x | x, RAvoided -> x
  | RReach a, RReach b ->
    let min_t, min_path =
      if a.min_t <= b.min_t then a.min_t, a.min_path else b.min_t, b.min_path
    in
    let max_t, max_path =
      if a.max_t >= b.max_t then a.max_t, a.max_path else b.max_t, b.max_path
    in
    RReach { min_t; max_t; min_path; max_path }
;;

type dfs_frame =
  { f_state : state
  ; f_pc : int
  ; mutable f_cur_min : int
  ; mutable f_cur_max : int
  ; mutable f_rest : (state * int * int) list
  ; mutable f_acc : path_result
  }

let check_budget_interval
    ?(state_limit = 200_000)
    (p : Ir.program)
    lbl_tbl
    reach_tbl
    ~from_pcs
    ~from_phase
    ~to_pcs
    ~to_phase
    ~avoid_pcs
  =
  let is_to pc = List.mem pc to_pcs in
  let is_avoid pc = List.mem pc avoid_pcs in
  let rel = compute_relevance p in
  let memo : (state, path_result) Hashtbl.t = Hashtbl.create 256 in
  let active : (state, unit) Hashtbl.t = Hashtbl.create 64 in
  let wait_stall_range s = function
    | IWait { spec; timeout = Some tr; _ } ->
      let edge = is_edge_wait spec in
      (match get_reg s tr with
       | Known 0 -> 0, 0
       | Known n -> (if edge then 1 else 0), n
       | Unknown -> 0, 65535)
    | _ -> 0, 0
  in
  (* One accelerated countdown edge costs at most 65536 * 256 ticks.
     At the normal 200000-state limit a path can exceed 32 bits, but even
     multiplying the entire path by the maximum divider fits in int64. *)
  let lift_res pc min_c max_c = function
    | RReach r ->
      RReach
        { min_t = Int64.add (Int64.of_int min_c) r.min_t
        ; max_t = Int64.add (Int64.of_int max_c) r.max_t
        ; min_path = pc :: r.min_path
        ; max_path = pc :: r.max_path
        }
    | other -> other
  in
  (* Iterative explicit-stack DFS from a state AFTER the start event has fired:
     zero call-stack recursion, so large repeat counts (e.g. repeat 3000) never
     overflow either native or js_of_ocaml stacks. *)
  let explore root =
    let stack : dfs_frame Stack.t = Stack.create () in
    let cur_opt = ref (Some root) in
    let ret_opt = ref None in
    let final_res = ref RUnreachable in
    let finished = ref false in
    while not !finished do
      match !cur_opt with
      | Some raw_s ->
        cur_opt := None;
        let s = mask_state rel raw_s in
        let leaf =
          if is_to s.pc
          then (
            match to_phase with
            | Enter ->
              Some (RReach { min_t = 0L; max_t = 0L; min_path = [ s.pc ]; max_path = [ s.pc ] })
            | Done ->
              let op = p.instrs.(s.pc).op in
              (match blocking_reason p op with
               | Some why -> Some (RBlocking (s.pc, why))
               | None ->
                 let min_stall, max_stall = wait_stall_range s op in
                 Some
                   (RReach
                      { min_t = Int64.of_int min_stall
                      ; max_t = Int64.of_int max_stall
                      ; min_path = [ s.pc ]
                      ; max_path = [ s.pc ]
                      })))
          else if is_avoid s.pc
          then Some RAvoided
          else (
            match Hashtbl.find_opt memo s with
            | Some r -> Some r
            | None ->
              if Hashtbl.mem active s
              then Some (RUnbounded [ s.pc ])
              else if Hashtbl.length memo + Hashtbl.length active >= state_limit
              then
                Some
                  (RInconclusive
                     (Printf.sprintf
                        "state exploration limit (%d states) exceeded during budget verification"
                        state_limit))
              else (
                let ins = p.instrs.(s.pc) in
                if is_computed_jump ins.op
                then Some (RComputedJump s.pc)
                else (
                  match blocking_reason p ins.op with
                  | Some why -> Some (RBlocking (s.pc, why))
                  | None ->
                    let succs =
                      match ins.op with
                      | IJmp (JDec rd, lbl) when Hashtbl.find_opt lbl_tbl lbl = Some s.pc ->
                        (match get_reg s rd with
                         | Known v when v > 0 ->
                           let step_cost = 1 + ins.delay in
                           let seq = pc_seq p s.pc in
                           let exit_s = set_reg { s with pc = seq } rd (Known 0xFFFF) in
                           let total_loop = (v + 1) * step_cost in
                           [ exit_s, total_loop, total_loop ]
                         | _ -> step_state ~from_done:false p lbl_tbl s)
                      | _ -> step_state ~from_done:false p lbl_tbl s
                    in
                    (match succs with
                     | [] ->
                       Hashtbl.replace memo s RUnreachable;
                       Some RUnreachable
                     | (ns, mn, mx) :: rest ->
                       Hashtbl.replace active s ();
                       Stack.push
                         { f_state = s
                         ; f_pc = s.pc
                         ; f_cur_min = mn
                         ; f_cur_max = mx
                         ; f_rest = rest
                         ; f_acc = RAvoided
                         }
                         stack;
                       cur_opt := Some ns;
                       None))))
        in
        (match leaf with
         | Some r -> ret_opt := Some r
         | None -> ())
      | None ->
        let r = Option.get !ret_opt in
        ret_opt := None;
        if Stack.is_empty stack
        then (
          final_res := r;
          finished := true)
        else (
          let f = Stack.top stack in
          let sub = lift_res f.f_pc f.f_cur_min f.f_cur_max r in
          f.f_acc <- combine_results f.f_acc sub;
          match f.f_rest with
          | (ns, mn, mx) :: rest ->
            f.f_cur_min <- mn;
            f.f_cur_max <- mx;
            f.f_rest <- rest;
            cur_opt := Some ns
          | [] ->
            ignore (Stack.pop stack);
            Hashtbl.remove active f.f_state;
            Hashtbl.replace memo f.f_state f.f_acc;
            ret_opt := Some f.f_acc)
    done;
    !final_res
  in
  (* Launch from every reachable state at every from_pc *)
  let overall = ref RAvoided in
  let any_start = ref false in
  List.iter
    (fun fpc ->
       let starts =
         match Hashtbl.find_opt reach_tbl fpc with
         | Some (_ :: _ as l) -> l
         | _ -> [ unknown_state fpc ]
       in
       List.iter
         (fun st ->
            any_start := true;
            let op = p.instrs.(fpc).op in
            let r_from_st =
              if is_computed_jump op
              then RComputedJump fpc
              else (
                match from_phase with
                | Enter ->
                  (match blocking_reason p op with
                   | Some why -> RBlocking (fpc, why)
                   | None ->
                     if is_to fpc && to_phase = Done
                     then (
                       let min_stall, max_stall = wait_stall_range st op in
                       RReach
                         { min_t = Int64.of_int min_stall
                         ; max_t = Int64.of_int max_stall
                         ; min_path = [ fpc ]
                         ; max_path = [ fpc ]
                         })
                     else (
                       let succs = step_state ~from_done:false p lbl_tbl st in
                       match succs with
                       | [] -> RUnreachable
                       | _ ->
                         List.fold_left
                           (fun acc (ns, min_c, max_c) ->
                              let sub = lift_res st.pc min_c max_c (explore ns) in
                              combine_results acc sub)
                           RAvoided
                           succs))
                | Done ->
                  let succs = step_state ~from_done:true p lbl_tbl st in
                  (match succs with
                   | [] -> RUnreachable
                   | _ ->
                     List.fold_left
                       (fun acc (ns, min_c, max_c) ->
                          let sub = lift_res st.pc min_c max_c (explore ns) in
                          combine_results acc sub)
                       RAvoided
                       succs))
            in
            overall := combine_results !overall r_from_st)
         starts)
    from_pcs;
  if not !any_start then RUnreachable else !overall
;;

let format_path (p : Ir.program) pcs =
  let fmt_pc pc =
    let ins = p.instrs.(pc) in
    Printf.sprintf "[%02d] %s (+%d)" pc (Ir.string_of_op ins.op) (1 + ins.delay)
  in
  let len = List.length pcs in
  if len <= 40
  then pcs |> List.map fmt_pc |> String.concat " -> "
  else (
    let take n l =
      let rec loop acc i = function
        | _ when i = 0 -> List.rev acc
        | [] -> List.rev acc
        | x :: xs -> loop (x :: acc) (i - 1) xs
      in
      loop [] n l
    in
    let head = take 12 pcs |> List.map fmt_pc |> String.concat " -> " in
    let tail = take 12 (List.rev pcs) |> List.rev |> List.map fmt_pc |> String.concat " -> " in
    Printf.sprintf "%s -> ... (%d steps omitted) ... -> %s" head (len - 24) tail)
;;

(* A valid affine certificate can be more conservative than the state
   explorer. Both intervals must independently meet the source requirement. *)
let check_requirement ~consts ~pins (p : Ir.program) loc b ~min_t ~max_t =
  let ns_per_sec = Rat.of_nat (Rat.Nat.pow10 9) in
  let clk_ns_rat = Rat.div ns_per_sec p.clk_hz_rat in
  let classify_dur loc = function
    | (LongCycles _ | Cycles _) as d ->
      let n = Sema.count_ticks ~loc ~consts ~pins d in
      if n < 0L then error ~loc "timing budget duration must be >= 0 cycles, got %Ld" n;
      `Ticks n
    | Phys (ns_rat, lbl) -> `Phys (ns_rat, lbl)
  in
  let exact_int_ticks_opt ns_rat =
    if p.div_frac <> 0
    then None
    else (
      let tick_ns_rat = Rat.mul clk_ns_rat (Rat.of_int p.div_int) in
      Rat.to_exact_int_opt (Rat.div ns_rat tick_ns_rat))
  in
  let fmt_phys_req op_sym ns_rat lbl =
    match exact_int_ticks_opt ns_rat with
    | Some n -> Printf.sprintf "%s %d ticks" op_sym n
    | None -> Printf.sprintf "%s %s" op_sym lbl
  in
  let min_clk_i64 = tick_to_clk_min_i64 p.div_int p.div_frac min_t in
  let max_clk_i64 = tick_to_clk_max_i64 p.div_int p.div_frac max_t in
  let actual_min_ns_rat = Rat.mul (Rat.of_int64 min_clk_i64) clk_ns_rat in
  let actual_max_ns_rat = Rat.mul (Rat.of_int64 max_clk_i64) clk_ns_rat in
  let passed, req_str =
    match b.b_op with
    | BEq d ->
      (match classify_dur loc d with
       | `Ticks req ->
         min_t = req && max_t = req, Printf.sprintf "== %Ld ticks" req
       | `Phys (ns_rat, lbl) ->
         let ok =
           min_clk_i64 = max_clk_i64 && Rat.equal actual_min_ns_rat ns_rat
         in
         ok, fmt_phys_req "==" ns_rat lbl)
    | BLe d ->
      (match classify_dur loc d with
       | `Ticks req ->
         max_t <= req, Printf.sprintf "<= %Ld ticks" req
       | `Phys (ns_rat, lbl) ->
         Rat.le actual_max_ns_rat ns_rat, fmt_phys_req "<=" ns_rat lbl)
    | BGe d ->
      (match classify_dur loc d with
       | `Ticks req ->
         min_t >= req, Printf.sprintf ">= %Ld ticks" req
       | `Phys (ns_rat, lbl) ->
         Rat.ge actual_min_ns_rat ns_rat, fmt_phys_req ">=" ns_rat lbl)
    | BRange (dlo, dhi) ->
      (match classify_dur loc dlo, classify_dur loc dhi with
       | `Ticks lo, `Ticks hi ->
         if lo > hi then error ~loc "@budget range %Ld..%Ld has lo > hi" lo hi;
         min_t >= lo && max_t <= hi, Printf.sprintf "in %Ld..%Ld ticks" lo hi
       | `Phys (lo_rat, l1), `Phys (hi_rat, l2) ->
         if Rat.compare lo_rat hi_rat > 0
         then error ~loc "@budget range %s..%s has lo > hi" l1 l2;
         let ok =
           Rat.ge actual_min_ns_rat lo_rat && Rat.le actual_max_ns_rat hi_rat
         in
         let req =
           match exact_int_ticks_opt lo_rat, exact_int_ticks_opt hi_rat with
           | Some lo, Some hi -> Printf.sprintf "in %d..%d ticks" lo hi
           | _ -> Printf.sprintf "in %s..%s" l1 l2
         in
         ok, req
       | _ ->
         error ~loc "@budget range endpoints must both be cycles or both physical time (ns/us/ms/s)")
  in
  (passed, req_str), (min_clk_i64, max_clk_i64), (actual_min_ns_rat, actual_max_ns_rat)
;;

let verify ?(state_limit = 200_000) ~(env : Sema.env) (p : Ir.program) (budgets : (loc * budget_spec) list)
  : budget_summary list
  =
  (* Unified placement and 256-word bank boundary check (including `origin`) *)
  ignore (Ir.compute_placement p);
  (* Validate side-set & delay bounds on every instruction *)
  let max_side = (1 lsl p.side_count) - 1 in
  Array.iteri
    (fun idx ins ->
       if ins.delay < 0 || ins.delay > p.max_delay
       then
         error
           ?loc:ins.loc
           "instruction [%02d] delay %d exceeds maximum %d for current side_set configuration"
           idx
           ins.delay
           p.max_delay;
       match ins.side with
       | Some v ->
         if p.side_count = 0
         then error ?loc:ins.loc "instruction [%02d] uses side-set without side_set declaration" idx;
         if v < 0 || v > max_side
         then
           error
             ?loc:ins.loc
             "instruction [%02d] side value %d exceeds max %d"
             idx
             v
             max_side
       | None ->
         if p.side_count > 0 && not p.side_opt
         then error ?loc:ins.loc "instruction [%02d] missing mandatory side-set" idx)
    p.instrs;
  if budgets = []
  then []
  else (
    let lbl_tbl = Ir.label_table p in
    let pt_tbl = Ir.point_table p in
    let reach_tbl, truncated = reachable_states_checked ~limit:state_limit p lbl_tbl in
    if truncated
    then
      error
        "timing analysis inconclusive: reachable state exploration exceeded %d states (cannot soundly verify @budget)"
        state_limit;
    let resolve_pt loc nm =
      match Hashtbl.find_opt pt_tbl nm with
      | Some (_ :: _ as pcs) -> pcs
      | _ -> error ~loc "@budget references unknown point/label '%s'" nm
    in
    List.mapi
      (fun idx (loc, b) ->
         let bname =
           match b.b_name with
           | Some n -> n
           | None -> Printf.sprintf "budget_%d" idx
         in
         let from_pcs = resolve_pt loc (fst b.b_from) in
         let from_phase = snd b.b_from in
         let to_pcs = resolve_pt loc (fst b.b_to) in
         let to_phase = snd b.b_to in
         let avoid_pcs = List.concat_map (resolve_pt loc) b.b_avoid in
         let res =
           check_budget_interval
             ~state_limit
             p
             lbl_tbl
             reach_tbl
             ~from_pcs
             ~from_phase
             ~to_pcs
             ~to_phase
             ~avoid_pcs
         in
         match res with
         | RInconclusive msg ->
           error
             ~loc
             "timing budget '%s' (%s.%s -> %s.%s) inconclusive: %s"
             bname
             (fst b.b_from)
             (Ir.format_phase from_phase)
             (fst b.b_to)
             (Ir.format_phase to_phase)
             msg
         | RComputedJump pc ->
           error
             ~loc
             "timing budget '%s' (%s.%s -> %s.%s) FAILED: computed jump (write to pc) at [%02d] '%s' cannot be statically bounded"
             bname
             (fst b.b_from)
             (Ir.format_phase from_phase)
             (fst b.b_to)
             (Ir.format_phase to_phase)
             pc
             (Ir.string_of_op p.instrs.(pc).op)
         | RBlocking (pc, why) ->
           error
             ~loc
             "timing budget '%s' (%s.%s -> %s.%s) FAILED: %s at [%02d] '%s' can stall unboundedly inside finite @budget"
             bname
             (fst b.b_from)
             (Ir.format_phase from_phase)
             (fst b.b_to)
             (Ir.format_phase to_phase)
             why
             pc
             (Ir.string_of_op p.instrs.(pc).op)
         | RAvoided | RUnreachable ->
           error
             ~loc
             "timing budget '%s' (%s -> %s) FAILED: target is unreachable on at least one feasible path"
             bname
             (fst b.b_from)
             (fst b.b_to)
         | RUnbounded cyc ->
           error
             ~loc
             "timing budget '%s' (%s -> %s) FAILED: unbounded cycle detected at %s"
             bname
             (fst b.b_from)
             (fst b.b_to)
             (format_path p cyc)
         | RReach { min_t; max_t; min_path; max_path } ->
           let (passed, req_str), (min_clk_i64, max_clk_i64), (actual_min_ns_rat, actual_max_ns_rat) =
             check_requirement ~consts:env.consts ~pins:env.pins p loc b ~min_t ~max_t
           in
           if not passed
           then
             error
               ~loc
               "timing budget '%s' (%s.%s -> %s.%s) FAILED: actual [%Ld, %Ld] ticks ([%Ld, %Ld] clk = [%s, %s] ns across 256 phases), required %s\n  min path (%Ld ticks): %s\n  max path (%Ld ticks): %s"
               bname
               (fst b.b_from)
               (Ir.format_phase from_phase)
               (fst b.b_to)
               (Ir.format_phase to_phase)
               min_t
               max_t
               min_clk_i64
               max_clk_i64
               (Rat.format actual_min_ns_rat)
               (Rat.format actual_max_ns_rat)
               req_str
               min_t
               (format_path p min_path)
               max_t
               (format_path p max_path);
           { bs_name = bname
           ; bs_from = b.b_from
           ; bs_to = b.b_to
           ; bs_min_ticks = min_t
           ; bs_max_ticks = max_t
           ; bs_min_clk = min_clk_i64
           ; bs_max_clk = max_clk_i64
           ; bs_req = req_str
           ; bs_passed = true
           })
      budgets)
;;
