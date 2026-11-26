(* wl_export: port of tools/pe/export.py. An assembled program as a MicroPython
   snippet for tools/micropython/protoemu.py, same arguments, same output.

     wl_export FILE [--program NAME] [--core N] [--base N] [--profile pkg3|tapeout|full]
       [--define NAME=value]... [--out-pins B,N] [--set-pins B,N] [--side-pins B]
       [--in-pins B] [--clkdiv F]

   No chip is attached, so the geometry checked is --profile: pkg3 (the release
   chip: 3 cores, so --core 0, 1 or 2; the default), tapeout (2 cores) or full (4).
   -D is --define; a --define wins over a .define of NAME in the file.

   A source, option or geometry error is one line on stderr, "wl_export: error:
   MESSAGE", and exit status 2; MESSAGE is export.py's (after its "python -m
   pe.export: error: "). A missing file or a malformed command line is one line
   and status 2 as well, in this program's own words.

   Also:  wl_export --listing FILE [--base N] [--define NAME=value]...   Program.listing
          wl_export --disasm                       isa.disasm of hex words on stdin
          wl_export --writes FILE ...              the load_program writes, one per line
   and, for ocaml/test/host_parity.py, the host.core_config keywords that export.py
   has no option for: --clkdiv-reg N (a CLKDIV register value), --shift-out R,A,N
   and --shift-in R,A,N (right and auto as 0 or 1, then the threshold). *)
open Wirelingo_asm

let read_file f =
  let ic = open_in_bin f in
  let s = really_input_string ic (in_channel_length ic) in
  close_in ic;
  s
;;

let py_hex z =
  if Z.sign z < 0 then "-0x" ^ Z.format "%x" (Z.neg z) else "0x" ^ Z.format "%x" z
;;

(* int(s, 0) *)
let int0 s =
  let t = String.lowercase_ascii s in
  let body = if t <> "" && t.[0] = '-' then String.sub t 1 (String.length t - 1) else t in
  match int_of_string_opt body with
  | Some _ when String.length body = 1 || body.[0] <> '0' || not (Pyre.is_digit body.[1]) ->
    int_of_string t
  | _ -> Host.value_error (Printf.sprintf "invalid literal for int() with base 0: '%s'" s)
;;

(* a command line argparse would refuse *)
exception Usage of string

let usage fmt = Printf.ksprintf (fun s -> raise (Usage s)) fmt

(* argparse's type=int *)
let arg_int name v =
  let plain c = Pyre.is_digit c || c = '-' || c = '+' || c = '_' in
  match int_of_string_opt v with
  | Some n when String.for_all plain v -> n
  | _ -> usage "argument %s: invalid int value: '%s'" name v
;;

(* tuple(int(x, 0) for x in s.split(",")) *)
let ints s = List.map int0 (String.split_on_char ',' s)

let py_tuple = function
  | [ a ] -> Printf.sprintf "(%d,)" a
  | l -> "(" ^ String.concat ", " (List.map string_of_int l) ^ ")"
;;

let triple name s =
  match ints s with
  | [ r; a; n ] -> Some (r <> 0, a <> 0, n)
  | _ -> usage "argument %s: expected R,A,N" name
;;

let () =
  let program = ref None in
  let core = ref 0 in
  let base = ref None in
  let profile = ref ("pkg3", Host.pkg3) in
  let defines = ref [] in
  let out_pins = ref None in
  let set_pins = ref None in
  let clkdiv = ref None in
  let o = ref Host.no_overrides in
  let file = ref None in
  let mode = ref `Export in
  let rec args = function
    | "--program" :: v :: r ->
      program := Some v;
      args r
    | "--core" :: v :: r ->
      core := arg_int "--core" v;
      args r
    | "--base" :: v :: r ->
      base := Some (arg_int "--base" v);
      args r
    | "--profile" :: v :: r ->
      (profile
       := match v with
          | "tapeout" -> v, Host.tapeout
          | "pkg3" -> v, Host.pkg3
          | "full" -> v, Host.full
          | _ ->
            usage "argument --profile: invalid choice: '%s' (choose from tapeout, pkg3, full)" v);
      args r
    | ("--define" | "-D") :: v :: r ->
      defines := v :: !defines;
      args r
    | "--out-pins" :: v :: r ->
      out_pins := Some v;
      args r
    | "--set-pins" :: v :: r ->
      set_pins := Some v;
      args r
    | "--side-pins" :: v :: r ->
      o := { !o with side_pins = Some (arg_int "--side-pins" v) };
      args r
    | "--in-pins" :: v :: r ->
      o := { !o with in_pins = Some (arg_int "--in-pins" v) };
      args r
    | "--clkdiv" :: v :: r ->
      (match Asm.py_float v with
       | Some f -> clkdiv := Some f
       | None -> usage "argument --clkdiv: invalid float value: '%s'" v);
      args r
    | "--clkdiv-reg" :: v :: r ->
      o := { !o with clkdiv = Some (arg_int "--clkdiv-reg" v) };
      args r
    | "--shift-out" :: v :: r ->
      o := { !o with shift_out = triple "--shift-out" v };
      args r
    | "--shift-in" :: v :: r ->
      o := { !o with shift_in = triple "--shift-in" v };
      args r
    | "--listing" :: r ->
      mode := `Listing;
      args r
    | "--writes" :: r ->
      mode := `Writes;
      args r
    | "--disasm" :: r ->
      mode := `Disasm;
      args r
    | f :: _ when Pyre.starts_with ~prefix:"-" f -> usage "unrecognized arguments: %s" f
    | f :: r ->
      file := Some f;
      args r
    | [] -> ()
  in
  let run () =
    args (List.tl (Array.to_list Sys.argv));
    if !mode = `Disasm
    then (
      try
        while true do
          print_endline (Isa.disasm (int_of_string ("0x" ^ String.trim (input_line stdin))))
        done
      with
      | End_of_file -> ())
    else (
      let file =
        match !file with
        | Some f -> f
        | None -> usage "the following arguments are required: file"
      in
      (* export.py's order: the defines, the source, the pin pairs, the clock, the load *)
      let defs =
        List.map
          (fun d ->
             match String.index_opt d '=' with
             | Some i when i > 0 ->
               ( String.sub d 0 i
               , string_of_int (int0 (String.sub d (i + 1) (String.length d - i - 1))) )
             | _ -> Host.value_error (Printf.sprintf "--define takes NAME=value, got '%s'" d))
          (List.rev !defines)
      in
      let text = read_file file in
      let prog =
        match !program with
        | None -> Asm.assemble text ~defines:defs
        | Some name ->
          (match
             List.filter
               (fun (p : Asm.program) -> p.name = name)
               (Asm.assemble_all text ~defines:defs)
           with
           | [ p ] -> p
           | l ->
             Host.value_error
               (Printf.sprintf
                  "--program '%s' must match exactly one .program (got %d)"
                  name
                  (List.length l)))
      in
      let base_v =
        match !base, prog.origin with
        | Some b, _ -> b
        | None, Some z -> Z.to_int z
        | None, None -> !core * 256
      in
      if !mode = `Listing
      then print_endline (Asm.listing prog base_v)
      else (
        let ints_opt = function
          | None | Some "" -> None
          | Some s -> Some (ints s)
        in
        let out_l = ints_opt !out_pins in
        let set_l = ints_opt !set_pins in
        (match !clkdiv with
         | Some f when f <> 0. ->
           o := { !o with clkdiv = Some (Host.clkdiv_for ~f_clk:f ~f_tick:1.) }
         | _ -> ());
        let load o = Host.load_program ~profile:(snd !profile) ~base:base_v !core prog o in
        (* a tuple that is not a pair is host.core_config's error, found where it
           checks that keyword: after the geometry and the keywords before it *)
        let pair k most l before =
          match l with
          | None -> None
          | Some [ a; b ] -> Some (a, b)
          | Some l ->
            ignore (load before);
            Host.value_error
              (Printf.sprintf "%s must be (base 0..31, count 0..%d), got %s" k most (py_tuple l))
        in
        let out_p = pair "out_pins" 32 out_l Host.no_overrides in
        let set_p = pair "set_pins" 5 set_l { Host.no_overrides with out_pins = out_p } in
        let o = { !o with out_pins = out_p; set_pins = set_p } in
        let writes = load o in
        if !mode = `Writes
        then
          List.iter
            (fun (a, d) -> Printf.printf "%s %s\n" (Z.to_string a) (Z.to_string d))
            writes
        else (
          let c = Host.core_config prog o in
          let words = Asm.relocate prog base_v in
          let wrap = Host.wrap_of prog base_v in
          Printf.printf
            "# %s: %d words at %d, profile %s\n"
            prog.name
            (List.length words)
            base_v
            (snd !profile).pname;
          Printf.printf
            "pe.load(core=%d, base=%d, words=[%s],\n"
            !core
            base_v
            (String.concat ", " (List.map (Printf.sprintf "0x%x") words));
          Printf.printf
            "        clkdiv=%s, pinctrl0=%s, pinctrl1=%s,\n"
            (py_hex c.clkdiv)
            (py_hex c.pinctrl0)
            (py_hex c.pinctrl1);
          (* `.data` table words by index: the board's loader would otherwise
             check them as jumps (as python -m pe.export prints them) *)
          let tables =
            if prog.data = []
            then ""
            else
              Printf.sprintf
                ", data=[%s]"
                (String.concat ", " (List.map string_of_int (List.sort compare prog.data)))
          in
          Printf.printf "        shiftctrl=%s, wrap=0x%x%s)\n" (py_hex c.shiftctrl) wrap tables)))
  in
  let fail m =
    Printf.eprintf "wl_export: error: %s\n" m;
    exit 2
  in
  try run () with
  | Host.Value_error m | Invalid_argument m | Asm.Asm_error m ->
    (* export.py says which options the bank error is about *)
    let pname, (p : Host.profile) = !profile in
    if Pyre.search (Pyre.compile "no instruction bank") m <> None
    then
      fail
        (Printf.sprintf
           "%s: --core %d with --profile %s (%d cores, numbered from 0; pkg3 is the release chip \
            with 3, full has 4)"
           m
           !core
           pname
           p.ncores)
    else fail m
  | Usage m | Sys_error m -> fail m
  | Asm.Crash t ->
    Printf.eprintf "%s\n" t;
    exit 1
;;
