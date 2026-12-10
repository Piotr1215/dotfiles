#!/usr/bin/env bash
set -eo pipefail
slot=${1:?slot required}; shift
uuid=${1:-}
root=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
task_bin=${TUI_TASK_COMMAND:-task}
if [[ "$slot" == 1 ]]; then exec "$HOME/.config/taskwarrior-tui/shortcut-scripts/taskopen-annotation.sh" "$@"; fi
# Key 2 opens the selected task's reply in every report.
if [[ "$slot" == 2 ]]; then exec "$root/__tui_reply.py" "$@"; fi
# Key 9 defers selected tasks in every report, without needing a tag lookup.
if [[ "$slot" == 9 ]]; then exec "$root/__tui_defer_task.sh" "$@"; fi
# Key 0 jumps to the selected task's agent session in every report.
if [[ "$slot" == 0 ]]; then exec "$root/__tui_jump_agent.sh" "$@"; fi
case "$slot" in
  3) exec "$root/__github_issue_sync.sh" "$@" ;;
  4) exec "$HOME/.claude/scripts/__live_exec.sh" "$HOME/.claude/scripts/__spawn_claude_directive.sh" "$@" ;;
  5)
    if [[ -n "$uuid" ]]; then
      task_json=$("$task_bin" rc.context=none rc.hooks=off "$uuid" export)
      agent=$(jq -r '.[0].agent // empty' <<< "$task_json")
      if [[ -n "$agent" ]]; then
        runner=
        if [[ "$agent" =~ ^[a-zA-Z0-9_-]+$ && -f "$HOME/.claude/agents/$agent.md" ]]; then
          runner=claude
        elif [[ "$agent" =~ ^[a-zA-Z0-9_-]+$ && -f "$HOME/.codex/agents/$agent.toml" ]]; then
          runner=codex
        fi
        if [[ -n "$runner" ]]; then
          description=$(jq -r '.[0].description // empty' <<< "$task_json")
          repo=$(jq -r '.[0].repo // empty' <<< "$task_json")
          cwd="$HOME/loft/no-repo"
          [[ -d "$cwd" ]] || cwd="$HOME/.claude"
          if [[ "$repo" =~ ^[a-zA-Z0-9_.-]+$ && "$repo" != . && "$repo" != .. ]]; then
            for base in "$HOME/loft" "$HOME/dev"; do
              [[ ! -d "$base/$repo" ]] || { cwd="$base/$repo"; break; }
            done
          fi
          spawn=${TUI_SPAWN_COMMAND:-$HOME/.claude/scripts/__spawn_agent.sh}
          spawn_command=("$spawn")
          if [[ $spawn == "$HOME/.claude/scripts/__spawn_agent.sh" ]]; then
            spawn_command=("$HOME/.claude/scripts/__live_exec.sh" "$spawn")
          fi
          exec "${spawn_command[@]}" --name "task-${uuid:0:8}" --runner "$runner" --agent "$agent" --origin piotr --cwd "$cwd" --task "$uuid" --desc "$description" --prompt "Work on the selected Taskwarrior task, including its annotations: $uuid. $description"
        fi
        printf 'Unknown agent: %s; using the usual key 5 action\n' "$agent" >&2
        "${TUI_NOTICE_COMMAND:-notify-send}" "Unknown agent: $agent; using the usual key 5 action" 2>/dev/null || true
      fi
    fi
    exec "$HOME/.config/taskwarrior-tui/shortcut-scripts/__toggle_claude_label.sh" "$@" ;;

  6) exec "$HOME/.config/taskwarrior-tui/shortcut-scripts/__toggle_codex_label.sh" "$@" ;;
  7) exec "$root/__toggle_linear_backlog.sh" "$@" ;;
  8) exec "$root/__create_linear_issue.sh" "$@" ;;
  *) echo 'Unknown shortcut' >&2; exit 2 ;;
esac
