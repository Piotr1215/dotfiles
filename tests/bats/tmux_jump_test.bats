#!/usr/bin/env bats

# Ctrl+3 on a cockpit "jump:<name>" token runs __tmux_jump.sh. The cockpit names
# rows gordon (pane tagged triage in task) and kendra (tagged intake), and both
# live in the one task session, so these tests pin that each token lands on its
# own agent's window and pane by id, whatever window is active and wherever the
# windows sit, and that pressing the token you are already on stays there.

setup() {
  SCRIPT="${BATS_TEST_DIRNAME}/../../scripts/__tmux_jump.sh"
  SOCKET="tmux-jump-${BATS_TEST_NUMBER}-$$"
  CMDLOG="${BATS_TEST_TMPDIR}/tmux-commands"
  : > "$CMDLOG"
  PLAIN=$(tmux -L "$SOCKET" -f /dev/null new-session -d -s home -x 200 -y 60 -P -F "#{pane_id}" cat)
  tmux -L "$SOCKET" set -g base-index 1
  # Plain panes: a login shell killed while it starts can crash (28 Dec, a false security alarm).
  tmux -L "$SOCKET" set -g default-command "exec cat"

  # task mirrors tmuxinator: todo holds the margin, two tuis and Gordon (tagged
  # triage); Kendra's window (tagged intake) is inserted after it by hand.
  MARGIN=$(tmux -L "$SOCKET" new-session -d -s task -n todo -x 200 -y 60 -P -F '#{pane_id}')
  tmux -L "$SOCKET" split-window -d -t "$MARGIN"
  tmux -L "$SOCKET" split-window -d -h -t "$MARGIN"
  GORDON=$(tmux -L "$SOCKET" split-window -d -t "$MARGIN" -P -F '#{pane_id}')
  tmux -L "$SOCKET" set -p -t "$GORDON" @agent_name triage
  KENDRA=$(tmux -L "$SOCKET" new-window -d -a -t task:todo -n kendra -P -F '#{pane_id}')
  tmux -L "$SOCKET" set -p -t "$KENDRA" @agent_name intake

  # The state that broke the jump: Kendra's window visited last, and inside todo
  # the margin pane active rather than Gordon.
  tmux -L "$SOCKET" select-pane -t "$MARGIN"
  tmux -L "$SOCKET" select-window -t task:kendra

  # A worker session tagged with its own name, plus an active shell split.
  WORKER=$(tmux -L "$SOCKET" new-session -d -s eng-infra-config-DEVOPS-1017 -P -F '#{pane_id}')
  tmux -L "$SOCKET" set -p -t "$WORKER" @agent_name eng-infra-config-DEVOPS-1017
  WORKER_SHELL=$(tmux -L "$SOCKET" split-window -t "$WORKER" -P -F '#{pane_id}')
  tmux -L "$SOCKET" new-session -d -s scratch-1923

  # Two sessions whose agents share a tag, the cockpit's session:window case.
  POKE_A=$(tmux -L "$SOCKET" new-session -d -s poke-a -n agent -P -F '#{pane_id}')
  POKE_B=$(tmux -L "$SOCKET" new-session -d -s poke-b -n agent -P -F '#{pane_id}')
  tmux -L "$SOCKET" set -p -t "$POKE_A" @agent_name poke
  tmux -L "$SOCKET" set -p -t "$POKE_B" @agent_name poke

  # The script calls `tmux` by name and takes no socket, so a wrapper on PATH is
  # the seam. It pins calls to the test server and supplies fake clients.
  # A headless server has no client, so the wrapper simulates the target pane
  # selection and logs switch-client.
  # notify-send is stubbed so no popup reaches the desktop.
  BIN="${BATS_TEST_TMPDIR}/bin"
  mkdir -p "$BIN"
  cat > "$BIN/tmux" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$CMDLOG"
if [ "\$1" = list-clients ]; then
  printf '%s\n' '/dev/pts/old|10' '/dev/pts/recent|20'
  exit 0
fi
if [ "\$1" = display-message ] && [ "\$2" = -c ]; then
  printf '%s\n' "\${FAKE_CLIENT_PID:-}"
  exit 0
fi
if [ "\$1" = switch-client ]; then
  case "\$5" in %*) $(command -v tmux) -L "$SOCKET" select-window -t "\$5"; $(command -v tmux) -L "$SOCKET" select-pane -t "\$5" ;; esac
  exit 0
fi
exec $(command -v tmux) -L "$SOCKET" "\$@"
EOS
  printf '#!/usr/bin/env bash\nprintf "notify %%s\\n" "$*" >> %q\n' "$CMDLOG" > "$BIN/notify-send"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "${FAKE_TTY:-not a tty}"\n' > "$BIN/tty"
  # xdotool owns a window only for FAKE_WINDOW_PID, and logs what it is asked.
  cat > "$BIN/xdotool" <<EOS
#!/usr/bin/env bash
printf 'xdotool %s\n' "\$*" >> "$CMDLOG"
if [ "\$1" = search ] && [ "\$3" = "\${FAKE_WINDOW_PID:-}" ]; then echo 4242; fi
exit 0
EOS
  chmod +x "$BIN/tmux" "$BIN/notify-send" "$BIN/tty" "$BIN/xdotool"
}

teardown() {
  tmux -L "$SOCKET" kill-server 2>/dev/null || true
}

jump_from() { # jump_from CURRENT-PANE TOKEN
  : > "$CMDLOG"
  run env -u TMUX -u TMUX_PANE PATH="$BIN:$PATH" FAKE_CURRENT_PANE="$1" FAKE_CLIENT_PID="${FAKE_CLIENT_PID:-}" FAKE_WINDOW_PID="${FAKE_WINDOW_PID:-}" "$SCRIPT" "${@:2}"
}

switched_to() {
  sed -n 's/^switch-client -c [^ ]* -t //p' "$CMDLOG" | tail -1
}

landed_on() { # landed_on PANE: the pane is the active pane of its session's current window
  [ "$(switched_to)" = "$1" ] &&
    [ "$(tmux -L "$SOCKET" display-message -p -t "$1" '#{window_active}#{pane_active}')" = 11 ]
}

@test "outside task, jump:gordon lands on gordon although kendra's window is active" {
  jump_from "$PLAIN" jump:gordon
  [ "$status" -eq 0 ]
  landed_on "$GORDON"
  [ "$(tmux -L "$SOCKET" display-message -p -t "$KENDRA" '#{window_active}')" -eq 0 ]
}

@test "a pane id lands on that tagged pane, and an untagged pane id is refused" {
  # The sudo gate's Alt+n and Go to row pass the pane of the agent asking for root.
  jump_from "$PLAIN" "$POKE_B"
  [ "$status" -eq 0 ]
  landed_on "$POKE_B"
  jump_from "$PLAIN" "$WORKER_SHELL"
  [ -z "$(switched_to)" ]
  grep -q "^notify tmux-jump no live agent for $WORKER_SHELL" "$CMDLOG"
}

@test "--pane lands on an untagged pane, and takes a pane id only" {
  # sng's rows for sessions that are not on the bus.
  jump_from "$PLAIN" --pane "$WORKER_SHELL"
  [ "$status" -eq 0 ]
  landed_on "$WORKER_SHELL"
  jump_from "$PLAIN" --pane scratch-1923
  [ -z "$(switched_to)" ]
}

@test "the cockpit's gordon token resolves to the pane tagged triage" {
  [ "$(tmux -L "$SOCKET" show-options -pqv -t "$GORDON" @agent_name)" = triage ]
  jump_from "$PLAIN" jump:gordon
  ! grep -q '^notify' "$CMDLOG"
  landed_on "$GORDON"
}

@test "on gordon, jump:gordon stays on gordon" {
  jump_from "$GORDON" jump:gordon
  landed_on "$GORDON"
}

@test "on kendra, jump:kendra stays on kendra" {
  jump_from "$KENDRA" jump:kendra
  landed_on "$KENDRA"
}

@test "on kendra, jump:gordon lands on gordon" {
  jump_from "$KENDRA" jump:gordon
  landed_on "$GORDON"
}

@test "the cockpit's kendra row lands on kendra, from outside and from gordon" {
  jump_from "$PLAIN" jump:kendra
  landed_on "$KENDRA"
  jump_from "$GORDON" jump:kendra
  landed_on "$KENDRA"
}

@test "from the margin pane in gordon's window, jump:gordon lands on gordon" {
  tmux -L "$SOCKET" select-window -t task:todo
  jump_from "$MARGIN" jump:gordon
  landed_on "$GORDON"
}

@test "windows are found by tag, not index" {
  # Kendra's window moved in front of todo shifts every index.
  tmux -L "$SOCKET" move-window -s task:kendra -t task:9
  tmux -L "$SOCKET" move-window -s task:todo -t task:5
  tmux -L "$SOCKET" move-window -s task:9 -t task:1
  tmux -L "$SOCKET" select-window -t task:kendra
  jump_from "$PLAIN" jump:gordon
  landed_on "$GORDON"
  jump_from "$GORDON" jump:gordon
  landed_on "$GORDON"
}

@test "a worker's tag lands on its agent pane, not the active shell split" {
  [ "$(tmux -L "$SOCKET" display-message -p -t "$WORKER_SHELL" '#{pane_active}')" -eq 1 ]
  jump_from "$PLAIN" jump:eng-infra-config-DEVOPS-1017
  landed_on "$WORKER"
}

@test "a shared tag resolves by session and window" {
  jump_from "$PLAIN" jump:poke-b:agent
  landed_on "$POKE_B"
  jump_from "$PLAIN" jump:poke-a:agent
  landed_on "$POKE_A"
}

@test "an id inside a session name still reaches its agent" {
  jump_from "$PLAIN" jump:DEVOPS-1017
  landed_on "$WORKER"
}

@test "a surviving session without a tagged agent is rejected as stale" {
  jump_from "$PLAIN" jump:1923
  [ "$status" -eq 0 ]
  ! grep -q '^switch-client' "$CMDLOG"
  grep -q '^notify tmux-jump no live agent for 1923' "$CMDLOG"
}

@test "an unknown name notifies and switches nothing" {
  jump_from "$PLAIN" jump:192
  [ "$status" -eq 0 ]
  ! grep -q '^switch-client' "$CMDLOG"
  grep -q '^notify tmux-jump no live agent for 192' "$CMDLOG"
}

@test "an empty hint does nothing" {
  jump_from "$PLAIN" jump:
  [ "$status" -eq 0 ]
  [ ! -s "$CMDLOG" ]
}

@test "a duplicate agent label is rejected" {
  jump_from "$PLAIN" jump:poke
  ! grep -q '^switch-client' "$CMDLOG"
  grep -q '^notify tmux-jump ambiguous target poke' "$CMDLOG"
}

@test "a duplicate session and window target is rejected" {
  extra=$(tmux -L "$SOCKET" split-window -d -t "$POKE_A" -P -F '#{pane_id}')
  tmux -L "$SOCKET" set -p -t "$extra" @agent_name another
  jump_from "$PLAIN" jump:poke-a:agent
  ! grep -q '^switch-client' "$CMDLOG"
  grep -q '^notify tmux-jump ambiguous target poke-a:agent' "$CMDLOG"
}

@test "a hint without a client tty uses the most recently active client" {
  jump_from "$PLAIN" jump:gordon
  grep -q '^switch-client -c /dev/pts/recent -t ' "$CMDLOG"
}

@test "a matching calling tty takes precedence over activity" {
  : > "$CMDLOG"
  run env -u TMUX -u TMUX_PANE PATH="$BIN:$PATH" FAKE_TTY=/dev/pts/old "$SCRIPT" jump:gordon
  [ "$status" -eq 0 ]
  grep -q '^switch-client -c /dev/pts/old -t ' "$CMDLOG"
}

@test "a session fallback with multiple tagged panes is rejected" {
  jump_from "$PLAIN" jump:task
  ! grep -q '^switch-client' "$CMDLOG"
  grep -q '^notify tmux-jump ambiguous target task' "$CMDLOG"
}

@test "a jump raises the terminal window that shows the client" {
  # Piotr, 28 Nov: "when I click go to your pane but alacritty is not in focus it
  # should put it in focus". The client runs under the terminal's shell: here the
  # client is this test's process and the window belongs to its parent.
  FAKE_CLIENT_PID=$$ FAKE_WINDOW_PID=$PPID jump_from "$PLAIN" "$POKE_B"
  [ "$status" -eq 0 ]
  landed_on "$POKE_B"
  grep -q '^display-message -c /dev/pts/recent -p #{client_pid}$' "$CMDLOG"
  grep -q "^xdotool search --pid $$\$" "$CMDLOG"
  [ "$(grep '^xdotool windowactivate' "$CMDLOG")" = "xdotool windowactivate 4242" ]
}

@test "a refused jump raises no window" {
  FAKE_CLIENT_PID=$$ FAKE_WINDOW_PID=$PPID jump_from "$PLAIN" "$WORKER_SHELL"
  [ -z "$(grep '^xdotool' "$CMDLOG")" ]
}

@test "an agent:// link on screen lands on that agent" {
  jump_from "$PLAIN" agent://eng-infra-config-DEVOPS-1017
  landed_on "$WORKER"
}

@test "a session that joined the bus late is found by its bus name while it runs" {
  tmux -L "$SOCKET" set -p -t "$WORKER_SHELL" @agent_bus_name late-one
  tmux -L "$SOCKET" set -p -t "$WORKER_SHELL" @agent_bus "$$:$(awk '{print $22}' "/proc/$$/stat")"
  jump_from "$PLAIN" agent://late-one
  landed_on "$WORKER_SHELL"

  # Its pane id stays refused: the sudo gate jumps to tagged agents only.
  : > "$CMDLOG"
  jump_from "$PLAIN" "$WORKER_SHELL"
  [ -z "$(grep '^switch-client' "$CMDLOG")" ]

  # The same pid with another start time is another process.
  tmux -L "$SOCKET" set -p -t "$WORKER_SHELL" @agent_bus "$$:1"
  : > "$CMDLOG"
  jump_from "$PLAIN" agent://late-one
  [ -z "$(grep '^switch-client' "$CMDLOG")" ]
}

@test "the terminal's hint takes an agent:// link without the text around it" {
  run python3 - "${BATS_TEST_DIRNAME}/../../.config/alacritty/alacritty.toml" <<'PY'
import re, sys, tomllib
hints = tomllib.load(open(sys.argv[1], "rb"))["hints"]["enabled"]
hint = next(h for h in hints if h["regex"].startswith("jump:"))
assert hint["mouse"] == {"enabled": True, "mods": "Shift"}
for text, want in {"ask agent://file-notes-picker.": "agent://file-notes-picker", "(agent://a.b_c-1), then": "agent://a.b_c-1",
                   "`agent://gordon`": "agent://gordon", "on jump:task:todo now": "jump:task:todo"}.items():
    assert re.search(hint["regex"], text)[0] == want, text
assert not re.search(hint["regex"], "agent:// and useragent:x")
PY
  [ "$status" -eq 0 ]
}
