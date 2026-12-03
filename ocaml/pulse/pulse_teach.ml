(* Pulse-teach learner, compiler, and live Wirelingo cycle-model evaluator.
   Exact port of tools/pe/pulse_teach.py + docs/pulse-teach/pulse_demo.py
   teaching and substitution loop, running Core 0 (la_capture.pasm) and
   Core 1 (compiled taught_pulse) directly on Wirelingo_sim.Chip. *)

let la_capture_source =
  {|.program la_capture
.shift_in left autopush 32
    mov r0, pins
    ldi r1, 0xF0
    in r1, 8
    in r0, 8
    in r2, 16
    ldi r1, 0xFF
    ldi r2, 0xFFFF
.wrap_target
loop:
    wait pins != r0 mask MASK timeout r2
    mov r0, pins
    in r1, 8
    in r0, 8
    jmp rxf, full
    in r2, 16
    ldi r2, 0xFFFF
.wrap
full:
    in r2, 16
    ldi r2, 0xFC00
    in r2, 16
    in null, 16
    ldi r2, 0xFFFF
    jmp loop
|}
;;

type exchange =
  { request : int list
  ; turnaround : int
  ; reply : int list
  }

let sum l = List.fold_left ( + ) 0 l

let rec merge_sorted a b =
  match a, b with
  | [], r | r, [] -> r
  | ((ta, ca) as xa) :: ta_rest, ((tb, cb) as xb) :: tb_rest ->
    if ta < tb || (ta = tb && (not ca) && cb)
    then xa :: merge_sorted ta_rest b
    else xb :: merge_sorted a tb_rest
;;

let widths_of_edges edges =
  let rec go acc = function
    | (a, _) :: ((b, _) :: _ as tl) -> go ((b - a) :: acc) tl
    | _ -> List.rev acc
  in
  go [] edges
;;

let last_exn = function
  | [] -> invalid_arg "empty list"
  | h :: tl -> List.fold_left (fun _ x -> x) h tl
;;

let from_capture words =
  let capture = La.decode_records ~mask:3 words in
  if (not capture.exact) || capture.pulses <> []
  then Host.value_error "capture contains a gap or unresolved pulse";
  (match capture.edges with
   | [] -> Host.value_error "both channels must start and finish low"
   | (_, s0) :: _ ->
     let _, slast = last_exn capture.edges in
     if s0 <> 0 || slast <> 0
     then Host.value_error "both channels must start and finish low");
  let drop_hd = function [] -> [] | _ :: tl -> tl in
  let request = drop_hd (La.channel_edges capture 0) in
  let reply = drop_hd (La.channel_edges capture 1) in
  if request = [] || reply = [] || fst (last_exn request) >= fst (List.hd reply)
  then Host.value_error "expected one complete request followed by a separate reply";
  let changes = List.map (fun (t, _) -> t, true) (drop_hd capture.edges) in
  let idles = List.map (fun t -> t, false) capture.idles in
  let wait_start = ref La.start_ticks in
  List.iter
    (fun (tick, changed) ->
       let delta = tick - !wait_start in
       if changed && (delta = 0 || delta = 0xFFFF)
       then Host.value_error "ambiguous edge at capture WAIT rearm or timeout";
       wait_start := tick + La.loop_ticks)
    (merge_sorted changes idles);
  { request = widths_of_edges request
  ; turnaround = fst (List.hd reply) - fst (last_exn request)
  ; reply = widths_of_edges reply
  }
;;

let quiet_ticks ex tolerance =
  let rec go idx best = function
    | [] -> best + 4
    | w :: tl ->
      let best = if idx mod 2 = 1 then max best (w + tolerance) else best in
      go (idx + 1) best tl
  in
  go 0 16 ex.request
;;

let request_gap_ticks ex ?(tolerance = 2) () =
  let quiet = quiet_ticks ex tolerance in
  max quiet (ex.turnaround + sum ex.reply) + quiet + 24
;;

let assembly ?(tolerance = 2) ?(request_pin = 16) ?(reply_pin = 8) ex =
  if List.length ex.request mod 2 = 0 || List.length ex.reply mod 2 = 0
  then Host.value_error "each channel needs complete high pulses and a final falling edge";
  if tolerance < 0
     || List.exists (fun w -> w - tolerance < 16 || w + tolerance > 65520) ex.request
  then Host.value_error "request windows must fit within 16..65520 ticks";
  if ex.turnaround < 16 || ex.turnaround > 65535
  then Host.value_error "turnaround must fit within 16..65535 ticks";
  if List.exists (fun w -> w < 7 || w > 65535) ex.reply
  then Host.value_error "reply intervals must fit within 7..65535 ticks";
  if not ((request_pin >= 0 && request_pin <= 7) || (request_pin >= 16 && request_pin <= 20))
  then
    Host.value_error
      (Printf.sprintf "request_pin must be a pad input (0..7 or 16..20), got %d" request_pin);
  if not (reply_pin >= 0 && reply_pin <= 14)
  then
    Host.value_error
      (Printf.sprintf "reply_pin must be a pad output (0..14), got %d" reply_pin);
  if request_pin = reply_pin
  then
    Host.value_error
      (Printf.sprintf "request_pin and reply_pin must differ (both %d)" request_pin);
  let lines =
    ref
      [ ".program taught_pulse"
      ; Printf.sprintf ".define REQUEST %d" request_pin
      ; Printf.sprintf ".define REPLY %d" reply_pin
      ; "    pin REPLY, lo"
      ; "idle:"
      ; "    wait 0 pin REQUEST"
      ; Printf.sprintf "    ldi r3, %d" (quiet_ticks ex tolerance - 1)
      ; "    wait 1 pin REQUEST timeout r3"
      ; "    jmp !t, idle"
      ; "    wait 1 pin REQUEST"
      ; "    mov r0, ticks"
      ]
  in
  let push l = lines := !lines @ l in
  let previous = ref "r0" in
  let current = ref "r1" in
  List.iteri
    (fun index width ->
       let upper = width + tolerance in
       push
         [ Printf.sprintf "    ldi r3, %d" upper
         ; Printf.sprintf "    wait %d pin REQUEST timeout r3" (index mod 2)
         ; Printf.sprintf "    mov %s, ticks" !current
         ; "    jmp t, idle"
         ; Printf.sprintf "    mov r2, %s" !current
         ; Printf.sprintf "    sub r2, %s" !previous
         ; Printf.sprintf "    cmp r2, %d" (width - tolerance)
         ; "    jmp c, idle"
         ; Printf.sprintf "    cmp r2, %d" (upper + 1)
         ; "    jmp !c, idle"
         ];
       let tmp = !previous in
       previous := !current;
       current := tmp)
    ex.request;
  push
    [ Printf.sprintf "    ldi r3, %d" (ex.turnaround - 12)
    ; "    wait 1 pin REQUEST timeout r3"
    ; "    jmp !t, idle"
    ];
  List.iteri
    (fun index width ->
       let pin = "    pin REPLY, " ^ if index mod 2 = 1 then "lo" else "hi" in
       if width <= 256
       then push [ Printf.sprintf "%s [%d]" pin (width - 1) ]
       else
         push
           [ pin
           ; Printf.sprintf "    ldi r3, %d" (width - 3)
           ; Printf.sprintf "hold_%d:" index
           ; Printf.sprintf "    jmp r3--, hold_%d" index
           ])
    ex.reply;
  push [ "    pin REPLY, lo"; "    jmp idle" ];
  let source = String.concat "\n" !lines ^ "\n" in
  let prog = Asm.assemble source ~defines:[] in
  if List.length prog.words > 256
  then Host.value_error "taught exchange does not fit a 256-word bank";
  source
;;

(* Generate Sensor A and Sensor B exchanges matching docs/pulse-teach/pulse_demo.py *)
let examples_of_seed_z seed =
  let rng = Pyrandom.of_z seed in
  let make pilot long_pulse =
    let req0 = pilot + Pyrandom.randrange rng 10 in
    let req1 = Pyrandom.randrange ~start:40 rng 65 in
    let req2 = Pyrandom.randrange ~start:30 rng 50 in
    let rep0 = Pyrandom.randrange ~start:30 rng 60 in
    let rep1 = Pyrandom.randrange ~start:34 rng 70 in
    let rep2 =
      if long_pulse
      then Pyrandom.randrange ~start:270 rng 310
      else Pyrandom.randrange ~start:60 rng 95
    in
    let turnaround = Pyrandom.randrange ~start:48 rng 85 in
    { request = [ req0; req1; req2 ]; turnaround; reply = [ rep0; rep1; rep2 ] }
  in
  let sensor_a = make 30 true in
  let sensor_b = make 72 false in
  sensor_a, sensor_b
;;

let examples_of_seed_string s = examples_of_seed_z (Pyrandom.seed_of_string s)

type capture_result =
  { raw_words : int list
  ; capture : La.capture
  ; learned : exchange
  ; cycles_used : int
  ; truncated : bool
  }

(* Teach one exchange through Core 0 running firmware/la_capture.pasm on the
   3-core Wirelingo cycle model (Chip.chip). Host drains RXF concurrently so
   even exchanges with >8 transitions capture losslessly. *)
let teach_on_chip ?(max_cycles = 200_000) ex =
  let mh = Modelhost.create ~bank_words:256 ~fifo_depth:8 ~ncores:3 ~nbanks:3 () in
  let prog = Asm.assemble la_capture_source ~defines:[ "MASK", "3" ] in
  let writes =
    Host.load_program
      ~profile:Host.pkg3
      0
      prog
      { Host.no_overrides with in_pins = Some 16 }
  in
  Modelhost.apply mh (List.map (fun (a, d) -> Z.to_int a, Isa.u32_of_z d) writes);
  Modelhost.start mh 1;
  let fifo_addr = Chip.core_base + Chip.c_fifo in
  let words = ref [] in
  let cycles = ref 0 in
  let truncated = ref false in
  (* Host read state machine: 0=idle, 1=commit pending, 2=cancel pending *)
  let rd_phase = ref 0 in
  let step_one ui =
    if !cycles >= max_cycles
    then truncated := true
    else (
      mh.ui <- ui;
      match !rd_phase with
      | 0 ->
        if mh.chip.cores.(0).rxf <> []
        then (
          let v = Chip.read mh.chip fifo_addr in
          words := v :: !words;
          Modelhost.step_chip mh ~addr:fifo_addr ~snap:true;
          rd_phase := 1)
        else Modelhost.step_chip mh
      | 1 ->
        Modelhost.step_chip mh ~addr:fifo_addr ~commit:true;
        rd_phase := 2
      | _ ->
        Modelhost.step_chip mh ~cancel:true;
        rd_phase := 0);
    incr cycles
  in
  (* Wait for initial 0xF0 marker record *)
  let init_limit = min 64 max_cycles in
  while !words = [] && !cycles < init_limit && not !truncated do
    step_one 0
  done;
  (* Finish read cycle and allow a clean idle margin before first edge *)
  for _ = 1 to 24 do
    if not !truncated then step_one 0
  done;
  (* Drive request on ui[0] (bit 0) *)
  List.iteri
    (fun idx w ->
       let level = if idx mod 2 = 0 then 1 else 0 in
       for _ = 1 to w do
         if not !truncated then step_one level
       done)
    ex.request;
  (* Turnaround idle *)
  for _ = 1 to ex.turnaround do
    if not !truncated then step_one 0
  done;
  (* Drive teaching sensor's reply on ui[1] (bit 1) *)
  List.iteri
    (fun idx w ->
       let level = if idx mod 2 = 0 then 2 else 0 in
       for _ = 1 to w do
         if not !truncated then step_one level
       done)
    ex.reply;
  (* Trailing idle + drain *)
  for _ = 1 to 32 do
    if not !truncated then step_one 0
  done;
  (* Freeze sampler *)
  if not !truncated
  then (
    mh.ui <- 0;
    Modelhost.write mh Chip.a_ctrl 0;
    incr cycles);
  (* Drain any remaining records *)
  while (mh.chip.cores.(0).rxf <> [] || !rd_phase <> 0) && not !truncated do
    step_one 0
  done;
  let raw_words = List.rev !words in
  let capture = La.decode_records ~mask:3 raw_words in
  let learned = from_capture raw_words in
  { raw_words; capture; learned; cycles_used = !cycles; truncated = !truncated }
;;

type compiled =
  { source : string
  ; sha256 : string
  ; program : Asm.program
  ; relocated_words : int list
  ; register_writes : (int * int) list (* (addr, u32) *)
  ; quiet_ticks : int
  ; request_gap_ticks : int
  ; code_words : int
  ; bank_words : int
  }

let compile_exchange ?(tolerance = 2) ?(core = 1) ?(request_pin = 16) ?(reply_pin = 8) ex =
  let source = assembly ~tolerance ~request_pin ~reply_pin ex in
  let sha256 = Sha256.hex_of_string source in
  let program = Asm.assemble source ~defines:[] in
  let base = core * 256 in
  let relocated_words = Asm.relocate program base in
  let pin_writes = Host.pin_owner_writes ~profile:Host.pkg3 [ reply_pin, core ] in
  let load_writes =
    Host.load_program ~profile:Host.pkg3 ~base core program Host.no_overrides
    |> List.map (fun (a, d) -> Z.to_int a, Isa.u32_of_z d)
  in
  let start_writes = Host.start_writes (1 lsl core) in
  let register_writes = pin_writes @ load_writes @ start_writes in
  { source
  ; sha256
  ; program
  ; relocated_words
  ; register_writes
  ; quiet_ticks = quiet_ticks ex tolerance
  ; request_gap_ticks = request_gap_ticks ex ~tolerance ()
  ; code_words = List.length program.words
  ; bank_words = Host.pkg3.bank_words
  }
;;

type trial_result =
  { label : string
  ; request_ticks : int list
  ; expect_reply : bool
  ; input_edges_ticks : (int * int) list (* (tick from request rise, level 0/1) *)
  ; reply_edges_ticks : (int * int) list (* (tick from request rise, level 0/1) *)
  ; reply_edges_after_request : int list (* ticks after final request fall *)
  ; observed_until_after_request : int
  ; observed_until_ticks : int
  ; cycles_used : int
  ; truncated : bool
  ; passed : bool
  ; detail : string
  }

let create_loaded_chip (compiled : compiled) =
  let mh = Modelhost.create ~bank_words:256 ~fifo_depth:8 ~ncores:3 ~nbanks:3 () in
  Modelhost.apply mh compiled.register_writes;
  mh
;;

let run_trial_on_mh
      ?(max_cycles = 200_000)
      ~mh
      ~ex
      ~tolerance
      ~label
      ~pattern
      ~expect_reply
      ()
  =
  let cycles = ref 0 in
  let truncated = ref false in
  let step_ui v =
    if !cycles >= max_cycles
    then truncated := true
    else (
      mh.Modelhost.ui <- v;
      Modelhost.step_chip mh;
      incr cycles)
  in
  (* Pre-trial quiet margin so Core 1 qualifies idle and waits for rising edge *)
  let pre_idle = quiet_ticks ex tolerance + 20 in
  for _ = 1 to pre_idle do
    if not !truncated then step_ui 0
  done;
  let uo_bit () =
    let uo, _, _ = Chip.outputs mh.Modelhost.chip in
    uo land 1
  in
  let t = ref 0 in
  let prev_in = ref 0 in
  let prev_out = ref (uo_bit ()) in
  let in_edges = ref [] in
  let out_edges = ref [] in
  let sample_and_step level =
    if !cycles >= max_cycles
    then truncated := true
    else (
      if level <> !prev_in
      then (
        in_edges := (!t, level) :: !in_edges;
        prev_in := level);
      mh.Modelhost.ui <- level;
      Modelhost.step_chip mh;
      incr cycles;
      incr t;
      let o = uo_bit () in
      if o <> !prev_out
      then (
        out_edges := (!t, o) :: !out_edges;
        prev_out := o))
  in
  (* Drive request pattern *)
  List.iteri
    (fun idx w ->
       let level = if idx mod 2 = 0 then 1 else 0 in
       for _ = 1 to w do
         if not !truncated then sample_and_step level
       done)
    pattern;
  (* Final falling edge + post-request observation window *)
  let req_end = !t in
  let obs_window = ex.turnaround + sum ex.reply + sum ex.request + 24 in
  for _ = 1 to obs_window do
    if not !truncated then sample_and_step 0
  done;
  let observed_until_ticks = !t in
  let observed_until_after_request = observed_until_ticks - req_end in
  let input_edges_ticks = List.rev !in_edges in
  let reply_edges_ticks = List.rev !out_edges in
  let reply_edges_after_request = List.map (fun (et, _) -> et - req_end) reply_edges_ticks in
  let passed, detail =
    if !truncated
    then false, Printf.sprintf "stopped at cycle budget (%d)" max_cycles
    else if expect_reply
    then (
      let expected_levels =
        List.init (List.length ex.reply + 1) (fun i -> if i mod 2 = 0 then 1 else 0)
      in
      let got_levels = List.map snd reply_edges_ticks in
      if got_levels <> expected_levels
      then
        ( false
        , Printf.sprintf
            "expected %d reply edges, got %d"
            (List.length expected_levels)
            (List.length got_levels) )
      else (
        let first_ta = List.hd reply_edges_after_request in
        let got_widths = widths_of_edges reply_edges_ticks in
        if first_ta < ex.turnaround || first_ta > ex.turnaround + 4
        then
          ( false
          , Printf.sprintf
              "turnaround %d outside [%d, %d]"
              first_ta
              ex.turnaround
              (ex.turnaround + 4) )
        else if got_widths <> ex.reply
        then false, "reply pulse widths differed from taught widths"
        else
          ( true
          , Printf.sprintf
              "reply matched (turnaround %d ticks, widths [%s])"
              first_ta
              (String.concat ", " (List.map string_of_int got_widths)) )))
    else if reply_edges_ticks = []
    then
      ( true
      , Printf.sprintf "reply stayed low through %d ticks after request" observed_until_after_request )
    else
      ( false
      , Printf.sprintf
          "unexpected reply (%d edges, first at +%d ticks)"
          (List.length reply_edges_ticks)
          (List.hd reply_edges_after_request) )
  in
  { label
  ; request_ticks = pattern
  ; expect_reply
  ; input_edges_ticks
  ; reply_edges_ticks
  ; reply_edges_after_request
  ; observed_until_after_request
  ; observed_until_ticks
  ; cycles_used = !cycles
  ; truncated = !truncated
  ; passed
  ; detail
  }
;;

let canonical_cases ~other_request ~tolerance ex =
  let req = ex.request in
  let outside =
    List.mapi
      (fun bit width ->
         [ ( Printf.sprintf "outside_%d_-1" bit
           , List.mapi (fun i v -> if i = bit then width - (tolerance + 1) else v) req
           , false )
         ; ( Printf.sprintf "outside_%d_+1" bit
           , List.mapi (fun i v -> if i = bit then width + (tolerance + 1) else v) req
           , false )
         ])
      req
    |> List.flatten
  in
  [ "other_sensor", other_request, false
  ; "truncated", [ List.hd req ], false
  ; "extra_pulse", req @ [ 18; 24 ], false
  ; "exact", req, true
  ]
  @ outside
  @ [ "lower_limit", List.map (fun v -> v - tolerance) req, true
    ; "upper_limit", List.map (fun v -> v + tolerance) req, true
    ; "recovered", req, true
    ]
;;

type sensor_run =
  { sensor_name : string
  ; capture : capture_result
  ; compiled : compiled
  ; trials : trial_result list
  ; valid_passed : int
  ; valid_total : int
  ; invalid_passed : int
  ; invalid_total : int
  }

let run_sensor_suite
      ?(tolerance = 2)
      ?(max_cycles_per_trial = 100_000)
      ~sensor_name
      ~other_request
      ex
  =
  let capture = teach_on_chip ~max_cycles:max_cycles_per_trial ex in
  let compiled = compile_exchange ~tolerance capture.learned in
  let mh = create_loaded_chip compiled in
  let cases = canonical_cases ~other_request ~tolerance capture.learned in
  let trials =
    List.map
      (fun (label, pattern, expect_reply) ->
         run_trial_on_mh
           ~max_cycles:max_cycles_per_trial
           ~mh
           ~ex:capture.learned
           ~tolerance
           ~label
           ~pattern
           ~expect_reply
           ())
      cases
  in
  let count pred = List.length (List.filter pred trials) in
  { sensor_name
  ; capture
  ; compiled
  ; trials
  ; valid_passed = count (fun t -> t.expect_reply && t.passed)
  ; valid_total = count (fun t -> t.expect_reply)
  ; invalid_passed = count (fun t -> (not t.expect_reply) && t.passed)
  ; invalid_total = count (fun t -> not t.expect_reply)
  }
;;

let run_seed_suite ?(tolerance = 2) ?(max_cycles_per_trial = 100_000) seed_str =
  let seed = Pyrandom.seed_of_string seed_str in
  let ex_a, ex_b = examples_of_seed_z seed in
  let run_a =
    run_sensor_suite
      ~tolerance
      ~max_cycles_per_trial
      ~sensor_name:"A"
      ~other_request:ex_b.request
      ex_a
  in
  let run_b =
    run_sensor_suite
      ~tolerance
      ~max_cycles_per_trial
      ~sensor_name:"B"
      ~other_request:ex_a.request
      ex_b
  in
  seed, run_a, run_b
;;
