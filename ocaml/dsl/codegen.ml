(* Timing-aware code generator: lowers validated .wld AST into Wirelingo IR.
   Implements:
   - Exact delay-slot synthesis (single instruction, multi-nop split, or 2-word
     ldi+jmp countdown loop when a free register is available)
   - Prologue ldi-into-nop fusion before `repeat N`
   - Loop-backedge delay absorption inside `repeat N` (including `if/else` tails)
   - Tail-jump folding into pure-delay instructions and `.wrap` fallthrough *)

open Ast
open Ir
open Sema

type tail_ctx =
  | TailNone
  | TailWrap of string
  | TailJump of string

type ctx =
  { env : Sema.env
  ; mutable rev_instrs : instr list
  ; mutable cold_blocks : instr list list
  ; mutable pending_labels : string list
  ; mutable pending_points : string list
  ; mutable next_lbl : int
  ; mutable wrap_bottom : int option
  ; mutable wrap_top : int option
  ; mutable crc_meta : (int * int * int) option
  ; mutable in_tap : bool
  ; mutable out_tap : bool
  }

let fresh_label ctx pfx =
  let n = ctx.next_lbl in
  ctx.next_lbl <- n + 1;
  Printf.sprintf "L_%s_%d" pfx n
;;

let cur_pc ctx = List.length ctx.rev_instrs

let eval_const_e ctx loc e =
  Sema.eval_const ~loc ~consts:ctx.env.consts ~pins:ctx.env.pins e
;;

let eval_pin_e ctx loc e =
  Sema.eval_pin ~loc ~consts:ctx.env.consts ~pins:ctx.env.pins e
;;

let resolve_dur ctx loc d =
  Sema.resolve_duration
    ~loc
    ~consts:ctx.env.consts
    ~pins:ctx.env.pins
    ~clk_hz_rat:ctx.env.clk_hz_rat
    ~div_int:ctx.env.div_int
    ~div_frac:ctx.env.div_frac
    ~allow_zero:false
    d
;;

let resolve_side ctx loc side_opt =
  let env = ctx.env in
  if env.side_count = 0
  then (
    match side_opt with
    | None -> None
    | Some _ -> error ~loc "side-set used without 'side_set' in protocol header")
  else (
    match side_opt with
    | Some e ->
      let v = eval_const_e ctx loc e in
      let limit = 1 lsl env.side_count in
      if v < 0 || v >= limit
      then error ~loc "side-set value %d out of range 0..%d" v (limit - 1);
      Some v
    | None ->
      if env.side_opt
      then None
      else
        error
          ~loc
          "side-set is mandatory on every instruction (add 'side <v>' or declare 'side_set %d opt;')"
          env.side_count)
;;

let reg_hw ctx loc name =
  match Hashtbl.find_opt ctx.env.reg_alloc name with
  | Some r -> r
  | None -> error ~loc "undeclared register '%s'" name
;;

let loc_operand ctx loc name =
  match Hashtbl.find_opt ctx.env.reg_alloc name with
  | Some r -> Printf.sprintf "r%d" r
  | None ->
    let s = String.lowercase_ascii name in
    if Sema.is_special_loc s
    then s
    else error ~loc "unknown register or hardware location '%s'" name
;;

let stmt_free_regs ctx sn =
  match Hashtbl.find_opt ctx.env.stmt_ids sn with
  | None -> []
  | Some id -> Option.value (Hashtbl.find_opt ctx.env.stmt_free_regs id) ~default:[]
;;

let stmt_scratch ctx sn =
  let id = Hashtbl.find ctx.env.stmt_ids sn in
  Hashtbl.find ctx.env.stmt_scratch id
;;

let emit ctx ?comment ?loc ?(delay = 0) ~side op =
  let labels = List.rev ctx.pending_labels in
  let points = List.rev ctx.pending_points in
  ctx.pending_labels <- [];
  ctx.pending_points <- [];
  let ins = { labels; points; op; side; delay; comment; loc } in
  ctx.rev_instrs <- ins :: ctx.rev_instrs;
  ins
;;

let queue_label ctx lbl = ctx.pending_labels <- lbl :: ctx.pending_labels
let queue_point ctx pt = ctx.pending_points <- pt :: ctx.pending_points

(* Synthesize an exact N-cycle pure delay (N >= 1) *)
let emit_pure_delay ctx ~loc ~side ~free_regs ?comment cycles =
  if cycles < 1 then error ~loc "delay must be >= 1 cycle, got %d" cycles;
  let max_step = ctx.env.max_delay + 1 in
  if cycles <= max_step
  then ignore (emit ctx ~loc ~side ~delay:(cycles - 1) ?comment INop)
  else if cycles <= 2 * max_step || free_regs = []
  then (
    let rem = ref cycles in
    let first = ref true in
    while !rem > 0 do
      let step = min max_step !rem in
      let c = if !first then comment else Some "delay continuation" in
      ignore (emit ctx ~loc ~side ~delay:(step - 1) ?comment:c INop);
      first := false;
      rem := !rem - step
    done)
  else (
    (* Use a free register for a compact 2-word exact countdown loop *)
    let r = List.hd free_regs in
    if cycles <= 65537
    then (
      let n = cycles - 2 in
      let c1 =
        match comment with
        | Some s -> Printf.sprintf "%s (synthesized %d-tick delay)" s cycles
        | None -> Printf.sprintf "synthesized %d-tick delay" cycles
      in
      ignore (emit ctx ~loc ~side ~delay:0 ~comment:c1 (ILdi (r, n)));
      let lbl = fresh_label ctx "delay" in
      queue_label ctx lbl;
      ignore
        (emit
           ctx
           ~loc
           ~side
           ~delay:0
           ~comment:(Printf.sprintf "%d ticks remaining" (cycles - 1))
           (IJmp (JDec r, lbl))))
    else (
      (* Very long delay (> 65537 cycles): use max_delay per loop iteration *)
      let iters = (cycles - 1) / max_step in
      if iters > 65536
      then error ~loc "delay %d cycles exceeds 16-bit hardware delay loop capacity" cycles;
      let rem = cycles - 1 - (iters * max_step) in
      ignore
        (emit
           ctx
           ~loc
           ~side
           ~delay:0
           ~comment:(Printf.sprintf "synthesized %d-tick delay" cycles)
           (ILdi (r, iters - 1)));
      let lbl = fresh_label ctx "delay" in
      queue_label ctx lbl;
      ignore (emit ctx ~loc ~side ~delay:(max_step - 1) (IJmp (JDec r, lbl)));
      if rem > 0
      then ignore (emit ctx ~loc ~side ~delay:(rem - 1) ~comment:"delay remainder" INop)))
;;

(* An out-of-line continuation has its own labels and no implicit fallthrough
   into the main block. Keep the shared label counter and side effects. *)
let cold_block ctx label body =
  let saved_rev = ctx.rev_instrs in
  let saved_pl = ctx.pending_labels in
  let saved_pp = ctx.pending_points in
  ctx.rev_instrs <- [];
  ctx.pending_labels <- [ label ];
  ctx.pending_points <- [];
  body ();
  ctx.cold_blocks <- ctx.cold_blocks @ [ List.rev ctx.rev_instrs ];
  ctx.rev_instrs <- saved_rev;
  ctx.pending_labels <- saved_pl;
  ctx.pending_points <- saved_pp
;;

(* Spend exactly [ticks] on this side value, jumping on the last instruction. *)
let delay_and_jump ctx ~loc ~side ~free_regs ~comment ticks target =
  if ticks <= ctx.env.max_delay + 1
  then ignore (emit ctx ~loc ~side ~delay:(ticks - 1) ~comment (IJmp (JAlways, target)))
  else (
    emit_pure_delay ctx ~loc ~side ~free_regs (ticks - 1);
    ignore (emit ctx ~loc ~side (IJmp (JAlways, target))))
;;

(* Emit an instruction that should span exact `cycles` ticks total (including its own 1 tick) *)
let emit_op_for ctx ~loc ~side ~dur ~free_regs ?comment op =
  let cycles =
    match dur with
    | None -> 1
    | Some d -> resolve_dur ctx loc d
  in
  let max_step = ctx.env.max_delay + 1 in
  if cycles <= max_step
  then ignore (emit ctx ~loc ~side ~delay:(cycles - 1) ?comment op)
  else (
    let rest = cycles - max_step in
    let first op = ignore (emit ctx ~loc ~side ~delay:ctx.env.max_delay ?comment op) in
    match op with
    | IJmp (test, target) ->
      (* Sample the condition on its original tick. Both edges owe the
         remaining delay, so a taken branch needs a continuation too. *)
      let taken = fresh_label ctx "taken" in
      first (IJmp (test, taken));
      emit_pure_delay ctx ~loc ~side ~free_regs rest;
      cold_block ctx taken (fun () ->
        delay_and_jump ctx ~loc ~side ~free_regs ~comment:"taken branch delay" rest target)
    | IMov ("pc", _, _) | IOut ("pc", _) ->
      error ~loc "computed jump duration exceeds %d ticks: a PC write skips continuation words" max_step
    | _ ->
      first op;
      emit_pure_delay ctx ~loc ~side ~free_regs rest)
;;

(* Charge an explicit condition duration from its first instruction, including
   a required compare. With no duration, emit each instruction for one tick. *)
let emit_condition ctx ~loc ~side ~dur ~free_regs (cmp, test) label =
  let dur =
    match cmp, dur with
    | Some _, Some d ->
      let ticks = resolve_dur ctx loc d in
      if ticks < 2 then error ~loc "condition needs at least 2 ticks for compare and branch";
      Some (Cycles (EInt (ticks - 1)))
    | _ -> dur
  in
  Option.iter (fun op -> ignore (emit ctx ~loc ~side op)) cmp;
  emit_op_for ctx ~loc ~side ~dur ~free_regs (IJmp (test, label))
;;

let same_side_pin ctx p =
  ctx.env.side_count = 1
  && not ctx.env.side_pindirs
  && Option.value ctx.env.side_pins ~default:0 = p
;;

(* Only the output-only pads drive unconditionally. Elsewhere a PIN hi/lo
   also writes PIN_OE, which a side-set write to PIN_OUT cannot replace. *)
let fixed_output p = p >= 8 && p <= 14

(* The ISA gives side-set priority on the targeted register. Do not let a
   side bit silently reverse an explicit request to drive or release a pin. *)
let check_drive_side ctx loc p action side =
  let base = Option.value ctx.env.side_pins ~default:0 in
  let i = (p - base) land 31 in
  match side with
  | Some v when i < ctx.env.side_count ->
    let bit = (v lsr i) land 1 in
    let conflict =
      match ctx.env.side_pindirs, action with
      | true, (PinHi | PinLo) -> bit = 0
      | true, PinHiz -> bit = 1
      | false, PinHi -> bit = 0
      | false, PinLo -> bit = 1
      | false, PinToggle -> true
      | true, PinToggle | false, PinHiz -> false
    in
    if conflict
    then error ~loc "drive on pin %d conflicts with side-set bit %d (%s)" p i
           (if ctx.env.side_pindirs then "output enable" else "output data")
  | _ -> ()
;;

(* Check whether a statement is a pure side/delay drive of exact constant cycles *)
let pure_drive_info ctx (sn : stmt_node) =
  let loc = sn.sloc in
  match sn.stmt with
  | SDriveSide { side_val; dur } ->
    let s = resolve_side ctx loc (Some side_val) in
    let cyc =
      match dur with
      | None -> 1
      | Some d -> resolve_dur ctx loc d
    in
    Some (s, cyc)
  | SDelay { dur; side } ->
    let s = resolve_side ctx loc side in
    let cyc = resolve_dur ctx loc dur in
    Some (s, cyc)
  | SDrivePin { pin; action = (PinLo | PinHi) as act; side = None; dur } ->
    let p = eval_pin_e ctx loc pin in
    if fixed_output p && same_side_pin ctx p
    then (
      let sv = if act = PinHi then 1 else 0 in
      let cyc =
        match dur with
        | None -> 1
        | Some d -> resolve_dur ctx loc d
      in
      Some (Some sv, cyc))
    else None
  | _ -> None
;;

(* Only instructions can carry a tail jump. An uninitialized declaration
   is compile-time only. A point needs a target in its own source block. *)
let split_last stmts =
  let rec trim = function
    | { stmt = SRegDecl { r_init = None; _ }; _ } :: rest -> trim rest
    | { stmt = SPoint name; sloc } :: _ ->
      error ~loc:sloc "trailing @point '%s' has no following instruction in this block" name
    | [] -> None
    | last :: rev_init -> Some (List.rev rev_init, last)
  in
  trim (List.rev stmts)
;;

let last_pure_drive ctx stmts =
  match split_last stmts with
  | None -> None
  | Some (_, last) -> pure_drive_info ctx last
;;

(* Resolve `cond` into an optional pre-compare instruction + inverted jmp_cond (jump when FALSE) *)
let compile_cond_false ctx loc ~side cond =
  match cond with
  | CRegZero r -> None, JNonZero (reg_hw ctx loc r)
  | CRegNonZero r -> None, JZero (reg_hw ctx loc r)
  | CPin (p, lvl) ->
    let pv = eval_pin_e ctx loc p in
    None, if lvl then JNotPin pv else JPin pv
  | CFlag (k, lvl) ->
    let kv = eval_const_e ctx loc k in
    if kv < 0 || kv > 7 then error ~loc "flag index %d out of range 0..7" kv;
    None, if lvl then JNotFlag kv else JFlag kv
  | CNotTAlias _ -> None, JT
  | CTimeout lvl -> None, if lvl then JNotT else JT
  | COsrNotEmpty ->
    (* No direct inverse of !osre; caller handles via jmp !osre, then_lbl *)
    error ~loc "condition 'osr_not_empty' is only supported in direct branch form"
  | CTxNotEmpty | CRxFull ->
    error ~loc "condition '%s' requires direct branch form" (if cond = CTxNotEmpty then "txne" else "rxf")
  | CCmp (cmp, r, rhs) ->
    let rd = reg_hw ctx loc r in
    let cmp_op =
      match rhs with
      | EIdent s when Hashtbl.mem ctx.env.reg_alloc s ->
        IAlu (ACmp, rd, RReg (Hashtbl.find ctx.env.reg_alloc s))
      | _ ->
        let v = eval_const_e ctx loc rhs in
        if v < 0 || v > 65535
        then error ~loc "comparison immediate %d out of range 0..65535" v;
        if v >= 8192 then ICmpw (rd, v) else IAlu (ACmp, rd, RImm v)
    in
    (* ISA §5.2 ALU CMP sets carry C=1 on unsigned borrow (rd < rhs), C=0 when rd >= rhs. *)
    let jfalse =
      match cmp with
      | Eq -> JNotZ
      | Neq -> JZ
      | Lt -> JNotC
      | Ge -> JC
    in
    ignore side;
    Some cmp_op, jfalse
;;

let compile_cond_true _ctx _loc cond =
  match cond with
  | COsrNotEmpty -> Some JNotOsre
  | CTxNotEmpty -> Some JTxne
  | CRxFull -> Some JRxf
  | _ -> None
;;

let lower_alu_op loc = function
  | Add -> AAdd
  | Sub -> ASub
  | And -> AAnd
  | Or -> AOr
  | Xor -> AXor
  | Shl -> AShl
  | Shr -> AShr
  | Mul | Div | Mod ->
    error ~loc "ALU operator (*, /, %%) is only supported in compile-time constant expressions"
;;

let lower_assign ctx ~loc ~side ~dur ~free_regs dst expr =
  let env = ctx.env in
  let dst_is_reg = Hashtbl.mem env.reg_alloc dst in
  let dst_op = loc_operand ctx loc dst in
  (* Case 1: compile-time constant -> ldi (if dst is reg) or mov null / ~null *)
  match Sema.wide_value env.consts env.pins expr with
  | Some v when dst_is_reg ->
    if Z.lt v (Z.of_int (-32768)) || Z.gt v (Z.of_int 65535)
    then error ~loc "immediate %s does not fit in 16-bit register" (Z.to_string v);
    let v16 = Z.to_int v land 0xFFFF in
    emit_op_for ctx ~loc ~side ~dur ~free_regs (ILdi (Hashtbl.find env.reg_alloc dst, v16))
  | Some v when Z.equal v Z.zero ->
    emit_op_for ctx ~loc ~side ~dur ~free_regs (IMov (dst_op, MNone, "null"))
  | Some v when Z.equal v Z.minus_one || Z.equal v Wirelingo_asm.Isa.z_u32_mask ->
    emit_op_for ctx ~loc ~side ~dur ~free_regs (IMov (dst_op, MInv, "null"))
  | _ ->
    (* Case 2: direct move / unary mov (~x, ::x) *)
    (match expr with
     | EIdent s ->
       let src_op = loc_operand ctx loc s in
       emit_op_for ctx ~loc ~side ~dur ~free_regs (IMov (dst_op, MNone, src_op))
     | EUnop (BitNot, EIdent s) ->
       let src_op = loc_operand ctx loc s in
       emit_op_for ctx ~loc ~side ~dur ~free_regs (IMov (dst_op, MInv, src_op))
     | EUnop (BitRev, EIdent s) ->
       let src_op = loc_operand ctx loc s in
       emit_op_for ctx ~loc ~side ~dur ~free_regs (IMov (dst_op, MRev, src_op))
     | EBinop (op, EIdent lhs, rhs) when dst_is_reg ->
       let rd = Hashtbl.find env.reg_alloc dst in
       let aop = lower_alu_op loc op in
       let lhs_hw = Hashtbl.find_opt env.reg_alloc lhs in
       let rhs_op =
         match rhs with
         | EIdent s when Hashtbl.mem env.reg_alloc s ->
           RReg (Hashtbl.find env.reg_alloc s)
         | _ ->
           let v = eval_const_e ctx loc rhs in
           if v < 0 || v > 8191
           then error ~loc "ALU immediate %d out of range 0..8191" v;
           RImm v
       in
       let emit_with_prefix prefix_cycles op_final =
         match dur with
         | None -> emit_op_for ctx ~loc ~side ~dur:None ~free_regs op_final
         | Some d ->
           let total = resolve_dur ctx loc d in
           let rem = total - prefix_cycles in
           if rem < 1
           then
             error
               ~loc
               "timing budget too tight: %d cycles cannot fit %d-instruction assignment"
               total
               (prefix_cycles + 1);
           emit_op_for ctx ~loc ~side ~dur:(Some (Cycles (EInt rem))) ~free_regs op_final
       in
       if lhs_hw = Some rd
       then emit_op_for ctx ~loc ~side ~dur ~free_regs (IAlu (aop, rd, rhs_op))
       else (
         match rhs_op with
         | RReg r_rhs when r_rhs = rd ->
           let commutative =
             match aop with
             | AAdd | AAnd | AOr | AXor -> true
             | ASub | AShl | AShr | ACmp -> false
           in
           (match commutative, lhs_hw with
            | true, Some r_lhs ->
              emit_op_for ctx ~loc ~side ~dur ~free_regs (IAlu (aop, rd, RReg r_lhs))
            | _ ->
              let avail =
                List.filter
                  (fun r -> r <> rd && Some r <> lhs_hw)
                  free_regs
              in
              (match avail with
               | tmp :: _ ->
                 let tmp_op = Printf.sprintf "r%d" tmp in
                 let src_op = loc_operand ctx loc lhs in
                 ignore
                   (emit ctx ~loc ~side ~delay:0 ~comment:"preserve aliased RHS" (IMov (tmp_op, MNone, dst_op)));
                 ignore (emit ctx ~loc ~side ~delay:0 (IMov (dst_op, MNone, src_op)));
                 emit_with_prefix 2 (IAlu (aop, rd, RReg tmp))
               | [] ->
                 error
                   ~loc
                   "aliased binary assignment to '%s' (r%d) requires a free scratch register to preserve live RHS, but all 4 hardware registers (r0..r3) are live"
                   dst
                   rd))
         | _ ->
           let src_op = loc_operand ctx loc lhs in
           ignore (emit ctx ~loc ~side ~delay:0 (IMov (dst_op, MNone, src_op)));
           emit_with_prefix 1 (IAlu (aop, rd, rhs_op)))
     | _ ->
       error
         ~loc
         "complex runtime expression cannot be lowered to single-register Wirelingo ALU ops; split into explicit register statements")
;;

(* Lower a list of statements; optionally donate `donate_last` cycles from the final pure drive,
   and optionally honor `tail` for the final statement. *)
let rec lower_stmts ctx ?(top_level = false) ?(donate_last = 0) ~tail stmts =
  match split_last stmts with
  | None ->
    (match tail with
     | TailJump lbl ->
       let s = resolve_side ctx (Ast.{ file = "<internal>"; line = 0; col = 0 }) None in
       ignore (emit ctx ~side:s ~delay:0 (IJmp (JAlways, lbl)))
     | TailNone | TailWrap _ -> ())
  | Some (init, last) ->
    List.iter (lower_stmt ctx ~top_level ~donate:0 ~tail:TailNone) init;
    lower_stmt ctx ~top_level ~donate:donate_last ~tail last

and lower_stmt ctx ~top_level ~donate ~tail (sn : stmt_node) =
  let loc = sn.sloc in
  let free_regs = stmt_free_regs ctx sn in
  (* Helper: emit pure drive honoring `donate` and `tail` *)
  let emit_drive_with_tail side cycles =
    let eff = cycles - donate in
    if eff < 1
    then error ~loc "timing budget too tight: %d cycles cannot accommodate control-flow overhead (%d)" cycles donate;
    match tail with
    | TailJump lbl ->
      let comment = if donate > 0 then "folded branch + backedge slot" else "folded branch" in
      delay_and_jump ctx ~loc ~side ~free_regs ~comment eff lbl
    | TailNone | TailWrap _ ->
      let comment = if donate > 0 then Some "backedge slot absorbed" else None in
      emit_pure_delay ctx ~loc ~side ~free_regs ?comment eff
  in
  let finish_non_drive_tail side =
    if donate > 0
    then error ~loc "internal error: donate > 0 on non-drive statement";
    match tail with
    | TailJump lbl -> ignore (emit ctx ~loc ~side ~delay:0 (IJmp (JAlways, lbl)))
    | TailNone | TailWrap _ -> ()
  in
  match sn.stmt with
  | SPoint name -> queue_point ctx name
  | SRegDecl { r_name; r_init; r_side; r_dur; _ } ->
    (match r_init with
     | None -> ()
     | Some e ->
       let side = resolve_side ctx loc r_side in
       lower_assign ctx ~loc ~side ~dur:r_dur ~free_regs r_name e;
       finish_non_drive_tail side)
  | SAssign { a_dst; a_expr; a_side; a_dur } ->
    let side = resolve_side ctx loc a_side in
    lower_assign ctx ~loc ~side ~dur:a_dur ~free_regs a_dst a_expr;
    finish_non_drive_tail side
  | SAluAssign { aa_dst; aa_op; aa_rhs; aa_side; aa_dur } ->
    let side = resolve_side ctx loc aa_side in
    let rd = reg_hw ctx loc aa_dst in
    let aop = lower_alu_op loc aa_op in
    let rhs =
      match aa_rhs with
      | EIdent s when Hashtbl.mem ctx.env.reg_alloc s ->
        RReg (Hashtbl.find ctx.env.reg_alloc s)
      | _ ->
        let v = eval_const_e ctx loc aa_rhs in
        if v < 0 || v > 8191
        then error ~loc "ALU immediate %d out of range 0..8191" v;
        RImm v
    in
    emit_op_for ctx ~loc ~side ~dur:aa_dur ~free_regs (IAlu (aop, rd, rhs));
    finish_non_drive_tail side
  | SPull { ifempty; block; side; dur } ->
    let s = resolve_side ctx loc side in
    emit_op_for ctx ~loc ~side:s ~dur ~free_regs (IPull { ifempty; block });
    finish_non_drive_tail s
  | SPush { iffull; block; side; dur } ->
    let s = resolve_side ctx loc side in
    emit_op_for ctx ~loc ~side:s ~dur ~free_regs (IPush { iffull; block });
    finish_non_drive_tail s
  | SDriveSide { side_val; dur } ->
    let s = resolve_side ctx loc (Some side_val) in
    let cycles =
      match dur with
      | None -> 1
      | Some d -> resolve_dur ctx loc d
    in
    emit_drive_with_tail s cycles
  | SDelay { dur; side } ->
    let s = resolve_side ctx loc side in
    let cycles = resolve_dur ctx loc dur in
    emit_drive_with_tail s cycles
  | SDrivePin { pin; action; side; dur } ->
    let p = eval_pin_e ctx loc pin in
    let use_side =
      side = None
      && same_side_pin ctx p
      && (action = PinLo || action = PinHi)
    in
    if use_side && fixed_output p
    then (
      let sv = if action = PinHi then 1 else 0 in
      let cycles =
        match dur with
        | None -> 1
        | Some d -> resolve_dur ctx loc d
      in
      emit_drive_with_tail (Some sv) cycles)
    else (
      let s =
        if use_side then Some (if action = PinHi then 1 else 0)
        else resolve_side ctx loc side
      in
      check_drive_side ctx loc p action s;
      emit_op_for ctx ~loc ~side:s ~dur ~free_regs (IPin (p, action));
      finish_non_drive_tail s)
  | SEmit { value; pindirs; side; dur } ->
    let v = eval_const_e ctx loc value in
    if v < 0 || v > 31 then error ~loc "emit value %d out of range 0..31" v;
    let s = resolve_side ctx loc side in
    emit_op_for ctx ~loc ~side:s ~dur ~free_regs (ISet (pindirs, v));
    finish_non_drive_tail s
  | SShiftOut { bits; dst; side; dur } ->
    let n = eval_const_e ctx loc bits in
    if n < 1 || n > 32 then error ~loc "shift_out bit count %d out of range 1..32" n;
    let dst_op =
      match dst with
      | None -> "pins"
      | Some d -> loc_operand ctx loc d
    in
    let s = resolve_side ctx loc side in
    emit_op_for ctx ~loc ~side:s ~dur ~free_regs (IOut (dst_op, n));
    finish_non_drive_tail s
  | SShiftIn { bits; src; side; dur } ->
    let n = eval_const_e ctx loc bits in
    if n < 1 || n > 32 then error ~loc "shift_in bit count %d out of range 1..32" n;
    let src_op =
      match src with
      | None -> "pins"
      | Some nm -> loc_operand ctx loc nm
    in
    let s = resolve_side ctx loc side in
    emit_op_for ctx ~loc ~side:s ~dur ~free_regs (IIn (src_op, n));
    finish_non_drive_tail s
  | SWait { kind; target; qual; timeout; side; dur } ->
    let s = resolve_side ctx loc side in
    let spec =
      match kind with
      | WaitRise -> WRise (eval_pin_e ctx loc target)
      | WaitFall -> WFall (eval_pin_e ctx loc target)
      | WaitEdge -> WEdge (eval_pin_e ctx loc target)
      | WaitHigh -> WPinHigh (eval_pin_e ctx loc target)
      | WaitLow -> WPinLow (eval_pin_e ctx loc target)
      | WaitFlag (lvl, clr) ->
        let k = eval_const_e ctx loc target in
        if k < 0 || k > 7 then error ~loc "flag index %d out of range 0..7" k;
        if lvl
        then WFlagHigh (k, clr)
        else (
          if clr then error ~loc "'clear' is only valid when waiting for flag == 1";
          WFlagLow k)
    in
    let qual_r =
      match qual with
      | None -> None
      | Some (qp, v) -> Some (eval_pin_e ctx loc qp, v)
    in
    let tmo_r =
      match timeout with
      | TimeoutNone -> None
      | TimeoutReg r when Hashtbl.mem ctx.env.reg_alloc r ->
        Some (Hashtbl.find ctx.env.reg_alloc r)
      | TimeoutReg r ->
        (* Constant identifier *)
        let v = eval_const_e ctx loc (EIdent r) in
        if v < 0 || v > 65535 then error ~loc "wait timeout %d out of range 0..65535" v;
        let tr = stmt_scratch ctx sn in
        ignore (emit ctx ~loc ~side:s ~delay:0 ~comment:"wait timeout budget" (ILdi (tr, v)));
        Some tr
      | TimeoutExpr e ->
        let v = eval_const_e ctx loc e in
        if v < 0 || v > 65535 then error ~loc "wait timeout %d out of range 0..65535" v;
        let tr = stmt_scratch ctx sn in
        ignore (emit ctx ~loc ~side:s ~delay:0 ~comment:"wait timeout budget" (ILdi (tr, v)));
        Some tr
    in
    emit_op_for ctx ~loc ~side:s ~dur ~free_regs (IWait { spec; qual = qual_r; timeout = tmo_r });
    finish_non_drive_tail s
  | SCrcInit { poly; width; preset; side } ->
    let pv =
      match Sema.wide_value ctx.env.consts ctx.env.pins poly with
      | Some p when Z.sign p >= 0 && Z.lt p Wirelingo_asm.Isa.z_u32_limit ->
        Wirelingo_asm.Isa.u32_of_z p
      | _ -> error ~loc "crc_init polynomial must be a 32-bit unsigned constant"
    in
    let wv = eval_const_e ctx loc width in
    if wv < 1 || wv > 32 then error ~loc "crc_init width %d out of range 1..32" wv;
    (match ctx.crc_meta with
     | Some (prev_p, prev_w, _) when prev_p <> pv || prev_w <> wv ->
       error
         ~loc
         "conflicting crc_init configuration: poly=0x%x width=%d conflicts with earlier poly=0x%x width=%d (hardware has a single host-configured CRCCTRL/POLY_HI per core)"
         pv
         wv
         prev_p
         prev_w
     | _ -> ctx.crc_meta <- Some (pv, wv, preset));
    let s = resolve_side ctx loc side in
    let mop = if preset = 1 then MInv else MNone in
    ignore
      (emit
         ctx
         ~loc
         ~side:s
         ~delay:0
         ~comment:(Printf.sprintf "crc_init poly=0x%x width=%d" pv wv)
         (IMov ("crc", mop, "null")));
    finish_non_drive_tail s
  | SCrcFeed { src; side } ->
    let s = resolve_side ctx loc side in
    let sl = String.lowercase_ascii src in
    let outgoing = sl = "out" || sl = "osr" in
    if outgoing then ctx.out_tap <- true else ctx.in_tap <- true;
    if outgoing
    then ignore (emit ctx ~loc ~side:s ~delay:0 ~comment:"crc_feed via OUT_TAP" (IOut ("null", 1)))
    else if sl = "in" || sl = "pins"
    then ignore (emit ctx ~loc ~side:s ~delay:0 ~comment:"crc_feed via IN_TAP" (IIn ("pins", 1)))
    else (
      let op = loc_operand ctx loc src in
      ignore (emit ctx ~loc ~side:s ~delay:0 ~comment:"crc_feed via IN_TAP" (IIn (op, 1))));
    finish_non_drive_tail s
  | SSetPindir { target; mode; side; dur } ->
    let s = resolve_side ctx loc side in
    (match mode with
     | DirMask ->
       let v = eval_const_e ctx loc target in
       if v < 0 || v > 31 then error ~loc "set_pindir mask %d out of range 0..31" v;
       emit_op_for ctx ~loc ~side:s ~dur ~free_regs (ISet (true, v))
     | DirOut ->
       let p = eval_pin_e ctx loc target in
       emit_op_for ctx ~loc ~side:s ~dur ~free_regs ~comment:"enable output" (IPin (p, PinLo))
     | DirIn ->
       let p = eval_pin_e ctx loc target in
       emit_op_for ctx ~loc ~side:s ~dur ~free_regs ~comment:"tri-state input" (IPin (p, PinHiz)));
    finish_non_drive_tail s
  | SFlag { op; idx; side; dur } ->
    let k = eval_const_e ctx loc idx in
    if k < 0 || k > 7 then error ~loc "flag index %d out of range 0..7" k;
    let s = resolve_side ctx loc side in
    emit_op_for ctx ~loc ~side:s ~dur ~free_regs (IFlag (op, k));
    finish_non_drive_tail s
  | SHalt side ->
    let s = resolve_side ctx loc side in
    ignore (emit ctx ~loc ~side:s ~delay:0 IHalt)
  | SLoop body ->
    if top_level && ctx.wrap_bottom = None && tail = TailNone
    then (
      (* Top-level loop uses hardware .wrap_target / .wrap for 0-cycle wrap! *)
      let wrap_lbl = fresh_label ctx "loop" in
      let wb = cur_pc ctx in
      ctx.wrap_bottom <- Some wb;
      queue_label ctx wrap_lbl;
      lower_stmts ctx ~tail:(TailWrap wrap_lbl) body;
      let wt = cur_pc ctx - 1 in
      if wt < wb then error ~loc "empty loop body";
      (* A branch to the end of this loop must re-enter its first
         instruction, including exits from a while, empty arm or dynamic
         repeat. An anchor after .wrap can fall into unused program RAM. *)
      let first = List.nth ctx.rev_instrs (wt - wb) in
      first.labels <- first.labels @ List.rev ctx.pending_labels;
      ctx.pending_labels <- [];
      ctx.wrap_top <- Some wt)
    else (
      let lbl = fresh_label ctx "loop" in
      queue_label ctx lbl;
      lower_stmts ctx ~tail:(TailJump lbl) body)
  | SRepeat { count; side; body } ->
    let loop_side =
      match side with
      | Some _ -> resolve_side ctx loc side
      | None -> None
    in
    (* An explicit repeat side value may share a tick only with the same
       drive. Optional side-set still writes the pin when specified. *)
    let compatible value = loop_side = None || value = loop_side in
    (match Sema.eval_const_opt ~loc ~consts:ctx.env.consts ~pins:ctx.env.pins count with
     | Some n ->
       let r = stmt_scratch ctx sn in
       (* Optimization 1: fuse `ldi r, (n-1)` into an immediately preceding `nop` if side-compatible *)
       let fused =
         match ctx.rev_instrs with
         | prev :: _
           when prev.op = INop
                && ctx.pending_labels = []
                && ctx.pending_points = []
                && compatible prev.side ->
           prev.op <- ILdi (r, n - 1);
           prev.comment <-
             Some
               (match prev.comment with
                | None -> Printf.sprintf "fused repeat %d init" n
                | Some c -> c ^ Printf.sprintf " (fused repeat %d init)" n);
           true
         | _ -> false
       in
       if not fused
       then (
         let init_side =
           if ctx.env.side_count > 0 && not ctx.env.side_opt
           then (
             match side with
             | Some _ -> resolve_side ctx loc side
             | None ->
               error
                 ~loc
                 "repeat with mandatory side_set needs 'side <v>' on the repeat header (e.g. repeat %d side 0)"
                 n)
           else resolve_side ctx loc side
         in
         ignore
           (emit
              ctx
              ~loc
              ~side:init_side
              ~delay:0
              ~comment:(Printf.sprintf "repeat %d init" n)
              (ILdi (r, n - 1))));
       let body_lbl = fresh_label ctx "repeat" in
       queue_label ctx body_lbl;
       (* Optimization 2B: check if body ends in `if/else` whose both branches end in >=2-cycle pure drives
          with matching side-set, so we can absorb the `jmp r--, body_lbl` tick into BOTH arms and emit
          `else` out-of-line after `.wrap`! *)
       let try_branch_absorb =
         match split_last body with
         | Some
             ( init_stmts
             , ({ sloc = if_loc
               ; stmt =
                   SIf
                     { cond
                     ; side = if_side
                     ; dur = if_dur
                     ; then_body
                     ; else_body = Some else_body
                     }
               } as if_stmt) ) ->
           (match last_pure_drive ctx then_body, last_pure_drive ctx else_body with
            | Some (ts, tc), Some (es, ec)
              when tc >= 2
                   && ec >= 2
                   && (ctx.env.side_opt || ts = es)
                   && compatible ts && compatible es
                   && compile_cond_true ctx if_loc cond = None ->
              let jmp_side =
                if ctx.env.side_opt
                then None
                else ts
              in
              let next_lbl = fresh_label ctx "next" in
              let else_lbl = fresh_label ctx "else" in
              List.iter (lower_stmt ctx ~top_level:false ~donate:0 ~tail:TailNone) init_stmts;
              (* Emit the if condition *)
              let iside = resolve_side ctx if_loc if_side in
              let test = compile_cond_false ctx if_loc ~side:iside cond in
              (* The repeat counter and values live inside its body can be
                 dead outside the repeat. Allocate at the actual branch. *)
              let free_regs = stmt_free_regs ctx if_stmt in
              emit_condition ctx ~loc:if_loc ~side:iside ~dur:if_dur ~free_regs test else_lbl;
              (* Emit `then_body` inline, donating 1 cycle to `next_lbl: jmp r--, body_lbl` *)
              lower_stmts ctx ~donate_last:1 ~tail:TailNone then_body;
              queue_label ctx next_lbl;
              ignore
                (emit
                   ctx
                   ~loc
                   ~side:jmp_side
                   ~delay:0
                   ~comment:"repeat backedge"
                   (IJmp (JDec r, body_lbl)));
              (* Capture `else_body` into an out-of-line cold block (emitted after .wrap) *)
              cold_block ctx else_lbl (fun () ->
                lower_stmts ctx ~donate_last:1 ~tail:(TailJump next_lbl) else_body);
              true
            | _ -> false)
         | _ -> false
       in
       if not try_branch_absorb
       then (
         let before_body_pc = cur_pc ctx in
         lower_stmts ctx ~tail:TailNone body;
         let after_body_pc = cur_pc ctx in
         if after_body_pc <= before_body_pc then error ~loc "empty repeat body";
         (* Optimization 2A: absorb delay from the last instruction in body into `jmp r--, body_lbl`,
            only when the last instruction is not itself a jump (preserving inner loop delays). *)
         match ctx.rev_instrs with
         | last :: _
           when last.delay >= 1
                && (match last.op with IJmp _ -> false | _ -> true)
                && ctx.pending_labels = []
                && ctx.pending_points = []
                && compatible last.side ->
           let d = last.delay in
           last.delay <- 0;
           let jmp_side =
             if ctx.env.side_opt
             then loop_side
             else last.side
           in
           ignore
             (emit
                ctx
                ~loc
                ~side:jmp_side
                ~delay:(d - 1)
                ~comment:(Printf.sprintf "repeat backedge (absorbed %d-tick tail)" d)
                (IJmp (JDec r, body_lbl)))
         | _ ->
           let jmp_side =
             if ctx.env.side_count > 0 && not ctx.env.side_opt
             then (
               match side with
               | Some _ -> resolve_side ctx loc side
               | None ->
                 (match ctx.rev_instrs with
                  | last :: _ -> last.side
                  | [] -> resolve_side ctx loc side))
             else resolve_side ctx loc side
           in
           ignore (emit ctx ~loc ~side:jmp_side ~delay:0 ~comment:"repeat backedge" (IJmp (JDec r, body_lbl))));
       finish_non_drive_tail
         (if ctx.env.side_count > 0 && not ctx.env.side_opt
          then (match ctx.rev_instrs with last :: _ -> last.side | [] -> None)
          else None)
     | None ->
       (* A zero count skips setup and the body. Snapshot a visible
          operand before decrementing, leaving user writes untouched. *)
       let source =
         match count with
         | EIdent s -> reg_hw ctx loc s
         | _ -> error ~loc "repeat count must be a compile-time constant or a register name"
       in
       let s = resolve_side ctx loc side in
       let end_lbl = fresh_label ctx "rep_end" in
       let body_lbl = fresh_label ctx "rep_dyn" in
       ignore (emit ctx ~loc ~side:s ~delay:0 (IJmp (JZero source, end_lbl)));
       let r =
         match Hashtbl.find_opt ctx.env.stmt_scratch (Hashtbl.find ctx.env.stmt_ids sn) with
         | None -> source
         | Some tmp ->
           let reg i = Printf.sprintf "r%d" i in
           ignore (emit ctx ~loc ~side:s ~comment:"snapshot repeat count"
                     (IMov (reg tmp, MNone, reg source)));
           tmp
       in
       ignore (emit ctx ~loc ~side:s ~delay:0 (IAlu (ASub, r, RImm 1)));
       queue_label ctx body_lbl;
       lower_stmts ctx ~tail:TailNone body;
       ignore (emit ctx ~loc ~side:s ~delay:0 (IJmp (JDec r, body_lbl)));
       queue_label ctx end_lbl;
       finish_non_drive_tail s)
  | SIf { cond; side; dur; then_body; else_body } ->
    let s = resolve_side ctx loc side in
    (match compile_cond_true ctx loc cond with
     | Some jtrue ->
       (* Condition only exists in positive form (e.g. !osre, txne, rxf): jump to then_lbl *)
       let then_lbl = fresh_label ctx "then" in
       let end_lbl =
         match tail with
         | TailWrap w -> w
         | TailJump j -> j
         | TailNone -> fresh_label ctx "endif"
       in
       emit_op_for ctx ~loc ~side:s ~dur ~free_regs (IJmp (jtrue, then_lbl));
       (match else_body with
        | None -> ignore (emit ctx ~loc ~side:s ~delay:0 (IJmp (JAlways, end_lbl)))
        | Some eb ->
          let else_tail =
            match tail with
            | TailWrap w -> TailJump w
            | TailJump j -> TailJump j
            | TailNone -> TailJump end_lbl
          in
          lower_stmts ctx ~tail:else_tail eb);
       queue_label ctx then_lbl;
       lower_stmts ctx ~tail then_body;
       if tail = TailNone then queue_label ctx end_lbl
     | None ->
       let test = compile_cond_false ctx loc ~side:s cond in
       (match else_body with
        | None ->
          let end_lbl =
            match tail with
            | TailWrap w -> w
            | TailJump j -> j
            | TailNone -> fresh_label ctx "endif"
          in
          emit_condition ctx ~loc ~side:s ~dur ~free_regs test end_lbl;
          lower_stmts ctx ~tail then_body;
          if tail = TailNone then queue_label ctx end_lbl
        | Some eb ->
          let else_lbl = fresh_label ctx "else" in
          let end_lbl = fresh_label ctx "endif" in
          emit_condition ctx ~loc ~side:s ~dur ~free_regs test else_lbl;
          let then_tail =
            match tail with
            | TailWrap w -> TailJump w
            | TailJump j -> TailJump j
            | TailNone -> TailJump end_lbl
          in
          lower_stmts ctx ~tail:then_tail then_body;
          queue_label ctx else_lbl;
          lower_stmts ctx ~tail eb;
          if tail = TailNone then queue_label ctx end_lbl))
  | SWhile { cond; side; body } ->
    let s = resolve_side ctx loc side in
    let top_lbl = fresh_label ctx "while" in
    let end_lbl = fresh_label ctx "endwhile" in
    queue_label ctx top_lbl;
    (match compile_cond_true ctx loc cond with
     | Some jtrue ->
       let body_lbl = fresh_label ctx "wbody" in
       ignore (emit ctx ~loc ~side:s ~delay:0 (IJmp (jtrue, body_lbl)));
       ignore (emit ctx ~loc ~side:s ~delay:0 (IJmp (JAlways, end_lbl)));
       queue_label ctx body_lbl;
       lower_stmts ctx ~tail:(TailJump top_lbl) body;
       queue_label ctx end_lbl
     | None ->
       let pre_cmp, jfalse = compile_cond_false ctx loc ~side:s cond in
       (match pre_cmp with
        | Some c_op -> ignore (emit ctx ~loc ~side:s ~delay:0 c_op)
        | None -> ());
       ignore (emit ctx ~loc ~side:s ~delay:0 (IJmp (jfalse, end_lbl)));
       lower_stmts ctx ~tail:(TailJump top_lbl) body;
       queue_label ctx end_lbl);
    finish_non_drive_tail s
;;

let lower (env : Sema.env) (prog : Ast.program) : Ir.program =
  let ctx =
    { env
    ; rev_instrs = []
    ; cold_blocks = []
    ; pending_labels = []
    ; pending_points = []
    ; next_lbl = 0
    ; wrap_bottom = None
    ; wrap_top = None
    ; crc_meta = None
    ; in_tap = false
    ; out_tap = false
    }
  in
  lower_stmts ctx ~top_level:true ~tail:TailNone prog.body;
  if ctx.pending_points <> []
  then
    error
      "trailing @point '%s' has no following instruction"
      (List.hd (List.rev ctx.pending_points));
  if ctx.pending_labels <> []
  then (
    (* A trailing label (e.g. endif/endwhile at end of program) needs a target instruction:
       if we have a wrap_bottom, attach to a nop? Better: emit a halt or nop *)
    let s = if env.side_count > 0 && not env.side_opt then Some 0 else None in
    ignore (emit ctx ~side:s ~delay:0 ~comment:"end anchor" INop));
  let main_instrs = List.rev ctx.rev_instrs in
  let all_instrs = main_instrs @ List.concat ctx.cold_blocks in
  let n = List.length all_instrs in
  if n = 0 then error ~loc:prog.proto_loc "program emits 0 instructions";
  let wrap_bottom = Option.value ctx.wrap_bottom ~default:0 in
  let wrap_top = Option.value ctx.wrap_top ~default:(List.length main_instrs - 1) in
  (* Give unique point names clean human-readable labels when not already present *)
  let instrs = Array.of_list all_instrs in
  let pt_counts = Hashtbl.create 16 in
  Array.iter
    (fun ins ->
       List.iter
         (fun pt ->
            let c = Option.value (Hashtbl.find_opt pt_counts pt) ~default:0 in
            Hashtbl.replace pt_counts pt (c + 1))
         ins.points)
    instrs;
  let used_labels = Hashtbl.create 32 in
  Array.iter (fun ins -> List.iter (fun l -> Hashtbl.replace used_labels l ()) ins.labels) instrs;
  (* Only rename compiler-generated labels? Actually keeping clean L_* labels AND attaching unique
     @point names as comments (or non-conflicting labels) keeps jumps rock-solid! *)
  { name = env.proto_name
  ; clk_hz = env.clk_hz
  ; clk_hz_rat = env.clk_hz_rat
  ; clkdiv = env.clkdiv
  ; div_int = env.div_int
  ; div_frac = env.div_frac
  ; tick_ns = env.tick_ns
  ; side_count = env.side_count
  ; side_opt = env.side_opt
  ; side_pindirs = env.side_pindirs
  ; max_delay = env.max_delay
  ; out_pins = env.out_pins
  ; set_pins = env.set_pins
  ; side_pins = env.side_pins
  ; in_pins = env.in_pins
  ; shift_out = env.shift_out
  ; shift_in = env.shift_in
  ; fifo_join_tx = env.fifo_join_tx
  ; origin = env.origin
  ; core = env.core
  ; crc_meta = ctx.crc_meta
  ; crc_taps = ctx.in_tap, ctx.out_tap
  ; wrap_bottom
  ; wrap_top
  ; reg_map = env.reg_order
  ; instrs
  }
;;
