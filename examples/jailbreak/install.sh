#!/usr/bin/env bash
# Turns an installed srcds-arm instance into a jailbreak server:
# SM_Hosties v2 (last requests, rebel tracking), jailbreak server settings and a map cycle.
#   sudo examples/jailbreak/install.sh NAME
# Needs SourceMod: run install.sh with --sourcemod (or scripts/sourcemod.sh NAME) first.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../scripts/common.sh
. "$HERE/../../scripts/common.sh"

HOSTIES_VERSION="2.2.0"
HOSTIES_URL="https://github.com/dataviruset/sm-hosties/releases/download/v${HOSTIES_VERSION}/sm-hosties-${HOSTIES_VERSION}.zip"
HOSTIES_SHA256=""

require_root
[ $# -eq 1 ] || die "usage: examples/jailbreak/install.sh NAME"
load_instance "$1"
DEST="$GAMEDIR/cstrike"
[ -d "$DEST/addons/sourcemod" ] || die "SourceMod is not installed in $NAME. Run: sudo ${OPT_DIR}/scripts/sourcemod.sh $NAME"
need_cmd unzip

# 1. SM_Hosties
fetch "$HOSTIES_URL" "${DOWNLOAD_DIR}/sm-hosties-${HOSTIES_VERSION}.zip" "$HOSTIES_SHA256"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
unzip -q "${DOWNLOAD_DIR}/sm-hosties-${HOSTIES_VERSION}.zip" -d "$tmp"
# The zip may or may not have a top-level folder: find the one that holds addons/.
root="$(dirname "$(find "$tmp" -maxdepth 3 -type d -name addons | head -n1)")"
[ -d "$root/addons" ] || die "unexpected sm-hosties zip layout"
# Keep an existing hosties config on upgrades.
[ -f "$DEST/cfg/sourcemod/sm_hosties2.cfg" ] && rm -f "$root/cfg/sourcemod/sm_hosties2.cfg"
cp -a "$root/." "$DEST/"
log "installed SM_Hosties ${HOSTIES_VERSION}"

# 1b. Our own plugins (plugins/*.sp), compiled with SourceMod's x86-64 compiler through box64.
scripting="$DEST/addons/sourcemod/scripting"
for sp in "$HERE"/../../plugins/*.sp; do
  [ -f "$sp" ] || continue
  base="$(basename "$sp" .sp)"
  box64 "$scripting/spcomp64" "$sp" "-i$scripting/include" "-o$DEST/addons/sourcemod/plugins/$base.smx" >/dev/null \
    || die "plugin $base did not compile"
  log "compiled plugin $base"
done

# 2. Server settings for jailbreak
install -m 644 "$HERE/cfg/jailbreak.cfg" "$DEST/cfg/jailbreak.cfg"
if ! grep -q '^exec jailbreak.cfg' "$DEST/cfg/server.cfg" 2>/dev/null; then
  printf '\n// added by srcds-arm jailbreak example\nexec jailbreak.cfg\n' >> "$DEST/cfg/server.cfg"
fi

# 3. Map cycle: only maps that are actually on the server (a missing map stops the rotation).
present=(); missing=()
while IFS= read -r m; do
  m="${m%%//*}"; m="$(echo "$m" | tr -d '[:space:]')"
  [ -n "$m" ] || continue
  if [ -f "$DEST/maps/$m.bsp" ]; then present+=("$m"); else missing+=("$m"); fi
done < "$HERE/mapcycle.txt"
if [ ${#present[@]} -gt 0 ]; then
  printf '%s\n' "${present[@]}" > "$DEST/cfg/mapcycle.txt"
  log "map cycle: ${present[*]}"
  sed -i "s/^MAP=.*/MAP=${present[0]}/" "${ETC_DIR}/${NAME}.env"
else
  warn "none of the jailbreak maps in mapcycle.txt are on the server yet"
fi
[ ${#missing[@]} -gt 0 ] && warn "not on the server (copy the .bsp into $DEST/maps/): ${missing[*]}"

chown -R "$SRCDS_USER:$SRCDS_USER" "$DEST"
if [ "${FASTDL:-0}" = 1 ]; then
  "${OPT_DIR}/scripts/fastdl-sync.sh" "$NAME"
fi
systemctl restart "srcds@${NAME}"
log "jailbreak setup done. Tune last requests in $DEST/cfg/sourcemod/sm_hosties2.cfg (created on first start)."
