#!/usr/bin/env bash
# srcds-arm installer: Counter-Strike: Source dedicated server on ARM64 Linux (through box64)
# or on a normal x86_64 Linux server (native, no emulation).
#
#   git clone https://github.com/crisptech/srcds-arm && cd srcds-arm
#   sudo ./install.sh --name css --slots 32 --sourcemod
#
# Safe to re-run: every step checks what is already there.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/common.sh
. "$HERE/scripts/common.sh"

NAME="css"
PORT="27015"
SLOTS="24"
MAP="de_dust2"
ARCH="x64"
BOX64_PROFILE="tuned"
SOURCEMOD=0
SOURCETV=0
FASTDL=0
FASTDL_PORT="27080"
PUBLIC_IP=""
FIREWALL=1
START=1
ADMIN=1
SKIP_DOWNLOAD=0
DAILY_RESTART="05:00"
TICKRATE="66"

usage() {
  cat <<EOF
srcds-arm ${SRCDS_ARM_VERSION}: Counter-Strike: Source server on ARM64 (box64)

Usage: sudo ./install.sh [options]

  --name NAME          instance name, used for paths and the service (default: ${NAME})
  --port PORT          game port, UDP+TCP (default: ${PORT})
  --slots N            max players (default: ${SLOTS})
  --map MAP            start map (default: ${MAP})
  --arch x64|x86       server build to run: x64 (default) or x86 (32-bit; on ARM through box32)
  --box64 tuned|default  ARM only: our tuned box64 profile (default) or box64 defaults
  --sourcemod          also install Metamod:Source + SourceMod
  --sourcetv           open the SourceTV port (game port + 5)
  --fastdl             serve custom maps/materials over HTTP with nginx
  --fastdl-port PORT   FastDL HTTP port (default: ${FASTDL_PORT})
  --public-ip IP       public IP for sv_downloadurl (auto-detected with --fastdl if omitted)
  --daily-restart HH:MM  watchdog restarts the server once a day at this time when nobody is on,
                       or 'off' (default: ${DAILY_RESTART}, server time zone)
  --tickrate N         server tick rate, 10..128 (default: 66, the game's own). Other rates need
                       --sourcemod and --arch x86 on x86_64: builds the tickrate plugin (tickrate/)
  --no-firewall        do not touch iptables/ufw
  --no-start           install everything but do not start the service
  --no-admin           do not install the admin panel (srcds-admin, 127.0.0.1 only)
  --skip-download      do not download/validate game files (re-configure only)
  -h, --help           show this help

After install:  systemctl status srcds@NAME   |   journalctl -u srcds@NAME -f
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --name) NAME="$2"; shift 2;;
    --port) PORT="$2"; shift 2;;
    --slots) SLOTS="$2"; shift 2;;
    --map) MAP="$2"; shift 2;;
    --arch) ARCH="$2"; shift 2;;
    --box64) BOX64_PROFILE="$2"; shift 2;;
    --sourcemod) SOURCEMOD=1; shift;;
    --sourcetv) SOURCETV=1; shift;;
    --fastdl) FASTDL=1; shift;;
    --fastdl-port) FASTDL_PORT="$2"; shift 2;;
    --public-ip) PUBLIC_IP="$2"; shift 2;;
    --daily-restart) DAILY_RESTART="$2"; shift 2;;
    --tickrate) TICKRATE="$2"; shift 2;;
    --no-firewall) FIREWALL=0; shift;;
    --no-start) START=0; shift;;
    --no-admin) ADMIN=0; shift;;
    --skip-download) SKIP_DOWNLOAD=1; shift;;
    -h|--help) usage; exit 0;;
    *) usage >&2; die "unknown option: $1";;
  esac
done

validate_name "$NAME"
case "$ARCH" in x64|x86) ;; *) die "--arch must be x64 or x86";; esac
case "$BOX64_PROFILE" in tuned|default) ;; *) die "--box64 must be tuned or default";; esac
for n in "$PORT" "$SLOTS" "$FASTDL_PORT"; do
  case "$n" in ''|*[!0-9]*) die "not a number: '$n'";; esac
done
if [ "$SLOTS" -lt 1 ] || [ "$SLOTS" -gt 64 ]; then die "--slots must be 1..64"; fi
case "$MAP" in ''|*[!A-Za-z0-9_-]*) die "invalid map name '$MAP'";; esac
case "$DAILY_RESTART" in off|[0-9]:[0-5][0-9]|[01][0-9]:[0-5][0-9]|2[0-3]:[0-5][0-9]) ;;
  *) die "--daily-restart must look like 05:00 or be 'off'";; esac
case "$TICKRATE" in ''|*[!0-9]*) die "--tickrate must be a whole number from 10 to 128";; esac
if [ "$TICKRATE" -lt 10 ] || [ "$TICKRATE" -gt 128 ]; then die "--tickrate must be 10..128"; fi
if [ "$TICKRATE" != 66 ]; then
  [ "$SOURCEMOD" = 1 ] || die "--tickrate other than 66 needs --sourcemod (the tickrate plugin runs on Metamod:Source)"
  if [ "$ARCH" != x86 ] || [ "$(uname -m)" != x86_64 ]; then die "--tickrate other than 66 works with --arch x86 on an x86_64 machine only"; fi
fi

GAMEDIR="${SRCDS_HOME}/${NAME}"
TV_PORT=$((PORT + 5))
CLIENT_PORT=$((PORT - 10))

# ---------------------------------------------------------------------------
preflight() {
  require_root
  local m; m="$(uname -m)"
  case "$m" in
    aarch64) ;;
    x86_64) log "x86_64 machine: srcds runs natively, box64 is not needed" ;;
    *) [ "${SRCDS_ARM_ALLOW_ANY_ARCH:-0}" = "1" ] || die "this machine is $m; srcds-arm supports aarch64 and x86_64" ;;
  esac
  need_cmd apt-get
  need_cmd systemctl
}

install_packages() {
  log "installing packages"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  local pkgs=(ca-certificates curl unzip python3 bzip2 iptables procps)
  if native_x86; then
    # The 32-bit server (and SourceMod's 32-bit parts) need the 32-bit C/C++ runtime.
    pkgs+=(lib32gcc-s1 lib32stdc++6 lib32z1)
  else
    pkgs+=(git cmake make gcc g++)   # to build box64
  fi
  apt-get install -y -qq --no-install-recommends "${pkgs[@]}" >/dev/null
}

install_box64() {
  native_x86 && return 0
  local want="${BOX64_VERSION#v}"
  if command -v box64 >/dev/null 2>&1 && grep -q "v${want}" <<<"$(box64 --version 2>/dev/null)"; then
    log "box64 ${BOX64_VERSION} already installed"
    return
  fi
  log "building box64 ${BOX64_VERSION} from source (takes 5-15 minutes on 2 cores)"
  local src="${OPT_DIR}/src/box64"
  rm -rf "$src"
  mkdir -p "${OPT_DIR}/src"
  git clone -q --depth 1 --branch "$BOX64_VERSION" "$BOX64_REPO" "$src"
  mkdir -p "$src/build"
  (
    cd "$src/build"
    cmake .. -DARM_DYNAREC=ON -DCMAKE_BUILD_TYPE=RelWithDebInfo -DBOX32=ON -DBOX32_BINFMT=ON >/dev/null
    make -j"$(nproc)" >/dev/null
    make install >/dev/null
  )
  systemctl restart systemd-binfmt 2>/dev/null || true
  box64 --version | head -n1
}

create_user() {
  if ! id "$SRCDS_USER" >/dev/null 2>&1; then
    log "creating user ${SRCDS_USER} (home ${SRCDS_HOME})"
    useradd --system --create-home --home-dir "$SRCDS_HOME" --shell /usr/sbin/nologin "$SRCDS_USER"
  fi
  mkdir -p "$SRCDS_HOME/.cache/box64"
  chown -R "$SRCDS_USER:$SRCDS_USER" "$SRCDS_HOME/.cache"
}

install_toolkit() {
  log "installing toolkit to ${OPT_DIR}"
  mkdir -p "$OPT_DIR" "$ETC_DIR"
  local d
  for d in scripts tools bench box64 systemd fastdl admin tickrate; do
    rm -rf "${OPT_DIR:?}/$d"
    cp -R "$HERE/$d" "$OPT_DIR/$d"
  done
  chmod 755 "$OPT_DIR"/scripts/*.sh "$OPT_DIR/scripts/srcds-start" "$OPT_DIR/scripts/srcds-watchdog" "$OPT_DIR"/bench/*.sh
  install -m 644 "$HERE/box64/srcds.box64rc" "$ETC_DIR/srcds.box64rc"
  : > "$ETC_DIR/empty.box64rc"
  echo "$SRCDS_ARM_VERSION" > "$OPT_DIR/VERSION"
}

install_depotdownloader() {
  local dir="${OPT_DIR}/depotdownloader"
  if [ -x "$dir/DepotDownloader" ] && [ "$(cat "$dir/.version" 2>/dev/null)" = "$DEPOTDL_VERSION" ]; then
    return
  fi
  local zip="${DOWNLOAD_DIR}/DepotDownloader-${DEPOTDL_VERSION}-${DEPOTDL_PLATFORM}.zip"
  fetch "$DEPOTDL_URL" "$zip" "$DEPOTDL_SHA256"
  rm -rf "$dir"; mkdir -p "$dir"
  unzip -q -o "$zip" -d "$dir"
  chmod 755 "$dir/DepotDownloader"
  echo "$DEPOTDL_VERSION" > "$dir/.version"
}

download_game() {
  mkdir -p "$GAMEDIR"
  chown "$SRCDS_USER:$SRCDS_USER" "$GAMEDIR"
  if [ "$SKIP_DOWNLOAD" = 1 ]; then
    log "skipping game download (--skip-download)"
    return
  fi
  local osarch=64; [ "$ARCH" = x86 ] && osarch=32
  log "downloading/validating CS:S server (app ${CSS_APPID}, linux ${osarch}-bit) into ${GAMEDIR}"
  local t0; t0=$(date +%s)
  "$OPT_DIR/scripts/fetch-game.sh" "$GAMEDIR" "$osarch"
  log "game files ready in $(( $(date +%s) - t0 ))s"
}

# srcds looks for the Steam client library in ~/.steam/sdk64 (or sdk32).
link_steamclient() {
  local sdk lib found=""
  if [ "$ARCH" = x64 ]; then sdk="$SRCDS_HOME/.steam/sdk64"; lib="linux64"
  else sdk="$SRCDS_HOME/.steam/sdk32"; lib="linux32"; fi
  mkdir -p "$sdk"
  if native_x86; then
    # The steamclient.so that comes with the game is too old: srcds crashes (SIGSEGV) right after
    # "Initializing Steam libraries". SteamCMD fetches the current one the first time it runs.
    local scmd="$SRCDS_HOME/steamcmd"
    if [ ! -f "$scmd/$lib/steamclient.so" ]; then
      fetch "$STEAMCMD_URL" "${DOWNLOAD_DIR}/steamcmd_linux.tar.gz"
      mkdir -p "$scmd"
      tar -xzf "${DOWNLOAD_DIR}/steamcmd_linux.tar.gz" -C "$scmd"
      chown -R "$SRCDS_USER:$SRCDS_USER" "$scmd"
      log "running SteamCMD once to get the current steamclient.so"
      run_as_srcds env HOME="$SRCDS_HOME" "$scmd/steamcmd.sh" +quit >/dev/null 2>&1 || true
    fi
    [ -f "$scmd/$lib/steamclient.so" ] || die "SteamCMD did not produce $scmd/$lib/steamclient.so"
    found="$scmd/$lib/steamclient.so"
    ln -sf "$found" "$sdk/steamclient.so"
  elif [ "$ARCH" = x64 ] && [ -f "$GAMEDIR/bin/linux64/steamclient.so" ]; then
    found="$GAMEDIR/bin/linux64/steamclient.so"
  elif [ "$ARCH" = x86 ] && [ -f "$GAMEDIR/bin/steamclient.so" ]; then
    found="$GAMEDIR/bin/steamclient.so"
  fi
  if [ -z "$found" ]; then
    # Not shipped with the server: take it from the SteamCMD tarball (no need to run SteamCMD).
    fetch "$STEAMCMD_URL" "${DOWNLOAD_DIR}/steamcmd_linux.tar.gz"
    tar -xzf "${DOWNLOAD_DIR}/steamcmd_linux.tar.gz" -C "$sdk" --strip-components=1 "${lib}/steamclient.so"
    found="$sdk/steamclient.so"
  else
    ln -sf "$found" "$sdk/steamclient.so"
  fi
  chown -R "$SRCDS_USER:$SRCDS_USER" "$SRCDS_HOME/.steam"
  log "steamclient.so: $found"
}

write_config() {
  log "writing ${ETC_DIR}/${NAME}.env"
  cat > "${ETC_DIR}/${NAME}.env" <<EOF
# srcds-arm instance '${NAME}'. Re-run install.sh to change, or edit and restart srcds@${NAME}.
NAME=${NAME}
GAMEDIR=${GAMEDIR}
ARCH=${ARCH}
PORT=${PORT}
CLIENT_PORT=${CLIENT_PORT}
TV_PORT=${TV_PORT}
SLOTS=${SLOTS}
MAP=${MAP}
BOX64_PROFILE=${BOX64_PROFILE}
FASTDL=${FASTDL}
FASTDL_PORT=${FASTDL_PORT}
# Watchdog: restart once a day at this time (server time zone) when nobody is on, or 'off'
DAILY_RESTART=${DAILY_RESTART}
# Tick rate (scripts/tickrate.sh NAME RATE changes it; other than 66 needs the tickrate plugin)
TICKRATE=${TICKRATE}
# Extra srcds arguments, e.g. EXTRA_ARGS="+sv_lan 0 +sv_pure 1"
EXTRA_ARGS=
EOF
  chmod 644 "${ETC_DIR}/${NAME}.env"

  # RCON password: generated once, kept in /etc (root:srcds 0640), handed to the game via a cfg
  # that only the server user can read. Never put it on the command line (visible in ps).
  local rconf="${ETC_DIR}/${NAME}.rcon"
  if [ ! -s "$rconf" ]; then
    head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' > "$rconf"
  fi
  chown "root:$SRCDS_USER" "$rconf"; chmod 640 "$rconf"

  local cfgdir="$GAMEDIR/cstrike/cfg"
  mkdir -p "$cfgdir"
  {
    echo "// Written by srcds-arm install.sh. Do not edit: re-run the installer."
    echo "rcon_password \"$(cat "$rconf")\""
    if [ "$FASTDL" = 1 ] && [ -n "$PUBLIC_IP" ]; then
      echo "sv_downloadurl \"http://${PUBLIC_IP}:${FASTDL_PORT}/cstrike/\""
      echo "sv_allowdownload 1"
    fi
  } > "$cfgdir/srcds-arm.cfg"
  chmod 600 "$cfgdir/srcds-arm.cfg"

  if [ ! -f "$cfgdir/server.cfg" ]; then
    cat > "$cfgdir/server.cfg" <<'EOF'
// Starter server.cfg from srcds-arm. Edit freely; the installer will not overwrite it.
hostname "CS:S on ARM (srcds-arm)"
sv_region 255
sv_lan 0
sv_cheats 0
sv_pure 0
sv_allowupload 1
sv_minrate 20000
sv_maxrate 0
sv_mincmdrate 66
sv_minupdaterate 66
mp_timelimit 30
log on
EOF
  fi
  chown -R "$SRCDS_USER:$SRCDS_USER" "$GAMEDIR/cstrike"
}

setup_firewall() {
  [ "$FIREWALL" = 1 ] || { log "skipping firewall (--no-firewall)"; return; }
  local args=("udp:$PORT" "tcp:$PORT")
  [ "$SOURCETV" = 1 ] && args+=("udp:$TV_PORT")
  [ "$FASTDL" = 1 ] && args+=("tcp:$FASTDL_PORT")
  "$OPT_DIR/scripts/firewall.sh" "${args[@]}"
}

setup_fastdl() {
  [ "$FASTDL" = 1 ] || return 0
  log "setting up FastDL (nginx on port ${FASTDL_PORT})"
  apt-get install -y -qq --no-install-recommends nginx >/dev/null
  local root="/srv/srcds-fastdl/${NAME}"
  mkdir -p "$root/cstrike"
  chown -R "$SRCDS_USER:$SRCDS_USER" /srv/srcds-fastdl
  sed -e "s|@PORT@|${FASTDL_PORT}|g" -e "s|@ROOT@|${root}|g" -e "s|@NAME@|${NAME}|g" \
    "$HERE/fastdl/nginx.conf" > "/etc/nginx/sites-available/srcds-fastdl-${NAME}"
  ln -sf "/etc/nginx/sites-available/srcds-fastdl-${NAME}" "/etc/nginx/sites-enabled/srcds-fastdl-${NAME}"
  nginx -t >/dev/null 2>&1 || die "nginx config test failed (nginx -t)"
  systemctl enable --now nginx >/dev/null 2>&1
  systemctl reload nginx
  if [ -z "$PUBLIC_IP" ]; then
    PUBLIC_IP="$(curl -fsS --max-time 5 https://checkip.amazonaws.com 2>/dev/null | tr -dc '0-9.')" || true
    [ -n "$PUBLIC_IP" ] || warn "could not detect the public IP; pass --public-ip and re-run to set sv_downloadurl"
  fi
}

install_service() {
  install -m 644 "$HERE/systemd/srcds@.service" /etc/systemd/system/srcds@.service
  install -m 644 "$HERE/systemd/srcds-watchdog@.service" /etc/systemd/system/srcds-watchdog@.service
  install -m 644 "$HERE/systemd/srcds-backup@.service" /etc/systemd/system/srcds-backup@.service
  install -m 644 "$HERE/systemd/srcds-backup@.timer" /etc/systemd/system/srcds-backup@.timer
  if [ -d /etc/needrestart ]; then
    # automatic upgrades must not restart the game server mid-game
    install -d /etc/needrestart/conf.d
    install -m 644 "$HERE/systemd/needrestart-srcds-arm.conf" /etc/needrestart/conf.d/srcds-arm.conf
  fi
  systemctl daemon-reload
  systemctl enable "srcds@${NAME}" "srcds-watchdog@${NAME}" >/dev/null 2>&1
  systemctl enable --now "srcds-backup@${NAME}.timer" >/dev/null 2>&1
  if [ "$START" = 1 ]; then
    log "starting srcds@${NAME} and its watchdog"
    systemctl restart "srcds@${NAME}"
    systemctl restart "srcds-watchdog@${NAME}"
  fi
}

install_admin() {
  [ "$ADMIN" = 1 ] || { log "skipping admin panel (--no-admin)"; return; }
  log "installing admin panel (127.0.0.1:27099, reach it with admin/open-admin.cmd)"
  local tok="${ETC_DIR}/admin.token"
  if [ ! -s "$tok" ]; then
    head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' > "$tok"
  fi
  chown root:root "$tok"; chmod 600 "$tok"
  install -m 644 "$HERE/admin/srcds-admin.service" /etc/systemd/system/srcds-admin.service
  systemctl daemon-reload
  systemctl enable srcds-admin >/dev/null 2>&1
  systemctl restart srcds-admin
}

summary() {
  cat <<EOF

${C_BLUE}srcds-arm ${SRCDS_ARM_VERSION}: instance '${NAME}' installed${C_OFF}
  game dir     ${GAMEDIR}
  ports        ${PORT}/udp+tcp$( [ "$SOURCETV" = 1 ] && printf ', %s/udp (SourceTV)' "$TV_PORT")$( [ "$FASTDL" = 1 ] && printf ', %s/tcp (FastDL)' "$FASTDL_PORT")
  rcon pass    sudo cat ${ETC_DIR}/${NAME}.rcon
  service      systemctl status srcds@${NAME}  |  journalctl -u srcds@${NAME} -f
  check        python3 ${OPT_DIR}/tools/srcds_query.py info 127.0.0.1:${PORT}
  admin panel  on your Windows PC, double-click admin/open-admin.cmd from this repo

On Oracle Cloud, also open the same ports in the VCN Security List (docs/oracle-setup.md).
EOF
}

preflight
install_packages
install_box64
create_user
install_toolkit
install_depotdownloader
download_game
link_steamclient
setup_fastdl
write_config
setup_firewall
install_service
install_admin
[ "$SOURCEMOD" = 1 ] && "$OPT_DIR/scripts/sourcemod.sh" "$NAME"
if [ "$SOURCEMOD" = 1 ]; then
  "$OPT_DIR/scripts/tickrate.sh" "$NAME" "$TICKRATE"
  [ "$TICKRATE" = 66 ] || [ "$START" != 1 ] || systemctl restart "srcds@${NAME}"
fi
summary
