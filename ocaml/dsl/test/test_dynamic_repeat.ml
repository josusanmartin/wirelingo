(* Register counts are sampled at entry. The countdown belongs to the loop. *)
open Test_condition_timing

let header = "protocol count { clk 50 MHz; side_set 1 opt; side_pins uo0; }\n"

let%test_unit "a register count survives a second group and setup is visible" =
  let body =
    header
    ^ {|
reg x = 3;
loop {
  @point guard;
  repeat x side 0 {
    @point pulse;
    drive side 1 for 3 cycles;
    drive side 0 for 2 cycles;
  }
  drive side 0 for 8 cycles;
}
@budget setup: guard.enter -> pulse.enter == 3 cycles;
@budget group: guard.enter -> guard.enter == 29 cycles;
|}
  in
  let group = [ 3; 3; 3; 3; 3; 14 ] in
  check_spans body (group @ group @ [ 3 ])
;;

let%test_unit "a count read by the body is the source value" =
  check_spans
    (header
     ^ {|
reg x = 3;
repeat x side 0 {
  if (x == 3) side 1 for 2 cycles { drive side 0 for 3 cycles; }
  else { drive side 0 for 7 cycles; }
}
drive side 1 for 5 cycles;
drive side 0;
halt;
|})
    [ 2; 4; 2; 4; 2; 4; 5 ]
;;

let%test_unit "body writes update the user register without extending the loop" =
  check_spans
    (header
     ^ {|
reg x = 3;
repeat x side 0 {
  drive side 1 for 3 cycles;
  x = 1 side 0;
}
if (x == 1) side 0 { drive side 1 for 5 cycles; }
else { drive side 1 for 7 cycles; }
drive side 0;
halt;
|})
    [ 3; 2; 3; 2; 3; 4; 5 ]
;;

let%test_unit "nested repeats sample the same register independently" =
  check_spans
    (header
     ^ {|
reg x = 2;
repeat x side 0 {
  repeat x side 0 {
    drive side 1 for 3 cycles;
    drive side 0 for 2 cycles;
  }
  drive side 0 for 8 cycles;
}
drive side 1 for 7 cycles;
drive side 0;
halt;
|})
    [ 3; 3; 3; 15; 3; 3; 3; 12; 7 ]
;;

let%test_unit "a timed wait can update the source count" =
  check_spans
    (header
     ^ {|
reg x = 2;
repeat x side 0 {
  drive side 1;
  wait_high uio0 timeout x side 0;
}
drive side 1 for 5 cycles;
drive side 0;
halt;
|})
    [ 1; 4; 1; 2; 5 ]
;;

let%test_unit "implicit r0 fallback in pull noblock observes the source" =
  check_spans
    {|
protocol fallback { clk 50 MHz; shift_out right; out_pins uo0 1; }
reg x @ r0 = 3;
repeat x {
  pull noblock;
  shift_out 1 for 3 cycles;
  drive uo0 = 0;
}
drive uo0 = 1 for 5 cycles;
drive uo0 = 0;
halt;
|}
    [ 3; 3; 3; 3; 3; 2; 5 ]
;;

let%test_unit "a bare declaration emits no write on explicit or implicit wrap" =
  let body =
    {|
  reg x @ r0;
  repeat x side 0 { drive side 1 for 3 cycles; }
  drive side 0 for 7 cycles;
|}
  in
  List.iter
    (fun b -> check_spans ~r0:2 (header ^ b) [ 3; 1; 3; 11; 3; 1; 3; 11; 3 ])
    [ body; "loop {" ^ body ^ "}" ]
;;

let%test_unit "zero skips the copy, subtract and body even with mandatory side-set" =
  check_spans
    {|
protocol skip { clk 50 MHz; side_set 1; side_pins uo0; }
reg x = 0 side 0;
loop {
  drive side 1 for 4 cycles;
  @point guard;
  repeat x side 0 { drive side 1 for 3 cycles; }
  @point next;
  drive side 0 for 6 cycles;
}
@budget empty: guard.enter -> next.enter == 1 cycles;
|}
    [ 4; 7; 4; 7; 4 ]
;;

let%test_unit "the largest nonzero source survives a full 16-bit loop" =
  check_spans
    (header
     ^ {|
reg x = 65535;
drive side 1;
repeat x { nop; }
if (x == 65535) side 0 { drive side 1 for 5 cycles; }
else { drive side 1 for 7 cycles; }
drive side 0;
halt;
|})
    [ 131074; 2; 5 ]
;;

let%test_unit "a dead operand needs no extra tick and can share its own counter" =
  check_spans
    (header
     ^ {|
reg x = 3;
reg a = 1;
reg b = 2;
reg c = 4;
@point guard;
repeat x side 0 {
  @point pulse;
  drive side 1 for 3 cycles;
  drive side 0 for 2 cycles;
}
@point marker;
drive side 1 for 7 cycles;
drive side 0;
a += b;
a += c;
halt;
@budget setup: guard.enter -> pulse.enter == 2 cycles;
@budget total: guard.enter -> marker.enter == 20 cycles;
|})
    [ 3; 3; 3; 3; 3; 3; 7 ]
;;

let%test_unit "pressure and shadowing cannot silently alias a count" =
  reject "duplicate register declaration" (header ^ "reg x = 3; repeat x { reg x = 2; nop; }");
  reject "more than 4 simultaneous registers"
    (header ^ "reg x = 3; reg a = 1; reg b = 2; reg c = 4; repeat x { nop; } a += b; a += c; a += x;");
  reject "more than 4 simultaneous registers"
    (header ^ "reg x = 3; repeat x { repeat x { repeat x { repeat x { nop; } } } }")
;;
