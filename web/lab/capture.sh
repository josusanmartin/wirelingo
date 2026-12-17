#!/usr/bin/env bash
# Run from any directory. All outputs go to the supplied scratch directory.
set -euo pipefail
lab=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$lab/../.." && pwd)
mkdir -p "$1"
export CAPTURES=$(cd "$1" && pwd)
export PYTHONDONTWRITEBYTECODE=1
export PYTHONPATH="$lab/src:$root/test:$root/tools"
cd "$root/test"
run_sim() {
  local path="$CAPTURES/$1" tests=$2 module=$3 period=$4
  make TB=top SIM=icarus IMEM=sram FST=-none GATES=no SIM_BUILD="$path.sim" \
    PE_NCORES=3 PE_NBANKS=3 PE_FIFO_LOG2=3 PE_CLK_NS="$period" \
    COCOTB_TEST_MODULES="$module" COCOTB_RESULTS_FILE="$path.xml" > "$path.log" 2>&1 || { tail -40 "$path.log"; exit 1; }
  python3 check_results.py "$path.xml" "$tests"
}
if [[ ${2:-all} != usb ]]; then run_sim ethernet 2 eth_capture 20; fi
if [[ ${2:-all} != ethernet ]]; then
  for SPEED in full low; do
    for MODE in loss ack crc descriptor; do
      export SPEED MODE RESULT="$CAPTURES/$SPEED-$MODE.json"
      run_sim "$SPEED-$MODE" 1 scope_capture 20.834
    done
  done
fi
