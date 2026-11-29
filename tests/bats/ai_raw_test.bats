#!/usr/bin/env bats
#
# Covers the AR global alias and the ai_raw function behind it. claude is
# stubbed: it prints its arguments and stdin, writes the two startup warnings
# and a real error to stderr, and exits 3. No model is called.

setup() {
	REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
	STUB_BIN="$BATS_TEST_TMPDIR/bin"
	mkdir -p "$STUB_BIN"
	cat >"$STUB_BIN/claude" <<'EOF'
#!/usr/bin/env bash
echo 'Warning: claude.ai MCP servers blocked by enterprise policy: claude.ai Claude Docs, claude.ai Google Drive' >&2
echo 'Warning: this sign-in ends between 2026-12-02 and 2026-12-05 (in 3 days at the earliest).' >&2
echo '[Claude in Chrome] MCP server blocked by enterprise policy: claude-in-chrome' >&2
printf 'arg<%s>\n' "$@"
printf 'stdin<%s>\n' "$(cat)"
exit 3
EOF
	chmod +x "$STUB_BIN/claude"
	# Only the AR alias and its function, not the whole files.
	{
		sed -n '/^alias -g AR=/p' "$REPO_ROOT/.zsh_aliases"
		sed -n '/^ai_raw() {/,/^}/p' "$REPO_ROOT/.zsh_functions"
	} >"$BATS_TEST_TMPDIR/ar.zsh"
}

# The command goes on its own line: zsh expands an alias only in lines read
# after it is defined. stdout, stderr and the pipe's last status land in files.
run_ar() {
	printf 'source %q\n%s\n' "$BATS_TEST_TMPDIR/ar.zsh" "$1" >"$BATS_TEST_TMPDIR/run.zsh"
	code=0
	env PATH="$STUB_BIN:$PATH" zsh -f "$BATS_TEST_TMPDIR/run.zsh" \
		>"$BATS_TEST_TMPDIR/out" 2>"$BATS_TEST_TMPDIR/err" || code=$?
	out=$(<"$BATS_TEST_TMPDIR/out")
	err=$(<"$BATS_TEST_TMPDIR/err")
}

@test "AR drops the denied-connectors warning" {
	run_ar "echo piped AR 'how many?'"
	[[ "$err" != *"MCP servers blocked by enterprise policy"* ]]
}

@test "AR keeps the sign-in warning and real errors, on stderr" {
	run_ar "echo piped AR 'how many?'"
	[[ "$err" == *"this sign-in ends between"* ]]
	[[ "$err" == *"[Claude in Chrome] MCP server blocked by enterprise policy: claude-in-chrome"* ]]
	[[ "$out" != *"sign-in"* ]]
}

@test "AR passes the pipe and every argument to claude -p unchanged" {
	run_ar "echo 'piped text' AR 'two words' '' --output-format json"
	[ "$out" = "$(printf 'arg<%s>\n' -p 'two words' '' --output-format json; echo 'stdin<piped text>')" ]
}

@test "AR returns claude's exit status" {
	run_ar "echo piped AR 'how many?'"
	[ "$code" -eq 3 ]
}

@test "AR stays filtered when stderr is merged into a following pipe" {
	run_ar "setopt multios; echo piped AR 'how many?' 2>&1 | cat"
	[[ "$out" == *"this sign-in ends between"* ]]
	[[ "$out$err" != *"MCP servers blocked by enterprise policy"* ]]
}
