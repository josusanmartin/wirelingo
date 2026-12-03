(* Exact CPython 3.x Mersenne Twister (random.Random) seeded from an
   arbitrary-precision Z.t integer. All MT19937 word math uses Int64 masked to
   32 unsigned bits so native 64-bit OCaml and 32-bit js_of_ocaml agree bit for
   bit on every seed, including seeds exceeding 2^53 - 1 (e.g. 879826646236892377). *)

let m32 = 0xFFFFFFFFL
let ( &. ) = Int64.logand
let ( |. ) = Int64.logor
let ( ^. ) = Int64.logxor
let ( +. ) a b = Int64.add a b &. m32
let ( -. ) a b = Int64.sub a b &. m32
let ( *. ) a b = Int64.mul a b &. m32
let ( >>. ) = Int64.shift_right_logical
let ( <<. ) a n = Int64.shift_left a n &. m32

type t =
  { mt : int64 array
  ; mutable index : int
  }

(* Parse a seed string using Python's int(s, 0) rules, returning exact Z.t. *)
let seed_of_string raw =
  let s = String.trim raw in
  let n = String.length s in
  if n = 0 then invalid_arg "seed must not be empty";
  let neg, start =
    match s.[0] with
    | '-' -> true, 1
    | '+' -> false, 1
    | _ -> false, 0
  in
  let body = String.sub s start (n - start) in
  let blen = String.length body in
  if blen = 0 then invalid_arg ("invalid seed: " ^ raw);
  let strip_us str =
    let len = String.length str in
    let b = Buffer.create len in
    let prev_us = ref false in
    if len = 0 || str.[0] = '_' || str.[len - 1] = '_'
    then invalid_arg ("invalid seed: " ^ raw);
    for i = 0 to len - 1 do
      if str.[i] = '_'
      then (
        if !prev_us then invalid_arg ("invalid seed: " ^ raw);
        prev_us := true)
      else (
        prev_us := false;
        Buffer.add_char b str.[i])
    done;
    Buffer.contents b
  in
  let base, digits =
    if blen >= 2 && body.[0] = '0'
    then
      match Char.lowercase_ascii body.[1] with
      | 'x' -> 16, String.sub body 2 (blen - 2)
      | 'b' -> 2, String.sub body 2 (blen - 2)
      | 'o' -> 8, String.sub body 2 (blen - 2)
      | _ ->
        let d = strip_us body in
        if String.length d > 1 && String.exists (fun c -> c <> '0') d
        then invalid_arg ("leading zeros in decimal seed are not permitted: " ^ raw);
        10, body
    else 10, body
  in
  let digits =
    if base <> 10 && String.length digits > 0 && digits.[0] = '_'
    then String.sub digits 1 (String.length digits - 1)
    else digits
  in
  let clean = strip_us digits in
  let valid_digit c =
    match base with
    | 2 -> c = '0' || c = '1'
    | 8 -> c >= '0' && c <= '7'
    | 10 -> c >= '0' && c <= '9'
    | 16 ->
      (c >= '0' && c <= '9')
      || (c >= 'a' && c <= 'f')
      || (c >= 'A' && c <= 'F')
    | _ -> false
  in
  if clean = "" || not (String.for_all valid_digit clean)
  then invalid_arg ("invalid seed: " ^ raw);
  let z = Z.of_string_base base clean in
  if neg then Z.neg z else z
;;

(* Split |seed| into little-endian unsigned 32-bit chunks, matching CPython _randommodule.c *)
let key_of_z seed =
  let a = Z.abs seed in
  if Z.equal a Z.zero
  then [| 0L |]
  else (
    let mask32 = Z.pred (Z.shift_left Z.one 32) in
    let rec go v acc =
      if Z.equal v Z.zero
      then Array.of_list (List.rev acc)
      else (
        let chunk = Z.logand v mask32 in
        let lo = Z.to_int (Z.logand chunk (Z.of_int 0xFFFF)) in
        let hi = Z.to_int (Z.shift_right chunk 16) in
        let w = Int64.logor (Int64.shift_left (Int64.of_int hi) 16) (Int64.of_int lo) in
        go (Z.shift_right v 32) (w :: acc))
    in
    go a [])
;;

let of_z seed =
  let mt = Array.make 624 0L in
  mt.(0) <- 19650218L;
  for mti = 1 to 623 do
    let prev = mt.(mti - 1) in
    mt.(mti) <- (1812433253L *. (prev ^. (prev >>. 30))) +. Int64.of_int mti
  done;
  let init_key = key_of_z seed in
  let key_len = Array.length init_key in
  let i = ref 1 in
  let j = ref 0 in
  let k = max 624 key_len in
  for _ = 1 to k do
    let prev = mt.(!i - 1) in
    let x = (mt.(!i) ^. ((prev ^. (prev >>. 30)) *. 1664525L)) +. init_key.(!j) +. Int64.of_int !j in
    mt.(!i) <- x;
    incr i;
    incr j;
    if !i >= 624
    then (
      mt.(0) <- mt.(623);
      i := 1);
    if !j >= key_len then j := 0
  done;
  for _ = 1 to 623 do
    let prev = mt.(!i - 1) in
    let x = (mt.(!i) ^. ((prev ^. (prev >>. 30)) *. 1566083941L)) -. Int64.of_int !i in
    mt.(!i) <- x;
    incr i;
    if !i >= 624
    then (
      mt.(0) <- mt.(623);
      i := 1)
  done;
  mt.(0) <- 0x80000000L;
  { mt; index = 624 }
;;

let of_seed_string s = of_z (seed_of_string s)

let twist st =
  let mt = st.mt in
  let mag01 y = if y &. 1L <> 0L then 0x9908B0DFL else 0L in
  for kk = 0 to 623 do
    let y = (mt.(kk) &. 0x80000000L) |. (mt.((kk + 1) mod 624) &. 0x7FFFFFFFL) in
    mt.(kk) <- mt.((kk + 397) mod 624) ^. (y >>. 1) ^. mag01 y
  done;
  st.index <- 0
;;

let genrand_uint32 st =
  if st.index >= 624 then twist st;
  let y = st.mt.(st.index) in
  st.index <- st.index + 1;
  let y = y ^. (y >>. 11) in
  let y = y ^. ((y <<. 7) &. 0x9D2C5680L) in
  let y = y ^. ((y <<. 15) &. 0xEFC60000L) in
  let y = y ^. (y >>. 18) in
  y &. m32
;;

let getrandbits_int st k =
  if k < 0 || k > 30 then invalid_arg "getrandbits_int: k must be in 0..30";
  if k = 0
  then 0
  else Int64.to_int (genrand_uint32 st >>. (32 - k))
;;

let bit_length n =
  let rec go x acc = if x <= 0 then acc else go (x lsr 1) (acc + 1) in
  go n 0
;;

(* CPython Random._randbelow_with_getrandbits(n) *)
let randbelow st n =
  if n <= 0 then invalid_arg "randbelow: n must be positive";
  let k = bit_length n in
  let rec loop () =
    let r = getrandbits_int st k in
    if r < n then r else loop ()
  in
  loop ()
;;

let randrange ?start st stop =
  match start with
  | None -> randbelow st stop
  | Some lo ->
    let width = stop - lo in
    if width <= 0 then invalid_arg "empty range for randrange";
    lo + randbelow st width
;;
