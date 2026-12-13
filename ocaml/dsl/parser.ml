(* Recursive-descent parser for the Wirelingo Protocol DSL (.wld). *)

open Ast
open Lexer

type state =
  { toks : token array
  ; mutable pos : int
  }

let peek ?(off = 0) st =
  let i = st.pos + off in
  if i < Array.length st.toks then st.toks.(i) else st.toks.(Array.length st.toks - 1)
;;

let bump st =
  let t = peek st in
  if st.pos < Array.length st.toks - 1 then st.pos <- st.pos + 1;
  t
;;

let expect st kind =
  let t = peek st in
  if t.kind = kind
  then bump st
  else
    error
      ~loc:t.loc
      "expected %s, got %s"
      (string_of_token_kind kind)
      (string_of_token_kind t.kind)
;;

let expect_ident st =
  let t = peek st in
  match t.kind with
  | TIdent s ->
    ignore (bump st);
    s
  | _ -> error ~loc:t.loc "expected identifier, got %s" (string_of_token_kind t.kind)
;;

let expect_kw st kw =
  let t = peek st in
  match t.kind with
  | TIdent s when String.lowercase_ascii s = kw -> ignore (bump st)
  | _ -> error ~loc:t.loc "expected '%s', got %s" kw (string_of_token_kind t.kind)
;;

let is_kw st kw =
  match (peek st).kind with
  | TIdent s -> String.lowercase_ascii s = kw
  | _ -> false
;;

let try_kw st kw =
  if is_kw st kw
  then (
    ignore (bump st);
    true)
  else false
;;

let expect_int_lit st =
  let t = peek st in
  match t.kind with
  | TInt n ->
    ignore (bump st);
    n
  | _ -> error ~loc:t.loc "expected integer literal, got %s" (string_of_token_kind t.kind)
;;

let expect_number_float st =
  let t = peek st in
  match t.kind with
  | TInt n ->
    ignore (bump st);
    float_of_int n
  | TFloat (f, _) ->
    ignore (bump st);
    f
  | _ -> error ~loc:t.loc "expected number, got %s" (string_of_token_kind t.kind)
;;

let expect_number_rat st =
  let t = peek st in
  match t.kind with
  | TInt n ->
    ignore (bump st);
    if n < 0 then error ~loc:t.loc "expected non-negative number, got %d" n;
    Rat.of_int n, float_of_int n
  | TFloat (f, raw) ->
    ignore (bump st);
    let r =
      try Rat.of_decimal_string raw with
      | Invalid_argument msg -> error ~loc:t.loc "%s" msg
    in
    r, f
  | _ -> error ~loc:t.loc "expected number, got %s" (string_of_token_kind t.kind)
;;

(* Expressions with standard precedence *)
let rec parse_expr st = parse_bitor st

and parse_bitor st =
  let rec loop lhs =
    match (peek st).kind with
    | TPipe ->
      ignore (bump st);
      let rhs = parse_bitxor st in
      loop (EBinop (Or, lhs, rhs))
    | _ -> lhs
  in
  loop (parse_bitxor st)

and parse_bitxor st =
  let rec loop lhs =
    match (peek st).kind with
    | TCaret ->
      ignore (bump st);
      let rhs = parse_bitand st in
      loop (EBinop (Xor, lhs, rhs))
    | _ -> lhs
  in
  loop (parse_bitand st)

and parse_bitand st =
  let rec loop lhs =
    match (peek st).kind with
    | TAmp ->
      ignore (bump st);
      let rhs = parse_shift st in
      loop (EBinop (And, lhs, rhs))
    | _ -> lhs
  in
  loop (parse_shift st)

and parse_shift st =
  let rec loop lhs =
    match (peek st).kind with
    | TShl ->
      ignore (bump st);
      let rhs = parse_add st in
      loop (EBinop (Shl, lhs, rhs))
    | TShr ->
      ignore (bump st);
      let rhs = parse_add st in
      loop (EBinop (Shr, lhs, rhs))
    | _ -> lhs
  in
  loop (parse_add st)

and parse_add st =
  let rec loop lhs =
    match (peek st).kind with
    | TPlus ->
      ignore (bump st);
      let rhs = parse_mul st in
      loop (EBinop (Add, lhs, rhs))
    | TMinus ->
      ignore (bump st);
      let rhs = parse_mul st in
      loop (EBinop (Sub, lhs, rhs))
    | _ -> lhs
  in
  loop (parse_mul st)

and parse_mul st =
  let rec loop lhs =
    match (peek st).kind with
    | TStar ->
      ignore (bump st);
      let rhs = parse_unary st in
      loop (EBinop (Mul, lhs, rhs))
    | TSlash ->
      ignore (bump st);
      let rhs = parse_unary st in
      loop (EBinop (Div, lhs, rhs))
    | TPercent ->
      ignore (bump st);
      let rhs = parse_unary st in
      loop (EBinop (Mod, lhs, rhs))
    | _ -> lhs
  in
  loop (parse_unary st)

and parse_unary st =
  match (peek st).kind with
  | TMinus ->
    ignore (bump st);
    EUnop (Neg, parse_unary st)
  | TTilde ->
    ignore (bump st);
    EUnop (BitNot, parse_unary st)
  | TColonColon ->
    ignore (bump st);
    EUnop (BitRev, parse_unary st)
  | _ -> parse_primary st

and parse_primary st =
  let t = peek st in
  match t.kind with
  | TInt n ->
    ignore (bump st);
    EInt n
  | TFloat (_, raw) when String.for_all Lexer.is_digit raw ->
    (* A decimal u32 with bit 31 set exceeds js_of_ocaml's positive int
       range. The lexer preserved its exact digits in the fallback token. *)
    (match Int64.of_string_opt raw with
     | Some n when n >= 0x8000_0000L && n <= 0xFFFF_FFFFL ->
       ignore (bump st);
       EInt (Wirelingo_asm.Isa.u32_of_int64 n)
     | _ -> error ~loc:t.loc "integer literal out of range: %s" raw)
  | TIdent s ->
    ignore (bump st);
    EIdent s
  | TLParen ->
    ignore (bump st);
    let e = parse_expr st in
    ignore (expect st TRParen);
    e
  | _ -> error ~loc:t.loc "expected expression, got %s" (string_of_token_kind t.kind)
;;

let phys_unit_scale s =
  match String.lowercase_ascii s with
  | "ns" -> Some (0, "ns")
  | "us" -> Some (3, "us")
  | "ms" -> Some (6, "ms")
  | "s" | "sec" -> Some (9, "s")
  | _ -> None
;;

let parse_duration st =
  let t = peek st in
  match t.kind with
  | TFloat (_, raw) ->
    ignore (bump st);
    let u = peek st in
    (match u.kind with
     | TIdent s ->
       (match phys_unit_scale s with
        | Some (pow, uname) ->
          ignore (bump st);
          let r =
            try Rat.of_decimal_string raw with
            | Invalid_argument msg -> error ~loc:t.loc "%s" msg
          in
          Phys (Rat.scale_pow10 r pow, Printf.sprintf "%s %s" raw uname)
        | None when String.for_all Lexer.is_digit raw
                    && List.mem (String.lowercase_ascii s) [ "cycles"; "cycle"; "ticks"; "tick" ] ->
          ignore (bump st);
          (match Int64.of_string_opt raw with
           | Some n -> LongCycles n
           | None -> error ~loc:t.loc "duration literal out of range: %s" raw)
        | None ->
          error ~loc:u.loc "expected time unit ('ns', 'us', 'ms', or 's') after decimal duration, got '%s'" s)
     | _ -> error ~loc:u.loc "expected time unit ('ns', 'us', 'ms', or 's') after decimal duration")
  | _ ->
    (* Could be integer followed by ns/us/ms/s or general expr followed by cycles/ticks *)
    let saved = st.pos in
    (match t.kind, (peek ~off:1 st).kind with
     | TInt n, TIdent u ->
       (match phys_unit_scale u with
        | Some (pow, uname) ->
          ignore (bump st);
          ignore (bump st);
          Phys (Rat.scale_pow10 (Rat.of_int n) pow, Printf.sprintf "%d %s" n uname)
        | None ->
          st.pos <- saved;
          let e = parse_expr st in
          let u_tok = peek st in
          (match u_tok.kind with
           | TIdent s ->
             (match String.lowercase_ascii s with
              | "cycle" | "cycles" | "tick" | "ticks" ->
                ignore (bump st);
                Cycles e
              | _ ->
                error ~loc:u_tok.loc "expected duration unit (cycles/ticks/ns/us/ms/s), got '%s'" s)
           | _ -> error ~loc:u_tok.loc "expected duration unit (cycles/ticks/ns/us/ms/s)"))
     | _ ->
       st.pos <- saved;
       let e = parse_expr st in
       let u = peek st in
       (match u.kind with
        | TIdent s ->
          (match String.lowercase_ascii s with
           | "cycle" | "cycles" | "tick" | "ticks" ->
             ignore (bump st);
             Cycles e
           | _ ->
             (match phys_unit_scale s with
              | Some (pow, uname) ->
                (match e with
                 | EInt n ->
                   ignore (bump st);
                   Phys (Rat.scale_pow10 (Rat.of_int n) pow, Printf.sprintf "%d %s" n uname)
                 | _ -> error ~loc:u.loc "physical time duration must be a non-negative numeric literal")
              | None ->
                error ~loc:u.loc "expected duration unit (cycles/ticks/ns/us/ms/s), got '%s'" s))
        | _ -> error ~loc:u.loc "expected duration unit (cycles/ticks/ns/us/ms/s)"))
;;

(* Parse optional trailing `side <expr>` and/or `for|over <duration>` in either order *)
let parse_suffixes st =
  let side = ref None in
  let dur = ref None in
  let rec loop () =
    if is_kw st "side" && !side = None
    then (
      ignore (bump st);
      side := Some (parse_primary st);
      loop ())
    else if (is_kw st "for" || is_kw st "over") && !dur = None
    then (
      ignore (bump st);
      dur := Some (parse_duration st);
      loop ())
    else ()
  in
  loop ();
  !side, !dur
;;

let parse_event_ref st =
  let name = expect_ident st in
  let phase =
    if (peek st).kind = TDot
    then (
      ignore (bump st);
      let p = expect_ident st in
      match String.lowercase_ascii p with
      | "enter" | "attempt" -> Enter
      | "done" | "complete" -> Done
      | _ -> error ~loc:(peek st).loc "expected '.enter' or '.done', got '.%s'" p)
    else Enter
  in
  name, phase
;;

let parse_budget st =
  (* @budget [name:] from -> to [avoid p1, p2] (== | <= | >= | in lo..hi) dur ; *)
  let b_name =
    match (peek st).kind, (peek ~off:1 st).kind with
    | TIdent n, TColon ->
      ignore (bump st);
      ignore (bump st);
      Some n
    | _ -> None
  in
  let b_from = parse_event_ref st in
  ignore (expect st TArrow);
  let b_to = parse_event_ref st in
  let avoid = ref [] in
  if try_kw st "avoid"
  then (
    let rec read_avoid () =
      let p = expect_ident st in
      avoid := p :: !avoid;
      if (peek st).kind = TComma
      then (
        ignore (bump st);
        read_avoid ())
    in
    read_avoid ());
  let t = peek st in
  let b_op =
    match t.kind with
    | TEqEq ->
      ignore (bump st);
      BEq (parse_duration st)
    | TLe ->
      ignore (bump st);
      BLe (parse_duration st)
    | TGe ->
      ignore (bump st);
      BGe (parse_duration st)
    | TIdent s when String.lowercase_ascii s = "in" ->
      ignore (bump st);
      let lo = parse_duration st in
      ignore (expect st TDotDot);
      let hi = parse_duration st in
      BRange (lo, hi)
    | _ ->
      error
        ~loc:t.loc
        "expected '==', '<=', '>=', or 'in' in @budget, got %s"
        (string_of_token_kind t.kind)
  in
  (* Allow avoid after bound too *)
  if !avoid = [] && try_kw st "avoid"
  then (
    let rec read_avoid () =
      let p = expect_ident st in
      avoid := p :: !avoid;
      if (peek st).kind = TComma
      then (
        ignore (bump st);
        read_avoid ())
    in
    read_avoid ());
  ignore (expect st TSemi);
  { b_name; b_from; b_to; b_op; b_avoid = List.rev !avoid }
;;

let parse_header_item st =
  let t = peek st in
  let kw = String.lowercase_ascii (expect_ident st) in
  let item =
    match kw with
    | "clk" ->
      let v_rat, v_f = expect_number_rat st in
      let u = expect_ident st in
      let unit_ =
        match String.lowercase_ascii u with
        | "hz" -> Hz
        | "khz" -> Khz
        | "mhz" -> Mhz
        | _ -> error ~loc:t.loc "unknown frequency unit '%s' (expected Hz/kHz/MHz)" u
      in
      HClk (v_rat, v_f, unit_)
    | "clkdiv" ->
      let v = expect_number_float st in
      HClkdiv v
    | "bit" ->
      let d = parse_duration st in
      HBit d
    | "side_set" ->
      let n = expect_int_lit st in
      let opt = ref false in
      let pindirs = ref false in
      let rec flags () =
        if try_kw st "opt"
        then (
          opt := true;
          flags ())
        else if try_kw st "pindirs"
        then (
          pindirs := true;
          flags ())
      in
      flags ();
      HSideSet (n, !opt, !pindirs)
    | "shift_out" ->
      let dir =
        if try_kw st "right"
        then Right
        else if try_kw st "left"
        then Left
        else error ~loc:(peek st).loc "shift_out expects 'right' or 'left'"
      in
      let auto = ref false in
      let thresh = ref None in
      let rec rest () =
        if try_kw st "autopull"
        then (
          auto := true;
          rest ())
        else (
          match (peek st).kind with
          | TInt n ->
            ignore (bump st);
            thresh := Some n;
            rest ()
          | _ -> ())
      in
      rest ();
      HShiftOut (dir, !auto, !thresh)
    | "shift_in" ->
      let dir =
        if try_kw st "right"
        then Right
        else if try_kw st "left"
        then Left
        else error ~loc:(peek st).loc "shift_in expects 'right' or 'left'"
      in
      let auto = ref false in
      let thresh = ref None in
      let rec rest () =
        if try_kw st "autopush"
        then (
          auto := true;
          rest ())
        else (
          match (peek st).kind with
          | TInt n ->
            ignore (bump st);
            thresh := Some n;
            rest ()
          | _ -> ())
      in
      rest ();
      HShiftIn (dir, !auto, !thresh)
    | "fifo" ->
      expect_kw st "join_tx";
      HFifoJoinTx
    | "origin" -> HOrigin (parse_expr st)
    | "out_pins" ->
      let base = parse_primary st in
      let cnt = parse_primary st in
      HOutPins (base, cnt)
    | "set_pins" ->
      let base = parse_primary st in
      let cnt = parse_primary st in
      HSetPins (base, cnt)
    | "side_pins" -> HSidePins (parse_expr st)
    | "in_pins" -> HInPins (parse_expr st)
    | "core" -> HCore (expect_int_lit st)
    | "pin" ->
      let name = expect_ident st in
      ignore (expect st TEq);
      let e = parse_expr st in
      HPin (name, e)
    | "const" ->
      let name = expect_ident st in
      ignore (expect st TEq);
      let e = parse_expr st in
      HConst (name, e)
    | _ -> error ~loc:t.loc "unknown protocol header directive '%s'" kw
  in
  ignore (expect st TSemi);
  t.loc, item
;;

let parse_cond st =
  let has_paren = (peek st).kind = TLParen in
  if has_paren then ignore (bump st);
  let t = peek st in
  let c =
    match t.kind with
    | TBang ->
      ignore (bump st);
      if try_kw st "pin"
      then CPin (parse_primary st, false)
      else if try_kw st "flag"
      then CFlag (parse_primary st, false)
      else if try_kw st "timeout"
      then CTimeout false
      else if try_kw st "osre"
      then COsrNotEmpty
      else (
        let r = expect_ident st in
        if String.lowercase_ascii r = "t" then CNotTAlias r else CRegZero r)
    | TIdent s ->
      let sl = String.lowercase_ascii s in
      if sl = "pin"
      then (
        ignore (bump st);
        let p = parse_primary st in
        if (peek st).kind = TEqEq
        then (
          ignore (bump st);
          let v = expect_int_lit st in
          if v <> 0 && v <> 1 then error ~loc:t.loc "pin condition expects 0 or 1";
          CPin (p, v = 1))
        else CPin (p, true))
      else if sl = "flag"
      then (
        ignore (bump st);
        let k = parse_primary st in
        if (peek st).kind = TEqEq
        then (
          ignore (bump st);
          let v = expect_int_lit st in
          if v <> 0 && v <> 1 then error ~loc:t.loc "flag condition expects 0 or 1";
          CFlag (k, v = 1))
        else CFlag (k, true))
      else if sl = "timeout"
      then (
        ignore (bump st);
        CTimeout true)
      else if sl = "osr_not_empty"
      then (
        ignore (bump st);
        COsrNotEmpty)
      else if sl = "tx_not_empty" || sl = "txne"
      then (
        ignore (bump st);
        CTxNotEmpty)
      else if sl = "rx_full" || sl = "rxf"
      then (
        ignore (bump st);
        CRxFull)
      else (
        let r = expect_ident st in
        match (peek st).kind with
        | TEqEq ->
          ignore (bump st);
          let rhs = parse_expr st in
          (match rhs with
           | EInt 0 -> CRegZero r
           | _ -> CCmp (Eq, r, rhs))
        | TNeq ->
          ignore (bump st);
          let rhs = parse_expr st in
          (match rhs with
           | EInt 0 -> CRegNonZero r
           | _ -> CCmp (Neq, r, rhs))
        | TLt ->
          ignore (bump st);
          CCmp (Lt, r, parse_expr st)
        | TGe ->
          ignore (bump st);
          CCmp (Ge, r, parse_expr st)
        | _ -> CRegNonZero r)
    | _ -> error ~loc:t.loc "expected condition, got %s" (string_of_token_kind t.kind)
  in
  if has_paren then ignore (expect st TRParen);
  c
;;

let rec parse_block st =
  ignore (expect st TLBrace);
  let rec loop acc =
    if (peek st).kind = TRBrace
    then (
      ignore (bump st);
      List.rev acc)
    else if (peek st).kind = TEof
    then error ~loc:(peek st).loc "unexpected end of file inside block (expected '}')"
    else (
      let s = parse_stmt st in
      loop (s :: acc))
  in
  loop []

and parse_stmt st =
  let t = peek st in
  let loc = t.loc in
  match t.kind with
  | TAt ->
    ignore (bump st);
    let kw = String.lowercase_ascii (expect_ident st) in
    (match kw with
     | "point" | "label" ->
       let name = expect_ident st in
       ignore (expect st TSemi);
       { sloc = loc; stmt = SPoint name }
     | _ -> error ~loc "unexpected '@%s' inside statement block (use '@point' here or '@budget' at top level)" kw)
  | TIdent s when (peek ~off:1 st).kind = TColon ->
    ignore (bump st);
    ignore (bump st);
    { sloc = loc; stmt = SPoint s }
  | TIdent s ->
    let kw = String.lowercase_ascii s in
    (match kw with
     | "reg" ->
       ignore (bump st);
       let r_name = expect_ident st in
       let r_pin_hw =
         if (peek st).kind = TAt
         then (
           ignore (bump st);
           let rn = String.lowercase_ascii (expect_ident st) in
           match rn with
           | "r0" -> Some 0
           | "r1" -> Some 1
           | "r2" -> Some 2
           | "r3" -> Some 3
           | _ -> error ~loc "register pin must be @ r0..r3, got '%s'" rn)
         else None
       in
       let r_init, r_side, r_dur =
         if (peek st).kind = TEq
         then (
           ignore (bump st);
           let e = parse_expr st in
           let side, dur = parse_suffixes st in
           Some e, side, dur)
         else None, None, None
       in
       ignore (expect st TSemi);
       { sloc = loc; stmt = SRegDecl { r_name; r_pin_hw; r_init; r_side; r_dur } }
     | "pull" ->
       ignore (bump st);
       let ifempty = ref false in
       let block = ref true in
       let rec opts () =
         if try_kw st "ifempty"
         then (
           ifempty := true;
           opts ())
         else if try_kw st "noblock"
         then (
           block := false;
           opts ())
         else if try_kw st "block"
         then (
           block := true;
           opts ())
       in
       opts ();
       let side, dur = parse_suffixes st in
       ignore (expect st TSemi);
       { sloc = loc; stmt = SPull { ifempty = !ifempty; block = !block; side; dur } }
     | "push" ->
       ignore (bump st);
       let iffull = ref false in
       let block = ref true in
       let rec opts () =
         if try_kw st "iffull"
         then (
           iffull := true;
           opts ())
         else if try_kw st "noblock"
         then (
           block := false;
           opts ())
         else if try_kw st "block"
         then (
           block := true;
           opts ())
       in
       opts ();
       let side, dur = parse_suffixes st in
       ignore (expect st TSemi);
       { sloc = loc; stmt = SPush { iffull = !iffull; block = !block; side; dur } }
     | "drive" ->
       ignore (bump st);
       if try_kw st "side"
       then (
         let side_val = parse_primary st in
         let side2, dur = parse_suffixes st in
         if side2 <> None then error ~loc "duplicate 'side' in drive statement";
         ignore (expect st TSemi);
         { sloc = loc; stmt = SDriveSide { side_val; dur } })
       else (
         let pin = parse_primary st in
         ignore (expect st TEq);
         let act_tok = peek st in
         let action =
           match act_tok.kind with
           | TInt 0 ->
             ignore (bump st);
             PinLo
           | TInt 1 ->
             ignore (bump st);
             PinHi
           | TIdent a ->
             (match String.lowercase_ascii a with
              | "lo" | "low" ->
                ignore (bump st);
                PinLo
              | "hi" | "high" ->
                ignore (bump st);
                PinHi
              | "toggle" ->
                ignore (bump st);
                PinToggle
              | "hiz" | "z" ->
                ignore (bump st);
                PinHiz
              | _ -> error ~loc:act_tok.loc "expected 0, 1, lo, hi, toggle, or hiz")
           | _ -> error ~loc:act_tok.loc "expected 0, 1, lo, hi, toggle, or hiz"
         in
         let side, dur = parse_suffixes st in
         ignore (expect st TSemi);
         { sloc = loc; stmt = SDrivePin { pin; action; side; dur } })
     | "emit" ->
       ignore (bump st);
       let value = parse_expr st in
       let pindirs =
         if try_kw st "to"
         then (
           if try_kw st "pindirs"
           then true
           else (
             expect_kw st "pins";
             false))
         else false
       in
       let side, dur = parse_suffixes st in
       ignore (expect st TSemi);
       { sloc = loc; stmt = SEmit { value; pindirs; side; dur } }
     | "delay" ->
       ignore (bump st);
       let dur = parse_duration st in
       let side, dur2 = parse_suffixes st in
       if dur2 <> None then error ~loc "unexpected second duration on delay";
       ignore (expect st TSemi);
       { sloc = loc; stmt = SDelay { dur; side } }
     | "nop" ->
       ignore (bump st);
       let side, dur = parse_suffixes st in
       ignore (expect st TSemi);
       let dur = Option.value dur ~default:(Cycles (EInt 1)) in
       { sloc = loc; stmt = SDelay { dur; side } }
     | "shift_out" ->
       ignore (bump st);
       let bits = parse_primary st in
       let dst =
         if (peek st).kind = TArrow || try_kw st "to"
         then (
           if (peek st).kind = TArrow then ignore (bump st);
           Some (expect_ident st))
         else None
       in
       let side, dur = parse_suffixes st in
       ignore (expect st TSemi);
       { sloc = loc; stmt = SShiftOut { bits; dst; side; dur } }
     | "shift_in" ->
       ignore (bump st);
       let bits = parse_primary st in
       let src =
         if try_kw st "from"
         then Some (expect_ident st)
         else None
       in
       let side, dur = parse_suffixes st in
       ignore (expect st TSemi);
       { sloc = loc; stmt = SShiftIn { bits; src; side; dur } }
     | "wait_rise" | "wait_fall" | "wait_edge" | "wait_high" | "wait_low" ->
       ignore (bump st);
       let kind =
         match kw with
         | "wait_rise" -> WaitRise
         | "wait_fall" -> WaitFall
         | "wait_edge" -> WaitEdge
         | "wait_high" -> WaitHigh
         | _ -> WaitLow
       in
       let target = parse_primary st in
       let qual =
         if try_kw st "if"
         then (
           ignore (try_kw st "pin");
           let qpin = parse_primary st in
           ignore (expect st TEqEq);
           let v = expect_int_lit st in
           if v <> 0 && v <> 1 then error ~loc "wait qualifier expects 0 or 1";
           Some (qpin, v))
         else None
       in
       let timeout =
         if try_kw st "timeout"
         then (
           match (peek st).kind with
           | TIdent r
             when String.lowercase_ascii r <> "side"
                  && String.lowercase_ascii r <> "for" ->
             (* Could be a reg or const; sema disambiguates TimeoutReg vs TimeoutExpr if ident *)
             let e = parse_primary st in
             (match e with
              | EIdent id -> TimeoutReg id
              | _ -> TimeoutExpr e)
           | _ -> TimeoutExpr (parse_expr st))
         else TimeoutNone
       in
       let side, dur = parse_suffixes st in
       ignore (expect st TSemi);
       { sloc = loc; stmt = SWait { kind; target; qual; timeout; side; dur } }
     | "wait_flag" ->
       ignore (bump st);
       let target = parse_primary st in
       let level =
         if (peek st).kind = TEqEq
         then (
           ignore (bump st);
           let v = expect_int_lit st in
           if v <> 0 && v <> 1 then error ~loc "wait_flag expects 0 or 1";
           v = 1)
         else true
       in
       let clear = try_kw st "clear" in
       let timeout =
         if try_kw st "timeout"
         then (
           match parse_primary st with
           | EIdent id -> TimeoutReg id
           | e -> TimeoutExpr e)
         else TimeoutNone
       in
       let side, dur = parse_suffixes st in
       ignore (expect st TSemi);
       { sloc = loc
       ; stmt =
           SWait { kind = WaitFlag (level, clear); target; qual = None; timeout; side; dur }
       }
     | "crc_init" ->
       ignore (bump st);
       let poly = parse_primary st in
       ignore (if (peek st).kind = TComma then Some (bump st) else None);
       let width = parse_primary st in
       let preset =
         if try_kw st "preset"
         then (
           let v = expect_int_lit st in
           if v <> 0 && v <> 1 then error ~loc "crc_init preset must be 0 or 1";
           v)
         else 1
       in
       let side, dur = parse_suffixes st in
       if dur <> None then error ~loc "crc_init does not take a duration";
       ignore (expect st TSemi);
       { sloc = loc; stmt = SCrcInit { poly; width; preset; side } }
     | "crc_feed" ->
       ignore (bump st);
       let src = expect_ident st in
       let side, dur = parse_suffixes st in
       if dur <> None then error ~loc "crc_feed does not take a duration";
       ignore (expect st TSemi);
       { sloc = loc; stmt = SCrcFeed { src; side } }
     | "set_pindir" ->
       ignore (bump st);
       let target = parse_primary st in
       let mode =
         if (peek st).kind = TComma || (peek st).kind = TEq
         then (
           ignore (bump st);
           let m = String.lowercase_ascii (expect_ident st) in
           match m with
           | "out" | "output" -> DirOut
           | "in" | "input" | "hiz" -> DirIn
           | _ -> error ~loc "set_pindir expects 'out' or 'in', got '%s'" m)
         else DirMask
       in
       let side, dur = parse_suffixes st in
       ignore (expect st TSemi);
       { sloc = loc; stmt = SSetPindir { target; mode; side; dur } }
     | "flag" ->
       ignore (bump st);
       let op_s = String.lowercase_ascii (expect_ident st) in
       let op =
         match op_s with
         | "set" -> FlagSet
         | "clr" | "clear" -> FlagClr
         | "tog" | "toggle" -> FlagTog
         | _ -> error ~loc "flag expects set, clr, or tog, got '%s'" op_s
       in
       let idx = parse_primary st in
       let side, dur = parse_suffixes st in
       ignore (expect st TSemi);
       { sloc = loc; stmt = SFlag { op; idx; side; dur } }
     | "halt" ->
       ignore (bump st);
       let side, dur = parse_suffixes st in
       if dur <> None then error ~loc "halt does not take a duration";
       ignore (expect st TSemi);
       { sloc = loc; stmt = SHalt side }
     | "loop" ->
       ignore (bump st);
       let body = parse_block st in
       { sloc = loc; stmt = SLoop body }
     | "repeat" ->
       ignore (bump st);
       let count = parse_primary st in
       let side, dur = parse_suffixes st in
       if dur <> None then error ~loc "repeat does not take a duration suffix on the header";
       let body = parse_block st in
       { sloc = loc; stmt = SRepeat { count; side; body } }
     | "if" ->
       ignore (bump st);
       let cond = parse_cond st in
       let side, dur = parse_suffixes st in
       let then_body = parse_block st in
       let else_body =
         if try_kw st "else"
         then
           if is_kw st "if"
           then Some [ parse_stmt st ]
           else Some (parse_block st)
         else None
       in
       { sloc = loc; stmt = SIf { cond; side; dur; then_body; else_body } }
     | "while" ->
       ignore (bump st);
       let cond = parse_cond st in
       let side, dur = parse_suffixes st in
       if dur <> None then error ~loc "while does not take a duration suffix on the header";
       let body = parse_block st in
       { sloc = loc; stmt = SWhile { cond; side; body } }
     | _ ->
       (* Assignment or compound ALU assignment: dst = expr | dst op= expr *)
       ignore (bump st);
       let op_tok = peek st in
       (match op_tok.kind with
        | TEq ->
          ignore (bump st);
          let a_expr = parse_expr st in
          let a_side, a_dur = parse_suffixes st in
          ignore (expect st TSemi);
          { sloc = loc; stmt = SAssign { a_dst = s; a_expr; a_side; a_dur } }
        | TPlusEq | TMinusEq | TAmpEq | TPipeEq | TCaretEq | TShlEq | TShrEq ->
          ignore (bump st);
          let aa_op =
            match op_tok.kind with
            | TPlusEq -> Add
            | TMinusEq -> Sub
            | TAmpEq -> And
            | TPipeEq -> Or
            | TCaretEq -> Xor
            | TShlEq -> Shl
            | TShrEq -> Shr
            | _ -> assert false
          in
          let aa_rhs = parse_expr st in
          let aa_side, aa_dur = parse_suffixes st in
          ignore (expect st TSemi);
          { sloc = loc; stmt = SAluAssign { aa_dst = s; aa_op; aa_rhs; aa_side; aa_dur } }
        | _ ->
          error
            ~loc:op_tok.loc
            "unexpected statement starting with '%s' followed by %s"
            s
            (string_of_token_kind op_tok.kind)))
  | _ -> error ~loc "unexpected token %s at start of statement" (string_of_token_kind t.kind)
;;

let parse ~file src =
  let toks = tokenize ~file src in
  let st = { toks; pos = 0 } in
  let proto_loc = (peek st).loc in
  expect_kw st "protocol";
  let proto_name = expect_ident st in
  ignore (expect st TLBrace);
  let header = ref [] in
  while (peek st).kind <> TRBrace && (peek st).kind <> TEof do
    header := parse_header_item st :: !header
  done;
  ignore (expect st TRBrace);
  let top_pins = ref [] in
  let top_consts = ref [] in
  let body = ref [] in
  let budgets = ref [] in
  while (peek st).kind <> TEof do
    let t = peek st in
    match t.kind with
    | TAt ->
      ignore (bump st);
      let kw = String.lowercase_ascii (expect_ident st) in
      (match kw with
       | "budget" ->
         let b = parse_budget st in
         budgets := (t.loc, b) :: !budgets
       | "point" | "label" ->
         let name = expect_ident st in
         ignore (expect st TSemi);
         body := { sloc = t.loc; stmt = SPoint name } :: !body
       | _ -> error ~loc:t.loc "unknown top-level directive '@%s'" kw)
    | TIdent s when String.lowercase_ascii s = "pin" ->
      ignore (bump st);
      let name = expect_ident st in
      ignore (expect st TEq);
      let e = parse_expr st in
      ignore (expect st TSemi);
      top_pins := (t.loc, name, e) :: !top_pins
    | TIdent s when String.lowercase_ascii s = "const" ->
      ignore (bump st);
      let name = expect_ident st in
      ignore (expect st TEq);
      let e = parse_expr st in
      ignore (expect st TSemi);
      top_consts := (t.loc, name, e) :: !top_consts
    | _ -> body := parse_stmt st :: !body
  done;
  { proto_name
  ; proto_loc
  ; header = List.rev !header
  ; top_pins = List.rev !top_pins
  ; top_consts = List.rev !top_consts
  ; body = List.rev !body
  ; budgets = List.rev !budgets
  }
;;
