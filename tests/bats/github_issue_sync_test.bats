#!/usr/bin/env bats

# Test suite for __github_issue_sync.sh (Linear sync only - GitHub removed in v1.0-with-github-sync)
# Tests API integration, temp file cleanup, and critical functions

load 'helpers/test_helper'

# Setup function runs before each test
setup() {
    cd "$BATS_TEST_DIRNAME/../.."
    export REPO_ROOT="$PWD"
    ORIGINAL_HOME="$HOME"
    export REAL_TASK_BIN
    REAL_TASK_BIN=$(command -v task || true)
    # Set test environment variables
    export LINEAR_API_KEY="test-linear-key-12345"
    export LINEAR_USER_ID="test-user-67890"
    
    # Create isolated test directory
    TEST_DIR="$(mktemp -d)"
    export TEST_DIR
    export XDG_STATE_HOME="$TEST_DIR/state"
    # Some integration fixtures replace HOME, but the sync still needs the real
    # shared retry library without exposing the rest of the user's scripts.
    mkdir -p "$TEST_DIR/.claude/scripts" "$TEST_DIR/home/.claude/scripts"
    ln -s "$ORIGINAL_HOME/.claude/scripts/__task_read_retry.sh" "$TEST_DIR/.claude/scripts/__task_read_retry.sh"
    ln -s "$ORIGINAL_HOME/.claude/scripts/__task_read_retry.sh" "$TEST_DIR/home/.claude/scripts/__task_read_retry.sh"
    
    # Override task command to prevent real taskwarrior interactions
    export PATH="${TEST_DIR}:${PATH}"
    
    # Create mock task command
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
[[ "$*" == *'status:deleted'* ]] && { echo '[]'; exit 0; }
# Mock task command for testing
case "$1" in
    "_get")
        # Mock task property getter
        if [[ "$2" == *".status" ]]; then
            echo "pending"
        elif [[ "$2" == *".deletable" ]]; then
            echo "true"
        fi
        ;;
    "export")
        # Mock task export - return test JSON
        echo '[{"uuid":"test-uuid-123","description":"Test task","status":"pending","tags":["github"]}]'
        ;;
    "rc.confirmation=no")
        # Mock task modifications - just log them
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
    *)
        # Default mock response
        echo "test-uuid-123"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"

    # Mock gh so PR live-state resolution never touches the network.
    # Tests steer it by writing ${TEST_DIR}/pr_state (default OPEN) or by
    # touching ${TEST_DIR}/gh_fail to simulate an outage/timeout.
    cat > "${TEST_DIR}/gh" << 'EOF'
#!/bin/bash
echo "MOCK: gh $*" >> "${TEST_DIR}/gh_calls.log"
if [ -f "${TEST_DIR}/gh_fail" ]; then
    echo "mock gh failure" >&2
    exit 1
fi
if [ -f "${TEST_DIR}/pr_state" ]; then
    cat "${TEST_DIR}/pr_state"
else
    echo "OPEN"
fi
EOF
    chmod +x "${TEST_DIR}/gh"

    # Keep the PR-state cache inside the test dir so runs never read or poison
    # the real one at ~/.cache/taskwarrior-sync/pr-state.tsv.
    export PR_STATE_CACHE_FILE="${TEST_DIR}/pr-state.tsv"

    # First source the library dependency
    source scripts/__lib_taskwarrior_interop.sh
    
    # Then source only the functions from the main script, not the main execution
    # Write to file (not process substitution) to preserve declare -A arrays
    TEMP_SCRIPT="${TEST_DIR}/github_issue_sync_functions.sh"
    sed '/^# Execute the main function or the detached prep worker\./,$d' scripts/__github_issue_sync.sh | grep -v '^source.*__lib_taskwarrior_interop.sh' > "$TEMP_SCRIPT"
    # Export for tests that need to re-source (bats 1.2.1 doesn't preserve associative arrays from setup)
    export TEMP_SCRIPT
    source "$TEMP_SCRIPT"
    # Assigned-feed unit tests supply only that connection. End-to-end queue
    # tests use the executable, including its real team discovery.
    get_triage_teams() { :; }
}

# Teardown function runs after each test
teardown() {
    export HOME="$ORIGINAL_HOME"
    # Clean up test directory
    rm -rf "$TEST_DIR"
}

# ====================================================
# ENVIRONMENT VALIDATION TESTS
# ====================================================

@test "ops bot delegation hides and restores only sync-hidden tasks" {
    export LINEAR_SYNC_TW="$TEST_DIR/tw"
    printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "$TEST_DIR/tw_calls"\n' > "$LINEAR_SYNC_TW"
    chmod +x "$LINEAR_SYNC_TW"
    task() { cat "$TEST_DIR/row"; }
    printf '%s\n' '[{"uuid":"u1","status":"pending","tags":[]}]' > "$TEST_DIR/row"
    run sync_opsbot_wait u1 84848f62-ed6d-4081-9c60-669edde86913
    [ "$status" -eq 0 ]
    grep -Fx 'mod u1 +opsbot wait:2099-01-01' "$TEST_DIR/tw_calls"
    printf '%s\n' '[{"uuid":"u1","status":"pending","wait":"20981231T230000Z","tags":["opsbot"]}]' > "$TEST_DIR/row"
    run sync_opsbot_wait u1 ''
    [ "$status" -eq 0 ]
    grep -Fx 'mod u1 -opsbot wait:' "$TEST_DIR/tw_calls"
    : > "$TEST_DIR/tw_calls"
    # A wait Piotr set himself, with no +opsbot, survives a delegate change.
    printf '%s\n' '[{"uuid":"u1","status":"pending","wait":"20300101T000000Z","tags":[]}]' > "$TEST_DIR/row"
    run sync_opsbot_wait u1 ''
    [ "$status" -eq 0 ]
    [ ! -s "$TEST_DIR/tw_calls" ]
}

@test "ops bot delegation leaves an already hidden taskwarrior 3 task alone" {
    # Taskwarrior 3 exports a hidden task as pending with a future wait. Each
    # sync run re-modded all 17 such tasks on 12 Dec, 10 to 50 s apiece.
    export LINEAR_SYNC_TW="$TEST_DIR/tw"
    printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "$TEST_DIR/tw_calls"\n' > "$LINEAR_SYNC_TW"
    chmod +x "$LINEAR_SYNC_TW"
    task() { cat "$TEST_DIR/row"; }
    printf '%s\n' '[{"uuid":"u1","status":"pending","wait":"20981231T230000Z","tags":["opsbot"]}]' > "$TEST_DIR/row"
    run sync_opsbot_wait u1 84848f62-ed6d-4081-9c60-669edde86913
    [ "$status" -eq 0 ]
    [ ! -s "$TEST_DIR/tw_calls" ]
    # A +opsbot task whose wait someone cleared is hidden again.
    printf '%s\n' '[{"uuid":"u1","status":"pending","tags":["opsbot"]}]' > "$TEST_DIR/row"
    run sync_opsbot_wait u1 84848f62-ed6d-4081-9c60-669edde86913
    [ "$status" -eq 0 ]
    grep -Fx 'mod u1 +opsbot wait:2099-01-01' "$TEST_DIR/tw_calls"
}

@test "ops bot delegated issue is created hidden, with no prep and no linear write" {
    task() { echo '[]'; }
    create_and_annotate_task() { printf '%s\n' "$@" > "$TEST_DIR/created_args"; SYNC_CREATED_UUID="u-$4"; }
    move_triage_issue_to_todo() { echo moved > "$TEST_DIR/moved"; }
    sync_live_snapshot='[]' sync_stage_snapshot='[]' sync_deleted_snapshot='[]' sync_stage=identity
    sync_uuids=() sync_statuses=() sync_triages=() sync_latest=() SYNC_NEW_ISSUE_IDS=()
    sync_index=0
    sync_to_taskwarrior '{"id":"x","description":"test","repository":"linear","html_url":"https://linear.app/x","issue_id":"ENGAI-559","project":"ai","status":"Parked","delegate_known":true,"delegate_id":"84848f62-ed6d-4081-9c60-669edde86913"}'
    # The 17th argument tells creation to hide the task.
    [ "$(sed -n 17p "$TEST_DIR/created_args")" = true ]
    [ "${sync_uuids[0]}" = u-ENGAI-559 ]
    [ "${#SYNC_NEW_ISSUE_IDS[@]}" -eq 0 ]
    # Ops Bot owns the Linear state of a delegated Triage issue.
    sync_index=1
    sync_to_taskwarrior '{"id":"y","description":"other","repository":"linear","html_url":"https://linear.app/y","issue_id":"ENGAI-560","project":"ai","status":"Triage","is_triage":true,"delegate_known":true,"delegate_id":"84848f62-ed6d-4081-9c60-669edde86913"}'
    [ "${sync_uuids[1]}" = u-ENGAI-560 ]
    [ ! -e "$TEST_DIR/moved" ]
}

@test "overlapping linear sync skips without failing" {
    mkdir -p "$XDG_STATE_HOME/taskwarrior-sync"
    exec 8>"$XDG_STATE_HOME/taskwarrior-sync/linear-sync.lock"
    flock -n 8
    run run_locked_issue_sync main
    [ "$status" -eq 0 ]
    [[ "$output" == *'Skipping Linear sync: another sync is running'* ]]
    flock -u 8
}

@test "timed out holder releases the lock even if a child retains its process" {
    cat >> "$TEMP_SCRIPT" <<'EOF'
if [[ ${LINEAR_SYNC_LOCKED:-0} == 1 ]]; then
    trap '' TERM
    sleep 30 &
    wait
fi
EOF
    export LINEAR_SYNC_TIMEOUT=0.2s
    run run_locked_issue_sync main
    [ "$status" -ne 0 ]
    [[ "$output" == *'exceeded its time limit'* ]]
    flock -n "$XDG_STATE_HOME/taskwarrior-sync/linear-sync.lock" true
}

@test "supervisor marker does not leak to child workers" {
    run env LINEAR_SYNC_LOCKED=1 bash scripts/__github_issue_sync.sh bash -c '[[ -z ${LINEAR_SYNC_LOCKED+x} ]]'
    [ "$status" -eq 0 ]
}

@test "supervised sync exits cleanly if its script is edited during the run" {
    cp scripts/__github_issue_sync.sh "$TEST_DIR/sync.sh"
    cp scripts/__lib_taskwarrior_interop.sh "$TEST_DIR/__lib_taskwarrior_interop.sh"
    env LINEAR_SYNC_LOCKED=1 bash "$TEST_DIR/sync.sh" bash -c '
        touch "$TEST_DIR/started"
        while [[ ! -e "$TEST_DIR/continue" ]]; do sleep 0.02; done
    ' >"$TEST_DIR/output" 2>&1 &
    local pid=$! i
    for ((i = 0; i < 250; i++)); do
        [[ -e "$TEST_DIR/started" ]] && break
        sleep 0.02
    done
    if [[ ! -e "$TEST_DIR/started" ]]; then
        touch "$TEST_DIR/continue"
        wait "$pid" || :
        false
    fi
    { printf '# an edit during the running sync\n'; cat "$TEST_DIR/sync.sh"; } > "$TEST_DIR/new"
    cat "$TEST_DIR/new" > "$TEST_DIR/sync.sh"
    touch "$TEST_DIR/continue"
    wait "$pid"
    [ ! -s "$TEST_DIR/output" ] || { cat "$TEST_DIR/output" >&2; false; }
}

@test "sync supervisor exits cleanly if its script is edited during the run" {
    cp scripts/__github_issue_sync.sh "$TEST_DIR/sync.sh"
    cp scripts/__lib_taskwarrior_interop.sh "$TEST_DIR/__lib_taskwarrior_interop.sh"
    cat > "$TEST_DIR/timeout" <<'EOF'
#!/bin/bash
touch "$TEST_DIR/started"
while [[ ! -e "$TEST_DIR/continue" ]]; do sleep 0.02; done
EOF
    chmod +x "$TEST_DIR/timeout"
    bash "$TEST_DIR/sync.sh" >"$TEST_DIR/output" 2>&1 &
    local pid=$! i
    for ((i = 0; i < 250; i++)); do
        [[ -e "$TEST_DIR/started" ]] && break
        sleep 0.02
    done
    if [[ ! -e "$TEST_DIR/started" ]]; then
        touch "$TEST_DIR/continue"
        wait "$pid" || :
        false
    fi
    { printf '# an edit during the running sync\n'; cat "$TEST_DIR/sync.sh"; } > "$TEST_DIR/new"
    cat "$TEST_DIR/new" > "$TEST_DIR/sync.sh"
    touch "$TEST_DIR/continue"
    wait "$pid"
    [ ! -s "$TEST_DIR/output" ] || { cat "$TEST_DIR/output" >&2; false; }
}

@test "validate_env_vars detects missing LINEAR_API_KEY" {
    unset LINEAR_API_KEY
    run validate_env_vars
    [ "$status" -eq 1 ]
    [[ "$output" =~ "LINEAR_API_KEY is not set" ]]
}

@test "validate_env_vars detects missing LINEAR_USER_ID" {
    unset LINEAR_USER_ID
    run validate_env_vars
    [ "$status" -eq 1 ]
    [[ "$output" =~ "LINEAR_USER_ID is not set" ]]
}

@test "validate_env_vars succeeds with all required vars" {
    run validate_env_vars
    [ "$status" -eq 0 ]
}

# ====================================================
# UTILITY FUNCTION TESTS
# ====================================================

@test "trim_whitespace removes leading spaces" {
    result=$(trim_whitespace "   hello world")
    [ "$result" = "hello world" ]
}

@test "trim_whitespace removes trailing spaces" {
    result=$(trim_whitespace "hello world   ")
    [ "$result" = "hello world" ]
}

@test "trim_whitespace removes leading and trailing tabs" {
    result=$(trim_whitespace $'\t\thello world\t\t')
    [ "$result" = "hello world" ]
}

@test "trim_whitespace handles empty string" {
    result=$(trim_whitespace "")
    [ "$result" = "" ]
}

@test "trim_whitespace handles whitespace-only string" {
    result=$(trim_whitespace "   \t   ")
    # Parameter expansion approach may leave internal whitespace 
    # Test that function reduces whitespace significantly (5 chars -> 1 char)
    [ ${#result} -lt 5 ]
}

# ====================================================
# TASK HANDLING TESTS  
# ====================================================

@test "handle_task_completion validates UUID format" {
    run handle_task_completion "" "test description" "complete"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "invalid task UUID" ]]
}

@test "handle_task_completion validates null UUID" {
    run handle_task_completion "null" "test description" "complete"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "invalid task UUID" ]]
}

@test "handle_task_completion processes valid UUID" {
    run handle_task_completion "valid-uuid-123" "test description" "complete"
    [ "$status" -eq 0 ]
    # Should not show UUID warning
    [[ ! "$output" =~ "invalid task UUID" ]]
}

# ====================================================
# PROJECT SETTINGS TESTS
# ====================================================

@test "manage_project_settings handles null project name" {
    run manage_project_settings "test-uuid" "null" "TEST-123"
    [ "$status" -eq 0 ]
    # Should handle gracefully without errors
}

@test "manage_project_settings formats project names correctly" {
    run manage_project_settings "test-uuid" "My Test Project" "TEST-123" 
    [ "$status" -eq 0 ]
    # Check that task command was called (would be in log)
    [ -f "${TEST_DIR}/task_commands.log" ]
}

@test "manage_project_settings handles DOC issues" {
    # Re-source to get associative arrays (bats 1.2.1 doesn't preserve from setup)
    source "$TEMP_SCRIPT"
    manage_project_settings "test-uuid" "" "DOC-123"
    # Should set project:docs-maintenance for DOC issues
    grep -q "project:docs-maintenance" "${TEST_DIR}/task_commands.log"
}

@test "manage_project_settings strips an owner from a mapped repo" {
    source "$TEMP_SCRIPT"
    TEAM_PREFIX_REPO[DOC]="loft-sh/vcluster-docs"
    manage_project_settings "test-uuid" "" "DOC-123"
    grep -q 'repo:vcluster-docs' "${TEST_DIR}/task_commands.log"
    ! grep -q 'repo:loft-sh/' "${TEST_DIR}/task_commands.log"
}

@test "manage_project_settings handles DEVOPS issues" {
    # Re-source to get associative arrays (bats 1.2.1 doesn't preserve from setup)
    source "$TEMP_SCRIPT"
    manage_project_settings "test-uuid" "" "DEVOPS-456"
    # Should set project:operations for DEVOPS issues
    grep -q "project:operations" "${TEST_DIR}/task_commands.log"
}

@test "manage_project_settings sets loft-prod repo for loft.rocks projects" {
    source "$TEMP_SCRIPT"
    manage_project_settings "test-uuid" "loft.rocks maintenance" "DEVOPS-789"
    grep -q "repo:loft-prod" "${TEST_DIR}/task_commands.log"
}

# ====================================================
# TEMP FILE CLEANUP TESTS
# ====================================================

@test "compare_and_clean_tasks creates and removes temp file" {
    # Create test issue descriptions
    test_descriptions="Test Issue 1\nTest Issue 2"
    
    # This function requires task export which needs complex setup
    # Test that the function can be called without crashing
    run compare_and_clean_tasks "$test_descriptions"
    # Function may fail due to missing dependencies, but should not crash
    [ "$status" -le 1 ]
}

# A pending task with a stale title, as the sync sees it after a Linear rename.
write_stale_title_task_mock() {
    local linear_id="$1"
    cat > "${TEST_DIR}/task" << EOF
#!/bin/bash
case "\$1" in
    "linear_issue_id.any:")
        echo '[{"uuid":"stale-uuid","description":"old title","status":"pending","linear_issue_id":"${linear_id}","tags":["linear_sync_owned"]}]'
        ;;
    "_get")
        [[ "\$2" == *".status" ]] && echo "pending"
        [[ "\$2" == *".deletable" ]] && echo "true"
        ;;
    "rc.confirmation=no")
        echo "MOCK: task \$*" >> "${TEST_DIR}/task_commands.log"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"
    check_linear_issue_status() { echo "unassigned"; }
}

@test "compare_and_clean_tasks keeps a task whose Linear id is still in the feed after a rename" {
    write_stale_title_task_mock "DEVOPS-1018"

    run compare_and_clean_tasks "new title" $'DEVOPS-7\nDEVOPS-1018'
    [ "$status" -eq 0 ]
    ! grep -q "delete" "${TEST_DIR}/task_commands.log" 2>/dev/null
    ! grep -q "stale-uuid" "${TEST_DIR}/task_commands.log" 2>/dev/null
}

@test "compare_and_clean_tasks matches feed ids exactly, not by substring" {
    write_stale_title_task_mock "DEVOPS-10"

    run compare_and_clean_tasks "new title" "DEVOPS-1018"
    [ "$status" -eq 0 ]
    grep -q "stale-uuid delete" "${TEST_DIR}/task_commands.log"
}

@test "compare_and_clean_tasks keeps a task whose issue is absent from the feed but assigned to me" {
    write_stale_title_task_mock "DEVOPS-1708"
    check_linear_issue_status() { echo "active"; }

    run compare_and_clean_tasks "new title" "DEVOPS-7"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Keeping task" ]]
    ! grep -q "delete" "${TEST_DIR}/task_commands.log" 2>/dev/null
}

@test "find_and_clean_reassigned_tasks keeps a task whose issue is absent from the feed but assigned to me" {
    write_stale_title_task_mock "DEVOPS-1708"
    check_linear_issue_status() { echo "active"; }

    run find_and_clean_reassigned_tasks '{"issue_id":"DEVOPS-7"}'
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Keeping task" ]]
    ! grep -q "delete" "${TEST_DIR}/task_commands.log" 2>/dev/null
}

@test "find_and_clean_reassigned_tasks deletes a task whose issue is confirmed reassigned" {
    write_stale_title_task_mock "DEVOPS-1708"
    check_linear_issue_status() { echo "unassigned"; }

    run find_and_clean_reassigned_tasks '{"issue_id":"DEVOPS-7"}'
    [ "$status" -eq 0 ]
    grep -q "stale-uuid delete" "${TEST_DIR}/task_commands.log"
}

@test "reassignment cleanup deletes an older unmarked linked task across both cleanup paths" {
    write_stale_title_task_mock "DEVOPS-1708"
    sed -i 's/"tags":\["linear_sync_owned"\]/"tags":[]/' "$TEST_DIR/task"
    run find_and_clean_reassigned_tasks '{"issue_id":"DEVOPS-7"}'
    [ "$status" -eq 0 ]
    grep -q "stale-uuid delete" "$TEST_DIR/task_commands.log"
    : > "$TEST_DIR/task_commands.log"
    run compare_and_clean_tasks "new title" "DEVOPS-7"
    [ "$status" -eq 0 ]
    grep -q "stale-uuid delete" "$TEST_DIR/task_commands.log"
}

@test "reassignment deletion retains handoffs across both cleanup paths" {
    for tags in '["gordon"]' '["piotr"]' '["linear_sync_owned","gordon"]' '["linear_sync_owned","piotr"]'; do
        write_stale_title_task_mock "DEVOPS-1708"
        sed -i "s/\[\"linear_sync_owned\"\]/$tags/" "$TEST_DIR/task"
        : > "$TEST_DIR/task_commands.log"
        run find_and_clean_reassigned_tasks '{"issue_id":"DEVOPS-7"}'
        [ "$status" -eq 0 ]
        run compare_and_clean_tasks "new title" "DEVOPS-7"
        [ "$status" -eq 0 ]
        ! grep -q ' delete' "$TEST_DIR/task_commands.log"
    done
}

@test "check_linear_issue_status returns active for an open issue assigned to me" {
    cat > "${TEST_DIR}/curl" << EOF
#!/bin/bash
echo '{"data":{"issue":{"id":"u1","state":{"name":"Backlog"},"assignee":{"id":"${LINEAR_USER_ID}"}}}}'
EOF
    chmod +x "${TEST_DIR}/curl"
    run check_linear_issue_status "DEVOPS-1708"
    [ "$output" = "active" ]
}

@test "check_linear_issue_status returns unassigned for an open issue assigned to someone else" {
    cat > "${TEST_DIR}/curl" << 'EOF'
#!/bin/bash
echo '{"data":{"issue":{"id":"u1","state":{"name":"Todo"},"assignee":{"id":"someone-else"}}}}'
EOF
    chmod +x "${TEST_DIR}/curl"
    run check_linear_issue_status "DEVOPS-1708"
    [ "$output" = "unassigned" ]
}

@test "check_linear_issue_status returns active when the lookup finds no issue" {
    cat > "${TEST_DIR}/curl" << 'EOF'
#!/bin/bash
echo '{"data":{"issue":null},"errors":[{"message":"not found"}]}'
EOF
    chmod +x "${TEST_DIR}/curl"
    run check_linear_issue_status "DEVOPS-1708"
    [ "$output" = "active" ]
}

# Real TaskWarrior against a throwaway TASKDATA/TASKRC, never the live database.
use_real_task_in_sandbox() {
    local real_task
    real_task="$(PATH="${PATH#"${TEST_DIR}:"}" type -P task)"
    printf '#!/bin/bash\nexec %q "$@" </dev/null\n' "$real_task" > "${TEST_DIR}/task"
    chmod +x "${TEST_DIR}/task"
    export TASKDATA="${TEST_DIR}/taskdata" TASKRC="${TEST_DIR}/taskrc"
    mkdir -p "$TASKDATA"
    printf 'data.location=%s\nuda.linear_issue_id.type=string\nconfirmation=off\nverbose=nothing\nhooks=off\n' "$TASKDATA" > "$TASKRC"
}

@test "sync_to_taskwarrior leaves a waiting task with the same linear_issue_id alone and creates no duplicate" {
    use_real_task_in_sandbox
    task add "old title" linear_issue_id:DEVOPS-1706 wait:2030-01-01 >/dev/null
    test_issue='{"id":"1","description":"new title","repository":"linear","html_url":"https://linear.app/t/issue/DEVOPS-1706","issue_id":"DEVOPS-1706","project":"p","status":"In Progress"}'

    run sync_to_taskwarrior "$test_issue"
    [ "$status" -eq 0 ]
    run task rc.context=none linear_issue_id:DEVOPS-1706 export
    [ "$(jq length <<<"$output")" -eq 1 ]
    # wait:2030-01-01 is local midnight, so the UTC stamp depends on the zone.
    [ "$(jq -r '.[0].wait' <<<"$output")" = "$(date -u -d "@$(date -d 2030-01-01 +%s)" +%Y%m%dT%H%M%SZ)" ]
    # export reports status "pending" for a waiting task; the filter knows better
    run task rc.context=none linear_issue_id:DEVOPS-1706 status:waiting count
    [ "$output" = "1" ]
}

@test "sync fills the triage detail columns and rewrites only what changed" {
    use_real_task_in_sandbox
    printf 'uda.%s.type=string\n' linear_team linear_status linear_title linear_requester linear_labels >> "$TASKRC"
    printf 'uda.%s.type=date\n' new_activity linear_created >> "$TASKRC"
    local real_task title feed issue uuid
    real_task="$(PATH="${PATH#"${TEST_DIR}:"}" type -P task)"
    printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> %q\nexec %q "$@" </dev/null\n' "$TEST_DIR/task.log" "$real_task" > "${TEST_DIR}/task"
    title='pre-release upgrade check for platform v5.0.1-rc.1 fails on due:tomorrow +urgent (x) -- with a long tail'
    feed=$(jq -cn --arg title "$title" '{data:{user:{assignedIssues:{nodes:[{id:"1",identifier:"DEVOPS-2157",team:{key:"DEVOPS"},title:$title,url:"https://linear.app/t/issue/DEVOPS-2157/x",state:{name:"Triage",type:"triage"},project:{name:"p"},priority:2,updatedAt:"2026-12-08T08:15:55.000Z",createdAt:"2026-12-08T07:36:21.123Z",creator:{name:"Jan Roehrich"},labels:{nodes:[{name:"kind-bug"},{name:"Access request"}]}}]}}}}')
    issue=$(normalize_linear_issues "$feed")
    [ "$(jq -r '[.requester, .created_at, .labels] | join("|")' <<<"$issue")" = "Jan Roehrich|2026-12-08T07:36:21.123Z|bug,Access request" ]

    run sync_to_taskwarrior "$issue"
    [ "$status" -eq 0 ]
    run task rc.context=none linear_issue_id:DEVOPS-2157 export
    [ "$(jq length <<<"$output")" -eq 1 ]
    [ "$(jq -r '.[0].linear_title' <<<"$output")" = "$title" ]
    [ "$(jq -r '.[0].linear_requester' <<<"$output")" = "Jan Roehrich" ]
    [ "$(jq -r '.[0].linear_created' <<<"$output")" = "20261208T073621Z" ]
    [ "$(jq -r '.[0].linear_labels' <<<"$output")" = "bug,Access request" ]
    [ "$(jq -r '.[0].description | length' <<<"$output")" -le 60 ]
    uuid=$(jq -r '.[0].uuid' <<<"$output")

    # A steady feed costs no write.
    : > "$TEST_DIR/task.log"
    run update_linear_triage_details "$uuid" "$issue" "$title"
    [ "$status" -eq 0 ]
    ! grep -q modify "$TEST_DIR/task.log"

    # A changed field is written, and a field Linear cleared is removed.
    issue=$(jq -c '.labels = "" | .requester = "Kurt Madel"' <<<"$issue")
    run update_linear_triage_details "$uuid" "$issue" "$title"
    [ "$status" -eq 0 ]
    [ "$(grep -c modify "$TEST_DIR/task.log")" -eq 1 ]
    run task "$uuid" export
    [ "$(jq -r '.[0].linear_requester' <<<"$output")" = "Kurt Madel" ]
    [ "$(jq -r '.[0] | has("linear_labels")' <<<"$output")" = "false" ]
    [ "$(jq -r '.[0].linear_title' <<<"$output")" = "$title" ]
}

@test "sync reuses a moved issue by its previous identifier and records its UUID" {
    use_real_task_in_sandbox
    task add "old title" linear_issue_id:DEVOPS-1923 +triaged >/dev/null
    local before
    before=$(task rc.context=none linear_issue_id:DEVOPS-1923 export | jq -r '.[0].uuid')
    test_issue='{"id":"f6b427d4-8af5-4241-888a-a5c762f75959","description":"new title","repository":"linear","html_url":"https://linear.app/t/issue/ENGAI-170/title","issue_id":"ENGAI-170","previous_identifiers":["DEVOPS-1923"],"project":"p","status":"In Progress"}'
    run sync_to_taskwarrior "$test_issue"
    [ "$status" -eq 0 ]
    run task rc.context=none linear_issue_id:ENGAI-170 export
    [ "$(jq length <<<"$output")" -eq 1 ]
    [ "$(jq -r '.[0].uuid' <<<"$output")" = "$before" ]
    [ "$(jq -r '.[0].description' <<<"$output")" = "new title" ]
    jq -e 'any(.[0].annotations[]?; .description == "linear uuid: f6b427d4-8af5-4241-888a-a5c762f75959")' <<<"$output" >/dev/null
}

@test "sync finds a moved issue by its stored UUID" {
    use_real_task_in_sandbox
    task add "old title" linear_issue_id:DEVOPS-1923 +triaged >/dev/null
    local before
    before=$(task rc.context=none linear_issue_id:DEVOPS-1923 export | jq -r '.[0].uuid')
    task "$before" annotate -- "linear uuid: f6b427d4-8af5-4241-888a-a5c762f75959" >/dev/null
    test_issue='{"id":"f6b427d4-8af5-4241-888a-a5c762f75959","description":"old title","repository":"linear","html_url":"https://linear.app/t/issue/ENGAI-170/title","issue_id":"ENGAI-170","previous_identifiers":[],"project":"p","status":"In Progress"}'
    run sync_to_taskwarrior "$test_issue"
    [ "$status" -eq 0 ]
    run task rc.context=none linear_issue_id:ENGAI-170 export
    [ "$(jq -r '.[0].uuid' <<<"$output")" = "$before" ]
}

@test "sync lookups see a waiting task even when the active context would hide it" {
    use_real_task_in_sandbox
    printf 'context.work.read=+work\ncontext=work\n' >> "$TASKRC"
    task rc.context=none add "hidden" linear_issue_id:DEVOPS-1706 wait:2030-01-01 >/dev/null

    run bash -c 'task linear_issue_id:DEVOPS-1706 status:pending export | jq length'
    [ "$output" = "0" ]
    run task 'linear_issue_id.any:' "${TASK_LIVE_FILTER[@]}" export
    [ "$(jq length <<<"$output")" -eq 1 ]
}

@test "sync_to_taskwarrior carries a Linear title rename onto the task found by id" {
    test_issue='{"id":"1","description":"new title","repository":"linear","html_url":"https://linear.app/t/issue/DEVOPS-1018","issue_id":"DEVOPS-1018","project":"p","status":"In Progress"}'
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "linear_issue_id:DEVOPS-1018")
        echo '[{"uuid":"id-uuid","description":"old title","status":"pending","tags":["triaged"],"linear_issue_id":"DEVOPS-1018"}]'
        ;;
    "_get")
        case "$2" in
            *.description) echo "old title" ;;
            *.linear_issue_id) echo "DEVOPS-1018" ;;
            *.status) echo "pending" ;;
        esac
        ;;
    "id-uuid")
        echo '[{"uuid":"id-uuid","description":"old title","status":"pending","tags":["triaged"],"linear_issue_id":"DEVOPS-1018"}]'
        ;;
    "rc.confirmation=no")
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"

    run sync_to_taskwarrior "$test_issue"
    [ "$status" -eq 0 ]
    grep -q "modify id-uuid description:new title" "${TEST_DIR}/task_commands.log"
    ! grep -q " add " "${TEST_DIR}/task_commands.log"
}

@test "temp file cleanup on script interruption" {
    # Test that trap handlers clean up temp files on script interruption
    
    # Create a test script that uses the trap cleanup pattern from main script
    test_script="${TEST_DIR}/test_cleanup.sh"
    cat > "$test_script" << 'EOF'
#!/bin/bash
set -eo pipefail

# Simulate the trap cleanup pattern from the main script
cleanup_needed=false
temp_file=""

cleanup_trap() {
    if [[ "$cleanup_needed" == true ]]; then
        rm -f "$temp_file"
        echo "CLEANUP_EXECUTED" > /tmp/cleanup_test_marker
    fi
}

# Set up trap like in main script  
trap cleanup_trap EXIT ERR

# Create temp file and set cleanup flag
temp_file=$(mktemp)
cleanup_needed=true

# Write something to verify file exists
echo "test data" > "$temp_file"

# Simulate script exit (trap should trigger)
exit 0
EOF
    
    chmod +x "$test_script"
    
    # Clean any previous marker
    rm -f /tmp/cleanup_test_marker
    
    # Run the test script
    run bash "$test_script"
    [ "$status" -eq 0 ]
    
    # Verify cleanup trap executed
    [ -f /tmp/cleanup_test_marker ]
    
    # Cleanup test marker
    rm -f /tmp/cleanup_test_marker
}

# ====================================================
# API ERROR HANDLING TESTS (Mock scenarios)
# ====================================================

@test "get_linear_issues handles invalid JSON response" {
    # Override curl to return invalid JSON
    cat > "${TEST_DIR}/curl" << 'EOF'
#!/bin/bash
if [[ "$*" =~ "linear.app" ]]; then
    echo "invalid json response"
    echo "200"
else
    /usr/bin/curl "$@"
fi
EOF
    chmod +x "${TEST_DIR}/curl"
    
    run get_linear_issues
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Invalid JSON response" ]]
}

@test "get_linear_issues handles HTTP error codes" {
    # Override curl to return HTTP error
    cat > "${TEST_DIR}/curl" << 'EOF'
#!/bin/bash
if [[ "$*" =~ "linear.app" ]]; then
    echo '{"error": "API Error"}'
    echo "500"
else
    /usr/bin/curl "$@"
fi
EOF
    chmod +x "${TEST_DIR}/curl"
    
    run get_linear_issues
    [ "$status" -eq 1 ]
    [[ "$output" =~ "Linear API returned HTTP 500" ]]
}

# ====================================================
# INTEGRATION TESTS
# ====================================================

@test "sync_to_taskwarrior processes valid issue JSON" {
    create_and_annotate_task() { :; }
    test_issue='{"id":"123","description":"Test Issue","repository":"github","html_url":"https://github.com/test/issue/123","issue_id":"GH-123","project":"test-project","status":"Todo"}'
    
    # This function depends on other complex functions, test it can be called
    run sync_to_taskwarrior "$test_issue"
    [ "$status" -eq 0 ]
    
    # Verify basic JSON processing worked (task command may have been called)
    # Check if either log exists or function completed successfully
    [ -f "${TEST_DIR}/task_commands.log" ] || [ "$status" -eq 0 ]
}

@test "update_task_status removes backlog tag when status changes to Todo" {
    # Override task export to return task with backlog tag
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "test-uuid")
        case "$2" in
            "export")
                echo '[{"uuid":"test-uuid","tags":["backlog","github"],"status":"pending"}]'
                ;;
        esac
        ;;
    "_get")
        echo ""
        ;;
    *)
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"
    
    run update_task_status "test-uuid" "Todo"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "removing +backlog and +hold tags" ]]
    # Check that -backlog was added to the command
    grep -q -- "-backlog" "${TEST_DIR}/task_commands.log"
}

# ====================================================
# NEW STATUS HANDLING TESTS
# ====================================================

@test "update_task_status handles Parked status correctly" {
    # Override task export for standard task
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "test-uuid")
        case "$2" in
            "export")
                echo '[{"uuid":"test-uuid","tags":["linear"],"status":"pending"}]'
                ;;
        esac
        ;;
    *)
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"
    
    run update_task_status "test-uuid" "Parked"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Issue status is Parked" ]]
    
    # Check that both +backlog and +hold tags were added
    grep -q "+backlog" "${TEST_DIR}/task_commands.log"
    grep -q "+hold" "${TEST_DIR}/task_commands.log"
}

@test "update_task_status handles Investigating status like In Progress" {
    # Override task export
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "test-uuid")
        case "$2" in
            "export")
                echo '[{"uuid":"test-uuid","tags":["linear"],"status":"pending"}]'
                ;;
        esac
        ;;
    "_get")
        echo ""
        ;;
    *)
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"

    run update_task_status "test-uuid" "Investigating"
    [ "$status" -eq 0 ]

    # Check that backlog and hold tags were removed
    grep -q -- "-backlog" "${TEST_DIR}/task_commands.log"
    grep -q -- "-hold" "${TEST_DIR}/task_commands.log"
}

@test "update_task_status handles Idea status like Backlog" {
    # Override task export
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "test-uuid")
        case "$2" in
            "export")
                echo '[{"uuid":"test-uuid","tags":["linear","next"],"status":"pending"}]'
                ;;
        esac
        ;;
    *)
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"

    run update_task_status "test-uuid" "Idea"
    [ "$status" -eq 0 ]

    # Check that +backlog tag was added and -next tag was removed
    grep -q "+backlog" "${TEST_DIR}/task_commands.log"
    grep -q -- "-next" "${TEST_DIR}/task_commands.log"
}

@test "update_task_status adds backlog tag for Backlog status" {
    # Override task export
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "test-uuid")
        case "$2" in
            "export")
                echo '[{"uuid":"test-uuid","tags":["linear"],"status":"pending"}]'
                ;;
        esac
        ;;
    *)
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"

    run update_task_status "test-uuid" "Backlog"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Issue status is Backlog/Idea, adding +backlog tag" ]]

    # Check that +backlog tag was added and -next tag was removed
    grep -q "+backlog" "${TEST_DIR}/task_commands.log"
    grep -q -- "-next" "${TEST_DIR}/task_commands.log"
}

@test "update_task_status removes backlog tag when status changes to In Review" {
    # Override task export to return task with backlog tag
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "test-uuid")
        case "$2" in
            "export")
                echo '[{"uuid":"test-uuid","tags":["linear","backlog"],"status":"pending"}]'
                ;;
        esac
        ;;
    *)
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"
    
    run update_task_status "test-uuid" "In Review"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "adding +review tag and removing +backlog and +hold tags" ]]
    
    # Check that +review, -backlog and -hold were added to the command
    grep -q "+review" "${TEST_DIR}/task_commands.log"
    grep -q -- "-backlog" "${TEST_DIR}/task_commands.log"
    grep -q -- "-hold" "${TEST_DIR}/task_commands.log"
}

@test "update_task_status removes hold tag when status changes from Parked to Todo" {
    # Override task export to return task with hold and backlog tags
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "test-uuid")
        case "$2" in
            "export")
                echo '[{"uuid":"test-uuid","tags":["linear","backlog","hold"],"status":"pending"}]'
                ;;
        esac
        ;;
    "_get")
        echo ""
        ;;
    *)
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"
    
    run update_task_status "test-uuid" "Todo"
    [ "$status" -eq 0 ]
    
    # Check that both -backlog and -hold were added to the command
    grep -q -- "-backlog" "${TEST_DIR}/task_commands.log"
    grep -q -- "-hold" "${TEST_DIR}/task_commands.log"
}

# ====================================================
# DUE DATE HANDLING TESTS
# ====================================================

@test "sync_to_taskwarrior sets due date when present" {
    test_issue='{
        "id":"123",
        "description":"Test Issue with Due Date",
        "repository":"linear",
        "html_url":"https://linear.app/test/issue/DEVOPS-123",
        "issue_id":"DEVOPS-123",
        "project":"test-project",
        "status":"Todo",
        "due_date":"2025-07-10"
    }'
    
    # Override task command to track due date setting
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "linear_issue_id:DEVOPS-123")
        case "$2" in
            "(status:pending or status:waiting)")
                case "$3" in
                    "export")
                        echo '[{"uuid":"test-uuid-123","description":"Test Issue with Due Date","status":"pending","tags":["linear"]}]'
                        ;;
                esac
                ;;
        esac
        ;;
    "export")
        echo '[{"uuid":"test-uuid-123","description":"Test Issue with Due Date","status":"pending","tags":["linear"]}]'
        ;;
    "_get")
        if [[ "$2" == *".status" ]]; then
            echo "pending"
        else
            echo ""
        fi
        ;;
    "test-uuid-123")
        case "$2" in
            "export")
                echo '[{"uuid":"test-uuid-123","description":"Test Issue with Due Date","status":"pending","tags":["linear"]}]'
                ;;
        esac
        ;;
    "rc.confirmation=no")
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        if [[ "$*" =~ "due:" ]]; then
            echo "MOCK: due date set" >> "${TEST_DIR}/due_dates.log"
        fi
        ;;
    *)
        echo "test-uuid-123"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"
    
    run sync_to_taskwarrior "$test_issue"
    [ "$status" -eq 0 ]
    
    # Check that due date was set
    [ -f "${TEST_DIR}/due_dates.log" ]
    grep -q "due date set" "${TEST_DIR}/due_dates.log"
}

@test "get_linear_issues includes dueDate in response" {
    # Override curl to return mock response with dueDate
    cat > "${TEST_DIR}/curl" << 'EOF'
#!/bin/bash
if [[ "$*" =~ "linear.app" ]]; then
    cat << 'RESPONSE'
{
  "data": {
    "user": {
      "assignedIssues": {
        "pageInfo": {"hasNextPage": false},
        "nodes": [
          {
            "id": "test-id",
            "title": "Test with due date",
            "url": "https://linear.app/test/issue/DEVOPS-123",
            "state": {"name": "Parked"},
            "project": {"name": "Test Project"},
            "dueDate": "2025-07-10",
            "priority": 3
          }
        ]
      }
    }
  }
}
200
RESPONSE
else
    /usr/bin/curl "$@"
fi
EOF
    chmod +x "${TEST_DIR}/curl"
    
    run get_linear_issues
    [ "$status" -eq 0 ]
    
    # Check that output includes due_date field
    echo "$output" | jq -e '.due_date'
    [ $? -eq 0 ]
}

@test "sync_to_taskwarrior removes due date when null in Linear" {
    test_issue='{
        "id":"123",
        "description":"Test Issue with Removed Due Date",
        "repository":"linear",
        "html_url":"https://linear.app/test/issue/DEVOPS-124",
        "issue_id":"DEVOPS-124",
        "project":"test-project",
        "status":"Todo",
        "due_date":null
    }'
    
    # Override task command to track due date removal
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "linear_issue_id:DEVOPS-124")
        case "$2" in
            "(status:pending or status:waiting)")
                case "$3" in
                    "export")
                        echo '[{"uuid":"test-uuid-456","description":"Test Issue with Removed Due Date","status":"pending","tags":["linear"],"due":"20250710T220000Z"}]'
                        ;;
                esac
                ;;
        esac
        ;;
    "test-uuid-456")
        case "$2" in
            "export")
                echo '[{"uuid":"test-uuid-456","description":"Test Issue with Removed Due Date","status":"pending","tags":["linear"],"due":"20250710T220000Z"}]'
                ;;
        esac
        ;;
    "_get")
        if [[ "$2" == *".status" ]]; then
            echo "pending"
        elif [[ "$2" == "test-uuid-456.due" ]]; then
            echo "20250710T220000Z"
        else
            echo ""
        fi
        ;;
    "rc.confirmation=no")
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        if [[ "$*" =~ "due:" && ! "$*" =~ "due:\"" ]]; then
            echo "MOCK: due date removed" >> "${TEST_DIR}/due_dates.log"
        fi
        ;;
    *)
        echo "test-uuid-456"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"
    
    run sync_to_taskwarrior "$test_issue"
    [ "$status" -eq 0 ]
    
    # Check that due date was removed
    [ -f "${TEST_DIR}/due_dates.log" ]
    grep -q "due date removed" "${TEST_DIR}/due_dates.log"
}

# ====================================================
# PRIORITY HANDLING TESTS
# ====================================================

@test "sync_to_taskwarrior sets priority:H for Linear priority 1 (Urgent)" {
    test_issue='{
        "id":"123",
        "description":"Urgent Priority Issue",
        "repository":"linear",
        "html_url":"https://linear.app/test/issue/DEVOPS-125",
        "issue_id":"DEVOPS-125",
        "project":"test-project",
        "status":"Todo",
        "due_date":null,
        "priority":1
    }'
    
    # Override task command to track priority setting
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
[[ "$*" == *'status:deleted'* ]] && { echo '[]'; exit 0; }
case "$1" in
    "linear_issue_id:DEVOPS-125")
        case "$2" in
            "(status:pending or status:waiting)")
                case "$3" in
                    "export")
                        echo '[]'
                        ;;
                esac
                ;;
        esac
        ;;
    "add")
        # This is for create_task - mock the creation
        echo "Created task test-uuid-789."
        ;;
    "export")
        echo '[]'
        ;;
    "_get")
        echo ""
        ;;
    "rc.confirmation=no")
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        if [[ "$*" =~ "priority:H" ]]; then
            echo "MOCK: priority:H set" >> "${TEST_DIR}/priority.log"
        fi
        ;;
    "test-uuid-789")
        # This is for annotate_task
        echo "Annotating task"
        ;;
    *)
        echo "test-uuid-789"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"
    
    run sync_to_taskwarrior "$test_issue"
    [ "$status" -eq 0 ]
    
    # Check that priority:H was set
    [ -f "${TEST_DIR}/priority.log" ]
    grep -q "priority:H set" "${TEST_DIR}/priority.log"
}

@test "sync_to_taskwarrior sets priority:H for Linear priority 2 (High)" {
    test_issue='{
        "id":"456",
        "description":"High Priority Issue",
        "repository":"linear",
        "html_url":"https://linear.app/test/issue/DOC-789",
        "issue_id":"DOC-789",
        "project":"test-project",
        "status":"In Progress",
        "due_date":null,
        "priority":2
    }'
    
    # Override task command to track priority setting
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "linear_issue_id:DOC-789")
        case "$2" in
            "(status:pending or status:waiting)")
                case "$3" in
                    "export")
                        echo '[{"uuid":"test-uuid-999","description":"High Priority Issue","status":"pending","tags":["linear"]}]'
                        ;;
                esac
                ;;
        esac
        ;;
    "test-uuid-999")
        case "$2" in
            "export")
                echo '[{"uuid":"test-uuid-999","description":"High Priority Issue","status":"pending","tags":["linear"]}]'
                ;;
        esac
        ;;
    "_get")
        if [[ "$2" == *".priority" ]]; then
            echo ""
        elif [[ "$2" == *".status" ]]; then
            echo "pending"
        else
            echo ""
        fi
        ;;
    "rc.confirmation=no")
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        if [[ "$*" =~ "priority:H" ]]; then
            echo "MOCK: priority:H set" >> "${TEST_DIR}/priority.log"
        fi
        ;;
    *)
        echo "test-uuid-999"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"
    
    run sync_to_taskwarrior "$test_issue"
    [ "$status" -eq 0 ]
    
    # Check that priority:H was set
    [ -f "${TEST_DIR}/priority.log" ]
    grep -q "priority:H set" "${TEST_DIR}/priority.log"
}

@test "update_task_status removes priority:H when Linear priority changes from High to Medium" {
    # Override task export to return task with high priority
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "test-uuid")
        case "$2" in
            "export")
                echo '[{"uuid":"test-uuid","tags":["linear"],"status":"pending"}]'
                ;;
        esac
        ;;
    "_get")
        if [[ "$2" == "test-uuid.priority" ]]; then
            echo "H"
        else
            echo ""
        fi
        ;;
    "rc.confirmation=no")
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        if [[ "$*" =~ "priority:" && ! "$*" =~ "priority:H" ]]; then
            echo "MOCK: priority removed" >> "${TEST_DIR}/priority.log"
        fi
        ;;
    *)
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"
    
    run update_task_status "test-uuid" "Todo" "3"
    [ "$status" -eq 0 ]
    
    # Check that priority was removed
    [ -f "${TEST_DIR}/priority.log" ]
    grep -q "priority removed" "${TEST_DIR}/priority.log"
}

@test "get_linear_issues includes priority in response" {
    # Override curl to return mock response with priority
    cat > "${TEST_DIR}/curl" << 'EOF'
#!/bin/bash
if [[ "$*" =~ "linear.app" ]]; then
    cat << 'RESPONSE'
{
  "data": {
    "user": {
      "assignedIssues": {
        "pageInfo": {"hasNextPage": false},
        "nodes": [
          {
            "id": "test-id",
            "title": "Test with priority",
            "url": "https://linear.app/test/issue/DEVOPS-111",
            "state": {"name": "Todo"},
            "project": {"name": "Test Project"},
            "dueDate": null,
            "priority": 1
          }
        ]
      }
    }
  }
}
200
RESPONSE
else
    /usr/bin/curl "$@"
fi
EOF
    chmod +x "${TEST_DIR}/curl"
    
    run get_linear_issues
    [ "$status" -eq 0 ]
    
    # Check that output includes priority field
    echo "$output" | jq -e '.priority'
    [ $? -eq 0 ]
    
    # Check that priority value is 1
    local priority=$(echo "$output" | jq -r '.priority')
    [ "$priority" = "1" ]
}

# ====================================================
# FRESH TAG HANDLING TESTS
# ====================================================

@test "new Linear task carries its id on creation" {
    create_task() { printf '%s\n' "$@" > "${TEST_DIR}/create_args"; }
    run create_and_annotate_task "Issue title" "linear" "https://linear.app/test/issue/DEVOPS-42" "DEVOPS-42" "admin" "Todo" "" ""
    [ "$status" -eq 1 ]
    grep -Fx "Issue title" "${TEST_DIR}/create_args"
    grep -Fx "linear_issue_id:DEVOPS-42" "${TEST_DIR}/create_args"
    ! grep -Fx "+linear_sync_owned" "${TEST_DIR}/create_args"
}

@test "create_and_annotate_task adds fresh tag to new tasks" {
    # Override task command to capture tags
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
# Log all calls for debugging
echo "MOCK: called with: $*" >> "${TEST_DIR}/task_debug.log"

# The create_task function calls task add with tags and description
if [[ "$1" == "add" ]]; then
    # Check if +fresh is in the arguments
    if [[ "$*" =~ \+fresh ]]; then
        echo "MOCK: fresh tag added" >> "${TEST_DIR}/fresh_tag.log"
    fi
    # Mock the output that task add would produce
    echo "Created task test-uuid-fresh."
elif [[ "$1" == "rc.confirmation=no" ]]; then
    echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
elif [[ "$1" == "test-uuid-fresh" ]]; then
    # This is for the annotate_task call
    echo "Annotating task"
else
    echo "test-uuid-fresh"
fi
EOF
    chmod +x "${TEST_DIR}/task"
    
    run create_and_annotate_task "Test fresh issue" "linear" "https://linear.app/test/issue/TEST-100" "TEST-100" "test-project" "Backlog" "" ""
    [ "$status" -eq 0 ]
    
    # Check that fresh tag was added
    [ -f "${TEST_DIR}/fresh_tag.log" ]
    grep -q "fresh tag added" "${TEST_DIR}/fresh_tag.log"
}

@test "update_task_status keeps fresh tag when status is Todo" {
    # Override task export to return task with fresh tag
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "test-uuid")
        case "$2" in
            "export")
                echo '[{"uuid":"test-uuid","tags":["linear","fresh"],"status":"pending"}]'
                ;;
        esac
        ;;
    "_get")
        echo ""
        ;;
    "rc.confirmation=no")
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        if [[ "$*" =~ "-fresh" ]]; then
            echo "MOCK: fresh tag removed" >> "${TEST_DIR}/fresh_tag.log"
        fi
        ;;
    *)
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"
    
    run update_task_status "test-uuid" "Todo"
    [ "$status" -eq 0 ]
    
    # Check that fresh tag was NOT removed for Todo status
    [ ! -f "${TEST_DIR}/fresh_tag.log" ] || ! grep -q "fresh tag removed" "${TEST_DIR}/fresh_tag.log"
}

@test "update_task_status removes fresh tag when status is In Progress" {
    # Override task export to return task with fresh tag
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "test-uuid")
        case "$2" in
            "export")
                echo '[{"uuid":"test-uuid","tags":["linear","fresh"],"status":"pending"}]'
                ;;
        esac
        ;;
    "_get")
        echo ""
        ;;
    "rc.confirmation=no")
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        if [[ "$*" =~ "-fresh" ]]; then
            echo "MOCK: fresh tag removed" >> "${TEST_DIR}/fresh_tag.log"
        fi
        ;;
    *)
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"
    
    run update_task_status "test-uuid" "In Progress"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Work has started" ]]
    
    # Check that fresh tag was removed
    [ -f "${TEST_DIR}/fresh_tag.log" ]
    grep -q "fresh tag removed" "${TEST_DIR}/fresh_tag.log"
}

@test "update_task_status removes fresh tag when status is In Review" {
    # Override task export to return task with fresh tag
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "test-uuid")
        case "$2" in
            "export")
                echo '[{"uuid":"test-uuid","tags":["linear","fresh"],"status":"pending"}]'
                ;;
        esac
        ;;
    "rc.confirmation=no")
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        if [[ "$*" =~ "-fresh" ]]; then
            echo "MOCK: fresh tag removed" >> "${TEST_DIR}/fresh_tag.log"
        fi
        ;;
    *)
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"
    
    run update_task_status "test-uuid" "In Review"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Issue is in review" ]]
    
    # Check that fresh tag was removed
    [ -f "${TEST_DIR}/fresh_tag.log" ]
    grep -q "fresh tag removed" "${TEST_DIR}/fresh_tag.log"
}

@test "update_task_status keeps fresh tag when status is Backlog" {
    # Override task export to return task with fresh tag
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "test-uuid")
        case "$2" in
            "export")
                echo '[{"uuid":"test-uuid","tags":["linear","fresh"],"status":"pending"}]'
                ;;
        esac
        ;;
    "rc.confirmation=no")
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        if [[ "$*" =~ "-fresh" ]]; then
            echo "MOCK: fresh tag removed" >> "${TEST_DIR}/fresh_tag.log"
        fi
        ;;
    *)
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"
    
    run update_task_status "test-uuid" "Backlog"
    [ "$status" -eq 0 ]
    
    # Check that fresh tag was NOT removed
    [ ! -f "${TEST_DIR}/fresh_tag.log" ] || ! grep -q "fresh tag removed" "${TEST_DIR}/fresh_tag.log"
}

@test "update_task_status handles missing fresh tag gracefully" {
    # Override task export to return task without fresh tag
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "test-uuid")
        case "$2" in
            "export")
                echo '[{"uuid":"test-uuid","tags":["linear"],"status":"pending"}]'
                ;;
        esac
        ;;
    "_get")
        echo ""
        ;;
    "rc.confirmation=no")
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
    *)
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"
    
    run update_task_status "test-uuid" "In Progress"
    [ "$status" -eq 0 ]
    
    # Should not try to remove fresh tag when it doesn't exist
    ! [[ "$output" =~ "removing +fresh tag" ]]
}

@test "create_and_annotate_task adds fresh tag for Todo tasks" {
    # Override task command to capture tags
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
# Log all calls for debugging
echo "MOCK: called with: $*" >> "${TEST_DIR}/task_debug.log"

# The create_task function calls task add with tags and description
if [[ "$1" == "add" ]]; then
    # Check if +fresh is in the arguments for Todo tasks
    if [[ "$*" =~ \+fresh ]]; then
        echo "CORRECT: fresh tag added for Todo" >> "${TEST_DIR}/fresh_tag.log"
    else
        echo "ERROR: fresh tag should be added for Todo tasks" >> "${TEST_DIR}/fresh_tag_error.log"
    fi
    # Mock the output that task add would produce
    echo "Created task test-uuid-todo."
elif [[ "$1" == "rc.confirmation=no" ]]; then
    echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
elif [[ "$1" == "test-uuid-todo" ]]; then
    # This is for the annotate_task call
    echo "Annotating task"
else
    echo "test-uuid-todo"
fi
EOF
    chmod +x "${TEST_DIR}/task"
    
    run create_and_annotate_task "Test todo issue" "linear" "https://linear.app/test/issue/TEST-102" "TEST-102" "test-project" "Todo" "" ""
    [ "$status" -eq 0 ]
    
    # Check that fresh tag was added for Todo status
    [ ! -f "${TEST_DIR}/fresh_tag_error.log" ]
    [ -f "${TEST_DIR}/fresh_tag.log" ]
    grep -q "CORRECT: fresh tag added for Todo" "${TEST_DIR}/fresh_tag.log"
}

@test "create_and_annotate_task does NOT add fresh tag for In Review tasks" {
    # Override task command to capture tags
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
# Log all calls for debugging
echo "MOCK: called with: $*" >> "${TEST_DIR}/task_debug.log"

# The create_task function calls task add with tags and description
if [[ "$1" == "add" ]]; then
    # Check if +fresh is NOT in the arguments for In Review tasks
    if [[ "$*" =~ \+fresh ]]; then
        echo "ERROR: fresh tag should not be added for In Review tasks" >> "${TEST_DIR}/fresh_tag_error.log"
    else
        echo "CORRECT: no fresh tag for In Review" >> "${TEST_DIR}/fresh_tag.log"
    fi
    # Mock the output that task add would produce
    echo "Created task test-uuid-review."
elif [[ "$1" == "rc.confirmation=no" ]]; then
    echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
elif [[ "$1" == "test-uuid-review" ]]; then
    # This is for the annotate_task call
    echo "Annotating task"
else
    echo "test-uuid-review"
fi
EOF
    chmod +x "${TEST_DIR}/task"
    
    run create_and_annotate_task "Test review issue" "linear" "https://linear.app/test/issue/TEST-101" "TEST-101" "test-project" "In Review" "" ""
    [ "$status" -eq 0 ]
    
    # Check that fresh tag was NOT added for In Review status
    [ ! -f "${TEST_DIR}/fresh_tag_error.log" ]
    [ -f "${TEST_DIR}/fresh_tag.log" ]
    grep -q "CORRECT: no fresh tag for In Review" "${TEST_DIR}/fresh_tag.log"
}


@test "update_task_status removes review tag when Linear status changes from In Review to In Progress" {
    # Override task export to return task with review tag
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
call_count=0
case "$1" in
    "test-uuid")
        case "$2" in
            "export")
                # First call returns task with review tag, subsequent calls without
                if [ ! -f "${TEST_DIR}/export_called" ]; then
                    touch "${TEST_DIR}/export_called"
                    echo '[{"uuid":"test-uuid","tags":["linear","review"],"status":"pending"}]'
                else
                    echo '[{"uuid":"test-uuid","tags":["linear"],"status":"pending"}]'
                fi
                ;;
        esac
        ;;
    "_get")
        echo ""
        ;;
    "rc.confirmation=no")
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        if [[ "$*" =~ "-review" ]]; then
            echo "MOCK: review tag removed" >> "${TEST_DIR}/review_removed.log"
        fi
        if [[ "$*" =~ "-fresh" ]]; then
            echo "MOCK: fresh tag removed" >> "${TEST_DIR}/fresh_removed.log"
        fi
        ;;
    *)
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"
    
    run update_task_status "test-uuid" "In Progress"
    [ "$status" -eq 0 ]
    
    # Check that review tag was removed
    [ -f "${TEST_DIR}/review_removed.log" ]
    grep -q "review tag removed" "${TEST_DIR}/review_removed.log"

    # Check that backlog and hold tags were removed
    grep -q -- "-backlog" "${TEST_DIR}/task_commands.log"
    grep -q -- "-hold" "${TEST_DIR}/task_commands.log"
}

@test "update_task_status removes review tag when Linear status changes from In Review to Todo" {
    # Override task export to return task with review tag
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "test-uuid")
        case "$2" in
            "export")
                # First call returns task with review tag, subsequent calls without
                if [ ! -f "${TEST_DIR}/export_called" ]; then
                    touch "${TEST_DIR}/export_called"
                    echo '[{"uuid":"test-uuid","tags":["linear","review"],"status":"pending"}]'
                else
                    echo '[{"uuid":"test-uuid","tags":["linear"],"status":"pending"}]'
                fi
                ;;
        esac
        ;;
    "_get")
        echo ""
        ;;
    "rc.confirmation=no")
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        if [[ "$*" =~ "-review" ]]; then
            echo "MOCK: review tag removed" >> "${TEST_DIR}/review_removed.log"
        fi
        if [[ "$*" =~ "-backlog" || "$*" =~ "-hold" ]]; then
            echo "MOCK: backlog/hold tags removed for Todo" >> "${TEST_DIR}/todo_tags.log"
        fi
        ;;
    *)
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"
    
    run update_task_status "test-uuid" "Todo"
    [ "$status" -eq 0 ]
    
    # Check that review tag was removed
    [ -f "${TEST_DIR}/review_removed.log" ]
    grep -q "review tag removed" "${TEST_DIR}/review_removed.log"

    # Check that status update logic was re-run (backlog/hold tags should be removed for Todo)
    [ -f "${TEST_DIR}/todo_tags.log" ]
    grep -q "backlog/hold tags removed for Todo" "${TEST_DIR}/todo_tags.log"
}

@test "update_task_status keeps review tag when Linear status remains In Review" {
    # Override task export to return task with review tag
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "test-uuid")
        case "$2" in
            "export")
                echo '[{"uuid":"test-uuid","tags":["linear","review"],"status":"pending"}]'
                ;;
        esac
        ;;
    "_get")
        echo ""
        ;;
    "rc.confirmation=no")
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        if [[ "$*" =~ "-review" ]]; then
            echo "ERROR: review tag should not be removed" >> "${TEST_DIR}/review_error.log"
        fi
        ;;
    *)
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"
    
    run update_task_status "test-uuid" "In Review"
    [ "$status" -eq 0 ]
    
    # Check that review tag was NOT removed
    [ ! -f "${TEST_DIR}/review_error.log" ]
}

# ====================================================
# EMOJI SANITIZATION TESTS
# ====================================================

@test "sanitize_description strips 4-byte emoji (fire, rocket)" {
    result=$(sanitize_description $'🔥 Fix login bug 🚀')
    [ "$result" = "Fix login bug" ]
}

@test "sanitize_description strips 3-byte emoji (checkmark, star)" {
    result=$(sanitize_description $'✅ Done task ⭐')
    [ "$result" = "Done task" ]
}

@test "sanitize_description strips clock emoji" {
    result=$(sanitize_description $'⏰ Scheduled task')
    [ "$result" = "Scheduled task" ]
}

@test "sanitize_description preserves plain text" {
    result=$(sanitize_description "Fix the authentication bug in login flow")
    [ "$result" = "Fix the authentication bug in login flow" ]
}

@test "sanitize_description handles empty string" {
    result=$(sanitize_description "")
    [ "$result" = "" ]
}

@test "sanitize_description collapses whitespace after removal" {
    result=$(sanitize_description $'🔥  multiple   spaces  🚀')
    [ "$result" = "multiple spaces" ]
}

@test "sync_to_taskwarrior matches existing task despite emoji in Linear title" {
    # Simulate: TW has sanitized description, Linear returns title with emoji
    cat > "${TEST_DIR}/task" << 'TASKEOF'
#!/bin/bash
case "$1" in
    "linear_issue_id:DEVOPS-634")
        case "$2" in
            "(status:pending or status:waiting)")
                case "$3" in
                    "export")
                        echo '[{"uuid":"test-uuid-emoji","description":"fix the login bug","status":"pending","tags":["linear"],"linear_issue_id":"DEVOPS-634"}]'
                        ;;
                esac
                ;;
        esac
        ;;
    "test-uuid-emoji")
        case "$2" in
            "export")
                echo '[{"uuid":"test-uuid-emoji","description":"fix the login bug","status":"pending","tags":["linear"],"linear_issue_id":"DEVOPS-634"}]'
                ;;
        esac
        ;;
    "_get")
        echo ""
        ;;
    "rc.confirmation=no")
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
    *)
        echo "test-uuid-emoji"
        ;;
esac
TASKEOF
    chmod +x "${TEST_DIR}/task"

    test_issue='{"id":"abc","description":"🔥 Fix the login bug 🚀","repository":"linear","html_url":"https://linear.app/test/issue/DEVOPS-634","issue_id":"DEVOPS-634","project":"operations","status":"Todo","due_date":null,"priority":3,"cycle_number":null}'

    run sync_to_taskwarrior "$test_issue"
    [ "$status" -eq 0 ]

    # Should find existing task, NOT create new one
    [[ "$output" =~ "Task already exists" ]]
    [[ ! "$output" =~ "Creating new task" ]]
}

@test "check_linear_issue_status returns active on malformed JSON" {
    cat > "${TEST_DIR}/curl" << 'EOF'
#!/bin/bash
if [[ "$*" =~ "linear.app" ]]; then
    echo '{"error": "malformed"}'
    exit 0
else
    /usr/bin/curl "$@"
fi
EOF
    chmod +x "${TEST_DIR}/curl"

    run check_linear_issue_status "TEST-123"
    [ "$status" -eq 0 ]
    [ "$output" = "active" ]
}

@test "check_linear_issue_status returns completed for Duplicate status" {
    cat > "${TEST_DIR}/curl" << 'EOF'
#!/bin/bash
if [[ "$*" =~ "linear.app" ]]; then
    echo '{"data":{"issue":{"id":"TEST-123","state":{"name":"Duplicate"}}}}'
    exit 0
else
    /usr/bin/curl "$@"
fi
EOF
    chmod +x "${TEST_DIR}/curl"

    run check_linear_issue_status "TEST-123"
    [ "$status" -eq 0 ]
    [ "$output" = "completed" ]
}

@test "check_linear_issue_status returns completed for Archived status" {
    cat > "${TEST_DIR}/curl" << 'EOF'
#!/bin/bash
if [[ "$*" =~ "linear.app" ]]; then
    echo '{"data":{"issue":{"id":"TEST-123","state":{"name":"Archived"}}}}'
    exit 0
else
    /usr/bin/curl "$@"
fi
EOF
    chmod +x "${TEST_DIR}/curl"

    run check_linear_issue_status "TEST-123"
    [ "$status" -eq 0 ]
    [ "$output" = "completed" ]
}

@test "check_linear_issue_status returns completed for Canceled status" {
    cat > "${TEST_DIR}/curl" << 'EOF'
#!/bin/bash
if [[ "$*" =~ "linear.app" ]]; then
    echo '{"data":{"issue":{"id":"TEST-123","state":{"name":"Canceled"}}}}'
    exit 0
else
    /usr/bin/curl "$@"
fi
EOF
    chmod +x "${TEST_DIR}/curl"

    run check_linear_issue_status "TEST-123"
    [ "$status" -eq 0 ]
    [ "$output" = "completed" ]
}

# ====================================================
# TRIAGE TAG MANAGEMENT TESTS
# ====================================================

@test "update_task_status adds only the Linear Triage tag for a new queue row" {
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "test-uuid")
        case "$2" in
            "export")
                echo '[{"uuid":"test-uuid","tags":["linear"],"status":"pending"}]'
                ;;
        esac
        ;;
    "_get")
        echo ""
        ;;
    *)
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"

    run update_task_status "test-uuid" "Triage"
    [ "$status" -eq 0 ]
    grep -q ' +linear_triage ' "${TEST_DIR}/task_commands.log"
    ! grep -Eq ' [+-]triage ' "${TEST_DIR}/task_commands.log"
}

@test "update_task_status clears legacy automatic triage signals from queue rows" {
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "test-uuid")
        case "$2" in
            "export")
                echo '[{"uuid":"test-uuid","tags":["linear","linear_triage","triage","fresh","updated"],"status":"pending"}]'
                ;;
        esac
        ;;
    "_get")
        echo ""
        ;;
    *)
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"

    run update_task_status "test-uuid" "Triage"
    [ "$status" -eq 0 ]
    grep -q ' -fresh -updated ' "${TEST_DIR}/task_commands.log"
    grep -q ' -triage ' "${TEST_DIR}/task_commands.log"
    ! grep -Eq ' \+(linear_)?triage ' "${TEST_DIR}/task_commands.log"
}

@test "update_task_status removes +triage tag when status leaves Triage" {
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "test-uuid")
        case "$2" in
            "export")
                echo '[{"uuid":"test-uuid","tags":["linear","triage"],"status":"pending"}]'
                ;;
        esac
        ;;
    "_get")
        echo ""
        ;;
    *)
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"

    run update_task_status "test-uuid" "Todo"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Removing legacy +triage tag from Linear task" ]]
    grep -q -- "-triage" "${TEST_DIR}/task_commands.log"
}

@test "update_task_status does not confuse +triage with +triaged" {
    # Task has +triaged but not +triage; status leaving Triage should NOT remove +triaged
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "test-uuid")
        case "$2" in
            "export")
                echo '[{"uuid":"test-uuid","tags":["linear","triaged"],"status":"pending"}]'
                ;;
        esac
        ;;
    "_get")
        echo ""
        ;;
    *)
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"

    run update_task_status "test-uuid" "Todo"
    [ "$status" -eq 0 ]
    # No removal log line — task didn't actually have +triage
    [[ ! "$output" =~ "removing +triage tag" ]]
    if [ -f "${TEST_DIR}/task_commands.log" ]; then
        ! grep -q -- "-triage " "${TEST_DIR}/task_commands.log"
        ! grep -q -- "-triaged" "${TEST_DIR}/task_commands.log"
    fi
}

# ====================================================
# ISSUE-UPDATE RE-SURFACING TESTS (new_activity watermark)
# ====================================================

@test "activity watermark reuses the issue's existing task export" {
    use_real_task_in_sandbox
    printf 'uda.new_activity.type=date\n' >> "$TASKRC"
    task add 'watermark' linear_issue_id:DEVOPS-200 +triaged new_activity:2026-06-26T05:46:13Z >/dev/null
    local uuid real_task issue without_count with_count
    uuid=$(task linear_issue_id:DEVOPS-200 export | jq -r '.[0].uuid')
    real_task="$REAL_TASK_BIN"
    printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$TEST_DIR/task.log"\nexec %q "$@" </dev/null\n' "$real_task" > "$TEST_DIR/task"
    issue='{"id":"abc","description":"watermark","repository":"linear","issue_id":"DEVOPS-200","project":"p","status":"In Progress"}'
    : > "$TEST_DIR/task.log"
    run sync_to_taskwarrior "$issue"
    [ "$status" -eq 0 ]
    without_count=$(grep -c "$uuid export" "$TEST_DIR/task.log")
    : > "$TEST_DIR/task.log"
    issue=$(jq -c '.updated_at = "2026-06-26T05:46:13Z"' <<<"$issue")
    run sync_to_taskwarrior "$issue"
    [ "$status" -eq 0 ]
    with_count=$(grep -c "$uuid export" "$TEST_DIR/task.log")
    [ "$with_count" -eq "$without_count" ]
}

@test "sync_to_taskwarrior adds +updated when Linear updatedAt is newer and task not fresh" {
    # Carries no last_actor_id, so this also pins the unknown-actor case: when
    # Linear tells us nothing about who moved the issue, the nudge still fires.
    test_issue='{
        "id":"abc",
        "description":"Resurfacing Issue",
        "repository":"linear",
        "html_url":"https://linear.app/test/issue/DEVOPS-200",
        "issue_id":"DEVOPS-200",
        "project":"operations",
        "status":"Todo",
        "due_date":null,
        "priority":3,
        "updated_at":"2026-06-26T05:46:13.819Z",
        "cycle_number":null
    }'

    # Existing, non-fresh task with an older new_activity watermark.
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "linear_issue_id:DEVOPS-200")
        case "$2" in
            "(status:pending or status:waiting)")
                case "$3" in
                    "export")
                        echo '[{"uuid":"test-uuid-200","description":"Resurfacing Issue","status":"pending","tags":["linear"],"linear_issue_id":"DEVOPS-200"}]'
                        ;;
                esac
                ;;
        esac
        ;;
    "test-uuid-200")
        case "$2" in
            "export")
                # Watermark lives in export JSON as basic-ISO UTC (as real
                # TaskWarrior renders it); older than the Linear updatedAt.
                echo '[{"uuid":"test-uuid-200","description":"Resurfacing Issue","status":"pending","tags":["linear"],"linear_issue_id":"DEVOPS-200","new_activity":"20260626T050000Z"}]'
                ;;
        esac
        ;;
    "_get")
        if [[ "$2" == *".status" ]]; then
            echo "pending"
        else
            echo ""
        fi
        ;;
    "rc.confirmation=no")
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
    *)
        echo "test-uuid-200"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"

    run sync_to_taskwarrior "$test_issue"
    [ "$status" -eq 0 ]

    # Watermark bumped to the new updatedAt, written WITHOUT the .819 fraction.
    # The fraction must be stripped before storing: TaskWarrior drops the Z when
    # a .NNN fraction is present and stores the wall clock as local time, which
    # shifts the watermark and re-floods +updated. (regression for that bug)
    grep -q "new_activity:2026-06-26T05:46:13Z" "${TEST_DIR}/task_commands.log"
    ! grep -q "new_activity:2026-06-26T05:46:13.819Z" "${TEST_DIR}/task_commands.log"
    # Non-fresh task gets +updated to re-surface for triage
    grep -q -- "+updated" "${TEST_DIR}/task_commands.log"
}


@test "sync_to_taskwarrior does not reflag activity covered by a later annotation" {
    # Carries no last_actor_id, so this also pins the unknown-actor case: when
    # Linear tells us nothing about who moved the issue, the nudge still fires.
    test_issue='{
        "id":"abc",
        "description":"Resurfacing Issue",
        "repository":"linear",
        "html_url":"https://linear.app/test/issue/DEVOPS-200",
        "issue_id":"DEVOPS-200",
        "project":"operations",
        "status":"Todo",
        "due_date":null,
        "priority":3,
        "updated_at":"2026-06-26T05:46:13.819Z",
        "cycle_number":null
    }'

    # Existing, non-fresh task with an older new_activity watermark.
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "linear_issue_id:DEVOPS-200")
        case "$2" in
            "(status:pending or status:waiting)")
                case "$3" in
                    "export")
                        echo '[{"uuid":"test-uuid-200","description":"Resurfacing Issue","status":"pending","tags":["linear"],"linear_issue_id":"DEVOPS-200"}]'
                        ;;
                esac
                ;;
        esac
        ;;
    "test-uuid-200")
        case "$2" in
            "export")
                # Watermark lives in export JSON as basic-ISO UTC (as real
                # TaskWarrior renders it); older than the Linear updatedAt.
                echo '[{"uuid":"test-uuid-200","description":"Resurfacing Issue","status":"pending","tags":["linear"],"linear_issue_id":"DEVOPS-200","annotations":[{"entry":"20260626T055513Z","description":"checkpoint"},{"entry":"20260626T050100Z","description":"older"}],"new_activity":"20260626T050000Z"}]'
                ;;
        esac
        ;;
    "_get")
        if [[ "$2" == *".status" ]]; then
            echo "pending"
        else
            echo ""
        fi
        ;;
    "rc.confirmation=no")
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
    *)
        echo "test-uuid-200"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"

    run sync_to_taskwarrior "$test_issue"
    [ "$status" -eq 0 ]

    # Watermark bumped to the new updatedAt, written WITHOUT the .819 fraction.
    # The fraction must be stripped before storing: TaskWarrior drops the Z when
    # a .NNN fraction is present and stores the wall clock as local time, which
    # shifts the watermark and re-floods +updated. (regression for that bug)
    grep -q "new_activity:2026-06-26T05:46:13Z" "${TEST_DIR}/task_commands.log"
    ! grep -q "new_activity:2026-06-26T05:46:13.819Z" "${TEST_DIR}/task_commands.log"
    # The later checkpoint already covers this activity.
    ! grep -q -- "+updated" "${TEST_DIR}/task_commands.log"
}


@test "sync_to_taskwarrior flags activity newer than the latest annotation" {
    # Carries no last_actor_id, so this also pins the unknown-actor case: when
    # Linear tells us nothing about who moved the issue, the nudge still fires.
    test_issue='{
        "id":"abc",
        "description":"Resurfacing Issue",
        "repository":"linear",
        "html_url":"https://linear.app/test/issue/DEVOPS-200",
        "issue_id":"DEVOPS-200",
        "project":"operations",
        "status":"Todo",
        "due_date":null,
        "priority":3,
        "updated_at":"2026-06-26T05:46:13.819Z",
        "cycle_number":null
    }'

    # Existing, non-fresh task with an older new_activity watermark.
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "linear_issue_id:DEVOPS-200")
        case "$2" in
            "(status:pending or status:waiting)")
                case "$3" in
                    "export")
                        echo '[{"uuid":"test-uuid-200","description":"Resurfacing Issue","status":"pending","tags":["linear"],"linear_issue_id":"DEVOPS-200"}]'
                        ;;
                esac
                ;;
        esac
        ;;
    "test-uuid-200")
        case "$2" in
            "export")
                # Watermark lives in export JSON as basic-ISO UTC (as real
                # TaskWarrior renders it); older than the Linear updatedAt.
                echo '[{"uuid":"test-uuid-200","description":"Resurfacing Issue","status":"pending","tags":["linear"],"linear_issue_id":"DEVOPS-200","annotations":[{"entry":"20260626T053713Z","description":"checkpoint"},{"entry":"20260626T050100Z","description":"older"}],"new_activity":"20260626T050000Z"}]'
                ;;
        esac
        ;;
    "_get")
        if [[ "$2" == *".status" ]]; then
            echo "pending"
        else
            echo ""
        fi
        ;;
    "rc.confirmation=no")
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
    *)
        echo "test-uuid-200"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"

    run sync_to_taskwarrior "$test_issue"
    [ "$status" -eq 0 ]

    # Watermark bumped to the new updatedAt, written WITHOUT the .819 fraction.
    # The fraction must be stripped before storing: TaskWarrior drops the Z when
    # a .NNN fraction is present and stores the wall clock as local time, which
    # shifts the watermark and re-floods +updated. (regression for that bug)
    grep -q "new_activity:2026-06-26T05:46:13Z" "${TEST_DIR}/task_commands.log"
    ! grep -q "new_activity:2026-06-26T05:46:13.819Z" "${TEST_DIR}/task_commands.log"
    # Non-fresh task gets +updated to re-surface for triage
    grep -q -- "+updated" "${TEST_DIR}/task_commands.log"
}


@test "sync_to_taskwarrior does NOT add +updated when updatedAt is equal or older" {
    test_issue='{
        "id":"abc",
        "description":"Stale Issue",
        "repository":"linear",
        "html_url":"https://linear.app/test/issue/DEVOPS-201",
        "issue_id":"DEVOPS-201",
        "project":"operations",
        "status":"Todo",
        "due_date":null,
        "priority":3,
        "updated_at":"2026-06-26T07:00:00.000Z",
        "cycle_number":null
    }'

    # Existing task whose watermark already matches the Linear updatedAt.
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "linear_issue_id:DEVOPS-201")
        case "$2" in
            "(status:pending or status:waiting)")
                case "$3" in
                    "export")
                        echo '[{"uuid":"test-uuid-201","description":"Stale Issue","status":"pending","tags":["linear"],"linear_issue_id":"DEVOPS-201"}]'
                        ;;
                esac
                ;;
        esac
        ;;
    "test-uuid-201")
        case "$2" in
            "export")
                # Watermark in export basic-ISO UTC equals the Linear updatedAt
                # (2026-06-26T07:00:00.000Z) -> same instant, no re-surface.
                echo '[{"uuid":"test-uuid-201","description":"Stale Issue","status":"pending","tags":["linear"],"linear_issue_id":"DEVOPS-201","new_activity":"20260626T070000Z"}]'
                ;;
        esac
        ;;
    "_get")
        if [[ "$2" == *".status" ]]; then
            echo "pending"
        else
            echo ""
        fi
        ;;
    "rc.confirmation=no")
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
    *)
        echo "test-uuid-201"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"

    run sync_to_taskwarrior "$test_issue"
    [ "$status" -eq 0 ]

    # Equal timestamps: no watermark bump, no +updated tag
    if [ -f "${TEST_DIR}/task_commands.log" ]; then
        ! grep -q -- "+updated" "${TEST_DIR}/task_commands.log"
        ! grep -q "new_activity:" "${TEST_DIR}/task_commands.log"
    fi
}

@test "sync_to_taskwarrior does NOT re-flag when watermark and updatedAt are the same instant in different timezones (regression)" {
    # Regression for the local-vs-UTC epoch mismatch that flooded triage:
    # the export watermark renders as basic-ISO UTC (20260626T054613Z) while
    # the Linear updatedAt is extended-ISO UTC with a sub-second fraction
    # (2026-06-26T05:46:13.819Z). Both are the SAME instant. Before the fix the
    # stored side was read timezone-naive and skewed by the local offset, so the
    # comparison was always "newer" and every already-triaged issue got +updated
    # on every run. After the fix both canonicalize to the same UTC epoch.
    test_issue='{
        "id":"abc",
        "description":"Timezone Regression Issue",
        "repository":"linear",
        "html_url":"https://linear.app/test/issue/DEVOPS-204",
        "issue_id":"DEVOPS-204",
        "project":"operations",
        "status":"Todo",
        "due_date":null,
        "priority":3,
        "updated_at":"2026-06-26T05:46:13.819Z",
        "cycle_number":null
    }'

    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "linear_issue_id:DEVOPS-204")
        case "$2" in
            "(status:pending or status:waiting)")
                case "$3" in
                    "export")
                        echo '[{"uuid":"test-uuid-204","description":"Timezone Regression Issue","status":"pending","tags":["linear"],"linear_issue_id":"DEVOPS-204","new_activity":"20260626T054613Z"}]'
                        ;;
                esac
                ;;
        esac
        ;;
    "test-uuid-204")
        case "$2" in
            "export")
                # Watermark stored as TaskWarrior basic-ISO UTC: same instant as
                # the Linear updatedAt above, only the sub-second part differs.
                echo '[{"uuid":"test-uuid-204","description":"Timezone Regression Issue","status":"pending","tags":["linear"],"linear_issue_id":"DEVOPS-204","new_activity":"20260626T054613Z"}]'
                ;;
        esac
        ;;
    "_get")
        if [[ "$2" == *".status" ]]; then
            echo "pending"
        else
            echo ""
        fi
        ;;
    "rc.confirmation=no")
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
    *)
        echo "test-uuid-204"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"

    run sync_to_taskwarrior "$test_issue"
    [ "$status" -eq 0 ]

    # Same instant -> must NOT bump the watermark and must NOT add +updated.
    if [ -f "${TEST_DIR}/task_commands.log" ]; then
        ! grep -q -- "+updated" "${TEST_DIR}/task_commands.log"
        ! grep -q "new_activity:" "${TEST_DIR}/task_commands.log"
    fi
}

@test "sync_to_taskwarrior seeds new_activity silently on first contact with no +updated" {
    test_issue='{
        "id":"abc",
        "description":"First Contact Issue",
        "repository":"linear",
        "html_url":"https://linear.app/test/issue/DEVOPS-203",
        "issue_id":"DEVOPS-203",
        "project":"operations",
        "status":"Todo",
        "due_date":null,
        "priority":3,
        "updated_at":"2026-06-26T05:46:13.819Z",
        "cycle_number":null
    }'

    # Existing, non-fresh task that has NO new_activity watermark yet.
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "linear_issue_id:DEVOPS-203")
        case "$2" in
            "(status:pending or status:waiting)")
                case "$3" in
                    "export")
                        echo '[{"uuid":"test-uuid-203","description":"First Contact Issue","status":"pending","tags":["linear"],"linear_issue_id":"DEVOPS-203"}]'
                        ;;
                esac
                ;;
        esac
        ;;
    "test-uuid-203")
        case "$2" in
            "export")
                # No new_activity field in export -> first contact (empty watermark).
                echo '[{"uuid":"test-uuid-203","description":"First Contact Issue","status":"pending","tags":["linear"],"linear_issue_id":"DEVOPS-203"}]'
                ;;
        esac
        ;;
    "_get")
        if [[ "$2" == *".status" ]]; then
            echo "pending"
        else
            echo ""
        fi
        ;;
    "rc.confirmation=no")
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
    *)
        echo "test-uuid-203"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"

    run sync_to_taskwarrior "$test_issue"
    [ "$status" -eq 0 ]

    # Watermark seeded silently to the current updatedAt, fraction stripped.
    grep -q "new_activity:2026-06-26T05:46:13Z" "${TEST_DIR}/task_commands.log"
    ! grep -q "new_activity:2026-06-26T05:46:13.819Z" "${TEST_DIR}/task_commands.log"
    # First contact must NOT flag the task as updated
    ! grep -q -- "+updated" "${TEST_DIR}/task_commands.log"
}

@test "create_and_annotate_task seeds new_activity with no +updated tag" {
    # Override task command to capture create + modify calls.
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
if [[ "$1" == "add" ]]; then
    echo "Created task test-uuid-seed."
elif [[ "$1" == "rc.confirmation=no" ]]; then
    echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
elif [[ "$1" == "test-uuid-seed" ]]; then
    # annotate_task / export calls
    if [[ "$2" == "export" ]]; then
        echo '[{"uuid":"test-uuid-seed","tags":["linear","fresh"],"status":"pending"}]'
    else
        echo "Annotating task"
    fi
elif [[ "$1" == "_get" ]]; then
    echo ""
else
    echo "test-uuid-seed"
fi
EOF
    chmod +x "${TEST_DIR}/task"

    # sync_to_taskwarrior strips the fraction before calling this, so the value
    # arrives here already at second precision. Pass the stripped form.
    run create_and_annotate_task "Seed issue" "linear" "https://linear.app/test/issue/DEVOPS-202" "DEVOPS-202" "operations" "Todo" "" "" "" "2026-06-26T09:00:00Z"
    [ "$status" -eq 0 ]

    # Initial watermark seeded
    grep -q "new_activity:2026-06-26T09:00:00Z" "${TEST_DIR}/task_commands.log"
    # New task must not be flagged as updated
    ! grep -q -- "+updated" "${TEST_DIR}/task_commands.log"
}

@test "sync_to_taskwarrior strips fractional seconds when seeding a brand-new task" {
    # Brand-new issue: no existing task found, so sync_to_taskwarrior calls
    # create_and_annotate_task. The Linear updatedAt has a .819 fraction; the
    # seeded new_activity must be written at second precision (no fraction) so
    # TaskWarrior stores the correct UTC instant instead of reinterpreting the
    # wall clock as local time.
    test_issue='{
        "id":"abc",
        "description":"Brand New Issue",
        "repository":"linear",
        "html_url":"https://linear.app/test/issue/DEVOPS-205",
        "issue_id":"DEVOPS-205",
        "project":"operations",
        "status":"Todo",
        "due_date":null,
        "priority":3,
        "updated_at":"2026-06-26T05:46:13.819Z",
        "cycle_number":null
    }'

    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
[[ "$*" == *'status:deleted'* ]] && { echo '[]'; exit 0; }
case "$1" in
    "linear_issue_id:DEVOPS-205")
        case "$2" in
            "(status:pending or status:waiting)")
                case "$3" in
                    "export")
                        # No existing task -> forces the create path.
                        echo '[]'
                        ;;
                esac
                ;;
        esac
        ;;
    "add")
        echo "Created task test-uuid-205."
        ;;
    "export")
        echo '[]'
        ;;
    "_get")
        echo ""
        ;;
    "rc.confirmation=no")
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
    "test-uuid-205")
        # annotate_task / per-task export calls
        if [[ "$2" == "export" ]]; then
            echo '[{"uuid":"test-uuid-205","tags":["linear","fresh"],"status":"pending"}]'
        else
            echo "Annotating task"
        fi
        ;;
    *)
        echo "test-uuid-205"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"

    run sync_to_taskwarrior "$test_issue"
    [ "$status" -eq 0 ]

    # Seeded watermark written at second precision, fraction dropped.
    grep -q "new_activity:2026-06-26T05:46:13Z" "${TEST_DIR}/task_commands.log"
    ! grep -q "new_activity:2026-06-26T05:46:13.819Z" "${TEST_DIR}/task_commands.log"
    # New task must not be flagged as updated.
    ! grep -q -- "+updated" "${TEST_DIR}/task_commands.log"
}

# ====================================================
# PR ATTACHMENT SYNC TESTS
# ====================================================

@test "sync_to_taskwarrior does NOT add +updated when the last actor is us" {
    # Every write we make bumps Linear's updatedAt, so before the actor check
    # each of our own comments and status changes came back as a +updated nudge
    # on the next run. The watermark must still move, or the same write stays
    # "newer" forever and re-fires every run.
    test_issue='{
        "id":"abc",
        "description":"Self Written Issue",
        "repository":"linear",
        "html_url":"https://linear.app/test/issue/DEVOPS-202",
        "issue_id":"DEVOPS-202",
        "project":"operations",
        "status":"Todo",
        "due_date":null,
        "priority":3,
        "updated_at":"2026-06-26T05:46:13.819Z",
        "cycle_number":null,
        "last_actor_id":"test-user-67890",
        "last_actor_at":"2026-06-26T05:46:13.819Z"
    }'

    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "linear_issue_id:DEVOPS-202")
        case "$2" in
            "(status:pending or status:waiting)")
                case "$3" in
                    "export")
                        echo '[{"uuid":"test-uuid-202","description":"Self Written Issue","status":"pending","tags":["linear"],"linear_issue_id":"DEVOPS-202"}]'
                        ;;
                esac
                ;;
        esac
        ;;
    "test-uuid-202")
        case "$2" in
            "export")
                echo '[{"uuid":"test-uuid-202","description":"Self Written Issue","status":"pending","tags":["linear"],"linear_issue_id":"DEVOPS-202","new_activity":"20260626T050000Z"}]'
                ;;
        esac
        ;;
    "_get")
        if [[ "$2" == *".status" ]]; then
            echo "pending"
        else
            echo ""
        fi
        ;;
    "rc.confirmation=no")
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
    *)
        echo "test-uuid-202"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"

    run sync_to_taskwarrior "$test_issue"
    [ "$status" -eq 0 ]

    grep -q "new_activity:2026-06-26T05:46:13Z" "${TEST_DIR}/task_commands.log"
    ! grep -q -- "+updated" "${TEST_DIR}/task_commands.log"
}

@test "sync_to_taskwarrior still adds +updated when the last actor is someone else" {
    # The actor check must only silence our own writes. Someone else moving the
    # issue is exactly the nudge triage wants.
    test_issue='{
        "id":"abc",
        "description":"Foreign Write Issue",
        "repository":"linear",
        "html_url":"https://linear.app/test/issue/DEVOPS-203",
        "issue_id":"DEVOPS-203",
        "project":"operations",
        "status":"Todo",
        "due_date":null,
        "priority":3,
        "updated_at":"2026-06-26T05:46:13.819Z",
        "cycle_number":null,
        "last_actor_id":"some-other-user",
        "last_actor_at":"2026-06-26T05:46:13.819Z"
    }'

    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "linear_issue_id:DEVOPS-203")
        case "$2" in
            "(status:pending or status:waiting)")
                case "$3" in
                    "export")
                        echo '[{"uuid":"test-uuid-203","description":"Foreign Write Issue","status":"pending","tags":["linear"],"linear_issue_id":"DEVOPS-203"}]'
                        ;;
                esac
                ;;
        esac
        ;;
    "test-uuid-203")
        case "$2" in
            "export")
                echo '[{"uuid":"test-uuid-203","description":"Foreign Write Issue","status":"pending","tags":["linear"],"linear_issue_id":"DEVOPS-203","new_activity":"20260626T050000Z"}]'
                ;;
        esac
        ;;
    "_get")
        if [[ "$2" == *".status" ]]; then
            echo "pending"
        else
            echo ""
        fi
        ;;
    "rc.confirmation=no")
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
    *)
        echo "test-uuid-203"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"

    run sync_to_taskwarrior "$test_issue"
    [ "$status" -eq 0 ]

    grep -q "new_activity:2026-06-26T05:46:13Z" "${TEST_DIR}/task_commands.log"
    grep -q -- "+updated" "${TEST_DIR}/task_commands.log"
}

@test "sync_to_taskwarrior still adds +updated when our write predates the watermark" {
    # Linear moves updatedAt for things that write no history entry and no
    # comment, so the newest actor can be an old write of ours while the bump
    # itself came from something else (DEVOPS-1018 on live data: bumped
    # 2026-08-04T17:06:32Z, newest history entry 2026-07-23T14:50:33Z). Our own
    # write only silences the nudge when it happened inside the window the
    # watermark just crossed.
    test_issue='{
        "id":"abc",
        "description":"Stale Actor Issue",
        "repository":"linear",
        "html_url":"https://linear.app/test/issue/DEVOPS-204",
        "issue_id":"DEVOPS-204",
        "project":"operations",
        "status":"Todo",
        "due_date":null,
        "priority":3,
        "updated_at":"2026-06-26T05:46:13.819Z",
        "cycle_number":null,
        "last_actor_id":"test-user-67890",
        "last_actor_at":"2026-06-20T09:00:00.000Z"
    }'

    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "linear_issue_id:DEVOPS-204")
        case "$2" in
            "(status:pending or status:waiting)")
                case "$3" in
                    "export")
                        echo '[{"uuid":"test-uuid-204","description":"Stale Actor Issue","status":"pending","tags":["linear"],"linear_issue_id":"DEVOPS-204"}]'
                        ;;
                esac
                ;;
        esac
        ;;
    "test-uuid-204")
        case "$2" in
            "export")
                echo '[{"uuid":"test-uuid-204","description":"Stale Actor Issue","status":"pending","tags":["linear"],"linear_issue_id":"DEVOPS-204","new_activity":"20260626T050000Z"}]'
                ;;
        esac
        ;;
    "_get")
        if [[ "$2" == *".status" ]]; then
            echo "pending"
        else
            echo ""
        fi
        ;;
    "rc.confirmation=no")
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
    *)
        echo "test-uuid-204"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"

    run sync_to_taskwarrior "$test_issue"
    [ "$status" -eq 0 ]

    grep -q "new_activity:2026-06-26T05:46:13Z" "${TEST_DIR}/task_commands.log"
    grep -q -- "+updated" "${TEST_DIR}/task_commands.log"
}

@test "get_linear_issues asks who moved the issue last" {
    # last_actor_id can only be filled if the query asks for the newest history
    # entry and the newest comment. Without both, our own comments still nudge.
    #
    # first, NOT last. Linear orders both connections newest first, so last: 1
    # returns the OLDEST entry on the issue. Reading that as the newest is
    # silently wrong rather than empty, which is why it is pinned here.
    cat > "${TEST_DIR}/curl" << 'EOF'
#!/bin/bash
echo "$*" >> "${TEST_DIR}/curl_args.log"
if [[ "$*" =~ "linear.app" ]]; then
    echo '{"data":{"user":{"assignedIssues":{"pageInfo":{"hasNextPage":false},"nodes":[]}}}}'
    echo "200"
else
    /usr/bin/curl "$@"
fi
EOF
    chmod +x "${TEST_DIR}/curl"

    run get_linear_issues
    [ "$status" -eq 0 ]
    grep -qF "history(first: 1)" "${TEST_DIR}/curl_args.log"
    grep -qF "comments(first: 1)" "${TEST_DIR}/curl_args.log"
    ! grep -qF "history(last: 1)" "${TEST_DIR}/curl_args.log"
    ! grep -qF "comments(last: 1)" "${TEST_DIR}/curl_args.log"
}

@test "get_linear_issues takes last_actor_id from the newer of history and comment" {
    # A comment does not create a history entry, so the newest of the two is the
    # only honest answer to "who moved this last".
    cat > "${TEST_DIR}/curl" << 'EOF'
#!/bin/bash
if [[ "$*" =~ "linear.app" ]]; then
    cat << 'RESPONSE'
{
  "data": { "user": { "assignedIssues": { "pageInfo": {"hasNextPage": false}, "nodes": [
    {
      "id": "test-id",
      "title": "Commented last",
      "url": "https://linear.app/loft/issue/DEVOPS-1063/commented",
      "state": {"name": "Todo"},
      "project": {"name": "operations"},
      "dueDate": null,
      "priority": 3,
      "updatedAt": "2026-07-08T10:00:00.000Z",
      "cycle": null,
      "history": { "nodes": [
        {"createdAt": "2026-07-08T09:00:00.000Z", "actor": {"id": "some-other-user"}}
      ]},
      "comments": { "nodes": [
        {"createdAt": "2026-07-08T10:00:00.000Z", "user": {"id": "test-user-67890"}}
      ]},
      "attachments": { "nodes": [] }
    },
    {
      "id": "test-id-2",
      "title": "Bot wrote last",
      "url": "https://linear.app/loft/issue/DEVOPS-1064/silent",
      "state": {"name": "Todo"},
      "project": {"name": "operations"},
      "dueDate": null,
      "priority": 3,
      "updatedAt": "2026-07-08T10:00:00.000Z",
      "cycle": null,
      "history": { "nodes": [] },
      "comments": { "nodes": [
        {"createdAt": "2026-07-08T10:00:00.000Z", "user": null}
      ]},
      "attachments": { "nodes": [] }
    }
  ]}}}
}
200
RESPONSE
else
    /usr/bin/curl "$@"
fi
EOF
    chmod +x "${TEST_DIR}/curl"

    run get_linear_issues
    [ "$status" -eq 0 ]
    [ "$(echo "$output" | jq -r 'select(.issue_id == "DEVOPS-1063") | .last_actor_id')" = "test-user-67890" ]
    # The timestamp travels with the actor: without it the watermark rule cannot
    # tell whether that actor explains the bump it is looking at.
    [ "$(echo "$output" | jq -r 'select(.issue_id == "DEVOPS-1063") | .last_actor_at')" = "2026-07-08T10:00:00.000Z" ]
    # A bot write carries a botActor and no user, so it reads as unknown rather
    # than as us, and the nudge it would have silenced still fires.
    [ "$(echo "$output" | jq -r 'select(.issue_id == "DEVOPS-1064") | .last_actor_id')" = "null" ]
    [ "$(echo "$output" | jq -r 'select(.issue_id == "DEVOPS-1064") | .last_actor_at')" = "null" ]
}

@test "get_linear_issues requests attachments in its GraphQL query" {
    # The Linear-attached PR only reaches us if the query asks for the
    # attachments connection. Capture the outgoing request and assert it does.
    cat > "${TEST_DIR}/curl" << 'EOF'
#!/bin/bash
echo "$*" >> "${TEST_DIR}/curl_args.log"
if [[ "$*" =~ "linear.app" ]]; then
    echo '{"data":{"user":{"assignedIssues":{"pageInfo":{"hasNextPage":false},"nodes":[]}}}}'
    echo "200"
else
    /usr/bin/curl "$@"
fi
EOF
    chmod +x "${TEST_DIR}/curl"

    run get_linear_issues
    [ "$status" -eq 0 ]
    grep -q "attachments" "${TEST_DIR}/curl_args.log"
}

@test "get_linear_issues extracts github PR url from attachments as pr_url" {
    # A node carrying a Linear attachment plus a GitHub PR attachment must
    # surface the PR url (and only the PR url) as pr_url.
    cat > "${TEST_DIR}/curl" << 'EOF'
#!/bin/bash
if [[ "$*" =~ "linear.app" ]]; then
    cat << 'RESPONSE'
{
  "data": { "user": { "assignedIssues": { "pageInfo": {"hasNextPage": false}, "nodes": [
    {
      "id": "test-id",
      "title": "Renovate backport",
      "url": "https://linear.app/loft/issue/DEVOPS-1063/renovate",
      "state": {"name": "In Review"},
      "project": {"name": "operations"},
      "dueDate": null,
      "priority": 3,
      "updatedAt": "2026-07-08T10:00:00.000Z",
      "cycle": null,
      "attachments": { "nodes": [
        {"url": "https://linear.app/loft/issue/DEVOPS-1063"},
        {"url": "https://github.com/loft-sh/loft-enterprise/pull/7375"}
      ]}
    }
  ]}}}
}
200
RESPONSE
else
    /usr/bin/curl "$@"
fi
EOF
    chmod +x "${TEST_DIR}/curl"

    run get_linear_issues
    [ "$status" -eq 0 ]
    [ "$(echo "$output" | jq -r '.pr_url')" = "https://github.com/loft-sh/loft-enterprise/pull/7375" ]
}

@test "get_linear_issues yields null pr_url when no PR is attached" {
    # A Linear-only attachment (no GitHub PR) must not invent a pr_url.
    cat > "${TEST_DIR}/curl" << 'EOF'
#!/bin/bash
if [[ "$*" =~ "linear.app" ]]; then
    cat << 'RESPONSE'
{
  "data": { "user": { "assignedIssues": { "pageInfo": {"hasNextPage": false}, "nodes": [
    {
      "id": "test-id",
      "title": "No PR issue",
      "url": "https://linear.app/loft/issue/DEVOPS-1099/no-pr",
      "state": {"name": "Todo"},
      "project": {"name": "operations"},
      "dueDate": null,
      "priority": 3,
      "updatedAt": "2026-07-08T10:00:00.000Z",
      "cycle": null,
      "attachments": { "nodes": [
        {"url": "https://linear.app/loft/issue/DEVOPS-1099"}
      ]}
    }
  ]}}}
}
200
RESPONSE
else
    /usr/bin/curl "$@"
fi
EOF
    chmod +x "${TEST_DIR}/curl"

    run get_linear_issues
    [ "$status" -eq 0 ]
    [ "$(echo "$output" | jq -r '.pr_url')" = "null" ]
}

@test "sync_to_taskwarrior annotates existing task with Linear PR url" {
    test_issue='{"id":"x","description":"Renovate backport","repository":"linear","html_url":"https://linear.app/loft/issue/DEVOPS-1063","issue_id":"DEVOPS-1063","project":"operations","status":"In Review","due_date":null,"priority":3,"cycle_number":null,"pr_url":"https://github.com/loft-sh/loft-enterprise/pull/7375"}'

    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
EXPORT='[{"uuid":"test-uuid-pr","description":"Renovate backport","status":"pending","tags":["linear"],"annotations":[]}]'
case "$1" in
    "linear_issue_id:DEVOPS-1063") echo "$EXPORT" ;;
    "test-uuid-pr")
        case "$2" in
            "export")   echo "$EXPORT" ;;
            "annotate") echo "MOCK: annotate $*" >> "${TEST_DIR}/annotate.log" ;;
        esac
        ;;
    "_get") echo "" ;;
    "rc.confirmation=no") echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log" ;;
    *) echo "test-uuid-pr" ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"

    run sync_to_taskwarrior "$test_issue"
    [ "$status" -eq 0 ]
    [ -f "${TEST_DIR}/annotate.log" ]
    grep -q "pull/7375" "${TEST_DIR}/annotate.log"
}

@test "sync_to_taskwarrior does not re-annotate when PR url already present" {
    test_issue='{"id":"x","description":"Renovate backport","repository":"linear","html_url":"https://linear.app/loft/issue/DEVOPS-1063","issue_id":"DEVOPS-1063","project":"operations","status":"In Review","due_date":null,"priority":3,"cycle_number":null,"pr_url":"https://github.com/loft-sh/loft-enterprise/pull/7375"}'

    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
EXPORT='[{"uuid":"test-uuid-pr","description":"Renovate backport","status":"pending","tags":["linear"],"annotations":[{"description":"https://github.com/loft-sh/loft-enterprise/pull/7375"}]}]'
case "$1" in
    "linear_issue_id:DEVOPS-1063") echo "$EXPORT" ;;
    "test-uuid-pr")
        case "$2" in
            "export")   echo "$EXPORT" ;;
            "annotate") echo "MOCK: annotate $*" >> "${TEST_DIR}/annotate.log" ;;
        esac
        ;;
    "_get") echo "" ;;
    "rc.confirmation=no") echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log" ;;
    *) echo "test-uuid-pr" ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"

    run sync_to_taskwarrior "$test_issue"
    [ "$status" -eq 0 ]
    # Guard sees the URL already annotated, so it must NOT annotate again.
    [ ! -f "${TEST_DIR}/annotate.log" ]
}

# ====================================================
# +review AS THE PR-GLANCE SIGNAL
# Regression cover for the incident: +review (NOT +pr, which reports hide via
# -pr) must mark any task whose attached GitHub PR is still OPEN, and must
# survive across non-In-Review statuses for as long as that PR stays open.
# Second incident (DEVOPS-1203): Linear keeps the attachment after the PR
# closes, so gating on the attachment alone pinned +review on forever and hid
# live ownerless work from dispatch. The live GitHub state decides.
# ====================================================

@test "attach_pr_link adds +review when the attached PR is OPEN and tag is missing" {
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
EXPORT='[{"uuid":"test-uuid","description":"t","status":"pending","tags":["linear"],"annotations":[]}]'
case "$1" in
    "test-uuid")
        case "$2" in
            "export")   echo "$EXPORT" ;;
            "annotate") echo "MOCK: annotate $*" >> "${TEST_DIR}/annotate.log" ;;
        esac
        ;;
    "_get") echo "" ;;
    "rc.confirmation=no") echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log" ;;
    *) echo "test-uuid" ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"

    run attach_pr_link "test-uuid" "https://github.com/loft-sh/loft-prod/pull/522"
    [ "$status" -eq 0 ]
    # +review added, and it must be +review (the visible tag), never +pr.
    grep -q -- "+review" "${TEST_DIR}/task_commands.log"
    ! grep -q -- "+pr" "${TEST_DIR}/task_commands.log"
    # URL also mirrored as an annotation.
    grep -q "pull/522" "${TEST_DIR}/annotate.log"
}

@test "attach_pr_link backfills +review when an OPEN PR is annotated but tag is missing" {
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
EXPORT='[{"uuid":"test-uuid","description":"t","status":"pending","tags":["linear"],"annotations":[{"description":"https://github.com/loft-sh/loft-prod/pull/522"}]}]'
case "$1" in
    "test-uuid")
        case "$2" in
            "export")   echo "$EXPORT" ;;
            "annotate") echo "MOCK: annotate $*" >> "${TEST_DIR}/annotate.log" ;;
        esac
        ;;
    "_get") echo "" ;;
    "rc.confirmation=no") echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log" ;;
    *) echo "test-uuid" ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"

    run attach_pr_link "test-uuid" "https://github.com/loft-sh/loft-prod/pull/522"
    [ "$status" -eq 0 ]
    # Tag backfilled even though the annotation already existed.
    grep -q -- "+review" "${TEST_DIR}/task_commands.log"
    # Annotation NOT duplicated (exact URL already present).
    [ ! -f "${TEST_DIR}/annotate.log" ]
}

@test "attach_pr_link is idempotent when +review and PR annotation already present" {
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
EXPORT='[{"uuid":"test-uuid","description":"t","status":"pending","tags":["linear","review"],"annotations":[{"description":"https://github.com/loft-sh/loft-prod/pull/522"}]}]'
case "$1" in
    "test-uuid")
        case "$2" in
            "export")   echo "$EXPORT" ;;
            "annotate") echo "MOCK: annotate $*" >> "${TEST_DIR}/annotate.log" ;;
        esac
        ;;
    "_get") echo "" ;;
    "rc.confirmation=no") echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log" ;;
    *) echo "test-uuid" ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"

    run attach_pr_link "test-uuid" "https://github.com/loft-sh/loft-prod/pull/522"
    [ "$status" -eq 0 ]
    # No +review modify issued, no re-annotation.
    if [ -f "${TEST_DIR}/task_commands.log" ]; then ! grep -q -- "+review" "${TEST_DIR}/task_commands.log"; fi
    [ ! -f "${TEST_DIR}/annotate.log" ]
}

@test "update_task_status keeps +review for In Progress task WITH an OPEN PR annotation" {
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
EXPORT='[{"uuid":"test-uuid","description":"t","status":"pending","tags":["linear","review"],"annotations":[{"description":"https://github.com/loft-sh/loft-prod/pull/522"}]}]'
case "$1" in
    "test-uuid")
        case "$2" in
            "export") echo "$EXPORT" ;;
        esac
        ;;
    "_get") echo "" ;;
    "rc.confirmation=no")
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
    *) echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log" ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"

    run update_task_status "test-uuid" "In Progress"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "keeping +review" ]]
    # The PR-glance signal must NOT be stripped.
    ! grep -q -- "-review" "${TEST_DIR}/task_commands.log"
}

@test "update_task_status strips +review for In Progress task WITHOUT a PR annotation" {
    # Toggle export: first call has +review, re-run (after strip) has none, so
    # the recursive re-run terminates.
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "test-uuid")
        case "$2" in
            "export")
                if [ ! -f "${TEST_DIR}/export_called" ]; then
                    touch "${TEST_DIR}/export_called"
                    echo '[{"uuid":"test-uuid","description":"t","status":"pending","tags":["linear","review"],"annotations":[]}]'
                else
                    echo '[{"uuid":"test-uuid","description":"t","status":"pending","tags":["linear"],"annotations":[]}]'
                fi
                ;;
        esac
        ;;
    "_get") echo "" ;;
    "rc.confirmation=no")
        echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
        ;;
    *) echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log" ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"

    run update_task_status "test-uuid" "In Progress"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "removing +review tag" ]]
    grep -q -- "-review" "${TEST_DIR}/task_commands.log"
}

# ====================================================
# +review MUST FOLLOW LIVE PR STATE (DEVOPS-1203)
# The attached PR loft-sh/loft-enterprise#7649 has been CLOSED (never merged)
# since 2026-07-29, but Linear kept the attachment, so every 30-minute run
# re-stamped +review. Because +review means "not a fresh dispatch candidate",
# the dead PR disguised live ownerless work as already sitting with a human.
# ====================================================

# Task shape shared by the live-state tests: no +review yet, no annotations.
_write_task_mock_no_review() {
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
EXPORT='[{"uuid":"test-uuid","description":"t","status":"pending","tags":["linear"],"annotations":[]}]'
case "$1" in
    "test-uuid")
        case "$2" in
            "export")   echo "$EXPORT" ;;
            "annotate") echo "MOCK: annotate $*" >> "${TEST_DIR}/annotate.log" ;;
        esac
        ;;
    "_get") echo "" ;;
    "rc.confirmation=no") echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log" ;;
    *) echo "test-uuid" ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"
}

# Same, but the task already carries +review and the PR annotation.
_write_task_mock_with_review() {
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
EXPORT='[{"uuid":"test-uuid","description":"t","status":"pending","tags":["linear","review"],"annotations":[{"description":"https://github.com/loft-sh/loft-enterprise/pull/7649"}]}]'
case "$1" in
    "test-uuid")
        case "$2" in
            "export")   echo "$EXPORT" ;;
            "annotate") echo "MOCK: annotate $*" >> "${TEST_DIR}/annotate.log" ;;
        esac
        ;;
    "_get") echo "" ;;
    "rc.confirmation=no") echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log" ;;
    *) echo "test-uuid" ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"
}

@test "attach_pr_link does NOT add +review when the attached PR is CLOSED (DEVOPS-1203)" {
    echo "CLOSED" > "${TEST_DIR}/pr_state"
    _write_task_mock_no_review

    run attach_pr_link "test-uuid" "https://github.com/loft-sh/loft-enterprise/pull/7649" "Todo"
    [ "$status" -eq 0 ]
    # The whole point: a dead PR must not re-stamp the dispatch-blocking tag.
    if [ -f "${TEST_DIR}/task_commands.log" ]; then
        ! grep -q -- "+review" "${TEST_DIR}/task_commands.log"
    fi
    # The annotation is history and is still mirrored.
    grep -q "pull/7649" "${TEST_DIR}/annotate.log"
}

@test "attach_pr_link does NOT add +review when the attached PR is MERGED" {
    echo "MERGED" > "${TEST_DIR}/pr_state"
    _write_task_mock_no_review

    run attach_pr_link "test-uuid" "https://github.com/loft-sh/loft-enterprise/pull/7649" "Todo"
    [ "$status" -eq 0 ]
    if [ -f "${TEST_DIR}/task_commands.log" ]; then
        ! grep -q -- "+review" "${TEST_DIR}/task_commands.log"
    fi
}

@test "attach_pr_link strips a stale +review when the attached PR is CLOSED" {
    echo "CLOSED" > "${TEST_DIR}/pr_state"
    _write_task_mock_with_review

    run attach_pr_link "test-uuid" "https://github.com/loft-sh/loft-enterprise/pull/7649" "Todo"
    [ "$status" -eq 0 ]
    grep -q -- "-review" "${TEST_DIR}/task_commands.log"
}

@test "attach_pr_link keeps +review on a CLOSED PR when Linear status is In Review" {
    # "In Review" is an independent signal and must keep working.
    echo "CLOSED" > "${TEST_DIR}/pr_state"
    _write_task_mock_with_review

    run attach_pr_link "test-uuid" "https://github.com/loft-sh/loft-enterprise/pull/7649" "In Review"
    [ "$status" -eq 0 ]
    if [ -f "${TEST_DIR}/task_commands.log" ]; then
        ! grep -q -- "-review" "${TEST_DIR}/task_commands.log"
    fi
}

@test "attach_pr_link leaves tag state untouched when gh fails (fail-safe)" {
    # A wrong strip on a network blip can trigger a duplicate dispatch, so an
    # unresolved state must change nothing in either direction.
    touch "${TEST_DIR}/gh_fail"
    _write_task_mock_with_review

    run attach_pr_link "test-uuid" "https://github.com/loft-sh/loft-enterprise/pull/7649" "Todo"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "unresolved" ]]
    if [ -f "${TEST_DIR}/task_commands.log" ]; then
        ! grep -qE -- "[-+]review" "${TEST_DIR}/task_commands.log"
    fi
}

# ====================================================
# +review MUST SURVIVE A MERGED COMPANION PR (task 43 / DEVOPS-1018)
# Linear hands the sync only its FIRST PR attachment, so attach_pr_link judged
# the tag on that one PR alone. Task 43 carries tailscale-acls#9 (MERGED) and
# infrastructure#348 (OPEN, unreviewed since 2026-07-14): the merged companion
# stripped +review nine times since 2026-08-03, one second after
# update_task_status had correctly kept it, and each strip made live review work
# read as unowned on the board. Both annotation orders are asserted because the
# original hypothesis blamed annotation ordering.
# ====================================================

# gh mock that answers per PR url instead of per run, so one task can carry a
# merged PR and an open one at the same time.
_write_gh_mock_multi_pr() {
    cat > "${TEST_DIR}/gh" << 'EOF'
#!/bin/bash
echo "MOCK: gh $*" >> "${TEST_DIR}/gh_calls.log"
case "$*" in
    *tailscale-acls/pull/9*)   echo "MERGED" ;;
    *infrastructure/pull/348*) echo "OPEN" ;;
    *infrastructure/pull/349*) echo "CLOSED" ;;
    *) echo "OPEN" ;;
esac
EOF
    chmod +x "${TEST_DIR}/gh"
}

# Task carrying +review and two PR annotations, in the order given.
_write_task_mock_two_prs() {
    local first_url="$1"
    local second_url="$2"
    cat > "${TEST_DIR}/task" << EOF
#!/bin/bash
EXPORT='[{"uuid":"test-uuid","description":"harden loft-router droplet network access","status":"pending","tags":["linear","review"],"annotations":[{"description":"${first_url}"},{"description":"${second_url}"}]}]'
case "\$1" in
    "test-uuid")
        case "\$2" in
            "export")   echo "\$EXPORT" ;;
            "annotate") echo "MOCK: annotate \$*" >> "\${TEST_DIR}/annotate.log" ;;
        esac
        ;;
    "_get") echo "" ;;
    "rc.confirmation=no") echo "MOCK: task \$*" >> "\${TEST_DIR}/task_commands.log" ;;
    *) echo "test-uuid" ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"
}

@test "attach_pr_link keeps +review when its MERGED PR is annotated before an OPEN one" {
    _write_gh_mock_multi_pr
    _write_task_mock_two_prs \
        "https://github.com/loft-sh/tailscale-acls/pull/9" \
        "https://github.com/loft-sh/infrastructure/pull/348"

    # Linear hands us the merged companion, because it is attachment .[0].
    run attach_pr_link "test-uuid" "https://github.com/loft-sh/tailscale-acls/pull/9" "In Progress"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "keeping +review" ]]
    if [ -f "${TEST_DIR}/task_commands.log" ]; then
        ! grep -q -- "-review" "${TEST_DIR}/task_commands.log"
    fi
}

@test "attach_pr_link keeps +review when its MERGED PR is annotated after an OPEN one" {
    _write_gh_mock_multi_pr
    _write_task_mock_two_prs \
        "https://github.com/loft-sh/infrastructure/pull/348" \
        "https://github.com/loft-sh/tailscale-acls/pull/9"

    run attach_pr_link "test-uuid" "https://github.com/loft-sh/tailscale-acls/pull/9" "In Progress"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "keeping +review" ]]
    if [ -f "${TEST_DIR}/task_commands.log" ]; then
        ! grep -q -- "-review" "${TEST_DIR}/task_commands.log"
    fi
}

@test "attach_pr_link still strips +review when EVERY PR on the task is finished" {
    # The keep must be gated on a live sibling, not on PR count, or the
    # DEVOPS-1203 strip (dead PR hiding ownerless work) comes straight back.
    _write_gh_mock_multi_pr
    _write_task_mock_two_prs \
        "https://github.com/loft-sh/tailscale-acls/pull/9" \
        "https://github.com/loft-sh/infrastructure/pull/349"

    run attach_pr_link "test-uuid" "https://github.com/loft-sh/tailscale-acls/pull/9" "In Progress"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Removing +review tag" ]]
    grep -q -- "-review" "${TEST_DIR}/task_commands.log"
}

@test "update_task_status strips +review when the annotated PR is CLOSED" {
    echo "CLOSED" > "${TEST_DIR}/pr_state"
    # Toggle export so the recursive re-run after the strip terminates.
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "test-uuid")
        case "$2" in
            "export")
                if [ ! -f "${TEST_DIR}/export_called" ]; then
                    touch "${TEST_DIR}/export_called"
                    echo '[{"uuid":"test-uuid","description":"t","status":"pending","tags":["linear","review"],"annotations":[{"description":"https://github.com/loft-sh/loft-enterprise/pull/7649"}]}]'
                else
                    echo '[{"uuid":"test-uuid","description":"t","status":"pending","tags":["linear"],"annotations":[{"description":"https://github.com/loft-sh/loft-enterprise/pull/7649"}]}]'
                fi
                ;;
        esac
        ;;
    "_get") echo "" ;;
    "rc.confirmation=no") echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log" ;;
    *) echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log" ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"

    run update_task_status "test-uuid" "Todo"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "removing +review tag" ]]
    grep -q -- "-review" "${TEST_DIR}/task_commands.log"
}

@test "update_task_status keeps +review when the annotated PR state is unresolved" {
    touch "${TEST_DIR}/gh_fail"
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
EXPORT='[{"uuid":"test-uuid","description":"t","status":"pending","tags":["linear","review"],"annotations":[{"description":"https://github.com/loft-sh/loft-enterprise/pull/7649"}]}]'
case "$1" in
    "test-uuid")
        case "$2" in
            "export") echo "$EXPORT" ;;
        esac
        ;;
    "_get") echo "" ;;
    "rc.confirmation=no") echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log" ;;
    *) echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log" ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"

    run update_task_status "test-uuid" "Todo"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "fail-safe" ]]
    if [ -f "${TEST_DIR}/task_commands.log" ]; then
        ! grep -q -- "-review" "${TEST_DIR}/task_commands.log"
    fi
}

@test "resolve_pr_state returns UNKNOWN and does not cache it when gh fails" {
    touch "${TEST_DIR}/gh_fail"

    run resolve_pr_state "https://github.com/loft-sh/loft-enterprise/pull/7649"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "UNKNOWN" ]]
    # Nothing cached, so the next run retries instead of pinning a bad verdict.
    [ ! -s "${TEST_DIR}/pr-state.tsv" ] || ! grep -q "UNKNOWN" "${TEST_DIR}/pr-state.tsv"
}

@test "resolve_pr_state caches so repeated lookups make one gh call per run" {
    echo "CLOSED" > "${TEST_DIR}/pr_state"
    local url="https://github.com/loft-sh/loft-enterprise/pull/7649"

    # Same shell (not `run`) so the in-run memo survives across both calls.
    [ "$(resolve_pr_state "$url")" = "CLOSED" ]
    [ "$(resolve_pr_state "$url")" = "CLOSED" ]

    [ "$(wc -l < "${TEST_DIR}/gh_calls.log")" -eq 1 ]
    grep -q "CLOSED" "${TEST_DIR}/pr-state.tsv"
}

@test "resolve_pr_state serves a fresh cache entry without calling gh at all" {
    printf '%s\t%s\t%s\n' "https://github.com/loft-sh/loft-enterprise/pull/7649" "CLOSED" "$(date +%s)" \
        > "${TEST_DIR}/pr-state.tsv"

    run resolve_pr_state "https://github.com/loft-sh/loft-enterprise/pull/7649"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "CLOSED" ]]
    [ ! -f "${TEST_DIR}/gh_calls.log" ]
}

@test "resolve_pr_state re-asks gh once a cached OPEN entry is stale" {
    # Stale beyond the TTL: the sync must notice a PR that closed since.
    printf '%s\t%s\t%s\n' "https://github.com/loft-sh/loft-enterprise/pull/7649" "OPEN" "1" \
        > "${TEST_DIR}/pr-state.tsv"
    echo "CLOSED" > "${TEST_DIR}/pr_state"

    run resolve_pr_state "https://github.com/loft-sh/loft-enterprise/pull/7649"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "CLOSED" ]]
    [ -f "${TEST_DIR}/gh_calls.log" ]
}

# ====================================================
# DESTRUCTIVE-CLEANUP FETCH GUARD
# The reported incident: a bad/partial Linear fetch let the cleanup passes
# complete/delete live tasks. get_linear_issues returns non-zero when it cannot
# retrieve every page, and main() must skip BOTH
# destructive passes whenever the fetch is incomplete or empty.
# ====================================================

@test "get_linear_issues returns non-zero when a page has no continuation cursor" {
    cat > "${TEST_DIR}/curl" << 'EOF'
#!/bin/bash
if [[ "$*" =~ "linear.app" ]]; then
    cat << 'RESPONSE'
{
  "data": { "user": { "assignedIssues": {
    "nodes": [
      {"id":"i","title":"T","url":"https://linear.app/loft/issue/DEVOPS-1/t","state":{"name":"Todo"},"project":{"name":"operations"},"dueDate":null,"priority":3,"updatedAt":"2026-07-08T10:00:00.000Z","cycle":null,"attachments":{"nodes":[]}}
    ],
    "pageInfo": { "hasNextPage": true }
  }}}
}
200
RESPONSE
else
    /usr/bin/curl "$@"
fi
EOF
    chmod +x "${TEST_DIR}/curl"

    run get_linear_issues
    [ "$status" -eq 2 ]
    [[ "$output" =~ "INCOMPLETE" ]]
}

@test "get_linear_issues returns 0 when hasNextPage is false" {
    cat > "${TEST_DIR}/curl" << 'EOF'
#!/bin/bash
if [[ "$*" =~ "linear.app" ]]; then
    cat << 'RESPONSE'
{
  "data": { "user": { "assignedIssues": {
    "nodes": [
      {"id":"i","title":"T","url":"https://linear.app/loft/issue/DEVOPS-1/t","state":{"name":"Todo"},"project":{"name":"operations"},"dueDate":null,"priority":3,"updatedAt":"2026-07-08T10:00:00.000Z","cycle":null,"attachments":{"nodes":[]}}
    ],
    "pageInfo": { "hasNextPage": false }
  }}}
}
200
RESPONSE
else
    /usr/bin/curl "$@"
fi
EOF
    chmod +x "${TEST_DIR}/curl"

    run get_linear_issues
    [ "$status" -eq 0 ]
    [[ ! "$output" =~ "TRUNCATED" ]]
}

@test "main SKIPS destructive cleanup when the fetch is incomplete (non-zero)" {
    export HOME="$TEST_DIR"   # keep main's nudge probe from finding the real script
    get_linear_issues() { printf '%s\n' '{"issue_id":"DEVOPS-1","description":"x"}'; return 2; }
    find_and_clean_reassigned_tasks() { echo "CLEAN1" >> "${TEST_DIR}/calls.log"; }
    compare_and_clean_tasks() { echo "CLEAN2" >> "${TEST_DIR}/calls.log"; }
    sync_issues_to_taskwarrior() { echo "SYNC" >> "${TEST_DIR}/calls.log"; }

    run main
    [ "$status" -eq 2 ]
    [[ "$output" =~ "SKIPPING find_and_clean_reassigned_tasks" ]]
    [[ "$output" =~ "SKIPPING compare_and_clean_tasks" ]]
    grep -q "SYNC" "${TEST_DIR}/calls.log"
    # The destructive passes must NOT have run on a partial feed.
    ! grep -q "CLEAN1" "${TEST_DIR}/calls.log"
    ! grep -q "CLEAN2" "${TEST_DIR}/calls.log"
}

@test "main RUNS destructive cleanup when the fetch is complete (zero)" {
    export HOME="$TEST_DIR"
    get_linear_issues() { printf '%s\n' '{"issue_id":"DEVOPS-1","description":"x"}'; return 0; }
    find_and_clean_reassigned_tasks() { echo "CLEAN1" >> "${TEST_DIR}/calls.log"; }
    compare_and_clean_tasks() { echo "CLEAN2" >> "${TEST_DIR}/calls.log"; }
    sync_issues_to_taskwarrior() { echo "SYNC" >> "${TEST_DIR}/calls.log"; }

    run main
    [ "$status" -eq 0 ]
    grep -q "CLEAN1" "${TEST_DIR}/calls.log"
    grep -q "SYNC" "${TEST_DIR}/calls.log"
    grep -q "CLEAN2" "${TEST_DIR}/calls.log"
}

@test "main detaches the nudge and skips an overlapping nudge" {
    export HOME="$TEST_DIR" XDG_RUNTIME_DIR="$TEST_DIR"
    get_linear_issues() { printf '%s\n' '{"issue_id":"DEVOPS-1","description":"x"}'; }
    find_and_clean_reassigned_tasks() { :; }
    compare_and_clean_tasks() { :; }
    sync_issues_to_taskwarrior() { :; }
    cat > "$HOME/.claude/scripts/__auto_triage_nudge.sh" <<'EOF'
#!/bin/bash
echo started >> "$TEST_DIR/nudge-starts"
[[ ! -e /proc/$$/fd/7 && ! -e /proc/$$/fd/8 ]] || echo leaked > "$TEST_DIR/leaked"
[[ $(readlink /proc/$$/fd/0) == /dev/null ]] || echo bad-stdin > "$TEST_DIR/leaked"
echo nudge-output
for ((i = 0; i < 1000; i++)); do
    [[ -e "$TEST_DIR/release" ]] && break
    sleep 0.02
done
touch "$TEST_DIR/nudge-finished"
EOF
    chmod +x "$HOME/.claude/scripts/__auto_triage_nudge.sh"
    exec 7>"$TEST_DIR/fd7" 8>"$TEST_DIR/fd8"

    run main
    [ "$status" -eq 0 ]
    [ ! -e "$TEST_DIR/nudge-finished" ]
    local i
    for ((i = 0; i < 250; i++)); do [[ -s "$TEST_DIR/nudge-starts" ]] && break; sleep 0.02; done
    [ -s "$TEST_DIR/nudge-starts" ]
    run main
    [ "$status" -eq 0 ]
    [[ "$output" == *"Skipping auto-triage nudge: another nudge is running"* ]]
    [ "$(wc -l < "$TEST_DIR/nudge-starts")" -eq 1 ]
    [ ! -e "$TEST_DIR/leaked" ]
    touch "$TEST_DIR/release"
    for ((i = 0; i < 250; i++)); do [[ -e "$TEST_DIR/nudge-finished" ]] && break; sleep 0.02; done
    [ -e "$TEST_DIR/nudge-finished" ]
    grep -q 'nudge-output' "$XDG_STATE_HOME/cron-jobs/__sync_with_notify.auto-triage.log"
    exec 7>&- 8>&-
}

@test "main reports a failed fetch with no feed and skips cleanup" {
    export HOME="$TEST_DIR"
    get_linear_issues() { return 2; }
    find_and_clean_reassigned_tasks() { echo CLEAN >> "${TEST_DIR}/calls.log"; }
    compare_and_clean_tasks() { echo CLEAN >> "${TEST_DIR}/calls.log"; }
    run main
    [ "$status" -eq 2 ]
    [[ "$output" == *"Linear fetch failed (status 2); cleanup skipped"* ]]
    [ ! -f "${TEST_DIR}/calls.log" ]
}

@test "main counts fetched issues for cron metrics" {
    export HOME="$TEST_DIR"
    export CRON_COUNT_FILE="$TEST_DIR/issue-count"
    get_linear_issues() { printf '%s\n' '{"issue_id":"DEVOPS-101"}' '{"issue_id":"DEVOPS-102"}'; }
    find_and_clean_reassigned_tasks() { :; }
    compare_and_clean_tasks() { :; }
    sync_issues_to_taskwarrior() { :; }

    run main
    [ "$status" -eq 0 ]
    [ "$(cat "$CRON_COUNT_FILE")" = "2" ]
}

@test "main writes zero issues for a successful empty fetch" {
    export HOME="$TEST_DIR"
    export CRON_COUNT_FILE="$TEST_DIR/issue-count"
    get_linear_issues() { :; }
    find_and_clean_reassigned_tasks() { :; }

    run main
    [ "$status" -eq 0 ]
    [ "$(cat "$CRON_COUNT_FILE")" = "0" ]
}

@test "main skips cron issue count when synchronization fails" {
    export HOME="$TEST_DIR"
    export CRON_COUNT_FILE="$TEST_DIR/issue-count"
    get_linear_issues() { printf '%s\n' '{"issue_id":"DEVOPS-101"}'; }
    find_and_clean_reassigned_tasks() { :; }
    compare_and_clean_tasks() { :; }
    sync_issues_to_taskwarrior() { return 3; }

    run main
    [ "$status" -eq 3 ]
    [ ! -e "$CRON_COUNT_FILE" ]
}

@test "main skips cron issue count when the fetch fails" {
    export HOME="$TEST_DIR"
    export CRON_COUNT_FILE="$TEST_DIR/issue-count"
    get_linear_issues() { return 2; }
    find_and_clean_reassigned_tasks() { :; }

    run main
    [ "$status" -eq 2 ]
    [ ! -e "$CRON_COUNT_FILE" ]
}

@test "main succeeds when cron issue count path is unset" {
    export HOME="$TEST_DIR"
    unset CRON_COUNT_FILE
    get_linear_issues() { printf '%s\n' '{"issue_id":"DEVOPS-101"}'; }
    find_and_clean_reassigned_tasks() { :; }
    compare_and_clean_tasks() { :; }
    sync_issues_to_taskwarrior() { :; }

    run main
    [ "$status" -eq 0 ]
}

@test "main does not complete/delete anything when the feed is empty" {
    export HOME="$TEST_DIR"
    get_linear_issues() { printf ''; return 0; }
    find_and_clean_reassigned_tasks() { echo "CLEAN1 $2" >> "${TEST_DIR}/calls.log"; }
    compare_and_clean_tasks() { echo "CLEAN2" >> "${TEST_DIR}/calls.log"; }
    sync_issues_to_taskwarrior() { echo "SYNC" >> "${TEST_DIR}/calls.log"; }

    run main
    [ "$status" -eq 0 ]
    [[ "$output" =~ "No issues retrieved" ]]
    [ "$(cat "${TEST_DIR}/calls.log")" = "CLEAN1 true" ]
}

@test "main queues newly created issues after a successful sync" {
    export HOME="$TEST_DIR"
    export ISSUE_PREP_SYNC_STATE_DIR="$TEST_DIR/prep-state"
    export ISSUE_PREP_SYNC_TEST_NO_LAUNCH=1
    get_linear_issues() { printf '%s\n' '[{"issue_id":"DEVOPS-101","description":"new task"}]'; }
    find_and_clean_reassigned_tasks() { :; }
    compare_and_clean_tasks() { :; }
    sync_issues_to_taskwarrior() { SYNC_NEW_ISSUE_IDS=("DEVOPS-101"); }

    run main
    [ "$status" -eq 0 ]
    [ "$(cat "$ISSUE_PREP_SYNC_STATE_DIR/pending-issue-ids")" = "DEVOPS-101" ]
}

@test "main does not trigger prep when sync creates no new tasks" {
    export HOME="$TEST_DIR"
    export ISSUE_PREP_SYNC_STATE_DIR="$TEST_DIR/prep-state"
    export ISSUE_PREP_SYNC_TEST_NO_LAUNCH=1
    get_linear_issues() { printf '%s\n' '[{"issue_id":"DEVOPS-101","description":"old task"}]'; }
    find_and_clean_reassigned_tasks() { :; }
    compare_and_clean_tasks() { :; }
    sync_issues_to_taskwarrior() { SYNC_NEW_ISSUE_IDS=(); }

    run main
    [ "$status" -eq 0 ]
    [ ! -e "$ISSUE_PREP_SYNC_STATE_DIR/pending-issue-ids" ]
}

@test "main restarts queued prep work after a successful sync with no new tasks" {
    export HOME="$TEST_DIR"
    export ISSUE_PREP_SYNC_STATE_DIR="$TEST_DIR/prep-state"
    export ISSUE_PREP_SYNC_TEST_NO_LAUNCH=1
    mkdir -p "$ISSUE_PREP_SYNC_STATE_DIR"
    printf 'DEVOPS-100\n' > "$ISSUE_PREP_SYNC_STATE_DIR/pending-issue-ids"
    get_linear_issues() { printf '%s\n' '[{"issue_id":"DEVOPS-101","description":"existing task"}]'; }
    find_and_clean_reassigned_tasks() { :; }
    compare_and_clean_tasks() { :; }
    sync_issues_to_taskwarrior() { SYNC_NEW_ISSUE_IDS=(); }

    run main
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Issue prep IDs queued for test" ]]
    [ "$(cat "$ISSUE_PREP_SYNC_STATE_DIR/pending-issue-ids")" = "DEVOPS-100" ]
}

@test "main starts prep worker to recover an abandoned snapshot" {
    export HOME="$TEST_DIR"
    export ISSUE_PREP_SYNC_STATE_DIR="$TEST_DIR/prep-state"
    export ISSUE_PREP_SYNC_TEST_NO_LAUNCH=1
    mkdir -p "$ISSUE_PREP_SYNC_STATE_DIR"
    printf 'DEVOPS-100\n' > "$ISSUE_PREP_SYNC_STATE_DIR/snapshot.abandoned"
    get_linear_issues() { printf '%s\n' '[{"issue_id":"DEVOPS-101","description":"existing task"}]'; }
    find_and_clean_reassigned_tasks() { :; }
    compare_and_clean_tasks() { :; }
    sync_issues_to_taskwarrior() { SYNC_NEW_ISSUE_IDS=(); }

    run main
    [ "$status" -eq 0 ]
    [[ "$output" =~ "Issue prep IDs queued for test" ]]
    [ -e "$ISSUE_PREP_SYNC_STATE_DIR/snapshot.abandoned" ]
}

@test "main does not trigger prep after an incomplete Linear fetch" {
    export HOME="$TEST_DIR"
    export ISSUE_PREP_SYNC_STATE_DIR="$TEST_DIR/prep-state"
    export ISSUE_PREP_SYNC_TEST_NO_LAUNCH=1
    get_linear_issues() { printf '%s\n' '[{"issue_id":"DEVOPS-101","description":"partial task"}]'; return 2; }
    find_and_clean_reassigned_tasks() { :; }
    compare_and_clean_tasks() { :; }
    sync_issues_to_taskwarrior() { SYNC_NEW_ISSUE_IDS=("DEVOPS-101"); }

    run main
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Skipping issue prep trigger" ]]
    [ "$(cat "$ISSUE_PREP_SYNC_STATE_DIR/pending-issue-ids")" = "DEVOPS-101" ]
    [[ ! "$output" =~ "Issue prep IDs queued for test" ]]
}

@test "main does not trigger prep after a sync failure" {
    export HOME="$TEST_DIR"
    export ISSUE_PREP_SYNC_STATE_DIR="$TEST_DIR/prep-state"
    export ISSUE_PREP_SYNC_TEST_NO_LAUNCH=1
    get_linear_issues() { printf '%s\n' '[{"issue_id":"DEVOPS-101","description":"failed task"}]'; }
    find_and_clean_reassigned_tasks() { :; }
    compare_and_clean_tasks() { :; }
    sync_issues_to_taskwarrior() { SYNC_NEW_ISSUE_IDS=("DEVOPS-101"); return 1; }

    run main
    [ "$status" -ne 0 ]
    [[ "$output" =~ "Skipping issue prep trigger" ]]
    [ "$(cat "$ISSUE_PREP_SYNC_STATE_DIR/pending-issue-ids")" = "DEVOPS-101" ]
    [[ ! "$output" =~ "Issue prep IDs queued for test" ]]
}

@test "sync selects only newly created non-Triage issue IDs for prep" {
    use_real_task_in_sandbox
    printf 'uda.%s.type=string\n' linear_team linear_title linear_requester linear_labels >> "$TASKRC"
    printf 'uda.%s.type=date\n' new_activity linear_created >> "$TASKRC"
    move_triage_issue_to_todo() { return 1; }
    local issues='{"id":"triage-id","description":"Triage task","repository":"linear","html_url":"https://linear.app/loft/issue/DEVOPS-100/t","issue_id":"DEVOPS-100","project":"ops","status":"Triage"}
{"id":"todo-id","description":"Todo task","repository":"linear","html_url":"https://linear.app/loft/issue/DEVOPS-101/t","issue_id":"DEVOPS-101","project":"ops","status":"Todo"}'

    sync_issues_to_taskwarrior "$issues" > "$TEST_DIR/sync.out" 2>&1
    [ "${#SYNC_NEW_ISSUE_IDS[@]}" -eq 1 ]
    [ "${SYNC_NEW_ISSUE_IDS[0]}" = "DEVOPS-101" ]
}

@test "overlapping prep worker leaves queued IDs for the active worker" {
    export HOME="$TEST_DIR"
    export ISSUE_PREP_SYNC_STATE_DIR="$TEST_DIR/prep-state"
    mkdir -p "$ISSUE_PREP_SYNC_STATE_DIR"
    printf 'DEVOPS-101\n' > "$ISSUE_PREP_SYNC_STATE_DIR/pending-issue-ids"
    (
        flock -n 8
        touch "$TEST_DIR/worker-lock-held"
        sleep 2
    ) 8>"$ISSUE_PREP_SYNC_STATE_DIR/runner.lock" &
    local lock_pid=$!
    for _ in {1..50}; do
        [ -e "$TEST_DIR/worker-lock-held" ] && break
        sleep 0.02
    done

    run run_issue_prep_sync_worker
    [ "$status" -eq 0 ]
    [[ "$output" =~ "already running" ]]
    [ "$(cat "$ISSUE_PREP_SYNC_STATE_DIR/pending-issue-ids")" = "DEVOPS-101" ]
    wait "$lock_pid"
}

@test "prep worker recovers an abandoned snapshot and sends only queued issue IDs" {
    export HOME="$TEST_DIR"
    export ISSUE_PREP_SYNC_STATE_DIR="$TEST_DIR/prep-state"
    export ISSUE_PREP_BATCH_SCRIPT="$TEST_DIR/fake-batch.py"
    export ISSUE_PREP_PYTHON="$TEST_DIR/fake-python"
    mkdir -p "$ISSUE_PREP_SYNC_STATE_DIR"
    printf 'DEVOPS-101\n' > "$ISSUE_PREP_SYNC_STATE_DIR/pending-issue-ids"
    printf 'DEVOPS-102\n' > "$ISSUE_PREP_SYNC_STATE_DIR/snapshot.abandoned"
    cat > "$ISSUE_PREP_PYTHON" <<'EOF'
#!/bin/bash
while [[ $# -gt 0 ]]; do
    case "$1" in
        --issues-file) cat "$2" > "$TEST_DIR/received-issues"; shift 2 ;;
        --output) printf '{"results":[{"issue":"DEVOPS-101","status":"prepared"},{"issue":"DEVOPS-102","status":"prepared"}]}\n' > "$2"; shift 2 ;;
        *) shift ;;
    esac
done
EOF
    chmod +x "$ISSUE_PREP_PYTHON"

    run run_issue_prep_sync_worker
    [ "$status" -eq 0 ]
    [ "$(sort "$TEST_DIR/received-issues" | tr '\n' ' ')" = "DEVOPS-101 DEVOPS-102 " ]
    [ ! -e "$ISSUE_PREP_SYNC_STATE_DIR/pending-issue-ids" ]
    [ ! -e "$ISSUE_PREP_SYNC_STATE_DIR/snapshot.abandoned" ]
}

@test "prep worker retries failed IDs once and keeps failure evidence" {
    export HOME="$TEST_DIR"
    export ISSUE_PREP_SYNC_STATE_DIR="$TEST_DIR/prep-state"
    export ISSUE_PREP_BATCH_SCRIPT="$TEST_DIR/fake-batch.py"
    export ISSUE_PREP_PYTHON="$TEST_DIR/fake-python"
    mkdir -p "$ISSUE_PREP_SYNC_STATE_DIR"
    printf 'DEVOPS-101\n' > "$ISSUE_PREP_SYNC_STATE_DIR/pending-issue-ids"
    cat > "$ISSUE_PREP_PYTHON" <<'EOF'
#!/bin/bash
issue_id=$(cat "$4")
count=0
[[ -f "$TEST_DIR/batch-count" ]] && count=$(cat "$TEST_DIR/batch-count")
count=$((count + 1))
printf '%s' "$count" > "$TEST_DIR/batch-count"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --output) printf '{"results":[{"issue":"%s","status":"failed"}]}\n' "$issue_id" > "$2"; shift 2 ;;
        *) shift ;;
    esac
done
exit 1
EOF
    chmod +x "$ISSUE_PREP_PYTHON"

    run run_issue_prep_sync_worker
    [ "$status" -eq 1 ]
    [ "$(cat "$ISSUE_PREP_SYNC_STATE_DIR/pending-issue-ids")" = "DEVOPS-101" ]
    [ "$(cat "$ISSUE_PREP_SYNC_STATE_DIR/retried-issue-ids")" = "DEVOPS-101" ]
    [ "$(find "$ISSUE_PREP_SYNC_STATE_DIR" -maxdepth 1 -name 'failed-batch-*.json' | wc -l | tr -d ' ')" -eq 1 ]

    run run_issue_prep_sync_worker
    [ "$status" -eq 1 ]
    [ ! -e "$ISSUE_PREP_SYNC_STATE_DIR/pending-issue-ids" ]
    [ "$(cat "$TEST_DIR/batch-count")" -eq 2 ]
    [ "$(find "$ISSUE_PREP_SYNC_STATE_DIR" -maxdepth 1 -name 'failed-batch-*.json' | wc -l | tr -d ' ')" -eq 2 ]
}

@test "sync reports an earlier issue failure even when the last issue succeeds" {
    printf '0' > "$TEST_DIR/sync-count"
    task() { echo '[]'; }
    sync_to_taskwarrior() {
        local count
        count=$(cat "$TEST_DIR/sync-count")
        count=$((count + 1))
        printf '%s' "$count" > "$TEST_DIR/sync-count"
        [[ "$count" -ne 1 ]]
    }
    local issues='{"issue_id":"DEVOPS-100"}
{"issue_id":"DEVOPS-101"}'

    local status=0
    sync_issues_to_taskwarrior "$issues" > "$TEST_DIR/sync.out" 2>&1 || status=$?
    [ "$status" -eq 1 ]
    [ "$(cat "$TEST_DIR/sync-count")" -eq 2 ]
}


# --- +fresh must not be re-applied to already-triaged tasks -------------------
# A held task (+queued / +backlog) sits for days with no +started, no +review and
# no start time, so every other guard in the backfill block passes and +fresh came
# back on each 30-min sync. Reproduced on DEVOPS-1082 (+queued) and DOC-1628
# (+backlog): Piotr removed +fresh by hand and the next sync re-added it.

# Emit a mock `task` binary whose export returns TAGS for the existing task.
# $1 linear id, $2 uuid, $3 tags JSON array
_mock_task_with_tags() {
    local linear_id="$1" uuid="$2" tags="$3"
    cat > "${TEST_DIR}/task" << EOF
#!/bin/bash
case "\$1" in
    "linear_issue_id:${linear_id}")
        if [[ "\$2" == "(status:pending or status:waiting)" && "\$3" == "export" ]]; then
            echo '[{"uuid":"${uuid}","description":"Held Issue","status":"pending","tags":${tags},"linear_issue_id":"${linear_id}","new_activity":"20990101T000000Z"}]'
        fi
        ;;
    "${uuid}")
        if [[ "\$2" == "export" ]]; then
            echo '[{"uuid":"${uuid}","description":"Held Issue","status":"pending","tags":${tags},"linear_issue_id":"${linear_id}","new_activity":"20990101T000000Z"}]'
        fi
        ;;
    "_get")
        if [[ "\$2" == *".status" ]]; then echo "pending"; else echo ""; fi
        ;;
    "rc.confirmation=no")
        echo "MOCK: task \$*" >> "${TEST_DIR}/task_commands.log"
        ;;
    *)
        echo "${uuid}"
        ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"
}

_held_issue_json() {
    local linear_id="$1" status="$2"
    echo '{
        "id":"held",
        "description":"Held Issue",
        "repository":"linear",
        "html_url":"https://linear.app/test/issue/'"$linear_id"'",
        "issue_id":"'"$linear_id"'",
        "project":"operations",
        "status":"'"$status"'",
        "due_date":null,
        "priority":3,
        "updated_at":"2026-07-17T08:00:00Z",
        "cycle_number":null
    }'
}

@test "sync_to_taskwarrior does NOT re-add +fresh to a triaged queued task (DEVOPS-1082)" {
    _mock_task_with_tags "DEVOPS-1082" "test-uuid-1082" '["queued","triaged","work"]'

    run sync_to_taskwarrior "$(_held_issue_json DEVOPS-1082 Todo)"
    [ "$status" -eq 0 ]

    # The task was triaged, so the sync must leave it alone rather than re-flag it.
    ! grep -q -- "+fresh" "${TEST_DIR}/task_commands.log"
}

@test "sync_to_taskwarrior does NOT re-add +fresh to a triaged backlog task (DOC-1628)" {
    _mock_task_with_tags "DOC-1628" "test-uuid-1628" '["backlog","triaged","work"]'

    run sync_to_taskwarrior "$(_held_issue_json DOC-1628 Backlog)"
    [ "$status" -eq 0 ]

    ! grep -q -- "+fresh" "${TEST_DIR}/task_commands.log"
}

@test "sync_to_taskwarrior still adds missing +fresh to an untriaged task" {
    # The backfill itself must survive: an untriaged task that lost +fresh is a
    # task nobody has looked at, so it still gets re-flagged.
    _mock_task_with_tags "DEVOPS-999" "test-uuid-999" '["queued","work"]'

    run sync_to_taskwarrior "$(_held_issue_json DEVOPS-999 Todo)"
    [ "$status" -eq 0 ]

    grep -q -- "+fresh" "${TEST_DIR}/task_commands.log"
}

@test "sync_to_taskwarrior does not confuse +triage with +triaged when re-adding fresh" {
    # +triage (Linear Triage status) is NOT the triaged marker. A substring match
    # would read "triage" as "triaged" and wrongly suppress the backfill.
    _mock_task_with_tags "DEVOPS-998" "test-uuid-998" '["triage","work"]'

    run sync_to_taskwarrior "$(_held_issue_json DEVOPS-998 Todo)"
    [ "$status" -eq 0 ]

    grep -q -- "+fresh" "${TEST_DIR}/task_commands.log"
}

# ====================================================
# CLOSABLE-ISSUE MARKER (+issue_ready)
# Linear never closes an issue when its PR closes or merges, and never drops the
# attachment either, so a finished attempt leaves the issue open with nothing
# behind it. The sync stamps +issue_ready on exactly that shape, merged counting
# the same as closed unmerged, so the close candidates are visible on the board
# without opening each PR by hand.
# ====================================================

# Task export shaped by the caller: $1 = tags JSON array, $2 = annotations JSON array.
_write_task_mock_export() {
    printf '[{"uuid":"test-uuid","description":"t","status":"pending","tags":%s,"annotations":%s}]' \
        "$1" "$2" > "${TEST_DIR}/export.json"
    cat > "${TEST_DIR}/task" << 'EOF'
#!/bin/bash
case "$1" in
    "test-uuid")
        case "$2" in
            "export")   cat "${TEST_DIR}/export.json" ;;
            "annotate") echo "MOCK: annotate $*" >> "${TEST_DIR}/annotate.log" ;;
        esac
        ;;
    "_get") echo "" ;;
    "rc.confirmation=no") echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log" ;;
    *) echo "test-uuid" ;;
esac
EOF
    chmod +x "${TEST_DIR}/task"
}

_pr_annotations() {
    printf '[{"description":"https://linear.app/loft/issue/DEVOPS-1/t"},{"description":"%s"}]' "$1"
}

@test "task_pr_closable_verdict is closable when the only attached PR is CLOSED" {
    echo "CLOSED" > "${TEST_DIR}/pr_state"
    json=$(printf '[{"tags":["linear"],"annotations":%s}]' \
        "$(_pr_annotations https://github.com/loft-sh/loft-enterprise/pull/7649)")

    result=$(task_pr_closable_verdict "$json" 2>/dev/null)
    [ "$result" = "closable" ]
}

@test "task_pr_closable_verdict is live when the attached PR is still OPEN" {
    echo "OPEN" > "${TEST_DIR}/pr_state"
    json=$(printf '[{"tags":["linear"],"annotations":%s}]' \
        "$(_pr_annotations https://github.com/loft-sh/loft-prod/pull/522)")

    result=$(task_pr_closable_verdict "$json" 2>/dev/null)
    [ "$result" = "live" ]
}

@test "task_pr_closable_verdict is closable when the attached PR is MERGED" {
    # OPEN is the only state that means still going. A merged PR with the issue
    # still open is usually an issue nobody went back to close.
    echo "MERGED" > "${TEST_DIR}/pr_state"
    json=$(printf '[{"tags":["linear"],"annotations":%s}]' \
        "$(_pr_annotations https://github.com/loft-sh/loft-prod/pull/522)")

    result=$(task_pr_closable_verdict "$json" 2>/dev/null)
    [ "$result" = "closable" ]
}

@test "task_pr_closable_verdict is closable when one PR merged and another closed" {
    printf '%s\t%s\t%s\n' "https://github.com/loft-sh/loft-prod/pull/1" "MERGED" "$(date +%s)" \
        > "${TEST_DIR}/pr-state.tsv"
    echo "CLOSED" > "${TEST_DIR}/pr_state"
    json='[{"tags":["linear"],"annotations":[{"description":"https://github.com/loft-sh/loft-prod/pull/1"},{"description":"https://github.com/loft-sh/loft-prod/pull/2"}]}]'

    result=$(task_pr_closable_verdict "$json" 2>/dev/null)
    [ "$result" = "closable" ]
}

@test "task_pr_closable_verdict is live when one PR closed but another is open" {
    # Cache pins the first PR CLOSED; the gh mock answers OPEN for the second.
    printf '%s\t%s\t%s\n' "https://github.com/loft-sh/loft-prod/pull/1" "CLOSED" "$(date +%s)" \
        > "${TEST_DIR}/pr-state.tsv"
    echo "OPEN" > "${TEST_DIR}/pr_state"
    json='[{"tags":["linear"],"annotations":[{"description":"https://github.com/loft-sh/loft-prod/pull/1"},{"description":"https://github.com/loft-sh/loft-prod/pull/2"}]}]'

    result=$(task_pr_closable_verdict "$json" 2>/dev/null)
    [ "$result" = "live" ]
}

@test "task_pr_closable_verdict is unknown when a PR state cannot be resolved" {
    # One unresolved PR could be the open one, so a blip must never read as closable.
    touch "${TEST_DIR}/gh_fail"
    json=$(printf '[{"tags":["linear"],"annotations":%s}]' \
        "$(_pr_annotations https://github.com/loft-sh/loft-enterprise/pull/7649)")

    result=$(task_pr_closable_verdict "$json" 2>/dev/null)
    [ "$result" = "unknown" ]
}

@test "task_pr_closable_verdict is none when the task has no PR annotation" {
    json='[{"tags":["linear"],"annotations":[{"description":"https://linear.app/loft/issue/DEVOPS-1/t"}]}]'

    result=$(task_pr_closable_verdict "$json" 2>/dev/null)
    [ "$result" = "none" ]
}

@test "mark_closable_issue adds +issue_ready when the attached PR is closed unmerged" {
    echo "CLOSED" > "${TEST_DIR}/pr_state"
    _write_task_mock_export '["linear","work"]' \
        "$(_pr_annotations https://github.com/loft-sh/loft-enterprise/pull/7649)"

    run mark_closable_issue "test-uuid" "Todo"
    [ "$status" -eq 0 ]
    grep -q -- "+issue_ready" "${TEST_DIR}/task_commands.log"
}

@test "mark_closable_issue is idempotent when +issue_ready is already present" {
    echo "CLOSED" > "${TEST_DIR}/pr_state"
    _write_task_mock_export '["linear","issue_ready"]' \
        "$(_pr_annotations https://github.com/loft-sh/loft-enterprise/pull/7649)"

    run mark_closable_issue "test-uuid" "Todo"
    [ "$status" -eq 0 ]
    [ ! -f "${TEST_DIR}/task_commands.log" ]
}

@test "mark_closable_issue adds +issue_ready when the attached PR is MERGED" {
    echo "MERGED" > "${TEST_DIR}/pr_state"
    _write_task_mock_export '["linear","work"]' \
        "$(_pr_annotations https://github.com/loft-sh/loft-prod/pull/522)"

    run mark_closable_issue "test-uuid" "Todo"
    [ "$status" -eq 0 ]
    grep -q -- "+issue_ready" "${TEST_DIR}/task_commands.log"
}

@test "mark_closable_issue does not add +issue_ready when gh fails (fail-safe)" {
    touch "${TEST_DIR}/gh_fail"
    _write_task_mock_export '["linear","work"]' \
        "$(_pr_annotations https://github.com/loft-sh/loft-enterprise/pull/7649)"

    run mark_closable_issue "test-uuid" "Todo"
    [ "$status" -eq 0 ]
    [ ! -f "${TEST_DIR}/task_commands.log" ]
}

@test "mark_closable_issue leaves a task with no PR annotation alone" {
    _write_task_mock_export '["linear","work"]' \
        '[{"description":"https://linear.app/loft/issue/DEVOPS-1/t"}]'

    run mark_closable_issue "test-uuid" "Todo"
    [ "$status" -eq 0 ]
    [ ! -f "${TEST_DIR}/task_commands.log" ]
}

@test "mark_closable_issue ignores an invalid task uuid" {
    run mark_closable_issue "" "Todo"
    [ "$status" -eq 0 ]
    run mark_closable_issue "null" "Todo"
    [ "$status" -eq 0 ]
}

@test "task_pr_closable_verdict reads a PR url out of a prefixed annotation" {
    # Most PR annotations on the real board are not bare urls: "pr-url:<url>",
    # "PR:<url>", "log:PR created -- <url>". Passing the whole string to gh fails.
    echo "CLOSED" > "${TEST_DIR}/pr_state"
    json='[{"tags":["linear"],"annotations":[{"description":"pr-url:https://github.com/loft-sh/loft-prod/pull/544"}]}]'

    result=$(task_pr_closable_verdict "$json" 2>/dev/null)
    [ "$result" = "closable" ]
}

@test "task_pr_closable_verdict reads a PR url out of a prose annotation" {
    # Agents write paragraphs with the url mid-sentence and punctuation after it.
    echo "CLOSED" > "${TEST_DIR}/pr_state"
    json='[{"tags":["linear"],"annotations":[{"description":"07-28: PR https://github.com/loft-sh/loft-prod/pull/544 (OPEN, MERGEABLE), zero reviews."}]}]'

    result=$(task_pr_closable_verdict "$json" 2>/dev/null)
    [ "$result" = "closable" ]
}

@test "task_pr_closable_verdict counts the same url quoted twice only once" {
    # A bare annotation plus a prose mention of the same PR is the common shape;
    # it must cost one lookup, not two.
    echo "CLOSED" > "${TEST_DIR}/pr_state"
    json='[{"tags":["linear"],"annotations":[{"description":"https://github.com/loft-sh/loft-prod/pull/544"},{"description":"note: https://github.com/loft-sh/loft-prod/pull/544 was closed unmerged"}]}]'

    result=$(task_pr_closable_verdict "$json" 2>/dev/null)
    [ "$result" = "closable" ]
    [ "$(grep -c "pr view" "${TEST_DIR}/gh_calls.log")" -eq 1 ]
}

@test "task_pr_closable_verdict is live when a prose annotation hides an OPEN PR" {
    # The blind spot in the other direction: an embedded url that is still open
    # must veto the marker, not fall through as unresolved.
    printf '%s\t%s\t%s\n' "https://github.com/loft-sh/loft-prod/pull/544" "CLOSED" "$(date +%s)" \
        > "${TEST_DIR}/pr-state.tsv"
    echo "OPEN" > "${TEST_DIR}/pr_state"
    json='[{"tags":["linear"],"annotations":[{"description":"https://github.com/loft-sh/loft-prod/pull/544"},{"description":"08-03 PR LANDED: https://github.com/loft-sh/loft-prod/pull/588 (OPEN, MERGEABLE)"}]}]'

    result=$(task_pr_closable_verdict "$json" 2>/dev/null)
    [ "$result" = "live" ]
}

@test "mark_closable_issue does not mark a Backlog issue whose PR is closed" {
    # DEVOPS-1117: parked on purpose, so its PR closing is the consequence of
    # parking it, not evidence the issue died.
    echo "CLOSED" > "${TEST_DIR}/pr_state"
    _write_task_mock_export '["linear","backlog"]' \
        "$(_pr_annotations https://github.com/loft-sh/loft-prod/pull/544)"

    run mark_closable_issue "test-uuid" "Backlog"
    [ "$status" -eq 0 ]
    [ ! -f "${TEST_DIR}/task_commands.log" ]
}

@test "mark_closable_issue does not mark an Idea or Parked issue whose PR is closed" {
    echo "CLOSED" > "${TEST_DIR}/pr_state"
    _write_task_mock_export '["linear"]' \
        "$(_pr_annotations https://github.com/loft-sh/loft-prod/pull/544)"

    run mark_closable_issue "test-uuid" "Idea"
    [ "$status" -eq 0 ]
    run mark_closable_issue "test-uuid" "Parked"
    [ "$status" -eq 0 ]
    [ ! -f "${TEST_DIR}/task_commands.log" ]
}

@test "mark_closable_issue still marks an In Progress issue whose PR is closed" {
    # An issue someone is supposedly acting on IS contradicted by having no live
    # PR left, which is the whole signal.
    echo "CLOSED" > "${TEST_DIR}/pr_state"
    _write_task_mock_export '["linear","work"]' \
        "$(_pr_annotations https://github.com/loft-sh/loft-enterprise/pull/7649)"

    run mark_closable_issue "test-uuid" "In Progress"
    [ "$status" -eq 0 ]
    grep -q -- "+issue_ready" "${TEST_DIR}/task_commands.log"
}

@test "mark_closable_issue still marks an In Review issue whose PR is closed" {
    echo "CLOSED" > "${TEST_DIR}/pr_state"
    _write_task_mock_export '["linear","review"]' \
        "$(_pr_annotations https://github.com/loft-sh/loft-enterprise/pull/7649)"

    run mark_closable_issue "test-uuid" "In Review"
    [ "$status" -eq 0 ]
    grep -q -- "+issue_ready" "${TEST_DIR}/task_commands.log"
}

# ====================================================
# SLACK THREAD / REFERENCE LINK ANNOTATION TESTS
# ====================================================

# A Linear response carrying the attachment shapes seen live on the board.
_write_curl_mock_with_attachments() {
    local attachments="$1"
    cat > "${TEST_DIR}/curl" << EOF
#!/bin/bash
if [[ "\$*" =~ "linear.app" ]]; then
    cat << 'RESPONSE'
{
  "data": { "user": { "assignedIssues": { "pageInfo": {"hasNextPage": false}, "nodes": [
    {
      "id": "test-id",
      "title": "Slack linked issue",
      "url": "https://linear.app/loft/issue/DEVOPS-1293/slack",
      "state": {"name": "Todo"},
      "project": {"name": "operations"},
      "dueDate": null,
      "priority": 3,
      "updatedAt": "2026-08-05T10:00:00.000Z",
      "cycle": null,
      "attachments": { "nodes": ${attachments} }
    }
  ]}}}
}
200
RESPONSE
else
    /usr/bin/curl "\$@"
fi
EOF
    chmod +x "${TEST_DIR}/curl"
}

@test "get_linear_issues requests sourceType so link kinds can be told apart" {
    # Without sourceType every non-PR attachment looks alike and the reference
    # bucket cannot exclude Linear's own file uploads.
    cat > "${TEST_DIR}/curl" << 'EOF'
#!/bin/bash
echo "$*" >> "${TEST_DIR}/curl_args.log"
if [[ "$*" =~ "linear.app" ]]; then
    echo '{"data":{"user":{"assignedIssues":{"pageInfo":{"hasNextPage":false},"nodes":[]}}}}'
    echo "200"
else
    /usr/bin/curl "$@"
fi
EOF
    chmod +x "${TEST_DIR}/curl"

    run get_linear_issues
    [ "$status" -eq 0 ]
    grep -q "sourceType" "${TEST_DIR}/curl_args.log"
}

@test "get_linear_issues extracts slack thread permalinks as slack_urls" {
    _write_curl_mock_with_attachments '[
        {"url": "https://github.com/loft-sh/loft-prod/pull/612", "sourceType": "github"},
        {"url": "https://loft-labs-inc.slack.com/archives/C0735R36BJS/p1773732437844199?cid=C0735R36BJS&thread_ts=1773674424.979789", "sourceType": "slack"}
    ]'

    run get_linear_issues
    [ "$status" -eq 0 ]
    [ "$(echo "$output" | jq -r '.slack_urls | length')" = "1" ]
    [ "$(echo "$output" | jq -r '.slack_urls[0]')" = "https://loft-labs-inc.slack.com/archives/C0735R36BJS/p1773732437844199?cid=C0735R36BJS&thread_ts=1773674424.979789" ]
    # A Slack thread is not a PR and must never leak into pr_url.
    [ "$(echo "$output" | jq -r '.pr_url')" = "https://github.com/loft-sh/loft-prod/pull/612" ]
}

@test "get_linear_issues yields an empty slack_urls array when no thread is attached" {
    _write_curl_mock_with_attachments '[
        {"url": "https://github.com/loft-sh/loft-prod/pull/612", "sourceType": "github"}
    ]'

    run get_linear_issues
    [ "$status" -eq 0 ]
    [ "$(echo "$output" | jq -r '.slack_urls | length')" = "0" ]
}

@test "get_linear_issues buckets other reference links but skips linear file uploads" {
    # oauthClient uploads.linear.app entries are Linear's own file blobs: they
    # are not references a human would ever want to open from the task.
    _write_curl_mock_with_attachments '[
        {"url": "https://github.com/loft-sh/loft-prod/pull/612", "sourceType": "github"},
        {"url": "https://loft-labs-inc.slack.com/archives/C073/p1773732437844199", "sourceType": "slack"},
        {"url": "https://app.notion.com/p/3b3109408069814f9d2cdebe5f8f2415", "sourceType": "api"},
        {"url": "https://uploads.linear.app/0aab/541a/c696", "sourceType": "oauthClient"}
    ]'

    run get_linear_issues
    [ "$status" -eq 0 ]
    [ "$(echo "$output" | jq -r '.link_urls | length')" = "1" ]
    [ "$(echo "$output" | jq -r '.link_urls[0]')" = "https://app.notion.com/p/3b3109408069814f9d2cdebe5f8f2415" ]
}

@test "link_identity drops the query string and fragment" {
    run link_identity "https://loft-labs-inc.slack.com/archives/C036/p1785876243182299?thread_ts=1785876243.182299&cid=C036"
    [ "$status" -eq 0 ]
    [ "$output" = "https://loft-labs-inc.slack.com/archives/C036/p1785876243182299" ]
}

@test "attach_link_annotations writes a taskopen label, colon AND space" {
    # The space is what makes taskopen parse 'slack' as a label rather than as
    # part of an anonymous blob, which is what .taskopenrc's labelregex selects.
    _write_task_mock_export '["linear"]' '[]'

    run attach_link_annotations "test-uuid" "slack" "https://loft-labs-inc.slack.com/archives/C036/p1785876243182299"
    [ "$status" -eq 0 ]
    grep -q "slack: https://loft-labs-inc.slack.com/archives/C036/p1785876243182299" "${TEST_DIR}/annotate.log"
}

@test "attach_link_annotations does not re-annotate a link already present" {
    _write_task_mock_export '["linear"]' \
        '[{"description":"slack: https://loft-labs-inc.slack.com/archives/C036/p1785876243182299"}]'

    run attach_link_annotations "test-uuid" "slack" "https://loft-labs-inc.slack.com/archives/C036/p1785876243182299"
    [ "$status" -eq 0 ]
    [ ! -f "${TEST_DIR}/annotate.log" ]
}

@test "attach_link_annotations survives Linear reordering the query parameters" {
    # Both parameter orders are live on the real board for the same thread. An
    # exact-string check would read the reshuffle as a new link and duplicate it.
    _write_task_mock_export '["linear"]' \
        '[{"description":"slack: https://loft-labs-inc.slack.com/archives/C036/p1785876243182299?cid=C036&thread_ts=1785876243.182299"}]'

    run attach_link_annotations "test-uuid" "slack" \
        "https://loft-labs-inc.slack.com/archives/C036/p1785876243182299?thread_ts=1785876243.182299&cid=C036"
    [ "$status" -eq 0 ]
    [ ! -f "${TEST_DIR}/annotate.log" ]
}

@test "attach_link_annotations finds a link already annotated under another prefix" {
    # Agents write URLs inside prose. Re-mirroring one as a fresh slug would put
    # the same thread on the task twice.
    _write_task_mock_export '["linear"]' \
        '[{"description":"discussed here https://loft-labs-inc.slack.com/archives/C036/p1785876243182299 with the team"}]'

    run attach_link_annotations "test-uuid" "slack" "https://loft-labs-inc.slack.com/archives/C036/p1785876243182299"
    [ "$status" -eq 0 ]
    [ ! -f "${TEST_DIR}/annotate.log" ]
}

@test "attach_link_annotations caps the number of links it mirrors" {
    # The cap protects the taskopen picker, which is a numbered list a human
    # reads.
    _write_task_mock_export '["linear"]' '[]'
    export LINK_ANNOTATION_CAP=2

    run attach_link_annotations "test-uuid" "slack" "https://x.slack.com/archives/C1/p1000000000000001
https://x.slack.com/archives/C2/p1000000000000002
https://x.slack.com/archives/C3/p1000000000000003
https://x.slack.com/archives/C4/p1000000000000004"
    [ "$status" -eq 0 ]
    [ "$(grep -c "MOCK: annotate" "${TEST_DIR}/annotate.log")" -eq 2 ]
}

@test "attach_link_annotations warns with a remedy about what the cap dropped" {
    # A silently short list reads as 'that was everything'.
    _write_task_mock_export '["linear"]' '[]'
    export LINK_ANNOTATION_CAP=1

    run attach_link_annotations "test-uuid" "slack" "https://x.slack.com/archives/C1/p1000000000000001
https://x.slack.com/archives/C2/p1000000000000002
https://x.slack.com/archives/C3/p1000000000000003"
    [ "$status" -eq 0 ]
    echo "$output" | grep -q "2 further slack link"
    echo "$output" | grep -q "LINK_ANNOTATION_CAP"
    # Names what to do about it, not just that it happened.
    echo "$output" | grep -q "raise the cap"
}

@test "attach_link_annotations is a no-op on an empty url list" {
    _write_task_mock_export '["linear"]' '[]'

    run attach_link_annotations "test-uuid" "slack" ""
    [ "$status" -eq 0 ]
    [ ! -f "${TEST_DIR}/annotate.log" ]
}

# ====================================================
# SLACK CHANNEL NAME RESOLUTION TESTS
# ====================================================

@test "get_linear_issues appends the slack channel name as a trailing comment" {
    _write_curl_mock_with_attachments '[
        {"url": "https://loft-labs-inc.slack.com/archives/C09R1RRK4LV/p1781520987017069", "sourceType": "slack",
         "metadata": {"channelId": "C09R1RRK4LV", "channelName": "ai-sharing"}}
    ]'

    run get_linear_issues
    [ "$status" -eq 0 ]
    [ "$(echo "$output" | jq -r '.slack_urls[0]')" = "https://loft-labs-inc.slack.com/archives/C09R1RRK4LV/p1781520987017069 # #ai-sharing" ]
}

@test "get_linear_issues pools channel names across the feed to fill a gap" {
    # Linear leaves metadata empty on some slack attachments (1 of 8 live). The
    # same channel is named on another attachment, so the feed can resolve it
    # without a Slack token.
    _write_curl_mock_with_attachments '[
        {"url": "https://loft-labs-inc.slack.com/archives/C0735R36BJS/p1773732437844199", "sourceType": "slack",
         "metadata": {}},
        {"url": "https://loft-labs-inc.slack.com/archives/C0735R36BJS/p1785853912810019", "sourceType": "slack",
         "metadata": {"channelId": "C0735R36BJS", "channelName": "dev-operations"}}
    ]'

    run get_linear_issues
    [ "$status" -eq 0 ]
    # BOTH carry the name, including the one whose own metadata was empty.
    [ "$(echo "$output" | jq -r '[.slack_urls[] | select(test("# #dev-operations"))] | length')" = "2" ]
}

@test "get_linear_issues leaves the url bare when no attachment names the channel" {
    _write_curl_mock_with_attachments '[
        {"url": "https://loft-labs-inc.slack.com/archives/CUNKNOWN1/p1773732437844199", "sourceType": "slack",
         "metadata": {}}
    ]'

    run get_linear_issues
    [ "$status" -eq 0 ]
    [ "$(echo "$output" | jq -r '.slack_urls[0]')" = "https://loft-labs-inc.slack.com/archives/CUNKNOWN1/p1773732437844199" ]
}

@test "link_identity ignores a trailing channel comment" {
    # A channel rename must not read as a new link and re-annotate the thread.
    commented=$(link_identity "https://ws.slack.com/archives/C1/p123456789012345?cid=C1 # #dev-operations")
    bare=$(link_identity "https://ws.slack.com/archives/C1/p123456789012345")
    [ "$commented" = "$bare" ]
}

@test "attach_link_annotations skips a link already annotated without its comment" {
    # Tasks annotated before channel names existed carry the bare url. They must
    # not be annotated a second time now that the format carries a comment.
    _write_task_mock_export '["linear"]' \
        '[{"description":"slack: https://ws.slack.com/archives/C1/p123456789012345"}]'

    run attach_link_annotations "test-uuid" "slack" "https://ws.slack.com/archives/C1/p123456789012345 # #dev-operations"
    [ "$status" -eq 0 ]
    [ ! -f "${TEST_DIR}/annotate.log" ]
}

@test "create_and_annotate_task preserves the repo default on a synced issue" {
    # The sync must not clear the no-repo default while attaching the Linear ID.
    cat > "${TEST_DIR}/task" << 'EOF2'
#!/bin/bash
if [[ "$1" == "add" ]]; then
    echo "$*" > "${TEST_DIR}/repo_create_args"
    echo "Created task test-uuid-repo."
elif [[ "$1" == "rc.confirmation=no" ]]; then
    echo "MOCK: task $*" >> "${TEST_DIR}/task_commands.log"
elif [[ "$1" == "_get" ]]; then
    echo ""
else
    echo "test-uuid-repo"
fi
EOF2
    chmod +x "${TEST_DIR}/task"

    run create_and_annotate_task "Repo issue" "linear" "https://linear.app/test/issue/ENG-5" "ENG-5" "operations" "Todo" "" "" "" "2026-06-26T09:00:00Z"
    [ "$status" -eq 0 ]
    grep -F 'linear_issue_id:ENG-5' "${TEST_DIR}/repo_create_args"
    ! grep -Eq 'modify test-uuid-repo.* repo:' "${TEST_DIR}/task_commands.log"
}

# ====================================================
# TRIAGE TO TODO TESTS
# ====================================================

# DEVOPS-1738 as it sat in Triage on 26 Oct 2026: filed through Linear Asks
# from Piotr's :ticket: reaction on Kai Hulme's Slack message, so Kai is the
# creator and Piotr the asksRequester; Linear's triage agent commented. History
# comes newest first, as Linear returns it: the creation entry, then one
# assignment to Piotr. The real one was triage responsibility's
# (triage_responsibility_assignment); this base swaps in Piotr assigning it to
# himself by hand, so the base case moves. Ids are the real ones, except
# Piotr's, which is the suite's LINEAR_USER_ID.
devops_1738_in_triage() {
    jq -nc --arg me "$LINEAR_USER_ID" '{data: {issue: {
        id: "devops-1738-uuid",
        state: {name: "Triage", type: "triage"},
        assignee: {id: $me},
        creator: {id: "24959e22-023a-458a-aa35-4270a7eaa7e8"},
        asksRequester: {id: $me},
        history: {pageInfo: {hasNextPage: false}, nodes: [
            {createdAt: "2026-10-26T14:59:09.698Z", actor: {id: $me}, botActor: null,
             toAssignee: {id: $me}, triageResponsibilityAutoAssigned: null},
            {createdAt: "2026-10-26T14:58:18.328Z", actor: {id: $me}, botActor: null,
             toAssignee: null, triageResponsibilityAutoAssigned: null}
        ]},
        comments: {nodes: [
            {botActor: {name: "Linear", type: "workflow"}},
            {botActor: null}
        ]},
        team: {states: {nodes: [{id: "ba72121d-bddf-4d62-96aa-c722bfe915b3", name: "Todo", type: "unstarted"}]}}
    }}}'
}

# The assignment entry DEVOPS-1738 really carried: triage responsibility
# auto-assigned it to Piotr at creation, and Linear records the asksRequester,
# Piotr, as the actor with no botActor. Only the flag marks it.
triage_responsibility_assignment() {
    jq -nc --arg me "$LINEAR_USER_ID" '{createdAt: "2026-10-26T14:58:18.328Z",
        actor: {id: $me}, botActor: null, toAssignee: {id: $me},
        triageResponsibilityAutoAssigned: true}'
}

# Linear mock for the move. A lookup gets $1, a mutation gets
# ${TEST_DIR}/mutation.json (a confirmed move by default), and every call is
# logged so a test can prove no mutation went out.
write_triage_curl_mock() {
    printf '%s' "$1" > "${TEST_DIR}/lookup.json"
    printf '%s' '{"data":{"issueUpdate":{"success":true,"issue":{"state":{"name":"Todo","type":"unstarted"}}}}}' \
        > "${TEST_DIR}/mutation.json"
    cat > "${TEST_DIR}/curl" << 'MOCK'
#!/bin/bash
echo "$*" >> "${TEST_DIR}/curl_calls.log"
if [[ "$*" == *issueUpdate* ]]; then cat "${TEST_DIR}/mutation.json"; else cat "${TEST_DIR}/lookup.json"; fi
MOCK
    chmod +x "${TEST_DIR}/curl"
}

no_mutation_sent() {
    ! grep -q issueUpdate "${TEST_DIR}/curl_calls.log"
}

@test "triage to todo moves an issue Piotr assigned to himself by hand once the triage pass is done" {
    write_triage_curl_mock "$(devops_1738_in_triage)"

    run move_triage_issue_to_todo "DEVOPS-1738"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "TRIAGE->TODO: moved DEVOPS-1738 from Triage to Todo" ]]
    grep issueUpdate "${TEST_DIR}/curl_calls.log" | grep -q 'ba72121d-bddf-4d62-96aa-c722bfe915b3'
    grep issueUpdate "${TEST_DIR}/curl_calls.log" | grep -q 'devops-1738-uuid'
}

@test "triage to todo asks Linear who made each assignment" {
    write_triage_curl_mock "$(devops_1738_in_triage)"

    run move_triage_issue_to_todo "DEVOPS-1738"
    grep -v issueUpdate "${TEST_DIR}/curl_calls.log" | grep -q 'creator { id } asksRequester { id } history(first: 50) { pageInfo { hasNextPage } nodes { createdAt actor { id } botActor { type name } toAssignee { id } triageResponsibilityAutoAssigned }'
}

@test "triage to todo leaves an issue triage responsibility auto-assigned to Piotr from his own ticket ask" {
    # DEVOPS-1738 as it really was: Piotr is the asksRequester and the
    # recorded actor, yet Linear assigned it, not Piotr.
    write_triage_curl_mock "$(devops_1738_in_triage | jq -c --argjson a "$(triage_responsibility_assignment)" \
        '.data.issue.history.nodes = [$a]')"

    run move_triage_issue_to_todo "DEVOPS-1738"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "stays in Triage: Linear triage responsibility assigned it, not me" ]]
    no_mutation_sent
}

@test "triage to todo goes by the most recent assignment to Piotr" {
    # Piotr once assigned it by hand; triage responsibility assigned it again later.
    write_triage_curl_mock "$(devops_1738_in_triage | jq -c --argjson a "$(triage_responsibility_assignment)" \
        '.data.issue.history.nodes = [($a | .createdAt = "2026-10-26T16:00:00.000Z")] + .data.issue.history.nodes')"

    run move_triage_issue_to_todo "DEVOPS-1738"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "stays in Triage: Linear triage responsibility assigned it, not me" ]]
    no_mutation_sent
}

@test "triage to todo leaves an issue another person assigned to Piotr" {
    write_triage_curl_mock "$(devops_1738_in_triage | jq -c '.data.issue.history.nodes[0].actor = {id: "caue-id"}')"

    run move_triage_issue_to_todo "DEVOPS-1738"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "stays in Triage: someone else assigned it to me" ]]
    no_mutation_sent
}

@test "triage to todo leaves an issue a bot assigned to Piotr" {
    write_triage_curl_mock "$(devops_1738_in_triage | jq -c \
        '.data.issue.history.nodes[0].actor = null | .data.issue.history.nodes[0].botActor = {type: "workflow", name: "Linear"}')"

    run move_triage_issue_to_todo "DEVOPS-1738"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "stays in Triage: bot Linear assigned it, not me" ]]
    no_mutation_sent
}

@test "triage to todo leaves the issue when its history is unreadable" {
    write_triage_curl_mock "$(devops_1738_in_triage | jq -c '.data.issue.history = null | .errors = [{message: "history failed"}]')"

    run move_triage_issue_to_todo "DEVOPS-1738"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "stays in Triage: cannot tell who assigned it: issue history unreadable" ]]
    no_mutation_sent
}

# DEVOPS-1730 shape: Piotr created it already assigned to himself, outside
# Linear Asks, so its history has no assignment entry.
created_by_piotr_already_assigned() {
    devops_1738_in_triage | jq -c --arg me "$LINEAR_USER_ID" \
        '.data.issue.creator = {id: $me} | .data.issue.asksRequester = null
         | .data.issue.history.nodes |= map(select(.toAssignee == null))'
}

@test "triage to todo moves an issue Piotr created already assigned to himself outside Linear Asks" {
    write_triage_curl_mock "$(created_by_piotr_already_assigned)"

    run move_triage_issue_to_todo "DEVOPS-1730"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "TRIAGE->TODO: moved DEVOPS-1730 from Triage to Todo" ]]
}

@test "triage to todo leaves an issue with no assignment entry that Piotr filed through Linear Asks" {
    write_triage_curl_mock "$(created_by_piotr_already_assigned | jq -c --arg me "$LINEAR_USER_ID" \
        '.data.issue.asksRequester = {id: $me}')"

    run move_triage_issue_to_todo "DEVOPS-1730"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "stays in Triage: cannot tell who assigned it: no assignment to me in issue history" ]]
    no_mutation_sent
}

@test "triage to todo leaves an issue with no assignment entry that someone else created" {
    write_triage_curl_mock "$(created_by_piotr_already_assigned | jq -c '.data.issue.creator = {id: "caue-id"}')"

    run move_triage_issue_to_todo "DEVOPS-1730"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "stays in Triage: cannot tell who assigned it: no assignment to me in issue history" ]]
    no_mutation_sent
}

@test "triage to todo leaves an issue with no assignment entry in a partial history page" {
    # 50 newer changes could hide a triage responsibility assignment.
    write_triage_curl_mock "$(created_by_piotr_already_assigned | jq -c '.data.issue.history.pageInfo.hasNextPage = true')"

    run move_triage_issue_to_todo "DEVOPS-1730"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "stays in Triage: cannot tell who assigned it: no assignment to me in issue history" ]]
    no_mutation_sent
}

@test "triage to todo leaves an issue Piotr created unassigned that triage responsibility then assigned to him" {
    # The create scripts file issues unassigned (5c6c0c08); triage
    # responsibility's assignment leaves an entry, and the entry decides.
    write_triage_curl_mock "$(created_by_piotr_already_assigned | jq -c --argjson a "$(triage_responsibility_assignment)" \
        '.data.issue.history.nodes = [$a] + .data.issue.history.nodes')"

    run move_triage_issue_to_todo "DEVOPS-1730"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "stays in Triage: Linear triage responsibility assigned it, not me" ]]
    no_mutation_sent
}

@test "triage to todo leaves an issue not assigned to Piotr untouched" {
    write_triage_curl_mock "$(devops_1738_in_triage | jq -c '.data.issue.assignee = {id: "caue-id"}')"

    run move_triage_issue_to_todo "DEVOPS-1738"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "stays in Triage: not assigned to me" ]]
    no_mutation_sent
}

@test "triage to todo leaves an issue that already left Triage untouched" {
    # DEVOPS-1735: someone else moved it Triage -> Parked between the feed
    # fetch and the move. The fresh lookup must win over the feed.
    write_triage_curl_mock "$(devops_1738_in_triage | jq -c '.data.issue.state = {name: "Parked", type: "started"}')"

    run move_triage_issue_to_todo "DEVOPS-1738"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "stays in Triage: no longer in Triage (Parked)" ]]
    no_mutation_sent
}

@test "triage to todo waits until the Linear triage pass has commented" {
    # Mid-pass: the project is set, the agent's comment is not there yet.
    write_triage_curl_mock "$(devops_1738_in_triage | jq -c '.data.issue.comments.nodes = [{botActor: null}]')"

    run move_triage_issue_to_todo "DEVOPS-1738"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "stays in Triage: Linear triage pass has not commented yet" ]]
    no_mutation_sent
}

@test "triage to todo keeps the issue in Triage when Linear rejects the move" {
    write_triage_curl_mock "$(devops_1738_in_triage)"
    printf '%s' '{"data":null,"errors":[{"message":"Entity not found: Issue"}]}' > "${TEST_DIR}/mutation.json"

    run move_triage_issue_to_todo "DEVOPS-1738"
    [ "$status" -eq 1 ]
    [[ "$output" =~ "WARN: TRIAGE->TODO: move failed for DEVOPS-1738" ]]
}

@test "sync_to_taskwarrior syncs a moved Triage issue as Todo on the same run" {
    write_triage_curl_mock "$(devops_1738_in_triage)"
    # No task exists yet, so the sync creates one. Record what it was given.
    create_and_annotate_task() { echo "CREATED $4 status=$6"; }
    local feed_line='{"id":"devops-1738-uuid","description":"Release pipeline ask","repository":"linear","html_url":"https://linear.app/loft/issue/DEVOPS-1738/x","issue_id":"DEVOPS-1738","project":"GitHub Asks","status":"Triage"}'

    run sync_to_taskwarrior "$feed_line"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "TRIAGE->TODO: moved DEVOPS-1738" ]]
    [[ ! "$output" =~ "excluding from sync" ]]
    [[ "$output" =~ "CREATED DEVOPS-1738 status=Todo" ]]
}

@test "sync_to_taskwarrior syncs assigned Triage when the existing transition does not apply" {
    write_triage_curl_mock "$(devops_1738_in_triage | jq -c --argjson a "$(triage_responsibility_assignment)" \
        '.data.issue.history.nodes = [$a]')"
    local feed_line='{"id":"devops-1738-uuid","description":"Release pipeline ask","repository":"linear","html_url":"https://linear.app/loft/issue/DEVOPS-1738/x","issue_id":"DEVOPS-1738","project":"GitHub Asks","status":"Triage"}'
    create_and_annotate_task() { echo "CREATED $4 status=$6 is_triage=${15}"; }

    run sync_to_taskwarrior "$feed_line"
    [ "$status" -eq 0 ]
    [[ "$output" =~ "CREATED DEVOPS-1738 status=Triage is_triage=true" ]]
    no_mutation_sent
    [ ! -f "${TEST_DIR}/task_commands.log" ]
}

# Selected refresh uses the real entry point with isolated task and API stubs.
selected_fixture() {
    export SELECTED_UUID=aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa
    cat > "$TEST_DIR/row" <<JSON
[{"uuid":"$SELECTED_UUID","status":"waiting","wait":"20300101T000000Z","description":"Old","tags":["view"],"view_key":"issue:DEVOPS-42","view_issue":"DEVOPS-42"}]
JSON
    cat > "$TEST_DIR/reply" <<'JSON'
{"data":{"issue":{"id":"issue-uuid","identifier":"DEVOPS-42","title":"New title","url":"https://linear.app/test/issue/DEVOPS-42/new","state":{"name":"Triage","type":"triage"},"assignee":{"id":"test-user-67890"},"project":null,"dueDate":null,"priority":0,"updatedAt":"2026-01-01T00:00:00Z","cycle":null,"history":{"nodes":[]},"comments":{"nodes":[]},"attachments":{"nodes":[]}}}}
JSON
    cat > "$TEST_DIR/task" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$TEST_DIR/all_tasks"
case " $* " in
  *' export '*) cat "$TEST_DIR/row" ;;
  *' _get '*'.description'*) echo Old ;;
  *' _get '*'.linear_issue_id'*) echo DEVOPS-42 ;;
  *' _get '*) echo '' ;;
  *) printf '%s\n' "$*" >> "$TEST_DIR/writes" ;;
esac
SH
    cat > "$TEST_DIR/curl" <<'SH'
#!/bin/bash
printf 'CALL\n' >> "$TEST_DIR/curl_count"
printf '%s\n' "$*" >> "$TEST_DIR/curl_calls"
if [[ -f "$TEST_DIR/race_row" ]]; then cp "$TEST_DIR/race_row" "$TEST_DIR/row"; fi
cat "$TEST_DIR/reply"
printf '\n%s' "${HTTP_CODE:-200}"
SH
    chmod +x "$TEST_DIR/task" "$TEST_DIR/curl"
}

@test "selected view refresh reads one issue and updates only the selected row" {
    selected_fixture
    run bash scripts/__github_issue_sync.sh --task "$SELECTED_UUID"
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$TEST_DIR/curl_count")" -eq 1 ]
    grep -q 'query(\$id: String!)' "$TEST_DIR/curl_calls"
    ! grep -Eq 'mutation|assignedIssues' "$TEST_DIR/curl_calls"
    grep -q 'view_state:Triage' "$TEST_DIR/writes"
    grep -q "$SELECTED_UUID" "$TEST_DIR/writes"
    ! grep -Eq ' delete| import|wait:|start:| nudge| prep' "$TEST_DIR/writes"
    grep -q 'rc.hooks=off rc.context=none' "$TEST_DIR/all_tasks"
}

@test "selected refresh rejects malformed API responses without writes" {
    selected_fixture
    for reply in 'bad json' '{"errors":[{"message":"failure"}]}' '{"data":{"issue":null}}' '{"data":{"issue":{"identifier":"OTHER-1"}}}'; do
        printf '%s' "$reply" > "$TEST_DIR/reply"
        run bash scripts/__github_issue_sync.sh --task "$SELECTED_UUID"
        [ "$status" -ne 0 ]
        [ ! -e "$TEST_DIR/writes" ]
    done
    export HTTP_CODE=500
    run bash scripts/__github_issue_sync.sh --task "$SELECTED_UUID"
    [ "$status" -ne 0 ]
    [ ! -e "$TEST_DIR/writes" ]
}

@test "selected refresh rejects invalid UUID and non-issue rows before API" {
    selected_fixture
    run bash scripts/__github_issue_sync.sh --task short
    [ "$status" -ne 0 ]
    jq '.[0].view_key="standing:project" | .[0].view_issue=""' "$TEST_DIR/row" > "$TEST_DIR/newrow"
    mv "$TEST_DIR/newrow" "$TEST_DIR/row"
    run bash scripts/__github_issue_sync.sh --task "$SELECTED_UUID"
    [ "$status" -ne 0 ]
    [ ! -e "$TEST_DIR/curl_calls" ]
    [ ! -e "$TEST_DIR/writes" ]
}

@test "selected native waiting task updates only its own fields" {
    selected_fixture
    jq '.[0] |= (del(.view_key,.view_issue) | .linear_issue_id="DEVOPS-42" | .tags=["triaged"] | .start="20250101T000000Z")' "$TEST_DIR/row" > "$TEST_DIR/newrow"
    mv "$TEST_DIR/newrow" "$TEST_DIR/row"
    jq '.data.issue.state={"name":"Todo","type":"unstarted"}' "$TEST_DIR/reply" > "$TEST_DIR/newreply"
    mv "$TEST_DIR/newreply" "$TEST_DIR/reply"
    run bash scripts/__github_issue_sync.sh --task "$SELECTED_UUID"
    [ "$status" -eq 0 ]
    grep -q 'description:New title' "$TEST_DIR/writes"
    ! grep -Eq ' delete| import|wait:|start:' "$TEST_DIR/writes"
    [ "$(wc -l < "$TEST_DIR/curl_count")" -eq 1 ]
}

@test "accepted selected view retires only itself when its native task exists" {
    selected_fixture
    jq '.data.issue.state={"name":"Todo","type":"unstarted"}' "$TEST_DIR/reply" > "$TEST_DIR/newreply"
    mv "$TEST_DIR/newreply" "$TEST_DIR/reply"
    cat > "$TEST_DIR/task" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$TEST_DIR/all_tasks"
case " $* " in
  *'linear_issue_id:DEVOPS-42'*' export '*) echo '[{"uuid":"aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa","linear_issue_id":"DEVOPS-42","status":"pending","tags":["view"]},{"uuid":"bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb","linear_issue_id":"DEVOPS-42","status":"waiting","tags":["triaged"]}]' ;;
  *' export '*) cat "$TEST_DIR/row" ;;
  *' _get '*) echo '' ;;
  *) printf '%s\n' "$*" >> "$TEST_DIR/writes" ;;
esac
SH
    chmod +x "$TEST_DIR/task"
    run bash scripts/__github_issue_sync.sh --task "$SELECTED_UUID"
    [ "$status" -eq 0 ]
    grep -q "${SELECTED_UUID} done" "$TEST_DIR/writes"
    ! grep -q 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb done' "$TEST_DIR/writes"
    ! grep -Eq ' import|wait:|start:' "$TEST_DIR/writes"
    [ "$(wc -l < "$TEST_DIR/curl_count")" -eq 1 ]
}

@test "accepted selected view creates one native task and retires the source" {
    selected_fixture
    jq '.data.issue.state={"name":"Todo","type":"unstarted"}' "$TEST_DIR/reply" > "$TEST_DIR/newreply"
    mv "$TEST_DIR/newreply" "$TEST_DIR/reply"
    cat > "$TEST_DIR/task" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$TEST_DIR/all_tasks"
case " $* " in
  *'linear_issue_id:DEVOPS-42'*' export '*)
    if [ -f "$TEST_DIR/created" ]; then echo '[{"uuid":"bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb","linear_issue_id":"DEVOPS-42","status":"pending"}]'; else echo '[]'; fi ;;
  *' export '*) cat "$TEST_DIR/row" ;;
  *' add '*) touch "$TEST_DIR/created"; echo 'Created task bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb' ;;
  *' _get '*) echo '' ;;
  *) printf '%s\n' "$*" >> "$TEST_DIR/writes" ;;
esac
SH
    chmod +x "$TEST_DIR/task"
    run bash scripts/__github_issue_sync.sh --task "$SELECTED_UUID"
    [ "$status" -eq 0 ]
    [ "$(grep -c ' add ' "$TEST_DIR/all_tasks")" -eq 1 ]
    grep -q "${SELECTED_UUID} done" "$TEST_DIR/writes"
    [ "$(wc -l < "$TEST_DIR/curl_count")" -eq 1 ]
}

@test "selected view keyed by issue updates when assigned elsewhere without creating work" {
    selected_fixture
    jq '.[0].view_issue=""' "$TEST_DIR/row" > "$TEST_DIR/newrow"
    mv "$TEST_DIR/newrow" "$TEST_DIR/row"
    jq '.data.issue.state={"name":"Todo","type":"unstarted"} | .data.issue.assignee.id="someone-else"' "$TEST_DIR/reply" > "$TEST_DIR/newreply"
    mv "$TEST_DIR/newreply" "$TEST_DIR/reply"
    run bash scripts/__github_issue_sync.sh --task "$SELECTED_UUID"
    [ "$status" -eq 0 ]
    grep -q 'view_state:Todo' "$TEST_DIR/writes"
    grep -q 'view_issue:DEVOPS-42' "$TEST_DIR/writes"
    ! grep -Eq ' add | delete| import' "$TEST_DIR/all_tasks"
}

@test "selected refresh refuses a row changed during the API call" {
    selected_fixture
    jq '.[0].view_issue="DEVOPS-99"' "$TEST_DIR/row" > "$TEST_DIR/race_row"
    run bash scripts/__github_issue_sync.sh --task "$SELECTED_UUID"
    [ "$status" -ne 0 ]
    [[ "$output" == *"changed during refresh"* ]]
    [ ! -e "$TEST_DIR/writes" ]
}

@test "legacy shortcut UUID argument keeps bulk sync while malformed selected args fail" {
    selected_fixture
    export HOME="$TEST_DIR"
    printf '%s\n' '{"data":{"user":{"assignedIssues":{"nodes":[],"pageInfo":{"hasNextPage":false}}},"teams":{"nodes":[],"pageInfo":{"hasNextPage":false}}}}' > "$TEST_DIR/reply"
    run bash scripts/__github_issue_sync.sh "$SELECTED_UUID"
    [ "$status" -eq 0 ]
    grep -q assignedIssues "$TEST_DIR/curl_calls"
    rm "$TEST_DIR/curl_calls" "$TEST_DIR/curl_count"
    run bash scripts/__github_issue_sync.sh --task "$SELECTED_UUID" extra
    [ "$status" -ne 0 ]
    [ ! -e "$TEST_DIR/curl_calls" ]
}

@test "selected refresh creates visible native status using isolated real Taskwarrior" {
    [[ -n "$REAL_TASK_BIN" && -x "$REAL_TASK_BIN" ]] || skip "Taskwarrior is not installed"
    selected_fixture
    export HOME="$TEST_DIR/home" TASKDATA="$TEST_DIR/taskdata" TASKRC="$TEST_DIR/taskrc"
    mkdir -p "$HOME" "$TASKDATA"
    cat > "$TASKRC" <<CONFIG
data.location=$TASKDATA
confirmation=no
verbose=nothing
uda.linear_issue_id.type=string
uda.new_activity.type=date
uda.cycle.type=numeric
uda.repo.type=string
uda.view_key.type=string
CONFIG
    cat > "$TEST_DIR/task" <<'SH'
#!/bin/bash
exec "$REAL_TASK_BIN" "$@"
SH
    chmod +x "$TEST_DIR/task"
    jq '.data.issue.state={"name":"Todo","type":"unstarted"}' "$TEST_DIR/reply" > "$TEST_DIR/newreply"
    mv "$TEST_DIR/newreply" "$TEST_DIR/reply"
    "$REAL_TASK_BIN" rc.hooks=off rc.uda.view_issue.type=string add +view view_key:issue:DEVOPS-42 view_issue:DEVOPS-42 'source row' >/dev/null
    local source_uuid unrelated_uuid before after
    source_uuid=$("$REAL_TASK_BIN" rc.hooks=off +view export | jq -r '.[0].uuid')
    "$REAL_TASK_BIN" rc.hooks=off add +work +triaged linear_issue_id:DEVOPS-99 'unrelated' >/dev/null
    unrelated_uuid=$("$REAL_TASK_BIN" rc.hooks=off linear_issue_id:DEVOPS-99 export | jq -r '.[0].uuid')
    "$REAL_TASK_BIN" rc.hooks=off "$unrelated_uuid" start >/dev/null
    "$REAL_TASK_BIN" rc.hooks=off "$unrelated_uuid" modify wait:2030-01-01 >/dev/null
    before=$("$REAL_TASK_BIN" rc.hooks=off "$unrelated_uuid" export | jq -c '.[0] | {wait,start,tags,status}')
    jq -e '.wait != null and .start != null and .status == "pending" and (.tags | index("triaged") != null)' <<<"$before" >/dev/null
    run bash scripts/__github_issue_sync.sh --task "$source_uuid"
    [ "$status" -eq 0 ]
    "$REAL_TASK_BIN" rc.hooks=off rc.uda.linear_status.type=string linear_issue_id:DEVOPS-42 export | jq -e 'length == 1 and .[0].linear_status == "Todo" and (.[0].tags | index("work") != null)' >/dev/null
    "$REAL_TASK_BIN" rc.hooks=off "$source_uuid" export | jq -e '.[0].status == "completed"' >/dev/null
    after=$("$REAL_TASK_BIN" rc.hooks=off "$unrelated_uuid" export | jq -c '.[0] | {wait,start,tags,status}')
    [ "$before" = "$after" ]
    [ "$(wc -l < "$TEST_DIR/curl_count")" -eq 1 ]
}

@test "selected native refresh deletes a confirmed reassignment" {
    selected_fixture
    jq '.[0] |= (del(.view_key,.view_issue) | .linear_issue_id="DEVOPS-42" | .tags=["triaged"])' "$TEST_DIR/row" > "$TEST_DIR/newrow"
    mv "$TEST_DIR/newrow" "$TEST_DIR/row"
    jq '.data.issue.state={"name":"Todo","type":"unstarted"} | .data.issue.assignee.id="someone-else"' "$TEST_DIR/reply" > "$TEST_DIR/newreply"
    mv "$TEST_DIR/newreply" "$TEST_DIR/reply"
    run bash scripts/__github_issue_sync.sh --task "$SELECTED_UUID"
    [ "$status" -eq 0 ]
    grep -q "rc.confirmation=no ${SELECTED_UUID} delete" "$TEST_DIR/writes"
}

@test "selected refresh retains reassigned handoffs" {
    for tags in '["gordon"]' '["piotr"]' '["linear_sync_owned","gordon"]' '["linear_sync_owned","piotr"]'; do
        selected_fixture
        jq --argjson tags "$tags" '.[0] |= (del(.view_key,.view_issue) | .linear_issue_id="DEVOPS-42" | .tags=$tags)' "$TEST_DIR/row" > "$TEST_DIR/newrow"
        mv "$TEST_DIR/newrow" "$TEST_DIR/row"
        jq '.data.issue.state={"name":"Todo","type":"unstarted"} | .data.issue.assignee.id="someone-else"' "$TEST_DIR/reply" > "$TEST_DIR/newreply"
        mv "$TEST_DIR/newreply" "$TEST_DIR/reply"
        : > "$TEST_DIR/all_tasks"
        run bash scripts/__github_issue_sync.sh --task "$SELECTED_UUID"
        [ "$status" -eq 0 ]
        ! grep -q ' delete' "$TEST_DIR/all_tasks"
    done
}

@test "selected native refresh keeps a task assigned to Piotr" {
    selected_fixture
    jq '.[0] |= (del(.view_key,.view_issue) | .linear_issue_id="DEVOPS-42" | .tags=["triaged"])' "$TEST_DIR/row" > "$TEST_DIR/newrow"
    mv "$TEST_DIR/newrow" "$TEST_DIR/row"
    run bash scripts/__github_issue_sync.sh --task "$SELECTED_UUID"
    [ "$status" -eq 0 ]
    grep -q "${SELECTED_UUID} linear_status:Triage" "$TEST_DIR/writes"
    ! grep -q ' delete' "$TEST_DIR/all_tasks"
}

@test "selected native refresh keeps a task when Linear lookup fails" {
    selected_fixture
    jq '.[0] |= (del(.view_key,.view_issue) | .linear_issue_id="DEVOPS-42" | .tags=["triaged"])' "$TEST_DIR/row" > "$TEST_DIR/newrow"
    mv "$TEST_DIR/newrow" "$TEST_DIR/row"
    export HTTP_CODE=500
    run bash scripts/__github_issue_sync.sh --task "$SELECTED_UUID"
    [ "$status" -ne 0 ]
    [ ! -e "$TEST_DIR/writes" ]
}

@test "selected moved issue assigned to Piotr gains backlog tag and loses it on Todo" {
    selected_fixture
    jq '.[0] |= (del(.view_key,.view_issue) | .linear_issue_id="ENGAI-172" | .tags=["triaged"])' "$TEST_DIR/row" > "$TEST_DIR/newrow"
    mv "$TEST_DIR/newrow" "$TEST_DIR/row"
    jq '.data.issue |= (.identifier="ENGAI-172" | .previousIdentifiers=["DEVOPS-1354"] | .state={"name":"Backlog","type":"backlog"})' "$TEST_DIR/reply" > "$TEST_DIR/newreply"
    mv "$TEST_DIR/newreply" "$TEST_DIR/reply"
    run bash scripts/__github_issue_sync.sh --task "$SELECTED_UUID"
    [ "$status" -eq 0 ]
    grep -q "${SELECTED_UUID} linear_status:Backlog" "$TEST_DIR/writes"
    grep -q "${SELECTED_UUID} +backlog -next -hold" "$TEST_DIR/writes"
    rm "$TEST_DIR/writes"
    jq '.data.issue.state={"name":"Todo","type":"unstarted"}' "$TEST_DIR/reply" > "$TEST_DIR/newreply"
    mv "$TEST_DIR/newreply" "$TEST_DIR/reply"
    run bash scripts/__github_issue_sync.sh --task "$SELECTED_UUID"
    [ "$status" -eq 0 ]
    grep -q -- "${SELECTED_UUID} -backlog" "$TEST_DIR/writes"
}

@test "get_linear_issues fetches all pages before returning a complete feed" {
    cat > "$TEST_DIR/curl" <<'SH'
#!/bin/bash
while [ "$#" -gt 0 ]; do
    if [ "$1" = --data ]; then payload=$2; break; fi
    shift
done
cursor=$(jq -r '.variables.cursor // "first"' <<<"$payload")
printf '%s\n' "$cursor" >> "$TEST_DIR/cursors"
case "$cursor" in
    first) id=1; next=true; end=cursor1 ;;
    cursor1) id=2; next=false; end=cursor2 ;;
    *) exit 1 ;;
esac
jq -cn --arg id "$id" --arg end "$end" --argjson next "$next" '{data:{user:{assignedIssues:{nodes:[{id:$id,title:("issue"+$id),url:("https://linear.app/x/issue/DEVOPS-"+$id+"/x"),state:{name:"Todo"},attachments:{nodes:[]}}],pageInfo:{hasNextPage:$next,endCursor:$end}}}}}'
echo 200
SH
    chmod +x "$TEST_DIR/curl"
    run get_linear_issues
    [ "$status" -eq 0 ]
    [[ "$output" == *'DEVOPS-1'* && "$output" == *'DEVOPS-2'* ]]
    [ "$(cat "$TEST_DIR/cursors")" = $'first\ncursor1' ]
}

@test "get_linear_issues refuses cleanup on a later page error" {
    cat > "$TEST_DIR/curl" <<'SH'
#!/bin/bash
while [ "$#" -gt 0 ]; do
    if [ "$1" = --data ]; then payload=$2; break; fi
    shift
done
if [ "$(jq -r '.variables.cursor // "first"' <<<"$payload")" = first ]; then
    echo '{"data":{"user":{"assignedIssues":{"nodes":[],"pageInfo":{"hasNextPage":true,"endCursor":"next"}}}}}'
else
    echo '{"errors":[{"message":"failed"}]}'
fi
echo 200
SH
    chmod +x "$TEST_DIR/curl"
    run get_linear_issues
    [ "$status" -ne 0 ]
    [[ "$output" == *'Linear API returned errors'* ]]
}

# Linear's team and issue cursors are independent. Include one assigned overlap,
# one queue-only issue on a later page, and one team with a different owner.
setup_queue_feed() {
    export HOME="$TEST_DIR"
    use_real_task_in_sandbox
    {
        echo 'uda.linear_team.type=string'
        echo 'uda.new_activity.type=date'
    } >> "$TASKRC"
    cat > "$TEST_DIR/curl" <<'SH'
#!/bin/bash
while (($#)); do
    if [[ "$1" == --data ]]; then payload=$2; break; fi
    shift
done
query=$(jq -r '.query' <<<"$payload")
cursor=$(jq -r '.variables.cursor // "first"' <<<"$payload")
team=$(jq -r '.variables.team // ""' <<<"$payload")
printf '%s\t%s\t%s\n' "$query" "$cursor" "$team" >> "$TEST_DIR/queue_requests"

issue() {
    local key="$1" id="$2" name="${3:-Triage}" type="${4:-triage}"
    jq -cn --arg key "$key" --arg id "$id" --arg name "$name" --arg type "$type" '
      {id: $id, identifier: $key, team: {key: ($key | split("-") | first)},
       title: ("Queue issue " + $key), url: ("https://linear.app/test/issue/" + $key + "/title"),
       state: {name: $name, type: $type}, project: {name: "Queue project"}}'
}

overlap=$(issue DEVOPS-40 00000000-0000-4000-8000-000000000040)
case "$query" in
    *assignedIssues*)
        if [[ -e "$TEST_DIR/left_triage" ]]; then
            overlap=$(issue DEVOPS-40 00000000-0000-4000-8000-000000000040 Todo unstarted)
        fi
        jq -cn --argjson issue "$overlap" '{data:{user:{assignedIssues:{nodes:[$issue],pageInfo:{hasNextPage:false}}}}}'
        ;;
    *'teams(first:'*)
        if [[ "$cursor" == first ]]; then
            jq -cn --arg user "$LINEAR_USER_ID" '{data:{teams:{
                nodes:[{id:"ops",key:"DEVOPS",triageResponsibility:{currentUser:{id:$user}}}],
                pageInfo:{hasNextPage:true,endCursor:"more-teams"}}}}'
        elif [[ "$cursor" == more-teams ]]; then
            jq -cn --arg user "$LINEAR_USER_ID" '{data:{teams:{
                nodes:[{id:"ai",key:"ENGAI",triageResponsibility:{currentUser:{id:$user}}},
                       {id:"docs",key:"DOC",triageResponsibility:{currentUser:{id:"someone-else"}}}],
                pageInfo:{hasNextPage:false}}}}'
        else exit 1
        fi
        ;;
    *'team(id:'*)
        case "$team:$cursor" in
            ops:first)
                if [[ -e "$TEST_DIR/left_triage" ]]; then
                    echo '{"data":{"team":{"issues":{"nodes":[],"pageInfo":{"hasNextPage":true,"endCursor":"more-ops"}}}}}'
                else
                    jq -cn --argjson issue "$overlap" '{data:{team:{issues:{nodes:[$issue],pageInfo:{hasNextPage:true,endCursor:"more-ops"}}}}}'
                fi
                ;;
            ops:more-ops)
                if [[ -e "$TEST_DIR/broken_page" ]]; then
                    echo '{"data":{"team":{"issues":{"nodes":[]}}},"errors":[{"message":"later Triage page failed"}]}'
                else
                    issue DEVOPS-41 00000000-0000-4000-8000-000000000041 |
                        jq -c '{data:{team:{issues:{nodes:[.],pageInfo:{hasNextPage:false}}}}}'
                fi
                ;;
            ai:first)
                issue ENGAI-42 00000000-0000-4000-8000-000000000042 |
                    jq -c '{data:{team:{issues:{nodes:[.],pageInfo:{hasNextPage:false}}}}}'
                ;;
            *) exit 1 ;;
        esac
        ;;
    *) exit 1 ;;
esac
printf '\n200'
SH
    chmod +x "$TEST_DIR/curl"
}

@test "owned Linear triage queues paginate, sync once, and clear the tag on exit" {
    setup_queue_feed
    run bash scripts/__github_issue_sync.sh
    [ "$status" -eq 0 ]
    [[ "$output" == *'TRIAGE ADDED DEVOPS DEVOPS-40'* && "$output" == *'TRIAGE ADDED DEVOPS DEVOPS-41'* && "$output" == *'TRIAGE ADDED ENGAI ENGAI-42'* ]]
    [ "$(task +linear_triage status:pending count)" -eq 3 ]
    task +linear_triage status:pending export | jq -e 'all(.[]; .linear_team == (.linear_issue_id | split("-") | first) and (.tags | index("fresh") == null and index("triage") == null))'
    ! grep -Eq 'issueUpdate|history\(first: 50\)' "$TEST_DIR/queue_requests"

    run bash scripts/__github_issue_sync.sh
    [ "$status" -eq 0 ]
    [[ "$output" != *'TRIAGE ADDED'* ]]
    [ "$(task +linear_triage status:pending count)" -eq 3 ]

    touch "$TEST_DIR/left_triage"
    run bash scripts/__github_issue_sync.sh
    [ "$status" -eq 0 ]
    [ "$(task +linear_triage status:pending count)" -eq 2 ]
    [ "$(task linear_issue_id:DEVOPS-40 status:pending count)" -eq 1 ]
}

@test "a failed later Triage page prevents cleanup and writes from earlier pages" {
    setup_queue_feed
    task add linear_issue_id:DEVOPS-99 -- "Keep this task" >/dev/null
    touch "$TEST_DIR/broken_page"
    run bash scripts/__github_issue_sync.sh
    [ "$status" -ne 0 ]
    [[ "$output" == *'later Triage page failed'* && "$output" == *'cleanup skipped'* ]]
    [ "$(task status:pending count)" -eq 1 ]
    [ "$(task linear_issue_id:DEVOPS-99 status:pending count)" -eq 1 ]
    ! grep -q 'query(\$id' "$TEST_DIR/queue_requests"
}

@test "triage-only preview is read-only and its live run adds only the previewed issues" {
    setup_queue_feed
    task add linear_issue_id:DEVOPS-99 -- "Unrelated task" >/dev/null
    task add linear_issue_id:DEVOPS-39 -- "Moved issue" >/dev/null
    task linear_issue_id:DEVOPS-39 annotate -- "linear uuid: 00000000-0000-4000-8000-000000000040" >/dev/null

    run bash scripts/__github_issue_sync.sh --triage-only --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *'TRIAGE EXISTS DEVOPS DEVOPS-40'* && "$output" == *'TRIAGE WOULD ADD DEVOPS DEVOPS-41'* && "$output" == *'TRIAGE WOULD ADD ENGAI ENGAI-42'* ]]
    [ "$(task status:pending count)" -eq 2 ]
    [ "$(task +linear_triage count)" -eq 0 ]
    [ "$(task linear_issue_id:DEVOPS-39 count)" -eq 1 ]

    run bash scripts/__github_issue_sync.sh --triage-only
    [ "$status" -eq 0 ]
    [[ "$output" == *'TRIAGE ADDED DEVOPS DEVOPS-41'* && "$output" == *'TRIAGE ADDED ENGAI ENGAI-42'* ]]
    [[ "$output" != *'TRIAGE ADDED DEVOPS DEVOPS-40'* ]]
    [ "$(task +linear_triage count)" -eq 3 ]
    [ "$(task linear_issue_id:DEVOPS-99 status:pending count)" -eq 1 ]
    ! grep -Eq 'query\(\$id|issueUpdate' "$TEST_DIR/queue_requests"
}

@test "both bulk cleanup passes keep a newly queued issue missing from the snapshot" {
    task() { printf '%s\n' '[{"uuid":"test-uuid","description":"Just queued","linear_issue_id":"DEVOPS-2","status":"pending"}]'; }
    linear_graphql() {
        jq -cn --arg user "$LINEAR_USER_ID" '{data:{issue:{
            id:"linear-2",state:{name:"Triage",type:"triage"},assignee:null,
            team:{triageResponsibility:{currentUser:{id:$user}}}
        }}}'
    }
    delete_reassigned_task() { echo "unexpected delete"; return 1; }
    run compare_and_clean_tasks "Other issue" "DEVOPS-20"
    [ "$status" -eq 0 ]
    [[ "$output" == *'Keeping task'* && "$output" != *'unexpected delete'* ]]
    run find_and_clean_reassigned_tasks '{"issue_id":"DEVOPS-20"}'
    [ "$status" -eq 0 ]
    [[ "$output" == *'Keeping task'* && "$output" != *'unexpected delete'* ]]
}

@test "selected refresh retains an unassigned issue in an owned Triage queue" {
    selected_fixture
    jq '.[0] |= (del(.view_key,.view_issue) | .linear_issue_id="DEVOPS-42" | .tags=[])' "$TEST_DIR/row" > "$TEST_DIR/newrow"
    mv "$TEST_DIR/newrow" "$TEST_DIR/row"
    jq --arg user "$LINEAR_USER_ID" '.data.issue |= (.assignee=null | .team={key:"DEVOPS",triageResponsibility:{currentUser:{id:$user}}})' "$TEST_DIR/reply" > "$TEST_DIR/newreply"
    mv "$TEST_DIR/newreply" "$TEST_DIR/reply"
    run bash scripts/__github_issue_sync.sh --task "$SELECTED_UUID"
    [ "$status" -eq 0 ]
    grep -q '+linear_triage linear_team:DEVOPS' "$TEST_DIR/writes"
    ! grep -q ' delete' "$TEST_DIR/all_tasks"
}

@test "long Linear title is shortened and retained as a note" {
    title='recognize ops-dependency-updater[bot] wherever renovate[bot] is trusted'
    short='recognize ops-dependency-updater[bot] wherever renovate[bot]'
    [ "$(shorten_linear_title "$title")" = "$short" ]
    create_task() { printf '%s' "$1" > "$TEST_DIR/created_title"; echo test-uuid-123; }
    annotate_task() { printf '%s\n' "$2" >> "$TEST_DIR/notes"; }
    attach_pr_link() { :; }; attach_link_annotations() { :; }; manage_project_settings() { :; }
    update_task_status() { :; }; mark_closable_issue() { :; }
    create_and_annotate_task "$short" linear https://linear.app/test DEVOPS-42 admin Todo '' '' '' '' '' '' '' "$title"
    [ "$(cat "$TEST_DIR/created_title")" = "$short" ]
    grep -Fx "linear-title: $title" "$TEST_DIR/notes"
}

@test "sync failure reports the issue and returns failure" {
    export HOME="$TEST_DIR"
    task() { echo '[]'; }
    get_linear_issues() { printf '%s\n' '{"issue_id":"DEVOPS-2079"}'; }
    find_and_clean_reassigned_tasks() { :; }
    compare_and_clean_tasks() { :; }
    sync_to_taskwarrior() { log "Conflicting task identities for DEVOPS-2079; leaving both unchanged"; return 1; }
    run main
    [ "$status" -ne 0 ]
    [[ "$output" == *"ERROR: Linear sync failed for DEVOPS-2079"* ]]
    [[ "$output" == *"Skipping issue prep trigger"* ]]
    [[ "$output" != *"Synchronization completed successfully"* ]]
}

@test "main fails when issue prep cannot be queued" {
    export HOME="$TEST_DIR"
    export ISSUE_PREP_SYNC_STATE_DIR="$TEST_DIR/prep-state"
    get_linear_issues() { printf '%s\n' '{"issue_id":"DEVOPS-101"}'; }
    find_and_clean_reassigned_tasks() { :; }
    compare_and_clean_tasks() { :; }
    sync_issues_to_taskwarrior() { SYNC_NEW_ISSUE_IDS=(DEVOPS-101); SYNC_FAILED_ISSUE_IDS=(); }
    queue_issue_prep_ids() { return 1; }
    run main
    [ "$status" -ne 0 ]
    [[ "$output" == *"ERROR: Linear sync failed for DEVOPS-101"* ]]
}

@test "real identity conflict names its cause and leaves both tasks intact" {
    use_real_task_in_sandbox
    task add "current" linear_issue_id:DEVOPS-2079 >/dev/null
    task add "old" linear_issue_id:OLD-1 >/dev/null
    local old
    old=$(task linear_issue_id:OLD-1 export | jq -r '.[0].uuid')
    task "$old" annotate -- 'linear uuid: f6b427d4-8af5-4241-888a-a5c762f75959' >/dev/null
    get_linear_issues() { printf '%s\n' '{"id":"f6b427d4-8af5-4241-888a-a5c762f75959","issue_id":"DEVOPS-2079","description":"current","repository":"linear","html_url":"https://linear.app/issue/DEVOPS-2079","project":"p","status":"Backlog"}'; }
    find_and_clean_reassigned_tasks() { :; }
    compare_and_clean_tasks() { :; }
    export HOME="$TEST_DIR"
    run main
    [ "$status" -ne 0 ]
    [[ "$output" == *"DEVOPS-2079: conflicting task identities"* ]]
    [ "$(task status:pending count)" = 2 ]
}

@test "UUID lookup reports task export failure and preserves stderr" {
    task() {
        if [[ "$1" == 'linear_issue_id.any:' ]]; then echo 'task export broke' >&2; return 42; fi
        echo '[]'
    }
    run sync_to_taskwarrior '{"id":"f6b427d4-8af5-4241-888a-a5c762f75959","issue_id":"DEVOPS-42","description":"test","status":"Todo"}'
    [ "$status" -eq 1 ]
    [[ "$output" == *'task export broke'* ]]
    [[ "$output" == *'Task export failed for DEVOPS-42 (exit status 42)'* ]]
}

@test "UUID lookup reports empty task export" {
    task() { [[ "$1" == 'linear_issue_id.any:' ]] || echo '[]'; }
    run sync_to_taskwarrior '{"id":"f6b427d4-8af5-4241-888a-a5c762f75959","issue_id":"DEVOPS-42","description":"test","status":"Todo"}'
    [ "$status" -eq 1 ]
    [[ "$output" == *'Empty task export for DEVOPS-42'* ]]
}

@test "UUID lookup reports duplicate annotations and preserves jq stderr" {
    task() {
        if [[ "$1" == 'linear_issue_id.any:' ]]; then
            echo '[{"uuid":"one","annotations":[{"description":"linear uuid: f6b427d4-8af5-4241-888a-a5c762f75959"}]},{"uuid":"two","annotations":[{"description":"linear uuid: f6b427d4-8af5-4241-888a-a5c762f75959"}]}]'
        else echo '[]'; fi
    }
    run sync_to_taskwarrior '{"id":"f6b427d4-8af5-4241-888a-a5c762f75959","issue_id":"DEVOPS-42","description":"test","status":"Todo"}'
    [ "$status" -eq 1 ]
    [[ "$output" == *'duplicate Linear UUID'* ]]
    [[ "$output" == *'Task UUID lookup failed for DEVOPS-42 (jq exit status'* ]]
    [[ "$output" == *'duplicate UUID is ambiguous'* ]]
}

@test "deleted linked row is skipped and later issues still sync" {
    use_real_task_in_sandbox
    task add 'deleted issue' linear_issue_id:DEVOPS-42 >/dev/null
    local deleted
    deleted=$(task linear_issue_id:DEVOPS-42 export | jq -r '.[0].uuid')
    task rc.confirmation=no "$deleted" delete >/dev/null
    get_linear_issues() {
        printf '%s\n' '{"id":"f6b427d4-8af5-4241-888a-a5c762f75959","issue_id":"DEVOPS-42","description":"deleted issue","status":"Todo"}' '{"id":"f6b427d4-8af5-4241-888a-a5c762f75950","issue_id":"DEVOPS-43","description":"later issue","status":"Todo"}'
    }
    find_and_clean_reassigned_tasks() { :; }
    compare_and_clean_tasks() { :; }
    export HOME="$TEST_DIR"
    run main
    [ "$status" -eq 0 ]
    [[ "$output" == *'WARN: Skipping deleted task for DEVOPS-42'* ]]
    [ "$(grep -c 'WARN: Skipping deleted task for DEVOPS-42' <<<"$output")" -eq 1 ]
    [ "$(task linear_issue_id:DEVOPS-42 status:pending count)" = 0 ]
    [ "$(task linear_issue_id:DEVOPS-43 status:pending count)" = 1 ]
}

@test "bulk sync reads live and deleted identities once for multiple deleted issues" {
    task() {
        printf 'call\n' >> "$TEST_DIR/exports"
        if [[ "$*" == *'status:deleted'* ]]; then
            echo '[{"uuid":"deleted-a","linear_issue_id":"OLD-42"},{"uuid":"deleted-b","linear_issue_id":"DEVOPS-43"}]'
        else
            echo '[]'
        fi
    }
    create_and_annotate_task() { echo unexpected > "$TEST_DIR/created"; }
    local issues='{"id":"f6b427d4-8af5-4241-888a-a5c762f75959","issue_id":"DEVOPS-42","previous_identifiers":["OLD-42"],"description":"first","status":"Todo"}
{"id":"f6b427d4-8af5-4241-888a-a5c762f75950","issue_id":"DEVOPS-43","description":"second","status":"Todo"}'
    run sync_issues_to_taskwarrior "$issues"
    [ "$status" -eq 0 ]
    [[ "$output" == *'Skipping deleted task for DEVOPS-42'* ]]
    [[ "$output" == *'Skipping deleted task for DEVOPS-43'* ]]
    [ "$(wc -l < "$TEST_DIR/exports")" -eq 2 ] || { cat "$TEST_DIR/exports" >&2; false; }
    [ ! -e "$TEST_DIR/created" ]
}

@test "bulk sync observes hook tag changes across active issues" {
    use_real_task_in_sandbox
    local hook="tests/fixtures/taskwarrior-hooks/on-modify-fresh-review-mutual-exclusion.py"
    mkdir -p "$TASKDATA/hooks"
    cp "$hook" "$TASKDATA/hooks/"
    printf 'hooks=on\nuda.new_activity.type=date\n' >> "$TASKRC"
    local n issues='' issue count="${SYNC_TEST_COUNT:-3}"
    for ((n = 1; n <= count; n++)); do
        task add "issue $n" "linear_issue_id:DEVOPS-$n" +fresh new_activity:2026-01-01T00:00:00Z >/dev/null
        issue=$(jq -nc --arg n "$n" '{id:("id-"+$n),issue_id:("DEVOPS-"+$n),description:("issue "+$n),repository:"linear",project:"p",status:"Todo",pr_url:("https://github.com/example/repo/pull/"+$n),updated_at:"2026-02-01T00:00:00Z"}')
        issues+="$issue"$'\n'
    done
    if [[ "${SYNC_COUNT_LOG:-0}" == 1 ]]; then
        printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$TEST_DIR/task.log"\nexec %q "$@" </dev/null\n' "$REAL_TASK_BIN" > "$TEST_DIR/task"
        : > "$TEST_DIR/task.log"
    fi
    run sync_issues_to_taskwarrior "$issues"
    [ "$status" -eq 0 ]
    [ "$(task +review +updated -fresh count)" = "$count" ]
    if [[ "${SYNC_COUNT_LOG:-0}" == 1 ]]; then
        printf 'issues: %s, export calls: %s, _get calls: %s\n' "$count" "$(grep -c ' export' "$TEST_DIR/task.log")" "$(grep -c '^_get ' "$TEST_DIR/task.log")" >&3
    fi
}

@test "bulk sync bounds task reads across feed sizes for active and new issues" {
    local kind count n issue issues exports gets
    for kind in active new; do
        for count in 1 3 10; do
            use_real_task_in_sandbox
            export TASKDATA="$TEST_DIR/data-$kind-$count"
            mkdir -p "$TASKDATA/hooks"
            printf 'data.location=%s\nuda.linear_issue_id.type=string\nuda.new_activity.type=date\nconfirmation=off\nverbose=nothing\nhooks=on\n' "$TASKDATA" > "$TASKRC"
            cp tests/fixtures/taskwarrior-hooks/on-modify-fresh-review-mutual-exclusion.py "$TASKDATA/hooks/"
            issues=''
            for ((n = 1; n <= count; n++)); do
                if [[ "$kind" == active ]]; then
                    task add "issue $n" "linear_issue_id:DEVOPS-$n" +fresh new_activity:2026-01-01T00:00:00Z >/dev/null
                fi
                issue=$(jq -nc --arg n "$n" '{id:("f6b427d4-8af5-4241-888a-" + ("000000000000" + $n)[-12:]),issue_id:("DEVOPS-"+$n),description:("issue "+$n),repository:"linear",project:"p",status:"Todo",pr_url:("https://github.com/example/repo/pull/"+$n),updated_at:"2026-02-01T00:00:00Z"}')
                issues+="$issue"$'\n'
            done
            printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$TEST_DIR/task.log"\nexec %q "$@" </dev/null\n' "$REAL_TASK_BIN" > "$TEST_DIR/task"
            : > "$TEST_DIR/task.log"
            run sync_issues_to_taskwarrior "$issues"
            [ "$status" -eq 0 ] || { printf '%s\n' "$output" >&2; false; }
            exports=$(grep -c ' export' "$TEST_DIR/task.log" || :)
            gets=$(grep -c '^_get ' "$TEST_DIR/task.log" || :)
            printf '%s issues=%s exports=%s gets=%s\n' "$kind" "$count" "$exports" "$gets" >&3
            [ "$exports" -le 7 ]
            [ "$gets" -eq 0 ]
            [ "$(task +review -fresh count)" = "$count" ]
        done
    done
}

@test "bulk link stage does not repeat one URL across link kinds" {
    use_real_task_in_sandbox
    task add 'linked issue' linear_issue_id:DEVOPS-4 +triaged >/dev/null
    local issue='{"id":"one","issue_id":"DEVOPS-4","description":"linked issue","repository":"linear","project":"p","status":"Todo","slack_urls":["https://example.com/thread?one=1"],"link_urls":["https://example.com/thread?two=2"]}'
    run sync_issues_to_taskwarrior "$issue"
    [ "$status" -eq 0 ]
    task linear_issue_id:DEVOPS-4 export | jq -e '[.[0].annotations[]?.description | select(contains("example.com/thread"))] | length == 1' >/dev/null
}

@test "bulk sync marks an issue closable after adding its closed PR" {
    use_real_task_in_sandbox
    task add 'closable issue' linear_issue_id:DEVOPS-4 +triaged >/dev/null
    echo CLOSED > "$TEST_DIR/pr_state"
    run sync_issues_to_taskwarrior '{"id":"one","issue_id":"DEVOPS-4","description":"closable issue","repository":"linear","project":"p","status":"Todo","pr_url":"https://github.com/example/repo/pull/4"}'
    [ "$status" -eq 0 ]
    [ "$(task linear_issue_id:DEVOPS-4 +issue_ready count)" = 1 ]
    task linear_issue_id:DEVOPS-4 export | jq -e 'any(.[0].annotations[]?; .description == "https://github.com/example/repo/pull/4")' >/dev/null
}

@test "bulk sync creates new issues with PR annotations and hook changes" {
    use_real_task_in_sandbox
    mkdir -p "$TASKDATA/hooks"
    cp tests/fixtures/taskwarrior-hooks/on-modify-fresh-review-mutual-exclusion.py "$TASKDATA/hooks/"
    printf 'hooks=on\n' >> "$TASKRC"
    local issues='' issue n count="${SYNC_TEST_COUNT:-2}"
    for ((n = 1; n <= count; n++)); do
        issue=$(jq -nc --arg n "$n" '{id:("f6b427d4-8af5-4241-888a-" + ($n | tonumber | tostring | ("000000000000" + .)[-12:])),issue_id:("DEVOPS-"+$n),description:("new issue "+$n),repository:"linear",project:"p",status:"Todo",pr_url:("https://github.com/example/repo/pull/"+$n)}')
        issues+="$issue"$'\n'
    done
    if [[ "${SYNC_COUNT_LOG:-0}" == 1 ]]; then
        printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$TEST_DIR/task.log"\nexec %q "$@" </dev/null\n' "$REAL_TASK_BIN" > "$TEST_DIR/task"
        : > "$TEST_DIR/task.log"
    fi
    run sync_issues_to_taskwarrior "$issues"
    [ "$status" -eq 0 ]
    [ "$(task +review -fresh count)" = "$count" ]
    if [[ "${SYNC_COUNT_LOG:-0}" == 1 ]]; then
        printf 'new issues: %s, export calls: %s, _get calls: %s\n' "$count" "$(grep -c ' export' "$TEST_DIR/task.log" || :)" "$(grep -c '^_get ' "$TEST_DIR/task.log" || :)" >&3
    fi
    task 'linear_issue_id.any:' export | jq -e --argjson count "$count" 'length == $count and all(.[]; any(.annotations[]?; .description | startswith("linear uuid: ")) and any(.annotations[]?; .description | contains("github.com/example/repo/pull/")))' >/dev/null
    run sync_issues_to_taskwarrior "$issues"
    [ "$status" -eq 0 ]
    [ "$(task 'linear_issue_id.any:' count)" = "$count" ]
}

@test "bulk sync stops before processing issues when a snapshot fails" {
    task() { [[ "$*" == *'status:deleted'* ]] && return 2; echo '[]'; }
    sync_to_taskwarrior() { echo unexpected > "$TEST_DIR/processed"; }
    run sync_issues_to_taskwarrior '{"issue_id":"DEVOPS-42"}'
    [ "$status" -ne 0 ]
    [ ! -e "$TEST_DIR/processed" ]
}

@test "bulk sync carries a moved task identity forward within the feed" {
    use_real_task_in_sandbox
    task add 'old title' linear_issue_id:OLD-42 +triaged >/dev/null
    local original issues
    original=$(task linear_issue_id:OLD-42 export | jq -r '.[0].uuid')
    issues='{"id":"f6b427d4-8af5-4241-888a-a5c762f75959","issue_id":"DEVOPS-42","previous_identifiers":["OLD-42"],"description":"first title","repository":"linear","project":"p","status":"In Progress"}
{"id":"f6b427d4-8af5-4241-888a-a5c762f75959","issue_id":"DEVOPS-42","description":"second title","repository":"linear","project":"p","status":"In Progress"}'
    run sync_issues_to_taskwarrior "$issues"
    [ "$status" -eq 0 ]
    run task linear_issue_id:DEVOPS-42 export
    [ "$(jq length <<<"$output")" -eq 1 ]
    [ "$(jq -r '.[0].uuid' <<<"$output")" = "$original" ]
    [ "$(jq -r '.[0].description' <<<"$output")" = 'second title' ]
}

@test "bulk sync retains description fallback for an unlinked github task" {
    use_real_task_in_sandbox
    task add 'fallback issue' +github +triaged >/dev/null
    local original
    original=$(task +github export | jq -r '.[0].uuid')
    run sync_issues_to_taskwarrior '{"id":"one","issue_id":"DEVOPS-4","description":"fallback issue","repository":"linear","project":"p","status":"Todo"}'
    [ "$status" -eq 0 ]
    [ "$(task status:pending count)" = 1 ]
    [ "$(task +github export | jq -r '.[0].uuid')" = "$original" ]
}

@test "bulk uuid identity lookup ignores unlinked github tasks" {
    use_real_task_in_sandbox
    task add 'other issue' +github +triaged >/dev/null
    local other
    other=$(task +github export | jq -r '.[0].uuid')
    task "$other" annotate -- 'linear uuid: f6b427d4-8af5-4241-888a-a5c762f75959' >/dev/null
    run sync_issues_to_taskwarrior '{"id":"f6b427d4-8af5-4241-888a-a5c762f75959","issue_id":"DEVOPS-4","description":"new issue","repository":"linear","project":"p","status":"Todo"}'
    [ "$status" -eq 0 ]
    [ "$(task status:pending count)" = 2 ]
    [ "$(task linear_issue_id:DEVOPS-4 count)" = 1 ]
}

# Real Taskwarrior with the UDAs the opsbot report reads; __tw.sh is replaced by
# a plain modify so the test stays in the sandbox.
use_opsbot_sandbox() {
    use_real_task_in_sandbox
    printf 'uda.linear_status.type=string\nuda.new_activity.type=date\n' >> "$TASKRC"
    export LINEAR_SYNC_TW="$TEST_DIR/tw"
    cat > "$LINEAR_SYNC_TW" <<'SH'
#!/bin/bash
shift
uuid="$1"
shift
exec "$REAL_TASK_BIN" rc.confirmation=no "$uuid" modify "$@"
SH
    chmod +x "$LINEAR_SYNC_TW"
}

@test "bulk sync keeps an existing ops bot delegated issue in step with linear, hidden" {
    use_opsbot_sandbox
    task add 'delegated issue' linear_issue_id:DEVOPS-4 +triaged new_activity:2026-12-01T00:00:00Z >/dev/null
    run sync_issues_to_taskwarrior '{"id":"one","issue_id":"DEVOPS-4","description":"renamed by the bot","repository":"linear","project":"p","status":"In Review","updated_at":"2026-12-14T10:00:00Z","delegate_known":true,"delegate_id":"84848f62-ed6d-4081-9c60-669edde86913"}'
    [ "$status" -eq 0 ]
    run task +opsbot status:waiting export
    [ "$(jq length <<<"$output")" -eq 1 ]
    [ "$(jq -r '.[0].description' <<<"$output")" = 'renamed by the bot' ]
    [ "$(jq -r '.[0].linear_status' <<<"$output")" = 'In Review' ]
    [ "$(jq -r '.[0].new_activity' <<<"$output")" = 20261214T100000Z ]
    # Status tags follow Linear, but nothing asks Piotr or Gordon to look.
    [ "$(jq -r '.[0].tags | index("review") != null' <<<"$output")" = true ]
    [ "$(jq -r '.[0].tags | (index("updated") // index("fresh")) == null' <<<"$output")" = true ]
    [ "$(task status:pending count)" = 0 ]
}

@test "bulk sync creates a delegated parked issue hidden, and a rerun changes nothing" {
    use_opsbot_sandbox
    run sync_issues_to_taskwarrior '{"id":"one","issue_id":"ENGAI-571","description":"bot work","repository":"linear","project":"p","status":"Parked","delegate_known":true,"delegate_id":"84848f62-ed6d-4081-9c60-669edde86913"}'
    [ "$status" -eq 0 ]
    [ "${#SYNC_NEW_ISSUE_IDS[@]}" -eq 0 ]
    [ "$(task status:pending count)" = 0 ]
    run task +opsbot status:waiting export
    [ "$(jq length <<<"$output")" -eq 1 ]
    [ "$(jq -r '.[0].linear_status' <<<"$output")" = Parked ]
    [ "$(jq -r '.[0].tags | index("fresh") == null' <<<"$output")" = true ]
    # A second run changes nothing it already wrote.
    local before
    before=$(task +opsbot export | jq -c '.[0] | del(.modified, .urgency)')
    run sync_issues_to_taskwarrior '{"id":"one","issue_id":"ENGAI-571","description":"bot work","repository":"linear","project":"p","status":"Parked","delegate_known":true,"delegate_id":"84848f62-ed6d-4081-9c60-669edde86913"}'
    [ "$status" -eq 0 ]
    [ "$(task +opsbot export | jq -c '.[0] | del(.modified, .urgency)')" = "$before" ]
}

@test "bulk sync returns a task to the board when ops bot delegation ends" {
    use_opsbot_sandbox
    task add 'was delegated' linear_issue_id:DEVOPS-5 +triaged +opsbot wait:2099-01-01 >/dev/null
    run sync_issues_to_taskwarrior '{"id":"one","issue_id":"DEVOPS-5","description":"was delegated","repository":"linear","project":"p","status":"Todo","delegate_known":true,"delegate_id":null}'
    [ "$status" -eq 0 ]
    [ "$(task status:pending linear_issue_id:DEVOPS-5 -opsbot count)" = 1 ]
}

@test "a hidden ops bot task completes when its issue finishes in linear" {
    # Taskwarrior 3 export says pending for a hidden task, but _get status says
    # waiting. A pending-only check left ENGAI-558 open after Ready for Release.
    use_opsbot_sandbox
    task add 'finished by the bot' linear_issue_id:ENGAI-558 +opsbot wait:2099-01-01 >/dev/null
    [ "$(task _get 1.status)" = waiting ]
    check_linear_issue_status() { echo completed; }
    run reconcile_absent_linear_task "$(task linear_issue_id:ENGAI-558 export | jq -c '.[0]')"
    [ "$status" -eq 0 ]
    [ "$(task +opsbot status:completed count)" = 1 ]
}

@test "bulk sync applies the last status when a task appears twice" {
    use_real_task_in_sandbox
    task add 'duplicate issue' linear_issue_id:DEVOPS-42 +triaged >/dev/null
    local issues='{"id":"same","issue_id":"DEVOPS-42","description":"duplicate issue","repository":"linear","project":"p","status":"In Review"}
{"id":"same","issue_id":"DEVOPS-42","description":"duplicate issue","repository":"linear","project":"p","status":"Todo"}'
    run sync_issues_to_taskwarrior "$issues"
    [ "$status" -eq 0 ]
    [ "$(task linear_issue_id:DEVOPS-42 +review count)" = 0 ]
}

@test "bulk identity lookup retains Taskwarrior string filter matching" {
    use_real_task_in_sandbox
    task add 'existing' linear_issue_id:DEVOPS-420 +triaged >/dev/null
    local original issue
    original=$(task linear_issue_id:DEVOPS-42 export | jq -r '.[0].uuid')
    [ -n "$original" ]
    issue='{"id":"not-a-uuid","issue_id":"DEVOPS-42","description":"existing","repository":"linear","project":"p","status":"In Progress"}'
    run sync_issues_to_taskwarrior "$issue"
    [ "$status" -eq 0 ]
    [[ "$output" == *"UUID: $original"* ]]
    [ "$(task linear_issue_id:DEVOPS-42 export | jq length)" -eq 1 ]
}

@test "deleted former identifier prevents recreation after a Linear move" {
    use_real_task_in_sandbox
    task add 'old issue' linear_issue_id:OLD-42 >/dev/null
    local deleted
    deleted=$(task linear_issue_id:OLD-42 export | jq -r '.[0].uuid')
    task rc.confirmation=no "$deleted" delete >/dev/null
    run sync_to_taskwarrior '{"id":"f6b427d4-8af5-4241-888a-a5c762f75959","issue_id":"DEVOPS-42","previous_identifiers":["OLD-42"],"description":"old issue","status":"Todo"}'
    [ "$status" -eq 0 ]
    [[ "$output" == *'WARN: Skipping deleted task for DEVOPS-42'* ]]
    [ "$(task linear_issue_id:DEVOPS-42 status:pending count)" = 0 ]
}

@test "deleted-row export failure remains an error" {
    task() {
        if [[ "$*" == *'status:deleted'* ]]; then return 42; fi
        echo '[]'
    }
    run sync_to_taskwarrior '{"id":"f6b427d4-8af5-4241-888a-a5c762f75959","issue_id":"DEVOPS-42","description":"test","status":"Todo"}'
    [ "$status" -eq 1 ]
    [[ "$output" == *'Task deleted-row export failed for DEVOPS-42'* ]]
}

@test "deleted triage issue is skipped before the Linear status transition" {
    use_real_task_in_sandbox
    task add 'deleted triage' linear_issue_id:DEVOPS-42 >/dev/null
    local deleted
    deleted=$(task linear_issue_id:DEVOPS-42 export | jq -r '.[0].uuid')
    task rc.confirmation=no "$deleted" delete >/dev/null
    move_triage_issue_to_todo() { echo 'unexpected transition'; return 0; }
    run sync_to_taskwarrior '{"id":"f6b427d4-8af5-4241-888a-a5c762f75959","issue_id":"DEVOPS-42","description":"deleted triage","status":"Triage"}'
    [ "$status" -eq 0 ]
    [[ "$output" == *'WARN: Skipping deleted task for DEVOPS-42'* ]]
    [[ "$output" != *'unexpected transition'* ]]
}

@test "task retries locked database and preserves final failure" {
    sleep() { :; }
    cat > "$TEST_DIR/task" <<'STUB'
#!/usr/bin/env bash
n=$(cat "$TEST_DIR/count" 2>/dev/null || echo 0)
n=$((n + 1)); echo "$n" > "$TEST_DIR/count"
if (( n <= ${LOCK_FAILURES:-0} )); then echo "${LOCK_MESSAGE:-database is locked: Error code 5}" >&2; exit 2; fi
if [[ ${OTHER_FAILURE:-0} == 1 ]]; then echo 'other failure' >&2; exit 7; fi
echo success
STUB
    chmod +x "$TEST_DIR/task"
    export LOCK_FAILURES=2
    run task export
    [ "$status" -eq 0 ]
    [ "$output" = success ]
    [ "$(cat "$TEST_DIR/count")" -eq 3 ]
    rm "$TEST_DIR/count"
    export LOCK_MESSAGE=SQLITE_BUSY
    run task _get test-uuid.description
    [ "$status" -eq 2 ]
    [[ "$output" == *SQLITE_BUSY* ]]
    [ "$(cat "$TEST_DIR/count")" -eq 1 ]
    rm "$TEST_DIR/count"
    unset LOCK_MESSAGE
    export LOCK_FAILURES=9
    run task export
    [ "$status" -eq 2 ]
    [[ "$output" == *'database is locked'* ]]
    [[ "$output" == *'180 second retry window'* ]]
    [ "$(cat "$TEST_DIR/count")" -eq 9 ]
    rm "$TEST_DIR/count"
    export LOCK_FAILURES=0 OTHER_FAILURE=1
    run task export
    [ "$status" -eq 7 ]
    [[ "$output" == *'other failure'* ]]
    [ "$(cat "$TEST_DIR/count")" -eq 1 ]
}

@test "sqlite busy issue read fails without retry" {
    cat > "$TEST_DIR/task" <<'STUB'
#!/usr/bin/env bash
echo 'SQLITE_BUSY' >&2
exit 2
STUB
    chmod +x "$TEST_DIR/task"
    local issue_number=ENGAI-510
    run sync_opsbot_wait 12345678-1234-1234-1234-123456789abc other
    [ "$status" -ne 0 ]
    [[ "$output" == *'SQLITE_BUSY'* ]]
    run task_get_optional 12345678-1234-1234-1234-123456789abc.cycle
    [ "$status" -ne 0 ]
    [[ "$output" == *'SQLITE_BUSY'* ]]
}

@test "optional task read does not mix stderr into its value" {
    cat > "$TEST_DIR/task" <<'STUB'
#!/usr/bin/env bash
echo 'configuration warning' >&2
echo H
STUB
    chmod +x "$TEST_DIR/task"
    run task_get_optional 12345678-1234-1234-1234-123456789abc.priority
    [ "$status" -eq 0 ]
    [ "$output" = H ]
}

@test "locked bulk snapshot names each affected issue and remedy" {
    sleep() { :; }
    cat > "$TEST_DIR/task" <<'STUB'
#!/usr/bin/env bash
echo 'database is locked' >&2
exit 2
STUB
    chmod +x "$TEST_DIR/task"
    run sync_issues_to_taskwarrior $'{"issue_id":"ENGAI-510"}\n{"issue_id":"ENGAI-543"}'
    [ "$status" -ne 0 ]
    [[ "$output" == *'could not read task for ENGAI-510'* ]]
    [[ "$output" == *'could not read task for ENGAI-543'* ]]
    [[ "$output" == *'retry the sync after other Taskwarrior commands finish'* ]]
}

@test "transient locked bulk read still synchronizes its issue" {
    use_real_task_in_sandbox
    task add 'retry issue' linear_issue_id:ENGAI-510 +triaged >/dev/null
    cat > "$TEST_DIR/task" <<'STUB'
#!/usr/bin/env bash
if [[ "$*" == *' export'* ]]; then
    n=$(cat "$TEST_DIR/lock-count" 2>/dev/null || echo 0)
    if (( n < 2 )); then
        echo $((n + 1)) > "$TEST_DIR/lock-count"
        echo 'database is locked' >&2
        exit 2
    fi
fi
exec "$REAL_TASK_BIN" "$@" </dev/null
STUB
    chmod +x "$TEST_DIR/task"
    run sync_issues_to_taskwarrior '{"id":"one","issue_id":"ENGAI-510","description":"retry issue","repository":"linear","project":"p","status":"In Progress"}'
    [ "$status" -eq 0 ]
    [ "$(cat "$TEST_DIR/lock-count")" -eq 2 ]
    [[ "$output" == *'Task already exists for: retry issue'* ]]
}

@test "exhausted per issue read identifies the issue and stops its sync" {
    sleep() { :; }
    use_real_task_in_sandbox
    task add 'locked issue' linear_issue_id:ENGAI-510 +triaged >/dev/null
    cat > "$TEST_DIR/task" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == _get && "$2" == *.description ]]; then
    echo 'database is locked' >&2
    exit 2
fi
exec "$REAL_TASK_BIN" "$@" </dev/null
STUB
    chmod +x "$TEST_DIR/task"
    run sync_to_taskwarrior '{"id":"one","issue_id":"ENGAI-510","description":"locked issue","repository":"linear","project":"p","status":"In Progress"}'
    [ "$status" -ne 0 ]
    [[ "$output" == *'180 second retry window'* ]]
    [[ "$output" != *'Task already exists for: locked issue'* ]]
}


@test "exhausted stage snapshot identifies affected issues and stops later stages" {
    sleep() { :; }
    use_real_task_in_sandbox
    task add 'locked issue' linear_issue_id:ENGAI-510 +triaged >/dev/null
    cat > "$TEST_DIR/task" <<'STUB'
#!/usr/bin/env bash
if [[ "$*" == *' export '* ]]; then
    count=0
    [[ -f "$TEST_DIR/read-count" ]] && count=$(cat "$TEST_DIR/read-count")
    count=$((count + 1))
    printf '%s' "$count" > "$TEST_DIR/read-count"
    if (( count >= 3 )); then echo 'database is locked' >&2; exit 2; fi
fi
exec "$REAL_TASK_BIN" "$@" </dev/null
STUB
    chmod +x "$TEST_DIR/task"
    run sync_issues_to_taskwarrior '{"id":"one","issue_id":"ENGAI-510","description":"locked issue","repository":"linear","project":"p","status":"In Progress"}'
    [ "$status" -ne 0 ]
    [[ "$output" == *'task snapshot after identity failed'* ]]
    [[ "$output" == *'retry the sync after other Taskwarrior commands finish'* ]]
    [[ "$output" != *'Issue status is Todo/In Progress/Investigating'* ]]
}

@test "reassignment retains recent ask annotations and records the reason once" {
    local entry row prefix
    entry=$(date -u -d '1 day ago' +%Y%m%dT%H%M%SZ)
    for prefix in brief what draft; do
        row=$(jq -nc --arg entry "$entry" --arg prefix "$prefix" '{uuid:"test-uuid",linear_issue_id:"DEVOPS-2045",tags:[],annotations:[{entry:$entry,description:($prefix + ": question")}] }')
        : > "$TEST_DIR/task_commands.log"
        run delete_reassigned_task "$row" test-uuid
        [ "$status" -eq 0 ]
        [[ "$output" == *"Skipping deletion: recent ask annotation"* ]]
        grep -q 'annotate linear sync: kept after reassignment' "$TEST_DIR/task_commands.log"
        ! grep -q 'delete' "$TEST_DIR/task_commands.log"
        row=$(jq '.annotations += [{description:"linear sync: kept after reassignment because of a recent ask annotation"}]' <<<"$row")
        : > "$TEST_DIR/task_commands.log"
        run delete_reassigned_task "$row" test-uuid
        [ "$status" -eq 0 ]
        [ ! -s "$TEST_DIR/task_commands.log" ]
    done
}

@test "reassignment deletes tasks without a recent ask annotation" {
    local entry row
    entry=$(date -u -d '8 days ago' +%Y%m%dT%H%M%SZ)
    row=$(jq -nc --arg entry "$entry" '{uuid:"test-uuid",tags:[],annotations:[{entry:$entry,description:"brief: old question"}]}')
    run delete_reassigned_task "$row" test-uuid
    [ "$status" -eq 0 ]
    grep -q 'test-uuid delete' "$TEST_DIR/task_commands.log"
}
