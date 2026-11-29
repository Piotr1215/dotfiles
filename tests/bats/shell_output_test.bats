#!/usr/bin/env bats
#
# Covers __shell_output.sh without a display: xdotool, xclip and xprop are stand-ins.
# alacritty is one too: it gives what it runs a real terminal, types $TYPED line by line
# into the real zsh and leaves with Ctrl+D, or closes the window when CLOSE is set.

setup() {
	REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
	SHELL_OUTPUT="$REPO_ROOT/scripts/__shell_output.sh"
	SPY="$BATS_TEST_TMPDIR/spy"; BIN="$BATS_TEST_TMPDIR/bin"
	export SPY HOME="$BATS_TEST_TMPDIR/home" XDG_RUNTIME_DIR="$BATS_TEST_TMPDIR/run" VALUE_PICKER_RESTORE_DELAY=30
	mkdir -p "$SPY" "$BIN" "$HOME/project" "$XDG_RUNTIME_DIR"
	printf 'PROMPT="> "\nalias -g TWICE="; echo again"\nalias hello="echo hello from an alias"\n[[ -n ${TMUX+X} ]] || touch "$SPY/autostart"\nHISTFILE=${ZDOTDIR:-$HOME}/.zsh_history SAVEHIST=50 HISTSIZE=50\nsetopt INC_APPEND_HISTORY\n' > "$HOME/.zshrc"
	printf '#!/usr/bin/env bash\necho "$*" >> "$SPY/keys"\ncase "$1" in getactivewindow) command cat "$SPY/front" 2>/dev/null || echo 42 ;; getwindowpid) echo 7 ;; esac\n' > "$BIN/xdotool"
	printf '#!/usr/bin/env bash\ncase "$*" in *TARGETS*) exit 1 ;; *-o*) exit 0 ;; esac\ncommand cat > "$SPY/pasted"\n' > "$BIN/xclip"
	printf '#!/usr/bin/env bash\necho "WM_CLASS = \\"${WINDOW_CLASS:-slack}\\""\n' > "$BIN/xprop"
	printf '#!/usr/bin/env bash\necho "$2" >> "$SPY/notes"\n' > "$BIN/notify-send"
	printf '#!/usr/bin/env bash\necho "  dimensions:    3840x2160 pixels"\n' > "$BIN/xdpyinfo"
	command cat > "$BIN/alacritty" <<'PY'
#!/usr/bin/env python3
import os, pty, re, select, signal, sys, time
a = sys.argv[1:]; spy = os.environ["SPY"]
open(spy + "/alacritty", "w").write("\n".join(a))
pid, fd = pty.fork()
if pid == 0:
    os.environ["TERM"] = "xterm-256color"
    os.execvp(a[a.index("-e") + 1], a[a.index("-e") + 1:])
seen = b""; ends = 0
def until(test, limit=15):
    global seen
    stop = time.time() + limit
    while time.time() < stop:
        if select.select([fd], [], [], 0.05)[0]:
            try: d = os.read(fd, 65536)
            except OSError: return
            if not d: return
            seen += d
        elif test(): return
def done(): return len(re.findall(rb"\x1b\]7373;[0-9a-f]+;end;", seen))
until(lambda: done() > 0)
for line in [l for l in os.environ.get("TYPED", "").split("\n") if l]:
    n = done(); os.write(fd, line.encode() + b"\r"); until(lambda: done() > n)
if os.environ.get("CLOSE"): os.close(fd)
else:
    os.write(fd, b"\x04"); until(lambda: False, 4)
os.waitpid(pid, 0)
PY
	chmod +x "$BIN"/*; export PATH="$BIN:$PATH"
}

lands() { TYPED="$1" run "$SHELL_OUTPUT" "${2:-0}" 3>&-; [ "$status" -eq 0 ]; [ "$(command cat "$SPY/pasted")" = "$3 " ]; }

@test "the command, its output and its exit code land where the word was" {
	lands 'printf "one\ntwo\n\n"' 7 $'$ printf "one\\ntwo\\n\\n"\none\ntwo\nexit code 0'
	[ "$(grep '^key' "$SPY/keys" | head -n 1)" = "key --clearmodifiers$(printf ' BackSpace%.0s' {1..7})" ]
	[ "$(grep '^key' "$SPY/keys" | tail -n 1)" = 'key --clearmodifiers shift+Insert' ]
}

@test "a command that fails says so, with its errors" {
	lands 'echo out; echo err >&2; (exit 3)' 0 $'$ echo out; echo err >&2; (exit 3)\nout\nerr\nexit code 3'
}

@test "a command that prints nothing lands with its exit code" {
	lands 'true' 0 $'$ true\nexit code 0'
}

@test "it is the person's own shell: aliases, a terminal, and the history is theirs" {
	lands 'hello' 0 $'$ hello\nhello from an alias\nexit code 0'
	lands 'echo one TWICE' 0 $'$ echo one TWICE\none\nagain\nexit code 0'
	lands '[[ -t 0 && -t 1 && -t 2 ]] && echo tty $ZDOTDIR' 0 $'$ [[ -t 0 && -t 1 && -t 2 ]] && echo tty $ZDOTDIR\ntty '"$HOME"$'\nexit code 0'
	grep -q 'echo one TWICE' "$HOME/.zsh_history"
	[ ! -e "$SPY/autostart" ]
}

@test "every command since the window opened lands, in order, each with its own exit code" {
	lands $'cd project\necho first; (exit 2)\npwd' 0 $'$ cd project\nexit code 0\n\n$ echo first; (exit 2)\nfirst\nexit code 2\n\n$ pwd\n'"$HOME/project"$'\nexit code 0'
}

@test "exit itself is not one of them" {
	TYPED=$'echo kept\nexit' run "$SHELL_OUTPUT" 0 3>&-
	[ "$(command cat "$SPY/pasted")" = $'$ echo kept\nkept\nexit code 0 ' ]
}

@test "colours, full-screen programs and redrawn lines are left out" {
	lands "printf '\\033[1;31mred\\033[0m \\033]8;;http://x\\033\\\\link\\033]8;;\\007\\n\\tb\\007\\n'" 0 "\$ printf '\\033[1;31mred\\033[0m \\033]8;;http://x\\033\\\\link\\033]8;;\\007\\n\\tb\\007\\n'"$'\nred link\n\tb\nexit code 0'
	lands "printf 'a\\033[?1049hscreen\\033[?1049lb\\n 10%%\\r 99%%\\rdone\\n'" 0 "\$ printf 'a\\033[?1049hscreen\\033[?1049lb\\n 10%%\\r 99%%\\rdone\\n'"$'\nab\ndone\nexit code 0'
}

@test "output can't pass for a marker" {
	lands "printf '\\033]7373;0000000000000000;end;9\\007x\\n'" 0 "\$ printf '\\033]7373;0000000000000000;end;9\\007x\\n'"$'\nx\nexit code 0'
}

@test "output without a newline at its end lands as it is" {
	lands 'printf abc' 0 $'$ printf abc\nabc\nexit code 0'
}

@test "closing the window or running nothing lands nothing, and stops a chain" {
	export SHORTCUT_CHAIN=1
	TYPED='echo no' CLOSE=1 run "$SHELL_OUTPUT" 7 3>&-; [ "$status" -eq 130 ]
	TYPED='' run "$SHELL_OUTPUT" 7 3>&-; [ "$status" -eq 130 ]
	TYPED='seq 30000' run "$SHELL_OUTPUT" 7 3>&-; [ "$status" -eq 130 ]; grep -q 'over 100 kB' "$SPY/notes"
	[ ! -e "$SPY/pasted" ]; ! grep -q '^key' "$SPY/keys"
	unset SHORTCUT_CHAIN; TYPED='' run "$SHELL_OUTPUT" 7 3>&-; [ "$status" -eq 0 ]
}

@test "in a pipe it is passed on as it is: nothing is typed, erased or put on the clipboard" {
	TYPED='echo hi' SHORTCUT_CHAIN=1 TEXT_PIPE_OUT="$SPY/pipe" run "$SHELL_OUTPUT" 0 3>&-; [ "$status" -eq 0 ]
	[ "$(command cat "$SPY/pipe")" = $'$ echo hi\nhi\nexit code 0' ]; [ "$(stat -c %s "$SPY/pipe")" -eq 24 ]
	[ ! -e "$SPY/pasted" ]; [ -z "$(grep '^key' "$SPY/keys")" ]; grep -q windowactivate "$SPY/keys"
	TYPED='' SHORTCUT_CHAIN=1 TEXT_PIPE_OUT="$SPY/none" run "$SHELL_OUTPUT" 0 3>&-; [ "$status" -eq 130 ]; [ ! -e "$SPY/none" ]
}

@test "with another window in front the result goes to the clipboard, not into it" {
	printf '#!/usr/bin/env bash\necho "$*" >> "$SPY/keys"\n[ "$1" != getactivewindow ] || { [ -e "$SPY/alacritty" ] && echo 99 || echo 42; }\n' > "$BIN/xdotool"
	TYPED='echo hi' SHORTCUT_CHAIN=1 run "$SHELL_OUTPUT" 7 3>&-; [ "$status" -eq 130 ]
	grep -q 'on the clipboard' "$SPY/notes"; [ "$(command cat "$SPY/pasted")" = $'$ echo hi\nhi\nexit code 0 ' ]
	! grep -q '^key' "$SPY/keys"
}

@test "in a terminal it starts in the folder of the program in front, elsewhere at home" {
	(cd "$HOME/project"; exec sleep 20) 3>&- > /dev/null 2>&1 & pid=$!
	printf '#!/usr/bin/env bash\ncase "$*" in *tty=*) echo pts/9 ;; *) printf "1 Ss\\n%s S+\\n" ;; esac\n' "$pid" > "$BIN/ps"
	printf '#!/usr/bin/env bash\necho 8\n' > "$BIN/pgrep"; printf '#!/usr/bin/env bash\nexit 1\n' > "$BIN/tmux"; chmod +x "$BIN"/*
	WINDOW_CLASS=Alacritty lands pwd 0 $'$ pwd\n'"$HOME/project"$'\nexit code 0'
	WINDOW_CLASS=firefox lands pwd 0 $'$ pwd\n'"$HOME"$'\nexit code 0'
}

@test "the window is the big popup, and nothing of the recording stays behind" {
	lands 'echo x' 0 $'$ echo x\nx\nexit code 0'
	grep -qx 'window.dimensions.columns=172' "$SPY/alacritty"; grep -qx 'window.dimensions.lines=40' "$SPY/alacritty"
	[ -z "$(command ls -A "$XDG_RUNTIME_DIR" | grep shell-output || true)" ]
	! grep -q rofi "$SHELL_OUTPUT"
}
