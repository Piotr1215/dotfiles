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

@test "non-interactive zsh exports the config and rg searches hidden files" {
	mkdir -p "$T/home/.cargo" "$T/zdot" "$T/search/.hidden"
	: >"$T/home/.cargo/env"
	cp "$REPO_ROOT/.ripgreprc" "$T/home/.ripgreprc"
	ln -s "$REPO_ROOT/.zshenv" "$T/zdot/.zshenv"
	echo NEEDLE >"$T/search/.hidden/f"
	run env -u RIPGREP_CONFIG_PATH HOME="$T/home" ZDOTDIR="$T/zdot" zsh -c 'print -r -- "$RIPGREP_CONFIG_PATH"; rg -l NEEDLE "$1"' -- "$T/search"
	[ "$status" -eq 0 ]
	[ "$output" = "$(printf '%s\n' "$T/home/.ripgreprc" "$T/search/.hidden/f")" ]
}

@test "non-interactive zsh does not export a missing config" {
	mkdir -p "$T/home/.cargo" "$T/zdot"
	: >"$T/home/.cargo/env"
	ln -s "$REPO_ROOT/.zshenv" "$T/zdot/.zshenv"
	run env -u RIPGREP_CONFIG_PATH HOME="$T/home" ZDOTDIR="$T/zdot" zsh -c 'print -r -- ${RIPGREP_CONFIG_PATH-unset}'
	[ "$status" -eq 0 ]
	[ "$output" = unset ]
}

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

@test "ignore files exclude decoys with and without the config across search roots" {
	mkdir -p "$T/home/.config/solana" "$T/home/.aws" "$T/home/.ssh" "$T/home/.electrum" "$T/home/visible" "$T/elsewhere"
	for d in .config/solana .aws .ssh .electrum visible; do
		echo NEEDLE >"$T/home/$d/f"
	done
	cp "$REPO_ROOT/.rgignore" "$T/home/.rgignore"
	cp "$REPO_ROOT/.config/.rgignore" "$T/home/.config/.rgignore"
	cd "$T/elsewhere"
	for config in unset set; do
		if [ "$config" = unset ]; then
			unset RIPGREP_CONFIG_PATH
		else
			export RIPGREP_CONFIG_PATH="$REPO_ROOT/.ripgreprc"
		fi
		run hits --hidden --glob '!**/.git/**' "$T/home" "$T/home/.config"
		[ "$status" -eq 0 ]
		[ "$output" = "$T/home/visible/f" ]
	done
}
