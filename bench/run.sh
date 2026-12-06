#!/usr/bin/env bash
# Benchmarks an installed srcds-arm instance: boot time, then load at several bot counts.
#   sudo bench/run.sh --name css --label ours-tuned [--bots 0,16,31] [--duration 600] [--boot-runs 3]
# Total time is about: boot-runs x ~1 min + bot counts x (duration + 60 s warm-up).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../scripts/common.sh
. "$HERE/../scripts/common.sh"

NAME="css"; LABEL=""; BOTS="0,16,31"; DURATION=600; BOOT_RUNS=3
while [ $# -gt 0 ]; do
  case "$1" in
    --name) NAME="$2"; shift 2;;
    --label) LABEL="$2"; shift 2;;
    --bots) BOTS="$2"; shift 2;;
    --duration) DURATION="$2"; shift 2;;
    --boot-runs) BOOT_RUNS="$2"; shift 2;;
    *) die "unknown option: $1";;
  esac
done
[ -n "$LABEL" ] || die "--label is required (e.g. ours-tuned, ours-default)"
require_root
load_instance "$NAME"

n_phases=$(echo "$BOTS" | tr ',' '\n' | wc -l)
log "estimated time: ~$(( (BOOT_RUNS * 60 + n_phases * (DURATION + 60)) / 60 )) minutes"

if [ "$BOOT_RUNS" -gt 0 ]; then
  python3 "$HERE/bench.py" boot --label "$LABEL" --port "$PORT" \
    --restart "systemctl restart srcds@${NAME}" --runs "$BOOT_RUNS"
fi
python3 "$HERE/bench.py" load --label "$LABEL" --port "$PORT" \
  --password-file "${ETC_DIR}/${NAME}.rcon" --service "srcds@${NAME}" \
  --bots "$BOTS" --duration "$DURATION"
log "summary: python3 $HERE/report.py $HERE/results/*.csv"
