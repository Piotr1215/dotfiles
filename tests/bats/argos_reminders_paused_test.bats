#!/usr/bin/env bats

# The packets applet colours its count by what is overdue. A check whose time
# passed in `ufp home` is held by the engine, so it must read paused, not late.

setup() {
    APPLET="$BATS_TEST_DIRNAME/../../.config/argos/reminders.30s.sh"
    export XDG_RUNTIME_DIR="$BATS_TEST_TMPDIR/runtime"
    export KENDRA_FN_TIMEOFF_FLAG="$BATS_TEST_TMPDIR/timeoff_mode"
    export REMINDER_HELPER="$BATS_TEST_TMPDIR/helper"
    mkdir -p "$XDG_RUNTIME_DIR"
}

# Stub engine that lists the given records.
helper_lists() {
    printf '%s' "$1" >"$BATS_TEST_TMPDIR/list.json"
    printf '#!/usr/bin/env bash\ncat "%s"\n' "$BATS_TEST_TMPDIR/list.json" >"$REMINDER_HELPER"
    chmod +x "$REMINDER_HELPER"
}

@test "in ufp home an overdue check reads paused and the count stays green" {
    touch "$KENDRA_FN_TIMEOFF_FLAG"
    helper_lists '[{"action":"exec","overdue":true},{"action":"exec","overdue":false}]'
    run "$APPLET"
    [ "$status" -eq 0 ]
    [[ "${lines[0]}" == *"color='#44ff44'>2<"* ]]
    [[ "$output" != *"overdue"* ]]
    [[ "$output" == *"2 wait in ufp home and run again at ufp work"* ]]
}

@test "at work the same overdue check is orange" {
    helper_lists '[{"action":"exec","overdue":true},{"action":"exec","overdue":false}]'
    run "$APPLET"
    [[ "${lines[0]}" == *"color='#ff9944'>2<"* ]]
    [[ "$output" == *"1 overdue"* ]]
    [[ "$output" != *"ufp home"* ]]
}

@test "in ufp home an overdue popup or --at-home check is still orange" {
    touch "$KENDRA_FN_TIMEOFF_FLAG"
    helper_lists '[{"action":"show","overdue":true},{"action":"exec","at_home":"1","overdue":true},{"action":"exec","overdue":true}]'
    run "$APPLET"
    [[ "${lines[0]}" == *"color='#ff9944'>3<"* ]]
    [[ "$output" == *"2 overdue"* ]]
    [[ "$output" == *"1 wait in ufp home"* ]]
}
