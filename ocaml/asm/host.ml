(* Host-side helpers: port of tools/pe/host.py and tools/pe/profile.py. Programs
   and pin assignments become (addr, data) register writes. [Value_error] stands
   for Python's ValueError. Overrides use the same units as host.core_config,
   and one outside its register field is a [Value_error] with host.py's message:
   it is never masked into another pin or count. *)

exception Value_error of string

let value_error s = raise (Value_error s)

type profile =
  { pname : string
  ; ncores : int
  ; nbanks : int
  ; bank_words : int
  }

(* the 6x4 v0.2 tapeout (and the 8x4 fallback's geometry) *)
let tapeout = { pname = "fixed-bank-v1-2c2b8f"; ncores = 2; nbanks = 2; bank_words = 256 }

(* the 8x4 package: three cores and banks *)
let pkg3 = { pname = "fixed-bank-v1-3c3b8f"; ncores = 3; nbanks = 3; bank_words = 256 }
let full = { pname = "fixed-bank-v1-4c4b8f"; ncores = 4; nbanks = 4; bank_words = 256 }

type overrides =
  { out_pins : (int * int) option
  ; set_pins : (int * int) option
  ; side_pins : int option
  ; in_pins : int option
  ; shift_out : (bool * bool * int) option (* right, auto, threshold *)
  ; shift_in : (bool * bool * int) option
  ; clkdiv : int option
  }

let no_overrides =
  { out_pins = None
  ; set_pins = None
  ; side_pins = None
  ; in_pins = None
  ; shift_out = None
  ; shift_in = None
  ; clkdiv = None
  }
;;

type config =
  { clkdiv : Z.t
  ; pinctrl0 : Z.t
  ; pinctrl1 : Z.t
  ; shiftctrl : Z.t
  }

let z = Z.of_int
let core_reg c off = 0x400 + (0x20 * c) + off

(* clkdiv_fields: Invalid_argument is ValueError there *)
let clkdiv_for ~f_clk ~f_tick =
  let i, f =
    try Asm.clkdiv_fields (f_clk /. f_tick) with
    | Invalid_argument m -> value_error m
  in
  (i lsl 8) lor f
;;

let core_config (prog : Asm.program) (o : overrides) =
  let cfg k = Hashtbl.find_opt prog.config k in
  let pair ovr k =
    match ovr with
    | Some (a, b) -> z a, z b
    | None ->
      (match cfg k with
       | Some (Asm.Pair (a, b)) -> a, b
       | _ -> Z.zero, Z.zero)
  in
  let num ovr k =
    match ovr with
    | Some a -> z a
    | None ->
      (match cfg k with
       | Some (Asm.Num a) -> a
       | _ -> Z.zero)
  in
  let shift ovr k =
    match ovr with
    | Some (r, a, n) -> r, a, z n
    | None ->
      (match cfg k with
       | Some (Asm.Shift (r, a, n)) -> r, a, n
       | _ -> false, false, z 32)
  in
  let ( &. ) a m = Z.logand a (z m) in
  let ( <<. ) = Z.shift_left in
  let ( ||. ) = Z.logor in
  let bit b sh = if b then z (1 lsl sh) else Z.zero in
  let ob, oc = pair o.out_pins "out_pins" in
  let sb, scnt = pair o.set_pins "set_pins" in
  let sideb = num o.side_pins "side_pins" in
  let inb = num o.in_pins "in_pins" in
  let osr_right, autopull, pull_th = shift o.shift_out "shift_out" in
  let isr_right, autopush, push_th = shift o.shift_in "shift_in" in
  (* host._check_config, in its order: pin bases 0..31, the OUT count 0..32, the
     SET count 0..5, a shift threshold 1..32, CLKDIV a 16.8 value with INT >= 1 *)
  let within v lo hi = Z.geq v (z lo) && Z.leq v (z hi) in
  List.iter
    (fun (k, b, c, most) ->
       if not (within b 0 31 && within c 0 most)
       then
         value_error
           (Printf.sprintf
              "%s must be (base 0..31, count 0..%d), got (%s, %s)"
              k
              most
              (Z.to_string b)
              (Z.to_string c)))
    [ "out_pins", ob, oc, 32; "set_pins", sb, scnt, 5 ];
  List.iter
    (fun (k, b) ->
       if not (within b 0 31)
       then value_error (Printf.sprintf "%s must be a pin base 0..31, got %s" k (Z.to_string b)))
    [ "side_pins", sideb; "in_pins", inb ];
  List.iter
    (fun (k, (r, a, n)) ->
       if not (within n 1 32)
       then
         value_error
           (Printf.sprintf
              "%s must be (right, auto, threshold 1..32), got (%s, %s, %s)"
              k
              (Asm.py_bool r)
              (Asm.py_bool a)
              (Z.to_string n)))
    [ "shift_out", (osr_right, autopull, pull_th); "shift_in", (isr_right, autopush, push_th) ];
  (match o.clkdiv with
   | Some c when c < 0x100 || c > 0xFFFFFF ->
     value_error
       (Printf.sprintf
          "clkdiv must be a CLKDIV register value 0x100..0xFFFFFF (INT << 8 | FRAC; \
           host.clkdiv_for computes one), got %d"
          c)
   | _ -> ());
  let pinctrl0 =
    (ob &. 31) ||. ((oc &. 63) <<. 8) ||. ((sb &. 31) <<. 16) ||. ((scnt &. 7) <<. 24)
  in
  let pinctrl1 =
    (sideb &. 31)
    ||. (prog.side_count <<. 8)
    ||. z (prog.side_opt lsl 12)
    ||. z (prog.side_pindir lsl 13)
    ||. ((inb &. 31) <<. 16)
  in
  let shiftctrl =
    bit osr_right 0
    ||. bit isr_right 1
    ||. bit autopull 2
    ||. bit autopush 3
    ||. bit (cfg "fjoin" <> None) 4
    ||. ((pull_th &. 31) <<. 8)
    ||. ((push_th &. 31) <<. 16)
  in
  let clkdiv =
    match o.clkdiv with
    | Some c -> z c
    | None ->
      let i, f =
        match cfg "clkdiv" with
        | Some (Asm.Clk (i, f)) -> i, f
        | _ -> 1, 0
      in
      z ((i lsl 8) lor f)
  in
  { clkdiv; pinctrl0; pinctrl1; shiftctrl }
;;

(* [data]: indices of `.data` words, tables rather than jumps *)
let validate_image ?(data = []) core words base wrap profile =
  if core < 0 || core >= min profile.ncores profile.nbanks
  then value_error "core has no instruction bank in selected profile";
  if words = [] then value_error "program must not be empty";
  let lo = core * 256 in
  let hi = lo + profile.bank_words in
  if not (lo <= base && base < hi && base + List.length words <= hi)
  then value_error "program exceeds core's fixed instruction bank";
  if wrap < 0 || (Sys.int_size > 32 && Int64.shift_right_logical (Int64.of_int wrap) 32 <> 0L)
  then value_error "invalid wrap encoding";
  let bottom = wrap land 0xFFFF in
  let top = (wrap lsr 16) land 0xFFFF in
  if not (base <= bottom && bottom <= top && top < base + List.length words)
  then value_error "wrap must lie inside the loaded image";
  List.iteri
    (fun i w ->
       let op = (w lsr 27) land 31 in
       if (op = 0 || op = 13)
          && (not (List.mem i data))
          && not (lo <= w land 0x3FF && w land 0x3FF < hi)
       then value_error "JMP/CALL target leaves core's fixed instruction bank")
    words
;;

let relocate prog base =
  try Asm.relocate prog base with
  | Invalid_argument m -> value_error m
;;

let wrap_of (prog : Asm.program) base =
  (base + prog.wrap_bottom) lor ((base + Option.get prog.wrap_top) lsl 16)
;;

let load_program ?(profile = tapeout) ?base core (prog : Asm.program) o =
  if prog.words = [] then value_error "program must not be empty";
  let base =
    match base with
    | Some b -> b
    | None ->
      (match prog.origin with
       | Some b ->
         if Z.lt b Z.zero || Z.geq b (Z.of_int 1024)
         then value_error "relocation base must be in 0..1023"
         else Z.to_int b
       | None -> core * 256)
  in
  let words = relocate prog base in
  let wrap = wrap_of prog base in
  validate_image ~data:prog.data core words base wrap profile;
  let c = core_config prog o in
  let reg off = core_reg core off in
  List.mapi (fun i w -> z (base + i), Isa.z_of_u32 w) words
  @ [ z (reg 0), c.clkdiv
    ; z (reg 1), c.pinctrl0
    ; z (reg 2), c.pinctrl1
    ; z (reg 3), c.shiftctrl
    ; z (reg 4), z base
    ; z (reg 5), Isa.z_of_u32 wrap
    ]
;;

let start_writes ?(enabled_before = 0) mask =
  if mask < 0 || mask >= 16 || enabled_before < 0 || enabled_before >= 16
  then value_error "CTRL masks must fit the four enable bits";
  [ 0x801, enabled_before lor mask lor (mask lsl 8) ]
;;

let pin_owner_writes ?(profile = tapeout) owners =
  let lo = ref 0 in
  let hi = ref 0 in
  List.iter
    (fun (p, c) ->
       if p < 0 || p >= 32 then value_error "pin must be in 0..31";
       if c < 0 || c >= profile.ncores
       then value_error "pin owner does not exist in selected profile";
       if p < 16
       then lo := !lo lor (c lsl (2 * p))
       else hi := !hi lor (c lsl (2 * (p - 16))))
    owners;
  [ 0x805, !lo; 0x806, !hi ]
;;

(* spi_frame: one 1-bit transaction; reads get the dummy byte and 4*nread zeros *)
let spi_frame ?(words = []) ?(nread = 0) cmd addr =
  let b = Buffer.create 16 in
  Buffer.add_char b (Char.chr (cmd land 0xFF));
  Buffer.add_char b (Char.chr ((addr lsr 8) land 0xFF));
  Buffer.add_char b (Char.chr (addr land 0xFF));
  List.iter (fun w -> Buffer.add_int32_be b (Int32.of_int w)) words;
  if cmd land 1 = 1 then Buffer.add_string b (String.make (1 + (4 * nread)) '\000');
  Buffer.contents b
;;

(* coalesce: consecutive-address writes become (addr, words) bursts *)
let coalesce writes =
  List.fold_left
    (fun acc (a, d) ->
       match acc with
       | (b, ws) :: tl when b + List.length ws = a -> (b, ws @ [ d ]) :: tl
       | _ -> (a, [ d ]) :: acc)
    []
    writes
  |> List.rev
;;
