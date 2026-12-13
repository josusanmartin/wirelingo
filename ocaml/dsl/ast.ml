(* Abstract Syntax Tree and diagnostics for the Wirelingo Protocol DSL (.wld). *)

type loc =
  { file : string
  ; line : int
  ; col : int
  }

exception Dsl_error of loc option * string

let error ?loc fmt = Printf.ksprintf (fun msg -> raise (Dsl_error (loc, msg))) fmt

let format_loc = function
  | None -> "<unknown>"
  | Some l -> Printf.sprintf "%s:%d:%d" l.file l.line l.col
;;

let format_error loc msg =
  match loc with
  | None -> "error: " ^ msg
  | Some l -> Printf.sprintf "%s:%d:%d: error: %s" l.file l.line l.col msg
;;

type freq_unit =
  | Hz
  | Khz
  | Mhz

type shift_dir =
  | Left
  | Right

type pin_action =
  | PinLo
  | PinHi
  | PinToggle
  | PinHiz

type binop =
  | Add
  | Sub
  | And
  | Or
  | Xor
  | Shl
  | Shr
  | Mul
  | Div
  | Mod

type unop =
  | Neg
  | BitNot
  | BitRev

type cmp_op =
  | Eq
  | Neq
  | Lt
  | Ge

type expr =
  | EInt of int
  | EIdent of string
  | EUnop of unop * expr
  | EBinop of binop * expr * expr

type duration =
  | Cycles of expr
  | LongCycles of int64 (* decimal budget literal outside the target int range *)
  | Phys of Rat.t * string (* exact nanoseconds rational + human label *)

type cond =
  | CRegZero of string
  | CRegNonZero of string
  | CCmp of cmp_op * string * expr
  | CPin of expr * bool
  | CFlag of expr * bool
  | CTimeout of bool
  | CNotTAlias of string (* !t, ambiguous if that register is declared *)
  | COsrNotEmpty
  | CTxNotEmpty
  | CRxFull

type wait_kind =
  | WaitRise
  | WaitFall
  | WaitEdge
  | WaitHigh
  | WaitLow
  | WaitFlag of bool * bool (* level (1/0), clear *)

type wait_timeout =
  | TimeoutNone
  | TimeoutExpr of expr
  | TimeoutReg of string

type event_phase =
  | Enter
  | Done

type budget_op =
  | BEq of duration
  | BLe of duration
  | BGe of duration
  | BRange of duration * duration

type budget_spec =
  { b_name : string option
  ; b_from : string * event_phase
  ; b_to : string * event_phase
  ; b_op : budget_op
  ; b_avoid : string list
  }

type header_item =
  | HClk of Rat.t * float * freq_unit
  | HClkdiv of float
  | HBit of duration
  | HSideSet of int * bool * bool (* count, opt, pindirs *)
  | HShiftOut of shift_dir * bool * int option
  | HShiftIn of shift_dir * bool * int option
  | HFifoJoinTx
  | HOrigin of expr
  | HOutPins of expr * expr
  | HSetPins of expr * expr
  | HSidePins of expr
  | HInPins of expr
  | HCore of int
  | HPin of string * expr
  | HConst of string * expr

type pindir_mode =
  | DirOut
  | DirIn
  | DirMask

type flag_op =
  | FlagSet
  | FlagClr
  | FlagTog

type stmt =
  | SPoint of string
  | SRegDecl of
      { r_name : string
      ; r_pin_hw : int option
      ; r_init : expr option
      ; r_side : expr option
      ; r_dur : duration option
      }
  | SAssign of
      { a_dst : string
      ; a_expr : expr
      ; a_side : expr option
      ; a_dur : duration option
      }
  | SAluAssign of
      { aa_dst : string
      ; aa_op : binop
      ; aa_rhs : expr
      ; aa_side : expr option
      ; aa_dur : duration option
      }
  | SPull of
      { ifempty : bool
      ; block : bool
      ; side : expr option
      ; dur : duration option
      }
  | SPush of
      { iffull : bool
      ; block : bool
      ; side : expr option
      ; dur : duration option
      }
  | SDriveSide of
      { side_val : expr
      ; dur : duration option
      }
  | SDrivePin of
      { pin : expr
      ; action : pin_action
      ; side : expr option
      ; dur : duration option
      }
  | SEmit of
      { value : expr
      ; pindirs : bool
      ; side : expr option
      ; dur : duration option
      }
  | SDelay of
      { dur : duration
      ; side : expr option
      }
  | SShiftOut of
      { bits : expr
      ; dst : string option
      ; side : expr option
      ; dur : duration option
      }
  | SShiftIn of
      { bits : expr
      ; src : string option
      ; side : expr option
      ; dur : duration option
      }
  | SWait of
      { kind : wait_kind
      ; target : expr
      ; qual : (expr * int) option
      ; timeout : wait_timeout
      ; side : expr option
      ; dur : duration option
      }
  | SCrcInit of
      { poly : expr
      ; width : expr
      ; preset : int
      ; side : expr option
      }
  | SCrcFeed of
      { src : string
      ; side : expr option
      }
  | SSetPindir of
      { target : expr
      ; mode : pindir_mode
      ; side : expr option
      ; dur : duration option
      }
  | SFlag of
      { op : flag_op
      ; idx : expr
      ; side : expr option
      ; dur : duration option
      }
  | SHalt of expr option
  | SLoop of stmt_node list
  | SRepeat of
      { count : expr
      ; side : expr option
      ; body : stmt_node list
      }
  | SIf of
      { cond : cond
      ; side : expr option
      ; dur : duration option
      ; then_body : stmt_node list
      ; else_body : stmt_node list option
      }
  | SWhile of
      { cond : cond
      ; side : expr option
      ; body : stmt_node list
      }

and stmt_node =
  { sloc : loc
  ; stmt : stmt
  }

type program =
  { proto_name : string
  ; proto_loc : loc
  ; header : (loc * header_item) list
  ; top_pins : (loc * string * expr) list
  ; top_consts : (loc * string * expr) list
  ; body : stmt_node list
  ; budgets : (loc * budget_spec) list
  }
