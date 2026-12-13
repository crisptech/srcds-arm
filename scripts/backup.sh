#!/usr/bin/env bash
# Backs up a server's player data and settings into one archive:
#   - every SourceMod SQLite database (copied with SQLite's online backup, so it is safe while the
#     server runs, and integrity-checked),
#   - SourceMod data files (plugin data such as bans and reports),
#   - SourceMod configs (without the GeoIP database, which ships with SourceMod) and cfg/.
# Archives go to /var/backups/srcds-arm/NAME/ (root only); the newest --keep (default 7) are kept.
# The srcds-backup@NAME.timer runs this once a day.
#   sudo backup.sh NAME [--keep N]
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
. "$HERE/common.sh"

require_root
[ $# -ge 1 ] || die "usage: backup.sh NAME [--keep N]"
load_instance "$1"
shift
KEEP=7
while [ $# -gt 0 ]; do
  case "$1" in
    --keep) KEEP="${2:-}"; shift 2;;
    *) die "unknown option: $1";;
  esac
done
case "$KEEP" in ''|*[!0-9]*|0) die "--keep needs a number of 1 or more";; esac
need_cmd python3

GAME="$GAMEDIR/cstrike"
SM="$GAME/addons/sourcemod"
[ -d "$SM" ] || die "no SourceMod in $GAME"
OUT="${BACKUP_DIR:-/var/backups/srcds-arm}/$NAME"
install -d -m 700 "$OUT"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/sqlite"
dbs=0
for db in "$SM"/data/sqlite/*.sq3; do
  [ -f "$db" ] || continue
  python3 - "$db" "$tmp/sqlite/$(basename "$db")" <<'PY'
import sqlite3
import sys

src = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True, timeout=30)
dst = sqlite3.connect(sys.argv[2])
src.backup(dst)
ok = dst.execute("PRAGMA integrity_check").fetchone()[0]
dst.close()
src.close()
if ok != "ok":
    sys.exit(f"integrity check failed for {sys.argv[1]}: {ok}")
PY
  dbs=$((dbs + 1))
done

stamp="$(date -u +%Y%m%d-%H%M%S)"
archive="$OUT/${NAME}-${stamp}.tar.gz"
tar -czf "$archive.part" \
  -C "$tmp" sqlite \
  -C "$GAME" --exclude='addons/sourcemod/data/sqlite' --exclude='addons/sourcemod/configs/geoip' \
  addons/sourcemod/data addons/sourcemod/configs cfg
chmod 600 "$archive.part"
mv -f "$archive.part" "$archive"

# keep the newest $KEEP archives
removed=0
while IFS= read -r old; do
  rm -f "$old"
  removed=$((removed + 1))
done < <(find "$OUT" -maxdepth 1 -name "${NAME}-*.tar.gz" -printf '%T@ %p\n' | sort -rn | tail -n +"$((KEEP + 1))" | cut -d' ' -f2-)

log "backup $(basename "$archive"): $dbs database(s), $(( $(stat -c %s "$archive") / 1024 )) KB; removed $removed old, keeping $KEEP"
