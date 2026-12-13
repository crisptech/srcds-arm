#!/usr/bin/env bash
# Builds tickrate_mm_i486.so, the Metamod:Source plugin that makes -tickrate work (32-bit Linux srcds).
# Needs a 32-bit C++ compiler (Debian/Ubuntu: g++-multilib), the Metamod:Source source and the
# hl2sdk "css" branch headers. With no paths given it fetches both into ./deps (about 40 MB);
# MMS_BUILD=1231 checks out Metamod:Source build 1231 (the "git1231" in its file name) to match
# the Metamod the server runs:
#   [MMS_BUILD=N] tickrate/build.sh [MMSOURCE_DIR HL2SDK_CSS_DIR] [OUT_DIR]
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MMS="${1:-}"
SDK="${2:-}"
OUT="${3:-$HERE/build}"

if [ -z "$MMS" ] || [ -z "$SDK" ]; then
  command -v git >/dev/null || { echo "ERROR: git is needed to fetch the sources" >&2; exit 1; }
  DEPS="$HERE/deps"
  mkdir -p "$DEPS"
  MMS="$DEPS/metamod-source"
  SDK="$DEPS/hl2sdk-css"
  if [ ! -d "$MMS/.git" ]; then
    # history without file contents (small), so a build number can be turned into a commit
    git clone -q --filter=blob:none --no-checkout https://github.com/alliedmodders/metamod-source.git "$MMS"
  fi
  ref=HEAD
  if [ -n "${MMS_BUILD:-}" ]; then
    ref="$(git -C "$MMS" rev-list --reverse origin/HEAD | sed -n "${MMS_BUILD}p")"
    [ -n "$ref" ] || { echo "ERROR: Metamod:Source has no build ${MMS_BUILD}" >&2; exit 1; }
  fi
  git -C "$MMS" checkout -q "$ref"
  if [ ! -d "$SDK/public" ]; then
    git clone -q --depth 1 --branch css --filter=blob:none --sparse https://github.com/alliedmodders/hl2sdk.git "$SDK"
    git -C "$SDK" sparse-checkout set public tier0 tier1 mathlib game/shared common
  fi
fi
[ -f "$MMS/core/ISmmPlugin.h" ] || { echo "ERROR: $MMS is not a Metamod:Source source tree" >&2; exit 1; }
[ -f "$SDK/public/eiface.h" ] || { echo "ERROR: $SDK is not an hl2sdk tree" >&2; exit 1; }

PUB="$SDK/public"
mkdir -p "$OUT"
g++ -m32 -shared -fPIC -O2 -std=c++11 -o "$OUT/tickrate_mm_i486.so" "$HERE/tickrate_mm.cpp" \
  -DSOURCE_ENGINE=6 -DSE_EPISODEONE=1 -DSE_DARKMESSIAH=2 -DSE_ORANGEBOX=3 -DSE_BLOODYGOODTIME=4 -DSE_EYE=5 \
  -DSE_CSS=6 -DSE_ORANGEBOXVALVE=7 -DSE_LEFT4DEAD=8 -DSE_LEFT4DEAD2=9 -DSE_ALIENSWARM=10 -DSE_PORTAL2=11 -DSE_CSGO=12 \
  -DLINUX -D_LINUX -DPOSIX -DGNUC -DCOMPILER_GCC -Dstricmp=strcasecmp -D_stricmp=strcasecmp -D_strnicmp=strncasecmp \
  -Dstrnicmp=strncasecmp -D_snprintf=snprintf -D_vsnprintf=vsnprintf -D_alloca=alloca -Dstrcmpi=strcasecmp \
  -I"$PUB" -I"$PUB/engine" -I"$PUB/mathlib" -I"$PUB/vstdlib" -I"$PUB/tier0" -I"$PUB/tier1" -I"$PUB/game/server" \
  -I"$MMS/core" -I"$MMS/core/sourcehook" \
  -Wall -Wno-non-virtual-dtor -Wno-overloaded-virtual -Wno-delete-non-virtual-dtor \
  -fno-exceptions -fno-rtti -msse -fno-strict-aliasing -fvisibility=hidden -fvisibility-inlines-hidden \
  -static-libgcc
echo "built $OUT/tickrate_mm_i486.so ($(stat -c %s "$OUT/tickrate_mm_i486.so") bytes)"
