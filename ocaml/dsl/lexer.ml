(* Lexer for the Wirelingo Protocol DSL (.wld). *)

type token_kind =
  | TIdent of string
  | TInt of int
  | TFloat of float * string
  | TLBrace
  | TRBrace
  | TLParen
  | TRParen
  | TSemi
  | TColon
  | TComma
  | TDot
  | TDotDot
  | TAt
  | TArrow (* -> *)
  | TColonColon (* :: *)
  | TEq (* = *)
  | TEqEq (* == *)
  | TNeq (* != *)
  | TLt (* < *)
  | TLe (* <= *)
  | TGt (* > *)
  | TGe (* >= *)
  | TPlus
  | TMinus
  | TStar
  | TSlash
  | TPercent
  | TAmp
  | TPipe
  | TCaret
  | TTilde
  | TBang
  | TShl (* << *)
  | TShr (* >> *)
  | TPlusEq
  | TMinusEq
  | TAmpEq
  | TPipeEq
  | TCaretEq
  | TShlEq
  | TShrEq
  | TEof

type token =
  { kind : token_kind
  ; loc : Ast.loc
  }

let string_of_token_kind = function
  | TIdent s -> Printf.sprintf "'%s'" s
  | TInt n -> string_of_int n
  | TFloat (_, raw) -> raw
  | TLBrace -> "'{'"
  | TRBrace -> "'}'"
  | TLParen -> "'('"
  | TRParen -> "')'"
  | TSemi -> "';'"
  | TColon -> "':'"
  | TComma -> "','"
  | TDot -> "'.'"
  | TDotDot -> "'..'"
  | TAt -> "'@'"
  | TArrow -> "'->'"
  | TColonColon -> "'::'"
  | TEq -> "'='"
  | TEqEq -> "'=='"
  | TNeq -> "'!='"
  | TLt -> "'<'"
  | TLe -> "'<='"
  | TGt -> "'>'"
  | TGe -> "'>='"
  | TPlus -> "'+'"
  | TMinus -> "'-'"
  | TStar -> "'*'"
  | TSlash -> "'/'"
  | TPercent -> "'%'"
  | TAmp -> "'&'"
  | TPipe -> "'|'"
  | TCaret -> "'^'"
  | TTilde -> "'~'"
  | TBang -> "'!'"
  | TShl -> "'<<'"
  | TShr -> "'>>'"
  | TPlusEq -> "'+='"
  | TMinusEq -> "'-='"
  | TAmpEq -> "'&='"
  | TPipeEq -> "'|='"
  | TCaretEq -> "'^='"
  | TShlEq -> "'<<='"
  | TShrEq -> "'>>='"
  | TEof -> "end of file"
;;

let is_alpha c = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c = '_'
let is_digit c = c >= '0' && c <= '9'
let is_hex c = is_digit c || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
let is_ident_char c = is_alpha c || is_digit c

(* int_of_string accepts nondecimal spellings that wrap across the sign
   bit. Keep genuinely unsigned u32 values in the browser, and reject sign
   changes such as -0xffffffff becoming 1. The bool records unsigned input. *)
let parse_integer s =
  let negative = String.length s > 0 && s.[0] = '-' in
  match Int64.of_string_opt s with
  | Some n when (n < 0L && not negative) || (n > 0L && negative) -> None
  | Some n when n >= Int64.of_int min_int && n <= Int64.of_int max_int ->
    Some (Int64.to_int n, false)
  | Some n when Sys.int_size = 32 && n >= 0x8000_0000L && n <= 0xFFFF_FFFFL ->
    Some (Wirelingo_asm.Isa.u32_of_int64 n, true)
  | _ -> None
;;

let tokenize ~file src =
  let len = String.length src in
  let pos = ref 0 in
  let line = ref 1 in
  let col = ref 1 in
  let cur_loc () : Ast.loc = { file; line = !line; col = !col } in
  let peek ?(off = 0) () =
    let i = !pos + off in
    if i < len then Some src.[i] else None
  in
  let advance () =
    let c = src.[!pos] in
    incr pos;
    if c = '\n'
    then (
      incr line;
      col := 1)
    else incr col;
    c
  in
  let rec skip_ws_and_comments () =
    match peek () with
    | None -> ()
    | Some (' ' | '\t' | '\r' | '\n') ->
      ignore (advance ());
      skip_ws_and_comments ()
    | Some ';' ->
      (* Note: ';' is statement terminator in .wld, NOT a comment! Use // or /* */ for comments. *)
      ()
    | Some '/' when peek ~off:1 () = Some '/' ->
      ignore (advance ());
      ignore (advance ());
      let rec skip_line () =
        match peek () with
        | None -> ()
        | Some '\n' -> ignore (advance ())
        | Some _ ->
          ignore (advance ());
          skip_line ()
      in
      skip_line ();
      skip_ws_and_comments ()
    | Some '/' when peek ~off:1 () = Some '*' ->
      let start_loc = cur_loc () in
      ignore (advance ());
      ignore (advance ());
      let rec skip_block () =
        match peek (), peek ~off:1 () with
        | None, _ -> Ast.error ~loc:start_loc "unterminated block comment"
        | Some '*', Some '/' ->
          ignore (advance ());
          ignore (advance ())
        | _ ->
          ignore (advance ());
          skip_block ()
      in
      skip_block ();
      skip_ws_and_comments ()
    | Some _ -> ()
  in
  let read_number loc =
    let buf = Buffer.create 16 in
    let first = advance () in
    Buffer.add_char buf first;
    if first = '0' && (peek () = Some 'x' || peek () = Some 'X')
    then (
      Buffer.add_char buf (advance ());
      let digits = ref 0 in
      let rec loop () =
        match peek () with
        | Some c when is_hex c ->
          Buffer.add_char buf (advance ());
          incr digits;
          loop ()
        | Some '_' ->
          ignore (advance ());
          loop ()
        | _ -> ()
      in
      loop ();
      if !digits = 0 then Ast.error ~loc "invalid hexadecimal literal";
      let s = Buffer.contents buf in
      match parse_integer s with
      | Some (n, _) -> TInt n
      | None -> Ast.error ~loc "integer literal out of range: %s" s)
    else if first = '0' && (peek () = Some 'b' || peek () = Some 'B')
    then (
      Buffer.add_char buf (advance ());
      let digits = ref 0 in
      let rec loop () =
        match peek () with
        | Some ('0' | '1') ->
          Buffer.add_char buf (advance ());
          incr digits;
          loop ()
        | Some '_' ->
          ignore (advance ());
          loop ()
        | _ -> ()
      in
      loop ();
      if !digits = 0 then Ast.error ~loc "invalid binary literal";
      let s = Buffer.contents buf in
      match parse_integer s with
      | Some (n, _) -> TInt n
      | None -> Ast.error ~loc "integer literal out of range: %s" s)
    else (
      let is_float = ref false in
      let rec read_digits () =
        match peek () with
        | Some c when is_digit c ->
          Buffer.add_char buf (advance ());
          read_digits ()
        | Some '_' ->
          ignore (advance ());
          read_digits ()
        | _ -> ()
      in
      read_digits ();
      (match peek (), peek ~off:1 () with
       | Some '.', Some c when is_digit c ->
         is_float := true;
         Buffer.add_char buf (advance ());
         read_digits ()
       | _ -> ());
      let s = Buffer.contents buf in
      if !is_float
      then (
        try TFloat (float_of_string s, s) with
        | Failure _ -> Ast.error ~loc "invalid float literal: %s" s)
      else (
        try TInt (int_of_string s) with
        | Failure _ ->
          (try TFloat (float_of_string s, s) with
           | Failure _ -> Ast.error ~loc "integer literal out of range: %s" s)))
  in
  let read_ident () =
    let buf = Buffer.create 16 in
    let rec loop () =
      match peek () with
      | Some c when is_ident_char c ->
        Buffer.add_char buf (advance ());
        loop ()
      | _ -> ()
    in
    loop ();
    TIdent (Buffer.contents buf)
  in
  let tokens = ref [] in
  let rec loop () =
    skip_ws_and_comments ();
    let loc = cur_loc () in
    match peek () with
    | None -> tokens := { kind = TEof; loc } :: !tokens
    | Some c when is_digit c ->
      let k = read_number loc in
      tokens := { kind = k; loc } :: !tokens;
      loop ()
    | Some c when is_alpha c ->
      let k = read_ident () in
      tokens := { kind = k; loc } :: !tokens;
      loop ()
    | Some c ->
      let emit k n =
        for _ = 1 to n do
          ignore (advance ())
        done;
        tokens := { kind = k; loc } :: !tokens;
        loop ()
      in
      (match c, peek ~off:1 (), peek ~off:2 () with
       | '<', Some '<', Some '=' -> emit TShlEq 3
       | '>', Some '>', Some '=' -> emit TShrEq 3
       | '-', Some '>', _ -> emit TArrow 2
       | ':', Some ':', _ -> emit TColonColon 2
       | '.', Some '.', _ -> emit TDotDot 2
       | '=', Some '=', _ -> emit TEqEq 2
       | '!', Some '=', _ -> emit TNeq 2
       | '<', Some '=', _ -> emit TLe 2
       | '>', Some '=', _ -> emit TGe 2
       | '<', Some '<', _ -> emit TShl 2
       | '>', Some '>', _ -> emit TShr 2
       | '+', Some '=', _ -> emit TPlusEq 2
       | '-', Some '=', _ -> emit TMinusEq 2
       | '&', Some '=', _ -> emit TAmpEq 2
       | '|', Some '=', _ -> emit TPipeEq 2
       | '^', Some '=', _ -> emit TCaretEq 2
       | '{', _, _ -> emit TLBrace 1
       | '}', _, _ -> emit TRBrace 1
       | '(', _, _ -> emit TLParen 1
       | ')', _, _ -> emit TRParen 1
       | ';', _, _ -> emit TSemi 1
       | ':', _, _ -> emit TColon 1
       | ',', _, _ -> emit TComma 1
       | '.', _, _ -> emit TDot 1
       | '@', _, _ -> emit TAt 1
       | '=', _, _ -> emit TEq 1
       | '<', _, _ -> emit TLt 1
       | '>', _, _ -> emit TGt 1
       | '+', _, _ -> emit TPlus 1
       | '-', _, _ -> emit TMinus 1
       | '*', _, _ -> emit TStar 1
       | '/', _, _ -> emit TSlash 1
       | '%', _, _ -> emit TPercent 1
       | '&', _, _ -> emit TAmp 1
       | '|', _, _ -> emit TPipe 1
       | '^', _, _ -> emit TCaret 1
       | '~', _, _ -> emit TTilde 1
       | '!', _, _ -> emit TBang 1
       | _ -> Ast.error ~loc "unexpected character %C" c)
  in
  loop ();
  Array.of_list (List.rev !tokens)
;;
