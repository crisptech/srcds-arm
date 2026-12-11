#!/usr/bin/env bash
# Shared helpers and pinned versions for srcds-arm. Sourced, not executed.
# shellcheck shell=bash
# The pinned variables below are used by the scripts that source this file.
# shellcheck disable=SC2034

# ---------------------------------------------------------------------------
# Pinned versions. Bump these deliberately and note it in CHANGELOG.md.
# A *_SHA256 left empty means "not pinned yet": the download still works but
# the computed hash is printed with a warning so it can be pinned.
# ---------------------------------------------------------------------------
SRCDS_ARM_VERSION="0.3.0"

BOX64_VERSION="v0.4.4"
BOX64_REPO="https://github.com/ptitSeb/box64.git"

DEPOTDL_VERSION="3.4.0"
# DepotDownloader ships native builds for both server types: arm64 and x64.
case "$(uname -m)" in
  x86_64) DEPOTDL_PLATFORM="linux-x64";;
  *)      DEPOTDL_PLATFORM="linux-arm64";;
esac
DEPOTDL_URL="https://github.com/SteamRE/DepotDownloader/releases/download/DepotDownloader_${DEPOTDL_VERSION}/DepotDownloader-${DEPOTDL_PLATFORM}.zip"
DEPOTDL_SHA256=""

STEAMCMD_URL="https://steamcdn-a.akamaihd.net/client/installer/steamcmd_linux.tar.gz"

MMS_FILE="mmsource-1.12.0-git1231-linux.tar.gz"
MMS_URL="https://mms.alliedmods.net/mmsdrop/1.12/${MMS_FILE}"
MMS_SHA256=""

SM_FILE="sourcemod-1.12.0-git7264-linux.tar.gz"
SM_URL="https://sm.alliedmods.net/smdrop/1.12/${SM_FILE}"
SM_SHA256=""

CSS_APPID="232330"

# ---------------------------------------------------------------------------
# Paths on the server
# ---------------------------------------------------------------------------
SRCDS_USER="${SRCDS_USER:-srcds}"
SRCDS_HOME="${SRCDS_HOME:-/srv/srcds}"
OPT_DIR="${OPT_DIR:-/opt/srcds-arm}"
ETC_DIR="${ETC_DIR:-/etc/srcds-arm}"
DOWNLOAD_DIR="${DOWNLOAD_DIR:-${OPT_DIR}/downloads}"

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------
if [ -t 1 ]; then
  C_BLUE=$'\033[1;34m'; C_YEL=$'\033[1;33m'; C_RED=$'\033[1;31m'; C_OFF=$'\033[0m'
else
  C_BLUE=""; C_YEL=""; C_RED=""; C_OFF=""
fi

log()  { printf '%s==>%s %s\n' "$C_BLUE" "$C_OFF" "$*"; }
warn() { printf '%sWARN:%s %s\n' "$C_YEL" "$C_OFF" "$*" >&2; }
die()  { printf '%sERROR:%s %s\n' "$C_RED" "$C_OFF" "$*" >&2; exit 1; }

require_root() {
  [ "$(id -u)" -eq 0 ] || die "run this as root (sudo $0 ...)"
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "missing command: $1"
}

# Instance names end up in paths and systemd unit names.
validate_name() {
  case "$1" in
    ''|*[!a-z0-9_-]*) die "invalid instance name '$1' (use a-z, 0-9, _ and -)";;
  esac
}

# fetch URL DEST [SHA256]
# Downloads to DEST (atomically) and checks the hash when one is pinned.
fetch() {
  local url="$1" dest="$2" want="${3:-}" got
  mkdir -p "$(dirname "$dest")"
  if [ -f "$dest" ] && [ -n "$want" ]; then
    got="$(sha256sum "$dest" | cut -d' ' -f1)"
    [ "$got" = "$want" ] && { log "cached: $(basename "$dest")"; return 0; }
  fi
  log "downloading $(basename "$dest")"
  curl -fL --retry 3 --retry-delay 2 --proto '=https' -o "${dest}.part" "$url" \
    || die "download failed: $url"
  got="$(sha256sum "${dest}.part" | cut -d' ' -f1)"
  if [ -n "$want" ]; then
    [ "$got" = "$want" ] || { rm -f "${dest}.part"; die "sha256 mismatch for $(basename "$dest"): got $got, want $want"; }
  else
    warn "$(basename "$dest") is not hash-pinned yet; sha256=$got"
  fi
  mv -f "${dest}.part" "$dest"
}

# load_instance NAME: reads /etc/srcds-arm/NAME.env into the environment.
load_instance() {
  validate_name "$1"
  local env="${ETC_DIR}/$1.env"
  [ -f "$env" ] || die "no instance '$1' (missing $env). Run install.sh --name $1 first."
  # shellcheck disable=SC1090
  . "$env"
}

# native_x86: true on an x86_64 machine, where srcds runs as is (no box64 needed).
native_x86() {
  [ "$(uname -m)" = x86_64 ]
}

# run_as_srcds CMD...: run a command as the unprivileged server user.
run_as_srcds() {
  runuser -u "$SRCDS_USER" -- "$@"
}
