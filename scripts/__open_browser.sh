#!/usr/bin/env bash
set -eo pipefail

# Open the browser for the current ufp mode: Chrome's loft.sh profile in work
# mode, LibreWolf's Home profile in home mode. BROWSER points here, so the mode
# is read when a URL opens, not when a shell starts.
mode_file="${TIMEOFF_MODE_FILE:-/tmp/timeoff_mode}"

# Keep unrelated diagnostics live and replay the zygote messages if Chrome
# fails or starts a new session. Chrome can hand off URLs while its helper starts.
open_chrome() (
    local logs error_fd filter_pid result=0
    logs=$(mktemp -d)
    trap 'rm -rf -- "$logs"' EXIT
    exec {error_fd}> >(
        awk -v zygote="$logs/zygote" '
            /:ERROR:content\/zygote\/zygote_linux\.cc:[0-9]+\] write: Broken pipe \(32\)$/ ||
            /:ERROR:content\/zygote\/zygote_main_linux\.cc:[0-9]+\] Failed sending zygote boot message: Broken pipe \(32\)$/ {
                print >> zygote
                next
            }
            { print; fflush() }
        ' >&2
    )
    filter_pid=$!
    google-chrome --profile-directory="Profile 1" "$@" 2>&"$error_fd" {error_fd}>&- |
        awk -v handoff="$logs/handoff" '
            $0 == "Opening in existing browser session." { print > handoff }
            { print; fflush() }
        ' || result=$?
    exec {error_fd}>&-
    wait "$filter_pid"
    if [[ -s "$logs/zygote" ]] && { (( result != 0 )) || [[ ! -f "$logs/handoff" ]]; }; then
        cat -- "$logs/zygote" >&2
    fi
    return "$result"
)

if [[ -f "$mode_file" ]]; then
    flatpak run io.gitlab.librewolf-community -P "Home" "$@"
else
    open_chrome "$@"
fi
