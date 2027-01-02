#!/usr/bin/env bash
# PROJECT: cron-manager
# Generic cron wrapper: runs a command, times it, captures its output, and
# writes one JSON status file so cron-manager (the argos widget and the
# tmuxinator dashboard) can show real per-job state instead of guessing from
# log mtimes.
#
# Usage in crontab:
#   M H DoM Mon DoW  /path/__cron_run.sh <job-name> -- <command...>
#
# State is read from the wrapped command's EXIT CODE, chronic-style (silent
# unless there's something to say):
#   0        -> no-hit  (ran clean, nothing notable)
#   2        -> hit     (ran clean, found something worth surfacing)
#   75       -> skipped   (what CRON_NEEDS lists is not reachable, or the job
#                         is paused on a line gated by __cron_every.sh)
#   anything else -> error
# A job that wants to report "hit" must exit 2 on that path itself; there is
# no other signal channel. Anything the wrapper can't attribute to the job
# (it crashing before this convention, a shell error) still lands as `error`,
# never silently as `no-hit` — an unrecognized non-zero/non-2 code is `error`.
# For input volume checks, a job writes one whole number to $CRON_COUNT_FILE:
# how much input it could see this run, not how much it changed. A job that
# writes nothing is unverified.
set -eo pipefail

# A run inside another PID namespace (a Codex worker's bwrap sandbox) must not
# write the shared cron state. On 11 Dec a worker ran __sync_with_notify through
# this wrapper in its sandbox: the marker held its namespace pid 2, so the real
# cron run at 19:03 read it as a dead run and recorded it "interrupted", and the
# sandbox's read-only caches could have painted a false error. CRON_STATE_DIR
# (a scratch directory) lets tests and sandboxed checks run it anyway.
CRON_RUN_PROC="${CRON_RUN_PROC:-/proc}"
if [ -z "${CRON_STATE_DIR:-}" ] && [ -r "${CRON_RUN_PROC}/1/comm" ]; then
    case "$(cat "${CRON_RUN_PROC}/1/comm" 2>/dev/null)" in
        systemd|init) ;;
        *)
            echo "__cron_run.sh: refusing to run in a sandbox (PID 1 is $(cat "${CRON_RUN_PROC}/1/comm")): its pid and read-only caches would land in the shared cron state. Run the job's command itself, or set CRON_STATE_DIR to a scratch directory." >&2
            exit 1
            ;;
    esac
fi

# A job behind __cron_at_work.sh in ufp home ends here, before the pacer, the
# CRON_NEEDS probes, the locks and every jq below. Piotr, 19 Dec 2026, at 82C:
# work jobs "consume system resources" in ufp home. A gate that only the job
# itself reached left all of that running on every tick. The first skip is
# written down and later ones only read it, so ts says when the pause began. A
# failure from before the pause stays on record, and a live run finishes.
if [ "${2:-}" = "--" ] && [[ "${3:-}" == */__cron_at_work.sh ]] &&
    [ -e "${KENDRA_FN_TIMEOFF_FLAG:-/tmp/timeoff_mode}" ]; then
    skip_dir="${CRON_STATE_DIR:-$HOME/.local/state/cron-jobs}"
    skip_was=""
    [ -r "${skip_dir}/$1.json" ] && skip_was=$(<"${skip_dir}/$1.json")
    if [[ "$skip_was" =~ \"state\":\ *\"running\" && "$skip_was" =~ \"pid\":\ *([0-9]+) ]] &&
        kill -0 "${BASH_REMATCH[1]}" 2>/dev/null; then
        exit 75
    fi
    if [[ ! "$skip_was" =~ \"state\":\ *\"error\" && "$skip_was" != *'"away (ufp home)'* ]]; then
        mkdir -p "$skip_dir"
        printf '{"job": "%s", "ts": %s, "state": "skipped", "exit_code": 75, "duration_s": 0, "message": "away (ufp home): runs again at ufp work", "log_path": "%s"}\n' \
            "$1" "$(date +%s)" "${skip_dir}/$1.log" >"${skip_dir}/$1.json.tmp"
        mv "${skip_dir}/$1.json.tmp" "${skip_dir}/$1.json"
        printf '[%s] [INFO] === paused: %s: away (ufp home), runs again at ufp work\n' \
            "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >>"${skip_dir}/$1.log"
    fi
    exit 75
fi

# Cron opts in explicitly. The pacer preserves plain reminders' exact times;
# the active flag prevents recursive pacing inside a dispatched check.
if [ "${CRON_PACED:-0}" = 1 ] && [ "${CRON_PACED_ACTIVE:-0}" != 1 ]; then
    case "${1:-}" in
        ''|--sweep-stale) ;;
        *) exec python3 "$(dirname "$0")/__cron_pace.py" "$0" "$@" ;;
    esac
fi

STATE_DIR="${CRON_STATE_DIR:-$HOME/.local/state/cron-jobs}"
mkdir -p "$STATE_DIR"

# Does this pid still belong to that job's wrapper? `kill -0` alone answers the
# wrong question: after a reboot the pid in an old marker is almost certainly
# alive again as something unrelated, and treating that as "still running" is
# how a stuck marker survives the very sweep meant to clear it.
cron_run_pid_owns_job() {
    local pid="$1" job="$2" cmdline
    [ -r "/proc/${pid}/cmdline" ] || return 1
    cmdline=$(tr '\0' ' ' <"/proc/${pid}/cmdline" 2>/dev/null) || return 1
    case "$cmdline" in
        *"__cron_run.sh ${job} "*) return 0 ;;
    esac
    return 1
}

# Convert a `running` marker whose process is gone into a recorded error.
# The wrapper's TERM/INT/HUP traps cannot cover this: bash defers a trap until
# the running foreground command returns, and the dominant killer here is the
# nightly poweroff, whose SIGKILL cannot be trapped at all. So the marker is
# healed at the two moments that are guaranteed to run instead: the job's next
# start, and a --sweep-stale pass at boot. Returns 0 only when it healed one.
cron_run_heal_stale_marker() {
    local job="$1"
    local sf="${STATE_DIR}/${job}.json" lf="${STATE_DIR}/${job}.log"
    local st pid ts now dur t
    [ -f "$sf" ] || return 1
    st=$(jq -r '.state // ""' "$sf" 2>/dev/null) || return 1
    [ "$st" = "running" ] || return 1
    pid=$(jq -r '.pid // ""' "$sf" 2>/dev/null) || return 1
    case "$pid" in ''|*[!0-9]*) return 1 ;; esac
    if cron_run_pid_owns_job "$pid" "$job"; then return 1; fi

    now=$(date +%s)
    ts=$(jq -r '.ts // 0' "$sf" 2>/dev/null || echo "$now")
    case "$ts" in ''|*[!0-9]*) ts=$now ;; esac
    dur=$(( now - ts ))
    printf '[%s] [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" WARN \
        "previous run (pid ${pid}, started $(date -d "@${ts}" '+%Y-%m-%d %H:%M:%S'), ${dur}s ago) left a stale running marker: the process is gone and never wrote a final state. Recording it as interrupted." \
        >>"$lf"
    t=$(mktemp)
    jq -n --arg job "$job" --argjson ts "$now" --argjson dur "$dur" \
        --argjson pid "$pid" --arg lp "$lf" \
        '{job: $job, ts: $ts, state: "interrupted", exit_code: 143, duration_s: $dur,
          message: ("interrupted: pid " + ($pid|tostring) + " disappeared without writing a final state (killed, or the machine powered off)"),
          log_path: $lp}' >"$t"
    mv "$t" "$sf"
    return 0
}

# Boot-time sweep: `@reboot __cron_run.sh --sweep-stale`. Nothing else clears a
# marker left by a job the poweroff killed, and for a weekly job the next start
# is a week away, so the dashboard would show it in-flight for that whole week.
if [ "$1" = "--sweep-stale" ]; then
    swept=0
    for marker in "$STATE_DIR"/*.json; do
        [ -e "$marker" ] || continue
        name=$(basename "$marker" .json)
        if cron_run_heal_stale_marker "$name"; then
            echo "swept stale running marker: ${name}"
            swept=$(( swept + 1 ))
        fi
    done
    [ "$swept" -eq 0 ] && exit 0
    exit 2
fi

job="$1"; shift
if [ "$1" = "--" ]; then shift; fi
if [ -z "$job" ] || [ $# -eq 0 ]; then
    echo "usage: $(basename "$0") <job-name> -- <command...>" >&2
    exit 64
fi

status_file="${STATE_DIR}/${job}.json"
log_file="${STATE_DIR}/${job}.log"

start_ts=$(date +%s)

# Structured run log, same shape as __backup.sh: "[timestamp] [LEVEL] message".
# It is APPENDED, not truncated, and it records the command line and outcome
# rather than only whatever the job chose to print. That distinction is the
# whole point: most jobs here log to a file of their own or say nothing at all,
# so a wrapper that only echoed their stdout left an empty file and no evidence
# the run ever happened. Now a silent job still leaves start/command/exit lines.
wlog() { printf '[%s] [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" "$2" >>"$log_file"; }

# Ingest pause (the toggle board's ingest switch): a feed job Piotr paused is a
# clean skip, like a held lock. The state file keeps the last real run, and the
# health table reads the job as paused rather than late. No library, no gate.
#
# A pause exits 0 on a plain line, and for the systemd units that call this
# wrapper, where 75 would read as a failed unit. Under __cron_every.sh it exits
# 75: the guard counts 0 as a finished run and advances its stamp, which marked
# a paused job done for its whole interval (20 hours for the backups, a week
# for the weekly jobs) though it never started. The guard leaves 75 alone.
pause_skip_code=0
if [ -n "${CRON_EVERY_STAMP:-}" ]; then pause_skip_code=75; fi
ingest_lib="${INGEST_PAUSE_LIB:-$HOME/.claude/scripts/__lib_ingest_pause.sh}"
if [ -r "$ingest_lib" ]; then
    # shellcheck source=/dev/null
    . "$ingest_lib"
    if speak_paused_job "$job"; then
        wlog INFO "skipped: speak mode"
        exit "$pause_skip_code"
    fi
    if ingest_paused_job "$job"; then
        wlog INFO "skipped: ingest paused since $(ingest_since)"
        exit "$pause_skip_code"
    fi
fi

# Taskwarrior 3.3 still documents duplicate recurring instances when more than
# one client expands recurrence. Ordinary commands therefore run with
# recurrence=0 from .taskrc. Any cron wrapper may become the one primary client
# for a moment, but only while this short command holds the shared lock. A busy
# lock is a clean skip: the process holding it is already doing the same work.
# The lock closes with the subshell, before the wrapped job starts.
run_taskwarrior_recurrence_primary() {
    local task_bin lock_file lock_dir

    task_bin="${TASKWARRIOR_BIN:-$(command -v task 2>/dev/null || true)}"
    [ -n "$task_bin" ] || return 0

    lock_file="${TASKWARRIOR_RECURRENCE_LOCK:-${STATE_DIR}/.taskwarrior-recurrence.lock}"
    lock_dir="${lock_file%/*}"
    [ "$lock_dir" = "$lock_file" ] && lock_dir="."
    if ! mkdir -p "$lock_dir"; then
        wlog WARN "recurrence expansion skipped: cannot create lock directory ${lock_dir}"
        return 0
    fi

    (
        exec 9>"$lock_file" || exit 73
        flock -n 9 || exit 0
        recurrence_job=taskwarrior-recurrence
        recurrence_status="${STATE_DIR}/${recurrence_job}.json"
        recurrence_ok="${TASKWARRIOR_RECURRENCE_OK:-${STATE_DIR}/.taskwarrior-recurrence.ok}"
        nudge_state="${CRON_ERROR_NUDGE_STATE:-$HOME/.claude/data/cron-error-nudged.json}"
        started=$(date +%s)
        code=0
        # shellcheck source=/dev/null
        source "${TASK_RETRY_LIB:-$HOME/.claude/scripts/__task_read_retry.sh}"
        output=$(task_retry_command "$task_bin" rc.context=none rc.recurrence=1 rc.verbose=nothing count 2>&1 >/dev/null) || code=$?
        if [ "$code" -eq 0 ]; then
            ok_tmp=$(mktemp "${recurrence_ok}.XXXXXX") && date +%s >"$ok_tmp" && mv "$ok_tmp" "$recurrence_ok"
        fi
        if [ "$code" -ne 0 ]; then
            output="${output//$'\n'/; }"
            output="${output:-task exited non-zero}"
            wlog WARN "recurrence expansion failed: ${output}"
            tmp=$(mktemp "${recurrence_status}.XXXXXX")
            jq -n --arg job "$recurrence_job" --argjson ts "$(date +%s)" \
                --argjson code "$code" --argjson duration "$(( $(date +%s) - started ))" \
                --arg message "$output" --arg lp "$log_file" \
                '{job:$job, ts:$ts, state:"error", exit_code:$code, duration_s:$duration, message:$message, log_path:$lp}' >"$tmp"
            mv "$tmp" "$recurrence_status"
        elif [ -f "$recurrence_status" ] && jq -e --arg job "$recurrence_job" \
                'type == "array" and index($job) != null' "$nudge_state" >/dev/null 2>&1; then
            # Keep a recovered error until the watcher has delivered it, or a
            # later cron run could erase it before the next watcher tick.
            tmp=$(mktemp "${recurrence_status}.XXXXXX")
            jq -n --arg job "$recurrence_job" --argjson ts "$(date +%s)" \
                --arg lp "$log_file" '{job:$job, ts:$ts, state:"no-hit", exit_code:0, duration_s:0, message:"recurrence expansion recovered", log_path:$lp}' >"$tmp"
            mv "$tmp" "$recurrence_status"
        fi
    ) || wlog WARN "recurrence expansion could not record its status"
}

# Rotate so an appended log cannot grow without bound. One previous generation
# is enough to cover "it worked last run, what changed".
if [ -f "$log_file" ] && [ "$(stat -c %s "$log_file" 2>/dev/null || echo 0)" -gt 1048576 ]; then
    mv -f "$log_file" "${log_file}.1"
fi

# Everything below is written before the command runs, so a job that hangs or
# is killed by the nightly shutdown still leaves a record of what it was doing.
# The fields are chosen for what actually root-causes a cron failure:
#
#   caller   cron vs a hand re-run. "works when I run it" is the most common
#            false lead, and this settles it without guessing. cron means the
#            cron daemon is an ancestor, systemd that a unit started the wrapper
#            (project-view.service), at that atd did (a packet's repeat); a
#            script or agent with no terminal is
#            manual (until 11 Dec every run without a terminal read as cron).
#   resolves the target after symlinks, with its mtime. A crontab line pointing
#            at a stale duplicate of a script is invisible in the command line
#            itself; this is what makes that class of bug legible.
#   PATH     cron's environment is nearly bare, and a tool found interactively
#            but missing under cron is the single most frequent cron-only fault.
cron_run_caller() {
    local pid="$PPID" comm n=0
    while [ "${pid:-0}" -gt 1 ] && [ "$n" -lt 16 ]; do
        comm=$(cat "${CRON_RUN_PROC}/${pid}/comm" 2>/dev/null) || break
        [ "$comm" = cron ] && { echo cron; return; }
        [ "$comm" = atd ] && { echo at; return; }
        [ "$n" -eq 0 ] && [ "$comm" = systemd ] && { echo systemd; return; }
        pid=$(awk '/^PPid:/ {print $2}' "${CRON_RUN_PROC}/${pid}/status" 2>/dev/null) || break
        n=$((n + 1))
    done
    echo manual
}
if [ -t 0 ]; then caller="interactive"; else caller=$(cron_run_caller); fi

# Home infrastructure rule (Piotr, 18 Nov): CRON_NEEDS on the crontab line
# lists what the job relies on, "mount:/mnt/nas-backup", "tcp:host:port" or
# "home-lan". Every backup job has home-lan; a tunnel that reaches the NAS is not enough.
# If one is not reachable the job does not start: state "skipped", exit 75,
# never an error. 75 is not success to __cron_every.sh, so the next tick
# retries. A run that fails while one is unreachable is recorded the same way.
needs_unmet() {
    local spec h net_place="${CRON_NET_PLACE:-$HOME/.claude/scripts/__net_place.sh}"
    for spec in ${CRON_NEEDS:-}; do
        case "$spec" in
            # A share whose network is away is skipped before it is touched: the
            # touch would start a mount that hangs and then fails (22 Dec 2026).
            mount:/*) { [[ ! -x "$net_place" ]] || "$net_place" has mount "${spec#mount:}"; } &&
                timeout 10 mountpoint -q "${spec#mount:}" &&
                timeout -k 2 10 touch "${spec#mount:}/.cron-probe" 2>/dev/null ;;
            home-lan) "$net_place" has home-lan ;;
            # nc, not bash on /dev/tcp: a shell that opens a connection to a public
            # address is what process-guard wakes the sysadmin for (2 Jan 2027).
            tcp:*:*) h="${spec#tcp:}"; timeout 10 nc -z "${h%:*}" "${h##*:}" 2>/dev/null ;;
            *) echo "malformed CRON_NEEDS entry: ${spec}" >&2; false ;;
        esac || { echo "${spec#*:}"; return 0; }
    done
    return 1
}
if unmet=$(needs_unmet); then
    wlog INFO "=== skipped: ${job} (pid $$, ${caller}): ${unmet} is not reachable"
    jq -n --arg job "$job" --argjson ts "$(date +%s)" --arg msg "skipped: ${unmet} is not reachable" \
        --arg lp "$log_file" '{job: $job, ts: $ts, state: "skipped", exit_code: 75,
        duration_s: 0, message: $msg, log_path: $lp}' >"${status_file}.tmp"
    mv "${status_file}.tmp" "$status_file"
    exit 75
fi

# Lock groups (sysadmin, 12 Dec 2026): CRON_LOCK on the crontab line names a
# group whose members never run at the same time. The Taskwarrior writers
# clashed on the database lock about 40 times a week, and the NAS backups
# overlapped. Cron still runs every other job alongside them. The wrapper holds
# ${STATE_DIR}/lock-<group> on fd 8 for the whole run and waits up to
# CRON_LOCK_WAIT seconds (default 120) for it. A lock still busy after the wait
# is a clean skip, like an ingest pause: the state file keeps the last real
# run, so a job starved by its group still shows as late, and under
# __cron_every.sh it exits 75 so the stamp does not advance. The job itself
# runs with fd 8 closed, so a worker it leaves behind cannot keep the group
# locked.
if [ -n "${CRON_LOCK:-}" ]; then
    case "$CRON_LOCK" in
        *[!a-z0-9-]*)
            wlog ERROR "=== refused: ${job}: CRON_LOCK '${CRON_LOCK}' is not a group name ([a-z0-9-])"
            jq -n --arg job "$job" --argjson ts "$(date +%s)" --arg msg "CRON_LOCK '${CRON_LOCK}' is not a group name" \
                --arg lp "$log_file" '{job: $job, ts: $ts, state: "error", exit_code: 64,
                duration_s: 0, message: $msg, log_path: $lp}' >"${status_file}.tmp"
            mv "${status_file}.tmp" "$status_file"
            exit 64
            ;;
    esac
    lock_wait="${CRON_LOCK_WAIT:-120}"
    case "$lock_wait" in ''|*[!0-9]*) lock_wait=120 ;; esac
    lock_file="${STATE_DIR}/lock-${CRON_LOCK}"
    exec 8<>"$lock_file"
    if ! flock -n 8; then
        wlog INFO "waiting up to ${lock_wait}s for lock group ${CRON_LOCK}, held by $(head -c 200 "$lock_file" 2>/dev/null || echo unknown)"
        if ! flock -w "$lock_wait" 8; then
            wlog INFO "=== skipped: ${job} (pid $$, ${caller}): lock group ${CRON_LOCK} still busy after ${lock_wait}s"
            exit "$pause_skip_code"
        fi
    fi
    printf '%s pid %s since %s\n' "$job" "$$" "$(date '+%Y-%m-%d %H:%M:%S')" >"$lock_file"
fi

wlog INFO "=== run start: ${job} (pid $$, ${caller})"

# Render the argv so it can be pasted back into a shell verbatim. Plain "$*"
# loses the boundary between arguments, and bare %q backslash-escapes every
# space into something unreadable; quoting only the arguments that actually
# need it keeps the common case clean and the awkward case correct.
fmt_cmd() {
    local a out=""
    for a in "$@"; do
        case "$a" in
            ''|*[!A-Za-z0-9_/.:=@%+-]*)
                out="${out} '$(printf '%s' "$a" | sed "s/'/'\\\\''/g")'" ;;
            *)  out="${out} ${a}" ;;
        esac
    done
    printf '%s' "${out# }"
}
wlog INFO "command: $(fmt_cmd "$@")"

# Resolve the target through symlinks and report its mtime. A crontab line
# pointing at a stale duplicate of a script looks identical to a correct one in
# the command line alone; the resolved path is what exposes it. Builtins and
# non-file targets are named as such rather than being run through readlink,
# which would otherwise invent a bogus path relative to the current directory.
target="$1"
resolved=""
case "$target" in
    */*) [ -e "$target" ] && resolved=$(readlink -f "$target" 2>/dev/null) ;;
    *)   resolved=$(command -v "$target" 2>/dev/null || true)
         case "$resolved" in
             /*) resolved=$(readlink -f "$resolved" 2>/dev/null) ;;
             *)  resolved="" ;;
         esac
         ;;
esac

if [ -n "$resolved" ] && [ -f "$resolved" ]; then
    if [ "$resolved" != "$target" ]; then
        wlog INFO "resolves to: ${resolved} (via ${target}, modified $(date -r "$resolved" '+%Y-%m-%d %H:%M:%S'))"
    else
        wlog INFO "resolves to: ${resolved} (modified $(date -r "$resolved" '+%Y-%m-%d %H:%M:%S'))"
    fi
elif command -v "$target" >/dev/null 2>&1; then
    wlog INFO "resolves to: ${target} (shell builtin or function, no file on disk)"
else
    wlog WARN "resolves to: NOT FOUND -- this run will fail with 127"
fi

# Pre-flight the target's syntax. bash exits 2 on a syntax error, and 2 is this
# wrapper's `hit` code, so a script that is simply broken would otherwise report
# as a green "found something worth surfacing" and be invisible on the board.
# Catching it here turns it into an error before the command is ever run.
if [ -n "$resolved" ] && [ -f "$resolved" ] && head -c2 "$resolved" 2>/dev/null | grep -q '#!'; then
    case "$(head -1 "$resolved")" in
        *bash*|*/sh|*\ sh)
            if ! syn=$(bash -n "$resolved" 2>&1); then
                wlog ERROR "SYNTAX ERROR in ${resolved}, refusing to run:"
                printf '%s\n' "$syn" | sed 's/^/    /' >>"$log_file"
                wlog ERROR "run end: exit=2 state=error duration=0s"
                tmp="$(mktemp)"
                jq -n --arg job "$job" --argjson ts "$(date +%s)" \
                    --arg msg "SYNTAX ERROR: $(printf '%s' "$syn" | head -1)" \
                    --arg lp "$log_file" \
                    '{job: $job, ts: $ts, state: "error", exit_code: 2, duration_s: 0,
                      message: $msg, log_path: $lp}' >"$tmp"
                mv "$tmp" "$status_file"
                printf '%s\n' "$syn" >&2
                exit 2
            fi
            ;;
    esac
fi

# Before the new marker overwrites the old one, salvage what the old one says.
# A `running` marker whose process is gone is the fingerprint of a run that was
# killed mid-flight, and overwriting it silently is how a killed run vanishes
# from the record entirely.
cron_run_heal_stale_marker "$job" || true

# Publish a running marker before handing off, so a job in flight is visible
# rather than looking idle at its last result for however long it takes. The
# PID lets a reader tell a live run from one whose process died without ever
# writing a final state. prev_duration_s carries the last finished run's
# duration across the marker, so __cron_error_nudge.sh can tell an overrun from
# a job that is always slow.
prev_duration=$(jq -r 'if .state == "running" then .prev_duration_s else .duration_s end // empty' \
    "$status_file" 2>/dev/null || true)
case "$prev_duration" in ''|*[!0-9]*) prev_duration=null ;; esac
running_tmp="$(mktemp)"
jq -n --arg job "$job" --argjson ts "$start_ts" --argjson pid "$$" \
    --arg lp "$log_file" --argjson prev "$prev_duration" \
    '{job: $job, ts: $ts, state: "running", pid: $pid, log_path: $lp, prev_duration_s: $prev}' >"$running_tmp"
mv "$running_tmp" "$status_file"

# Which runs expand recurrence (sysadmin, 12 Dec 2026). Before, every wrapped
# run did, packet checks included, and those took the Taskwarrior lock 61 times
# in a week. Now the taskwarrior lock group does it, inside its group lock:
# __task_sync and intake-due run every 5 minutes. Any other job expands only
# when the last successful expansion is older than 30 minutes, because speak
# mode pauses every wrapped job except the reminders (SPEAK_KEEP_JOBS), and
# without them daily recurring tasks would go missing for hours. The time of
# the last success is its own stamp: the taskwarrior-recurrence status file is
# not rewritten on a plain success, so an error stays until the watcher has
# delivered it.
recurrence_due() {
    local ok_file last
    [ "${CRON_LOCK:-}" = "${TASKWARRIOR_RECURRENCE_GROUP:-taskwarrior}" ] && return 0
    ok_file="${TASKWARRIOR_RECURRENCE_OK:-${STATE_DIR}/.taskwarrior-recurrence.ok}"
    last=$(cat "$ok_file" 2>/dev/null || echo 0)
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
    [ $(( $(date +%s) - last )) -ge "${TASKWARRIOR_RECURRENCE_STALE_S:-1800}" ]
}
if recurrence_due; then
    run_taskwarrior_recurrence_primary
fi

count_file="${STATE_DIR}/${job}.count"
rm -f "$count_file"
export CRON_COUNT_FILE="$count_file"

# Stream the job's output into the log as it is produced, rather than capturing
# it and writing once at the end. Capturing meant a 65-second job showed a
# header and then nothing until it exited, so the log was useless for watching
# work in progress and `tail -f` had nothing to follow. Lines now land as they
# happen, indented so it stays obvious which came from the job and which from
# this wrapper.
#
# sed does the ANSI stripping inline (-u to stay unbuffered, or it would
# reintroduce the very buffering this is removing). PYTHONUNBUFFERED reaches
# the python jobs, which would otherwise block-buffer their stdout into a pipe
# and stream nothing until exit.
wlog INFO "--- output ---"
before=$(wc -l <"$log_file")

export PYTHONUNBUFFERED=1
set +e
"$@" 2>&1 8>&- | sed -u -E 's/\x1b\[[0-9;]*[A-Za-z]//g; s/^/    /' 8>&- >>"$log_file"
code=${PIPESTATUS[0]}
set -e

after=$(wc -l <"$log_file")
end_ts=$(date +%s)
duration=$(( end_ts - start_ts ))

count=null
if [ -f "$count_file" ]; then
    # Bash strings cannot contain NUL; reject it instead of silently dropping it.
    count_text=$(tr -d '\000' <"$count_file")
    count_text="${count_text#"${count_text%%[![:space:]]*}"}"
    count_text="${count_text%"${count_text##*[![:space:]]}"}"
    if cmp -s "$count_file" <(tr -d '\000' <"$count_file") && [[ "$count_text" =~ ^[0-9]+$ ]]; then
        count="${count_text#"${count_text%%[!0]*}"}"
        count="${count:-0}"
    else
        wlog WARN "count file held '${count_text:0:40}', not a whole number: ignored"
    fi
fi
rm -f "$count_file"

# Say so explicitly. A blank stretch between the banners reads like truncation.
if [ "$after" -eq "$before" ]; then
    printf '    (no output)\n' >>"$log_file"
fi
wlog INFO "--- end output ---"

# `hit` is a deliberate signal from a job that ran. bash reports its own fatal
# faults with the same code 2, so a run whose output carries one of those
# diagnostics is an error however it exited. Without this a broken script paints
# green on the board, which is worse than no signal at all.
#
# Only the first few output lines are scanned. A bash fault is fatal where it
# happens, so its diagnostic is the first thing the run prints and the run stops
# there. Scanning the whole block instead reclassified a healthy 98s run as an
# error on 2026-08-31: __claude_code_parity_watch streams a subagent's tool
# transcript into this log, one of the agent's own tool calls reported
# "command not found: sqz", and a job that had already written its state and
# delivered its mail was reported as failed. Any job that streams a transcript
# is exposed to the same false positive.
bash_fault=0
fault_scan_end=$(( before + 5 ))
if [ "$fault_scan_end" -gt "$after" ]; then
    fault_scan_end="$after"
fi
if [ "$after" -gt "$before" ] && sed -n "$((before + 1)),${fault_scan_end}p" "$log_file" \
        | grep -qE 'syntax error|unexpected (token|end of file)|command not found|: cannot execute'; then
    bash_fault=1
fi

case "$code" in
    0) state="no-hit" ;;
    2) if [ "$bash_fault" -eq 1 ]; then state="error"; else state="hit"; fi ;;
    # Killed by a signal that means "the machine is going away", not "the job is
    # broken". This box powers off nightly and SIGTERMs whatever is mid-run, so
    # without this every long job wears a red badge every morning. Red has one
    # job: say that the latest run FAILED and needs a human. An interrupted run
    # failed at nothing, so it gets its own state and its own colour.
    # 137 (SIGKILL) is deliberately NOT here: that is what `timeout --kill-after`
    # sends when a job ignored SIGTERM, i.e. a genuine hang worth waking up for.
    129|130|131|143) state="interrupted" ;;
    75) state="skipped" ;;
    *) state="error" ;;
esac

if [ "$state" = "error" ] && unmet=$(needs_unmet); then
    state="skipped" code=75
    wlog INFO "failed while ${unmet} is not reachable: recorded as skipped"
fi

# A bare exit code hides the most interesting failure here: this machine powers
# off nightly, so a long job killed mid-run reports 143 and reads like a generic
# error. Naming the signal makes "shut down under me" distinguishable from
# "the job itself failed".
detail=""
if [ "$code" -gt 128 ] && [ "$code" -lt 192 ]; then
    signame=$(kill -l $(( code - 128 )) 2>/dev/null || echo "unknown")
    detail=" (killed by SIG${signame})"
fi

if [ "$state" = "error" ]; then
    # Only on failure, and only here: cron's environment is the usual culprit,
    # but PATH is thousands of characters interactively and would bury every
    # healthy run if it were logged unconditionally.
    wlog ERROR "env: HOME=${HOME} SHELL=${SHELL:-unset} USER=${USER:-unset}"
    wlog ERROR "env: PATH=${PATH}"
    wlog ERROR "run end: exit=${code}${detail} state=${state} duration=${duration}s count=${count/null/none}"
else
    wlog INFO "run end: exit=${code}${detail} state=${state} duration=${duration}s count=${count/null/none}"
fi

# The at-a-glance message: the job's own last meaningful line when it produced
# one, otherwise a statement that it ran, so the dashboard never shows a blank.
last_line=$(sed -n "$((before + 1)),${after}p" "$log_file" \
    | sed 's/^    //' | grep -v '^[[:space:]]*$' | tail -1 || true)
if [ -z "$last_line" ]; then
    last_line="ran, no output (exit ${code}, ${duration}s)"
fi

tmp="$(mktemp)"
jq -n --arg job "$job" --argjson ts "$end_ts" --arg state "$state" \
    --argjson exit_code "$code" --argjson duration "$duration" \
    --arg message "$last_line" --arg log_path "$log_file" --argjson count "$count" \
    '{job: $job, ts: $ts, state: $state, exit_code: $exit_code, duration_s: $duration, message: $message, log_path: $log_path, count: $count}' \
    > "$tmp"
mv "$tmp" "$status_file"

counts_file="${STATE_DIR}/${job}.counts"
if { [ "$state" = no-hit ] || [ "$state" = hit ]; } && { [ "$count" != null ] || [ -f "$counts_file" ]; }; then
    jq -nc --argjson ts "$end_ts" --arg state "$state" --argjson count "$count" \
        '{ts: $ts, state: $state, count: $count}' >>"$counts_file"
    if [ "$(wc -l <"$counts_file")" -gt 1000 ]; then
        counts_tmp=$(mktemp "${counts_file}.XXXXXX")
        tail -n 500 "$counts_file" >"$counts_tmp"
        mv "$counts_tmp" "$counts_file"
    fi
fi

# Surface output only when there is something to say: an `error` or a `hit`.
# A clean no-hit run stays silent, so cron's mailer is not handed a payload on
# every tick. That matters here because sending fails (msmtp passwordeval
# cannot reach the password store under cron), so every emitted byte becomes a
# failed-delivery line in the journal rather than a mail. The full output is
# still written to $log_file above regardless of state, so nothing goes dark.
if [ "$state" != "no-hit" ]; then
    # Replayed out of the log rather than from a variable: the output is
    # streamed straight to the file now, so this slice is the only copy.
    sed -n "$((before + 1)),${after}p" "$log_file" | sed 's/^    //'
fi
# Propagate the real code for anything that did not finish cleanly. `error` was
# the only case here, which meant an `interrupted` run exited 0 and told every
# caller the job had succeeded, hiding the very interruption the state records.
case "$state" in
    error|interrupted|skipped) exit "$code" ;;
esac
exit 0
