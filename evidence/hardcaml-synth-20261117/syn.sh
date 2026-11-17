#!/bin/bash
# synthesis-only run of the release flow in checkout $1 (harden.sh prep, then LibreLane --to Yosys.Synthesis)
set -euo pipefail
W=$(realpath "$1"); cd "$W"
unset PYTHONPATH LIBRELANE_IMAGE_OVERRIDE STOP FIFO_LOG2
export PATH=$W/.venv-flow/bin:$PATH PDK_ROOT=$HOME/ttpdk PDK=ihp-sg13cmos5l PYTHONUNBUFFERED=1
docker image inspect ghcr.io/librelane/librelane:3.1.0.dev3 --format "{{.Id}}"
python3 flow/gen_config.py --preset submission --banks 3
python ./tt/tt_tool.py --create-user-config --ihp > /dev/null
git status --porcelain
mkdir -p runs/wokwi; date -u +%FT%TZ
python -m librelane --pdk-root "$PDK_ROOT" --docker-no-tty --dockerized --pdk-root "$PDK_ROOT" --pdk ihp-sg13cmos5l --manual-pdk \
  --run-tag wokwi --force-run-dir runs/wokwi --to Yosys.Synthesis src/config_merged.json > syn.log 2>&1
rc=$?; date -u +%FT%TZ; echo "rc=$rc"
