(* FIFO reads advance the whole chip. A drain must stop at the initial
   readable count even if the core adds another word during the first read. *)
open Wirelingo_asm
open Wirelingo_sim

let create () = Modelhost.create ~ncores:3 ~nbanks:3 ()
let halt = Isa.enc Isa.op_halt 0 0
let shiftctrl = Chip.core_base + Chip.c_shiftctrl

let () =
  let m = create () in
  let capture = Isa.enc Isa.op_in 0 (Isa.ticks lsl 15) in
  Modelhost.apply m [ 0, capture; 1, capture; 2, halt; shiftctrl, 8 ];
  Modelhost.start m 1;
  Modelhost.step ~n:2 m;
  assert (Modelhost.pop_all m 0 = [ 0 ]);
  assert (Modelhost.pop_all m 0 = [ 1 ]);
  let m = create () in
  Modelhost.apply m [ 0, Isa.enc Isa.op_pull 0 (1 lsl 17); 1, halt; shiftctrl, 16 ];
  Modelhost.push m 0 123;
  Modelhost.start m 1;
  Modelhost.step m;
  let cycle = m.chip.cycle in
  assert (m.chip.cores.(0).rxf = [ 123 ]);
  assert (Modelhost.pop_all m 0 = []);
  assert (m.chip.cycle = cycle);
  Modelhost.step m;
  assert (m.chip.cores.(0).osr = 123);
  let m = create () in
  Modelhost.apply m [ 0, halt; 256, halt ];
  Modelhost.start m 1;
  Modelhost.start m 2;
  Modelhost.step ~n:2 m;
  assert (m.chip.enable = 3);
  assert (m.chip.cores.(0).ticks = 2 && m.chip.cores.(1).ticks = 1)
;;

let reject f =
  match f () with
  | exception Host.Value_error msg -> assert (msg = "CTRL masks must fit the four enable bits")
  | _ -> failwith "invalid CTRL mask accepted"
;;

let () =
  List.iter
    (fun bad ->
       reject (fun () -> Host.start_writes bad);
       reject (fun () -> Host.start_writes ~enabled_before:bad 1);
       let m = create () in
       Modelhost.push m 0 123;
       Modelhost.write m Chip.a_ctrl 4;
       let cycle = m.chip.cycle in
       reject (fun () -> Modelhost.start m bad);
       assert (m.chip.cycle = cycle && m.chip.ctrl_pend = Some 4);
       Modelhost.step m;
       assert (m.chip.enable = 4 && m.chip.cores.(0).txf = [ 123 ]))
    [ -1; 16; 0x100; 0x10000; min_int; max_int ];
  for enabled = 0 to 15 do
    for mask = 0 to 15 do
      let m = create () in
      Modelhost.write m Chip.a_ctrl (enabled lor 0xF0F00);
      Modelhost.start m mask;
      let expected = enabled lor mask lor (mask lsl 8) in
      assert (Host.start_writes ~enabled_before:enabled mask = [ Chip.a_ctrl, expected ]);
      assert (m.chip.ctrl_pend = Some expected);
      Modelhost.step m;
      assert (m.chip.enable = (enabled lor mask))
    done
  done
;;
