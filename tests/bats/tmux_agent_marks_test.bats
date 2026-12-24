#!/usr/bin/env bats

setup() {
	REPO_ROOT="$(cd "$(dirname "$BATS_TEST_FILENAME")/../.." && pwd)"
	TMUX_SOCKET_DIR=$(mktemp -d /tmp/tmux-marks-bats-XXXXXX)
	SOCKET_NAME="marks-${BATS_TEST_NUMBER}-$$"
	private_tmux new-session -d -s marks -n work 'sleep 60'
	private_tmux split-window -d -t marks: 'sleep 60'
	# Only the marks are under test, so load just the lines that draw them.
	grep -E '^(left_sep|right_sep)=|^set -g (window-status(-current)?-format|pane-border-format) ' \
		"$REPO_ROOT/.tmux.conf" >"$TMUX_SOCKET_DIR/marks.conf"
	private_tmux source-file "$TMUX_SOCKET_DIR/marks.conf"
	ACTIVE=$(private_tmux list-panes -t marks: -f '#{pane_active}' -F '#{pane_id}')
	OTHER=$(private_tmux list-panes -t marks: -f '#{?pane_active,0,1}' -F '#{pane_id}')
}

private_tmux() {
	env -u TMUX TMUX_TMPDIR="$TMUX_SOCKET_DIR" \
		tmux -L "$SOCKET_NAME" -f /dev/null "$@"
}

teardown() {
	private_tmux kill-server 2>/dev/null || true
	rm -rf "$TMUX_SOCKET_DIR"
}

set_pane() { private_tmux set-option -p -t "$1" "$2" "$3"; }
window() { private_tmux display-message -p -t "$ACTIVE" "$(private_tmux show-options -gv window-status-format)"; }
current() { private_tmux display-message -p -t "$ACTIVE" "$(private_tmux show-options -gv window-status-current-format)"; }
border() { private_tmux display-message -p -t "$1" "$(private_tmux show-options -gv pane-border-format)"; }

@test "no mark without a declaration" {
	[[ "$(window)" == *work* && "$(window)" != *[✓?]* ]]
	[[ "$(border "$ACTIVE")" != *[✓?]* ]]
}

@test "a done agent in a pane that is not active marks its window and its own border" {
	set_pane "$OTHER" @session_done sid
	set_pane "$OTHER" @claude_state idle
	[[ "$(window)" == *"✓ work"* ]]
	[[ "$(border "$OTHER")" == " ✓ "* ]]
	[[ "$(border "$ACTIVE")" != *✓* ]]
}

@test "the done mark hides while the agent works again" {
	set_pane "$OTHER" @session_done sid
	set_pane "$OTHER" @claude_state working
	[[ "$(window)" != *[✓?]* && "$(current)" != *[✓?]* ]]
	[[ "$(border "$OTHER")" != *✓* ]]
}

@test "a question stays while the agent works and goes when Piotr types" {
	set_pane "$ACTIVE" @session_waits 200
	set_pane "$ACTIVE" @agent_human_input 100
	set_pane "$ACTIVE" @claude_state working
	[[ "$(window)" == *"? work"* && "$(current)" == *"? work"* ]]
	[[ "$(border "$ACTIVE")" == " ? "* ]]
	set_pane "$ACTIVE" @agent_human_input 300
	[[ "$(window)" != *\?* && "$(current)" != *\?* ]]
	[[ "$(border "$ACTIVE")" != *\?* ]]
}

@test "waiting for Piotr wins over done in one window" {
	set_pane "$OTHER" @session_done sid
	set_pane "$OTHER" @claude_state idle
	[[ "$(current)" == *"✓ work"* ]]
	set_pane "$ACTIVE" @session_waits 200
	[[ "$(window)" == *"? work"* && "$(window)" != *✓* ]]
	[[ "$(border "$ACTIVE")" == " ? "* ]]
}

@test "a permission prompt shows while the agent state is working" {
	set_pane "$OTHER" @agent_wait "permission 1"
	set_pane "$OTHER" @claude_state working
	[[ "$(window)" == *"? work"* ]]
	[[ "$(border "$OTHER")" == " ? "* ]]
}
