#!/usr/bin/env bats

setup() {
  script="$BATS_TEST_DIRNAME/../../.config/taskwarrior-tui/shortcut-scripts/taskopen-annotation.sh"
  original_path="$PATH"
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  export TUI_TASK_COMMAND="$BATS_TEST_TMPDIR/bin/task" TUI_URL_OPENER="$BATS_TEST_TMPDIR/bin/opener"
  printf '#!/bin/sh\ncat "$BATS_TEST_TMPDIR/task.json"\n' > "$TUI_TASK_COMMAND"
  printf '#!/bin/sh\nprintf "opened:%%s\\n" "$1"\n' > "$TUI_URL_OPENER"
  printf '#!/bin/sh\nprintf "fallback:%%s\\n" "$1"\n' > "$BATS_TEST_TMPDIR/bin/taskopen"
  chmod +x "$TUI_TASK_COMMAND" "$TUI_URL_OPENER" "$BATS_TEST_TMPDIR/bin/taskopen"
}

@test "key 1 opens the first link annotation" {
  echo '[{"annotations":[{"description":"brief: https://other.example"},{"description":"link: https://first.example/page"},{"description":"link: https://second.example"}]}]' > "$BATS_TEST_TMPDIR/task.json"
  run "$script" task-id
  [ "$status" -eq 0 ]
  [ "$output" = 'opened:https://first.example/page' ]
}

@test "key 1 falls back to taskopen when no link exists" {
  echo '[{"annotations":[{"description":"brief: text"}]}]' > "$BATS_TEST_TMPDIR/task.json"
  run "$script" task-id
  [ "$status" -eq 0 ]
  [ "$output" = 'fallback:task-id' ]
}

@test "key 1 returns immediately when the task has nothing to open" {
  export PATH="$original_path"
  command -v task >/dev/null && command -v taskopen >/dev/null || skip 'requires Taskwarrior and taskopen'
  unset TUI_TASK_COMMAND
  export TASKRC="$BATS_TEST_TMPDIR/taskrc"
  export TASKDATA="$BATS_TEST_TMPDIR/taskdata"
  export TASKOPENRC="$BATS_TEST_DIRNAME/../../.taskopenrc"
  mkdir "$TASKDATA"
  printf 'data.location=%s\nhooks=off\nconfirmation=off\n' "$TASKDATA" > "$TASKRC"
  task add 'Task with nothing to open' >/dev/null

  run timeout 5 "$script" 1 </dev/null
  [ "$status" -eq 0 ]
  [[ "$output" == *'No actions applicable.'* ]]
  [[ "$output" != *'Type a file extension'* ]]
}
