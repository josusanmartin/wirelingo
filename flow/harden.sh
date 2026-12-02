#!/bin/bash
# Harden HEAD in its own git worktree with Tiny Tapeout's flow (LibreLane, ~2 h).
#
#   flow/harden.sh NAME [NCORES] [-- gen_config.py options]
#
# The worktree is <parent of this repo>/protoemu-exp-NAME (PROTOEMU_EXP_DIR
# overrides the parent); an existing run is never overwritten. NCORES (1-4,
# default src/project.v's PE_NCORES) sets PE_NCORES and the number of SRAM
# banks; the committed core count uses the submission preset, any other the
# experiment one. The tile (info.yaml's tiles:) must exist in tt/. Writes exp.log and
# result.txt (exit status, commit, signoff summary) in the worktree and exits
# with the flow's status, or 1 if flow/signoff.py fails it. Needs .venv-flow and
# PDK_ROOT (default ~/ttpdk). FIFO_LOG2=2|3 overrides the FIFO depth.
# STOP=grt stops after global routing (~45 min), STOP=cts after clock-tree synthesis,
# STOP=dpl after detailed placement (~10 min), for routability experiments;
# result.txt then has the congestion report or the placement wirelength. A STOP
# run uses the experiment preset, so on a commit whose submission preset is a
# tuned set (gen_config.py SUBMISSION_TUNED, the 2-core fallback) it is untuned
# unless the options name the set (-- --tuned NAME).
set -euo pipefail
NAME=${1:?usage: flow/harden.sh NAME [NCORES] [-- gen_config options]}
shift
REPO=$(git -C "$(dirname "$0")" rev-parse --show-toplevel)
NC0=$(sed -n 's/^`define PE_NCORES \([0-9]\)$/\1/p' "$REPO/src/project.v")
[[ $NC0 =~ ^[1-4]$ ]] || { echo "src/project.v: no PE_NCORES"; exit 2; }
NC=$NC0
if [[ ${1:-} =~ ^[0-9]+$ ]]; then NC=$1; shift; fi
[[ $NC =~ ^[1-4]$ ]] || { echo "NCORES must be 1..4"; exit 2; }
[[ $NAME =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]] || { echo "unsafe run name"; exit 2; }
[[ ${FIFO_LOG2:-3} =~ ^[23]$ ]] || { echo "FIFO_LOG2 must be 2 or 3"; exit 2; }
[ "${1:-}" = "--" ] && shift

W=${PROTOEMU_EXP_DIR:-$(dirname "$REPO")}/protoemu-exp-$NAME
if [ -e "$W" ]; then
  echo "$W exists; select a new run name"
  exit 2
fi
[ -d "$REPO/tt" ] || { echo "$REPO/tt (tt-support-tools) is missing"; exit 2; }
TILE=$(sed -n 's/^  tiles: "\([0-9]*x[0-9]*\)".*$/\1/p' "$REPO/info.yaml")
grep -q "^$TILE: " "$REPO/tt/tech/ihp-sg13cmos5l/tile_sizes.yaml" 2>/dev/null \
  && [ -f "$REPO/tt/tech/ihp-sg13cmos5l/def/tt_block_${TILE}_pgvdd.def" ] \
  || { echo "$REPO/tt has no IHP tile '$TILE' (info.yaml)"; exit 2; }
# an outer python path or image override would run other code than the tree's (clean_tree.py)
for v in PYTHONPATH LIBRELANE_IMAGE_OVERRIDE; do
  [ -z "${!v:-}" ] || { echo "$v is set: unset it to harden (the run would not be the tree's build)"; exit 2; }
done
if [ -n "$(git -C "$REPO" status --porcelain)" ]; then
  echo "source tree is dirty: commit what you want hardened (a run is a commit)"
  exit 2
fi

git -c core.hooksPath=/dev/null -C "$REPO" worktree add -q --detach "$W" HEAD     # no hooks run
cd "$W"
# tt-support-tools without bytecode: none may exist when the clean-tree receipt starts
tar -C "$REPO" --exclude=__pycache__ --exclude='*.pyc' -cf - tt | tar -xf -
# the release identity: the worktree's commit, tree and status, tt/, the image
# ID and the PDK, before anything is generated (flow/clean_tree.py)
export PATH=${FLOW_VENV:-$REPO/.venv-flow}/bin:$PATH PDK_ROOT=${PDK_ROOT:-$HOME/ttpdk} PDK=ihp-sg13cmos5l
LLV=$(cd / && PYTHONDONTWRITEBYTECODE=1 python -c 'import librelane; print(librelane.__version__)')
python3 flow/clean_tree.py start "$W" --image "ghcr.io/librelane/librelane:$LLV" --pdk-root "$PDK_ROOT" \
  --argv "$NAME" "$NC" "$@" || exit 2
PRESET=submission
if [ "$NC" != "$NC0" ] || [ -n "${STOP:-}" ]; then PRESET=experiment; fi
python3 flow/gen_config.py --preset "$PRESET" --banks "$NC" "$@"
sed -i "s/^\`define PE_NCORES [0-9]\$/\`define PE_NCORES $NC/" src/project.v
grep -q "^\`define PE_NCORES $NC\$" src/project.v || { echo "could not set PE_NCORES in src/project.v"; exit 2; }
if [ -n "${FIFO_LOG2:-}" ]; then                 # optional: FIFO depth 2**FIFO_LOG2
  sed -i "s/^\`define PE_FIFO_LOG2 [0-9]\$/\`define PE_FIFO_LOG2 $FIFO_LOG2/" src/project.v
  grep -q "^\`define PE_FIFO_LOG2 $FIFO_LOG2\$" src/project.v || { echo "could not set PE_FIFO_LOG2"; exit 2; }
fi

if grep -q -- "--pdk" tt/tt_tool.py; then TT_PDK_ARGS=(--pdk ihp-sg13cmos5l); else TT_PDK_ARGS=(--ihp); fi
python ./tt/tt_tool.py --create-user-config "${TT_PDK_ARGS[@]}" > /dev/null
python3 flow/clean_tree.py generated "$W" || exit 2
rc=0
# LibreLane prints its container command and then execs docker without a flush:
# unbuffered, the command (and the image it names) reaches exp.log (clean_tree.py)
export PYTHONUNBUFFERED=1
if [ -n "${STOP:-}" ]; then
  case $STOP in grt) TO=OpenROAD.GlobalRouting ;; cts) TO=OpenROAD.CTS ;; dpl) TO=OpenROAD.DetailedPlacement ;;
    *) echo "STOP=grt|cts|dpl"; exit 2 ;; esac
  mkdir -p runs/wokwi
  MANUAL_PDK=()
  [ -d "$PDK_ROOT/ciel" ] || MANUAL_PDK=(--manual-pdk)
  python -m librelane --pdk-root "$PDK_ROOT" --docker-no-tty --dockerized --pdk ihp-sg13cmos5l "${MANUAL_PDK[@]}" \
    --run-tag wokwi --force-run-dir runs/wokwi --to $TO src/config_merged.json > exp.log 2>&1 || rc=$?
else
  python ./tt/tt_tool.py --harden "${TT_PDK_ARGS[@]}" > exp.log 2>&1 || rc=$?
fi
{
  echo "flow exit status: $rc"
  git log --oneline -1
  echo "tiles $TILE, cores $NC, preset $PRESET${*:+ with options $*}, FIFO_LOG2 ${FIFO_LOG2:-3}, STOP ${STOP:-none}"
  python3 flow/clean_tree.py show "$W" || true
  python3 -c 'import json; d=json.load(open("src/config.json")); print("macros", {"bank" + k.split("[")[1][0]: v["location"] for k, v in d["MACROS"]["RM_IHPSG13_1P_256x32_c2_bm_bist"]["instances"].items()}, "period", d["CLOCK_PERIOD"], "density", d["PL_TARGET_DENSITY_PCT"])'
  grep -E "Flow complete|flow failed|ERROR" exp.log | grep -v PSM-0069 | tail -3 || true
  grep -E "GPL-0019|design__instance__utilization" exp.log | tail -2 || true
  grep -A10 "Final congestion report" exp.log | grep -E "Metal[234] |Total " | tail -4 || true
  grep -h "DPL-0022" runs/wokwi/*-openroad-detailedplacement/*.log 2>/dev/null | tail -1 || true
  if [ -z "${STOP:-}" ]; then
    python3 flow/signoff.py runs/wokwi || { [ "$rc" = 0 ] && rc=1; }
  fi
} > result.txt
exit $rc
