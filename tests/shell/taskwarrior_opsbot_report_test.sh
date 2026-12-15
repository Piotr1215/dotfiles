#!/usr/bin/env bash
# The opsbot report lists Ops Bot's hidden open tasks and its recent finished
# ones, under the real .taskrc, and nothing from Piotr's own board.
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
test_data="$(mktemp -d /tmp/taskwarrior-opsbot-report-test.XXXXXX)"
trap 'rm -rf "$test_data"' EXIT
export TASKRC="$repo_root/.taskrc"

task_cmd=(task rc.data.location="$test_data" rc.hooks=off rc.confirmation=off rc.verbose=nothing rc.defaultwidth=300)

# fail prints a reason and exits non-zero.
fail() {
  echo "FAIL: $*" >&2
  exit 1
}

"${task_cmd[@]}" add +work +opsbot wait:2099-01-01 linear_status:Parked linear_issue_id:OPS-1 "bot parked proof" >/dev/null 2>&1
"${task_cmd[@]}" add +work +opsbot +review wait:2099-01-01 "linear_status:In Review" linear_issue_id:OPS-2 "bot review proof" >/dev/null 2>&1
"${task_cmd[@]}" add +work +opsbot linear_issue_id:OPS-3 "bot done proof" >/dev/null 2>&1
"${task_cmd[@]}" linear_issue_id:OPS-3 done >/dev/null 2>&1
"${task_cmd[@]}" add +work +opsbot linear_issue_id:OPS-4 "bot old proof" >/dev/null 2>&1
"${task_cmd[@]}" linear_issue_id:OPS-4 done >/dev/null 2>&1
"${task_cmd[@]}" linear_issue_id:OPS-4 modify end:today-30d >/dev/null 2>&1
"${task_cmd[@]}" add +work linear_issue_id:OPS-5 "piotr own proof" >/dev/null 2>&1

out=$("${task_cmd[@]}" opsbot 2>/dev/null)
for want in "bot parked proof" "bot review proof" "bot done proof" "Parked" "In Review"; do
  grep -Fq "$want" <<<"$out" || fail "opsbot report lacks '$want'"
done
for unwanted in "bot old proof" "piotr own proof"; do
  ! grep -Fq "$unwanted" <<<"$out" || fail "opsbot report shows '$unwanted'"
done

# Open work comes before finished work.
open_line=$(grep -n "bot parked proof" <<<"$out" | cut -d: -f1)
done_line=$(grep -n "bot done proof" <<<"$out" | cut -d: -f1)
((open_line < done_line)) || fail "finished task sorts above open work"

# The hidden rows stay off the board the work context shows.
board=$("${task_cmd[@]}" current 2>/dev/null || true)
! grep -Fq "bot parked proof" <<<"$board" || fail "hidden Ops Bot task is on the current report"

# The tui picker lists the report without the work context.
grep -Fqx "uda.taskwarrior-tui.report.opsbot.context=none" "$repo_root/.taskrc"

# The sync stamps the tag and the status the report reads.
grep -Fq '+opsbot wait:2099-01-01' "$repo_root/scripts/__github_issue_sync.sh"
grep -Fq '"linear_status:$issue_status"' "$repo_root/scripts/__github_issue_sync.sh"

printf '%s\n' "taskwarrior opsbot report tests passed"
