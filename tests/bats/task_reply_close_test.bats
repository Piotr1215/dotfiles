#!/usr/bin/env bats

setup() {
  root=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
  hook_source=${REPLY_HOOK_SOURCE:-$HOME/.task/hooks/on-modify-openurl-or-program.py}
  export HOME="$BATS_TEST_TMPDIR/home" TASKDATA="$BATS_TEST_TMPDIR/home/.task" TASKRC="$BATS_TEST_TMPDIR/home/.taskrc"
  export REPLY_TEST_NOTIFY_LOG="$BATS_TEST_TMPDIR/notice"
  mkdir -p "$TASKDATA/hooks" "$HOME/dev" "$BATS_TEST_TMPDIR/bin"
  ln -s "$root" "$HOME/dev/dotfiles"
  cp "$hook_source" "$TASKDATA/hooks/on-modify-openurl-or-program.py"
  chmod +x "$TASKDATA/hooks/on-modify-openurl-or-program.py"
  printf 'data.location=%s\nhooks=on\nconfirmation=off\n' "$TASKDATA" > "$TASKRC"
  cat > "$BATS_TEST_TMPDIR/bin/notify-send" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$REPLY_TEST_NOTIFY_LOG"
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/notify-send"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  unset CODEX_APP_SERVER_SOCKET CODEX_SANDBOX_MODE CODEX_APPROVAL_POLICY CLAUDECODE TW_BACKGROUND PYTEST_CURRENT_TEST
}

task_live() { env -u BATS_TEST_FILENAME task "$@"; }
new_task() {
  task_live rc.confirmation=off add "$1" >/dev/null
  task_live rc.hooks=off rc.json.array=on export | jq -r --arg name "$1" '.[] | select(.description == $name) | .uuid'
}

@test "close shows a pending linked reply and succeeds" {
  owner=$(new_task owner)
  task_live rc.confirmation=off add +piotr +draft draftrow >/dev/null
  draft=$(task_live rc.hooks=off rc.json.array=on export | jq -r '.[] | select(.description == "draftrow") | .uuid')
  task_live "$draft" annotate "task: $owner" >/dev/null
  task_live "$draft" annotate 'draft: hello' >/dev/null
  task_live "$owner" annotate "reply: $draft" >/dev/null
  run task_live rc.confirmation=off "$owner" done
  [ "$status" -eq 0 ]
  for i in {1..30}; do [ -s "$REPLY_TEST_NOTIFY_LOG" ] && break; sleep 0.1; done
  grep -q 'Pending reply.*hello' "$REPLY_TEST_NOTIFY_LOG"
}

@test "close without a reply succeeds without a notice" {
  owner=$(new_task owner)
  run task_live rc.confirmation=off "$owner" done
  [ "$status" -eq 0 ]
  sleep 0.5
  [ ! -e "$REPLY_TEST_NOTIFY_LOG" ]
}

@test "close with a broken reply link succeeds without a notice" {
  owner=$(new_task owner)
  task_live "$owner" annotate 'reply: 11111111-1111-4111-8111-111111111111' >/dev/null
  run task_live rc.confirmation=off "$owner" done
  [ "$status" -eq 0 ]
  sleep 0.5
  [ ! -e "$REPLY_TEST_NOTIFY_LOG" ]
}
