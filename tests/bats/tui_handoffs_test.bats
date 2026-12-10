#!/usr/bin/env bats
load helpers/git_crypt
setup() {
  root="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  export TUI_TASK_COMMAND="$BATS_TEST_TMPDIR/task" TUI_TMUX_COMMAND="$BATS_TEST_TMPDIR/tmux" LOG="$BATS_TEST_TMPDIR/log"
  export TASKWARRIOR_TUI_REPORT=handoffs
  uuid=12345678-1234-1234-1234-123456789abc
  cat > "$TUI_TASK_COMMAND" <<'MOCK'
#!/usr/bin/env bash
if [[ "$*" == *export ]]; then
  if [[ -n "${TASK_JSON:-}" ]]; then printf '%s\n' "$TASK_JSON"; else printf '%s\n' '[{"uuid":"12345678-1234-1234-1234-123456789abc","description":"Test task","repo":"no-repo"}]'; fi
else
  printf '%s\n' "$*" >> "$LOG"
fi
MOCK
  cat > "$TUI_TMUX_COMMAND" <<'MOCK'
#!/usr/bin/env bash
if [[ "$1" == list-panes ]]; then echo '%42 triage'; else printf '%s\n' "$*" >> "$LOG"; printf '%s' "$5" > "$LOG.payload"; printf '%s\0' "$@" > "$LOG.argv"; fi
MOCK
  export TUI_TW_WRAPPER="$BATS_TEST_TMPDIR/tw"
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "$LOG"\n' > "$TUI_TW_WRAPPER"
  chmod +x "$TUI_TASK_COMMAND" "$TUI_TMUX_COMMAND" "$TUI_TW_WRAPPER"
}


@test "later opens a wait-date popup without messaging or completing" {
  skip_if_encrypted "$root/.taskrc"
  run "$root/scripts/__tui_dispatch.sh" 9 "$uuid"
  [ "$status" -eq 0 ]
  grep -Fq 'display-popup' "$LOG"
  grep -Fq 'Show tasks later' "$LOG"
  grep -Fq -- "--defer $uuid" "$LOG"
  ! grep -Eq '(paste-buffer|switch-client|^done )' "$LOG"
  grep -E '^uda.taskwarrior-tui.legend.handoffs=.*9 later' "$root/.taskrc"
  grep -E '^uda.taskwarrior-tui.legend.default=.*9 later' "$root/.taskrc"
}
@test "key 9 opens later for any report before any handoff lookup" {
  for report in inbox current backlog byrepo byproject handoffs custom; do
    rm -f "$LOG"
    export TASKWARRIOR_TUI_REPORT="$report"
    run "$root/scripts/__tui_dispatch.sh" 9 "$uuid"
    [ "$status" -eq 0 ]
    grep -Fq 'Show tasks later' "$LOG"
    grep -Fq -- "--defer $uuid" "$LOG"
    ! grep -Eq '(paste-buffer|switch-client|^done |^modify |^export)' "$LOG"
  done
  unset TASKWARRIOR_TUI_REPORT
  run "$root/scripts/__tui_dispatch.sh" 9 "$uuid"
  [ "$status" -eq 0 ]; grep -Fq 'Show tasks later' "$LOG"
}



@test "key 4 opens the spawn dialog for the selected handoff without Gordon's pane" {
  source_scripts="$HOME/.claude/scripts"
  export HOME="$BATS_TEST_TMPDIR/home" CLAUDE_LIVE_ROOT="$BATS_TEST_TMPDIR/live"
  mkdir -p "$HOME/.claude/scripts" "$CLAUDE_LIVE_ROOT/current/scripts"
  cp "$source_scripts/__live_exec.sh" "$source_scripts/__lib_hook_live.sh" "$HOME/.claude/scripts/"
  printf '#!/usr/bin/env bash\nif [[\n' > "$HOME/.claude/scripts/__spawn_claude_directive.sh"
  printf '#!/usr/bin/env bash\nprintf "spawn %%s\\n" "$*" >> "$LOG"\n' > "$CLAUDE_LIVE_ROOT/current/scripts/__spawn_claude_directive.sh"
  chmod +x "$HOME/.claude/scripts/__spawn_claude_directive.sh" "$CLAUDE_LIVE_ROOT/current/scripts/__spawn_claude_directive.sh"
  run "$root/scripts/__tui_dispatch.sh" 4 "$uuid"
  [ "$status" -eq 0 ]; grep -qx "spawn $uuid" "$LOG"
  ! grep -Eq '(paste-buffer|switch-client|annotate)' "$LOG"
}




@test "slot 2 on a handoff row finds where to reply on the first press without touching it" {
  export TUI_REPLY_LOCK_DIR="$BATS_TEST_TMPDIR/locks" REPLY_LOG="$BATS_TEST_TMPDIR/reply"
  export REPLY_JOB_BIN="$BATS_TEST_TMPDIR/job" REPLY_DESK_BIN="$BATS_TEST_TMPDIR/desk"
  cat > "$REPLY_JOB_BIN" <<'MOCK'
#!/usr/bin/env bash
printf 'job %s\n' "$*" >> "$REPLY_LOG"
case "$1" in list) echo '[]' ;; from-task) echo '{"state":"ok","key":"job-1","action":"opened"}' ;; esac
MOCK
  printf '#!/bin/sh\nprintf "desk %%s\\n" "$*" >> "$REPLY_LOG"\n' > "$REPLY_DESK_BIN"
  chmod +x "$REPLY_JOB_BIN" "$REPLY_DESK_BIN"
  run "$root/scripts/__tui_dispatch.sh" 2 "$uuid"
  [ "$status" -eq 0 ]
  [ "$output" = "Finding where to reply: Test task" ]
  for _ in $(seq 100); do grep -qx 'desk --key job-1' "$REPLY_LOG" 2>/dev/null && break; sleep 0.1; done
  grep -qx "job from-task $uuid" "$REPLY_LOG"
  grep -qx 'desk --key job-1' "$REPLY_LOG"
  [ ! -e "$LOG" ]
}
@test "slot 7 toggles the Linear backlog and slot 0 jumps to the agent" {
  skip_if_encrypted "$root/.taskrc"
  grep -qx 'uda.taskwarrior-tui.shortcuts.0=~/dev/dotfiles/scripts/__tui_shortcut_0.sh' "$root/.taskrc"
  grep -qx 'uda.taskwarrior-tui.shortcuts.7=~/dev/dotfiles/scripts/__tui_shortcut_7.sh' "$root/.taskrc"
  grep -aE '^uda.taskwarrior-tui.legend.default=0 jump .*7 backlog' "$root/.taskrc"
  grep -Fq '7) exec "$root/__toggle_linear_backlog.sh"' "$root/scripts/__tui_dispatch.sh"
}
@test "slot 2 is a configured foreground shortcut" {
  skip_if_encrypted "$root/.taskrc"
  grep -q '^uda.taskwarrior-tui.shortcuts.2=~/dev/dotfiles/scripts/__tui_shortcut_2.sh$' "$root/.taskrc"
  grep -q '^uda.taskwarrior-tui.shortcuts.background=0,5,6,9$' "$root/.taskrc"
}

@test "handoffs legend lists the brief shortcut" {
  skip_if_encrypted "$root/.taskrc"
  grep -a '^uda.taskwarrior-tui.legend.handoffs=' "$root/.taskrc" | grep -q 'b brief'
}


@test "projects and retired reports use the normal keys regardless of tag" {
  stub="$BATS_TEST_TMPDIR/scripts"
  mkdir -p "$stub"
  cp "$root/scripts/__tui_dispatch.sh" "$stub/"
  printf '#!/bin/sh\necho "sync $*" >> "$LOG"\n' > "$stub/__github_issue_sync.sh"
  chmod +x "$stub"/*.sh
  export TASK_JSON='[{"tags":["piotr"]}]'
  for report in myprojects handoffs handoffs-area handoffs-kind handoffs-issue handoffs-slack; do
    export TASKWARRIOR_TUI_REPORT="$report"
    run "$stub/__tui_dispatch.sh" 3 "$uuid"
    [ "$status" -eq 0 ]
  done
  [ "$(wc -l < "$LOG")" -eq 6 ]
  ! grep -vFx "sync $uuid" "$LOG"
}
