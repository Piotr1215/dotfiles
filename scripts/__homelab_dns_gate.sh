#!/usr/bin/env bash
# Offer the homelab dnsmasq to systemd-resolved only while it answers.
# It is reachable on the home LAN or through Tailscale. A static drop-in in /etc
# leaves resolved timing out on it everywhere else.
# Runs as root from homelab-dns-gate.service, installed to /usr/local/sbin.
set -u

SERVER="${HOMELAB_DNS_SERVER:-192.168.178.101}"
PROBE="${HOMELAB_DNS_PROBE:-dns-gate.homelab.local}"
DROPIN="${HOMELAB_DNS_DROPIN:-/run/systemd/resolved.conf.d/homelab-split-dns.conf}"
INTERVAL="${HOMELAB_DNS_INTERVAL:-30}"
RETRY_DELAY="${HOMELAB_DNS_RETRY_DELAY:-2}"

# dig prints timeouts on stdout, so only an address counts as an answer. Asking for
# a homelab name also rejects a stranger's DNS server on the same address.
answers() {
  dig +short +time=1 +tries=1 "@$SERVER" "$PROBE" A 2>/dev/null |
    grep -Eq '^[0-9]+(\.[0-9]+){3}$'
}

reachable() {
  answers && return 0
  sleep "$RETRY_DELAY"
  answers
}

# systemd 255 cannot reload resolved, so restart it, and only on a change.
apply() {
  if reachable; then
    [ -e "$DROPIN" ] && return 0
    mkdir -p "$(dirname "$DROPIN")"
    printf '[Resolve]\nDNS=%s\nDomains=~homelab.local ~proxmox.local\n' "$SERVER" >"$DROPIN"
    chmod 0644 "$DROPIN"
    echo "homelab DNS $SERVER answers, enabled"
  else
    [ -e "$DROPIN" ] || return 0
    rm -f "$DROPIN"
    echo "homelab DNS $SERVER does not answer, disabled"
  fi
  systemctl restart systemd-resolved.service
}

watch() {
  local rc
  exec 3< <(exec ip monitor route)
  while :; do
    apply
    read -r -t "$INTERVAL" -u 3 _
    rc=$?
    # Above 128 is the timeout; 1 means ip monitor died, so let systemd restart us.
    [ "$rc" -eq 0 ] || [ "$rc" -gt 128 ] || return 1
    # Swallow the rest of a burst of route changes.
    for _ in {1..200}; do read -r -t 1 -u 3 _ || break; done
  done
}

case "${1:-}" in
  once) apply ;;
  watch) watch ;;
  *) echo "usage: ${0##*/} once|watch" >&2; exit 2 ;;
esac
