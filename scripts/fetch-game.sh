#!/usr/bin/env bash
# Downloads or validates the CS:S dedicated server files with DepotDownloader
# (a native arm64 build, so no SteamCMD or 32-bit emulation is needed).
#   fetch-game.sh GAMEDIR 64|32
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
. "$HERE/common.sh"

[ $# -eq 2 ] || die "usage: fetch-game.sh GAMEDIR 64|32"
GAMEDIR="$1"; OSARCH="$2"
DL="${OPT_DIR}/depotdownloader/DepotDownloader"
[ -x "$DL" ] || die "DepotDownloader not installed at $DL (run install.sh)"

mkdir -p "$GAMEDIR"
chown "$SRCDS_USER:$SRCDS_USER" "$GAMEDIR"

run_as_srcds env HOME="$SRCDS_HOME" DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1 \
  "$DL" -app "$CSS_APPID" -os linux -osarch "$OSARCH" -dir "$GAMEDIR" -validate

# DepotDownloader does not keep the executable bit; srcds needs it on its launchers and binaries.
find "$GAMEDIR" -maxdepth 1 -type f -name 'srcds*' -exec chmod 755 {} +
