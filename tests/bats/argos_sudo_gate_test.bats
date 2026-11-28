#!/usr/bin/env bats

setup() {
    bats_require_minimum_version 1.5.0
    applet="$BATS_TEST_DIRNAME/../../.config/argos/sudo-gate.1s.sh"
    export SUDO_GATE_PENDING_DIR="$BATS_TEST_TMPDIR/pending"
    export SUDO_GATE_TEST_MODE=1 SUDO_GATE_TEST_COMM=sleep
    mkdir -p "$SUDO_GATE_PENDING_DIR"
    export SUDO_GATE_RECENT_FILE="$BATS_TEST_TMPDIR/no-recent.jsonl"
    export SUDO_GATE_CUE_STATE="$BATS_TEST_TMPDIR/cue" SUDO_GATE_TMUX="$BATS_TEST_TMPDIR/tmux" SUDO_GATE_JUMP="$BATS_TEST_TMPDIR/jump"
    printf '#!/usr/bin/env bash\nprintf "jump %%s\\n" "$*" >>"%s"\n' "$BATS_TEST_TMPDIR/tmux.log" >"$SUDO_GATE_JUMP"
    chmod +x "$SUDO_GATE_JUMP"
    tmux_log="$BATS_TEST_TMPDIR/tmux.log"
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"%s"\n[ "$1" = list-clients ] && echo /dev/pts/7\nexit 0\n' "$tmux_log" >"$SUDO_GATE_TMUX"
    chmod +x "$SUDO_GATE_TMUX"
    sleep 300 &
    sleeper=$!
}

teardown() {
    kill "$sleeper" 2>/dev/null || true
    wait "$sleeper" 2>/dev/null || true
}

record() {
    local pid="$1" timestamp="${2:-$(date +%s)}"
    jq -n --argjson ts "$timestamp" --argjson pid "$pid" '{ts:$ts,sudo_pid:$pid,command:"sudo echo <hello> | cat",cwd:"/tmp",detection:"agent",agent:"worker",session:"work",pane:"%1"}' >"$SUDO_GATE_PENDING_DIR/$pid.json"
}

# A request from inside an agent's Bash call: the call text the gate read from the
# call's shell, and the waiting sudo's own words.
call_record() {
    local pid="$1" text="$2" scripts="${3:-{\}}" rows="${4:-[]}" waiting="${5:-null}"
    jq -n --argjson pid "$pid" --arg text "$text" --argjson scripts "$scripts" --argjson rows "$rows" --argjson waiting "$waiting" --argjson ts "$(date +%s)" \
        '{ts:($ts - 10),sudo_pid:$pid,command:"sudo -n /usr/bin/id -u",argv:["/usr/bin/id","-u"],program:"/usr/bin/id",cwd:"/tmp",detection:"agent",agent:"ben",session:"poke",pane:"%1",call:{pgid:1,start:"1",text:$text,rows:$rows,waiting:$waiting},scripts:$scripts}' \
        >"$SUDO_GATE_PENDING_DIR/$pid.json"
}

# One sudo row as the gate lists it: its text, its words, the script it is in, and
# whether a touch leaves it asking again.
row() {
    jq -nc --arg text "$1" --argjson words "$2" --arg from "${3:-}" --argjson asks "${4:-false}" '{text:$text,words:$words,from:$from,asks:$asks}'
}

plain_show() {
    run "$applet" --show "${width:-100}" "$@"
    output=$(sed 's/\x1b\[[0-9;]*m//g' <<<"$output")
}

@test "the floater lists every sudo of the Bash call and marks the waiting one" {
    # Piotr, 28 Nov: "I can see at a glance aha agent somewhere in their bash call tries
    # to do sudo whaterver", "I need to be able to see the whole sudo invoation".
    rows=$(printf '%s\n' "$(row 'sudo -n /usr/bin/id -u' '["-n","/usr/bin/id","-u"]')" "$(row 'sudo systemctl restart docker' '["systemctl","restart","docker"]')" \
        "$(row 'sudo rm "$f"' '["rm","$f"]')" "$(row 'sudo $cmd' '["$cmd"]' '' true)" | jq -sc .)
    call_record "$sleeper" $'cd /tmp && sudo -n /usr/bin/id -u; echo done | sudo systemctl restart docker\nfor f in *; do sudo rm "$f"; done; sudo $cmd' '{}' "$rows" 0
    plain_show
    [[ "$output" == *"ben asks for root"$'\n'"pane poke %1"* ]]
    grep -q '^  1 \[ \] sudo -n /usr/bin/id -u .*WAITING FOR YOUR TOUCH' <<<"$output"
    grep -q '^  2 \[ \] sudo systemctl restart docker$' <<<"$output"
    grep -A1 '^  3  -  sudo rm "\$f"$' <<<"$output" | grep -q '^        \$f: any one word, set when it runs$'
    grep -A1 '^  4  -  sudo \$cmd$' <<<"$output" | grep -q '^        not covered by your touch: asks again when it runs$'
    grep -A1 '^the whole Bash call$' <<<"$output" | grep -q '^    cd /tmp && sudo -n /usr/bin/id -u; echo done | sudo systemctl restart docker$'
    grep -q '^touch key  allow this request, and the sudo calls listed here for the rest of this Bash call' <<<"$output"
    grep -q '^a / A      put the selected / all listed commands in the allow list' <<<"$output"
}

@test "a waiting sudo the call does not show, such as one make starts, gets its own group" {
    call_record "$sleeper" "make install" '{}' "$(printf '%s\n' "$(row 'sudo tee log' '["tee","log"]')" | jq -sc .)"
    plain_show
    grep -A1 '^the waiting sudo: a program the call runs started it' <<<"$output" | grep -q '^  1 \[ \] sudo -n /usr/bin/id -u .*WAITING FOR YOUR TOUCH'
    grep -A1 '^sudo in this Bash call$' <<<"$output" | grep -q '^  2 \[ \] sudo tee log$' 
}

@test "the floater wraps a long sudo to its width and escapes control characters" {
    long="sudo bash -c 'echo $(printf 'x%.0s' {1..150})'" hidden="sudo printf '"$'\x1b'"[2Jhidden'"
    rows=$(printf '%s\n' "$(row "$long" '["bash","-c","echo x"]')" "$(row "$hidden" '["printf","x"]')" | jq -sc .)
    call_record "$sleeper" "$long; $hidden" '{}' "$rows"
    run "$applet" --show 60
    [ "$(awk '{ gsub(/\x1b\[[0-9;]*m/, ""); if (length > 60) n++ } END { print n+0 }' <<<"$output")" -eq 0 ]
    [[ "$output" == *'\x1b[2Jhidden'* ]]
}

@test "the floater shows the script a sudo runs and says when it changed" {
    # Side agent, 28 Nov: "If it runs a script file, you see only the file name";
    # Piotr: "the agent changes a script after the request arrives yes I really like this".
    printf '#!/bin/sh\necho safe\n' >"$BATS_TEST_TMPDIR/setup.sh"
    sum=$(sha256sum "$BATS_TEST_TMPDIR/setup.sh" | cut -d' ' -f1)
    call_record "$sleeper" "sudo $BATS_TEST_TMPDIR/setup.sh" "{\"$BATS_TEST_TMPDIR/setup.sh\":\"$sum\"}"
    width=400 plain_show
    grep -A1 "^script on the way to this sudo: $BATS_TEST_TMPDIR/setup.sh$" <<<"$output" | grep -q '^    same as when the request arrived$'
    grep -q '^    echo safe$' <<<"$output"
    printf '#!/bin/sh\nrm -rf /\n' >"$BATS_TEST_TMPDIR/setup.sh"
    width=400 plain_show
    [[ "$output" == *"CHANGED since the request: the gate will refuse it"* ]]
    run ! grep -q 'rm -rf' <<<"$output"
}

@test "the floater lists the sudo lines of a script the call runs, and offers exact lines" {
    # Piotr, 28 Nov: "if this is long sudu command as part of the longer script".
    printf '#!/bin/bash\n# set up\nsudo -n /usr/bin/id -u 2>/dev/null\nif sudo systemctl is-active docker; then echo up; fi\necho sudo is not run here\nsudo tee /etc/x >/dev/null <<EOF\n{}\nEOF\n' >"$BATS_TEST_TMPDIR/deploy.sh"
    sum=$(sha256sum "$BATS_TEST_TMPDIR/deploy.sh" | cut -d' ' -f1)
    deploy="$BATS_TEST_TMPDIR/deploy.sh"
    rows=$(printf '%s\n' "$(row 'sudo /usr/bin/id' '["/usr/bin/id"]')" "$(row 'sudo -n /usr/bin/id -u 2>/dev/null' '["-n","/usr/bin/id","-u"]' "$deploy")" \
        "$(row 'sudo systemctl is-active docker' '["systemctl","is-active","docker"]' "$deploy")" "$(row 'sudo tee /etc/x >/dev/null <<EOF' '["tee","/etc/x"]' "$deploy")" | jq -sc .)
    call_record "$sleeper" "./deploy.sh && sudo /usr/bin/id" "{\"$deploy\":\"$sum\"}" "$rows" 1
    width=400 plain_show
    grep -A1 '^sudo in this Bash call$' <<<"$output" | grep -q '^  1 \[ \] sudo /usr/bin/id$'
    grep -A3 "^sudo in $BATS_TEST_TMPDIR/deploy.sh$" <<<"$output" >"$BATS_TEST_TMPDIR/rows"
    grep -q '^  2 \[ \] sudo -n /usr/bin/id -u .*WAITING FOR YOUR TOUCH' "$BATS_TEST_TMPDIR/rows"
    grep -q '^  3 \[ \] sudo systemctl is-active docker$' "$BATS_TEST_TMPDIR/rows"
    grep -q '^  4 \[ \] sudo tee /etc/x >/dev/null <<EOF$' "$BATS_TEST_TMPDIR/rows"
    export SUDO_GATE_MANAGE="$BATS_TEST_TMPDIR/manage"
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"%s"\n' "$BATS_TEST_TMPDIR/manage.log" >"$SUDO_GATE_MANAGE"
    chmod +x "$SUDO_GATE_MANAGE"
    { sleep 1.5; printf 1; sleep 0.3; printf a; sleep 1.2; printf y; sleep 1.5; printf q; } | timeout 20 script -qec "$applet --watch" /dev/null >/dev/null
    [ "$(cat "$BATS_TEST_TMPDIR/manage.log")" = "allow-line exactly /usr/bin/id" ]
}

@test "the floater lists what is next in line" {
    sleep 300 &
    second=$!
    call_record "$sleeper" "sudo -n /usr/bin/id -u"
    record "$second"
    plain_show
    grep -A1 '^next in line$' <<<"$output" | grep -q 'worker: sudo echo <hello> | cat'
    kill "$second"
}

@test "refusing stops the whole Bash call, not just its sudo" {
    setsid bash -c 'sleep 300 & echo $! >"$0"; wait' "$BATS_TEST_TMPDIR/child" &
    for _ in $(seq 50); do [ -s "$BATS_TEST_TMPDIR/child" ] && break; sleep 0.1; done
    child=$(cat "$BATS_TEST_TMPDIR/child")
    leader=$(ps -o pgid= -p "$child" | tr -d ' ')
    start=$(awk '{print $22}' "/proc/$leader/stat")
    jq -n --argjson pid "$child" --argjson pgid "$leader" --arg start "$start" --argjson ts "$(date +%s)" \
        '{ts:$ts,sudo_pid:$pid,command:"sudo id",cwd:"/tmp",detection:"agent",agent:"ben",session:"poke",pane:"%1",call:{pgid:$pgid,start:$start,text:"sudo id"}}' \
        >"$SUDO_GATE_PENDING_DIR/$child.json"
    run "$applet" --refuse
    [ "$status" -eq 0 ]
    for _ in $(seq 50); do kill -0 "$leader" 2>/dev/null || break; sleep 0.1; done
    run ! kill -0 "$leader"
    run ! kill -0 "$child"
}

@test "A in the floater adds every sudo that can be allowed, then q closes it" {
    export SUDO_GATE_MANAGE="$BATS_TEST_TMPDIR/manage"
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"%s"\n' "$BATS_TEST_TMPDIR/manage.log" >"$SUDO_GATE_MANAGE"
    chmod +x "$SUDO_GATE_MANAGE"
    rows=$(printf '%s\n' "$(row 'sudo -n /usr/bin/id -u' '["-n","/usr/bin/id","-u"]')" "$(row 'sudo /usr/bin/systemctl restart docker' '["/usr/bin/systemctl","restart","docker"]')" \
        "$(row 'sudo rm "$f"' '["rm","$f"]')" | jq -sc .)
    call_record "$sleeper" $'sudo -n /usr/bin/id -u\nsudo /usr/bin/systemctl restart docker\nsudo rm "$f"' '{}' "$rows" 0
    { sleep 1.5; printf A; sleep 1.2; printf y; sleep 1.5; printf q; } | timeout 20 script -qec "$applet --watch" /dev/null >"$BATS_TEST_TMPDIR/screen"
    [ "$(cat "$BATS_TEST_TMPDIR/manage.log")" = "$(printf 'allow-line /usr/bin/id -u\nallow-line /usr/bin/systemctl restart docker')" ]
    # Piotr, 28 Nov: "so I have no confirmation if it worked", "other than checking the file".
    sed 's/\x1b\[[0-9;]*m//g' "$BATS_TEST_TMPDIR/screen" | grep -q 'added to the allow list, from the next sudo:'
}

@test "a and A ask before they write the allow list, and any key but y cancels" {
    # Side agent, 28 Nov: A "adds those commands to the allow list permanently, for every
    # agent", and "It feels like an approval".
    export SUDO_GATE_MANAGE="$BATS_TEST_TMPDIR/manage"
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"%s"\n' "$BATS_TEST_TMPDIR/manage.log" >"$SUDO_GATE_MANAGE"
    chmod +x "$SUDO_GATE_MANAGE"
    call_record "$sleeper" "sudo -n /usr/bin/id -u" '{}' "[$(row 'sudo -n /usr/bin/id -u' '["-n","/usr/bin/id","-u"]')]" 0
    { sleep 1.5; printf A; sleep 1.2; printf n; sleep 1.2; printf q; } | timeout 20 script -qec "$applet --watch" /dev/null >"$BATS_TEST_TMPDIR/screen"
    [ ! -e "$BATS_TEST_TMPDIR/manage.log" ]
    sed 's/\x1b\[[0-9;]*m//g' "$BATS_TEST_TMPDIR/screen" | grep -q 'Allow forever?'
    sed 's/\x1b\[[0-9;]*m//g' "$BATS_TEST_TMPDIR/screen" | grep -q 'nothing was added'
}

@test "a row already in the allow list is marked and cannot be added again" {
    export SUDO_GATE_RULES_FILE="$BATS_TEST_TMPDIR/allow"
    printf '%s\n' '# why' '/usr/bin/id -u  # from a test' >"$SUDO_GATE_RULES_FILE"
    call_record "$sleeper" "sudo -n /usr/bin/id -u" '{}' "[$(row 'sudo -n /usr/bin/id -u' '["-n","/usr/bin/id","-u"]')]" 0
    plain_show
    grep -A1 '^  1 \[=\] sudo -n /usr/bin/id -u' <<<"$output" | grep -q '^        in the allow list: any agent runs it with no touch$'
}

@test "the popup opens on the client that pressed Alt+n, sized to its content" {
    call_record "$sleeper" "sudo -n /usr/bin/id -u" '{}' "[$(row 'sudo -n /usr/bin/id -u' '["-n","/usr/bin/id","-u"]')]" 0
    run "$applet" --popup /dev/pts/7
    [ "$status" -eq 0 ]
    line=$(grep '^display-popup ' "$tmux_log")
    [[ "$line" == "display-popup -c /dev/pts/7 -E -w 104 -h "*" -T  agent root request  $applet --watch" ]]
    height=$(sed 's/.* -h \([0-9]*\) .*/\1/' <<<"$line")
    [ "$height" -ge 14 ] && [ "$height" -le 38 ]
}

@test "empty and dead requests are hidden" {
    run "$applet"
    [ "$status" -eq 0 ]
    [[ "$output" == *"color='#888888'"* ]]
    record 99999999
    run "$applet"
    [[ "$output" == *"color='#888888'"* ]]
}

@test "a waiting request renders the same label and menu each second" {
    # Piotr, 28 Nov: "this doens't need to blink", and of the open menu, "when I hover
    # over it it keeps blinking": argos rebuilds a menu whose text changed.
    record "$sleeper"
    run "$applet"
    first=$output
    sleep 1.1
    run "$applet"
    [ "$output" = "$first" ]
    [[ "$first" == "<tt><b>SU:</b></tt><tt><span color='#ff4444'>ROOT worker:"* ]]
}

@test "a waiting request reaches tmux once and clears when it ends, without tinting the screen" {
    # Piotr, 28 Nov: "I look all the time in the middle of the screen (where you input box is)",
    # then of the pane tint: "don't make my screen red but the botton part is good".
    record "$sleeper"
    run "$applet"
    [ "$status" -eq 0 ]
    [ "$(sed -n 1p "$tmux_log")" = "set -g @sudo_gate ROOT REQUEST from worker: Alt+n shows its sudo calls" ]
    [ "$(sed -n 2p "$tmux_log")" = "list-clients -F #{client_name}" ]
    [ "$(sed -n 3p "$tmux_log")" = "refresh-client -S -t /dev/pts/7" ]
    run "$applet"
    [ "$(wc -l <"$tmux_log")" -eq 3 ]
    rm "$SUDO_GATE_PENDING_DIR/$sleeper.json"
    run "$applet"
    [ "$(sed -n 4p "$tmux_log")" = "set -g @sudo_gate " ]
    run ! grep -q -e window-active-style -e pane-active-border-style "$tmux_log"
}

@test "go to pane switches the last active client to the requesting pane" {
    # Piotr, 28 Nov: "take me to the agent session that requested it".
    record "$sleeper"
    run "$applet"
    [[ "$output" == *"Go to worker's pane | bash='"*"--goto $sleeper' terminal=false"* ]]
    : >"$tmux_log"
    run "$applet" --goto "$sleeper"
    [ "$status" -eq 0 ]
    [ "$(tail -1 "$tmux_log")" = "jump %1" ]
    : >"$tmux_log"
    run "$applet" --goto 99999999
    [ "$status" -eq 1 ]
    run ! grep -q '^jump' "$tmux_log"
}

@test "M-n and M-N act on the oldest waiting request, and fail when none waits" {
    # Piotr, 28 Nov: "I feel bindings are really needed here".
    record "$sleeper"
    : >"$tmux_log"
    run "$applet" --goto
    [ "$status" -eq 0 ]
    [ "$(tail -1 "$tmux_log")" = "jump %1" ]
    run "$applet" --refuse
    [ "$status" -eq 0 ]
    wait "$sleeper" || true
    run ! kill -0 "$sleeper"
    run "$applet" --refuse
    [ "$status" -eq 1 ]
    run "$applet" --goto
    [ "$status" -eq 1 ]
}

@test "M-n tells a waiting request with no pane apart from no request" {
    sleep 300 &
    other=$!
    jq -n --argjson ts "$(date +%s)" --argjson pid "$other" '{ts:$ts,sudo_pid:$pid,command:"sudo id",cwd:"/tmp",detection:"agent",agent:"unknown",session:"",pane:""}' >"$SUDO_GATE_PENDING_DIR/$other.json"
    : >"$tmux_log"
    run "$applet" --goto
    kill "$other"
    [ "$status" -eq 2 ]
    run ! grep -q '^jump' "$tmux_log"
}

@test "no tmux server: the cue is retried next second" {
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >>"%s"\nexit 1\n' "$tmux_log" >"$SUDO_GATE_TMUX"
    record "$sleeper"
    run "$applet"
    [ "$status" -eq 0 ]
    [[ "$output" == *"ROOT worker:"* ]]
    [ ! -e "$SUDO_GATE_CUE_STATE" ]
    run "$applet"
    [ "$(grep -c '^set -g @sudo_gate' "$tmux_log")" -eq 2 ]
}

@test "live requests show escaped details and refusal action" {
    record "$sleeper"
    run "$applet"
    [ "$status" -eq 0 ]
    [[ "$output" == *"<tt><b>SU:</b></tt><tt><span color='#ff4444'>ROOT worker:"* ]]
    [[ "$output" == *'sudo echo &lt;hello&gt; &#124; cat'* ]]
    [[ "$output" == *'--Session / pane: work / %1'* ]]
    # Three rows decide it, the rest is under Details (Piotr, 28 Nov: "I don't need 80% of things there").
    [[ "$(sed -n 3p <<<"$output")" == "<b>worker wants root:</b> sudo echo &lt;hello&gt; &#124; cat | font=monospace" ]]
    [ "$(sed -n 4p <<<"$output")" = "Touch the YubiKey to allow it" ]
    [[ "$(sed -n 5p <<<"$output")" == "<b>✕ Refuse</b> | bash='"*"--refuse $sleeper' terminal=false refresh=true color=#ff4444" ]]
    [[ "$(sed -n 6p <<<"$output")" == "Go to worker's pane | bash="* ]]
    [ "$(sed -n 7p <<<"$output")" = "Details" ]
    [ "$(grep -c -v -e '^--' -e '^---$' <<<"$output")" -eq 7 ]
}

@test "stale and malformed records are hidden" {
    record "$sleeper" "$(( $(date +%s) - 120 ))"
    printf '{broken' >"$SUDO_GATE_PENDING_DIR/broken.json"
    run "$applet"
    [[ "$output" == *"color='#ff4444'"* ]]
    [[ "$output" == *'Do not touch'* ]]
    [[ "$output" == *'Edit allowed commands'* ]]
}

@test "missing context is shown as unknown" {
    jq -n --argjson ts "$(date +%s)" --argjson pid "$sleeper" '{ts:$ts,sudo_pid:$pid,command:"sudo id",detection:"agent",agent:"worker",session:"",pane:null}' >"$SUDO_GATE_PENDING_DIR/$sleeper.json"
    run "$applet"
    [ "$status" -eq 0 ]
    [[ "$output" == *"<tt><b>SU:</b></tt><tt><span color='#ff4444'>ROOT worker:"* ]]
    [[ "$output" == *'Session / pane: unknown / unknown'* ]]
    [[ "$output" != *'Go to '* ]]
    [[ "$output" == *'Cwd: unknown'* ]]
}

@test "multiple live requests appear and refusal stops only its target" {
    sleep 300 &
    second=$!
    record "$sleeper"
    record "$second"
    run "$applet"
    [ "$(printf '%s\n' "$output" | grep -c '^--Command:')" -eq 2 ]
    run "$applet" --refuse "$second"
    [ "$status" -eq 0 ]
    wait "$second" || true
    run ! kill -0 "$second"
    kill -0 "$sleeper"
}

@test "queued requests list oldest first, and only the first asks for a touch" {
    # Piotr, 28 Nov: "new one queue". A touch allows the gate's first request only.
    sleep 300 &
    second=$!
    now=$(date +%s)
    record "$second" "$((now - 5))"
    record "$sleeper" "$now"
    run "$applet"
    [ "$(printf '%s\n' "$output" | grep -c '^Touch the YubiKey to allow it$')" -eq 1 ]
    [ "$(printf '%s\n' "$output" | grep -c '^Queued: waits for the request above$')" -eq 1 ]
    [ "$(printf '%s\n' "$output" | grep -m1 -- '--refuse ')" = "$(printf '%s\n' "$output" | grep -m1 -- "--refuse $second")" ]
    grep -q "set -g @sudo_gate ROOT REQUEST from worker (+1 queued): " "$tmux_log"
    run "$applet" --refuse
    wait "$second" || true
    run ! kill -0 "$second"
    kill -0 "$sleeper"
}

@test "a request with a child is hidden" {
    bash -c 'sleep 300 & wait' &
    parent=$!
    for _ in {1..50}; do
        [ -s "/proc/$parent/task/$parent/children" ] && break
        sleep 0.01
    done
    child=$(cat "/proc/$parent/task/$parent/children")
    record "$parent"
    run env SUDO_GATE_TEST_COMM=bash "$applet"
    kill "$child" "$parent" 2>/dev/null || true
    wait "$parent" 2>/dev/null || true
    [[ "$output" == *"color='#888888'"* ]]
}

@test "idle label shows the edit row and never lists the rules" {
    # Piotr, 28 Nov: the list belongs in a file he edits, not in the menu.
    export SUDO_GATE_RULES_FILE="$BATS_TEST_TMPDIR/allow"
    printf '%s\n' '/usr/bin/id' >"$SUDO_GATE_RULES_FILE"
    run "$applet"
    [ "$status" -eq 0 ]
    [[ "$(head -1 <<<"$output")" == "<tt><b>SU:</b></tt><tt><span color='#888888'>0</span></tt> | font='monospace' size="* ]]
    [[ "$(sed -n 2p <<<"$output")" == '---' ]]
    [[ "$(sed -n 3p <<<"$output")" == "Edit allowed commands | bash='/usr/local/bin/tmux new-window -n sudo-allow $(cd "$BATS_TEST_DIRNAME/../.." && pwd -P)/scripts/__sudo_gate_allow_edit.sh' terminal=false" ]]
    [[ "$output" != *'/usr/bin/id'* ]]
    [[ "$output" != *'Remove'* ]]
}

@test "live request offers allow actions and recent entries" {
    export SUDO_GATE_RECENT_FILE="$BATS_TEST_TMPDIR/recent.jsonl"
    record "$sleeper"
    jq '. + {program:"/usr/bin/id",argv:["id","-u"]}' "$SUDO_GATE_PENDING_DIR/$sleeper.json" >"$BATS_TEST_TMPDIR/record"
    mv "$BATS_TEST_TMPDIR/record" "$SUDO_GATE_PENDING_DIR/$sleeper.json"
    printf '%s\n' '{"agent":"worker","command":"id -u"}' >"$SUDO_GATE_RECENT_FILE"
    run "$applet"
    [[ "$output" == *"Always allow id for agents"* ]]
    [[ "$output" == *"allow-program-from $sleeper"* ]]
    [[ "$output" == *"allow-exact-from $sleeper"* ]]
    [[ "$output" == *'--Always allow exactly this command, from the next call'* ]]
    [[ "$output" == *'Recently auto-allowed'* ]]
    [[ "$output" == *'--worker: id -u | font=monospace'* ]]
}

@test "busy check shares request liveness" {
    run "$applet" --busy
    [ "$status" -eq 1 ]
    record "$sleeper"
    run "$applet" --busy
    [ "$status" -eq 0 ]
}

@test "old live request with matching process start remains visible and busy" {
    record "$sleeper" "$(( $(date +%s) - 300 ))"
    start=$(awk '{print $22}' "/proc/$sleeper/stat")
    jq --arg start "$start" '.start_time=$start' "$SUDO_GATE_PENDING_DIR/$sleeper.json" >"$BATS_TEST_TMPDIR/record"
    mv "$BATS_TEST_TMPDIR/record" "$SUDO_GATE_PENDING_DIR/$sleeper.json"
    run "$applet"
    [[ "$output" == *"<tt><b>SU:</b></tt><tt><span color='#ff4444'>ROOT worker:"* ]]
    run "$applet" --busy
    [ "$status" -eq 0 ]
}

@test "reused pid with a different start token is ignored" {
    record "$sleeper"
    jq '.start_time="1"' "$SUDO_GATE_PENDING_DIR/$sleeper.json" >"$BATS_TEST_TMPDIR/record"
    mv "$BATS_TEST_TMPDIR/record" "$SUDO_GATE_PENDING_DIR/$sleeper.json"
    run "$applet" --busy
    [ "$status" -eq 1 ]
}

@test "a gate helper child remains visible and blocks unlocks" {
    bash -c 'bash -c "exec -a /usr/local/sbin/sudo-agent-gate sleep 300" & wait' &
    parent=$!
    for _ in {1..50}; do
        [ -s "/proc/$parent/task/$parent/children" ] && break
        sleep 0.01
    done
    child=$(cat "/proc/$parent/task/$parent/children")
    record "$parent"
    run env SUDO_GATE_TEST_COMM=bash "$applet" --busy
    result=$status
    kill "$child" "$parent" 2>/dev/null || true
    wait "$parent" 2>/dev/null || true
    [ "$result" -eq 0 ]
}

@test "a reaped-pending zombie child remains visible and busy" {
    python3 -c 'import os,time; child=os.fork(); child and time.sleep(300)' >/dev/null 2>&1 &
    parent=$!
    child=""
    for _ in {1..100}; do
        child=$(cat "/proc/$parent/task/$parent/children" 2>/dev/null || :)
        [[ -n "$child" && -r "/proc/$child/stat" ]] && [[ "$(awk '{print $3}' "/proc/$child/stat")" == Z ]] && break
        sleep 0.01
    done
    [ -n "$child" ]
    record "$parent"
    run env SUDO_GATE_TEST_COMM=python3 "$applet" --busy
    result=$status
    kill "$parent" 2>/dev/null || true
    wait "$parent" 2>/dev/null || true
    [ "$result" -eq 0 ]
}

@test "recent history renders only the last five entries in order" {
    export SUDO_GATE_RECENT_FILE="$BATS_TEST_TMPDIR/recent.jsonl"
    for number in {1..7}; do
        jq -nc --arg n "$number" '{agent:("worker"+$n),command:("command"+$n)}' >>"$SUDO_GATE_RECENT_FILE"
    done
    run "$applet"
    [ "$status" -eq 0 ]
    recent=$(printf '%s\n' "$output" | rg '^--worker')
    expected=$(printf -- '--worker%s: command%s | font=monospace\n' 3 3 4 4 5 5 6 6 7 7)
    [ "$recent" = "$expected" ]
}

@test "future timestamp with matching process start stays visible and clamps age" {
    record "$sleeper" "$(( $(date +%s) + 300 ))"
    start=$(awk '{print $22}' "/proc/$sleeper/stat")
    jq --arg start "$start" '.start_time=$start' "$SUDO_GATE_PENDING_DIR/$sleeper.json" >"$BATS_TEST_TMPDIR/record"
    mv "$BATS_TEST_TMPDIR/record" "$SUDO_GATE_PENDING_DIR/$sleeper.json"
    run "$applet"
    [[ "$output" == *"<tt><b>SU:</b></tt><tt><span color='#ff4444'>ROOT worker:"* ]]
    run "$applet" --busy
    [ "$status" -eq 0 ]
}

@test "legacy future timestamp stays hidden" {
    record "$sleeper" "$(( $(date +%s) + 300 ))"
    run "$applet" --busy
    [ "$status" -eq 1 ]
}

@test "broken record for live pid makes state unknown but dead pid stays clear" {
    ln -s "$BATS_TEST_TMPDIR/missing" "$SUDO_GATE_PENDING_DIR/$sleeper.json"
    run "$applet" --busy
    [ "$status" -eq 2 ]
    run "$applet"
    [[ "$output" == *"color='#ff4444'"* ]]
    [[ "$output" == *'Do not touch'* ]]
    [[ "$output" == *'Edit allowed commands'* ]]
    rm "$SUDO_GATE_PENDING_DIR/$sleeper.json"
    ln -s "$BATS_TEST_TMPDIR/missing" "$SUDO_GATE_PENDING_DIR/99999999.json"
    run "$applet" --busy
    [ "$status" -eq 1 ]
}

@test "missing proc attribute for live pid is unknown" {
    export SUDO_GATE_TEST_PROC_ROOT="$BATS_TEST_TMPDIR/proc"
    mkdir -p "$SUDO_GATE_TEST_PROC_ROOT/$sleeper"
    record "$sleeper"
    run "$applet" --busy
    [ "$status" -eq 2 ]
    run "$applet"
    [[ "$output" == *'Do not touch'* ]]
}

@test "unknown state suppresses touch instructions even with a live request" {
    record "$sleeper"
    printf '{broken' >"$SUDO_GATE_PENDING_DIR/broken.json"
    run "$applet"
    [[ "$output" == *'ROOT state unavailable'* ]]
    [[ "$output" == *'Command:'* ]]
    [[ "$output" != *'touch the YubiKey to run exactly this command.'* ]]
    [[ "$output" == *'Edit allowed commands'* ]]
    run "$applet" --busy
    [ "$status" -eq 2 ]
}

# The edit row's script: sudoedit, then the gate's check; the window waits for
# Enter only when something failed.
edit_env() {
    editor="$BATS_TEST_DIRNAME/../../scripts/__sudo_gate_allow_edit.sh"
    mkdir -p "$BATS_TEST_TMPDIR/bin"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH" SUDO_GATE_ALLOW_FILE="$BATS_TEST_TMPDIR/allow" EDIT_LOG="$BATS_TEST_TMPDIR/edit.log"
    printf '#!/bin/sh\necho "sudoedit $SUDO_EDITOR $*" >>"$EDIT_LOG"\nexit "${SUDOEDIT_RC:-0}"\n' >"$BATS_TEST_TMPDIR/bin/sudoedit"
    printf '#!/bin/sh\necho "gate $*" >>"$EDIT_LOG"\n[ -z "$CHECK_FAIL" ] || { echo "line 3: bad" >&2; exit 1; }\necho "2 allowed commands, file ok"\n' >"$BATS_TEST_TMPDIR/gate"
    chmod +x "$BATS_TEST_TMPDIR/bin/sudoedit" "$BATS_TEST_TMPDIR/gate"
    export SUDO_GATE_BIN="$BATS_TEST_TMPDIR/gate"
}

@test "edit row opens the allow file in sudoedit with nvim and checks it" {
    edit_env
    run "$editor" </dev/null
    [ "$status" -eq 0 ]
    [[ "$(sed -n 1p "$EDIT_LOG")" == "sudoedit nvim $SUDO_GATE_ALLOW_FILE" ]]
    [[ "$(sed -n 2p "$EDIT_LOG")" == "gate check --allow $SUDO_GATE_ALLOW_FILE" ]]
    [[ "$output" == *'file ok'* ]]
}

@test "edit row keeps the window open on a bad line" {
    edit_env
    CHECK_FAIL=1 run "$editor" <<<''
    [ "$status" -eq 1 ]
    [[ "$output" == *'line 3: bad'* ]]
    [[ "$output" == *'Press Enter to close.'* ]]
}

@test "edit row stops when sudoedit fails" {
    edit_env
    SUDOEDIT_RC=1 run "$editor" <<<''
    [ "$status" -eq 1 ]
    [[ "$output" == *'sudoedit failed.'* ]]
    [[ "$(wc -l <"$EDIT_LOG")" -eq 1 ]]
}

@test "the floater scrolls a list longer than its window, with keys and the wheel" {
    # Piotr, 28 Nov: "how can I see all those commands?", "I cannot scoll".
    rows=$(for n in $(seq 40); do row "sudo /usr/bin/echo $n" "[\"/usr/bin/echo\",\"$n\"]"; done | jq -sc .)
    call_record "$sleeper" "sudo /usr/bin/echo 1" '{}' "$rows" 0
    { sleep 1.5; printf j; sleep 1.2; printf '\033[<65;5;5M'; sleep 1.2; printf '\033[<0;5;5M'; sleep 1.2; printf q; } |
        timeout 20 script -qec "stty rows 30 cols 100; $applet --watch" /dev/null >"$BATS_TEST_TMPDIR/screen"
    screen=$(sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g' "$BATS_TEST_TMPDIR/screen")
    grep -q 'lines 1-[0-9]* of [0-9]*: wheel, j/k or arrows scroll, space and b page' <<<"$screen"
    grep -q 'lines 2-' <<<"$screen"
    # The wheel moves three lines; a click moves nothing and is no key.
    [ "$(grep -o 'lines [0-9]*-' <<<"$screen" | tail -1)" = "lines 5-" ]
    grep -qF $'\x1b[?1000h' "$BATS_TEST_TMPDIR/screen"
    grep -qF $'\x1b[?1000l' "$BATS_TEST_TMPDIR/screen"
}

@test "a list that fits shows no scroll line" {
    call_record "$sleeper" "sudo -n /usr/bin/id -u" '{}' "[$(row 'sudo -n /usr/bin/id -u' '["-n","/usr/bin/id","-u"]')]" 0
    { sleep 1.5; printf q; } | timeout 20 script -qec "stty rows 40 cols 100; $applet --watch" /dev/null >"$BATS_TEST_TMPDIR/screen"
    ! grep -q 'wheel, j/k or arrows scroll' "$BATS_TEST_TMPDIR/screen"
}
