#!/usr/bin/env bash
# PROJECT: cron-manager
# See: __cron_run.sh (writes the state this reads), __cron_status_dump.sh,
#      __pr_movement_nudge.sh (same delivery path and watermark shape)
#
# Announce new cron errors, overruns, blind jobs and timer-stuck notices through intake, source cron-watch and
# class events-cron-watch. Direct DM is the fallback; CRON_ERROR_NUDGE_TO
# overrides intake with an explicit recipient. Silent when nothing is wrong.
#
# EDGE-TRIGGERED, not level-triggered. `~/.claude/data/cron-error-nudged.json`
# records which jobs have already been announced; a job stays on that list for
# as long as it holds `error`, and is dropped the moment it reports any other
# state. So one broken job produces exactly one line, and produces a second one
# only after it has recovered and broken again. Repeated consecutive failures
# of an already-announced job are deliberately NOT re-announced: the job never
# left error, so nothing transitioned.
#
# GRACE holds an allowlisted exit 1 with a transient log signature for one run.
# Recovery clears it; another failed run or a stale timestamp announces it.
# Cold starts seed as before, and dry runs do not write grace state.
#
# COLD START seeds silently. On the very first run (no watermark file at all)
# every job already sitting in error is recorded as announced without sending
# anything. Without this, installing the watcher would fire a burst of stale
# notices for failures Piotr already knows about, e.g. the `exit=143 killed by
# SIGTERM` that the nightly poweroff leaves behind. Mirrors the silent first
# contact in __pr_movement_nudge.sh.
#
# BLIND SPOT, stated rather than papered over: this watcher cannot announce its
# OWN failure. __cron_run.sh writes `state=running` before the wrapped command
# starts, so by the time this body executes its own status file no longer holds
# the previous run's error. It is excluded from the sweep for that reason. Its
# failures surface where every unwatched job's do, on the status table and the
# red argos badge.
#
# Usage:
#   __cron_error_nudge.sh              # live: deliver each new notice
#   __cron_error_nudge.sh --dry-run    # print what would be sent, send nothing
#
# Exit codes follow the wrapper contract in ops-cron-manager.md:
#   0  nothing new to say (no-hit)
#   2  announced at least one newly-broken job (hit)
#   1  the watcher itself failed (error)
set -eo pipefail

# env for cron: node on PATH and the bus URL live in the interactive rc.
# shellcheck disable=SC1091
[[ -f "$HOME/.envrc" ]] && source "$HOME/.envrc"

STATE_DIR="${CRON_STATE_DIR:-$HOME/.local/state/cron-jobs}"
NUDGE_STATE="${CRON_ERROR_NUDGE_STATE:-$HOME/.claude/data/cron-error-nudged.json}"
GRACE_STATE="${CRON_ERROR_GRACE_STATE:-$HOME/.claude/data/cron-error-grace.json}"
GRACE_JOBS="${CRON_ERROR_GRACE_JOBS:-__github_notifications __linear_feed}"
GRACE_RE="${CRON_ERROR_GRACE_RE:-WARN: (GitHub|Linear) request failed|TimeoutError}"
GRACE_MAX_S="${CRON_ERROR_GRACE_MAX_S:-2400}"
LOCK_FILE="${CRON_ERROR_NUDGE_LOCK:-/tmp/cron-error-nudge.lock}"
# The emitter writes one notifications.log record: exit 0 written, 3 the
# INTAKE_DIRECT_DM=1 revert switch, 1 failure.
EMIT_BIN="${CRON_ERROR_EMIT_BIN:-$HOME/.claude/scripts/__intake_emit.py}"

# This script's own job name in the crontab, excluded from the sweep. See the
# blind-spot note above.
SELF_JOB="${CRON_ERROR_NUDGE_SELF:-__cron_error_nudge}"

# OVERRUNS. A run still alive past max(CRON_OVERRUN_MIN_S, CRON_OVERRUN_FACTOR x
# the job's previous duration) is announced once, keyed by job and start time,
# so the next run of the same job can be announced again. __cron_run.sh carries
# the previous duration into the running marker as prev_duration_s. Like
# errors, a cold start (no overrun state file) seeds silently.
OVERRUN_STATE="${CRON_OVERRUN_NUDGE_STATE:-$HOME/.claude/data/cron-overrun-nudged.json}"
OVERRUN_MIN_S="${CRON_OVERRUN_MIN_S:-1800}"
OVERRUN_FACTOR="${CRON_OVERRUN_FACTOR:-4}"
# Per-job floors, "job=seconds" pairs, for jobs whose clean runs reach hours.
# The R2R sha sweep re-ingests every repo whose main moved, one after another,
# so its run time follows how much moved: a big ~/.claude move ran 4.3 h clean
# on 13 Dec, and all seven of its overruns from 3 to 15 Dec ended exit 0.
# 6 h still catches a sweep that never finishes, which nothing else pages on.
# The weekly forced re-walk of all 54 repos is the same shape: clean runs took
# 20, 30 and 85 min in November and about 50 min on 16 Dec, but its previous
# run read 170 s because that run deferred 53 repos on a busy store, so 4x it
# fell under the 30 min default and woke an agent at 30 min.
OVERRUN_JOB_MIN="${CRON_OVERRUN_JOB_MIN:-__r2r_repo_sha_sweep=21600 __r2r_repo_periodic_resync=21600}"
BLIND_STATE="${CRON_BLIND_NUDGE_STATE:-$HOME/.claude/data/cron-blind-nudged.json}"
VOLUME_BIN="${CRON_VOLUME_BIN:-$(dirname "${BASH_SOURCE[0]}")/__cron_volume.py}"
TIMER_STATE="${CRON_TIMER_NUDGE_STATE:-$HOME/.claude/data/cron-timer-nudged.json}"
TIMER_BIN="${CRON_TIMER_BIN:-$(dirname "${BASH_SOURCE[0]}")/__timer_check.py}"
# A lost timer (see __timer_check.py) is healed by starting its service once,
# then checked again; only a timer still stuck after that is announced.
SYSTEMCTL_BIN="${CRON_SYSTEMCTL_BIN:-systemctl}"
HEAL_SETTLE_S="${CRON_TIMER_HEAL_SETTLE_S:-2}"

# Delivery: the Node snd binary publishing to the NATS agents comms bus, the
# same transport __auto_triage_nudge.sh and __pr_movement_nudge.sh use to reach
# the live pane. Nothing new is invented here. SND_FROM labels the origin so
# the bus shows the line as watcher-sent rather than human-sent.
SND_NODE_BIN="${SND_NODE_BIN:-/home/decoder/dev/agents-mcp-server/build/snd.js}"
AGENTS_NATS_URL_DEFAULT="nats://nats-nats-tailscale.tail165ec.ts.net:4222"
export AGENTS_NATS_URL="${AGENTS_NATS_URL:-$AGENTS_NATS_URL_DEFAULT}"
export SND_FROM="${SND_FROM:-cron-watch}"
# Who hears it: intake handles source cron-watch, class events-cron-watch.
# CRON_ERROR_NUDGE_TO overrides it with a direct DM. On emitter failure,
# __intake_route.sh picks Kendra or triage for the direct DM fallback.
INTAKE_ROUTE_BIN="${INTAKE_ROUTE_BIN:-$HOME/.claude/scripts/__intake_route.sh}"
NUDGE_TO="${CRON_ERROR_NUDGE_TO:-}"

# SHADOW router (issue Piotr1215/claude#221, step 4): every announced error is
# also put to the shared decision router's error case. It only journals.
# A missing, failing or hanging router never alters or
# blocks the nudge: it is time-boxed and its exit code is ignored.
DECISION_ROUTER_BIN="${CRON_ROUTER_BIN:-$HOME/.claude/scripts/__decision_router.py}"
ROUTER_TIMEOUT_S="${CRON_ROUTER_TIMEOUT_S:-70}"
ROUTER_LOG_LINES=20

DRY_RUN=0
case "${1:-}" in
    --dry-run) DRY_RUN=1 ;;
    --live|"") DRY_RUN=0 ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
esac

# One line per step on stdout, which is the only channel __cron_run.sh captures.
# No private log file: a job that writes solely to its own log hands the wrapper
# nothing and leaves the per-job log at zero bytes.
log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

# Send one line to the pane over the agents bus.
send_dm() { node "$SND_NODE_BIN" -t "$NUDGE_TO" "$1"; }

# Prints the recipient: the explicit one, else intake or triage by the route.
nudge_target() {
    if [ -n "$NUDGE_TO" ]; then
        printf '%s\n' "$NUDGE_TO"
    elif [ "$("$INTAKE_ROUTE_BIN" 2>/dev/null)" = intake ]; then
        echo intake
    else
        echo triage
    fi
}

# Print the notice prefix before the first colon.
notice_kind() { printf '%s\n' "${1%%:*}"; }

# Deliver through intake unless overridden, then fall back to a direct DM.
deliver() {
    local line="$1" NUDGE_TO="${CRON_ERROR_NUDGE_TO:-}"
    if [ -z "$NUDGE_TO" ]; then
        if python3 "$EMIT_BIN" --source cron-watch --kind "$(notice_kind "$line")" \
            --title "$line" --meta to=kendra >/dev/null 2>&1; then
            echo intake
            return 0
        fi
        NUDGE_TO=$(nudge_target)
    fi
    send_dm "$line" >/dev/null 2>&1 || return 1
    printf '%s\n' "$NUDGE_TO"
}

# Jobs currently reporting `error`, one name per line. Only the wrapper's own
# states count here: `stale` and `pending` are guesses the dashboard derives
# from log mtimes, not evidence that a run failed.
errored_jobs() {
    python3 - "$STATE_DIR" "$SELF_JOB" <<'PY'
import json
import pathlib
import sys
import time

# Historical reminder states accumulate here. Scan them in one process rather
# than launching basename and jq for every file on each watchdog tick.
# The count is status files written in the last 8 days (every live job, the
# weekly ones included), so retired reminders' leftovers neither inflate it
# nor make a cleanup read as a drop.
recent = time.time() - 8 * 86400
count = 0
errors = []
for path in sorted(pathlib.Path(sys.argv[1]).glob('*.json')):
    try:
        contents = path.read_text()
        if path.stat().st_mtime >= recent:
            count += 1
        state = json.loads(contents)
        if path.stem != sys.argv[2] and isinstance(state, dict) and state.get('state') == 'error':
            errors.append(path.stem)
    except (OSError, ValueError):
        continue
print(count)
for job in errors:
    print(job)
PY
}

# True while pid is the wrapper of that job's run (mirrors
# cron_run_pid_owns_job in __cron_run.sh: a bare kill -0 would match whatever
# reused the pid after a reboot).
run_alive() {
    local cmdline
    [ -r "/proc/$1/cmdline" ] || return 1
    cmdline=$(tr '\0' ' ' <"/proc/$1/cmdline" 2>/dev/null) || return 1
    case "$cmdline" in *"__cron_run.sh $2 "*) return 0 ;; esac
    return 1
}

# Prints the job's floor from OVERRUN_JOB_MIN, nothing when it has none.
overrun_job_min() {
    local pair
    for pair in $OVERRUN_JOB_MIN; do
        if [ "${pair%%=*}" = "$1" ]; then
            printf '%s\n' "${pair#*=}"
            return 0
        fi
    done
    return 0
}

# Runs past their overrun limit, one "<job>@<start ts><TAB><notice>" per line.
overrunning_runs() {
    local now job st ts pid prev log limit age job_min
    now=$(date +%s)
    while IFS=$'\t' read -r job st ts pid prev log; do
        [ "$st" = running ] || continue
        [ "$job" != "$SELF_JOB" ] || continue
        case "$ts$pid$prev" in *[!0-9]*|'') continue ;; esac
        run_alive "$pid" "$job" || continue
        limit=$((prev * OVERRUN_FACTOR))
        [ "$limit" -ge "$OVERRUN_MIN_S" ] || limit="$OVERRUN_MIN_S"
        job_min=$(overrun_job_min "$job")
        case "$job_min" in
            ''|*[!0-9]*) ;;
            *) [ "$limit" -ge "$job_min" ] || limit="$job_min" ;;
        esac
        age=$((now - ts))
        [ "$age" -gt "$limit" ] || continue
        printf '%s@%s\tcron-overrun: %s running %sm (previous run %ss) pid %s :: log %s\n' \
            "$job" "$ts" "$job" "$((age / 60))" "$prev" "$pid" "$log"
    done < <(python3 - "$STATE_DIR" <<'PY'
import json
import pathlib
import sys

for path in sorted(pathlib.Path(sys.argv[1]).glob('*.json')):
    try:
        state = json.loads(path.read_text())
        if not isinstance(state, dict) or state.get('state') != 'running':
            continue
        values = [state.get('job') or '', 'running', state.get('ts') or 0,
                  state.get('pid') or '', state.get('prev_duration_s') or 0,
                  state.get('log_path') or '-']
        # Match jq @tsv: embedded separators must not turn into extra records.
        print('\t'.join(str(value).replace('\\', '\\\\').replace('\t', '\\t')
                        .replace('\n', '\\n').replace('\r', '\\r') for value in values))
    except (OSError, ValueError):
        continue
PY
    )
    return 0
}

# Announces each run that newly passed its limit; sets OVERRUN_N (announced)
# and OVERRUN_FAILED (1 when a delivery failed). Runs that ended drop off the
# state; a failed delivery stays off it so the next tick retries.
announce_overruns() {
    OVERRUN_N=0
    OVERRUN_FAILED=0
    local runs told keys key line where cold=0 sent="" tmp
    runs=$(overrunning_runs)
    keys=$(cut -f1 <<<"$runs" | grep -v '^$' || true)
    if [ ! -f "$OVERRUN_STATE" ]; then
        cold=1
        told='[]'
    else
        told=$(jq -c 'if type == "array" then . else [] end' "$OVERRUN_STATE" 2>/dev/null || echo '[]')
    fi
    told=$(jq -cn --argjson t "$told" --arg k "$keys" '($k | split("\n")) as $c | $t | map(select(. as $x | $c | index($x)))')
    if [ "$cold" -eq 1 ]; then
        [ -z "$keys" ] || log "cold start: seeding overrun(s) silently: $(tr '\n' ' ' <<<"$keys")"
        sent="$keys"
    else
        while IFS=$'\t' read -r key line; do
            [ -n "$key" ] || continue
            jq -e --arg k "$key" 'index($k)' <<<"$told" >/dev/null && continue
            if [ "$DRY_RUN" -eq 1 ]; then
                log "would deliver: $line"
            elif where=$(deliver "$line"); then
                log "sent to ${where}: $line"
            else
                log "ERROR: delivery failed for overrun $key"
                OVERRUN_FAILED=1
                continue
            fi
            [ "$DRY_RUN" -eq 1 ] || sent+="${key}"$'\n'
            OVERRUN_N=$((OVERRUN_N + 1))
        done <<<"$runs"
    fi
    mkdir -p "$(dirname "$OVERRUN_STATE")"
    tmp=$(mktemp "${OVERRUN_STATE}.XXXXXX") || { log "ERROR: mktemp failed"; OVERRUN_FAILED=1; return 0; }
    jq -cn --argjson t "$told" --arg s "$sent" '$t + ($s | split("\n") | map(select(. != ""))) | unique' >"$tmp" &&
        mv "$tmp" "$OVERRUN_STATE"
}

# Check volume and announce each transition into blind, retrying failed sends.
announce_blind() {
    BLIND_N=0
    BLIND_FAILED=0
    local err doc blind told keep final job detail line where sent='[]' tmp cold=0
    err=$(mktemp) || { log "volume check failed: cannot create stderr file"; BLIND_FAILED=1; return; }
    if ! doc=$(timeout 60 python3 "$VOLUME_BIN" check --json 2>"$err"); then
        log "volume check failed: $(head -n 1 "$err")"
        rm -f "$err"
        BLIND_FAILED=1
        return
    fi
    rm -f "$err"
    if ! blind=$(jq -ce 'if type == "object" and (.jobs | type == "object") and all(.jobs[]; type == "object" and (.verdict | type == "string") and (.detail | type == "string")) then [.jobs | to_entries[] | select(.value.verdict == "blind") | .key] else error("invalid document") end' <<<"$doc" 2>/dev/null); then
        log "volume check failed: invalid JSON document"
        BLIND_FAILED=1
        return
    fi
    if [ ! -f "$BLIND_STATE" ]; then
        cold=1
        told='[]'
    else
        told=$(jq -c 'if type == "array" then . else [] end' "$BLIND_STATE" 2>/dev/null || echo '[]')
    fi
    [ "$cold" -eq 1 ] || [ "$blind" != '[]' ] || [ "$told" != '[]' ] || return 0
    keep=$(jq -cn --argjson told "$told" --argjson doc "$doc" \
        '$told | map(select(. as $job | $doc.jobs[$job].verdict == "blind"))')
    if [ "$cold" -eq 1 ]; then
        final="$blind"
    else
        while IFS= read -r job; do
            [ -n "$job" ] || continue
            jq -e --arg job "$job" 'index($job)' <<<"$keep" >/dev/null && continue
            detail=$(jq -r --arg job "$job" '.jobs[$job].detail' <<<"$doc")
            line="cron-blind: $job: $detail; find why it sees less"
            if [ "$DRY_RUN" -eq 1 ]; then
                log "would deliver: $line"
            elif where=$(deliver "$line"); then
                log "sent to ${where}: $line"
                sent=$(jq -c --arg job "$job" '. + [$job]' <<<"$sent")
            else
                log "ERROR: delivery failed for blind job $job"
                BLIND_FAILED=1
                continue
            fi
            BLIND_N=$((BLIND_N + 1))
        done < <(jq -r '.jobs | to_entries[] | select(.value.verdict == "blind") | .key' <<<"$doc")
        final=$(jq -cn --argjson keep "$keep" --argjson sent "$sent" '$keep + $sent | unique')
    fi
    if [ "$DRY_RUN" -eq 0 ]; then
        mkdir -p "$(dirname "$BLIND_STATE")"
        tmp=$(mktemp "${BLIND_STATE}.XXXXXX") || { log "ERROR: mktemp failed"; BLIND_FAILED=1; return; }
        printf '%s\n' "$final" >"$tmp" && mv "$tmp" "$BLIND_STATE"
    fi
}

# Run the timer check into TIMER_DOC; log and return 1 on failure.
timer_doc() {
    local err
    err=$(mktemp) || { log "timer check failed: cannot create stderr file"; return 1; }
    if ! TIMER_DOC=$(timeout 60 python3 "$TIMER_BIN" check --json 2>"$err"); then
        log "timer check failed: $(head -n 1 "$err")"
        rm -f "$err"
        return 1
    fi
    rm -f "$err"
}

# Start the service of each lost timer in $1, counting starts in HEALED_N.
heal_lost() {
    local job svc
    # The check writes "lost" only on a lost timer, so most runs need no jq here.
    case "$1" in *'"lost"'*) ;; *) return 0 ;; esac
    while IFS=$'\t' read -r job svc; do
        if [ -z "$job" ] || [ -z "$svc" ]; then continue; fi
        if [ "$DRY_RUN" -eq 1 ]; then
            log "would heal: $job lost its boot trigger, start $svc"
        elif XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}" timeout 30 "$SYSTEMCTL_BIN" --user start --no-block "$svc" 2>/dev/null; then
            log "healed: $job lost its boot trigger, started $svc"
            HEALED_N=$((HEALED_N + 1))
        else
            log "ERROR: heal failed: $job, could not start $svc"
        fi
    done < <(jq -r '.timers | to_entries[] | select(.value.lost == true) | "\(.key)\t\(.value.service // "")"' <<<"$1" 2>/dev/null)
}

# Check timer and announce each transition into stuck, retrying failed sends.
announce_stuck() {
    TIMER_N=0
    TIMER_FAILED=0
    HEALED_N=0
    local doc stuck told keep final job detail line where sent='[]' tmp cold=0
    timer_doc || { TIMER_FAILED=1; return; }
    doc="$TIMER_DOC"
    heal_lost "$doc"
    if [ "$HEALED_N" -gt 0 ]; then
        sleep "$HEAL_SETTLE_S"
        timer_doc || { TIMER_FAILED=1; return; }
        doc="$TIMER_DOC"
    fi
    if ! stuck=$(jq -ce 'if type == "object" and (.timers | type == "object") and all(.timers[]; type == "object" and (.verdict | type == "string") and (.detail | type == "string")) then [.timers | to_entries[] | select((.value.verdict == "stopped" or .value.verdict == "overdue")) | .key] else error("invalid document") end' <<<"$doc" 2>/dev/null); then
        log "timer check failed: invalid JSON document"
        TIMER_FAILED=1
        return
    fi
    if [ ! -f "$TIMER_STATE" ]; then
        cold=1
        told='[]'
    else
        told=$(jq -c 'if type == "array" then . else [] end' "$TIMER_STATE" 2>/dev/null || echo '[]')
    fi
    [ "$cold" -eq 1 ] || [ "$stuck" != '[]' ] || [ "$told" != '[]' ] || return 0
    keep=$(jq -cn --argjson told "$told" --argjson doc "$doc" \
        '$told | map(select(. as $job | ($doc.timers[$job].verdict == "stopped" or $doc.timers[$job].verdict == "overdue")))')
    if [ "$cold" -eq 1 ]; then
        final="$stuck"
    else
        while IFS= read -r job; do
            [ -n "$job" ] || continue
            jq -e --arg job "$job" 'index($job)' <<<"$keep" >/dev/null && continue
            detail=$(jq -r --arg job "$job" '.timers[$job].detail' <<<"$doc")
            line="timer-stuck: $job: $detail; find why it stopped firing"
            if [ "$DRY_RUN" -eq 1 ]; then
                log "would deliver: $line"
            elif where=$(deliver "$line"); then
                log "sent to ${where}: $line"
                sent=$(jq -c --arg job "$job" '. + [$job]' <<<"$sent")
            else
                log "ERROR: delivery failed for timer $job"
                TIMER_FAILED=1
                continue
            fi
            TIMER_N=$((TIMER_N + 1))
        done < <(jq -r '.timers | to_entries[] | select((.value.verdict == "stopped" or .value.verdict == "overdue")) | .key' <<<"$doc")
        final=$(jq -cn --argjson keep "$keep" --argjson sent "$sent" '$keep + $sent | unique')
    fi
    if [ "$DRY_RUN" -eq 0 ]; then
        mkdir -p "$(dirname "$TIMER_STATE")"
        tmp=$(mktemp "${TIMER_STATE}.XXXXXX") || { log "ERROR: mktemp failed"; TIMER_FAILED=1; return; }
        printf '%s\n' "$final" >"$tmp" && mv "$tmp" "$TIMER_STATE"
    fi
}

# The notice itself. One line, scannable, and it names the log so the next move
# is obvious: `__cron_watch.sh <job>` or open the path.
notice_for() {
    local job="$1"
    local f="${STATE_DIR}/${job}.json"
    jq -r '"cron-error: \(.job) exit=\(.exit_code // "?") after \(.duration_s // "?")s :: \(.message // "no message") :: log \(.log_path // "-")"' \
        "$f" 2>/dev/null || printf 'cron-error: %s (state file unreadable)' "$job"
}

# Only allowlisted exit 1 jobs with a readable, matching log qualify.
grace_candidate() {
    local job="$1" exit_code="$2" lp="$3" tail_txt
    [[ " $GRACE_JOBS " == *" $job "* ]] || return 1
    [ "$exit_code" = 1 ] && [ -n "$lp" ] && [ -r "$lp" ] || return 1
    tail_txt=$(tail -n "$ROUTER_LOG_LINES" "$lp") || return 1
    grep -Eq -- "$GRACE_RE" <<<"$tail_txt" || return 1
    ! grep -q '^ERROR' <<<"$tail_txt"
}

# Ask the router's error case about one errored job. Record: job, state, exit
# code, duration and the last log lines (the router redacts). Never fails.
router_error_case() {
    local job="$1" f="${STATE_DIR}/${1}.json" lp tail_txt="" record
    [ -x "$DECISION_ROUTER_BIN" ] || return 0
    lp=$(jq -r '.log_path // empty' "$f" 2>/dev/null || true)
    if [ -n "$lp" ] && [ -r "$lp" ]; then
        tail_txt=$(tail -n "$ROUTER_LOG_LINES" "$lp" 2>/dev/null | tail -c 4000 || true)
    fi
    record=$(jq -c --arg job "$job" --arg tail "$tail_txt" \
        '{job: $job, state: (.state // "error"), exit_code: (.exit_code // null),
          duration_s: (.duration_s // null), message: (.message // ""), log_tail: $tail}' \
        "$f" 2>/dev/null) || record=$(jq -cn --arg job "$job" '{job: $job, state: "error"}')
    printf '%s' "$record" | timeout "$ROUTER_TIMEOUT_S" "$DECISION_ROUTER_BIN" error cron \
        --error "cron job $job entered error state" --record-json - >/dev/null 2>&1 || true
    return 0
}

main() {
    local mode="LIVE"; [ "$DRY_RUN" -eq 1 ] && mode="DRY-RUN"

    if [ ! -d "$STATE_DIR" ]; then
        log "ERROR: state dir missing: $STATE_DIR"
        echo "SUMMARY: errors=0 announced=0 cleared=0 (no state dir) graced=0"
        return 1
    fi

    local current count cold_start=0
    current=$(errored_jobs)
    count=${current%%$'\n'*}
    if [[ "$current" == *$'\n'* ]]; then
        current=${current#*$'\n'}
    else
        current=""
    fi

    mkdir -p "$(dirname "$NUDGE_STATE")"
    if [ ! -f "$NUDGE_STATE" ]; then
        cold_start=1
        echo '[]' >"$NUDGE_STATE"
    fi

    local announced
    announced=$(jq -c 'if type == "array" then . else [] end' "$NUDGE_STATE" 2>/dev/null || echo '[]')

    local grace='{}' grace_job
    if [ -f "$GRACE_STATE" ]; then
        grace=$(jq -c 'if type == "object" then . else {} end' "$GRACE_STATE" 2>/dev/null || echo '{}')
    fi
    while IFS= read -r grace_job; do
        [ -n "$grace_job" ] || continue
        if ! grep -Fxq -- "$grace_job" <<<"$current"; then
            log "grace cleared $grace_job"
            grace=$(jq -c --arg job "$grace_job" 'del(.[$job])' <<<"$grace")
        fi
    done < <(jq -r 'keys[]' <<<"$grace")

    # Still-broken jobs stay on the list; recovered ones drop off it. That drop
    # is what re-arms them, and it is the only reset there is.
    local keep cleared_n
    keep=$(jq -cn --argjson a "$announced" --arg cur "$current" \
        '($cur | split("\n") | map(select(. != ""))) as $c | $a | map(select(. as $x | $c | index($x)))')
    cleared_n=$(jq -n --argjson a "$announced" --argjson k "$keep" '($a | length) - ($k | length)')

    # New = in error now, not on the kept list.
    local new_jobs
    new_jobs=$(jq -rn --argjson k "$keep" --arg cur "$current" \
        '($cur | split("\n") | map(select(. != ""))) - $k | .[]')

    local errors_n announced_n=0 graced_n=0 job line where rc=0 sent="" ts exit_code lp grace_ts now
    errors_n=$(printf '%s' "$current" | grep -c . || true)

    if [ "$cold_start" -eq 1 ] && [ -n "$new_jobs" ]; then
        log "cold start: seeding ${errors_n} already-broken job(s) silently: $(tr '\n' ' ' <<<"$new_jobs")"
    elif [ -n "$new_jobs" ]; then
        while IFS= read -r job; do
            [ -n "$job" ] || continue
            IFS=$'\t' read -r ts exit_code lp < <(jq -r '[(.ts // ""), (.exit_code // ""), (.log_path // "")] | @tsv' "${STATE_DIR}/${job}.json")
            grace_ts=$(jq -r --arg job "$job" '.[$job] // empty' <<<"$grace")
            if [[ "$grace_ts" =~ ^[0-9]+$ ]]; then
                now=$(date +%s)
                if [[ "$ts" =~ ^[0-9]+$ ]] && { [ "$ts" -lt "$grace_ts" ] || { [ "$ts" -eq "$grace_ts" ] && [ "$((now - grace_ts))" -le "$GRACE_MAX_S" ]; }; }; then
                    continue
                fi
            elif [[ "$ts" =~ ^[0-9]+$ ]] && grace_candidate "$job" "$exit_code" "$lp"; then
                graced_n=$((graced_n + 1))
                if [ "$DRY_RUN" -eq 1 ]; then
                    log "would grace $job"
                else
                    grace=$(jq -c --arg job "$job" --argjson ts "$ts" '.[$job] = $ts' <<<"$grace")
                    log "graced $job exit=$exit_code ts=$ts: single transient failure, announced only if the next run fails too"
                fi
                continue
            fi
            line=$(notice_for "$job")
            if [ "$DRY_RUN" -eq 1 ]; then
                log "would deliver: $line"
                [ -z "$grace_ts" ] || continue
            else
                if where=$(deliver "$line"); then
                    log "sent to ${where}: $line"
                else
                    log "ERROR: delivery failed for $job"
                    rc=1
                    continue
                fi
            fi
            [ "$DRY_RUN" -eq 1 ] || router_error_case "$job"
            grace=$(jq -c --arg job "$job" 'del(.[$job])' <<<"$grace")
            # Collect the names that actually went out rather than counting
            # them. A failure part-way down the list would otherwise shift the
            # tally against the list order and mark the wrong jobs as told.
            [ "$DRY_RUN" -eq 1 ] || sent+="${job}"$'\n'
            announced_n=$((announced_n + 1))
        done <<<"$new_jobs"
    fi

    # Record only what actually went out. A job whose delivery failed stays off
    # the list so the next tick retries it, rather than being marked told.
    local final tmp
    if [ "$cold_start" -eq 1 ]; then
        final=$(jq -cn --arg cur "$current" '$cur | split("\n") | map(select(. != ""))')
    else
        final=$(jq -cn --argjson k "$keep" --arg sent "$sent" \
            '$k + ($sent | split("\n") | map(select(. != ""))) | unique')
    fi
    tmp=$(mktemp "${NUDGE_STATE}.XXXXXX") || { log "ERROR: mktemp failed"; return 1; }
    printf '%s\n' "$final" >"$tmp" && mv "$tmp" "$NUDGE_STATE"

    if [ "$DRY_RUN" -eq 0 ] && { [ -f "$GRACE_STATE" ] || [ "$grace" != '{}' ]; }; then
        mkdir -p "$(dirname "$GRACE_STATE")"
        tmp=$(mktemp "${GRACE_STATE}.XXXXXX") || { log "ERROR: mktemp failed"; return 1; }
        printf '%s\n' "$grace" >"$tmp" && mv "$tmp" "$GRACE_STATE"
    fi

    announce_overruns
    [ "$OVERRUN_FAILED" -eq 0 ] || rc=1
    announce_blind
    [ "$BLIND_FAILED" -eq 0 ] || rc=1
    announce_stuck
    [ "$TIMER_FAILED" -eq 0 ] || rc=1

    # Unconditional summary: the wrapper lifts the last non-blank line into the
    # JSON `message` the dashboard shows, and a tally printed only when
    # something happened is indistinguishable from a job that never ran.
    echo "SUMMARY: mode=$mode errors=$errors_n announced=$announced_n cleared=$cleared_n overruns=$OVERRUN_N graced=$graced_n blind=$BLIND_N timers=$TIMER_N healed=${HEALED_N:-0}"

    [ "$rc" -ne 0 ] && return 1
    if [ -n "${CRON_COUNT_FILE:-}" ]; then
        printf '%s\n' "$count" >"$CRON_COUNT_FILE"
    fi
    [ "$((announced_n + OVERRUN_N + BLIND_N + TIMER_N + ${HEALED_N:-0}))" -gt 0 ] && return 2
    return 0
}

# Serialize: a hand run must not race the scheduled one onto the watermark file.
exec 200>"$LOCK_FILE"
if ! flock -n 200; then
    echo "another cron-error-nudge run holds the lock; exiting" >&2
    exit 0
fi
main
