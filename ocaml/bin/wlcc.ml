(* wlcc: Wirelingo Timing-Typed Protocol DSL Compiler CLI.

   Usage:
     wlcc compile   <file.wld> [-o out.pasm] [-D NAME=VAL]... [--core N]
     wlcc check     <file.wld> [-D NAME=VAL]... [--core N]
     wlcc emit-cert <file.wld> [-o out] [-D NAME=VAL]... [--core N]
                    [--budget NAME | --from PT[.enter|.done] --to PT[.enter|.done]]
                    [--cert-kind auto|cert|phase] [--format json|lean | --lean-wire] *)

open Wirelingo_dsl

let usage () =
  prerr_endline "Usage:";
  prerr_endline "  wlcc compile   <file.wld> [-o out.pasm] [-D NAME=VAL]... [--core N]";
  prerr_endline "  wlcc check     <file.wld> [-D NAME=VAL]... [--core N]";
  prerr_endline
    "  wlcc emit-cert <file.wld> [-o out] [-D NAME=VAL]... [--core N] [--budget NAME | --from PT[.enter|.done] --to PT[.enter|.done]] [--cert-kind auto|cert|phase] [--format json|lean | --lean-wire]";
  exit 2
;;

let parse_define kv =
  match String.index_opt kv '=' with
  | None ->
    Printf.eprintf "error: -D expects NAME=VALUE, got '%s'\n" kv;
    exit 2
  | Some i ->
    let k = String.sub kv 0 i in
    let vs = String.sub kv (i + 1) (String.length kv - i - 1) in
    (match Lexer.parse_integer vs with
     | Some (n, _) -> k, n
     | None ->
       Printf.eprintf "error: -D value must be an integer, got '%s'\n" vs;
       exit 2)
;;

let parse_event_spec s =
  match String.rindex_opt s '.' with
  | None -> s, Ast.Enter
  | Some i ->
    let pt = String.sub s 0 i in
    let ph = String.sub s (i + 1) (String.length s - i - 1) in
    (match ph with
     | "enter" | "attempt" -> pt, Ast.Enter
     | "done" | "complete" -> pt, Ast.Done
     | _ ->
       Printf.eprintf "error: expected .enter/.done phase in '%s'\n" s;
       exit 2)
;;

let write_output out_opt content =
  match out_opt with
  | None -> print_string content
  | Some path ->
    let oc = open_out_bin path in
    output_string oc content;
    close_out oc
;;

let () =
  let argv = List.tl (Array.to_list Sys.argv) in
  match argv with
  | [] | [ "-h" ] | [ "--help" ] -> usage ()
  | cmd :: rest ->
    let out = ref None in
    let defines = ref [] in
    let core_override = ref None in
    let budget_name = ref None in
    let from_ev = ref None in
    let to_ev = ref None in
    let cert_kind_pref = ref Cert.PreferAuto in
    let format = ref `Json in
    let file = ref None in
    let rec parse_args = function
      | [] -> ()
      | "-o" :: f :: r ->
        out := Some f;
        parse_args r
      | "-D" :: kv :: r ->
        defines := parse_define kv :: !defines;
        parse_args r
      | "--core" :: n :: r ->
        (try core_override := Some (int_of_string n) with
         | Failure _ ->
           Printf.eprintf "error: --core expects 0..3, got '%s'\n" n;
           exit 2);
        parse_args r
      | "--budget" :: b :: r ->
        budget_name := Some b;
        parse_args r
      | "--from" :: ev :: r ->
        from_ev := Some (parse_event_spec ev);
        parse_args r
      | "--to" :: ev :: r ->
        to_ev := Some (parse_event_spec ev);
        parse_args r
      | "--cert-kind" :: k :: r ->
        (match String.lowercase_ascii k with
         | "auto" -> cert_kind_pref := Cert.PreferAuto
         | "cert" -> cert_kind_pref := Cert.RequireCert
         | "phase" | "phase_cert" -> cert_kind_pref := Cert.RequirePhaseCert
         | _ ->
           Printf.eprintf "error: --cert-kind expects auto, cert, or phase, got '%s'\n" k;
           exit 2);
        parse_args r
      | "--format" :: fmt :: r ->
        (match String.lowercase_ascii fmt with
         | "json" -> format := `Json
         | "lean" | "lean-wire" -> format := `Lean
         | _ ->
           Printf.eprintf "error: --format expects json or lean, got '%s'\n" fmt;
           exit 2);
        parse_args r
      | "--lean-wire" :: r ->
        format := `Lean;
        parse_args r
      | "-h" :: _ | "--help" :: _ -> usage ()
      | f :: r when String.length f > 0 && f.[0] <> '-' ->
        if !file <> None
        then (
          Printf.eprintf "error: unexpected extra file argument '%s'\n" f;
          exit 2);
        file := Some f;
        parse_args r
      | opt :: _ ->
        Printf.eprintf "error: unknown option '%s'\n" opt;
        exit 2
    in
    parse_args rest;
    let path =
      match !file with
      | Some f -> f
      | None ->
        Printf.eprintf "error: missing input .wld file\n";
        usage ()
    in
    (try
       let c =
         Compiler.compile_file
           ~defines:(List.rev !defines)
           ~core_override:!core_override
           path
       in
       match cmd with
       | "compile" ->
         write_output !out c.pasm;
         if !out <> None
         then
           Printf.eprintf
             "wlcc: compiled %s -> %s (%d / 256 words, %d budgets verified)\n"
             c.ir.name
             (Option.get !out)
             (List.length c.asm_prog.words)
             (List.length c.budgets)
       | "check" -> print_string (Compiler.format_check_report c)
       | "emit-cert" ->
         let cert =
           Compiler.emit_cert
             ?budget_name:!budget_name
             ?from_ev:!from_ev
             ?to_ev:!to_ev
             ~cert_kind_pref:!cert_kind_pref
             c
         in
         let payload =
           match !format with
           | `Json -> Cert.to_json cert
           | `Lean -> Cert.to_lean_wire cert
         in
         write_output !out payload;
         if !out <> None
         then
           Printf.eprintf
             "wlcc: emitted %s for %s (%s) -> %s [%d..%d ticks, %Ld..%Ld clk, lean_check_cert_ok=%b]\n"
             (Cert.cert_kind_to_string cert.cert_kind)
             cert.protocol
             cert.budget_name
             (Option.get !out)
             cert.claimed_min_ticks
             cert.claimed_max_ticks
             cert.claimed_min_clk
             cert.claimed_max_clk
             cert.lean_check_cert_ok
       | _ ->
         Printf.eprintf "error: unknown command '%s' (expected compile, check, or emit-cert)\n" cmd;
         exit 2
     with
     | Ast.Dsl_error (loc, msg) ->
       Printf.eprintf "%s\n" (Ast.format_error loc msg);
       exit 1
     | Sys_error msg ->
       Printf.eprintf "error: %s\n" msg;
       exit 1)
;;
