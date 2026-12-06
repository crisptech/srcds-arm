#!/usr/bin/env bash
# Updates (or repairs) the game files of an instance and restarts it.
#   sudo update.sh NAME
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
. "$HERE/common.sh"

require_root
[ $# -eq 1 ] || die "usage: update.sh NAME"
load_instance "$1"

osarch=64; [ "$ARCH" = x86 ] && osarch=32
was_active=0
systemctl is-active --quiet "srcds@${NAME}" && was_active=1

if [ "$was_active" = 1 ]; then
  log "stopping srcds@${NAME}"
  systemctl stop "srcds@${NAME}"
fi
t0=$(date +%s)
"$HERE/fetch-game.sh" "$GAMEDIR" "$osarch"
log "validated in $(( $(date +%s) - t0 ))s"
if [ "$was_active" = 1 ]; then
  log "starting srcds@${NAME}"
  systemctl start "srcds@${NAME}"
fi
