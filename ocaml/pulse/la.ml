(* Port of tools/pe/la.py (decode_records, channel_edges): 32-bit safe. *)

let start_ticks = 7
let loop_ticks = 7
let m_first = 0xF0
let m_change = 0xFF
let m_gap = 0xFC

type capture =
  { edges : (int * int) list
  ; gaps : int list
  ; idles : int list
  ; pulses : int list
  ; end_tick : int
  ; exact : bool
  }

let decode_records ?(mask = 0xFF) words =
  let edges = ref [] in
  let gaps = ref [] in
  let idles = ref [] in
  let pulses = ref [] in
  let end_tick = ref 0 in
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
           edges := (0, s) :: !edges;
           a := Some start_ticks;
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
               let t = cur_a + (0xFFFF - c) in
               if s <> cur_s
               then (
                 edges := (t, s) :: !edges;
                 state := Some s)
               else if c = 0
               then idles := t :: !idles
               else pulses := t :: !pulses;
               end_tick := t;
               a := Some (t + loop_ticks)))))
    words;
  { edges = List.rev !edges
  ; gaps = List.rev !gaps
  ; idles = List.rev !idles
  ; pulses = List.rev !pulses
  ; end_tick = !end_tick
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
