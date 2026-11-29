#!/usr/bin/env bats
#
# Covers __shell_output.sh without a display: xdotool, xclip, xprop and rofi are
# stand-ins. rofi types $TYPED, or is left with Esc when that is unset. zsh is real.

setup() {
	REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
	SHELL_OUTPUT="$REPO_ROOT/scripts/__shell_output.sh"
	SPY="$BATS_TEST_TMPDIR/spy"; BIN="$BATS_TEST_TMPDIR/bin"
	export SPY HOME="$BATS_TEST_TMPDIR/home" ZDOTDIR="$BATS_TEST_TMPDIR/home" XDG_RUNTIME_DIR="$BATS_TEST_TMPDIR" VALUE_PICKER_RESTORE_DELAY=30 ROFI_PICKER_MONITOR_HEIGHT=1000
	mkdir -p "$SPY" "$BIN" "$HOME/project"
	printf 'echo noise at the start >&2\nalias -g TWICE="; echo again"\nalias hello="echo hello from an alias"\n' > "$HOME/.zshrc"
	printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" > "$SPY/rofi"\n[ -n "${TYPED+x}" ] || exit 1\nprintf "%%s\\n" "$TYPED"\n' > "$BIN/rofi"
	printf '#!/usr/bin/env bash\necho "$*" >> "$SPY/keys"\ncase "$1" in getactivewindow) echo 42 ;; getwindowpid) echo 7 ;; esac\n' > "$BIN/xdotool"
	printf '#!/usr/bin/env bash\ncase "$*" in *TARGETS*) exit 1 ;; *-o*) exit 0 ;; esac\ncommand cat > "$SPY/pasted"\n' > "$BIN/xclip"
	printf '#!/usr/bin/env bash\necho "WM_CLASS = \\"${WINDOW_CLASS:-slack}\\""\n' > "$BIN/xprop"
	printf '#!/usr/bin/env bash\necho "$2" >> "$SPY/notes"\n' > "$BIN/notify-send"
	chmod +x "$BIN"/*; export PATH="$BIN:$PATH"
}

lands() { TYPED="$1" run "$SHELL_OUTPUT" "${2:-0}" 3>&-; [ "$status" -eq 0 ]; [ "$(command cat "$SPY/pasted")" = "$3 " ]; }

@test "what the command prints lands where the word was" {
	lands 'printf "one\ntwo\n\n"' 7 $'one\ntwo'
	[ "$(grep '^key' "$SPY/keys" | head -n 1)" = "key --clearmodifiers$(printf ' BackSpace%.0s' {1..7})" ]
	[ "$(grep '^key' "$SPY/keys" | tail -n 1)" = 'key --clearmodifiers shift+Insert' ]
}

@test "pipes, quotes and the person's own aliases work, global ones too" {
	lands 'echo "a b" | tr a-z A-Z' 0 'A B'
	lands 'hello' 0 'hello from an alias'
	lands 'echo one TWICE' 0 $'one\nagain'
}

@test "errors land with the output, what zsh says at its start does not" {
	lands 'echo out; echo err >&2; false' 0 $'out\nerr'
}

@test "colours and control characters are dropped" {
	lands "printf '\\033[1;31mred\\033[0m \\033]8;;http://x\\033\\\\link\\033]8;;\\007\\r\\n\\tb\\007'" 0 $'red link\n\tb'
}

@test "Esc or an empty line lands nothing, and stops a chain" {
	run "$SHELL_OUTPUT" 7; [ "$status" -eq 0 ]; [ ! -e "$SPY/pasted" ]
	! grep -q '^key' "$SPY/keys"
	SHORTCUT_CHAIN=1 run "$SHELL_OUTPUT" 7; [ "$status" -eq 130 ]
	TYPED='  ' SHORTCUT_CHAIN=1 run "$SHELL_OUTPUT" 7; [ "$status" -eq 130 ]
	[ ! -e "$SPY/pasted" ]
}

@test "a command that prints nothing, too much or never ends says so and keeps the word" {
	export SHORTCUT_CHAIN=1
	TYPED='exit 3' run "$SHELL_OUTPUT" 7; [ "$status" -eq 130 ]; grep -q 'printed nothing (exit 3): exit 3' "$SPY/notes"
	TYPED='seq 30000' run "$SHELL_OUTPUT" 7; [ "$status" -eq 130 ]; grep -q 'over 100 kB' "$SPY/notes"
	TYPED='echo early; sleep 20' SHELL_OUTPUT_LIMIT=1 run "$SHELL_OUTPUT" 7; [ "$status" -eq 130 ]; grep -q 'Stopped after 1 seconds' "$SPY/notes"
	TYPED='command cat' SHELL_OUTPUT_LIMIT=5 run "$SHELL_OUTPUT" 7; [ "$status" -eq 130 ]; grep -q 'printed nothing (exit 0): command cat' "$SPY/notes"
	[ ! -e "$SPY/pasted" ]; ! grep -q '^key' "$SPY/keys"
}

@test "in a terminal it runs in the folder of the program in front, elsewhere at home" {
	(cd "$HOME/project"; exec sleep 8) 3>&- > /dev/null 2>&1 & pid=$!
	printf '#!/usr/bin/env bash\ncase "$*" in *tty=*) echo pts/9 ;; *) printf "1 Ss\\n%s S+\\n" ;; esac\n' "$pid" > "$BIN/ps"
	printf '#!/usr/bin/env bash\necho 8\n' > "$BIN/pgrep"; printf '#!/usr/bin/env bash\nexit 1\n' > "$BIN/tmux"; chmod +x "$BIN"/*
	WINDOW_CLASS=Alacritty lands pwd 0 "$HOME/project"
	grep -qx '~/project' "$SPY/rofi"
	WINDOW_CLASS=firefox lands pwd 0 "$HOME"
}

@test "the word can be part of a chain" {
	grep -q SHORTCUT_CHAIN "$SHELL_OUTPUT"
}
