#!/usr/bin/env bash
# Compresses custom content (maps, materials, models, sounds) to .bz2 for FastDL.
# Only new or changed files are compressed. Run after adding maps or content.
#   sudo fastdl-sync.sh NAME
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
. "$HERE/common.sh"

require_root
[ $# -eq 1 ] || die "usage: fastdl-sync.sh NAME"
load_instance "$1"

SRC="$GAMEDIR/cstrike"
OUT="/srv/srcds-fastdl/${NAME}/cstrike"
mkdir -p "$OUT"

count=0; bytes_in=0; bytes_out=0
while IFS= read -r -d '' f; do
  rel="${f#"$SRC"/}"
  dst="$OUT/$rel.bz2"
  if [ ! -f "$dst" ] || [ "$f" -nt "$dst" ]; then
    mkdir -p "$(dirname "$dst")"
    nice -n 10 bzip2 -9 -c "$f" > "$dst.part" && mv -f "$dst.part" "$dst"
    count=$((count + 1))
    bytes_in=$((bytes_in + $(stat -c %s "$f")))
    bytes_out=$((bytes_out + $(stat -c %s "$dst")))
  fi
done < <(find "$SRC/maps" "$SRC/materials" "$SRC/models" "$SRC/sound" "$SRC/particles" "$SRC/resource" \
           -type f \( -iname '*.bsp' -o -iname '*.vtf' -o -iname '*.vmt' -o -iname '*.mdl' -o -iname '*.vvd' \
           -o -iname '*.vtx' -o -iname '*.phy' -o -iname '*.wav' -o -iname '*.mp3' -o -iname '*.pcf' \) \
           -print0 2>/dev/null)

chown -R "$SRCDS_USER:$SRCDS_USER" "/srv/srcds-fastdl/${NAME}"
if [ "$count" -gt 0 ]; then
  log "compressed $count file(s): $((bytes_in / 1048576)) MB -> $((bytes_out / 1048576)) MB"
else
  log "FastDL is up to date"
fi
