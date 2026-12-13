import Wirelingo.UartTx

open Wirelingo

private def parseBool (n : Nat) : Except String Bool :=
  match n with
  | 0 => pure false
  | 1 => pure true
  | _ => throw s!"expected 0 or 1 for bool, got {n}"

private def parseEventKind (n : Nat) : Except String ExecEventKind :=
  match n with
  | 0 => pure .attempt
  | 1 => pure .complete
  | _ => throw s!"expected 0 (attempt) or 1 (complete) for event kind, got {n}"

private def parseFin4 (n : Nat) : Except String (Fin 4) :=
  if h : n < 4 then pure ⟨n, h⟩
  else throw s!"expected register 0..3, got {n}"

private def parseNodes : Nat → List Nat → Except String (List CertNode × List Nat)
  | 0, rest => pure ([], rest)
  | n + 1, pc :: isEnd :: loopReg :: regUnc :: regLo :: regHi ::
      rSlope :: rConst :: minS :: minC :: maxS :: maxC :: nt :: nf :: rest => do
    let ie ← parseBool isEnd
    let lr ← parseFin4 loopReg
    let ru ← parseBool regUnc
    let (tail, rem) ← parseNodes n rest
    let node : CertNode :=
      ⟨pc, ie, lr, ru, regLo, regHi, rSlope, rConst, minS, minC, maxS, maxC, nt, nf⟩
    pure (node :: tail, rem)
  | _, _ => throw "truncated CertNode fields"

private def takeWords : Nat → List Nat → Except String (List Nat × List Nat)
  | 0, rest => pure ([], rest)
  | n + 1, w :: rest => do
    let (ws, rem) ← takeWords n rest
    pure (w :: ws, rem)
  | _, [] => throw "truncated program words"

private def parseCert (nums : List Nat) : Except String DeadlineCert := do
  match nums with
  | coreIdx :: entry :: wb :: wt :: divInt :: divFrac ::
    outBase :: outCount :: sideBase :: sideCount :: sideOpt :: sidePindir ::
    outShr :: autopull :: pullThresh :: fifoDepth :: txPin :: ownerLo :: ownerHi ::
    startPc :: startKind :: endPc :: endKind :: startNodeIdx ::
    minTicks :: maxTicks :: minClk :: maxClk :: nWords :: rest =>
    let sOpt ← parseBool sideOpt
    let sDir ← parseBool sidePindir
    let oShr ← parseBool outShr
    let aPull ← parseBool autopull
    let sk ← parseEventKind startKind
    let ek ← parseEventKind endKind
    let (words, rest1) ← takeWords nWords rest
    match rest1 with
    | nNodes :: rest2 =>
      let (nodes, rest3) ← parseNodes nNodes rest2
      if !rest3.isEmpty then
        throw s!"unexpected trailing tokens: {rest3.length}"
      pure {
        prog := ⟨words, coreIdx, entry, wb, wt⟩
        cfg := ⟨divInt, divFrac, outBase, outCount, sideBase, sideCount,
          sOpt, sDir, oShr, aPull, pullThresh, fifoDepth, txPin, ownerLo, ownerHi⟩
        startEv := ⟨startPc, sk⟩
        endEv := ⟨endPc, ek⟩
        startNodeIdx := startNodeIdx
        claimedMinTicks := minTicks
        claimedMaxTicks := maxTicks
        claimedMinClk := minClk
        claimedMaxClk := maxClk
        nodes := nodes }
    | [] => throw "missing node count"
  | _ => throw "truncated certificate header"

private def handleLine (line : String) : IO UInt32 := do
  let trimmed := line.trimAscii.toString
  if trimmed.isEmpty then return 0
  let parts := (trimmed.splitOn " ").filter (· != "")
  match parts with
  | ["UART_TX_WORDS"] =>
    let ws := uartTxWordsRaw.map toString
    IO.println ("WORDS " ++ String.intercalate " " ws)
    return 0
  | "CERT" :: rest =>
    let parsed : Except String (List Nat) := rest.mapM fun tok =>
      match tok.toNat? with
      | some n => pure n
      | none => throw s!"invalid nat token: {tok}"
    match parsed >>= parseCert with
    | .error msg =>
      IO.println s!"PARSE_ERROR {msg}"
      return 2
    | .ok cert =>
      match checkCert cert with
      | .ok () =>
        IO.println s!"ACCEPT minTicks={cert.claimedMinTicks} maxTicks={cert.claimedMaxTicks} minClk={cert.claimedMinClk} maxClk={cert.claimedMaxClk}"
        return 0
      | .error err =>
        IO.println s!"REJECT {reprStr err}"
        return 1
  | _ =>
    IO.println s!"PARSE_ERROR unknown command"
    return 2

def main : IO UInt32 := do
  let stdin ← IO.getStdin
  let mut exitCode : UInt32 := 0
  repeat
    let line ← stdin.getLine
    if line.isEmpty then break
    let rc ← handleLine line
    if rc != 0 && exitCode == 0 then
      exitCode := rc
  return exitCode
