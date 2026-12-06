#!/usr/bin/env bash
# Container entrypoint: download/validate the game on first start (or with UPDATE=1),
# write the instance config from environment variables, then run srcds as the srcds user.
set -euo pipefail

# shellcheck source=../scripts/common.sh
. /opt/srcds-arm/scripts/common.sh

validate_name "$NAME"
GAMEDIR="${SRCDS_HOME}/${NAME}"
osarch=64; [ "$ARCH" = x86 ] && osarch=32

if [ ! -f "$GAMEDIR/.srcds-arm-installed" ] || [ "${UPDATE:-0}" = 1 ]; then
  /opt/srcds-arm/scripts/fetch-game.sh "$GAMEDIR" "$osarch"
  touch "$GAMEDIR/.srcds-arm-installed"
fi

# Steam client library
if [ "$ARCH" = x64 ]; then sdk="$SRCDS_HOME/.steam/sdk64"; lib=linux64; src="$GAMEDIR/bin/linux64/steamclient.so"
else sdk="$SRCDS_HOME/.steam/sdk32"; lib=linux32; src="$GAMEDIR/bin/steamclient.so"; fi
mkdir -p "$sdk" "$SRCDS_HOME/.cache/box64"
if [ -f "$src" ]; then
  ln -sf "$src" "$sdk/steamclient.so"
elif [ ! -f "$sdk/steamclient.so" ]; then
  fetch "$STEAMCMD_URL" "${DOWNLOAD_DIR}/steamcmd_linux.tar.gz"
  tar -xzf "${DOWNLOAD_DIR}/steamcmd_linux.tar.gz" -C "$sdk" --strip-components=1 "${lib}/steamclient.so"
fi

mkdir -p "$ETC_DIR"
cat > "${ETC_DIR}/${NAME}.env" <<EOF
NAME=${NAME}
GAMEDIR=${GAMEDIR}
ARCH=${ARCH}
PORT=${PORT}
CLIENT_PORT=$((PORT - 10))
TV_PORT=$((PORT + 5))
SLOTS=${SLOTS}
MAP=${MAP}
BOX64_PROFILE=${BOX64_PROFILE}
EXTRA_ARGS="${EXTRA_ARGS}"
EOF

# RCON password: RCON_PASSWORD env, or generated once and kept on the volume.
rconf="${SRCDS_HOME}/.rcon-${NAME}"
if [ -n "${RCON_PASSWORD:-}" ]; then
  printf '%s' "$RCON_PASSWORD" > "$rconf"
elif [ ! -s "$rconf" ]; then
  head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' > "$rconf"
  log "generated RCON password, read it with: docker exec <container> cat $rconf"
fi
chmod 600 "$rconf"
mkdir -p "$GAMEDIR/cstrike/cfg"
printf 'rcon_password "%s"\n' "$(cat "$rconf")" > "$GAMEDIR/cstrike/cfg/srcds-arm.cfg"
chmod 600 "$GAMEDIR/cstrike/cfg/srcds-arm.cfg"

chown -R "$SRCDS_USER:$SRCDS_USER" "$SRCDS_HOME"
exec runuser -u "$SRCDS_USER" -- /opt/srcds-arm/scripts/srcds-start "$NAME"
