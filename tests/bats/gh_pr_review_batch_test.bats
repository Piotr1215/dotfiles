#!/usr/bin/env bats
#
# Covers the commit_id pin in __gh_pr_review_batch.sh: gh is stubbed, nothing reaches GitHub.

SHA=0123456789abcdef0123456789abcdef01234567
OTHER=fedcba9876543210fedcba9876543210fedcba98

setup() {
	SCRIPT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)/scripts/__gh_pr_review_batch.sh"
	STUB="$BATS_TEST_TMPDIR/bin"
	mkdir -p "$STUB"
	cat >"$STUB/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in
	"auth status") exit 0 ;;
	*"headRefOid"*) echo "${LIVE_HEAD:-}" ;;
	*"pr view"*) echo '{"number":7}' ;;
	*"--method POST"*) cat >"$POSTED"; printf '{"id":9,"html_url":"u","state":"COMMENTED","commit_id":"%s"}\n' "${RESPONSE_COMMIT:-}" ;;
esac
STUB
	chmod +x "$STUB/gh"
	export PATH="$STUB:$PATH" POSTED="$BATS_TEST_TMPDIR/posted"
	unset AGENT_PR_REVIEW
}

review_json() {
	printf '{"pr_number":7,"repository":"o/r","review_body":"b","review_type":"COMMENT"%s}' "$1" >"$BATS_TEST_TMPDIR/r.json"
}

@test "dry run carries commit_id into the payload" {
	review_json ",\"commit_id\":\"$SHA\""
	run "$SCRIPT" "$BATS_TEST_TMPDIR/r.json" --dry-run
	[ "$status" -eq 0 ]
	[ "$(sed 1d <<<"$output" | jq -r .commit_id)" = "$SHA" ]
}

@test "dry run without commit_id leaves the payload unpinned" {
	review_json ""
	run "$SCRIPT" "$BATS_TEST_TMPDIR/r.json" --dry-run
	[ "$status" -eq 0 ]
	[ "$(sed 1d <<<"$output" | jq 'has("commit_id")')" = false ]
}

@test "a review worker must supply commit_id" {
	review_json ""
	AGENT_PR_REVIEW=1 run "$SCRIPT" "$BATS_TEST_TMPDIR/r.json" --dry-run
	[ "$status" -ne 0 ]
	[[ "$output" == *"commit_id"*"required"* ]]
}

@test "a malformed commit_id is rejected" {
	review_json ',"commit_id":"main"'
	run "$SCRIPT" "$BATS_TEST_TMPDIR/r.json" --dry-run
	[ "$status" -ne 0 ]
	[[ "$output" == *"Invalid commit_id"* ]]
}

@test "submit stops when the live head moved off the reviewed sha" {
	review_json ",\"commit_id\":\"$SHA\""
	LIVE_HEAD=$OTHER run "$SCRIPT" "$BATS_TEST_TMPDIR/r.json"
	[ "$status" -ne 0 ]
	[[ "$output" == *"PR head moved"* ]]
	[ ! -e "$POSTED" ]
}

@test "submit posts commit_id and verifies the review landed on it" {
	review_json ",\"commit_id\":\"$SHA\""
	LIVE_HEAD=$SHA RESPONSE_COMMIT=$SHA run "$SCRIPT" "$BATS_TEST_TMPDIR/r.json"
	[ "$status" -eq 0 ]
	[ "$(jq -r .commit_id "$POSTED")" = "$SHA" ]
	[[ "$output" == *"COMMIT:$SHA"* ]]
}

@test "a review recorded on a different commit is an error" {
	review_json ",\"commit_id\":\"$SHA\""
	LIVE_HEAD=$SHA RESPONSE_COMMIT=$OTHER run "$SCRIPT" "$BATS_TEST_TMPDIR/r.json"
	[ "$status" -ne 0 ]
	[[ "$output" == *"not the reviewed"* ]]
}
