(* Pure-OCaml arbitrary-precision non-negative rationals for exact physical
   timing checks (dependency-free and safe on both 64-bit native and 32-bit
   js_of_ocaml integers). *)

module Nat = struct
  (* Base 10_000 (4 decimal digits per limb), little-endian, no trailing zeros.
     Max limb product + carry + accumulator is 9999*9999 + 9999 + 9999 = 99_999_999 < 2^27,
     so intermediate arithmetic never overflows 31-bit signed ints in js_of_ocaml. *)
  type t = int array

  let base = 10_000
  let zero : t = [||]
  let one : t = [| 1 |]

  let normalize (a : t) : t =
    let len = ref (Array.length a) in
    while !len > 0 && a.(!len - 1) = 0 do
      decr len
    done;
    if !len = Array.length a then a else Array.sub a 0 !len
  ;;

  let is_zero a = Array.length a = 0

  let of_int n =
    if n < 0 then invalid_arg "Rat.Nat.of_int: negative";
    if n = 0
    then zero
    else (
      let rec loop acc x =
        if x = 0 then acc else loop ((x mod base) :: acc) (x / base)
      in
      Array.of_list (List.rev (loop [] n)))
  ;;

  let of_int64 n =
    if n < 0L then invalid_arg "Rat.Nat.of_int64: negative";
    if n = 0L
    then zero
    else (
      let base64 = Int64.of_int base in
      let rec loop acc x =
        if x = 0L
        then acc
        else (
          let rem = Int64.to_int (Int64.rem x base64) in
          loop (rem :: acc) (Int64.div x base64))
      in
      Array.of_list (List.rev (loop [] n)))
  ;;

  let to_int_opt a =
    let len = Array.length a in
    let rec loop i acc =
      if i < 0
      then Some acc
      else if acc > (max_int - a.(i)) / base
      then None
      else loop (i - 1) ((acc * base) + a.(i))
    in
    loop (len - 1) 0
  ;;

  let compare a b =
    let la = Array.length a in
    let lb = Array.length b in
    if la <> lb
    then Stdlib.compare la lb
    else (
      let rec loop i =
        if i < 0
        then 0
        else if a.(i) <> b.(i)
        then Stdlib.compare a.(i) b.(i)
        else loop (i - 1)
      in
      loop (la - 1))
  ;;

  let add a b =
    let la = Array.length a in
    let lb = Array.length b in
    let n = max la lb in
    if n = 0
    then zero
    else (
      let out = Array.make (n + 1) 0 in
      let carry = ref 0 in
      for i = 0 to n - 1 do
        let da = if i < la then a.(i) else 0 in
        let db = if i < lb then b.(i) else 0 in
        let s = da + db + !carry in
        out.(i) <- s mod base;
        carry := s / base
      done;
      out.(n) <- !carry;
      normalize out)
  ;;

  let mul_small a k =
    if k < 0 || k >= base then invalid_arg "Rat.Nat.mul_small: out of range";
    let la = Array.length a in
    if la = 0 || k = 0
    then zero
    else if k = 1
    then Array.copy a
    else (
      let out = Array.make (la + 1) 0 in
      let carry = ref 0 in
      for i = 0 to la - 1 do
        let p = (a.(i) * k) + !carry in
        out.(i) <- p mod base;
        carry := p / base
      done;
      out.(la) <- !carry;
      normalize out)
  ;;

  let mul a b =
    let la = Array.length a in
    let lb = Array.length b in
    if la = 0 || lb = 0
    then zero
    else (
      let out = Array.make (la + lb) 0 in
      for i = 0 to la - 1 do
        let ai = a.(i) in
        if ai <> 0
        then (
          let carry = ref 0 in
          for j = 0 to lb - 1 do
            let p = (ai * b.(j)) + out.(i + j) + !carry in
            out.(i + j) <- p mod base;
            carry := p / base
          done;
          let k = ref (i + lb) in
          while !carry > 0 do
            let s = out.(!k) + !carry in
            out.(!k) <- s mod base;
            carry := s / base;
            incr k
          done)
      done;
      normalize out)
  ;;

  let pow10 k =
    if k < 0 then invalid_arg "Rat.Nat.pow10: negative";
    let limbs = k / 4 in
    let top =
      match k mod 4 with
      | 0 -> 1
      | 1 -> 10
      | 2 -> 100
      | _ -> 1000
    in
    let out = Array.make (limbs + 1) 0 in
    out.(limbs) <- top;
    out
  ;;

  let to_string a =
    let len = Array.length a in
    if len = 0
    then "0"
    else (
      let buf = Buffer.create (len * 4) in
      Buffer.add_string buf (string_of_int a.(len - 1));
      for i = len - 2 downto 0 do
        Printf.bprintf buf "%04d" a.(i)
      done;
      Buffer.contents buf)
  ;;

  let to_float a =
    let acc = ref 0.0 in
    let fb = float_of_int base in
    for i = Array.length a - 1 downto 0 do
      acc := (!acc *. fb) +. float_of_int a.(i)
    done;
    !acc
  ;;
end

type t =
  { num : Nat.t
  ; den : Nat.t
  }

let make num den =
  if Nat.is_zero den then invalid_arg "Rat.make: zero denominator";
  if Nat.is_zero num then { num = Nat.zero; den = Nat.one } else { num; den }
;;

let zero = { num = Nat.zero; den = Nat.one }
let one = { num = Nat.one; den = Nat.one }
let of_nat n = { num = n; den = Nat.one }
let of_int n = of_nat (Nat.of_int n)
let of_int64 n = of_nat (Nat.of_int64 n)
let is_zero r = Nat.is_zero r.num

let compare a b =
  Nat.compare (Nat.mul a.num b.den) (Nat.mul b.num a.den)
;;

let equal a b = compare a b = 0
let le a b = compare a b <= 0
let ge a b = compare a b >= 0

let add a b =
  make (Nat.add (Nat.mul a.num b.den) (Nat.mul b.num a.den)) (Nat.mul a.den b.den)
;;

let mul a b = make (Nat.mul a.num b.num) (Nat.mul a.den b.den)

let div a b =
  if Nat.is_zero b.num then invalid_arg "Rat.div: division by zero";
  make (Nat.mul a.num b.den) (Nat.mul a.den b.num)
;;

let scale_pow10 r k =
  if k = 0 || Nat.is_zero r.num
  then r
  else if k > 0
  then make (Nat.mul r.num (Nat.pow10 k)) r.den
  else make r.num (Nat.mul r.den (Nat.pow10 (-k)))
;;

(* Parse a non-negative decimal literal (e.g. "50", "12.5", "29999980", "1.5e-3")
   into an exact rational with zero floating-point rounding. *)
let of_decimal_string raw =
  let s = String.trim raw in
  let len = String.length s in
  if len = 0 then invalid_arg "Rat.of_decimal_string: empty";
  let i = ref 0 in
  if s.[0] = '+' then incr i;
  let num = ref Nat.zero in
  let seen_dot = ref false in
  let frac_digits = ref 0 in
  let any_digit = ref false in
  let stop = ref false in
  while !i < len && not !stop do
    match s.[!i] with
    | '0' .. '9' as c ->
      let d = Char.code c - Char.code '0' in
      num := Nat.add (Nat.mul_small !num 10) (Nat.of_int d);
      if !seen_dot then incr frac_digits;
      any_digit := true;
      incr i
    | '_' -> incr i
    | '.' when not !seen_dot ->
      seen_dot := true;
      incr i
    | 'e' | 'E' -> stop := true
    | _ -> invalid_arg ("Rat.of_decimal_string: invalid literal " ^ raw)
  done;
  if not !any_digit then invalid_arg ("Rat.of_decimal_string: no digits in " ^ raw);
  let exp_val = ref 0 in
  if !i < len && (s.[!i] = 'e' || s.[!i] = 'E')
  then (
    incr i;
    let sign = ref 1 in
    if !i < len && s.[!i] = '-'
    then (
      sign := -1;
      incr i)
    else if !i < len && s.[!i] = '+'
    then incr i;
    let e_digits = ref 0 in
    while !i < len do
      match s.[!i] with
      | '0' .. '9' as c ->
        exp_val := (!exp_val * 10) + (Char.code c - Char.code '0');
        incr e_digits;
        incr i
      | '_' -> incr i
      | _ -> invalid_arg ("Rat.of_decimal_string: invalid exponent in " ^ raw)
    done;
    if !e_digits = 0 then invalid_arg ("Rat.of_decimal_string: empty exponent in " ^ raw);
    exp_val := !sign * !exp_val);
  scale_pow10 (of_nat !num) (!exp_val - !frac_digits)
;;

(* Exact integer check: returns Some n iff r == n and 0 <= n <= max_int. *)
let to_exact_int_opt r =
  if Nat.is_zero r.num
  then Some 0
  else (
    let cmp_one = Nat.compare r.num r.den in
    if cmp_one < 0
    then None
    else if cmp_one = 0
    then Some 1
    else (
      let check k = Nat.compare (Nat.mul (Nat.of_int k) r.den) r.num in
      if check max_int < 0
      then None
      else (
        let lo = ref 1 in
        let hi = ref 1 in
        while !hi <= max_int / 2 && check !hi < 0 do
          lo := !hi;
          hi := !hi * 2
        done;
        if check !hi < 0
        then (
          lo := !hi;
          hi := max_int);
        let rec bsearch l h =
          if l > h
          then None
          else (
            let mid = l + ((h - l) / 2) in
            let c = check mid in
            if c = 0
            then Some mid
            else if c < 0
            then bsearch (mid + 1) h
            else bsearch l (mid - 1))
        in
        bsearch !lo !hi)))
;;

let to_float r =
  if Nat.is_zero r.num
  then 0.0
  else (
    let shift = min (Array.length r.num) (Array.length r.den) - 20 in
    let num, den =
      if shift > 0
      then
        ( Array.sub r.num shift (Array.length r.num - shift)
        , Array.sub r.den shift (Array.length r.den - shift) )
      else r.num, r.den
    in
    Nat.to_float num /. Nat.to_float den)
;;

(* Exact human-readable decimal formatting without rounding distinct integers to
   low-precision scientific notation (e.g. 29999980 stays "29999980", not "3e+07"). *)
let format r =
  if Nat.compare r.den Nat.one = 0
  then Nat.to_string r.num
  else (
    match to_exact_int_opt r with
    | Some n -> string_of_int n
    | None ->
      let rec try_scale k =
        if k > 6
        then Printf.sprintf "%.12g" (to_float r)
        else (
          match to_exact_int_opt (scale_pow10 r k) with
          | Some scaled ->
            let p =
              let rec pow10_int acc i = if i = 0 then acc else pow10_int (acc * 10) (i - 1) in
              pow10_int 1 k
            in
            let ip = scaled / p in
            let fp = scaled mod p in
            if fp = 0
            then string_of_int ip
            else (
              let fs = Printf.sprintf "%0*d" k fp in
              let j = ref (String.length fs - 1) in
              while !j > 0 && fs.[!j] = '0' do
                decr j
              done;
              Printf.sprintf "%d.%s" ip (String.sub fs 0 (!j + 1)))
          | None -> try_scale (k + 1))
      in
      try_scale 1)
;;
