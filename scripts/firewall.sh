#!/usr/bin/env bash
# Opens ports in the OS firewall. Oracle Cloud Ubuntu images ship iptables rules that
# reject everything except SSH, so the VCN Security List alone is not enough.
#   firewall.sh udp:27015 tcp:27015 ...
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
. "$HERE/common.sh"

require_root
[ $# -ge 1 ] || die "usage: firewall.sh proto:port [proto:port ...]"

if command -v ufw >/dev/null 2>&1 && grep -q "Status: active" <<<"$(ufw status 2>/dev/null)"; then
  for spec in "$@"; do
    proto="${spec%%:*}"; port="${spec##*:}"
    ufw allow "${port}/${proto}" >/dev/null
    log "ufw: allowed ${port}/${proto}"
  done
  exit 0
fi

need_cmd iptables
for spec in "$@"; do
  proto="${spec%%:*}"; port="${spec##*:}"
  case "$proto" in tcp|udp) ;; *) die "bad protocol in '$spec'";; esac
  case "$port" in ''|*[!0-9]*) die "bad port in '$spec'";; esac
  rule=(INPUT -p "$proto" --dport "$port" -m comment --comment srcds-arm -j ACCEPT)
  if iptables -C "${rule[@]}" 2>/dev/null; then
    log "iptables: ${port}/${proto} already open"
  else
    # Insert at the top so it lands before Oracle's catch-all REJECT rule.
    iptables -I "${rule[0]}" 1 "${rule[@]:1}"
    log "iptables: opened ${port}/${proto}"
  fi
done

# Persist across reboots.
if ! command -v netfilter-persistent >/dev/null 2>&1; then
  echo "iptables-persistent iptables-persistent/autosave_v4 boolean false" | debconf-set-selections
  echo "iptables-persistent iptables-persistent/autosave_v6 boolean false" | debconf-set-selections
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq iptables-persistent >/dev/null
fi
netfilter-persistent save >/dev/null 2>&1 && log "iptables rules saved"
