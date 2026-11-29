#!/usr/bin/env bats
#
# Covers __snippet_picker.sh without a display: xdotool and xclip are stubbed,
# so the paste path is exercised end to end and the assertions read what would
# have reached the clipboard and which keys would have been sent. rofi is never
# invoked, since every test drives either --list or direct mode.

setup() {
	REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
	PICKER="$REPO_ROOT/scripts/__snippet_picker.sh"
	SNIPPETS="$BATS_TEST_TMPDIR/snippets"
	STUB_BIN="$BATS_TEST_TMPDIR/bin"
	SPY="$BATS_TEST_TMPDIR/spy"
	mkdir -p "$SNIPPETS" "$STUB_BIN" "$SPY"

	# xclip stub: -o prints the stored clipboard, otherwise stdin becomes it.
	# Every write is also appended to a log, so a test can tell the body write
	# apart from the restore that follows a second later.
	cat > "$STUB_BIN/xclip" <<-STUB
		#!/usr/bin/env bash
		case "\$*" in *"-t TARGETS"*) printf 'TARGETS\nUTF8_STRING\n'; exit 0 ;; esac
		for a in "\$@"; do [ "\$a" = "-o" ] && { cat "$SPY/clipboard" 2>/dev/null; exit 0; }; done
		tee "$SPY/clipboard" >> "$SPY/clipboard.log"
	STUB

	# xdotool stub: record the key invocations, send nothing.
	cat > "$STUB_BIN/xdotool" <<-STUB
		#!/usr/bin/env bash
		echo "\$*" >> "$SPY/xdotool.log"
	STUB

	# tmux stub: record each call; load-buffer keeps stdin as the buffer body.
	cat > "$STUB_BIN/tmux" <<-STUB
		#!/usr/bin/env bash
		echo "\$*" >> "$SPY/tmux.log"
		[ "\$1" = "load-buffer" ] && cat > "$SPY/tmux-buffer"
		exit 0
	STUB

	chmod +x "$STUB_BIN/xclip" "$STUB_BIN/xdotool" "$STUB_BIN/tmux"
	export PATH="$STUB_BIN:$PATH"
	export AI_SNIPPETS_DIR="$SNIPPETS"
	export AI_SNIPPETS_USAGE_LOG="$BATS_TEST_TMPDIR/state/usage.tsv"
}

ROW="snippets  a: check-subagents  b: session-summary  c: just-act"

@test "a direct paste appends one use to the usage log" {
	printf 'body\n' > "$SNIPPETS/just-act.md"
	run "$PICKER" 0 just-act
	[ "$status" -eq 0 ]
	[ "$(wc -l < "$AI_SNIPPETS_USAGE_LOG")" -eq 1 ]
	[[ "$(cat "$AI_SNIPPETS_USAGE_LOG")" =~ ^[0-9]+$'\t'just-act$ ]]
}

@test "a click on a name in the snippets row pastes it bracketed into that pane" {
	printf 'Close this session\ncleanly.\n' > "$SNIPPETS/session-summary.md"
	run "$PICKER" --click %7 35 "$ROW"
	[ "$status" -eq 0 ]
	[ "$(cat "$SPY/tmux-buffer")" = "Close this session cleanly." ]
	grep -qx 'paste-buffer -p -d -b ai-snippet -t %7' "$SPY/tmux.log"
	[ "$(cut -f2 "$AI_SNIPPETS_USAGE_LOG")" = "session-summary" ]
	[ ! -e "$SPY/xdotool.log" ]
}

@test "a click on the hotkey letter counts as the name" {
	printf 'x\n' > "$SNIPPETS/check-subagents.md"
	run "$PICKER" --click %7 10 "$ROW"
	[ "$status" -eq 0 ]
	[ "$(cut -f2 "$AI_SNIPPETS_USAGE_LOG")" = "check-subagents" ]
}

@test "a click on a gap or the row label pastes nothing" {
	printf 'x\n' > "$SNIPPETS/check-subagents.md"
	for x in 0 4 28; do
		run "$PICKER" --click %7 "$x" "$ROW"
		[ "$status" -eq 0 ]
	done
	[ ! -e "$SPY/tmux.log" ]
	[ ! -e "$AI_SNIPPETS_USAGE_LOG" ]
}

@test "a click on a snippet that is gone fails loudly" {
	printf 'x\n' > "$SNIPPETS/other.md"
	run "$PICKER" --click %7 35 "$ROW"
	[ "$status" -ne 0 ]
	[[ "$output" == *"No snippet named 'session-summary'"* ]]
}

@test "reflow joins a hard-wrapped paragraph into one line" {
	printf 'Audit the topic itself: is it\nactually finished, or left\nhalf-done?\n' > "$SNIPPETS/wrapped.md"
	run "$PICKER" 0 wrapped
	[ "$status" -eq 0 ]
	[ "$(head -1 "$SPY/clipboard")" = "Audit the topic itself: is it actually finished, or left half-done?" ]
	[ "$(wc -l < "$SPY/clipboard")" -eq 1 ]
}

@test "reflow keeps blank lines and joins wrapped list items" {
	printf 'Then answer:\n\n- what is still pending, or\n  deliberately skipped\n- what is not wired up\n' > "$SNIPPETS/listy.md"
	run "$PICKER" 0 listy
	[ "$status" -eq 0 ]
	[ "$(sed -n 1p "$SPY/clipboard")" = "Then answer:" ]
	[ "$(sed -n 2p "$SPY/clipboard")" = "" ]
	[ "$(sed -n 3p "$SPY/clipboard")" = "- what is still pending, or deliberately skipped" ]
	[ "$(sed -n 4p "$SPY/clipboard")" = "- what is not wired up" ]
}

@test "reflow keeps a fenced template on its own lines" {
	# A snippet carrying a template is asking to be read by position, so the
	# rows must survive the paste. Joining them cost explain its whole format.
	printf 'Use this format:\n\n```\nWHAT   the change\nWHY    the pain\n```\n\nNo preamble.\n' > "$SNIPPETS/fenced.md"
	run "$PICKER" 0 fenced
	[ "$status" -eq 0 ]
	[ "$(sed -n 3p "$SPY/clipboard")" = '```' ]
	[ "$(sed -n 4p "$SPY/clipboard")" = "WHAT   the change" ]
	[ "$(sed -n 5p "$SPY/clipboard")" = "WHY    the pain" ]
	[ "$(sed -n 6p "$SPY/clipboard")" = '```' ]
	# Prose after the closing fence still reflows, so verbatim mode ended.
	[ "$(sed -n 8p "$SPY/clipboard")" = "No preamble." ]
}

@test "paste always ends with exactly one trailing newline" {
	# The cursor must land on a fresh line below the text whatever the file
	# was saved with, so both extremes have to normalise to the same thing.
	printf 'no trailing newline' > "$SNIPPETS/bare.md"
	printf 'three trailing newlines\n\n\n' > "$SNIPPETS/extra.md"

	# wc -l counts newlines, so 1 is the assertion: the missing one was added
	# in the first case and the surplus two were dropped in the second.
	run "$PICKER" 0 bare
	[ "$status" -eq 0 ]
	[ "$(wc -l < "$SPY/clipboard")" -eq 1 ]

	: > "$SPY/clipboard.log"
	run "$PICKER" 0 extra
	[ "$status" -eq 0 ]
	[ "$(wc -l < "$SPY/clipboard")" -eq 1 ]
}

@test "direct mode resolves a name with or without its extension" {
	printf 'body text\n' > "$SNIPPETS/open-the-link.md"
	run "$PICKER" 0 open-the-link
	[ "$status" -eq 0 ]
	run "$PICKER" 0 open-the-link.md
	[ "$status" -eq 0 ]
}

@test "direct mode fails loudly on an unknown snippet" {
	printf 'body\n' > "$SNIPPETS/real.md"
	run "$PICKER" 0 ghost
	[ "$status" -ne 0 ]
	[[ "$output" == *"No snippet named 'ghost'"* ]]
}

@test "the trigger is erased with one backspace per character, before the paste" {
	printf 'body\n' > "$SNIPPETS/x.md"
	run "$PICKER" 4 x
	[ "$status" -eq 0 ]
	# ";;br" is 4 chars, so 4 BackSpace, and the paste key comes after them.
	[ "$(grep -c BackSpace "$SPY/xdotool.log")" -eq 1 ]
	[ "$(head -1 "$SPY/xdotool.log" | grep -o BackSpace | wc -l)" -eq 4 ]
	[ "$(sed -n 2p "$SPY/xdotool.log")" = "key --clearmodifiers shift+Insert" ]
}

@test "an erase count of 0 sends no backspaces" {
	printf 'body\n' > "$SNIPPETS/y.md"
	run "$PICKER" 0 y
	[ "$status" -eq 0 ]
	[ "$(grep -c BackSpace "$SPY/xdotool.log")" -eq 0 ]
}

@test "the clipboard is restored after the paste" {
	printf 'previously copied' > "$SPY/clipboard"
	printf 'snippet body\n' > "$SNIPPETS/z.md"
	run "$PICKER" 0 z
	[ "$status" -eq 0 ]
	# The restore runs in a backgrounded subshell after a delay.
	sleep 1.5
	[ "$(cat "$SPY/clipboard")" = "previously copied" ]
}

@test "--list shows every snippet with an excerpt of the reflowed body" {
	printf 'first line here\nsecond line\n' > "$SNIPPETS/alpha.md"
	printf 'other body\n' > "$SNIPPETS/beta_two.md"
	run "$PICKER" --list
	[ "$status" -eq 0 ]
	[[ "$output" == *"alpha"* ]]
	[[ "$output" == *"beta two"* ]]
	[[ "$output" == *"first line here second line"* ]]
}

@test "a symlinked snippet directory is read, not reported empty" {
	# The real layout: ~/.config/ai-snippets is a symlink into the private repo.
	# find refuses to descend into a symlinked dir without -L, and the symptom is
	# an empty library rather than an error, so it hides as "no snippets yet".
	real="$BATS_TEST_TMPDIR/real-snippets"
	mkdir -p "$real"
	printf 'through the link\n' > "$real/linked.md"
	rmdir "$SNIPPETS"
	ln -s "$real" "$SNIPPETS"

	run "$PICKER" --list
	[ "$status" -eq 0 ]
	[[ "$output" == *"linked"* ]]

	run "$PICKER" 0 linked
	[ "$status" -eq 0 ]
	[ "$(cat "$SPY/clipboard")" = "through the link" ]
}

@test "the menu height cap accounts for multi-line rows" {
	# Rows are several lines tall, so the shared theme needs their height to cap
	# the visible row count within 80% of a 1080px monitor.
	cat > "$STUB_BIN/rofi" <<-STUB
		#!/usr/bin/env bash
		printf '%s\n' "\$@" > "$SPY/rofi.args"
		exit 1
	STUB
	chmod +x "$STUB_BIN/rofi"
	printf 'body\n' > "$SNIPPETS/a.md"
	export ROFI_PICKER_MONITOR_HEIGHT=1080

	run "$PICKER" 0
	[ "$status" -eq 0 ]
	grep -q '^listview {background-color: transparent; lines: 6;}$' "$SPY/rofi.args"
	[ ! -s "$SPY/xdotool.log" ]
}

@test "an empty snippet directory is an error, not an empty menu" {
	run "$PICKER" --list
	[ "$status" -ne 0 ]
	[[ "$output" == *"No snippets"* ]]
}
