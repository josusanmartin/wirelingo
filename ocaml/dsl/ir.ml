(* Low-level typed Wirelingo assembly IR and .pasm pretty-printer. *)

type jmp_cond =
  | JAlways
  | JZero of int
  | JNonZero of int
  | JDec of int
  | JPin of int
  | JNotPin of int
  | JZ
  | JNotZ
  | JC
  | JNotC
  | JT
  | JNotT
  | JNotOsre
  | JTxne
  | JRxf
  | JFlag of int
  | JNotFlag of int

type wait_spec =
  | WPinHigh of int
  | WPinLow of int
  | WRise of int
  | WFall of int
  | WEdge of int
  | WFlagHigh of int * bool (* idx, clear *)
  | WFlagLow of int

type alu_op =
  | AAdd
  | ASub
  | AAnd
  | AOr
  | AXor
  | AShl
  | AShr
  | ACmp

type alu_rhs =
  | RReg of int
  | RImm of int

type mov_op =
  | MNone
  | MInv
  | MRev

type op =
  | IJmp of jmp_cond * string
  | IWait of
      { spec : wait_spec
      ; qual : (int * int) option
      ; timeout : int option
      }
  | IIn of string * int
  | IOut of string * int
  | IPush of { iffull : bool; block : bool }
  | IPull of { ifempty : bool; block : bool }
  | IMov of string * mov_op * string
  | ISet of bool * int (* pindirs, value 0..31 *)
  | ILdi of int * int (* rd, imm16 *)
  | ICmpw of int * int (* rd, imm16 *)
  | IAlu of alu_op * int * alu_rhs
  | IPin of int * Ast.pin_action
  | IFlag of Ast.flag_op * int
  | IHalt
  | INop

type instr =
  { mutable labels : string list
  ; mutable points : string list
  ; mutable op : op
  ; mutable side : int option
  ; mutable delay : int
  ; mutable comment : string option
  ; loc : Ast.loc option
  }

type budget_summary =
  { bs_name : string
  ; bs_from : string * Ast.event_phase
  ; bs_to : string * Ast.event_phase
  ; bs_min_ticks : int64
  ; bs_max_ticks : int64
  ; bs_min_clk : int64
  ; bs_max_clk : int64
  ; bs_req : string
  ; bs_passed : bool
  }

type program =
  { name : string
  ; clk_hz : float
  ; clk_hz_rat : Rat.t
  ; clkdiv : float
  ; div_int : int
  ; div_frac : int
  ; tick_ns : float
  ; side_count : int
  ; side_opt : bool
  ; side_pindirs : bool
  ; max_delay : int
  ; out_pins : (int * int) option
  ; set_pins : (int * int) option
  ; side_pins : int option
  ; in_pins : int option
  ; shift_out : (Ast.shift_dir * bool * int) option
  ; shift_in : (Ast.shift_dir * bool * int) option
  ; fifo_join_tx : bool
  ; origin : int option
  ; core : int
  ; crc_meta : (int * int * int) option
  ; crc_taps : bool * bool (* IN_TAP, OUT_TAP shared by every 1-bit shift *)
  ; wrap_bottom : int
  ; wrap_top : int
  ; reg_map : (string * int) list
  ; instrs : instr array
  }

(* The MOV emitted for each crc_init applies its own preset when executed.
   Only the polynomial, width and tap enables are common to the whole program. *)
let crc_config p =
  let in_tap, out_tap = p.crc_taps in
  Option.map (fun (poly, width, _) -> poly, width, in_tap, out_tap) p.crc_meta
;;

type placement =
  { bank_lo : int
  ; bank_hi : int
  ; base : int
  ; bank_offset : int
  ; nwords : int
  ; entry : int
  ; wrap_bottom : int
  ; wrap_top : int
  }

let compute_placement (p : program) : placement =
  let nwords = Array.length p.instrs in
  if nwords = 0 then Ast.error "compiled program has 0 instructions";
  let bank_lo = p.core * 256 in
  let bank_hi = bank_lo + 256 in
  let base = Option.value p.origin ~default:bank_lo in
  if base < bank_lo || base >= bank_hi
  then
    Ast.error
      "program '%s' origin %d lies outside core %d's fixed 256-word bank [%d, %d)"
      p.name
      base
      p.core
      bank_lo
      bank_hi;
  if base + nwords > bank_hi
  then
    Ast.error
      "program '%s' exceeds 256-word core SRAM bank limit (origin %d + %d words = %d > %d)"
      p.name
      base
      nwords
      (base + nwords)
      bank_hi;
  let wrap_bottom = base + p.wrap_bottom in
  let wrap_top = base + p.wrap_top in
  if not (base <= wrap_bottom && wrap_bottom <= wrap_top && wrap_top < base + nwords)
  then
    Ast.error
      "program '%s' wrap range [%d, %d] lies outside loaded image [%d, %d)"
      p.name
      wrap_bottom
      wrap_top
      base
      (base + nwords);
  { bank_lo
  ; bank_hi
  ; base
  ; bank_offset = base - bank_lo
  ; nwords
  ; entry = base
  ; wrap_bottom
  ; wrap_top
  }
;;

let string_of_reg r = Printf.sprintf "r%d" r

let string_of_jmp_cond = function
  | JAlways -> ""
  | JZero r -> Printf.sprintf "!r%d, " r
  | JNonZero r -> Printf.sprintf "r%d, " r
  | JDec r -> Printf.sprintf "r%d--, " r
  | JPin p -> Printf.sprintf "pin %d, " p
  | JNotPin p -> Printf.sprintf "!pin %d, " p
  | JZ -> "z, "
  | JNotZ -> "!z, "
  | JC -> "c, "
  | JNotC -> "!c, "
  | JT -> "t, "
  | JNotT -> "!t, "
  | JNotOsre -> "!osre, "
  | JTxne -> "txne, "
  | JRxf -> "rxf, "
  | JFlag k -> Printf.sprintf "f %d, " k
  | JNotFlag k -> Printf.sprintf "!f %d, " k
;;

let string_of_alu_op = function
  | AAdd -> "add"
  | ASub -> "sub"
  | AAnd -> "and"
  | AOr -> "or"
  | AXor -> "xor"
  | AShl -> "shl"
  | AShr -> "shr"
  | ACmp -> "cmp"
;;

let string_of_pin_action = function
  | Ast.PinLo -> "lo"
  | Ast.PinHi -> "hi"
  | Ast.PinToggle -> "toggle"
  | Ast.PinHiz -> "hiz"
;;

let string_of_op = function
  | IJmp (c, tgt) -> Printf.sprintf "jmp %s%s" (string_of_jmp_cond c) tgt
  | IWait { spec; qual; timeout } ->
    let base =
      match spec with
      | WPinHigh p -> Printf.sprintf "wait 1 pin %d" p
      | WPinLow p -> Printf.sprintf "wait 0 pin %d" p
      | WRise p -> Printf.sprintf "wait rise %d" p
      | WFall p -> Printf.sprintf "wait fall %d" p
      | WEdge p -> Printf.sprintf "wait edge %d" p
      | WFlagHigh (k, clr) ->
        Printf.sprintf "wait 1 flag %d%s" k (if clr then " clear" else "")
      | WFlagLow k -> Printf.sprintf "wait 0 flag %d" k
    in
    let q =
      match qual with
      | None -> ""
      | Some (qp, v) -> Printf.sprintf " if pin %d == %d" qp v
    in
    let t =
      match timeout with
      | None -> ""
      | Some r -> Printf.sprintf " timeout r%d" r
    in
    base ^ q ^ t
  | IIn (src, n) -> Printf.sprintf "in %s, %d" src n
  | IOut (dst, n) -> Printf.sprintf "out %s, %d" dst n
  | IPush { iffull; block } ->
    Printf.sprintf
      "push %s%s"
      (if iffull then "iffull " else "")
      (if block then "block" else "noblock")
  | IPull { ifempty; block } ->
    Printf.sprintf
      "pull %s%s"
      (if ifempty then "ifempty " else "")
      (if block then "block" else "noblock")
  | IMov (dst, mop, src) ->
    let pfx =
      match mop with
      | MNone -> ""
      | MInv -> "~"
      | MRev -> "::"
    in
    Printf.sprintf "mov %s, %s%s" dst pfx src
  | ISet (pindirs, v) -> Printf.sprintf "set %s, %d" (if pindirs then "pindirs" else "pins") v
  | ILdi (r, v) -> Printf.sprintf "ldi r%d, %d" r v
  | ICmpw (r, v) -> Printf.sprintf "cmpw r%d, %d" r v
  | IAlu (aop, rd, rhs) ->
    let rs =
      match rhs with
      | RReg m -> Printf.sprintf "r%d" m
      | RImm v -> string_of_int v
    in
    Printf.sprintf "%s r%d, %s" (string_of_alu_op aop) rd rs
  | IPin (p, act) -> Printf.sprintf "pin %d, %s" p (string_of_pin_action act)
  | IFlag (op, k) ->
    let s =
      match op with
      | Ast.FlagSet -> "set"
      | Ast.FlagClr -> "clr"
      | Ast.FlagTog -> "tog"
    in
    Printf.sprintf "flag %s %d" s k
  | IHalt -> "halt"
  | INop -> "nop"
;;

let format_clkdiv div_int div_frac =
  if div_frac = 0
  then string_of_int div_int
  else Printf.sprintf "%.9g" (float_of_int div_int +. (float_of_int div_frac /. 256.0))
;;

let format_phase = function
  | Ast.Enter -> "enter"
  | Ast.Done -> "done"
;;

let to_pasm ?(budgets = []) (p : program) =
  let b = Buffer.create 4096 in
  let pr fmt = Printf.bprintf b fmt in
  let nwords = Array.length p.instrs in
  pr "; Compiled by wlcc (Wirelingo Timing-Typed Protocol DSL Compiler)\n";
  pr "; Protocol: %s (%d / 256 words)\n" p.name nwords;
  pr
    "; Clock: %.6g MHz, CLKDIV: %d+%d/256 (1 tick = %.4g ns)\n"
    (p.clk_hz /. 1e6)
    p.div_int
    p.div_frac
    p.tick_ns;
  if p.reg_map <> []
  then (
    let regs =
      List.map (fun (n, r) -> Printf.sprintf "%s=r%d" n r) p.reg_map |> String.concat ", "
    in
    pr "; Registers: %s\n" regs);
  (match crc_config p with
   | None when p.crc_taps <> (false, false) ->
     pr "; crc_feed needs external CRC configuration or a crc_init declaration.\n"
   | None -> ()
   | Some (poly, width, in_tap, out_tap) ->
     pr
       "; Host CRC config before start: --crc 0x%s,%d,%d,%d\n"
       (Wirelingo_asm.Isa.u32_hex poly)
       width
       (Bool.to_int in_tap)
       (Bool.to_int out_tap);
     pr "; Enabled CRC taps apply to all one-bit shifts in that direction. Each crc_init sets its preset at run time.\n");
  if budgets <> []
  then (
    pr "; Verified timing budgets:\n";
    List.iter
      (fun bs ->
         pr
           ";   [PASS] %s: %s.%s -> %s.%s = [%Ld, %Ld] ticks ([%Ld, %Ld] clk) req %s\n"
           bs.bs_name
           (fst bs.bs_from)
           (format_phase (snd bs.bs_from))
           (fst bs.bs_to)
           (format_phase (snd bs.bs_to))
           bs.bs_min_ticks
           bs.bs_max_ticks
           bs.bs_min_clk
           bs.bs_max_clk
           bs.bs_req)
      budgets);
  pr ".program %s\n" p.name;
  (match p.origin with
   | None -> ()
   | Some o -> pr ".origin %d\n" o);
  if p.side_count > 0
  then
    pr
      ".side_set %d%s%s\n"
      p.side_count
      (if p.side_opt then " opt" else "")
      (if p.side_pindirs then " pindirs" else "");
  (match p.shift_out with
   | None -> ()
   | Some (dir, auto, th) ->
     pr
       ".shift_out %s%s%s\n"
       (if dir = Ast.Right then "right" else "left")
       (if auto then " autopull" else "")
       (if th = 32 && not auto then "" else Printf.sprintf " %d" th));
  (match p.shift_in with
   | None -> ()
   | Some (dir, auto, th) ->
     pr
       ".shift_in %s%s%s\n"
       (if dir = Ast.Right then "right" else "left")
       (if auto then " autopush" else "")
       (if th = 32 && not auto then "" else Printf.sprintf " %d" th));
  if p.fifo_join_tx then pr ".fifo join_tx\n";
  pr ".clkdiv %s\n" (format_clkdiv p.div_int p.div_frac);
  (match p.out_pins with
   | None -> ()
   | Some (base, cnt) -> pr ".out_pins %d %d\n" base cnt);
  (match p.set_pins with
   | None -> ()
   | Some (base, cnt) -> pr ".set_pins %d %d\n" base cnt);
  (match p.side_pins with
   | None -> ()
   | Some base -> pr ".side_pins %d\n" base);
  (match p.in_pins with
   | None -> ()
   | Some base -> pr ".in_pins %d\n" base);
  Array.iteri
    (fun idx ins ->
       if idx = p.wrap_bottom then pr ".wrap_target\n";
       List.iter (fun lbl -> pr "%s:\n" lbl) ins.labels;
       let core = string_of_op ins.op in
       let side_s =
         match ins.side with
         | None -> ""
         | Some v -> Printf.sprintf "side %d" v
       in
       let delay_s = if ins.delay > 0 then Printf.sprintf "[%d]" ins.delay else "" in
       let sfx =
         match side_s, delay_s with
         | "", "" -> ""
         | s, "" -> s
         | "", d -> d
         | s, d -> s ^ " " ^ d
       in
       let line_body =
         if sfx = ""
         then Printf.sprintf "    %-32s" core
         else Printf.sprintf "    %-22s %-10s" core sfx
       in
       let ticks = 1 + ins.delay in
       let ns = float_of_int ticks *. p.tick_ns in
       let tick_str =
         if p.div_frac = 0
         then Printf.sprintf "%d %s (%.4g ns)" ticks (if ticks = 1 then "tick" else "ticks") ns
         else Printf.sprintf "%d %s" ticks (if ticks = 1 then "tick" else "ticks")
       in
       let pts =
         match ins.points with
         | [] -> ""
         | ps -> " " ^ (List.map (fun pt -> "@point " ^ pt) ps |> String.concat " ")
       in
       let note =
         match ins.comment with
         | None -> ""
         | Some c -> " — " ^ c
       in
       pr "%s ; [%02d] %s%s%s\n" line_body idx tick_str pts note;
       if idx = p.wrap_top then pr ".wrap\n")
    p.instrs;
  Buffer.contents b
;;

let label_table (p : program) =
  let tbl = Hashtbl.create 32 in
  Array.iteri
    (fun idx ins ->
       List.iter (fun lbl -> Hashtbl.replace tbl lbl idx) ins.labels)
    p.instrs;
  tbl
;;

let point_table (p : program) =
  let tbl = Hashtbl.create 32 in
  Array.iteri
    (fun idx ins ->
       List.iter
         (fun pt ->
            let prev = match Hashtbl.find_opt tbl pt with Some l -> l | None -> [] in
            if not (List.mem idx prev) then Hashtbl.replace tbl pt (prev @ [ idx ]))
         ins.points;
       List.iter
         (fun lbl ->
            let prev = match Hashtbl.find_opt tbl lbl with Some l -> l | None -> [] in
            if not (List.mem idx prev) then Hashtbl.replace tbl lbl (prev @ [ idx ]))
         ins.labels)
    p.instrs;
  tbl
;;
