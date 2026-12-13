(* js_of_ocaml entrypoint exporting WirelingoCore to both Node and Browser.
   All arbitrary-precision seeds cross the JS boundary strictly as strings
   (never JS Number), and all 32-bit unsigned outputs use exact hex/decimal. *)

open Js_of_ocaml
open Wirelingo_pulse

let int_list_of_js_array arr =
  let a = Js.to_array arr in
  Array.to_list a
;;

let () =
  let fn0 f = Js.Unsafe.inject (Js.wrap_callback f) in
  (* Trampoline so optional JS arguments (1, 2, or 3 args) never return an OCaml partial closure *)
  let wrap3 f =
    let wrapper =
      Js.Unsafe.js_expr "(function(f){return function(a,b,c){return f(a,b,c);};})"
    in
    Js.Unsafe.fun_call wrapper [| fn0 f |]
  in
  let wrap1 f =
    let wrapper = Js.Unsafe.js_expr "(function(f){return function(a){return f(a);};})" in
    Js.Unsafe.fun_call wrapper [| fn0 f |]
  in
  let parse_json s = Studio_api.json_parse_js (Js.string s) in
  let studio_api =
    Js.Unsafe.obj
      [| ( "assembleJson"
         , wrap3 (fun source defines_js base_js ->
             let base =
               if Studio_api.js_is_undef_or_null base_js
               then 0
               else Studio_api.js_to_int base_js
             in
             Js.string
               (Studio_api.assemble_studio_json ~base (Js.to_string source) defines_js)) )
       ; ( "assemble"
         , wrap3 (fun source defines_js base_js ->
             let base =
               if Studio_api.js_is_undef_or_null base_js
               then 0
               else Studio_api.js_to_int base_js
             in
             parse_json
               (Studio_api.assemble_studio_json ~base (Js.to_string source) defines_js)) )
       ; ( "simulateMultiCoreJson"
         , wrap1 (fun spec_js ->
             Js.string (Studio_api.simulate_multi_core_json spec_js)) )
       ; ( "simulateMultiCore"
         , wrap1 (fun spec_js ->
             parse_json (Studio_api.simulate_multi_core_json spec_js)) )
       ; ( "exportHostWritesJson"
         , wrap1 (fun spec_js ->
             Js.string (Studio_api.export_host_writes_json spec_js)) )
       ; ( "exportHostWrites"
         , wrap1 (fun spec_js ->
             parse_json (Studio_api.export_host_writes_json spec_js)) )
       ; ( "teachCustomPulsesJson"
         , wrap1 (fun pulses_js ->
             Js.string (Studio_api.teach_custom_pulses_json pulses_js)) )
       ; ( "teachCustomPulses"
         , wrap1 (fun pulses_js ->
             parse_json (Studio_api.teach_custom_pulses_json pulses_js)) )
       ; ( "compileWldJson"
         , wrap3 (fun source defines_js core_js ->
             Js.string
               (Studio_api.compile_wld_json (Js.to_string source) defines_js core_js)) )
       ; ( "compileWld"
         , wrap3 (fun source defines_js core_js ->
             parse_json
               (Studio_api.compile_wld_json (Js.to_string source) defines_js core_js)) )
      |]
  in
  let api =
    Js.Unsafe.obj
      [| ( "versionJson"
         , fn0 (fun () -> Js.string (Gate0.version_json ())) )
       ; ( "assembleJson"
         , fn0 (fun source base ->
             Js.string (Gate0.assemble_json ~base (Js.to_string source))) )
       ; ( "loadProgramJson"
         , fn0 (fun source core ->
             Js.string (Gate0.load_program_json ~core (Js.to_string source))) )
       ; ( "runChipVectorsJson"
         , fn0 (fun () -> Js.string (Gate0.run_chip_vectors_json ())) )
       ; ( "pulseTeachSeedJson"
         , fn0 (fun seed_str tolerance max_cycles ->
             Js.string
               (Gate0.pulse_teach_seed_json
                  ~tolerance
                  ~max_cycles
                  (Js.to_string seed_str))) )
       ; ( "pulseTeachCustomJson"
         , fn0
             (fun req_arr turnaround rep_arr tolerance probe_in_arr probe_out_arr max_cycles ->
               Js.string
                 (Gate0.pulse_teach_custom_json
                    ~request:(int_list_of_js_array req_arr)
                    ~turnaround
                    ~reply:(int_list_of_js_array rep_arr)
                    ~tolerance
                    ~probe_in:(int_list_of_js_array probe_in_arr)
                    ~probe_out:(int_list_of_js_array probe_out_arr)
                    ~max_cycles)) )
       ; ( "pulseTeachDecodeHexJson"
         , fn0 (fun hex_text tolerance max_cycles ->
             Js.string
               (Gate0.pulse_teach_decode_hex_json
                  ~tolerance
                  ~max_cycles
                  (Js.to_string hex_text))) )
       ; ( "pulseTeachSeedPrepareJson"
         , fn0 (fun seed_str tolerance max_cycles ->
             Js.string
               (Gate0.pulse_teach_seed_prepare_json
                  ~tolerance
                  ~max_cycles
                  (Js.to_string seed_str))) )
       ; ( "pulseTeachSingleTrialJson"
         , fn0
             (fun
                 req_arr
                 turnaround
                 rep_arr
                 tolerance
                 label
                 pat_arr
                 expect_reply
                 max_cycles
               ->
               Js.string
                 (Gate0.pulse_teach_single_trial_json
                    ~request:(int_list_of_js_array req_arr)
                    ~turnaround
                    ~reply:(int_list_of_js_array rep_arr)
                    ~tolerance
                    ~label:(Js.to_string label)
                    ~pattern:(int_list_of_js_array pat_arr)
                    ~expect_reply:(Js.to_bool expect_reply)
                    ~max_cycles)) )
       ; ( "studio", Js.Unsafe.inject studio_api )
      |]
  in
  Js.export "WirelingoCore" api;
  Js.Unsafe.set Js.Unsafe.global (Js.string "WirelingoCore") api
;;
