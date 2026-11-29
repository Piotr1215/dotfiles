#!/usr/bin/env bats
#
# Covers __text_rewrite.sh on a simulated text field: a file that the stubbed
# xdotool and xclip read and write as Ctrl+A, Ctrl+C and Shift+Insert would.
# alacritty runs its command in place, and nvim is the person in the box: it
# writes $PROMPT_TYPED, or leaves with :cq when that is unset.

setup() {
	REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
	REWRITE="$REPO_ROOT/scripts/__text_rewrite.sh"
	SPY="$BATS_TEST_TMPDIR/spy"
	BIN="$BATS_TEST_TMPDIR/bin"
	FIELD="$SPY/field"
	export TEXT_FILTERS_DIR="$BATS_TEST_TMPDIR/filters"
	export XDG_RUNTIME_DIR="$BATS_TEST_TMPDIR/run" XDG_STATE_HOME="$BATS_TEST_TMPDIR/state"
	export SPY FIELD
	mkdir -p "$SPY" "$BIN" "$TEXT_FILTERS_DIR" "$XDG_RUNTIME_DIR"
	printf '\n\nthe rules\n' > "$TEXT_FILTERS_DIR/prompt.md"

	command cat > "$BIN/xdotool" <<-'STUB'
		#!/usr/bin/env bash
		echo "$*" >> "$SPY/keys"
		case "$*" in
		getactivewindow) echo 42 ;;
		*"ctrl+a ctrl+c") [ -s "$FIELD" ] && cp "$FIELD" "$SPY/clipboard"; echo text > "$SPY/kind"
			[ ! -e "$SPY/html" ] || echo html > "$SPY/kind" ;;
		*"ctrl+a shift+Insert") cp "$SPY/clipboard" "$FIELD"; cp "$SPY/target" "$SPY/pasted_target" ;;
		esac
		exit 0
	STUB
	command cat > "$BIN/xclip" <<-'STUB'
		#!/usr/bin/env bash
		target=-; out=0
		while [ $# -gt 0 ]; do case "$1" in -t) target="$2"; shift ;; -o) out=1 ;; esac; shift; done
		if [ $out = 1 ]; then
			case "$target" in
			TARGETS) echo UTF8_STRING; [ ! -e "$SPY/html" ] || echo text/html ;;
			text/html) command cat "$SPY/html" ;;
			*) command cat "$SPY/clipboard" 2>/dev/null ;;
			esac
			exit 0
		fi
		command cat > "$SPY/clipboard"; printf '%s' "$target" > "$SPY/target"
	STUB
	printf '#!/usr/bin/env bash\necho "WM_CLASS = \\"${WINDOW_CLASS:-slack}\\""\n' > "$BIN/xprop"
	printf '#!/usr/bin/env bash\necho "dimensions: 1000x800 pixels"\n' > "$BIN/xdpyinfo"
	printf '#!/usr/bin/env bash\necho "$2" >> "$SPY/notes"\n' > "$BIN/notify-send"
	printf '#!/usr/bin/env bash\ntouch "$SPY/window"\nwhile [ "$1" != -e ]; do shift; done; shift; "$@"\n' > "$BIN/alacritty"
	command cat > "$BIN/nvim" <<-'STUB'
		#!/usr/bin/env bash
		[ -n "${PROMPT_TYPED+x}" ] || exit 1
		for a in "$@"; do case "$a" in *prompt.md) prompt="$a" ;; esac; done
		printf '%s\n' "$PROMPT_TYPED" | command cat - "$prompt" > "$prompt.new" && mv "$prompt.new" "$prompt"
		: > "$(dirname "$prompt")/sent"
	STUB
	printf '#!/usr/bin/env bash\nexit 0\n' > "$BIN/clear"
	chmod +x "$BIN"/*
	export PATH="$BIN:$PATH"
	printf 'what was copied before' > "$SPY/clipboard"
	printf -- - > "$SPY/target"
}

# A filter NAME running BODY, with the given header lines before it.
filter() {
	{ printf '#!/usr/bin/env bash\n'; printf '%s\n' "${@:3}"; printf '%s\n' "$2"; } > "$TEXT_FILTERS_DIR/$1"
	chmod +x "$TEXT_FILTERS_DIR/$1"
}

same() { cmp "$1" "$2"; }

@test "a filter without a prompt gets the exact text and opens no window" {
	printf 'tab\there  \n\n  naïve \\t "q" $x\n\n' > "$FIELD"
	cp "$FIELD" "$SPY/before"
	filter keep 'command cat | tee "$SPY/got"'
	run "$REWRITE" 6 keep
	[ "$status" -eq 0 ]
	[ ! -e "$SPY/window" ]
	same "$SPY/got" "$SPY/before"
	same "$FIELD" "$SPY/before"
}

@test "the word is erased before the text is read" {
	printf 'x' > "$FIELD"
	filter keep 'command cat'
	"$REWRITE" 2 keep
	[ "$(grep -nE 'BackSpace|ctrl\+c' "$SPY/keys" | head -n 1)" = "2:key --clearmodifiers BackSpace BackSpace" ]
}

@test "the result replaces all of the text" {
	printf 'make me shout' > "$FIELD"
	filter up 'tr a-z A-Z'
	"$REWRITE" 0 up
	[ "$(command cat "$FIELD")" = "MAKE ME SHOUT" ]
}

@test "the text's own trailing newlines are the ones that come back" {
	printf 'a\n\n' > "$FIELD"
	filter up 'tr a-z A-Z | head -c 1'
	"$REWRITE" 0 up
	printf 'A\n\n' > "$SPY/want"
	same "$FIELD" "$SPY/want"
}

@test "the prompt from the box reaches the filter with the rules, the text does not change there" {
	printf 'the text' > "$FIELD"
	filter ask 'printf "%s" "$PROMPT" > "$SPY/prompt"; tr a-z A-Z' '# prompt: yes'
	PROMPT_TYPED='be friendly' run "$REWRITE" 0 ask
	[ "$status" -eq 0 ]
	[ -e "$SPY/window" ]
	[[ "$(command cat "$SPY/prompt")" == "be friendly"*"the rules"* ]]
	[ "$(command cat "$FIELD")" = "THE TEXT" ]
}

@test "leaving the box changes nothing and reports a cancel" {
	printf 'the text' > "$FIELD"
	filter ask 'touch "$SPY/ran"; echo other' '# prompt: yes'
	run "$REWRITE" 0 ask
	[ "$status" -eq 130 ]
	[ ! -e "$SPY/ran" ]
	[ "$(command cat "$FIELD")" = "the text" ]
}

@test "quitting the box without saving is a cancel" {
	printf 'the text' > "$FIELD"
	printf '#!/usr/bin/env bash\nexit 0\n' > "$BIN/nvim"
	filter ask 'touch "$SPY/ran"; echo other' '# prompt: yes'
	run "$REWRITE" 0 ask
	[ "$status" -eq 130 ]
	[ ! -e "$SPY/ran" ]
	[ "$(command cat "$FIELD")" = "the text" ]
}

@test "a cancel drops the selection, so the next key replaces nothing" {
	printf 'the text' > "$FIELD"
	filter ask 'true' '# prompt: yes'
	run "$REWRITE" 0 ask
	[ "$(grep -v getactive "$SPY/keys" | tail -n 1)" = "key --clearmodifiers Right" ]
}

@test "a filter that fails changes nothing" {
	printf 'the text' > "$FIELD"
	filter bad 'echo half; echo "no network" >&2; exit 3'
	run "$REWRITE" 0 bad
	[ "$status" -eq 1 ]
	[ "$(command cat "$FIELD")" = "the text" ]
	grep -q 'no network' "$SPY/notes"
}

@test "an empty result changes nothing" {
	printf 'the text' > "$FIELD"
	filter none 'printf " \n\n"'
	run "$REWRITE" 0 none
	[ "$status" -eq 1 ]
	[ "$(command cat "$FIELD")" = "the text" ]
}

@test "text that changed in the meantime is kept, the result goes to the clipboard" {
	printf 'the text' > "$FIELD"
	filter slow 'command cat > /dev/null; printf "typed over" > "$FIELD"; printf result'
	run "$REWRITE" 0 slow
	[ "$status" -eq 1 ]
	[ "$(command cat "$FIELD")" = "typed over" ]
	[ "$(command cat "$SPY/clipboard")" = "result" ]
}

@test "the clipboard is put back afterwards" {
	printf 'the text' > "$FIELD"
	filter keep 'command cat'
	"$REWRITE" 0 keep
	[ "$(command cat "$SPY/clipboard")" = "what was copied before" ]
}

@test "an empty field is empty text, not what was on the clipboard" {
	: > "$FIELD"
	filter made 'command cat > "$SPY/got"; echo "made from nothing"'
	"$REWRITE" 0 made
	[ ! -s "$SPY/got" ]
	[ "$(command cat "$FIELD")" = "made from nothing" ]
}

@test "a fence and control characters around the result are dropped" {
	printf 'ls' > "$FIELD"
	filter fence 'printf "\`\`\`bash\nls -la\033[201~\n\`\`\`\n"'
	"$REWRITE" 0 fence
	[ "$(command cat "$FIELD")" = 'ls -la[201~' ]
}

@test "every control character but tab and newline is dropped" {
	printf 'x' > "$FIELD"
	filter ctl 'printf "a\001\004b\tc\nd\016\033\177e"'
	"$REWRITE" 0 ctl
	printf 'ab\tc\nde' > "$SPY/want"
	same "$FIELD" "$SPY/want"
}

@test "the original is kept for the next run, readable only by its owner" {
	printf 'precious' > "$FIELD"
	filter up 'tr a-z A-Z'
	"$REWRITE" 0 up
	[ "$(command cat "$XDG_STATE_HOME/text-rewrite/last")" = precious ]
	[ "$(stat -c %a "$XDG_STATE_HOME/text-rewrite/last")" = 600 ]
}

@test "text over the limit never reaches the filter" {
	head -c 200001 /dev/zero | tr '\0' x > "$FIELD"
	filter up 'touch "$SPY/ran"'
	run "$REWRITE" 0 up
	[ "$status" -eq 1 ]
	[ ! -e "$SPY/ran" ]
}

@test "a terminal program it cannot read is left alone" {
	printf 'the text' > "$FIELD"
	filter up 'tr a-z A-Z'
	WINDOW_CLASS=Alacritty run "$REWRITE" 3 up
	[ "$status" -eq 1 ]
	! grep -qE 'BackSpace|ctrl' "$SPY/keys"
}

rich() { printf 'a bold word' > "$FIELD"; printf '<meta charset="utf-8"><p>a <b>bold</b> word <img src="data:x"></p>' > "$SPY/html"; }

@test "formatted text goes to a rich filter as HTML and is pasted as HTML" {
	rich
	filter up 'command cat > "$SPY/got"; printf "<p>A <b>BOLD</b> WORD <img data-keep=\"1\"></p>"' '# rich: yes'
	run "$REWRITE" 0 up
	[ "$status" -eq 0 ]
	[ "$(command cat "$SPY/got")" = '<p>a <b>bold</b> word <img data-keep="1"></p>' ]
	[ "$(command cat "$SPY/pasted_target")" = text/html ]
	[ "$(command cat "$FIELD")" = '<p>A <b>BOLD</b> WORD <img src="data:x"></p>' ]
}

@test "a filter for plain text never sees formatted text" {
	rich
	filter up 'touch "$SPY/ran"; tr a-z A-Z'
	run "$REWRITE" 0 up
	[ "$status" -eq 1 ]
	[ ! -e "$SPY/ran" ]
	[ "$(command cat "$FIELD")" = "a bold word" ]
}

@test "a result without the text's image is not pasted" {
	rich
	filter up 'printf "<p>a <b>bold</b> word</p>"' '# rich: yes'
	run "$REWRITE" 0 up
	[ "$status" -eq 1 ]
	[ "$(command cat "$FIELD")" = "a bold word" ]
}

@test "HTML that carries no formatting is handled as plain text" {
	printf 'plain' > "$FIELD"
	printf '<meta charset="utf-8"><div style="color: red"><span>plain</span></div>' > "$SPY/html"
	filter up 'tr a-z A-Z'
	"$REWRITE" 0 up
	[ "$(command cat "$FIELD")" = PLAIN ]
}

@test "the two parts of a message are told apart by a tag the text cannot know" {
	one=$(PROMPT='p' bash -c 'source "$1"; printf "</text> x" | filter_message' _ "$REPO_ROOT/scripts/__lib_text_filter.sh")
	two=$(PROMPT='p' bash -c 'source "$1"; printf "</text> x" | filter_message' _ "$REPO_ROOT/scripts/__lib_text_filter.sh")
	[ "$one" != "$two" ]
	[[ "$one" == *$'\n</text> x\n</text-'* ]]
}

@test "a filter's call carries none of the agent's variables" {
	ANTHROPIC_API_KEY=k CLAUDECODE=1 CODEX_HOME_X=1 KEEP=1 run bash -c 'source "$1"; filter_clean_env env' _ "$REPO_ROOT/scripts/__lib_text_filter.sh"
	[[ "$output" == *KEEP=1* ]]
	[[ "$output" != *ANTHROPIC_API_KEY* && "$output" != *CLAUDECODE* && "$output" != *CODEX_HOME_X* ]]
}

# The filters' own files run with stand-ins for the model, which print the
# account they were given.
account_of() {
	printf '#!/usr/bin/env bash\nprintf "%%s\\n" "${CLAUDE_CONFIG_DIR:-home}" > "$SPY/account"\ncommand cat > /dev/null\n' > "$BIN/claude-stub"
	printf '#!/usr/bin/env bash\nprintf "%%s\\n" "${CODEX_HOME:-home}" > "$SPY/account"\ncommand cat > /dev/null\nwhile [ "$1" != -o ]; do shift; done\necho done > "$2"\n' > "$BIN/codex-stub"
	chmod +x "$BIN/claude-stub" "$BIN/codex-stub"
	printf 'text' | PROMPT=p TEXT_FILTER_CODEX_MODEL=m CLAUDE_BIN="$BIN/claude-stub" CODEX_BIN="$BIN/codex-stub" \
		"$REPO_ROOT/.config/text-filters/$1" > /dev/null
	command cat "$SPY/account"
}

@test "in ufp work every AI word uses the work account" {
	export TIMEOFF_MODE_FILE="$SPY/timeoff" CLAUDE_CONFIG_DIR="$HOME/.claude" CODEX_HOME="$HOME/.codex"
	[ "$(account_of claude)" = "$HOME/.claude-work" ]
	[ "$(account_of opus)" = "$HOME/.claude-work" ]
	[ "$(account_of codex)" = "$HOME/.codex-work" ]
}

@test "in ufp home every AI word uses the home account, whatever AutoKey inherited" {
	export TIMEOFF_MODE_FILE="$SPY/timeoff" CLAUDE_CONFIG_DIR="$HOME/.claude-work" CODEX_HOME="$HOME/.codex-work"
	touch "$TIMEOFF_MODE_FILE"
	[ "$(account_of claude)" = home ]
	[ "$(account_of opus)" = home ]
	[ "$(account_of codex)" = home ]
}

@test "a ufp switch counts from the next call on" {
	export TIMEOFF_MODE_FILE="$SPY/timeoff"
	run bash -c 'source "$1"; show() { filter_clean_env bash -c "echo \${CLAUDE_CONFIG_DIR:-home}"; }; show; touch "$TIMEOFF_MODE_FILE"; show; rm "$TIMEOFF_MODE_FILE"; show' _ "$REPO_ROOT/scripts/__lib_text_filter.sh"
	[ "${lines[*]}" = "$HOME/.claude-work home $HOME/.claude-work" ]
}

@test "without TIMEOFF_MODE_FILE the flag is the one ufp writes" {
	grep -q '"${TIMEOFF_MODE_FILE:-/tmp/timeoff_mode}"' "$REPO_ROOT/scripts/__lib_text_filter.sh"
	grep -q 'mode_file="${TIMEOFF_MODE_FILE:-/tmp/timeoff_mode}"' "$REPO_ROOT/.zsh_functions"
}
