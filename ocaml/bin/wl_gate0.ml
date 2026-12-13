(* wl_gate0: native 64-bit OCaml oracle for Gate 0 js_of_ocaml parity testing.
   Subcommands:
     wl_gate0 vectors
     wl_gate0 seed SEED [TOLERANCE] [MAX_CYCLES]
     wl_gate0 hex FILE [TOLERANCE] *)
open Wirelingo_pulse

let read_file f =
  let ic = open_in_bin f in
  let s = really_input_string ic (in_channel_length ic) in
  close_in ic;
  s
;;

let () =
  match Array.to_list Sys.argv with
  | [ _; "vectors" ] -> print_endline (Gate0.run_chip_vectors_json ())
  | [ _; "seed"; s ] -> print_endline (Gate0.pulse_teach_seed_json s)
  | [ _; "seed"; s; tol ] ->
    print_endline (Gate0.pulse_teach_seed_json ~tolerance:(int_of_string tol) s)
  | [ _; "seed"; s; tol; max_c ] ->
    print_endline
      (Gate0.pulse_teach_seed_json
         ~tolerance:(int_of_string tol)
         ~max_cycles:(int_of_string max_c)
         s)
  | [ _; "hex"; f ] -> print_endline (Gate0.pulse_teach_decode_hex_json (read_file f))
  | [ _; "hex"; f; tol ] ->
    print_endline
      (Gate0.pulse_teach_decode_hex_json ~tolerance:(int_of_string tol) (read_file f))
  | _ ->
    prerr_endline "usage: wl_gate0 (vectors | seed SEED [TOL] [MAX_CYCLES] | hex FILE [TOL])";
    exit 2
;;
