(* Pure OCaml SHA-256 using Int32: bit-exact on native 64-bit and js_of_ocaml. *)

let k =
  [| 0x428a2f98l; 0x71374491l; 0xb5c0fbcfl; 0xe9b5dba5l; 0x3956c25bl; 0x59f111f1l; 0x923f82a4l; 0xab1c5ed5l
   ; 0xd807aa98l; 0x12835b01l; 0x243185bel; 0x550c7dc3l; 0x72be5d74l; 0x80deb1fel; 0x9bdc06a7l; 0xc19bf174l
   ; 0xe49b69c1l; 0xefbe4786l; 0x0fc19dc6l; 0x240ca1ccl; 0x2de92c6fl; 0x4a7484aal; 0x5cb0a9dcl; 0x76f988dal
   ; 0x983e5152l; 0xa831c66dl; 0xb00327c8l; 0xbf597fc7l; 0xc6e00bf3l; 0xd5a79147l; 0x06ca6351l; 0x14292967l
   ; 0x27b70a85l; 0x2e1b2138l; 0x4d2c6dfcl; 0x53380d13l; 0x650a7354l; 0x766a0abbl; 0x81c2c92el; 0x92722c85l
   ; 0xa2bfe8a1l; 0xa81a664bl; 0xc24b8b70l; 0xc76c51a3l; 0xd192e819l; 0xd6990624l; 0xf40e3585l; 0x106aa070l
   ; 0x19a4c116l; 0x1e376c08l; 0x2748774cl; 0x34b0bcb5l; 0x391c0cb3l; 0x4ed8aa4al; 0x5b9cca4fl; 0x682e6ff3l
   ; 0x748f82eel; 0x78a5636fl; 0x84c87814l; 0x8cc70208l; 0x90befffal; 0xa4506cebl; 0xbef9a3f7l; 0xc67178f2l
  |]
;;

let ( +! ) = Int32.add
let ( ^! ) = Int32.logxor
let ( &! ) = Int32.logand
let ( |! ) = Int32.logor
let ( >>! ) = Int32.shift_right_logical
let ( <<! ) = Int32.shift_left

let rotr x n = (x >>! n) |! (x <<! (32 - n))

let hex_of_string msg =
  let len = String.length msg in
  let bit_len = Int64.mul (Int64.of_int len) 8L in
  let pad_zero = (55 - (len mod 64) + 64) mod 64 in
  let total = len + 1 + pad_zero + 8 in
  let buf = Bytes.make total '\000' in
  Bytes.blit_string msg 0 buf 0 len;
  Bytes.set buf len '\x80';
  for i = 0 to 7 do
    let shift = 56 - (8 * i) in
    let byte = Int64.to_int (Int64.logand (Int64.shift_right_logical bit_len shift) 0xFFL) in
    Bytes.set buf (total - 8 + i) (Char.chr byte)
  done;
  let h0 = ref 0x6a09e667l in
  let h1 = ref 0xbb67ae85l in
  let h2 = ref 0x3c6ef372l in
  let h3 = ref 0xa54ff53al in
  let h4 = ref 0x510e527fl in
  let h5 = ref 0x9b05688cl in
  let h6 = ref 0x1f83d9abl in
  let h7 = ref 0x5be0cd19l in
  let w = Array.make 64 0l in
  let get_be32 off =
    let b i = Int32.of_int (Char.code (Bytes.get buf (off + i))) in
    (b 0 <<! 24) |! (b 1 <<! 16) |! (b 2 <<! 8) |! b 3
  in
  for chunk = 0 to (total / 64) - 1 do
    let base = chunk * 64 in
    for i = 0 to 15 do
      w.(i) <- get_be32 (base + (i * 4))
    done;
    for i = 16 to 63 do
      let s0 = rotr w.(i - 15) 7 ^! rotr w.(i - 15) 18 ^! (w.(i - 15) >>! 3) in
      let s1 = rotr w.(i - 2) 17 ^! rotr w.(i - 2) 19 ^! (w.(i - 2) >>! 10) in
      w.(i) <- w.(i - 16) +! s0 +! w.(i - 7) +! s1
    done;
    let a = ref !h0 in
    let b = ref !h1 in
    let c = ref !h2 in
    let d = ref !h3 in
    let e = ref !h4 in
    let f = ref !h5 in
    let g = ref !h6 in
    let h = ref !h7 in
    for i = 0 to 63 do
      let s1 = rotr !e 6 ^! rotr !e 11 ^! rotr !e 25 in
      let ch = (!e &! !f) ^! (Int32.lognot !e &! !g) in
      let temp1 = !h +! s1 +! ch +! k.(i) +! w.(i) in
      let s0 = rotr !a 2 ^! rotr !a 13 ^! rotr !a 22 in
      let maj = (!a &! !b) ^! (!a &! !c) ^! (!b &! !c) in
      let temp2 = s0 +! maj in
      h := !g;
      g := !f;
      f := !e;
      e := !d +! temp1;
      d := !c;
      c := !b;
      b := !a;
      a := temp1 +! temp2
    done;
    h0 := !h0 +! !a;
    h1 := !h1 +! !b;
    h2 := !h2 +! !c;
    h3 := !h3 +! !d;
    h4 := !h4 +! !e;
    h5 := !h5 +! !f;
    h6 := !h6 +! !g;
    h7 := !h7 +! !h
  done;
  let fmt x =
    let hi = Int32.to_int ((x >>! 16) &! 0xFFFFl) in
    let lo = Int32.to_int (x &! 0xFFFFl) in
    Printf.sprintf "%04x%04x" hi lo
  in
  String.concat "" (List.map fmt [ !h0; !h1; !h2; !h3; !h4; !h5; !h6; !h7 ])
;;
