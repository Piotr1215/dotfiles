#!/usr/bin/env bats
# __cron_trigger.sh rebuilds a job's command from its crontab line and starts
# it detached when clicked from the panel. A stub crontab feeds the line, a
# stub __cron_run.sh under the fixture HOME records the env it was started
# with and publishes the running marker the trigger waits for.

setup() {
  TRIGGER="${BATS_TEST_DIRNAME}/../../scripts/__cron_trigger.sh"
  export HOME="${BATS_TEST_TMPDIR}/home"
  bin="${BATS_TEST_TMPDIR}/bin"
  mkdir -p "$HOME/dev/dotfiles/scripts" "$HOME/.local/state/cron-jobs" "$bin"
  export PATH="$bin:$PATH" CRONTAB_FIXTURE="${BATS_TEST_TMPDIR}/crontab"
  printf '#!/usr/bin/env bash\ncat "$CRONTAB_FIXTURE"\n' >"$bin/crontab"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"%s/notify-calls"\n' "$BATS_TEST_TMPDIR" >"$bin/notify-send"
  cat >"$HOME/dev/dotfiles/scripts/__cron_run.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "${CRON_NEEDS-<unset>}" >"$HOME/needs"
printf '{"state":"running"}\n' >"$HOME/.local/state/cron-jobs/$1.json"
STUB
  chmod +x "$bin/crontab" "$bin/notify-send" "$HOME/dev/dotfiles/scripts/__cron_run.sh"
}

# Wait for the detached stub to record its env.
wait_needs() {
  for _ in $(seq 1 50); do [ -s "$HOME/needs" ] && return 0; sleep 0.1; done
  return 1
}

@test "a quoted multi-word inline env survives into the forced run" {
  cat >"$CRONTAB_FIXTURE" <<'EOF'
9 * * * * CRON_NEEDS="mount:/mnt/nas tcp:host:443" /x/__cron_every.sh stamp 60 -- /x/__cron_run.sh job -- bash -c '/x/run.sh || { curl -d "a b" url; exit 1; }'
EOF
  run "$TRIGGER" job </dev/null
  [ "$status" -eq 0 ]
  wait_needs
  [ "$(cat "$HOME/needs")" = "mount:/mnt/nas tcp:host:443" ]
  grep -Fx -- '-u low cron-manager started job' "${BATS_TEST_TMPDIR}/notify-calls"
}

@test "an unquoted inline env still carries through" {
  printf '*/5 * * * * CRON_NEEDS=mount:/mnt/nas /x/__cron_run.sh job -- /x/run.sh\n' >"$CRONTAB_FIXTURE"
  run "$TRIGGER" job </dev/null
  [ "$status" -eq 0 ]
  wait_needs
  [ "$(cat "$HOME/needs")" = "mount:/mnt/nas" ]
}
