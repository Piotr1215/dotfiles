#!/usr/bin/env bats
setup() {
  root="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export HOME="$BATS_TEST_TMPDIR/home" LOG="$BATS_TEST_TMPDIR/log"
  export TUI_NOTICE_COMMAND="$BATS_TEST_TMPDIR/notice"
  export TUI_TASK_COMMAND="$BATS_TEST_TMPDIR/task" TUI_SPAWN_COMMAND="$BATS_TEST_TMPDIR/spawn" TASKWARRIOR_TUI_REPORT=inbox
  mkdir -p "$HOME/.claude/agents" "$HOME/.codex/agents" "$HOME/.config/taskwarrior-tui/shortcut-scripts"
  printf '#!/bin/sh\nprintf "%%s\\n" "$TASK_JSON"\n' > "$TUI_TASK_COMMAND"
  printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "$LOG"\n' > "$TUI_SPAWN_COMMAND"
  printf '#!/bin/sh\necho toggle > "$LOG"\n' > "$HOME/.config/taskwarrior-tui/shortcut-scripts/__toggle_claude_label.sh"
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" > "$LOG.notice"\n' > "$TUI_NOTICE_COMMAND"
  chmod +x "$TUI_NOTICE_COMMAND"
  chmod +x "$TUI_TASK_COMMAND" "$TUI_SPAWN_COMMAND" "$HOME/.config/taskwarrior-tui/shortcut-scripts/__toggle_claude_label.sh"
  uuid=12345678-1234-1234-1234-123456789abc
}
@test "key 5 uses the designated Claude agent" {
  touch "$HOME/.claude/agents/gh-admin.md"
  export TASK_JSON='[{"agent":"gh-admin","description":"Admin task"}]'
  run "$root/scripts/__tui_dispatch.sh" 5 "$uuid"
  [ "$status" -eq 0 ]; grep -Fxq gh-admin "$LOG"; grep -Fxq claude "$LOG"; grep -Fxq piotr "$LOG"; grep -Fxq "$uuid" "$LOG"
}
@test "key 5 uses the runner that owns a Codex agent" {
  touch "$HOME/.codex/agents/example.toml"
  export TASK_JSON='[{"agent":"example","description":"Task"}]'
  run "$root/scripts/__tui_dispatch.sh" 5 "$uuid"
  [ "$status" -eq 0 ]; grep -Fxq codex "$LOG"; grep -Fxq example "$LOG"
}
@test "key 5 retains the toggle when agent is unset or unknown" {
  export TASK_JSON='[{"description":"Task"}]'
  run "$root/scripts/__tui_dispatch.sh" 5 "$uuid"
  [ "$status" -eq 0 ]; [ "$(cat "$LOG")" = toggle ]; [ -z "$output" ]
  export TASK_JSON='[{"agent":"missing","description":"Task"}]'
  run "$root/scripts/__tui_dispatch.sh" 5 "$uuid"
  [ "$status" -eq 0 ]; [ "$(cat "$LOG")" = toggle ]; [[ "$output" == *'Unknown agent: missing'* ]]; grep -Fq 'Unknown agent: missing' "$LOG.notice"
}
