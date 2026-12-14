(* Measure the compiled words, independently of the static timing reports. *)
open Wirelingo_asm
open Wirelingo_dsl
open Wirelingo_sim

let start_model ?(input = 0) ?(tx = false) ?r0 source =
  let c = Compiler.compile_string source in
  let mh = Modelhost.create ~ncores:3 ~nbanks:3 ~fifo_depth:8 () in
  mh.ext_oe <- 1;
  mh.uio <- input;
  let writes =
    Host.load_program ~profile:Host.pkg3 0 c.asm_prog Host.no_overrides
    |> List.map (fun (a, d) -> Z.to_int a, Isa.u32_of_z d)
  in
  Modelhost.apply mh writes;
  Option.iter (Modelhost.write mh (Chip.core_base + Chip.c_r0)) r0;
  if tx then Modelhost.push mh 0 1;
  Modelhost.start mh 1;
  mh
;;

let check_spans ?(input = 0) ?flip_at ?(tx = false) ?r0 source expected =
  let mh = start_model ~input ~tx ?r0 source in
  let prev = ref 0 and last = ref None and spans = ref [] in
  for tick = 0 to 12 + List.fold_left ( + ) 0 expected do
    if flip_at = Some tick then mh.uio <- 1 - input;
    Modelhost.step mh;
    let uo, _, _ = Chip.outputs mh.chip in
    let pin = uo land 1 in
    if pin <> !prev
    then (
      Option.iter (fun t -> spans := (tick - t) :: !spans) !last;
      last := Some tick;
      prev := pin)
  done;
  let rec prefix wanted got =
    match wanted, got with
    | [], _ -> ()
    | a :: rest, b :: tail when a = b -> prefix rest tail
    | _ ->
      let render xs = String.concat "," (List.map string_of_int xs) in
      failwith (Printf.sprintf "expected spans %s, measured %s" (render expected) (render (List.rev !spans)))
  in
  prefix expected (List.rev !spans)
;;

let reject reason source =
  match Compiler.compile_string source with
  | _ -> failwith ("expected rejection: " ^ reason)
  | exception Ast.Dsl_error (_, msg) ->
    if not (Base.String.is_substring msg ~substring:reason) then failwith msg
;;

let%test_unit "long conditional samples once on entry and both arms keep their budget" =
  let src =
    {|
protocol both_arms { clk 50 MHz; side_set 1; side_pins uo0; }
loop {
  @point start;
  if (pin p0) side 1 for 129 cycles {
    @point yes;
    drive side 0 for 7 cycles;
  } else {
    @point no;
    drive side 0 for 11 cycles;
  }
}
@budget hit: start.enter -> yes.enter avoid no == 129 cycles;
@budget miss: start.enter -> no.enter avoid yes == 129 cycles;
|}
  in
  check_spans ~input:0 ~flip_at:16 src [ 129; 11; 129; 7 ];
  check_spans ~input:1 ~flip_at:16 src [ 129; 7; 129; 11 ]
;;

let%test_unit "positive-only branch with a long delay works in both directions" =
  let src =
    {|
protocol positive { clk 50 MHz; side_set 1 opt; side_pins uo0; }
loop {
  if (txne) side 1 for 198 cycles {
    drive side 0 for 8 cycles;
  } else {
    drive side 0 for 7 cycles;
  }
}
|}
  in
  check_spans ~tx:true src [ 198; 8; 198 ];
  check_spans ~tx:false src [ 198; 7; 198 ]
;;

let%test_unit "repeat side changes need their own ticks at entry and backedge" =
  let src =
    {|
protocol opposite { clk 50 MHz; side_set 1 opt; side_pins uo0; }
loop {
  @point header;
  drive side 1 for 5 cycles;
  repeat 3 side 0 {
    @point pulse;
    drive side 1 for 12 cycles;
  }
  drive side 0 for 4 cycles;
}
|}
  in
  check_spans src [ 5; 1; 12; 1; 12; 1; 12; 5; 5 ];
  let budget = "@budget gap: pulse.enter -> pulse.enter avoid header == " in
  check_spans (src ^ budget ^ "13 cycles;") [ 5; 1; 12; 1; 12 ];
  reject "FAILED" (src ^ budget ^ "12 cycles;")
;;

let%test_unit "long conditional cannot borrow the enclosing repeat counter" =
  let src =
    {|
protocol combo { clk 50 MHz; side_set 1 opt; side_pins uo0; }
loop {
  @point start;
  repeat 3 side 0 {
    @point gate;
    if (pin p0) side 1 for 200 cycles {
      @point hit;
      drive side 0 for 5 cycles;
    } else {
      @point hit;
      drive side 0 for 5 cycles;
    }
  }
  drive side 0 for 24 cycles;
}
@budget width: gate.enter -> hit.enter == 200 cycles;
@budget group: start.enter -> start.enter == 640 cycles;
|}
  in
  List.iter (fun input -> check_spans ~input src [ 200; 5; 200; 5; 200; 30; 200 ]) [ 0; 1 ]
;;

let%test_unit "an explicit condition duration includes its compare, even for a wide literal" =
  let src duration =
    Printf.sprintf
      {|
protocol compare { clk 50 MHz; side_set 1 opt; side_pins uo0; }
reg x = 8192;
loop {
  if (x == 8192) side 1 %s {
    drive side 0 for 9 cycles;
  } else {
    drive side 0 for 5 cycles;
  }
}
|}
      duration
  in
  check_spans (src "") [ 2; 9; 2 ];
  check_spans (src "for 140 ns") [ 7; 9; 7 ];
  check_spans (src "for 66 cycles") [ 66; 9; 66 ];
  reject "at least 2 ticks" (src "for 1 cycles")
;;

let%test_unit "computed jumps cannot execute continuation words" =
  let src op = "protocol jump { clk 50 MHz; } loop { " ^ op ^ " for 257 cycles; }" in
  reject "computed jump duration" (src "pc = null");
  reject "computed jump duration" (src "shift_out 8 -> pc")
;;

let%test_unit "neither arm of a repeat can donate a conflicting side value" =
  let src =
    {|
protocol both { clk 50 MHz; side_set 1; side_pins uo0; }
loop {
  repeat 3 side 0 {
    if (pin p0) side 0 for 4 cycles {
      drive side 1 for 8 cycles;
    } else {
      drive side 1 for 12 cycles;
    }
  }
}
|}
  in
  check_spans ~input:1 src [ 8; 5; 8; 5; 8; 6 ];
  check_spans ~input:0 src [ 12; 5; 12; 5; 12; 6 ]
;;

let%test_unit "an implicit skip is a separate tick from the condition" =
  let src =
    {|
protocol skip { clk 50 MHz; side_set 1 opt; side_pins uo0; }
loop {
  @point start;
  if (txne) side 1 for 68 cycles {
    @point body;
    drive side 0 for 7 cycles;
  }
  @point finish;
  drive side 0 for 5 cycles;
}
@budget taken: start.enter -> body.enter avoid finish == 68 cycles;
@budget skip: start.enter -> finish.enter avoid body == 69 cycles;
|}
  in
  check_spans ~tx:true src [ 68; 12; 68 ];
  check_spans ~tx:false src [ 69; 5; 69 ]
;;

let%test_unit "while at the wrap boundary can exit on the last test" =
  let src =
    {|
protocol ending { clk 50 MHz; side_set 1 opt; side_pins uo0; }
loop {
  drive side 1 for 4 cycles;
  drive side 0 for 6 cycles;
  while (pin p0) side 0 { drive side 0 for 3 cycles; }
}
|}
  in
  check_spans ~input:0 src [ 4; 7; 4; 7; 4 ]
;;

let%test_unit "zero dynamic count at the wrap boundary skips the whole loop" =
  let src =
    {|
protocol ending { clk 50 MHz; side_set 1 opt; side_pins uo0; }
reg x = 0;
loop {
  drive side 1 for 4 cycles;
  drive side 0 for 6 cycles;
  repeat x side 0 { drive side 0 for 3 cycles; }
}
|}
  in
  check_spans src [ 4; 7; 4; 7; 4 ]
;;

let%test_unit "an empty else at the wrap boundary adds no anchor tick" =
  let src =
    {|
protocol ending { clk 50 MHz; side_set 1 opt; side_pins uo0; }
loop {
  @point pulse;
  drive side 1 for 4 cycles;
  if (pin p0) side 0 for 6 cycles {
    drive side 0 for 3 cycles;
  } else { }
}
@budget period: pulse.enter -> pulse.enter in 10 cycles .. 13 cycles;
|}
  in
  check_spans ~input:0 src [ 4; 6; 4; 6; 4 ];
  check_spans ~input:1 src [ 4; 9; 4; 9; 4 ]
;;

let%test_unit "a conditional loop cannot take the program's hardware wrap" =
  let src =
    {|
protocol nested { clk 50 MHz; side_set 1 opt; side_pins uo0; }
if (pin p0) side 0 {
  loop {
    drive side 1 for 5 cycles;
    drive side 0 for 5 cycles;
  }
}
drive side 1 for 4 cycles;
drive side 0 for 6 cycles;
|}
  in
  check_spans ~input:0 src [ 4; 7; 4; 7; 4 ];
  check_spans ~input:1 src [ 5; 5; 5; 5; 5 ]
;;

let%test_unit "a bare declaration cannot swallow the arm's skip jump" =
  let src =
    {|
protocol ending { clk 50 MHz; side_set 1 opt; side_pins uo0; }
loop {
  if (pin p0) side 1 for 129 cycles {
    drive side 0 for 5 cycles;
    reg y;
  } else {
    drive side 1 for 6 cycles;
    drive side 0 for 7 cycles;
  }
}
|}
  in
  check_spans ~input:1 src [ 129; 5; 129; 5 ];
  check_spans ~input:0 src [ 135; 7; 135; 7 ]
;;

let%test_unit "a point cannot bind to a different arm or an implicit jump" =
  let src =
    {|
protocol label { clk 50 MHz; }
loop {
  if (pin p0) { delay 5 cycles; @point stale; reg y; }
  else { delay 7 cycles; }
}
|}
  in
  reject "trailing @point 'stale'" src
;;

let test_driver pin pin_num suffix =
  let src =
    Printf.sprintf
      {|
protocol bidir { clk 50 MHz; side_set 1 %s; side_pins %s; pin sig = %s; }
loop {
  @point rise;
  drive sig = 1 for 7 cycles;
  @point fall;
  drive sig = 0 for 5 cycles;
  @point release;
  drive sig = hiz side 0 for 3 cycles;
}
@budget high: rise.enter -> fall.enter == 7 cycles;
@budget low: fall.enter -> release.enter == 5 cycles;
@budget released: release.enter -> rise.enter == 3 cycles;
|}
      suffix pin pin
  in
  let mh = start_model src in
  Modelhost.step mh;
  for tick = 0 to 30 do
    Modelhost.step mh;
    let data = if tick mod 15 < 7 then 1 else 0 in
    let enable = if tick mod 15 < 12 then 1 else 0 in
    assert (((mh.chip.pin_out lsr pin_num) land 1) = data);
    assert (((mh.chip.pin_oe lsr pin_num) land 1) = if pin_num < 8 then enable else 0);
    if pin_num = 0
    then (
      let _, pad_data, pad_enable = Chip.outputs mh.chip in
      assert (pad_data = data && pad_enable = enable))
  done
;;

let%test_unit "drive hi and lo re-enable the bidirectional pad after release" =
  List.iter (test_driver "uio0" 0) [ ""; "opt" ]
;;

let%test_unit "virtual output and enable registers keep their PIN effects" =
  List.iter (test_driver "v2" 26) [ ""; "opt" ]
;;

let%test_unit "an explicit data side bit cannot contradict drive" =
  let src op =
    "protocol pins { clk 50 MHz; side_set 2 opt; side_pins v7; } drive uio0 = " ^ op ^ ";"
  in
  (* The second side bit wraps from P31 onto P0. *)
  List.iter
    (fun op -> reject "conflicts with side-set bit 1 (output data)" (src op))
    [ "1 side 1"; "0 side 2"; "toggle side 0" ];
  List.iter (fun op -> ignore (Compiler.compile_string (src op)))
    [ "1 side 2"; "0 side 1"; "hiz side 2"; "toggle" ]
;;

let%test_unit "an explicit direction side bit cannot contradict drive" =
  let src op =
    "protocol pins { clk 50 MHz; side_set 1 opt pindirs; } drive uio0 = " ^ op ^ ";"
  in
  List.iter
    (fun op -> reject "conflicts with side-set bit 0 (output enable)" (src op))
    [ "1 side 0"; "0 side 0"; "hiz side 1" ];
  List.iter (fun op -> ignore (Compiler.compile_string (src op)))
    [ "1 side 1"; "0 side 1"; "hiz side 0"; "toggle side 1" ]
;;
