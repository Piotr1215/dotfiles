#!/usr/bin/env bats
# `ms task start --maintenance` must start Gordon and Kendra in maintenance mode
# and nothing of their normal shift. Everything here renders with `tmuxinator
# debug`, which prints the start script and runs nothing; a refusal happens
# while the file is read, before any session exists.

setup() {
	command -v tmuxinator >/dev/null || skip "tmuxinator is not installed"
	CONFIG="${BATS_TEST_DIRNAME}/../../.config/tmuxinator/task.yml"
	# tmuxinator asks tmux for the open sessions while it renders, so this one
	# answers from OPEN_SESSION and never from the live server.
	mkdir -p "$BATS_TEST_TMPDIR/bin"
	printf '#!/bin/sh\ncase "$*" in *-V*) echo "tmux 3.4" ;; *) echo "$OPEN_SESSION" ;; esac\n' >"$BATS_TEST_TMPDIR/bin/tmux"
	chmod +x "$BATS_TEST_TMPDIR/bin/tmux"
	export OPEN_SESSION="" PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

render() { tmuxinator debug -p "$CONFIG" "$@"; }

@test "the maintenance word, in every form, starts only the maintenance session" {
	local form
	for form in "start --maintenance" "--maintenance" "maintenance" "start --maintenance --no-attach"; do
		# shellcheck disable=SC2086
		run render $form
		[ "$status" -eq 0 ]
		[[ "$output" == *"new-session -d -s ufp-maintenance -n maintenance"* ]]
		[[ "$output" == *"__ufp_maintenance.py\\ boot\\ gordon\\ --run\\ "* ]]
		[[ "$output" == *"__ufp_maintenance.py\\ boot\\ kendra\\ --run\\ "* ]]
		# Nothing of the shift: no session named task, no launcher, no board.
		# tmux matches -t by prefix, so a name that begins with task would pass for it.
		[[ "$output" != *"new-session -d -s task"* ]]
		[[ "$output" != *"Start\\ your\\ shift"* ]]
		[[ "$output" != *"tuiw"* ]]
	done
}

@test "both panes share one run, so Gordon reads the Kendra report of this start" {
	run render --maintenance
	local runs
	runs="$(grep -oE '[0-9]{8}-[0-9]{6}' <<<"$output" | sort -u | wc -l)"
	[ "$runs" -eq 1 ]
}

@test "a second start checks again instead of showing the old reports" {
	OPEN_SESSION="ufp-maintenance: 1 windows" run render --maintenance
	[ "$status" -eq 0 ]
	[[ "$output" != *"new-session"* ]]
	[[ "$output" == *"__ufp_maintenance.py again --run "* ]]
}

@test "a start without the word is the normal shift" {
	local form
	for form in "" "start"; do
		# shellcheck disable=SC2086
		run render $form
		[ "$status" -eq 0 ]
		[[ "$output" == *"new-session -d -s task -n todo"* ]]
		[[ "$output" == *"Start\\ your\\ shift"* ]]
		[[ "$output" != *"maintenance"* ]]
	done
}

@test "a mistyped flag is refused, it never starts a normal shift" {
	local form
	for form in "--maintenence" "start maintenanc" "--maintenance=yes" "mode=maintenance" "--maintenance extra"; do
		# shellcheck disable=SC2086
		run render $form
		[ "$status" -ne 0 ]
		[[ "$output" == *"task takes only --maintenance"* ]]
		[[ "$output" != *"new-session"* ]]
	done
}

@test "the ms function hands the word through" {
	command -v zsh >/dev/null || skip "zsh is not installed"
	run zsh -fc "$(sed -n '/^function ms()/,/^}/p' "${BATS_TEST_DIRNAME}/../../.zsh_functions")
tmuxinator() { print -r -- \"\$*\" }
ms task start --maintenance"
	[ "$output" = "start task start --maintenance" ]
}
