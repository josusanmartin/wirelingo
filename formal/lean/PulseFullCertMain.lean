import Wirelingo.PulseTeachFull

open Wirelingo
open Wirelingo.PulseTeachFull

private def parseBool (n : Nat) : Except String Bool :=
  match n with
  | 0 => pure false
  | 1 => pure true
  | _ => throw s!"expected 0 or 1, got {n}"

private def takeWords : Nat → List Nat → Except String (List Nat × List Nat)
  | 0, rest => pure ([], rest)
  | n + 1, w :: rest => do
    if w ≥ 4294967296 then throw s!"word out of 32-bit range: {w}"
    let (ws, rem) ← takeWords n rest
    pure (w :: ws, rem)
  | _, [] => throw "truncated program words"

private def takeWindows : Nat → List Nat → Except String (List ReqWindow × List Nat)
  | 0, rest => pure ([], rest)
  | n + 1, lo :: hi :: rest => do
    let (ws, rem) ← takeWindows n rest
    pure (⟨lo, hi⟩ :: ws, rem)
  | _, _ => throw "truncated ReqWindow fields"

private def takeSegments : Nat → List Nat → Except String (List PulseSegment × List Nat)
  | 0, rest => pure ([], rest)
  | n + 1, lvl :: w :: rest => do
    let b ← parseBool lvl
    let (ss, rem) ← takeSegments n rest
    pure (⟨b, w⟩ :: ss, rem)
  | _, _ => throw "truncated PulseSegment fields"

private def parseFullCert (nums : List Nat) : Except String PulseFullCert := do
  match nums with
  | coreIdx :: entry :: wb :: wt :: divInt :: divFrac ::
    outBase :: outCount :: sideBase :: sideCount :: sideOpt :: sidePindir ::
    outShr :: autopull :: pullThresh :: fifoDepth :: txPin :: ownerLo :: ownerHi ::
    requestPin :: replyPin :: quietTicks :: turnaround ::
    replyStartPc :: replyEndPc :: totalReplyTicks :: minReplyClk :: maxReplyClk ::
    nWords :: rest =>
    let sOpt ← parseBool sideOpt
    let sDir ← parseBool sidePindir
    let oShr ← parseBool outShr
    let aPull ← parseBool autopull
    let (words, rest1) ← takeWords nWords rest
    match rest1 with
    | nWin :: rest2 =>
      let (wins, rest3) ← takeWindows nWin rest2
      match rest3 with
      | nSeg :: rest4 =>
        let (segs, rest5) ← takeSegments nSeg rest4
        if !rest5.isEmpty then throw s!"trailing tokens: {rest5.length}"
        pure {
          prog := ⟨words, coreIdx, entry, wb, wt⟩
          cfg := ⟨divInt, divFrac, outBase, outCount, sideBase, sideCount,
                  sOpt, sDir, oShr, aPull, pullThresh, fifoDepth, txPin, ownerLo, ownerHi⟩
          requestPin := requestPin
          replyPin := replyPin
          quietTicks := quietTicks
          reqWindows := wins
          turnaround := turnaround
          replySegs := segs
          replyStartPc := replyStartPc
          replyEndPc := replyEndPc
          claimedTotalReplyTicks := totalReplyTicks
          claimedMinReplyClk := minReplyClk
          claimedMaxReplyClk := maxReplyClk }
      | [] => throw "missing segment count"
    | [] => throw "missing window count"
  | _ => throw "truncated PULSE_FULL_CERT header"

private def parseNums (toks : List String) : Except String (List Nat) :=
  toks.mapM fun t =>
    match t.toNat? with
    | some n => pure n
    | none => throw s!"invalid integer token: {t}"

def main : IO UInt32 := do
  let stdin ← IO.getStdin
  let mut line := (← stdin.getLine).trimAscii.toString
  if line.isEmpty then
    IO.println "ERROR empty input"
    return 2
  let toks := line.splitOn " " |>.filter (!·.isEmpty)
  match toks with
  | "PULSE_FULL_CERT" :: rest =>
    match parseNums rest >>= parseFullCert with
    | .error msg =>
      IO.println s!"ERROR {msg}"
      return 2
    | .ok cert =>
      match checkPulseFullCert cert with
      | .ok () =>
        IO.println s!"ACCEPT wins={cert.reqWindows.length} segs={cert.replySegs.length} replyTicks={cert.claimedTotalReplyTicks} minClk={cert.claimedMinReplyClk} maxClk={cert.claimedMaxReplyClk}"
        return 0
      | .error e =>
        IO.println s!"REJECT {repr e}"
        return 1
  | _ =>
    IO.println "ERROR expected PULSE_FULL_CERT"
    return 2
