(* Studio IDE, 3-Core Cycle-Accurate Logic Analyzer, and Draw-Your-Own-Protocol
   Pulse-Teach Lab APIs for js_of_ocaml.

   Backed directly by Wirelingo_asm, Wirelingo_sim, and Wirelingo_pulse —
   preserving 100% 32-bit int / Zarith parity with native OCaml and frozen silicon. *)

open Js_of_ocaml
open Wirelingo_asm
open Wirelingo_sim
open Wirelingo_pulse

(* ---- JSON serialization helpers (reusing Gate0's exact u32 conventions) ---- *)

let j_str = Gate0.j_str
let j_int = Gate0.j_int
let j_bool = Gate0.j_bool
let j_arr = Gate0.j_arr
let j_obj = Gate0.j_obj
let j_int_list = Gate0.j_int_list
let j_u32_hex = Gate0.j_u32_hex
let j_u32_num = Gate0.j_u32_num

(* These JSON fields are reused as simulation inputs and VCD timebases.
   Six significant digits can turn the largest legal 16.8 divider into 65536. *)
let j_float f =
  if Float.is_finite f then Printf.sprintf "%.17g" f else "null"
;;

let j_opt_int = function
  | None -> "null"
  | Some n -> j_int n
;;

(* ---- JS boundary helpers (accept both JSON strings and plain JS objects) ---- *)

let js_is_undef_or_null (v : Js.Unsafe.any) =
  let t = Js.to_string (Js.typeof v) in
  t = "undefined" || Js.Unsafe.strict_equals v (Js.Unsafe.inject Js.null)
;;

let json_parse_js (s : Js.js_string Js.t) : Js.Unsafe.any =
  Js.Unsafe.fun_call (Js.Unsafe.js_expr "JSON.parse") [| Js.Unsafe.inject s |]
;;

let parse_js_obj (v : Js.Unsafe.any) : Js.Unsafe.any =
  if js_is_undef_or_null v
  then Js.Unsafe.obj [||]
  else if Js.to_string (Js.typeof v) = "string"
  then json_parse_js (Obj.magic v : Js.js_string Js.t)
  else v
;;

let js_get (obj : Js.Unsafe.any) (key : string) : Js.Unsafe.any option =
  if js_is_undef_or_null obj
  then None
  else (
    let v = Js.Unsafe.get obj (Js.string key) in
    if js_is_undef_or_null v then None else Some v)
;;

let js_keys (obj : Js.Unsafe.any) : string list =
  if js_is_undef_or_null obj
  then []
  else (
    let fn = Js.Unsafe.js_expr "Object.keys" in
    let arr : Js.js_string Js.t Js.js_array Js.t = Js.Unsafe.fun_call fn [| obj |] in
    Array.to_list (Array.map Js.to_string (Js.to_array arr)))
;;

let js_array_list (v : Js.Unsafe.any) : Js.Unsafe.any list =
  let arr : Js.Unsafe.any Js.js_array Js.t = Obj.magic v in
  Array.to_list (Js.to_array arr)
;;

let js_to_string (v : Js.Unsafe.any) : string =
  if Js.to_string (Js.typeof v) = "string"
  then Js.to_string (Obj.magic v : Js.js_string Js.t)
  else (
    let fn = Js.Unsafe.js_expr "String" in
    Js.to_string (Js.Unsafe.fun_call fn [| v |]))
;;

let js_to_float (v : Js.Unsafe.any) : float =
  let fn = Js.Unsafe.js_expr "Number" in
  Js.float_of_number (Js.Unsafe.fun_call fn [| v |])
;;

let js_to_int (v : Js.Unsafe.any) : int = int_of_float (js_to_float v)

let js_to_bool (v : Js.Unsafe.any) : bool =
  Js.to_bool (Obj.magic v : bool Js.t)
;;

(* Lossless unsigned 32-bit parser from JS number or decimal/hex string *)
let js_to_u32 (v : Js.Unsafe.any) : int =
  let s = Pyre.strip (js_to_string v) in
  let z =
    try Z.of_string s with
    | Invalid_argument _ ->
      let f = js_to_float v in
      if Float.is_finite f
      then Z.of_float (Float.floor f)
      else Host.value_error (Printf.sprintf "invalid 32-bit value: '%s'" s)
  in
  Isa.u32_of_z z
;;

let js_opt_string obj key = Option.map js_to_string (js_get obj key)
let js_opt_int obj key = Option.map js_to_int (js_get obj key)
let js_opt_float obj key = Option.map js_to_float (js_get obj key)
let js_opt_bool obj key = Option.map js_to_bool (js_get obj key)

let js_int_list_of_field obj key =
  match js_get obj key with
  | None -> []
  | Some v -> List.map js_to_int (js_array_list v)
;;

let js_u32_list_of_field obj key =
  match js_get obj key with
  | None -> []
  | Some v -> List.map js_to_u32 (js_array_list v)
;;

let parse_defines_obj (v : Js.Unsafe.any) : (string * string) list =
  let obj = parse_js_obj v in
  List.filter_map
    (fun k ->
       match js_get obj k with
       | None -> None
       | Some vl -> Some (k, js_to_string vl))
    (js_keys obj)
;;

(* ---- Source line mapping & diagnostic helpers ---- *)

(* Mirrors Asm.assemble_all + Asm.assemble_block exactly to recover the 1-based
   source line number for every emitted instruction or .data/.word entry. *)
let extract_line_map (source : string) : int list =
  let lines = Pyre.splitlines source in
  let in_prog = ref false in
  let acc = ref [] in
  List.iteri
    (fun i raw ->
       let lineno = i + 1 in
       let head =
         match Pyre.search Asm.re_comment raw with
         | Some m -> String.sub raw 0 m.start
         | None -> raw
       in
       let line = Pyre.strip head in
       if Pyre.starts_with ~prefix:".program" line
       then in_prog := true
       else (
         if (not !in_prog) && line <> "" then in_prog := true;
         if !in_prog && line <> ""
         then (
           let cur = ref line in
           let cont = ref true in
           while !cont do
             match Pyre.match_ Asm.re_label !cur with
             | None -> cont := false
             | Some m -> cur := Option.get (Pyre.group m !cur 2)
           done;
           let rem = !cur in
           if rem <> ""
           then
             if rem.[0] = '.'
             then (
               if Pyre.starts_with ~prefix:".word" rem
                  || Pyre.starts_with ~prefix:".data" rem
               then acc := lineno :: !acc)
             else acc := lineno :: !acc)))
    lines;
  List.rev !acc
;;

let re_err_line = Pyre.compile "^line\\s+([0-9]+):\\s*(.*)$"

let parse_error_line (msg : string) : int option * string =
  match Pyre.match_ re_err_line msg with
  | Some m ->
    let ln = int_of_string_opt (Option.get (Pyre.group m msg 1)) in
    let rest = Option.get (Pyre.group m msg 2) in
    ln, if rest = "" then msg else rest
  | None -> None, msg
;;

let j_error ?core msg =
  let ln, clean = parse_error_line msg in
  let base = [ "line", j_opt_int ln; "msg", j_str clean; "raw", j_str msg ] in
  match core with
  | None -> j_obj base
  | Some c -> j_obj (("core", j_int c) :: base)
;;

let j_program_config (prog : Asm.program) =
  let cfg = Host.core_config prog Host.no_overrides in
  let clkdiv_i = Z.to_int cfg.clkdiv in
  let clkdiv_f = float_of_int clkdiv_i /. 256.0 in
  let find k = Hashtbl.find_opt prog.config k in
  let pair k =
    match find k with
    | Some (Asm.Pair (a, b)) -> Z.to_int a, Z.to_int b
    | _ -> 0, 0
  in
  let num k =
    match find k with
    | Some (Asm.Num a) -> Z.to_int a
    | _ -> 0
  in
  let shift k =
    match find k with
    | Some (Asm.Shift (r, a, n)) -> r, a, Z.to_int n
    | _ -> false, false, 32
  in
  let ob, oc = pair "out_pins" in
  let sb, sc = pair "set_pins" in
  let side_b = num "side_pins" in
  let in_b = num "in_pins" in
  let sor, soa, sot = shift "shift_out" in
  let sir, sia, sit = shift "shift_in" in
  j_obj
    [ "clkdiv", j_int clkdiv_i
    ; "clkdivFloat", j_float clkdiv_f
    ; "outPins", j_int_list [ ob; oc ]
    ; "setPins", j_int_list [ sb; sc ]
    ; "sidePins", j_int side_b
    ; "sideCount", j_int (Z.to_int prog.side_count)
    ; "sideOpt", j_bool (prog.side_opt <> 0)
    ; "sidePindir", j_bool (prog.side_pindir <> 0)
    ; "inPins", j_int in_b
    ; ( "shiftOut"
      , j_obj [ "right", j_bool sor; "auto", j_bool soa; "thresh", j_int sot ] )
    ; ( "shiftIn"
      , j_obj [ "right", j_bool sir; "auto", j_bool sia; "thresh", j_int sit ] )
    ; "fjoin", j_bool (find "fjoin" <> None)
    ; "pinctrl0", j_str (Isa.u32_hex8 (Isa.u32_of_z cfg.pinctrl0))
    ; "pinctrl1", j_str (Isa.u32_hex8 (Isa.u32_of_z cfg.pinctrl1))
    ; "shiftctrl", j_str (Isa.u32_hex8 (Isa.u32_of_z cfg.shiftctrl))
    ]
;;

let j_labels (tbl : (string, int) Hashtbl.t) =
  let pairs =
    Hashtbl.fold (fun k v acc -> (k, v) :: acc) tbl []
    |> List.sort (fun (k1, v1) (k2, v2) ->
      let c = compare v1 v2 in
      if c <> 0 then c else String.compare k1 k2)
  in
  j_obj (List.map (fun (k, v) -> k, j_int v) pairs)
;;

(* ---- 1. Studio Assembler API ---- *)

let assemble_studio_json ?(base = 0) source defines_js =
  try
    let defines = parse_defines_obj defines_js in
    let prog = Asm.assemble source ~defines in
    let word_count = List.length prog.words in
    let line_map = extract_line_map source in
    let line_map =
      if List.length line_map = word_count
      then line_map
      else List.init word_count (fun i -> i + 1)
    in
    let relocated =
      try Some (Asm.relocate prog base) with
      | Invalid_argument _ -> None
    in
    let listing =
      try Some (Asm.listing prog base) with
      | Invalid_argument _ -> None
    in
    let errors =
      if word_count > 256
      then
        [ j_obj
            [ "line", "null"
            ; "msg", j_str (Printf.sprintf "Program uses %d words, exceeding the 256-word per-core SRAM bank." word_count)
            ; "raw", j_str "program exceeds 256 words"
            ]
        ]
      else []
    in
    j_obj
      [ "ok", j_bool (word_count <= 256)
      ; "name", j_str prog.name
      ; "words", j_arr (List.map j_u32_hex prog.words)
      ; "wordsHex", j_arr (List.map j_u32_hex prog.words)
      ; "wordsU32", j_arr (List.map j_u32_num prog.words)
      ; ( "relocatedHex"
        , match relocated with
          | None -> "null"
          | Some ws -> j_arr (List.map j_u32_hex ws) )
      ; "lineMap", j_int_list line_map
      ; "labels", j_labels prog.labels
      ; "wordCount", j_int word_count
      ; "maxWords", j_int 256
      ; "wrapBottom", j_int prog.wrap_bottom
      ; "wrapTop", j_int (Option.value prog.wrap_top ~default:(max 0 (word_count - 1)))
      ; "data", j_int_list prog.data
      ; "config", j_program_config prog
      ; ( "listing"
        , match listing with
          | None -> "null"
          | Some s -> j_str s )
      ; "errors", j_arr errors
      ]
  with
  | Asm.Asm_error msg
  | Host.Value_error msg
  | Asm.Crash msg
  | Invalid_argument msg ->
    j_obj
      [ "ok", j_bool false
      ; "name", j_str ""
      ; "words", "[]"
      ; "wordsHex", "[]"
      ; "wordsU32", "[]"
      ; "relocatedHex", "null"
      ; "lineMap", "[]"
      ; "labels", "{}"
      ; "wordCount", j_int 0
      ; "maxWords", j_int 256
      ; "config", "null"
      ; "listing", "null"
      ; "errors", j_arr [ j_error msg ]
      ]
;;

(* ---- 2. Multi-Core 3-Core Cycle-Accurate Logic Analyzer Simulator ---- *)

type pin_ref =
  | P_uo of int (* 0..6 *)
  | P_ui of int (* 0..4 *)
  | P_uio of int (* 0..7 *)
  | P_v of int (* 0..7 *)

let parse_pin_ref s =
  let s = String.lowercase_ascii (Pyre.strip s) in
  let parse_idx prefix max_v ctor =
    if Pyre.starts_with ~prefix s
    then (
      let rest = String.sub s (String.length prefix) (String.length s - String.length prefix) in
      match int_of_string_opt rest with
      | Some n when n >= 0 && n <= max_v -> Some (ctor n)
      | _ -> None)
    else None
  in
  match parse_idx "uo" 6 (fun i -> P_uo i) with
  | Some _ as r -> r
  | None ->
    (match parse_idx "uio" 7 (fun i -> P_uio i) with
     | Some _ as r -> r
     | None ->
       (match parse_idx "ui" 4 (fun i -> P_ui i) with
        | Some _ as r -> r
        | None ->
          (match parse_idx "v" 7 (fun i -> P_v i) with
           | Some _ as r -> r
           | None ->
             (match parse_idx "p" 31 (fun i -> i) with
              | Some p when p <= 7 -> Some (P_uio p)
              | Some p when p >= 8 && p <= 14 -> Some (P_uo (p - 8))
              | Some p when p >= 16 && p <= 20 -> Some (P_ui (p - 16))
              | Some p when p >= 24 && p <= 31 -> Some (P_v (p - 24))
              | _ -> None))))
;;

type stim_event =
  { ev_cycle : int
  ; ev_ui_mask : int option
  ; ev_ui_bit : (int * int) option
  ; ev_uio_mask : (int * int) option (* value, oe *)
  ; ev_uio_bit : (int * int * int) option (* bit, val, oe *)
  }

let parse_stimulus obj =
  match js_get obj "stimulus" with
  | None -> []
  | Some v ->
    js_array_list v
    |> List.filter_map (fun item ->
      match js_opt_int item "cycle" with
      | None -> None
      | Some cyc ->
        let ev_ui_mask = js_opt_int item "ui" in
        let ev_ui_bit =
          match js_opt_int item "uiBit", js_opt_int item "val" with
          | Some b, Some vl when b >= 0 && b <= 4 -> Some (b, vl land 1)
          | _ -> None
        in
        let ev_uio_mask =
          match js_opt_int item "uio", js_opt_int item "uioOe" with
          | Some vl, Some oe -> Some (vl land 0xFF, oe land 0xFF)
          | Some vl, None -> Some (vl land 0xFF, 0xFF)
          | _ -> None
        in
        let ev_uio_bit =
          match js_opt_int item "uioBit", js_opt_int item "val" with
          | Some b, Some vl when b >= 0 && b <= 7 ->
            let oe = Option.value (js_opt_int item "oe") ~default:1 in
            Some (b, vl land 1, oe land 1)
          | _ -> None
        in
        Some { ev_cycle = cyc; ev_ui_mask; ev_ui_bit; ev_uio_mask; ev_uio_bit })
    |> List.sort (fun a b -> compare a.ev_cycle b.ev_cycle)
;;

let clock_number key value =
  let kind = Js.to_string (Js.typeof value) in
  if kind <> "number" && kind <> "string" then invalid_arg (key ^ " must be numeric");
  let f = js_to_float value in
  if not (Float.is_finite f) then invalid_arg (key ^ " must be finite");
  f
;;

let divider_override ov =
  let ratio key value =
    let f = clock_number key value in
    if f < 1. then invalid_arg (key ^ " must be at least 1");
    let i, fr = Asm.clkdiv_fields f in
    (i lsl 8) lor fr
  in
  match js_get ov "clkdivReg" with
  | Some value ->
    let f = clock_number "clkdivReg" value in
    if f < 256. || f > 16777215. || Float.trunc f <> f
    then invalid_arg "clkdivReg must be an integer in 0x100..0xFFFFFF";
    Some (int_of_float f)
  | None ->
    (match js_get ov "clkdivFloat" with
     | Some value -> Some (ratio "clkdivFloat" value)
     | None -> Option.map (ratio "clkdiv") (js_get ov "clkdiv"))
;;

let parse_overrides obj : Host.overrides =
  match js_get obj "overrides" with
  | None -> Host.no_overrides
  | Some ov ->
    let pair k =
      match js_get ov k with
      | None -> None
      | Some v ->
        (match js_array_list v with
         | [ a; b ] -> Some (js_to_int a, js_to_int b)
         | _ -> None)
    in
    let shift k =
      match js_get ov k with
      | None -> None
      | Some v ->
        let r = Option.value (js_opt_bool v "right") ~default:false in
        let a = Option.value (js_opt_bool v "auto") ~default:false in
        let t = Option.value (js_opt_int v "thresh") ~default:32 in
        Some (r, a, t)
    in
    { Host.out_pins = pair "outPins"
    ; set_pins = pair "setPins"
    ; side_pins = js_opt_int ov "sidePins"
    ; in_pins = js_opt_int ov "inPins"
    ; shift_out = shift "shiftOut"
    ; shift_in = shift "shiftIn"
    ; clkdiv = divider_override ov
    }
;;

let parse_crc_config item =
  match js_get item "crc" with
  | None -> None
  | Some cc ->
    let poly =
      match js_get cc "poly" with
      | Some v -> js_to_u32 v
      | None -> 0
    in
    let width = max 1 (min 32 (Option.value (js_opt_int cc "width") ~default:8)) in
    let in_tap = if Option.value (js_opt_bool cc "inTap") ~default:false then 1 else 0 in
    let out_tap = if Option.value (js_opt_bool cc "outTap") ~default:false then 1 else 0 in
    let init_v =
      match js_get cc "init" with
      | Some v -> js_to_u32 v
      | None -> 0
    in
    let wm1 = width - 1 in
    let poly_lo = poly land 0xFFFF in
    let poly_hi = (poly lsr 16) land 0xFFFF in
    let crcctrl =
      poly_lo
      lor ((wm1 land 0xF) lsl 16)
      lor (in_tap lsl 20)
      lor (out_tap lsl 21)
      lor (((wm1 lsr 4) land 1) lsl 23)
    in
    Some (crcctrl, poly_hi, init_v)
;;

(* Host.load_program validates the image and emits its nonempty IMEM region
   first, using .origin when present. Display and export that same address. *)
let image_base = function
  | (addr, _) :: _ -> addr
  | [] -> Host.value_error "empty host load"
;;

type core_buf =
  { cb_pc : Buffer.t
  ; cb_r0 : Buffer.t
  ; cb_r1 : Buffer.t
  ; cb_r2 : Buffer.t
  ; cb_r3 : Buffer.t
  ; cb_crc : Buffer.t
  ; cb_tx : Buffer.t
  ; cb_rx : Buffer.t
  ; cb_halted : Buffer.t
  ; cb_fault : Buffer.t
  ; cb_stalled : Buffer.t
  }

let make_core_buf () =
  { cb_pc = Buffer.create 4096
  ; cb_r0 = Buffer.create 4096
  ; cb_r1 = Buffer.create 4096
  ; cb_r2 = Buffer.create 4096
  ; cb_r3 = Buffer.create 4096
  ; cb_crc = Buffer.create 4096
  ; cb_tx = Buffer.create 2048
  ; cb_rx = Buffer.create 2048
  ; cb_halted = Buffer.create 2048
  ; cb_fault = Buffer.create 2048
  ; cb_stalled = Buffer.create 2048
  }
;;

let add_csv_int b first v =
  if not first then Buffer.add_char b ',';
  Buffer.add_string b (string_of_int v)
;;

let add_csv_u32 b first v =
  if not first then Buffer.add_char b ',';
  Buffer.add_string b (Isa.u32_to_string v)
;;

let simulate_multi_core_json (spec_js : Js.Unsafe.any) : string =
  try
    let spec = parse_js_obj spec_js in
    let max_cycles =
      max 1 (min 25000 (Option.value (js_opt_int spec "maxCycles") ~default:1000))
    in
    let default_stride =
      if max_cycles <= 6000 then 1 else max 1 ((max_cycles + 3999) / 4000)
    in
    let stride =
      max 1 (min 64 (Option.value (js_opt_int spec "sampleStride") ~default:default_stride))
    in
    let clock_mhz =
      match js_get spec "clockMhz" with
      | None -> 50.
      | Some value ->
        let f = clock_number "clockMhz" value in
        if f <= 0. then invalid_arg "clockMhz must be positive";
        f
    in
    let pull_ups = Option.value (js_opt_int spec "pullUps") ~default:0 land 0xFF in
    let od_mask = Option.value (js_opt_int spec "odMask") ~default:0 land 0xFF in
    let sync_bypass = Option.value (js_opt_int spec "syncBypass") ~default:0 in
    let pin_out_init =
      match js_get spec "pinOutInit" with
      | Some v -> js_to_u32 v
      | None -> 0
    in
    let pin_oe_init =
      match js_get spec "pinOeInit" with
      | Some v -> js_to_u32 v
      | None -> 0
    in
    let pin_owners =
      match js_get spec "pinOwners" with
      | None -> []
      | Some po ->
        List.filter_map
          (fun k ->
             match int_of_string_opt k, js_opt_int po k with
             | Some p, Some c -> Some (p, c)
             | _ -> None)
          (js_keys po)
    in
    let wires =
      match js_get spec "wires" with
      | None -> []
      | Some w ->
        js_array_list w
        |> List.filter_map (fun item ->
          match js_opt_string item "from", js_opt_string item "to" with
          | Some f, Some t ->
            (match parse_pin_ref f, parse_pin_ref t with
             | Some pf, Some pt -> Some (pf, pt)
             | _ -> None)
          | _ -> None)
    in
    let uio_ties =
      match js_get spec "uioTies" with
      | None -> []
      | Some ut ->
        js_array_list ut
        |> List.filter_map (fun grp ->
          let pins =
            List.filter (fun p -> p >= 0 && p <= 7) (List.map js_to_int (js_array_list grp))
          in
          if List.length pins >= 2 then Some pins else None)
    in
    let stimulus = parse_stimulus spec in

    (* Parse and assemble cores 0..2 *)
    let core_specs_arr = Array.make 3 None in
    let errors = ref [] in
    (match js_get spec "cores" with
     | None -> ()
     | Some cs ->
       List.iteri
         (fun idx item ->
            let id = Option.value (js_opt_int item "id") ~default:idx in
            if id >= 0 && id < 3
            then (
              let enabled = Option.value (js_opt_bool item "enabled") ~default:true in
              let source = Option.value (js_opt_string item "source") ~default:"" in
              let stripped = Pyre.strip source in
              if enabled && stripped <> ""
              then (
                let defines =
                  match js_get item "defines" with
                  | Some d -> parse_defines_obj d
                  | None -> []
                in
                try
                  let prog = Asm.assemble source ~defines in
                  let ov = parse_overrides item in
                  let writes =
                    Host.load_program ~profile:Host.pkg3 id prog ov
                    |> List.map (fun (a, d) -> Z.to_int a, Isa.u32_of_z d)
                  in
                  let line_map = extract_line_map source in
                  let line_map =
                    if List.length line_map = List.length prog.words
                    then line_map
                    else List.init (List.length prog.words) (fun i -> i + 1)
                  in
                  let init_regs =
                    match js_get item "initRegs" with
                    | None -> []
                    | Some ir ->
                      List.filter_map
                        (fun (k, ridx) ->
                           match js_opt_int ir k with
                           | Some vl -> Some (ridx, vl land 0xFFFF)
                           | None -> None)
                        [ "r0", 0; "r1", 1; "r2", 2; "r3", 3 ]
                  in
                  let crc_cfg = parse_crc_config item in
                  let tx_fifo = js_u32_list_of_field item "txFifo" in
                  core_specs_arr.(id) <-
                    Some (prog, writes, line_map, init_regs, crc_cfg, tx_fifo)
                with
                | Asm.Asm_error msg
                | Host.Value_error msg
                | Asm.Crash msg
                | Invalid_argument msg ->
                  errors := j_error ~core:id msg :: !errors)))
         (js_array_list cs));

    if !errors <> []
    then
      j_obj [ "ok", j_bool false; "errors", j_arr (List.rev !errors) ]
    else (
      let mh = Modelhost.create ~bank_words:256 ~fifo_depth:8 ~ncores:3 ~nbanks:3 () in
      mh.pull_up <- pull_ups;

      (* Global chip setup *)
      Modelhost.write mh Chip.a_ctrl 0x00070000;
      Modelhost.write mh Chip.a_fclr 0xFF;
      Modelhost.write mh Chip.a_syncbyp sync_bypass;
      Modelhost.apply mh (Host.pin_owner_writes ~profile:Host.pkg3 pin_owners);
      (* Set release levels before switching the pads to open drain (§2). *)
      Modelhost.write mh Chip.a_pout pin_out_init;
      Modelhost.write mh Chip.a_od od_mask;
      Modelhost.write mh Chip.a_poe pin_oe_init;
      Modelhost.write mh Chip.a_linecfg 0;

      let start_mask = ref 0 in
      let tx_queues = Array.make 3 [] in
      let total_words = ref 0 in
      for c = 0 to 2 do
        match core_specs_arr.(c) with
        | None -> ()
        | Some (prog, writes, _, init_regs, crc_cfg, tx_fifo) ->
          start_mask := !start_mask lor (1 lsl c);
          total_words := !total_words + List.length prog.words;
          Modelhost.apply mh writes;
          List.iter
            (fun (ridx, vl) ->
               Modelhost.write mh (Chip.core_base + (Chip.core_stride * c) + Chip.c_r0 + ridx) vl)
            init_regs;
          (match crc_cfg with
           | None -> ()
           | Some (crcctrl, poly_hi, init_v) ->
             Modelhost.write mh (Chip.core_base + (Chip.core_stride * c) + Chip.c_crcctrl) crcctrl;
             Modelhost.write mh (Chip.core_base + (Chip.core_stride * c) + Chip.c_poly_hi) poly_hi;
             Modelhost.write mh (Chip.core_base + (Chip.core_stride * c) + Chip.c_crc) init_v);
          let cap = if mh.chip.cores.(c).fjoin <> 0 then 16 else 8 in
          let rec load_upfront k = function
            | [] -> []
            | x :: xs when k < cap ->
              Modelhost.push mh c x;
              load_upfront (k + 1) xs
            | rem -> rem
          in
          tx_queues.(c) <- load_upfront 0 tx_fifo
      done;

      (* Track external pin state *)
      let ext_ui = ref 0 in
      let ext_uio = ref 0 in
      let ext_uio_oe = ref 0 in
      let stim_rem = ref stimulus in

      let apply_stim cyc =
        let rec loop () =
          match !stim_rem with
          | ev :: tl when ev.ev_cycle <= cyc ->
            (match ev.ev_ui_mask with
             | Some m -> ext_ui := m land 0x1F
             | None -> ());
            (match ev.ev_ui_bit with
             | Some (b, vl) ->
               ext_ui := (!ext_ui land lnot (1 lsl b)) lor ((vl land 1) lsl b)
             | None -> ());
            (match ev.ev_uio_mask with
             | Some (vl, oe) ->
               ext_uio := vl land 0xFF;
               ext_uio_oe := oe land 0xFF
             | None -> ());
            (match ev.ev_uio_bit with
             | Some (b, vl, oe) ->
               ext_uio := (!ext_uio land lnot (1 lsl b)) lor ((vl land 1) lsl b);
               ext_uio_oe := (!ext_uio_oe land lnot (1 lsl b)) lor ((oe land 1) lsl b)
             | None -> ());
            stim_rem := tl;
            loop ()
          | _ -> ()
        in
        loop ()
      in

      let resolve_bus () =
        let uo, uio_out, uio_oe = Chip.outputs mh.chip in
        let eff_out, _ = Chip.eff_pins mh.chip in
        let vpins = (eff_out lsr 24) land 0xFF in
        (* Resolve each uio bit individually first *)
        let uio_res = Array.make 8 0 in
        for i = 0 to 7 do
          let c = (uio_oe lsr i) land 1 in
          let e = (!ext_uio_oe lsr i) land 1 in
          let b =
            if c = 1 && e = 1
            then ((uio_out lsr i) land 1) land ((!ext_uio lsr i) land 1)
            else if c = 1
            then (uio_out lsr i) land 1
            else if e = 1
            then (!ext_uio lsr i) land 1
            else (pull_ups lsr i) land 1
          in
          uio_res.(i) <- b
        done;
        (* Resolve wired-AND uio tie groups (e.g. open-drain I2C SDA/SCL between two cores) *)
        List.iter
          (fun grp ->
             let any_driven = ref false in
             let any_low = ref false in
             let any_pull = ref false in
             List.iter
               (fun p ->
                  let c = (uio_oe lsr p) land 1 in
                  let e = (!ext_uio_oe lsr p) land 1 in
                  if c = 1
                  then (
                    any_driven := true;
                    if (uio_out lsr p) land 1 = 0 then any_low := true);
                  if e = 1
                  then (
                    any_driven := true;
                    if (!ext_uio lsr p) land 1 = 0 then any_low := true);
                  if (pull_ups lsr p) land 1 = 1 then any_pull := true)
               grp;
             let resolved =
               if !any_low then 0
               else if !any_driven then 1
               else if !any_pull then 1
               else 0
             in
             List.iter (fun p -> uio_res.(p) <- resolved) grp)
          uio_ties;
        let uio_in = ref 0 in
        for i = 0 to 7 do
          uio_in := !uio_in lor (uio_res.(i) lsl i)
        done;
        (* Apply board wires (e.g. uo0 -> ui0 loopback) *)
        let ui_in = ref (!ext_ui land 0x1F) in
        List.iter
          (fun (src, dst) ->
             let bit =
               match src with
               | P_uo k -> (uo lsr k) land 1
               | P_v k -> (vpins lsr k) land 1
               | P_uio k -> (!uio_in lsr k) land 1
               | P_ui k -> (!ui_in lsr k) land 1
             in
             match dst with
             | P_ui k -> ui_in := (!ui_in land lnot (1 lsl k)) lor (bit lsl k)
             | P_uio k -> uio_in := (!uio_in land lnot (1 lsl k)) lor (bit lsl k)
             | _ -> ())
          wires;
        !ui_in, !uio_in
      in

      (* Apply cycle-0 stimulus before starting so idle levels propagate cleanly *)
      apply_stim 0;
      let ui0, uio0 = resolve_bus () in
      Chip.step
        mh.chip
        ~ui_in:ui0
        ~uio_in:uio0
        ~we:true
        ~addr:Chip.a_ctrl
        ~wdata:(!start_mask lor (!start_mask lsl 8))
        ~commit:false
        ~snap:false
        ~cancel:false
        ~ui_mid:None
        ~uio_mid:None;
      let ui1, uio1 = resolve_bus () in
      Chip.step
        mh.chip
        ~ui_in:ui1
        ~uio_in:uio1
        ~we:false
        ~addr:0
        ~wdata:0
        ~commit:false
        ~snap:false
        ~cancel:false
        ~ui_mid:None
        ~uio_mid:None;

      (* Waveform channel buffers *)
      let b_cycle = Buffer.create 4096 in
      let b_uo = Buffer.create 4096 in
      let b_uio_out = Buffer.create 4096 in
      let b_uio_oe = Buffer.create 4096 in
      let b_uio_in = Buffer.create 4096 in
      let b_ui = Buffer.create 4096 in
      let b_vpins = Buffer.create 4096 in
      let b_flags = Buffer.create 4096 in
      let b_irq = Buffer.create 2048 in
      let core_bufs = Array.init 3 (fun _ -> make_core_buf ()) in
      let sample_count = ref 0 in

      for cyc = 0 to max_cycles - 1 do
        apply_stim cyc;
        let exec_pc0 = mh.chip.cores.(0).pc in
        let exec_pc1 = mh.chip.cores.(1).pc in
        let exec_pc2 = mh.chip.cores.(2).pc in
        let ui_in, uio_in = resolve_bus () in
        (* Optional lazy TX FIFO refill if > capacity words were queued *)
        let feed_core = ref (-1) in
        let feed_word = ref 0 in
        for c = 0 to 2 do
          if !feed_core < 0
          then
            match tx_queues.(c) with
            | w :: rest ->
              (* Joining adds a second stage. A host push still needs room
                 in the first stage at the start of the clock (§4.4). *)
              if List.length mh.chip.cores.(c).txf < mh.chip.fifo_depth
              then (
                feed_core := c;
                feed_word := w;
                tx_queues.(c) <- rest)
            | [] -> ()
        done;
        let we, addr, wdata =
          if !feed_core >= 0
          then true, Chip.core_base + (Chip.core_stride * !feed_core) + Chip.c_fifo, !feed_word
          else false, 0, 0
        in
        Chip.step
          mh.chip
          ~ui_in
          ~uio_in
          ~we
          ~addr
          ~wdata
          ~commit:false
          ~snap:false
          ~cancel:false
          ~ui_mid:None
          ~uio_mid:None;
        if cyc mod stride = 0
        then (
          let first = !sample_count = 0 in
          incr sample_count;
          let uo, uio_out, uio_oe = Chip.outputs mh.chip in
          let eff_out, _ = Chip.eff_pins mh.chip in
          let vpins = (eff_out lsr 24) land 0xFF in
          let ui_post, uio_post = resolve_bus () in
          let flags = mh.chip.flags land 0xFF in
          let irq = if flags <> 0 then 1 else 0 in
          add_csv_int b_cycle first cyc;
          add_csv_int b_uo first uo;
          add_csv_int b_uio_out first uio_out;
          add_csv_int b_uio_oe first uio_oe;
          add_csv_int b_uio_in first uio_post;
          add_csv_int b_ui first ui_post;
          add_csv_int b_vpins first vpins;
          add_csv_int b_flags first flags;
          add_csv_int b_irq first irq;
          let exec_pcs = [| exec_pc0; exec_pc1; exec_pc2 |] in
          for c = 0 to 2 do
            let core = mh.chip.cores.(c) in
            let cb = core_bufs.(c) in
            add_csv_int cb.cb_pc first exec_pcs.(c);
            add_csv_int cb.cb_r0 first core.r.(0);
            add_csv_int cb.cb_r1 first core.r.(1);
            add_csv_int cb.cb_r2 first core.r.(2);
            add_csv_int cb.cb_r3 first core.r.(3);
            add_csv_u32 cb.cb_crc first core.crc;
            add_csv_int cb.cb_tx first (List.length core.txf);
            add_csv_int cb.cb_rx first (List.length core.rxf);
            add_csv_int cb.cb_halted first core.halted;
            add_csv_int cb.cb_fault first core.fault;
            add_csv_int cb.cb_stalled first core.stalled
          done)
      done;

      let wrap_arr b = "[" ^ Buffer.contents b ^ "]" in
      let cores_json =
        List.init 3 (fun c ->
          let core = mh.chip.cores.(c) in
          let cb = core_bufs.(c) in
          (* A result snapshot must not clock any core past max_cycles.
             In joined mode this queue holds TX words, invisible to host reads. *)
          let rx_words = if core.fjoin = 0 then core.rxf else [] in
          let enabled, name, base, word_count, line_map, labels_j =
            match core_specs_arr.(c) with
            | None -> false, "", c * 256, 0, [], "{}"
            | Some (prog, writes, lm, _, _, _) ->
              true, prog.name, image_base writes, List.length prog.words, lm, j_labels prog.labels
          in
          j_obj
            [ "id", j_int c
            ; "enabled", j_bool enabled
            ; "name", j_str name
            ; "base", j_int base
            ; "wordCount", j_int word_count
            ; "maxWords", j_int 256
            ; "lineMap", j_int_list line_map
            ; "labels", labels_j
            ; "pc", wrap_arr cb.cb_pc
            ; "r0", wrap_arr cb.cb_r0
            ; "r1", wrap_arr cb.cb_r1
            ; "r2", wrap_arr cb.cb_r2
            ; "r3", wrap_arr cb.cb_r3
            ; "crc", wrap_arr cb.cb_crc
            ; "txCount", wrap_arr cb.cb_tx
            ; "rxCount", wrap_arr cb.cb_rx
            ; "halted", wrap_arr cb.cb_halted
            ; "fault", wrap_arr cb.cb_fault
            ; "stalled", wrap_arr cb.cb_stalled
            ; "rxFifo", j_arr (List.map j_u32_hex rx_words)
            ; "rxFifoU32", j_arr (List.map j_u32_num rx_words)
            ; ( "finalState"
              , j_obj
                  [ "pc", j_int core.pc
                  ; "r0", j_int core.r.(0)
                  ; "r1", j_int core.r.(1)
                  ; "r2", j_int core.r.(2)
                  ; "r3", j_int core.r.(3)
                  ; "crcHex", j_u32_hex core.crc
                  ; "isrHex", j_u32_hex core.isr
                  ; "osrHex", j_u32_hex core.osr
                  ; "ticks", j_int core.ticks
                  ; "z", j_int core.z
                  ; "c", j_int core.c
                  ; "t", j_int core.t
                  ; "halted", j_int core.halted
                  ; "fault", j_int core.fault
                  ; "stalled", j_int core.stalled
                  ] )
            ])
      in
      let active_cores =
        List.filter (fun c -> core_specs_arr.(c) <> None) [ 0; 1; 2 ]
      in
      j_obj
        [ "ok", j_bool true
        ; ( "summary"
          , j_obj
              [ "cyclesRun", j_int max_cycles
              ; "sampleCount", j_int !sample_count
              ; "sampleStride", j_int stride
              ; "clockMhz", j_float clock_mhz
              ; "activeCores", j_int_list active_cores
              ; "totalWords", j_int !total_words
              ] )
        ; ( "samples"
          , j_obj
              [ "cycle", wrap_arr b_cycle
              ; "uo", wrap_arr b_uo
              ; "uioOut", wrap_arr b_uio_out
              ; "uioOe", wrap_arr b_uio_oe
              ; "uioIn", wrap_arr b_uio_in
              ; "ui", wrap_arr b_ui
              ; "vpins", wrap_arr b_vpins
              ; "flags", wrap_arr b_flags
              ; "irq", wrap_arr b_irq
              ] )
        ; "cores", j_arr cores_json
        ; "errors", "[]"
        ])
  with
  | Asm.Asm_error msg
  | Host.Value_error msg
  | Asm.Crash msg
  | Invalid_argument msg ->
    j_obj [ "ok", j_bool false; "errors", j_arr [ j_error msg ] ]
;;

(* Validated Host SPI Register-Write Exporter (exact same Host.load_program +
   pin_owner_writes + chip setup as simulate_multi_core_json). *)
let export_host_writes_json (spec_js : Js.Unsafe.any) : string =
  try
    let spec = parse_js_obj spec_js in
    let od_mask = Option.value (js_opt_int spec "odMask") ~default:0 land 0xFF in
    let sync_bypass = Option.value (js_opt_int spec "syncBypass") ~default:0 in
    let pin_out_init =
      match js_get spec "pinOutInit" with
      | Some v -> js_to_u32 v
      | None -> 0
    in
    let pin_oe_init =
      match js_get spec "pinOeInit" with
      | Some v -> js_to_u32 v
      | None -> 0
    in
    let pin_owners =
      match js_get spec "pinOwners" with
      | None -> []
      | Some po ->
        List.filter_map
          (fun k ->
             match int_of_string_opt k, js_opt_int po k with
             | Some p, Some c -> Some (p, c)
             | _ -> None)
          (js_keys po)
    in
    let j_write addr data label =
      j_obj
        [ "addr", j_int addr
        ; "addrHex", j_str (Printf.sprintf "0x%03x" addr)
        ; "dataHex", j_str ("0x" ^ Isa.u32_hex8 data)
        ; "dataU32", j_u32_num data
        ; "label", j_str label
        ]
    in
    let pown_writes = Host.pin_owner_writes ~profile:Host.pkg3 pin_owners in
    let pown_lo =
      match List.assoc_opt 0x805 pown_writes with
      | Some v -> v
      | None -> 0
    in
    let pown_hi =
      match List.assoc_opt 0x806 pown_writes with
      | Some v -> v
      | None -> 0
    in
    let core_specs_arr = Array.make 3 None in
    let errors = ref [] in
    (match js_get spec "cores" with
     | None -> ()
     | Some cs ->
       List.iteri
         (fun idx item ->
            let id = Option.value (js_opt_int item "id") ~default:idx in
            if id >= 0 && id < 3
            then (
              let enabled = Option.value (js_opt_bool item "enabled") ~default:true in
              let source = Option.value (js_opt_string item "source") ~default:"" in
              let stripped = Pyre.strip source in
              if enabled && stripped <> ""
              then (
                let defines =
                  match js_get item "defines" with
                  | Some d -> parse_defines_obj d
                  | None -> []
                in
                try
                  let prog = Asm.assemble source ~defines in
                  let ov = parse_overrides item in
                  let load_writes =
                    Host.load_program ~profile:Host.pkg3 id prog ov
                    |> List.map (fun (a, d) -> Z.to_int a, Isa.u32_of_z d)
                  in
                  let init_regs =
                    match js_get item "initRegs" with
                    | None -> []
                    | Some ir ->
                      List.filter_map
                        (fun (k, ridx) ->
                           match js_opt_int ir k with
                           | Some vl -> Some (ridx, vl land 0xFFFF)
                           | None -> None)
                        [ "r0", 0; "r1", 1; "r2", 2; "r3", 3 ]
                  in
                  let crc_cfg = parse_crc_config item in
                  let tx_fifo = js_u32_list_of_field item "txFifo" in
                  core_specs_arr.(id) <- Some (prog, load_writes, init_regs, crc_cfg, tx_fifo)
                with
                | Asm.Asm_error msg
                | Host.Value_error msg
                | Asm.Crash msg
                | Invalid_argument msg ->
                  errors := j_error ~core:id msg :: !errors)))
         (js_array_list cs));
    if !errors <> []
    then j_obj [ "ok", j_bool false; "errors", j_arr (List.rev !errors) ]
    else (
      let start_mask = ref 0 in
      let total_words = ref 0 in
      let active_cores = ref [] in
      let global_list =
        [ Chip.a_ctrl, 0x00070000, "CTRL (disable cores & clear FIFOs)"
        ; Chip.a_fclr, 0xFF, "FCLR (clear global flags F0..F7)"
        ; Chip.a_syncbyp, sync_bypass, "SYNC_BYPASS"
        ; Chip.a_pown_lo, pown_lo, "PIN_OWNER_LO (pins 0..15)"
        ; Chip.a_pown_hi, pown_hi, "PIN_OWNER_HI (pins 16..31)"
        ; Chip.a_pout, pin_out_init, "PIN_OUT (initial output levels)"
        ; Chip.a_od, od_mask, "OD_MASK (open-drain uio0..7)"
        ; Chip.a_poe, pin_oe_init, "PIN_OE (initial output enables)"
        ; Chip.a_linecfg, 0, "LINECFG"
        ]
      in
      let flat_writes = ref (List.map (fun (a, d, l) -> j_write a d l) global_list) in
      let core_entries = ref [] in
      for c = 0 to 2 do
        match core_specs_arr.(c) with
        | None -> ()
        | Some (prog, load_writes, init_regs, crc_cfg, tx_fifo) ->
          let nwords = List.length prog.words in
          let base = image_base load_writes in
          start_mask := !start_mask lor (1 lsl c);
          total_words := !total_words + nwords;
          active_cores := c :: !active_cores;
          let rec split_at k acc = function
            | xs when k <= 0 -> List.rev acc, xs
            | [] -> List.rev acc, []
            | x :: xs -> split_at (k - 1) (x :: acc) xs
          in
          let imem_writes, cfg_raw = split_at nwords [] load_writes in
          let words_hex = List.map (fun (_, d) -> j_u32_hex d) imem_writes in
          let cfg_names = [| "CLKDIV"; "PINCTRL0"; "PINCTRL1"; "SHIFTCTRL"; "ENTRY"; "WRAP" |] in
          let cfg_writes =
            List.mapi
              (fun i (a, d) ->
                 let nm = if i < Array.length cfg_names then cfg_names.(i) else "REG" in
                 a, d, Printf.sprintf "Core %d %s" c nm)
              cfg_raw
          in
          let init_writes =
            List.map
              (fun (ridx, vl) ->
                 ( Chip.core_base + (Chip.core_stride * c) + Chip.c_r0 + ridx
                 , vl
                 , Printf.sprintf "Core %d R%d" c ridx ))
              init_regs
            @
            match crc_cfg with
            | None -> []
            | Some (crcctrl, poly_hi, init_v) ->
              [ Chip.core_base + (Chip.core_stride * c) + Chip.c_crcctrl, crcctrl, Printf.sprintf "Core %d CRCCTRL" c
              ; Chip.core_base + (Chip.core_stride * c) + Chip.c_poly_hi, poly_hi, Printf.sprintf "Core %d POLY_HI" c
              ; Chip.core_base + (Chip.core_stride * c) + Chip.c_crc, init_v, Printf.sprintf "Core %d CRC init" c
              ]
          in
          let cap = if Hashtbl.find_opt prog.config "fjoin" <> None then 16 else 8 in
          let upfront, lazy_rem = split_at cap [] tx_fifo in
          let fifo_addr = Chip.core_base + (Chip.core_stride * c) + Chip.c_fifo in
          List.iteri
            (fun i (a, d) ->
               flat_writes := !flat_writes @ [ j_write a d (Printf.sprintf "Core %d IMEM+%d" c i) ])
            imem_writes;
          List.iter (fun (a, d, l) -> flat_writes := !flat_writes @ [ j_write a d l ]) cfg_writes;
          List.iter (fun (a, d, l) -> flat_writes := !flat_writes @ [ j_write a d l ]) init_writes;
          List.iteri
            (fun i w ->
               flat_writes := !flat_writes @ [ j_write fifo_addr w (Printf.sprintf "Core %d TX_FIFO[%d]" c i) ])
            upfront;
          core_entries :=
            !core_entries
            @ [ j_obj
                  [ "id", j_int c
                  ; "name", j_str prog.name
                  ; "base", j_int base
                  ; "wordCount", j_int nwords
                  ; "wordsHex", j_arr words_hex
                  ; "configWrites", j_arr (List.map (fun (a, d, l) -> j_write a d l) cfg_writes)
                  ; "initWrites", j_arr (List.map (fun (a, d, l) -> j_write a d l) init_writes)
                  ; "fifoAddr", j_int fifo_addr
                  ; "fifoAddrHex", j_str (Printf.sprintf "0x%03x" fifo_addr)
                  ; "txFifoUpfrontHex", j_arr (List.map (fun w -> j_str ("0x" ^ Isa.u32_hex8 w)) upfront)
                  ; "txFifoLazyHex", j_arr (List.map (fun w -> j_str ("0x" ^ Isa.u32_hex8 w)) lazy_rem)
                  ]
              ]
      done;
      if !start_mask = 0 || !total_words = 0
      then
        j_obj
          [ "ok", j_bool false
          ; "errors", j_arr [ j_error "No enabled core has assembled instructions to export." ]
          ]
      else (
        let start_val = !start_mask lor (!start_mask lsl 8) in
        let start_w = j_write Chip.a_ctrl start_val "CTRL (restart & enable active cores)" in
        flat_writes := !flat_writes @ [ start_w ];
        j_obj
          [ "ok", j_bool true
          ; "startMask", j_int !start_mask
          ; "totalWords", j_int !total_words
          ; "activeCores", j_int_list (List.rev !active_cores)
          ; "globalWrites", j_arr (List.map (fun (a, d, l) -> j_write a d l) global_list)
          ; "cores", j_arr !core_entries
          ; "startWrite", start_w
          ; "writes", j_arr !flat_writes
          ; "errors", "[]"
          ]))
  with
  | Asm.Asm_error msg
  | Host.Value_error msg
  | Asm.Crash msg
  | Invalid_argument msg ->
    j_obj [ "ok", j_bool false; "errors", j_arr [ j_error msg ] ]
;;

(* ---- 3. Draw-Your-Own-Protocol Pulse-Teach Lab API ---- *)

let teach_custom_pulses_json (pulses_js : Js.Unsafe.any) : string =
  try
    let spec = parse_js_obj pulses_js in
    let request = js_int_list_of_field spec "request" in
    let reply = js_int_list_of_field spec "reply" in
    let turnaround = Option.value (js_opt_int spec "turnaround") ~default:60 in
    let tolerance =
      max 0 (min 15 (Option.value (js_opt_int spec "tolerance") ~default:2))
    in
    let max_cycles =
      max 1000 (min 250_000 (Option.value (js_opt_int spec "maxCycles") ~default:100_000))
    in
    if request = [] then Host.value_error "request pulse list must not be empty";
    if reply = [] then Host.value_error "reply pulse list must not be empty";
    if List.length request > 15
    then Host.value_error "request supports up to 8 high pulses (15 intervals) in a 256-word bank";
    if List.length reply > 15
    then Host.value_error "reply supports up to 8 high pulses (15 intervals)";

    let ex = { Pulse_teach.request; turnaround; reply } in
    (* Early bounds validation before running Core 0 capture *)
    ignore (Pulse_teach.assembly ~tolerance ex);

    let capture = Pulse_teach.teach_on_chip ~max_cycles ex in
    let compiled = Pulse_teach.compile_exchange ~tolerance capture.learned in
    let mh = Pulse_teach.create_loaded_chip compiled in

    let req = capture.learned.request in
    let outside_cases =
      List.mapi
        (fun idx w ->
           let lo_pat = List.mapi (fun i v -> if i = idx then max 4 (w - (tolerance + 1)) else v) req in
           let hi_pat = List.mapi (fun i v -> if i = idx then w + (tolerance + 1) else v) req in
           [ Printf.sprintf "outside_%d_-1" idx, lo_pat, false
           ; Printf.sprintf "outside_%d_+1" idx, hi_pat, false
           ])
        req
      |> List.flatten
    in
    let trunc_case =
      if List.length req >= 3 then [ "truncated", [ List.hd req ], false ] else []
    in
    let extra_case =
      let ta = capture.learned.turnaround in
      if ta >= 20
      then (
        let gap = min 18 (max 3 ((ta - 14) / 2)) in
        [ "extra_pulse", req @ [ gap; 24 ], false ])
      else []
    in
    let cases =
      [ "exact", req, true ]
      @ outside_cases
      @ trunc_case
      @ extra_case
      @ [ "lower_limit", List.map (fun v -> v - tolerance) req, true
        ; "upper_limit", List.map (fun v -> v + tolerance) req, true
        ; "recovered", req, true
        ]
    in
    let trials =
      List.map
        (fun (label, pattern, expect_reply) ->
           Pulse_teach.run_trial_on_mh
             ~max_cycles
             ~mh
             ~ex:capture.learned
             ~tolerance
             ~label
             ~pattern
             ~expect_reply
             ())
        cases
    in
    let count pred = List.length (List.filter pred trials) in
    let valid_passed = count (fun t -> t.expect_reply && t.passed) in
    let valid_total = count (fun t -> t.expect_reply) in
    let invalid_passed = count (fun t -> (not t.expect_reply) && t.passed) in
    let invalid_total = count (fun t -> not t.expect_reply) in
    let windows_json =
      List.mapi
        (fun idx w ->
           j_obj
             [ "index", j_int idx
             ; "level", j_str (if idx mod 2 = 0 then "HIGH" else "LOW")
             ; "nominal", j_int w
             ; "min", j_int (w - tolerance)
             ; "max", j_int (w + tolerance)
             ])
        capture.learned.request
    in
    let req_cap = La.channel_edges capture.capture 0 in
    let rep_cap = La.channel_edges capture.capture 1 in
    let line_map = extract_line_map compiled.source in
    j_obj
      [ "ok", j_bool true
      ; "tolerance", j_int tolerance
      ; "learned", Gate0.j_exchange capture.learned
      ; "acceptanceWindows", j_arr windows_json
      ; "rawWordsHex", j_arr (List.map j_u32_hex capture.raw_words)
      ; "captureEndTick", Int64.to_string capture.capture.end_tick
      ; "captureCycles", j_int capture.cycles_used
      ; "captureTruncated", j_bool capture.truncated
      ; "captureRequestEdges", Gate0.j_capture_edges req_cap
      ; "captureReplyEdges", Gate0.j_capture_edges rep_cap
      ; "pasm", j_str compiled.source
      ; "lineMap", j_int_list line_map
      ; "assemblySha256", j_str compiled.sha256
      ; "wordCount", j_int compiled.code_words
      ; "maxWords", j_int compiled.bank_words
      ; "quietTicks", j_int compiled.quiet_ticks
      ; "requestGapTicks", j_int compiled.request_gap_ticks
      ; "wordsHex", j_arr (List.map j_u32_hex compiled.program.words)
      ; "relocatedWordsHex", j_arr (List.map j_u32_hex compiled.relocated_words)
      ; "trials", j_arr (List.map Gate0.j_trial trials)
      ; "validPassed", j_int valid_passed
      ; "validTotal", j_int valid_total
      ; "invalidPassed", j_int invalid_passed
      ; "invalidTotal", j_int invalid_total
      ]
  with
    | Host.Value_error msg | Asm.Asm_error msg | Invalid_argument msg ->
    j_obj [ "ok", j_bool false; "message", j_str msg ]
;;

(* ---- 4. Wirelingo Protocol DSL (.wld / wlcc) Compiler API ---- *)

module Dsl = Wirelingo_dsl

let re_budget_actual =
  Pyre.compile "actual \\[([0-9]+),\\s*([0-9]+)\\] ticks"
;;

let parse_int_defines_obj ~unsigned (v : Js.Unsafe.any) : (string * int) list =
  if js_is_undef_or_null v
  then []
  else if Js.to_string (Js.typeof v) = "string" && Pyre.strip (js_to_string v) = ""
  then []
  else (
    let obj = parse_js_obj v in
    List.filter_map
      (fun k ->
         match js_get obj k with
         | None -> None
         | Some vl ->
           let s = Pyre.strip (js_to_string vl) in
           (match Dsl.Lexer.parse_integer s with
            | Some (n, unsigned_input) ->
              if unsigned_input then unsigned := k :: !unsigned;
              Some (k, n)
            | None -> Dsl.Ast.error "define '%s' must be an integer, got '%s'" k s))
      (js_keys obj))
;;

(* JSON numbers are exact through 2^53 - 1 in the browser. Preserve the
   decimal digits of larger clock counts instead of rounding a bound. *)
let j_count n =
  let text = Int64.to_string n in
  if n > 9_007_199_254_740_991L then j_str text else text
;;

let j_budget_summary (bs : Dsl.Ir.budget_summary) =
  let from_s =
    Printf.sprintf "%s.%s" (fst bs.bs_from) (Dsl.Ir.format_phase (snd bs.bs_from))
  in
  let to_s =
    Printf.sprintf "%s.%s" (fst bs.bs_to) (Dsl.Ir.format_phase (snd bs.bs_to))
  in
  let detail =
    Printf.sprintf
      "%s -> %s : [%Ld, %Ld] ticks ([%Ld, %Ld] clk) req %s"
      from_s
      to_s
      bs.bs_min_ticks
      bs.bs_max_ticks
      bs.bs_min_clk
      bs.bs_max_clk
      bs.bs_req
  in
  j_obj
    [ "name", j_str bs.bs_name
    ; "ok", j_bool bs.bs_passed
    ; "detail", j_str detail
    ; "minTicks", j_count bs.bs_min_ticks
    ; "maxTicks", j_count bs.bs_max_ticks
    ; "minClk", j_count bs.bs_min_clk
    ; "maxClk", j_count bs.bs_max_clk
    ; "req", j_str bs.bs_req
    ; "from", j_str from_s
    ; "to", j_str to_s
    ]
;;

let collect_driven_pins (ir : Dsl.Ir.program) : int list =
  let tbl = Hashtbl.create 8 in
  let add p = if p >= 0 && p <= 31 then Hashtbl.replace tbl p () in
  (match ir.out_pins with
   | Some (base, cnt) ->
     for i = 0 to cnt - 1 do
       add ((base + i) mod 32)
     done
   | None -> ());
  (match ir.set_pins with
   | Some (base, cnt) ->
     for i = 0 to cnt - 1 do
       add ((base + i) mod 32)
     done
   | None -> ());
  (* The host programs SIDE_BASE=0 when no side_pins directive is given.
     Optional side-set with no enabled instruction does not own a pad. *)
  if ir.side_count > 0 && Array.exists (fun (ins : Dsl.Ir.instr) -> ins.side <> None) ir.instrs
  then (
    let base = Option.value ir.side_pins ~default:0 in
    for i = 0 to ir.side_count - 1 do
      add ((base + i) mod 32)
    done);
  Array.iter
    (fun (ins : Dsl.Ir.instr) ->
       match ins.op with
       | Dsl.Ir.IPin (p, _) -> add p
       | _ -> ())
    ir.instrs;
  Hashtbl.fold (fun p () acc -> p :: acc) tbl [] |> List.sort compare
;;

let first_line_of s =
  match String.index_opt s '\n' with
  | Some i -> String.sub s 0 i
  | None -> s
;;

(* Best-effort per-budget breakdown when full compile fails during @budget verification. *)
let diagnose_failed_budgets ~defines ~unsigned_defines ~core_override source : string * string list =
  try
    let ast = Dsl.Parser.parse ~file:"<studio.wld>" source in
    let env = Dsl.Sema.check_program ~defines ~unsigned_defines ~core_override ast in
    let ir = Dsl.Codegen.lower env ast in
    let items =
      List.mapi
        (fun idx (bloc, b) ->
           let bname =
             match b.Dsl.Ast.b_name with
             | Some n -> n
             | None -> Printf.sprintf "budget_%d" idx
           in
           let from_s =
             Printf.sprintf
               "%s.%s"
               (fst b.Dsl.Ast.b_from)
               (Dsl.Ir.format_phase (snd b.Dsl.Ast.b_from))
           in
           let to_s =
             Printf.sprintf
               "%s.%s"
               (fst b.Dsl.Ast.b_to)
               (Dsl.Ir.format_phase (snd b.Dsl.Ast.b_to))
           in
           try
             match Dsl.Timing.verify ~env ir [ bloc, b ] with
             | [ bs ] -> j_budget_summary bs
             | _ ->
               j_obj
                 [ "name", j_str bname
                 ; "ok", j_bool false
                 ; "detail", j_str "budget verification returned no result"
                 ; "minTicks", "null"
                 ; "maxTicks", "null"
                 ; "from", j_str from_s
                 ; "to", j_str to_s
                 ]
           with
           | Dsl.Ast.Dsl_error (_, emsg) ->
             let mn, mx =
               match Pyre.search re_budget_actual emsg with
               | Some m ->
                 ( Int64.of_string_opt (Option.get (Pyre.group m emsg 1))
                 , Int64.of_string_opt (Option.get (Pyre.group m emsg 2)) )
               | None -> None, None
             in
             j_obj
               [ "name", j_str bname
               ; "ok", j_bool false
               ; "detail", j_str (first_line_of emsg)
               ; "minTicks", Option.fold ~none:"null" ~some:j_count mn
               ; "maxTicks", Option.fold ~none:"null" ~some:j_count mx
               ; "from", j_str from_s
               ; "to", j_str to_s
               ])
        ast.budgets
    in
    ir.name, items
  with
  | _ -> "", []
;;

let compile_wld_json (source : string) (defines_js : Js.Unsafe.any) (core_js : Js.Unsafe.any) : string =
  let defines_opt = ref [] in
  let unsigned = ref [] in
  let core_opt = ref None in
  try
    let defines = parse_int_defines_obj ~unsigned defines_js in
    defines_opt := defines;
    let core_override =
      if js_is_undef_or_null core_js
      then None
      else (
        let c = js_to_int core_js in
        if c < 0 || c > 3
        then Dsl.Ast.error "core index must be 0..3, got %d" c;
        Some c)
    in
    core_opt := core_override;
    let compiled =
      Dsl.Compiler.compile_string
        ~file:"<studio.wld>"
        ~defines
        ~unsigned_defines:!unsigned
        ~core_override
        source
    in
    let placement = Dsl.Ir.compute_placement compiled.ir in
    let relocated_words = Asm.relocate compiled.asm_prog placement.base in
    let word_count = List.length relocated_words in
    let cert_json_opt, cert_kind_s, cert_lean_ok, cert_budget, cert_err =
      try
        let cert = Dsl.Compiler.emit_cert compiled in
        ( Some (Dsl.Cert.to_json cert)
        , Dsl.Cert.cert_kind_to_string cert.cert_kind
        , cert.lean_check_cert_ok
        , cert.budget_name
        , cert.lean_check_cert_error )
      with
      | Dsl.Ast.Dsl_error (_, emsg) -> None, "", false, "", Some emsg
      | Failure emsg | Invalid_argument emsg -> None, "", false, "", Some emsg
      | exn ->
        None, "", false, "", Some ("certificate emitter failed: " ^ Printexc.to_string exn)
    in
    let regs_json =
      List.map
        (fun (nm, r) -> j_obj [ "name", j_str nm; "reg", j_str (Printf.sprintf "r%d" r) ])
        compiled.ir.reg_map
    in
    let driven_pins = collect_driven_pins compiled.ir in
    j_obj
      [ "ok", j_bool (word_count <= 256)
      ; "protocol", j_str compiled.ir.name
      ; "pasm", j_str compiled.pasm
      ; "baseAddress", j_int placement.base
      ; "words", j_arr (List.map j_u32_hex relocated_words)
      ; "wordsHex", j_arr (List.map j_u32_hex relocated_words)
      ; "wordsU32", j_arr (List.map j_u32_num relocated_words)
      ; "rawWordsHex", j_arr (List.map j_u32_hex compiled.asm_prog.words)
      ; "wordCount", j_int word_count
      ; "maxWords", j_int 256
      ; "clkMhz", j_float (compiled.ir.clk_hz /. 1e6)
      ; "divInt", j_int compiled.ir.div_int
      ; "divFrac", j_int compiled.ir.div_frac
      ; "tickNs", j_float compiled.ir.tick_ns
      ; "core", j_int compiled.ir.core
      ; "registers", j_arr regs_json
      ; "drivenPins", j_int_list driven_pins
      ; ( "crc"
        , match Dsl.Ir.crc_config compiled.ir with
          | None -> "null"
          | Some (poly, width, in_tap, out_tap) ->
            j_obj
              [ "poly", j_u32_num poly
              ; "width", j_int width
              ; "inTap", j_bool in_tap
              ; "outTap", j_bool out_tap
              ] )
      ; "crcNeedsConfig", j_bool (compiled.ir.crc_meta = None && compiled.ir.crc_taps <> (false, false))
      ; "budgets", j_arr (List.map j_budget_summary compiled.budgets)
      ; ( "certJson"
        , match cert_json_opt with
          | None -> "null"
          | Some s -> j_str s )
      ; "certKind", j_str cert_kind_s
      ; "certLeanOk", j_bool cert_lean_ok
      ; "certBudget", j_str cert_budget
      ; ( "certError"
        , match cert_err with
          | None -> "null"
          | Some s -> j_str s )
      ; "errors", "[]"
      ]
  with
  | Dsl.Ast.Dsl_error (loc_opt, msg) ->
    let ln = Option.map (fun (l : Dsl.Ast.loc) -> l.line) loc_opt in
    let col = Option.map (fun (l : Dsl.Ast.loc) -> l.col) loc_opt in
    let proto_name, diag_budgets =
      diagnose_failed_budgets ~defines:!defines_opt ~unsigned_defines:!unsigned ~core_override:!core_opt source
    in
    j_obj
      [ "ok", j_bool false
      ; "protocol", j_str proto_name
      ; "pasm", j_str ""
      ; "baseAddress", j_int 0
      ; "words", "[]"
      ; "wordsHex", "[]"
      ; "wordsU32", "[]"
      ; "rawWordsHex", "[]"
      ; "wordCount", j_int 0
      ; "maxWords", j_int 256
      ; "budgets", j_arr diag_budgets
      ; "certJson", "null"
      ; "certKind", j_str ""
      ; "certLeanOk", j_bool false
      ; "certBudget", j_str ""
      ; "certError", "null"
      ; "drivenPins", "[]"
      ; ( "errors"
        , j_arr
            [ j_obj
                [ "line", j_opt_int ln
                ; "col", j_opt_int col
                ; "msg", j_str msg
                ; "raw", j_str (Dsl.Ast.format_error loc_opt msg)
                ]
            ] )
      ]
  | Asm.Asm_error msg
  | Host.Value_error msg
  | Asm.Crash msg
  | Invalid_argument msg
  | Failure msg ->
    j_obj
      [ "ok", j_bool false
      ; "protocol", j_str ""
      ; "pasm", j_str ""
      ; "baseAddress", j_int 0
      ; "words", "[]"
      ; "wordsHex", "[]"
      ; "wordsU32", "[]"
      ; "rawWordsHex", "[]"
      ; "wordCount", j_int 0
      ; "maxWords", j_int 256
      ; "budgets", "[]"
      ; "certJson", "null"
      ; "certKind", j_str ""
      ; "certLeanOk", j_bool false
      ; "certBudget", j_str ""
      ; "certError", "null"
      ; "drivenPins", "[]"
      ; "errors", j_arr [ j_error msg ]
      ]
  | exn ->
    j_obj
      [ "ok", j_bool false
      ; "protocol", j_str ""
      ; "pasm", j_str ""
      ; "baseAddress", j_int 0
      ; "words", "[]"
      ; "wordsHex", "[]"
      ; "wordsU32", "[]"
      ; "rawWordsHex", "[]"
      ; "wordCount", j_int 0
      ; "maxWords", j_int 256
      ; "budgets", "[]"
      ; "certJson", "null"
      ; "certKind", j_str ""
      ; "certLeanOk", j_bool false
      ; "certBudget", j_str ""
      ; "certError", "null"
      ; "drivenPins", "[]"
      ; "errors", j_arr [ j_error (Printexc.to_string exn) ]
      ]
;;
