(* Semantic analysis, timing-typed duration resolution, and liveness-based
   4-register allocator (r0..r3) for the Wirelingo Protocol DSL. *)

open Ast
open Wirelingo_asm

type env =
  { proto_name : string
  ; clk_hz : float
  ; clk_hz_rat : Rat.t
  ; clkdiv : float
  ; div_int : int
  ; div_frac : int
  ; tick_ns : float
  ; bit_ticks : int option
  ; side_count : int
  ; side_opt : bool
  ; side_pindirs : bool
  ; max_delay : int
  ; out_pins : (int * int) option
  ; set_pins : (int * int) option
  ; side_pins : int option
  ; in_pins : int option
  ; shift_out : (shift_dir * bool * int) option
  ; shift_in : (shift_dir * bool * int) option
  ; fifo_join_tx : bool
  ; origin : int option
  ; core : int
  ; consts : (string, int) Hashtbl.t
  ; pins : (string, int) Hashtbl.t
  ; reg_alloc : (string, int) Hashtbl.t
  ; reg_order : (string * int) list
  ; stmt_scratch : (int, int) Hashtbl.t (* stmt_id -> allocated scratch/loop hw reg *)
  ; stmt_free_regs : (int, int list) Hashtbl.t (* stmt_id -> free hw regs at stmt *)
  ; stmt_ids : (stmt_node, int) Hashtbl.t
  }

let special_locs =
  [ "pins"; "pindirs"; "isr"; "osr"; "null"; "status"; "flags"; "pc"; "crc"; "line"; "lr"; "ticks" ]
;;

let is_special_loc s = List.mem (String.lowercase_ascii s) special_locs

let builtin_pin_aliases () =
  let t = Hashtbl.create 64 in
  for i = 0 to 31 do
    Hashtbl.replace t (Printf.sprintf "p%d" i) i
  done;
  for i = 0 to 7 do
    Hashtbl.replace t (Printf.sprintf "uio%d" i) i;
    Hashtbl.replace t (Printf.sprintf "v%d" i) (24 + i)
  done;
  for i = 0 to 6 do
    Hashtbl.replace t (Printf.sprintf "uo%d" i) (8 + i)
  done;
  for i = 0 to 4 do
    Hashtbl.replace t (Printf.sprintf "ui%d" i) (16 + i)
  done;
  t
;;

let rec eval_const_opt ~consts ~pins = function
  | EInt n -> Some n
  | EIdent s ->
    (match Hashtbl.find_opt consts s with
     | Some v -> Some v
     | None -> Hashtbl.find_opt pins s)
  | EUnop (op, e) ->
    (match eval_const_opt ~consts ~pins e with
     | None -> None
     | Some v ->
       (match op with
        | Neg -> Some (-v)
        | BitNot -> Some (lnot v)
        | BitRev -> None))
  | EBinop (op, a, b) ->
    (match eval_const_opt ~consts ~pins a, eval_const_opt ~consts ~pins b with
     | Some x, Some y ->
       (match op with
        | Add -> Some (x + y)
        | Sub -> Some (x - y)
        | Mul -> Some (x * y)
        | Div -> if y = 0 then None else Some (x / y)
        | Mod -> if y = 0 then None else Some (x mod y)
        | And -> Some (x land y)
        | Or -> Some (x lor y)
        | Xor -> Some (x lxor y)
        | Shl -> Some (x lsl y)
        | Shr -> Some (x lsr y))
     | _ -> None)
;;

let eval_const ~loc ~consts ~pins e =
  match eval_const_opt ~consts ~pins e with
  | Some v -> v
  | None -> error ~loc "expression must be a compile-time constant"
;;

let eval_pin ~loc ~consts ~pins e =
  let v = eval_const ~loc ~consts ~pins e in
  if v < 0 || v > 31 then error ~loc "pin index %d out of range 0..31" v;
  v
;;

let tick_to_clk_min_i64 div_int div_frac n =
  let open Int64 in
  let n = of_int n in
  let di = of_int div_int in
  let df = of_int div_frac in
  add (mul n di) (div (mul n df) 256L)
;;

let tick_to_clk_max_i64 div_int div_frac n =
  let open Int64 in
  let n = of_int n in
  let di = of_int div_int in
  let df = of_int div_frac in
  add (mul n di) (div (add (mul n df) 255L) 256L)
;;

let resolve_duration ~loc ~consts ~pins ~clk_hz_rat ~div_int ~div_frac ~allow_zero = function
  | Cycles e ->
    let n = eval_const ~loc ~consts ~pins e in
    if allow_zero
    then (if n < 0 then error ~loc "timing duration must be >= 0 cycles, got %d" n)
    else if n < 1
    then error ~loc "timing duration must be >= 1 cycle, got %d" n;
    n
  | Phys (ns_rat, lbl) ->
    if (not allow_zero) && Rat.is_zero ns_rat
    then error ~loc "timing duration must be positive, got %s" lbl;
    let ns_per_sec = Rat.of_nat (Rat.Nat.pow10 9) in
    let clk_ns_rat = Rat.div ns_per_sec clk_hz_rat in
    let eff_div_rat =
      Rat.make (Rat.Nat.of_int ((div_int * 256) + div_frac)) (Rat.Nat.of_int 256)
    in
    let tick_ns_rat = Rat.mul clk_ns_rat eff_div_rat in
    let ticks_rat = Rat.div ns_rat tick_ns_rat in
    let n =
      match Rat.to_exact_int_opt ticks_rat with
      | Some n -> n
      | None ->
        error
          ~loc
          "timing type error: duration %s is not an exact integer multiple of tick period %s ns (%.4f ticks)"
          lbl
          (Rat.format tick_ns_rat)
          (Rat.to_float ticks_rat)
    in
    if (not allow_zero) && n < 1
    then error ~loc "timing duration %s resolves to %d ticks (< 1)" lbl n;
    let cmin = tick_to_clk_min_i64 div_int div_frac n in
    let cmax = tick_to_clk_max_i64 div_int div_frac n in
    if cmin <> cmax
    then (
      let min_ns = Rat.mul (Rat.of_int64 cmin) clk_ns_rat in
      let max_ns = Rat.mul (Rat.of_int64 cmax) clk_ns_rat in
      error
        ~loc
        "timing type error: duration %s is not phase-exact under fractional clkdiv %d+%d/256 (%d %s spans [%Ld, %Ld] clk = [%s, %s] ns across 256 initial phases; use cycles or a phase-exact multiple)"
        lbl
        div_int
        div_frac
        n
        (if n = 1 then "tick" else "ticks")
        cmin
        cmax
        (Rat.format min_ns)
        (Rat.format max_ns));
    let exact_ns = Rat.mul (Rat.of_int64 cmin) clk_ns_rat in
    if not (Rat.equal exact_ns ns_rat)
    then
      error
        ~loc
        "timing type error: duration %s does not equal exact hardware clock duration %s ns (%Ld clk)"
        lbl
        (Rat.format exact_ns)
        cmin;
    n
;;

(* --- Liveness analysis & exact 4-register graph coloring --- *)

module SSet = Set.Make (String)

let rec collect_expr_regs ~reg_names = function
  | EInt _ -> SSet.empty
  | EIdent s -> if SSet.mem s reg_names then SSet.singleton s else SSet.empty
  | EUnop (_, e) -> collect_expr_regs ~reg_names e
  | EBinop (_, a, b) ->
    SSet.union (collect_expr_regs ~reg_names a) (collect_expr_regs ~reg_names b)
;;

let collect_cond_regs ~reg_names = function
  | CRegZero r | CRegNonZero r -> if SSet.mem r reg_names then SSet.singleton r else SSet.empty
  | CCmp (_, r, e) ->
    let s1 = if SSet.mem r reg_names then SSet.singleton r else SSet.empty in
    SSet.union s1 (collect_expr_regs ~reg_names e)
  | CPin _ | CFlag _ | CTimeout _ | COsrNotEmpty | CTxNotEmpty | CRxFull -> SSet.empty
;;

let analyze_and_allocate ~consts ~pins ~tick_ns ~max_delay (body : stmt_node list) =
  (* Step 1: assign unique stmt IDs and collect declared user registers + pinned regs *)
  let stmt_ids : (stmt_node, int) Hashtbl.t = Hashtbl.create 64 in
  let next_id = ref 0 in
  let user_regs : (string, loc * int option) Hashtbl.t = Hashtbl.create 16 in
  let user_order = ref [] in
  let has_pull_noblock = ref false in
  let pinned_r0_name = ref None in
  (* Virtual registers: user reg names + synthetic "$loop_<id>" / "$tmo_<id>" *)
  let synth_regs : (int, string) Hashtbl.t = Hashtbl.create 16 in
  let rec walk_decls stmts =
    List.iter
      (fun sn ->
         let id = !next_id in
         incr next_id;
         Hashtbl.replace stmt_ids sn id;
         match sn.stmt with
         | SRegDecl { r_name; r_pin_hw; _ } ->
           if Hashtbl.mem user_regs r_name
           then error ~loc:sn.sloc "duplicate register declaration '%s'" r_name;
           if is_special_loc r_name
           then error ~loc:sn.sloc "register name '%s' conflicts with hardware location" r_name;
           if r_pin_hw = Some 0 then pinned_r0_name := Some r_name;
           Hashtbl.replace user_regs r_name (sn.sloc, r_pin_hw);
           user_order := r_name :: !user_order
         | SPull { block = false; _ } -> has_pull_noblock := true
         | SLoop b -> walk_decls b
         | SRepeat { count; body = b; _ } ->
           (* Constant repeat needs a synthetic loop counter register *)
           (match eval_const_opt ~consts ~pins count with
            | Some n ->
              if n < 1 then error ~loc:sn.sloc "repeat count must be >= 1, got %d" n;
              if n > 65536
              then error ~loc:sn.sloc "repeat count %d exceeds 16-bit counter limit (65536)" n;
              Hashtbl.replace synth_regs id (Printf.sprintf "$repeat_%d" id)
            | None -> ());
           walk_decls b
         | SIf { then_body; else_body; _ } ->
           walk_decls then_body;
           Option.iter walk_decls else_body
         | SWhile { body = b; _ } -> walk_decls b
         | SWait { timeout = TimeoutExpr _; _ } ->
           Hashtbl.replace synth_regs id (Printf.sprintf "$timeout_%d" id)
         | SWait { timeout = TimeoutReg r; _ } ->
           (* If r is a constant rather than a reg, it needs a synthetic timeout reg *)
           if not (Hashtbl.mem user_regs r)
           then (
             match Hashtbl.find_opt consts r with
             | Some _ -> Hashtbl.replace synth_regs id (Printf.sprintf "$timeout_%d" id)
             | None -> ())
         | _ -> ())
      stmts
  in
  walk_decls body;
  let user_reg_names =
    Hashtbl.fold (fun k _ acc -> SSet.add k acc) user_regs SSet.empty
  in
  let all_vregs = ref user_reg_names in
  Hashtbl.iter (fun _ v -> all_vregs := SSet.add v !all_vregs) synth_regs;
  (* Step 2: Check all register references are declared, and compute backward liveness + interference *)
  let check_reg_ref loc name =
    if (not (SSet.mem name user_reg_names))
       && (not (is_special_loc name))
       && (not (Hashtbl.mem consts name))
       && (not (Hashtbl.mem pins name))
    then error ~loc "undeclared register or symbol '%s'" name
  in
  let rec check_expr loc = function
    | EInt _ -> ()
    | EIdent s -> check_reg_ref loc s
    | EUnop (_, e) -> check_expr loc e
    | EBinop (_, a, b) ->
      check_expr loc a;
      check_expr loc b
  in
  let rec check_stmts stmts =
    List.iter
      (fun sn ->
         let loc = sn.sloc in
         match sn.stmt with
         | SRegDecl { r_init; _ } -> Option.iter (check_expr loc) r_init
         | SAssign { a_dst; a_expr; _ } ->
           if (not (SSet.mem a_dst user_reg_names)) && not (is_special_loc a_dst)
           then error ~loc "assignment to undeclared register '%s'" a_dst;
           check_expr loc a_expr
         | SAluAssign { aa_dst; aa_rhs; _ } ->
           if not (SSet.mem aa_dst user_reg_names)
           then error ~loc "ALU assignment target '%s' must be a declared register" aa_dst;
           check_expr loc aa_rhs
         | SShiftOut { dst = Some d; _ } ->
           if (not (SSet.mem d user_reg_names)) && not (is_special_loc d)
           then error ~loc "shift_out destination '%s' is not a declared register or hardware location" d
         | SShiftIn { src = Some s; _ } ->
           if (not (SSet.mem s user_reg_names)) && not (is_special_loc s)
           then error ~loc "shift_in source '%s' is not a declared register or hardware location" s
         | SWait { timeout = TimeoutReg r; _ } ->
           if (not (SSet.mem r user_reg_names)) && not (Hashtbl.mem consts r)
           then error ~loc "wait timeout '%s' is neither a declared register nor a constant" r
         | SLoop b -> check_stmts b
         | SRepeat { count; body = b; _ } ->
           (match count with
            | EIdent s -> check_reg_ref loc s
            | _ -> check_expr loc count);
           check_stmts b
         | SIf { cond; then_body; else_body; _ } ->
           (match cond with
            | CRegZero r | CRegNonZero r ->
              if not (SSet.mem r user_reg_names)
              then error ~loc "condition references undeclared register '%s'" r
            | CCmp (_, r, e) ->
              if not (SSet.mem r user_reg_names)
              then error ~loc "comparison references undeclared register '%s'" r;
              check_expr loc e
            | _ -> ());
           check_stmts then_body;
           Option.iter check_stmts else_body
         | SWhile { cond; body = b; _ } ->
           (match cond with
            | CRegZero r | CRegNonZero r ->
              if not (SSet.mem r user_reg_names)
              then error ~loc "condition references undeclared register '%s'" r
            | CCmp (_, r, e) ->
              if not (SSet.mem r user_reg_names)
              then error ~loc "comparison references undeclared register '%s'" r;
              check_expr loc e
            | _ -> ());
           check_stmts b
         | _ -> ())
      stmts
  in
  check_stmts body;
  (* Interference graph: adj : (string, SSet.t) Hashtbl.t *)
  let adj : (string, SSet.t) Hashtbl.t = Hashtbl.create 16 in
  SSet.iter (fun v -> Hashtbl.replace adj v SSet.empty) !all_vregs;
  let add_edge u v =
    if u <> v
    then (
      let su = Option.value (Hashtbl.find_opt adj u) ~default:SSet.empty in
      let sv = Option.value (Hashtbl.find_opt adj v) ~default:SSet.empty in
      Hashtbl.replace adj u (SSet.add v su);
      Hashtbl.replace adj v (SSet.add u sv))
  in
  let add_clique s =
    let l = SSet.elements s in
    List.iter (fun u -> List.iter (fun v -> add_edge u v) l) l
  in
  let live_at_stmt : (int, SSet.t) Hashtbl.t = Hashtbl.create 64 in
  (* Backward liveness transfer over a statement list, returning live_in given live_out *)
  let rec live_stmts stmts live_out =
    List.fold_right (fun sn lout -> live_stmt sn lout) stmts live_out
  and live_stmt sn live_out =
    let id = Hashtbl.find stmt_ids sn in
    let prev_live = Option.value (Hashtbl.find_opt live_at_stmt id) ~default:SSet.empty in
    let reg_names = user_reg_names in
    let lin =
      match sn.stmt with
      | SPoint _ | SDriveSide _ | SDrivePin _ | SEmit _ | SDelay _ | SSetPindir _ | SFlag _
      | SHalt _ | SCrcInit _ | SPush _ ->
        add_clique live_out;
        live_out
      | SPull { block = false; _ } ->
        (* pull noblock reads r0 (if pinned r0 reg exists) *)
        let u =
          match !pinned_r0_name with
          | Some r0n -> SSet.singleton r0n
          | None -> SSet.empty
        in
        let lin = SSet.union live_out u in
        add_clique lin;
        lin
      | SPull { block = true; _ } ->
        add_clique live_out;
        live_out
      | SCrcFeed { src; _ } ->
        let u = if SSet.mem src reg_names then SSet.singleton src else SSet.empty in
        let lin = SSet.union live_out u in
        add_clique lin;
        lin
      | SRegDecl { r_name; r_init; _ } ->
        let uses =
          match r_init with
          | None -> SSet.empty
          | Some e -> collect_expr_regs ~reg_names e
        in
        let after = SSet.add r_name live_out in
        add_clique after;
        let lin = SSet.union (SSet.remove r_name live_out) uses in
        add_clique lin;
        lin
      | SAssign { a_dst; a_expr; _ } ->
        let uses = collect_expr_regs ~reg_names a_expr in
        let defs = if SSet.mem a_dst reg_names then SSet.singleton a_dst else SSet.empty in
        add_clique (SSet.union defs live_out);
        let lin = SSet.union (SSet.diff live_out defs) uses in
        add_clique lin;
        lin
      | SAluAssign { aa_dst; aa_rhs; _ } ->
        let uses = SSet.add aa_dst (collect_expr_regs ~reg_names aa_rhs) in
        add_clique (SSet.add aa_dst live_out);
        let lin = SSet.union live_out uses in
        add_clique lin;
        lin
      | SShiftOut { dst; _ } ->
        let defs =
          match dst with
          | Some d when SSet.mem d reg_names -> SSet.singleton d
          | _ -> SSet.empty
        in
        add_clique (SSet.union defs live_out);
        SSet.diff live_out defs
      | SShiftIn { src; _ } ->
        let uses =
          match src with
          | Some s when SSet.mem s reg_names -> SSet.singleton s
          | _ -> SSet.empty
        in
        let lin = SSet.union live_out uses in
        add_clique lin;
        lin
      | SWait { timeout; _ } ->
        let extra =
          match Hashtbl.find_opt synth_regs id with
          | Some sv -> SSet.singleton sv
          | None ->
            (match timeout with
             | TimeoutReg r when SSet.mem r reg_names -> SSet.singleton r
             | _ -> SSet.empty)
        in
        let both = SSet.union live_out extra in
        add_clique both;
        (match Hashtbl.find_opt synth_regs id with
         | Some sv -> SSet.remove sv both
         | None -> both)
      | SLoop b ->
        (* Fixpoint for infinite loop *)
        let rec fix l =
          let l' = live_stmts b l in
          if SSet.equal l l' then l else fix (SSet.union l l')
        in
        let lin = fix live_out in
        add_clique lin;
        lin
      | SRepeat { count; body = b; _ } ->
        let loop_vreg = Hashtbl.find_opt synth_regs id in
        let reg_count =
          match count with
          | EIdent s when SSet.mem s reg_names -> Some s
          | _ -> None
        in
        let active =
          match loop_vreg, reg_count with
          | Some v, _ -> SSet.singleton v
          | None, Some r -> SSet.singleton r
          | None, None -> SSet.empty
        in
        let rec fix l =
          let l_body_out = SSet.union l active in
          let l_body_in = live_stmts b l_body_out in
          let l' = SSet.union live_out l_body_in in
          if SSet.equal l l' then l else fix (SSet.union l l')
        in
        let l_fixed = fix live_out in
        add_clique (SSet.union l_fixed active);
        (* Synthetic loop reg is killed before the repeat (defined by ldi at repeat entry) *)
        (match loop_vreg with
         | Some v -> SSet.remove v l_fixed
         | None -> SSet.union l_fixed active)
      | SIf { cond; then_body; else_body; _ } ->
        let lt = live_stmts then_body live_out in
        let le =
          match else_body with
          | None -> live_out
          | Some eb -> live_stmts eb live_out
        in
        let cu = collect_cond_regs ~reg_names cond in
        let lin = SSet.union cu (SSet.union lt le) in
        add_clique lin;
        lin
      | SWhile { cond; body = b; _ } ->
        let cu = collect_cond_regs ~reg_names cond in
        let rec fix l =
          let lb = live_stmts b l in
          let l' = SSet.union cu (SSet.union live_out lb) in
          if SSet.equal l l' then l else fix (SSet.union l l')
        in
        let lin = fix (SSet.union cu live_out) in
        add_clique lin;
        lin
    in
    Hashtbl.replace live_at_stmt id (SSet.union prev_live (SSet.union lin live_out));
    lin
  in
  ignore (live_stmts body SSet.empty);
  (* Step 3: Exact 4-coloring with pinned constraints *)
  let pinned : (string, int) Hashtbl.t = Hashtbl.create 4 in
  Hashtbl.iter
    (fun name (loc, p) ->
       match p with
       | None -> ()
       | Some hw ->
         (* Check no two interfering pinned regs ask for the same hw reg *)
         Hashtbl.iter
           (fun other hw2 ->
              if hw = hw2 && SSet.mem other (Hashtbl.find adj name)
              then
                error
                  ~loc
                  "register pinning conflict: '%s' and '%s' are simultaneously live and both pinned to r%d"
                  name
                  other
                  hw)
           pinned;
         Hashtbl.replace pinned name hw)
    user_regs;
  (* Order unpinned vertices by descending degree (and user regs first for clean r0..r3 assignment) *)
  let unpinned =
    SSet.elements !all_vregs
    |> List.filter (fun v -> not (Hashtbl.mem pinned v))
    |> List.sort (fun a b ->
      let da = SSet.cardinal (Hashtbl.find adj a) in
      let db = SSet.cardinal (Hashtbl.find adj b) in
      let c = compare db da in
      if c <> 0 then c else compare a b)
  in
  let color : (string, int) Hashtbl.t = Hashtbl.copy pinned in
  let rec solve = function
    | [] -> true
    | v :: rest ->
      let nbrs = Hashtbl.find adj v in
      let try_color c =
        let conflict =
          SSet.exists
            (fun u ->
               match Hashtbl.find_opt color u with
               | Some cu -> cu = c
               | None -> false)
            nbrs
        in
        if conflict
        then false
        else (
          Hashtbl.replace color v c;
          if solve rest
          then true
          else (
            Hashtbl.remove color v;
            false))
      in
      (* Prefer lowest available r0..r3, except avoid r0 if pull noblock exists and another reg is free?
         Wait: if pull noblock exists and r0 is pinned, conflict graph already keeps r0 free! *)
      try_color 0 || try_color 1 || try_color 2 || try_color 3
  in
  if not (solve unpinned)
  then (
    let live_names =
      SSet.elements !all_vregs
      |> List.filter (fun s -> not (String.starts_with ~prefix:"$" s))
    in
    let synth_count =
      SSet.elements !all_vregs
      |> List.filter (fun s -> String.starts_with ~prefix:"$" s)
      |> List.length
    in
    error
      "register allocation failed: program requires more than 4 simultaneous registers (hardware has r0..r3; user regs: [%s], loop/timeout counters: %d)"
      (String.concat ", " live_names)
      synth_count);
  (* Build output maps *)
  let reg_alloc = Hashtbl.create 8 in
  let reg_order =
    List.rev !user_order
    |> List.map (fun name ->
      let hw = Hashtbl.find color name in
      Hashtbl.replace reg_alloc name hw;
      name, hw)
  in
  let stmt_scratch = Hashtbl.create 16 in
  Hashtbl.iter
    (fun id vname -> Hashtbl.replace stmt_scratch id (Hashtbl.find color vname))
    synth_regs;
  let stmt_free_regs = Hashtbl.create 64 in
  Hashtbl.iter
    (fun id live_set ->
       let used =
         SSet.fold
           (fun v acc ->
              match Hashtbl.find_opt color v with
              | Some hw -> hw :: acc
              | None -> acc)
           live_set
           []
       in
       let free = List.filter (fun r -> not (List.mem r used)) [ 0; 1; 2; 3 ] in
       Hashtbl.replace stmt_free_regs id free)
    live_at_stmt;
  ignore (tick_ns, max_delay, !has_pull_noblock);
  reg_alloc, reg_order, stmt_scratch, stmt_free_regs, stmt_ids
;;

let check_program ?(defines = []) ?(core_override = None) (prog : Ast.program) : env =
  let consts = Hashtbl.create 32 in
  let pins = builtin_pin_aliases () in
  let given = Hashtbl.create 16 in
  List.iter
    (fun (k, v) ->
       Hashtbl.replace consts k v;
       Hashtbl.replace given k ())
    defines;
  let clk_hz = ref 50_000_000.0 in
  let clk_hz_rat = ref (Rat.of_int 50_000_000) in
  let clkdiv = ref 1.0 in
  let bit_dur = ref None in
  let side_count = ref 0 in
  let side_opt = ref false in
  let side_pindirs = ref false in
  let out_pins = ref None in
  let set_pins = ref None in
  let side_pins = ref None in
  let in_pins = ref None in
  let shift_out = ref None in
  let shift_in = ref None in
  let fifo_join_tx = ref false in
  let origin = ref None in
  let core = ref 0 in
  (* Pass 1 over header & top-level: consts and pins first *)
  List.iter
    (fun (loc, item) ->
       match item with
       | HConst (k, e) ->
         let v = eval_const ~loc ~consts ~pins e in
         if not (Hashtbl.mem given k) then Hashtbl.replace consts k v
       | HPin (k, e) ->
         let v = eval_pin ~loc ~consts ~pins e in
         Hashtbl.replace pins k v
       | _ -> ())
    prog.header;
  List.iter
    (fun (loc, k, e) ->
       let v = eval_const ~loc ~consts ~pins e in
       if not (Hashtbl.mem given k) then Hashtbl.replace consts k v)
    prog.top_consts;
  List.iter
    (fun (loc, k, e) ->
       let v = eval_pin ~loc ~consts ~pins e in
       Hashtbl.replace pins k v)
    prog.top_pins;
  (* Pass 2 over header: config directives *)
  List.iter
    (fun (loc, item) ->
       match item with
       | HClk (v_rat, v, u) ->
         let mult, pow =
           match u with
           | Hz -> 1.0, 0
           | Khz -> 1e3, 3
           | Mhz -> 1e6, 6
         in
         if v <= 0.0 || Rat.is_zero v_rat then error ~loc "clock frequency must be positive";
         clk_hz := v *. mult;
         clk_hz_rat := Rat.scale_pow10 v_rat pow
       | HClkdiv d ->
         if d < 1.0 || d >= 65536.0
         then error ~loc "clkdiv %g out of range (1.0 .. 65535.996)" d;
         clkdiv := d
       | HBit d -> bit_dur := Some (loc, d)
       | HSideSet (n, opt, pindirs) ->
         if n < 0 || n > 4 then error ~loc "side_set count must be 0..4, got %d" n;
         side_count := n;
         side_opt := opt;
         side_pindirs := pindirs
       | HShiftOut (dir, auto, th) ->
         let n = Option.value th ~default:32 in
         if n < 1 || n > 32 then error ~loc "shift_out threshold must be 1..32, got %d" n;
         shift_out := Some (dir, auto, n)
       | HShiftIn (dir, auto, th) ->
         let n = Option.value th ~default:32 in
         if n < 1 || n > 32 then error ~loc "shift_in threshold must be 1..32, got %d" n;
         shift_in := Some (dir, auto, n)
       | HFifoJoinTx -> fifo_join_tx := true
       | HOrigin e ->
         let o = eval_const ~loc ~consts ~pins e in
         if o < 0 || o > 1023 then error ~loc "origin %d out of range 0..1023" o;
         origin := Some o
       | HOutPins (b, c) ->
         let base = eval_pin ~loc ~consts ~pins b in
         let cnt = eval_const ~loc ~consts ~pins c in
         if cnt < 0 || cnt > 32 then error ~loc "out_pins count %d out of range 0..32" cnt;
         out_pins := Some (base, cnt)
       | HSetPins (b, c) ->
         let base = eval_pin ~loc ~consts ~pins b in
         let cnt = eval_const ~loc ~consts ~pins c in
         if cnt < 0 || cnt > 5 then error ~loc "set_pins count %d out of range 0..5" cnt;
         set_pins := Some (base, cnt)
       | HSidePins b ->
         let base = eval_pin ~loc ~consts ~pins b in
         side_pins := Some base
       | HInPins b ->
         let base = eval_pin ~loc ~consts ~pins b in
         in_pins := Some base
       | HCore c ->
         if c < 0 || c > 3 then error ~loc "core index %d out of range 0..3" c;
         core := c
       | HPin _ | HConst _ -> ())
    prog.header;
  (match core_override with
   | Some c ->
     if c < 0 || c > 3 then error "core override %d out of range 0..3" c;
     core := c
   | None -> ());
  let div_int, div_frac =
    try Asm.clkdiv_fields !clkdiv with
    | Invalid_argument m -> error ~loc:prog.proto_loc "%s" m
  in
  let eff_div = float_of_int div_int +. (float_of_int div_frac /. 256.0) in
  let tick_ns = 1e9 /. !clk_hz *. eff_div in
  let dbits = 8 - !side_count - if !side_opt then 1 else 0 in
  let max_delay = (1 lsl dbits) - 1 in
  let bit_ticks =
    match !bit_dur with
    | None -> None
    | Some (loc, d) ->
      Some
        (resolve_duration
           ~loc
           ~consts
           ~pins
           ~clk_hz_rat:!clk_hz_rat
           ~div_int
           ~div_frac
           ~allow_zero:false
           d)
  in
  let reg_alloc, reg_order, stmt_scratch, stmt_free_regs, stmt_ids =
    analyze_and_allocate ~consts ~pins ~tick_ns ~max_delay prog.body
  in
  { proto_name = prog.proto_name
  ; clk_hz = !clk_hz
  ; clk_hz_rat = !clk_hz_rat
  ; clkdiv = !clkdiv
  ; div_int
  ; div_frac
  ; tick_ns
  ; bit_ticks
  ; side_count = !side_count
  ; side_opt = !side_opt
  ; side_pindirs = !side_pindirs
  ; max_delay
  ; out_pins = !out_pins
  ; set_pins = !set_pins
  ; side_pins = !side_pins
  ; in_pins = !in_pins
  ; shift_out = !shift_out
  ; shift_in = !shift_in
  ; fifo_join_tx = !fifo_join_tx
  ; origin = !origin
  ; core = !core
  ; consts
  ; pins
  ; reg_alloc
  ; reg_order
  ; stmt_scratch
  ; stmt_free_regs
  ; stmt_ids
  }
;;
