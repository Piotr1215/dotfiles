#!/usr/bin/env bats
# Jobs behind __cron_at_work.sh show as paused in ufp home, in the status table
# and in the argos widget, from the switch itself rather than their last run.
setup() {
  export HOME="$BATS_TEST_TMPDIR/home" CRON_STATE_DIR="$BATS_TEST_TMPDIR/state"
  export CRON_REGISTRY_FILE="$BATS_TEST_TMPDIR/crontab"
  export KENDRA_FN_TIMEOFF_FLAG="$BATS_TEST_TMPDIR/timeoff_mode"
  REPO="$BATS_TEST_DIRNAME/../.."
  mkdir -p "$HOME/dev/dotfiles/scripts" "$CRON_STATE_DIR"
  cp "$REPO/scripts/"{__lib_cron_view.sh,__cron_next_run.py} "$HOME/dev/dotfiles/scripts/"
  cat > "$CRON_REGISTRY_FILE" <<'CRON'
# work job
*/5 * * * * /s/__cron_run.sh gated -- /s/__cron_at_work.sh /bin/true

# always job
*/5 * * * * /s/__cron_run.sh open -- /bin/true
CRON
  job gated no-hit "ran fine"
  job open no-hit "ran fine"
}
job() { printf '{"state":"%s","message":"%s","ts":%s,"pid":%s}' "$2" "$3" "$(date +%s)" "$$" > "$CRON_STATE_DIR/$1.json"; }
table() { run bash "$REPO/scripts/__cron_status_dump.sh"; [ "$status" -eq 0 ]; }
widget() { run bash "$REPO/.config/argos/cron-status.1m.sh"; [ "$status" -eq 0 ]; }
row() { grep -E "^[^-]*$1 " <<<"$output" | head -1; }

@test "table: a gated job reads paused the moment he swaps, an open job does not" {
  touch "$KENDRA_FN_TIMEOFF_FLAG"
  table
  [[ "$(row gated)" == *"⏸"*PAUSED*"runs again at ufp work"* ]]
  [[ "$(row open)" == *"🟢"* && "$(row open)" != *PAUSED* ]]
  [[ "$output" == *"⏸ 1 jobs are paused in ufp home"* ]]
}

@test "table: nothing reads paused at work" {
  table
  [[ "$output" != *PAUSED* && "$output" != *"⏸"* ]]
}

@test "table: a job skipped while he was off waits for its next tick once he is back" {
  job gated skipped "away (ufp home): runs again at ufp work"
  table
  [[ "$(row gated)" == *"🔵"*"back at work: runs at its next tick"* ]]
}

@test "table: a failure from before the pause stays red" {
  touch "$KENDRA_FN_TIMEOFF_FLAG"
  job gated error "broke"
  table
  [[ "$(row gated)" == *"🔴"*broke* ]]
}

@test "widget: a gated job reads paused and the dropdown says how many" {
  touch "$KENDRA_FN_TIMEOFF_FLAG"
  widget
  [[ "$output" == *"⏸ gated"*"paused until ufp work"* && "$output" == *"🟢 open"* ]]
  [[ "$output" == *"⏸ 1 jobs are paused in ufp home"* && "$output" == *"Nothing needs you."* ]]
}

@test "widget: nothing reads paused at work, a failure and a live run keep their state" {
  widget
  [[ "$output" != *"⏸"* ]]
  touch "$KENDRA_FN_TIMEOFF_FLAG"
  job gated error "broke"
  widget
  [[ "$output" == *"🔴 gated failed: broke"* ]]
  job gated running ""
  widget
  [[ "$output" == *"🟣 gated"* ]]
}
