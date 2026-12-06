#!/usr/bin/env bats
#
# Pins the exclusions in .ripgreprc. Agent shells read this file, and with
# --hidden every walk of $HOME would reach credential stores and drown hits in
# .git objects. Each excluded directory must stay out at any depth and from any
# starting point (a parent path, an absolute path), while a directory named
# explicitly is still searched. The fixture is a fake tree; no real credential
# directory is read.

setup() {
	REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
	export RIPGREP_CONFIG_PATH="$REPO_ROOT/.ripgreprc"
	T="$BATS_TEST_TMPDIR/tree"
	for d in .git sub/.git .ssh a/b/.ssh .gnupg .password-store .aws .config/app/.aws .electrum solana a/solana keep my.aws xsolana; do
		mkdir -p "$T/$d"
		echo NEEDLE >"$T/$d/f"
	done
}

hits() { rg -l NEEDLE "$@" | sort; }

@test "excluded directories stay out from the root, at any depth" {
	cd "$T"
	run hits
	[ "$status" -eq 0 ]
	[ "$output" = "$(printf '%s\n' keep/f my.aws/f xsolana/f)" ]
}

@test "excluded directories stay out from a subdirectory walking its parent" {
	cd "$T/keep"
	run hits ..
	[ "$output" = "$(printf '%s\n' ../keep/f ../my.aws/f ../xsolana/f)" ]
}

@test "excluded directories stay out on an absolute path" {
	run hits "$T"
	[ "$output" = "$(printf '%s\n' "$T/keep/f" "$T/my.aws/f" "$T/xsolana/f")" ]
}

@test "a directory named explicitly is still searched" {
	cd "$T"
	run hits sub/.git .ssh
	[ "$output" = "$(printf '%s\n' .ssh/f sub/.git/f)" ]
}
