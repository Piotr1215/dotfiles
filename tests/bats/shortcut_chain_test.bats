#!/usr/bin/env bats
#
# Covers __shortcut_chain.sh: ";;a;;b;;c " runs left to right like the words
# typed one at a time, and stops at a step that is cancelled. xdotool, xclip and
# notify-send are stubbed, and the entries run fake programs that log each call.

setup() {
	REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
	CHAIN="$REPO_ROOT/scripts/__shortcut_chain.sh"
	SPY="$BATS_TEST_TMPDIR/spy"
	BIN="$BATS_TEST_TMPDIR/bin"
	export AUTOKEY_DATA_DIR="$BATS_TEST_TMPDIR/data"
	export SHORTCUT_CHAIN_STEP_DELAY=0 XDG_RUNTIME_DIR="$BATS_TEST_TMPDIR/run"
	mkdir -p "$XDG_RUNTIME_DIR"
	mkdir -p "$SPY" "$BIN" "$AUTOKEY_DATA_DIR/My Phrases"
	printf '#!/usr/bin/env bash\necho "xdotool $*" >> "%s/log"\n' "$SPY" > "$BIN/xdotool"
	printf '#!/usr/bin/env bash\ncase "$*" in *-o*) ;; *) echo "paste $(cat)" >> "%s/log" ;; esac\n' "$SPY" > "$BIN/xclip"
	printf '#!/usr/bin/env bash\necho "notify $*" >> "%s/log"\n' "$SPY" > "$BIN/notify-send"
	chmod +x "$BIN"/*
	export PATH="$BIN:$PATH"
	entry a; entry b; entry c
}

# An entry for ;;NAME whose program logs "NAME <args>" and leaves with $2 (0).
entry() {
	local dir="$AUTOKEY_DATA_DIR/My Phrases"
	jq -n --arg t ";;$1" '{type:"script", abbreviation:{abbreviations:[$t]}}' > "$dir/.$1_entry.json"
	printf 'import subprocess\nif not chain:\n    subprocess.Popen(["%s/run_%s", "set", erase])\nelse:\n    subprocess.Popen(["wrong"])\n' "$BIN" "$1" > "$dir/$1_entry.py"
	printf '#!/usr/bin/env bash\necho "%s $* chain=$SHORTCUT_CHAIN" >> "%s/log"\nexit %s\n' "$1" "$SPY" "${2:-0}" > "$BIN/run_$1"
	chmod +x "$BIN/run_$1"
}

phrase() {
	local dir="$AUTOKEY_DATA_DIR/My Phrases"
	jq -n --arg t ";;$1" '{type:"phrase", abbreviation:{abbreviations:[$t]}}' > "$dir/.$1_entry.json"
	printf '%s' "$2" > "$dir/$1_entry.txt"
}

@test "the words run left to right, each with nothing left to erase" {
	run "$CHAIN" 10 ';;b;;a;;c'
	[ "$status" -eq 0 ]
	[ "$(grep -v xdotool "$SPY/log")" = $'b set 0 chain=1\na set 0 chain=1\nc set 0 chain=1' ]
}

@test "the whole chain is erased before the first word runs" {
	"$CHAIN" 4 ';;a;;b'
	[ "$(head -n 1 "$SPY/log")" = "xdotool key --clearmodifiers BackSpace BackSpace BackSpace BackSpace" ]
	[ "$(grep -c xdotool "$SPY/log")" -eq 1 ]
}

@test "a cancelled word stops the chain" {
	entry b 130
	run "$CHAIN" 10 ';;a;;b;;c'
	[ "$status" -eq 0 ]
	grep -q '^b ' "$SPY/log"
	! grep -q '^c ' "$SPY/log"
}

@test "a failing word stops the chain" {
	entry a 1
	"$CHAIN" 10 ';;a;;b'
	! grep -q '^b ' "$SPY/log"
}

@test "an unknown word changes nothing and says which" {
	run "$CHAIN" 10 ';;a;;nope'
	[ "$status" -eq 1 ]
	[[ "$output" == *";;nope"* ]]
	! grep -qE '^(xdotool|a )' "$SPY/log"
}

@test "a program that cannot report a cancel is refused before anything runs" {
	printf '#!/usr/bin/env bash\necho ran >> "%s/log"\n' "$SPY" > "$BIN/run_b"
	run "$CHAIN" 10 ';;a;;b'
	[ "$status" -eq 1 ]
	[[ "$output" == *";;b can't be part of a chain"* ]]
	! grep -qE '^(xdotool|a |ran)' "$SPY/log"
}

@test "a phrase in the chain is pasted as it is" {
	phrase p $'two\nlines'
	"$CHAIN" 10 ';;a;;p;;b'
	[ "$(grep -v xdotool "$SPY/log" | head -n 4)" = $'a set 0 chain=1\npaste two\nlines\nb set 0 chain=1' ]
}

@test "a word that is in the chain twice runs twice" {
	"$CHAIN" 10 ';;a;;a'
	[ "$(grep -c '^a ' "$SPY/log")" -eq 2 ]
}

@test "a single word is not a chain" {
	run "$CHAIN" 4 ';;a'
	[ "$status" -eq 1 ]
	[ ! -e "$SPY/log" ] || ! grep -q '^a ' "$SPY/log"
}

@test "every word but the last is told that more of the chain is to come" {
	for word in a b c; do printf '#!/usr/bin/env bash\necho "%s ${SHORTCUT_CHAIN_MORE:-last}" >> "%s/more"\n' "$word" "$SPY" > "$BIN/run_$word"; done
	env -u SHORTCUT_CHAIN_MORE "$CHAIN" 10 ';;a;;b;;c'
	SHORTCUT_CHAIN_MORE=1 "$CHAIN" 10 ';;a;;b;;c'
	[ "$(command cat "$SPY/more")" = $'a 1\nb 1\nc last\na 1\nb 1\nc last' ]
}

# An entry for ;;NAME that rewrites: it appends its name to what it is given and passes
# that on or lands it, as __text_rewrite.sh does. It leaves with $2 (0) before that.
rewriter() {
	local dir="$AUTOKEY_DATA_DIR/My Phrases"
	mkdir -p "$BIN/$1"
	jq -n --arg t ";;$1" '{type:"script", abbreviation:{abbreviations:[$t]}}' > "$dir/.$1_entry.json"
	printf 'import subprocess\nif not chain:\n    subprocess.Popen(["%s/%s/__text_rewrite.sh", erase, "x"])\nelse:\n    subprocess.Popen(["wrong"])\n' "$BIN" "$1" > "$dir/$1_entry.py"
	printf '#!/usr/bin/env bash\n# SHORTCUT_CHAIN\nt="$(command cat "${TEXT_PIPE_IN:-%s/field}")"\n[ %s = 0 ] || exit %s\nif [ -n "$TEXT_PIPE_OUT" ]; then printf "%%s" "$t-%s" > "$TEXT_PIPE_OUT"; else printf "%%s" "$t-%s" > "%s/field"; echo "landed %s" >> "%s/log"; fi\n' "$SPY" "${2:-0}" "${2:-0}" "$1" "$1" "$SPY" "$1" "$SPY" > "$BIN/$1/__text_rewrite.sh"
	chmod +x "$BIN/$1/__text_rewrite.sh"
}

@test "words that rewrite are a pipe: only the last one lands" {
	printf text > "$SPY/field"; rewriter x; rewriter y; rewriter z
	"$CHAIN" 0 ';;x;;y;;z'
	[ "$(command cat "$SPY/field")" = text-x-y-z ]
	[ "$(grep landed "$SPY/log")" = 'landed z' ]
	[ -z "$(command ls -A "$XDG_RUNTIME_DIR")" ]
}

@test "a word in a pipe knows whose result it gets, the others get nobody's" {
	printf text > "$SPY/field"
	for w in x y z; do rewriter "$w"; sed -i '2a echo "${TEXT_PIPE_FROM-nobody}" >> "'"$SPY"'/from"' "$BIN/$w/__text_rewrite.sh"; done
	"$CHAIN" 0 ';;x;;y;;a;;z'
	[ "$(command cat "$SPY/from")" = $'nobody\n;;x\nnobody' ]
}

@test "a word that adds needs the text in the field, so the one before it lands" {
	printf text > "$SPY/field"; rewriter x; rewriter y
	"$CHAIN" 0 ';;x;;a;;y'
	[ "$(grep -E 'landed|^a ' "$SPY/log")" = $'landed x\na set 0 chain=1\nlanded y' ]
	[ "$(command cat "$SPY/field")" = text-x-y ]
}

@test "when a pipe stops, the result so far is on the clipboard and the text as it was" {
	printf text > "$SPY/field"; rewriter x; rewriter y 130
	run "$CHAIN" 0 ';;x;;y'; [ "$status" -eq 0 ]
	[ "$(command cat "$SPY/field")" = text ]
	grep -q '^paste text-x$' "$SPY/log"; grep -q 'The result of ;;x is on the clipboard' "$SPY/log"
	: > "$SPY/log"; rewriter x 1; "$CHAIN" 0 ';;x;;y'
	! grep -qE 'paste|clipboard' "$SPY/log"
}

# An entry for ;;NAME that gives text, as __shell_output.sh does: it passes its name on,
# or types it. It leaves with $2 (0) before that.
giver() {
	local dir="$AUTOKEY_DATA_DIR/My Phrases"
	mkdir -p "$BIN/$1"
	jq -n --arg t ";;$1" '{type:"script", abbreviation:{abbreviations:[$t]}}' > "$dir/.$1_entry.json"
	printf 'import subprocess\nif not chain:\n    subprocess.Popen(["%s/%s/__shell_output.sh", erase])\nelse:\n    subprocess.Popen(["wrong"])\n' "$BIN" "$1" > "$dir/$1_entry.py"
	printf '#!/usr/bin/env bash\n# SHORTCUT_CHAIN\n[ %s = 0 ] || exit %s\nif [ -n "$TEXT_PIPE_OUT" ]; then printf "out of %s" > "$TEXT_PIPE_OUT"; else echo "typed %s" >> "%s/log"; fi\n' "${2:-0}" "${2:-0}" "$1" "$1" "$SPY" > "$BIN/$1/__shell_output.sh"
	chmod +x "$BIN/$1/__shell_output.sh"
}

# What was piped into ;;NAME goes to the log as "NAME<piped|from>".
tell() { for w in "$@"; do sed -i '2a echo "'"$w"'<$(command cat "${TEXT_PIPED:-/dev/null}")|${TEXT_PIPED_FROM-nobody}>" >> "'"$SPY"'/log"' "$BIN/$w/__text_rewrite.sh"; done; }
steps() { grep -E 'landed|typed|<|^a |^paste|notify' "$SPY/log"; }

@test "what a word gives is piped into the next one that rewrites, and is not typed" {
	printf text > "$SPY/field"; giver s; rewriter x; tell x
	"$CHAIN" 0 ';;s;;x'
	[ "$(steps)" = $'x<out of s|;;s>\nlanded x' ]
	[ "$(command cat "$SPY/field")" = text-x ]; [ -z "$(command ls -A "$XDG_RUNTIME_DIR")" ]
}

@test "with no word after it that rewrites, it is typed as ever" {
	printf text > "$SPY/field"; giver s; rewriter x; tell x
	"$CHAIN" 0 ';;x;;s'; [ "$(steps)" = $'x<|nobody>\nlanded x\ntyped s' ]
	: > "$SPY/log"; "$CHAIN" 0 ';;s;;a'; [ "$(steps)" = $'typed s\na set 0 chain=1' ]
	: > "$SPY/log"; TEXT_PIPED=/etc/hostname TEXT_PIPED_FROM=old TEXT_PIPE_OUT="$SPY/old" "$CHAIN" 0 ';;a;;s'; [ "$(steps)" = $'a set 0 chain=1\ntyped s' ]
}

@test "only the first word that rewrites gets it: the next one gets that word's result" {
	printf text > "$SPY/field"; giver s; rewriter x; rewriter y; tell x y
	"$CHAIN" 0 ';;s;;x;;y'
	[ "$(steps)" = $'x<out of s|;;s>\ny<|nobody>\nlanded y' ]; [ "$(command cat "$SPY/field")" = text-x-y ]
}

@test "between two words that rewrite it is piped into the second, and the first does not land" {
	printf text > "$SPY/field"; giver s; rewriter x; rewriter y; tell x y
	"$CHAIN" 0 ';;x;;s;;y'
	[ "$(steps)" = $'x<|nobody>\ny<out of s|;;s>\nlanded y' ]; [ "$(command cat "$SPY/field")" = text-x-y ]
}

@test "a picker after it types into the text as ever, and what was given waits" {
	printf text > "$SPY/field"; giver s; rewriter x; tell x
	"$CHAIN" 0 ';;s;;a;;x'
	[ "$(steps)" = $'a set 0 chain=1\nx<out of s|;;s>\nlanded x' ]
}

@test "two words that give are piped in together, in order" {
	printf text > "$SPY/field"; giver s; giver r; rewriter x; tell x
	"$CHAIN" 0 ';;s;;r;;x'
	[ "$(grep -v xdotool "$SPY/log")" = $'x<out of s\n\nout of r|;;s;;r>\nlanded x' ]
}

@test "when the chain stops, what was given is on the clipboard and the text as it was" {
	printf text > "$SPY/field"; giver s; rewriter x 130; entry a 130; rewriter y
	"$CHAIN" 0 ';;s;;x'; [ "$(command cat "$SPY/field")" = text ]
	grep -qx 'paste out of s' "$SPY/log"; grep -q 'The result of ;;s is on the clipboard' "$SPY/log"
	: > "$SPY/log"; "$CHAIN" 0 ';;s;;a;;y'; grep -qx 'paste out of s' "$SPY/log"
	: > "$SPY/log"; "$CHAIN" 0 ';;y;;s;;x'; [ "$(grep -A2 '^paste' "$SPY/log")" = $'paste text-y\n\nout of s' ]
	grep -q 'The result of ;;y and ;;s is on the clipboard' "$SPY/log"
	: > "$SPY/log"; giver s 130; "$CHAIN" 0 ';;s;;y'; ! grep -qE 'paste|clipboard|landed' "$SPY/log"
}

@test "a word that put it on the clipboard itself is not overruled when the chain stops" {
	printf text > "$SPY/field"; giver s; rewriter x 1; sed -i '2a : > "$TEXT_PIPED.kept"' "$BIN/x/__text_rewrite.sh"
	"$CHAIN" 0 ';;s;;x'; ! grep -qE 'paste|clipboard' "$SPY/log"
}
