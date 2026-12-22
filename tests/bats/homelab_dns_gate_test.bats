#!/usr/bin/env bats

setup() {
  SCRIPT="$BATS_TEST_DIRNAME/../../scripts/__homelab_dns_gate.sh"
  export HOMELAB_DNS_DROPIN="$BATS_TEST_TMPDIR/conf.d/homelab.conf" HOMELAB_DNS_RETRY_DELAY=0
  export CALLS="$BATS_TEST_TMPDIR/calls" ANSWER="$BATS_TEST_TMPDIR/answer"
  mkdir -p "$BATS_TEST_TMPDIR/bin"; : >"$CALLS"
  printf '#!/bin/sh\ncat "$ANSWER"\n' >"$BATS_TEST_TMPDIR/bin/dig"
  printf '#!/bin/sh\necho "$@" >>"$CALLS"\n' >"$BATS_TEST_TMPDIR/bin/systemctl"
  chmod +x "$BATS_TEST_TMPDIR"/bin/*
  PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}
up() { echo 192.168.178.92 >"$ANSWER"; }
down() { echo ';; communications error to 192.168.178.101#53: timed out' >"$ANSWER"; }

@test "enables the server once when it answers" {
  up
  "$SCRIPT" once; "$SCRIPT" once
  grep -qx 'DNS=192.168.178.101' "$HOMELAB_DNS_DROPIN"
  grep -qx 'Domains=~homelab.local ~proxmox.local' "$HOMELAB_DNS_DROPIN"
  [ "$(cat "$CALLS")" = "restart systemd-resolved.service" ]
}

@test "leaves resolved alone when the server never answered" {
  down
  "$SCRIPT" once
  [ ! -e "$HOMELAB_DNS_DROPIN" ]
  [ ! -s "$CALLS" ]
}

@test "removes the server when it stops answering" {
  up; "$SCRIPT" once
  down; "$SCRIPT" once; "$SCRIPT" once
  [ ! -e "$HOMELAB_DNS_DROPIN" ]
  [ "$(wc -l <"$CALLS")" -eq 2 ]
}

@test "ignores a DNS server that does not know the homelab" {
  : >"$ANSWER"
  "$SCRIPT" once
  [ ! -e "$HOMELAB_DNS_DROPIN" ]
}

@test "watch exits when the route monitor dies" {
  down
  printf '#!/bin/sh\nexit 0\n' >"$BATS_TEST_TMPDIR/bin/ip"; chmod +x "$BATS_TEST_TMPDIR/bin/ip"
  run timeout 5 "$SCRIPT" watch
  [ "$status" -eq 1 ]
}
