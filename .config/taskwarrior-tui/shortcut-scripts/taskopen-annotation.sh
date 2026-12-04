#!/usr/bin/env bash
# PROJECT: task-resume-annotations
# See: ~/.claude/commands/ops-annotate-task.md, ~/.claude/scripts/__taskopen_claude_resume.sh
# Issue: https://github.com/Piotr1215/claude/issues/42
# Opens annotations via taskopen
#
# Deliberately does nothing after taskopen. Tiling used to live here, which
# meant every annotation type rearranged the desktop, even a file opened in
# nvim. Each opener now owns its own layout: __taskopen_url_open.sh tiles
# browser + terminal for url/link/pr, __slack_open.sh tiles Slack beside the
# terminal, and file, note, brief and claude annotations leave the windows
# alone.
set -euo pipefail

task_bin=${TUI_TASK_COMMAND:-task}
url_opener=${TUI_URL_OPENER:-"$HOME/dev/dotfiles/scripts/__taskopen_url_open.sh"}
task_json=$("$task_bin" rc.context=none rc.hooks=off "$1" export)
url=$(jq -r '[.[0].annotations[]?.description | select(test("^\\s*link:\\s*https?://"; "i")) | capture("^\\s*link:\\s*(?<url>https?://[^\\s]+)"; "i").url] | first // empty' <<<"$task_json")
if [[ -n "$url" ]]; then exec "$url_opener" "$url"; fi
exec taskopen "$1"
