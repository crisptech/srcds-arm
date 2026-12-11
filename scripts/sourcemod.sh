#!/usr/bin/env bash
# Installs or upgrades Metamod:Source + SourceMod (pinned builds) into an instance.
# Upgrades keep your existing configs: cfg/ and addons/sourcemod/configs/ are never overwritten.
#   sudo sourcemod.sh NAME [--no-restart]
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
. "$HERE/common.sh"

require_root
[ $# -ge 1 ] || die "usage: sourcemod.sh NAME [--no-restart]"
load_instance "$1"
RESTART=1; [ "${2:-}" = "--no-restart" ] && RESTART=0

DEST="$GAMEDIR/cstrike"
[ -d "$DEST" ] || die "$DEST not found: install the game first"

fetch "$MMS_URL" "${DOWNLOAD_DIR}/${MMS_FILE}" "$MMS_SHA256"
fetch "$SM_URL" "${DOWNLOAD_DIR}/${SM_FILE}" "$SM_SHA256"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
# 'cp -a "$tmp/." "$DEST/"' below also gives $DEST the temp folder's owner and mode (root, 700),
# which locks the server out of its own game folder. Make the temp folder look like $DEST.
chown "$SRCDS_USER:$SRCDS_USER" "$tmp"; chmod 755 "$tmp"
tar -xzf "${DOWNLOAD_DIR}/${MMS_FILE}" -C "$tmp"
tar -xzf "${DOWNLOAD_DIR}/${SM_FILE}" -C "$tmp"

# Configs: copy only files that do not exist yet.
for d in cfg addons/sourcemod/configs; do
  if [ -d "$tmp/$d" ]; then
    mkdir -p "$DEST/$d"
    cp -Rn "$tmp/$d/." "$DEST/$d/"
    rm -rf "${tmp:?}/$d"
  fi
done
# Everything else (binaries, plugins, gamedata, translations): overwrite.
cp -a "$tmp/." "$DEST/"
chown -R "$SRCDS_USER:$SRCDS_USER" "$DEST/addons" "$DEST/cfg"

# Check that this build ships binaries for CS:S on the chosen architecture.
if [ "$ARCH" = x64 ]; then
  want=("addons/sourcemod/bin/x64/sourcemod.2.css.so")
else
  want=("addons/sourcemod/bin/sourcemod.2.css.so")
fi
missing=0
for f in "${want[@]}"; do
  if [ ! -f "$DEST/$f" ]; then
    warn "expected $f is missing"
    missing=1
  fi
done
if [ "$missing" = 1 ]; then
  warn "CS:S binaries found in this build:"
  find "$DEST/addons" -name '*css*.so' -printf '  %P\n' >&2 || true
  warn "if there is no ${ARCH} build for CS:S, re-run install.sh with --arch x86"
fi

log "installed ${MMS_FILE} + ${SM_FILE}"
if [ "$RESTART" = 1 ] && systemctl is-active --quiet "srcds@${NAME}"; then
  log "restarting srcds@${NAME}"
  systemctl restart "srcds@${NAME}"
fi
log "check with: python3 ${OPT_DIR}/tools/srcds_query.py rcon 127.0.0.1:${PORT} 'sm version' --password-file ${ETC_DIR}/${NAME}.rcon"
