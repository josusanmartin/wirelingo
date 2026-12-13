(* Port of tools/pe/la.py. A long idle can exceed the signed 32-bit
   js_of_ocaml int range even when every pulse fits in 16 bits. *)

let start_ticks = 7
let loop_ticks = 7
let m_first = 0xF0
let m_change = 0xFF
let m_gap = 0xFC

type capture =
  { edges : (int64 * int) list
  ; gaps : int64 list
  ; idles : int64 list
  ; pulses : int64 list
  ; end_tick : int64
  ; ambiguous_change : bool
  ; exact : bool
  }

let decode_records ?(mask = 0xFF) words =
  let edges = ref [] in
  let gaps = ref [] in
  let idles = ref [] in
  let pulses = ref [] in
  let end_tick = ref 0L in
  let ambiguous_change = ref false in
  let exact = ref true in
  let a = ref None in
  let state = ref None in
  List.iter
    (fun w ->
       if w <> 0
       then (
         let m = (w lsr 24) land 0xFF in
         let s = ((w lsr 16) land 0xFF) land mask in
         let c = w land 0xFFFF in
         if m <> m_first && m <> m_change && m <> m_gap
         then Host.value_error (Printf.sprintf "not an la_capture record: 0x%s" (Isa.u32_hex8 w));
         if m = m_first
         then (
           if !a <> None then Host.value_error "first record in the middle of a capture";
           edges := (0L, s) :: !edges;
           a := Some (Int64.of_int start_ticks);
           state := Some s)
         else (
           match !a, !state with
           | None, _ | _, None ->
             Host.value_error "capture does not start with a first record"
           | Some cur_a, Some cur_s ->
             if m = m_gap
             then (
               gaps := cur_a :: !gaps;
               exact := false)
             else (
               let t = Int64.add cur_a (Int64.of_int (0xFFFF - c)) in
               if s <> cur_s
               then (
                 (* WAIT rearm and timeout are ambiguous only on a change.
                    A timeout heartbeat with unchanged state is valid. *)
                 if c = 0xFFFF || c = 0 then ambiguous_change := true;
                 edges := (t, s) :: !edges;
                 state := Some s)
               else if c = 0
               then idles := t :: !idles
               else pulses := t :: !pulses;
               end_tick := t;
               a := Some (Int64.add t (Int64.of_int loop_ticks))))))
    words;
  { edges = List.rev !edges
  ; gaps = List.rev !gaps
  ; idles = List.rev !idles
  ; pulses = List.rev !pulses
  ; end_tick = !end_tick
  ; ambiguous_change = !ambiguous_change
  ; exact = !exact
  }
;;

let channel_edges cap ch =
  let rec go acc = function
    | [] -> List.rev acc
    | (t, s) :: tl ->
      let v = (s lsr ch) land 1 in
      (match acc with
       | (_, prev) :: _ when prev = v -> go acc tl
       | _ -> go ((t, v) :: acc) tl)
  in
  go [] cap.edges
;;
