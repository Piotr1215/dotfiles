#!/usr/bin/env bats

setup() {
  export TASKDATA="$BATS_TEST_TMPDIR/data" TASKRC="$BATS_TEST_TMPDIR/taskrc"
  mkdir -p "$TASKDATA"
  printf "data.location=%s\nhooks=off\nconfirmation=off\n" "$TASKDATA" > "$TASKRC"
  root=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
  task rc.hooks=off rc.confirmation=off add 'fixture owner' >/dev/null
  owner=$(task rc.hooks=off rc.json.array=on export | jq -r '.[] | select(.description == "fixture owner") | .uuid')
  task rc.hooks=off rc.confirmation=off add +piotr +draft 'fixture draft' >/dev/null
  draft=$(task rc.hooks=off rc.json.array=on export | jq -r '.[] | select(.description == "fixture draft") | .uuid')
  task rc.hooks=off "$draft" annotate "task: $owner" >/dev/null
  task rc.hooks=off "$draft" annotate 'draft: hello' >/dev/null
  task rc.hooks=off "$owner" annotate "reply: $draft" >/dev/null
}

has_reply() {
  task rc.hooks=off rc.json.array=on "$owner" export | jq -e '.[0].tags | index("reply") != null' >/dev/null
}

@test "linked reply adds and completed draft removes the marker" {
  run "$root/scripts/__task_reply_reconcile.py" "$owner"
  [ "$status" -eq 0 ]
  has_reply
  task rc.hooks=off rc.confirmation=off "$draft" done >/dev/null
  run "$root/scripts/__task_reply_reconcile.py" "$draft"
  [ "$status" -eq 0 ]
  ! has_reply
}

@test "deleted draft removes the marker" {
  "$root/scripts/__task_reply_reconcile.py" "$owner"
  has_reply
  task rc.hooks=off rc.confirmation=off "$draft" delete >/dev/null
  run "$root/scripts/__task_reply_reconcile.py" "$draft"
  [ "$status" -eq 0 ]
  ! has_reply
}

@test "sent annotation clears an on-task draft marker" {
  task rc.hooks=off rc.confirmation=off "$draft" done >/dev/null
  task rc.hooks=off "$owner" annotate 'draft: own message' >/dev/null
  "$root/scripts/__task_reply_reconcile.py" "$owner"
  has_reply
  task rc.hooks=off "$owner" annotate 'sent: posted' >/dev/null
  run "$root/scripts/__task_reply_reconcile.py" "$owner"
  [ "$status" -eq 0 ]
  ! has_reply
}
