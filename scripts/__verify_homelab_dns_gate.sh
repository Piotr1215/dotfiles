#!/usr/bin/env bash
# Packet check: does homelab-dns-gate enable the real homelab DNS server at home?
# Exit 0 not home or server down (not yet), 2 works, 3 the gate failed.
set -u
server=192.168.178.101
name=dns-gate.homelab.local
dropin=/run/systemd/resolved.conf.d/homelab-split-dns.conf
address='^[0-9]+(\.[0-9]+){3}$'

ip -4 -o addr show | grep -q ' 192\.168\.178\.153/' || { echo "not on the home LAN yet"; exit 0; }
# A failed lookup here means the server is down, which is not the gate's fault.
dig +short +time=2 +tries=2 "@$server" "$name" A 2>/dev/null | grep -Eq "$address" ||
  { echo "at home, but $server gives no answer yet"; exit 0; }

# The gate probes every 30s, so allow it one full round.
for _ in {1..10}; do
  if [ -e "$dropin" ] && dig +short +time=2 +tries=1 "$name" A 2>/dev/null | grep -Eq "$address"; then
    echo "homelab-dns-gate works at home: $server enabled, $name resolves through systemd-resolved"
    exit 2
  fi
  sleep 5
done
echo "homelab-dns-gate did not enable $server at home; service $(systemctl is-active homelab-dns-gate), drop-in $([ -e "$dropin" ] && echo present || echo absent)"
exit 3
