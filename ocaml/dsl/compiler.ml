(* End-to-end compilation pipeline for the Wirelingo Protocol DSL (.wld). *)

open Wirelingo_asm

type compiled =
  { ast : Ast.program
  ; env : Sema.env
  ; ir : Ir.program
  ; budgets : Ir.budget_summary list
  ; pasm : string
  ; asm_prog : Asm.program
  }

let compile_string ?(file = "<stdin>") ?(defines = []) ?unsigned_defines ?(core_override = None) src : compiled =
  let ast = Parser.parse ~file src in
  let env = Sema.check_program ~defines ?unsigned_defines ~core_override ast in
  let ir = Codegen.lower env ast in
  let budgets = Timing.verify ~env ir ast.budgets in
  let pasm = Ir.to_pasm ~budgets ir in
  (* Self-assemble through Wirelingo_asm to guarantee 100% valid .pasm output *)
  let asm_prog =
    try Asm.assemble pasm ~defines:[] with
    | Asm.Asm_error msg ->
      Ast.error "internal assembler verification failed on generated .pasm: %s" msg
    | Asm.Crash ty ->
      Ast.error "internal assembler crash (%s) on generated .pasm" ty
  in
  let pl = Ir.compute_placement ir in
  let nwords = List.length asm_prog.words in
  if nwords <> pl.nwords
  then Ast.error "internal assembler word count mismatch (%d vs %d)" nwords pl.nwords;
  { ast; env; ir; budgets; pasm; asm_prog }
;;

let compile_file ?(defines = []) ?(core_override = None) path : compiled =
  let ic = open_in_bin path in
  let len = in_channel_length ic in
  let src = really_input_string ic len in
  close_in ic;
  compile_string ~file:path ~defines ~core_override src
;;

let emit_cert
    ?budget_name
    ?from_ev
    ?to_ev
    ?cert_kind_pref
    (c : compiled)
  : Cert.deadline_cert
  =
  Cert.synth_cert
    ~env:c.env
    ~asm_prog:c.asm_prog
    ~p:c.ir
    ~budgets:c.ast.budgets
    ?budget_name
    ?from_ev
    ?to_ev
    ?cert_kind_pref
    ()
;;

let format_check_report (c : compiled) =
  let b = Buffer.create 512 in
  let pr fmt = Printf.bprintf b fmt in
  let nwords = List.length c.asm_prog.words in
  pr "OK %s: %d / 256 words" c.ir.name nwords;
  pr
    " | clk=%.6g MHz | clkdiv=%d+%d/256 (1 tick = %.4g ns)\n"
    (c.ir.clk_hz /. 1e6)
    c.ir.div_int
    c.ir.div_frac
    c.ir.tick_ns;
  if c.ir.reg_map <> []
  then (
    let regs =
      List.map (fun (n, r) -> Printf.sprintf "%s->r%d" n r) c.ir.reg_map |> String.concat ", "
    in
    pr "  registers: %s\n" regs);
  List.iter
    (fun (bs : Ir.budget_summary) ->
       pr
         "  [PASS] %-14s %s.%s -> %s.%s : [%Ld, %Ld] ticks ([%Ld, %Ld] clk)  req %s\n"
         bs.bs_name
         (fst bs.bs_from)
         (Ir.format_phase (snd bs.bs_from))
         (fst bs.bs_to)
         (Ir.format_phase (snd bs.bs_to))
         bs.bs_min_ticks
         bs.bs_max_ticks
         bs.bs_min_clk
         bs.bs_max_clk
         bs.bs_req)
    c.budgets;
  Buffer.contents b
;;
