#!/usr/bin/env bash
# Sets an instance's tick rate. Counter-Strike: Source ignores -tickrate and always runs at 66.7, so
# for any other rate this builds and installs the tickrate Metamod:Source plugin (tickrate/), which
# makes the engine use the -tickrate the launcher passes. It also sets sv_maxupdaterate and
# sv_maxcmdrate in server.cfg so clients can use the higher rate. 66 removes the plugin again.
# Needs Metamod:Source (scripts/sourcemod.sh) and the 32-bit server (--arch x86) on an x86_64 machine.
# The first build installs a 32-bit compiler (g++-multilib) and fetches about 40 MB of sources.
#   sudo tickrate.sh NAME RATE        (RATE 10 to 128; 66 is the game's own rate)
# Restart the server afterwards: the engine reads the tick rate when a map starts.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
. "$HERE/common.sh"

require_root
[ $# -eq 2 ] || die "usage: tickrate.sh NAME RATE (10 to 128, 66 = the game's own)"
load_instance "$1"
RATE="$2"
case "$RATE" in ''|*[!0-9]*) die "RATE must be a whole number from 10 to 128";; esac
if [ "$RATE" -lt 10 ] || [ "$RATE" -gt 128 ]; then die "RATE must be from 10 to 128"; fi

ENV_FILE="${ETC_DIR}/${NAME}.env"
ADDONS="$GAMEDIR/cstrike/addons"
CFG="$GAMEDIR/cstrike/cfg/server.cfg"

# set_line FILE KEY LINE: replaces the line starting with KEY, or appends LINE.
set_line() {
  local file="$1" key="$2" line="$3"
  if grep -q "^${key}[ =]" "$file" 2>/dev/null; then
    sed -i "s|^${key}[ =].*|${line}|" "$file"
  else
    printf '%s\n' "$line" >> "$file"
  fi
}

set_line "$ENV_FILE" TICKRATE "TICKRATE=${RATE}"
if [ -f "$CFG" ]; then
  set_line "$CFG" sv_maxupdaterate "sv_maxupdaterate ${RATE}"
  set_line "$CFG" sv_maxcmdrate "sv_maxcmdrate ${RATE}"
  chown "$SRCDS_USER:$SRCDS_USER" "$CFG"
fi

if [ "$RATE" = 66 ]; then
  rm -rf "$ADDONS/tickrate" "$ADDONS/metamod/tickrate.vdf"
  log "tick rate back to the game's own 66 (plugin removed); restart srcds@${NAME} to apply"
  exit 0
fi

if [ "$ARCH" != x86 ] || ! native_x86; then die "the tickrate plugin is built for the 32-bit server on x86_64 only (--arch x86 on an x86_64 machine)"; fi
[ -d "$ADDONS/metamod" ] || die "Metamod:Source is not installed: run scripts/sourcemod.sh ${NAME} first"

if ! printf 'int main(){return 0;}\n' | g++ -m32 -x c++ - -o /dev/null >/dev/null 2>&1; then
  log "installing a 32-bit compiler (g++-multilib, about 90 MB)"
  apt-get install -y -qq --no-install-recommends g++-multilib git >/dev/null
fi

SRC="$OPT_DIR/tickrate"
[ -f "$SRC/build.sh" ] || die "missing $SRC/build.sh (re-run install.sh to update the toolkit)"
build="$(echo "$MMS_FILE" | sed -n 's/.*-git\([0-9][0-9]*\)-.*/\1/p')"
log "building the tickrate plugin (Metamod:Source build ${build:-latest})"
if ! MMS_BUILD="$build" bash "$SRC/build.sh" "" "" "$SRC/build" > "$SRC/build.log" 2>&1; then
  tail -n 30 "$SRC/build.log" >&2
  die "the tickrate plugin did not build (full log: $SRC/build.log)"
fi

install -d -o "$SRCDS_USER" -g "$SRCDS_USER" "$ADDONS/tickrate" "$ADDONS/tickrate/bin"
install -o "$SRCDS_USER" -g "$SRCDS_USER" -m 644 "$SRC/build/tickrate_mm_i486.so" "$ADDONS/tickrate/bin/"
install -o "$SRCDS_USER" -g "$SRCDS_USER" -m 644 "$SRC/tickrate.vdf" "$ADDONS/metamod/tickrate.vdf"
log "tick rate ${RATE} set up; restart srcds@${NAME} to apply (console: 'setting tickrate to ${RATE}.0')"
