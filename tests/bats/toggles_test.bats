#!/usr/bin/env bats

setup() {
  SCRIPT="${BATS_TEST_DIRNAME}/../../scripts/__toggles.sh"
  FLAGS="${BATS_TEST_TMPDIR}/flags"
  mkdir -p "$FLAGS"
  export TOGGLES_CONF="${BATS_TEST_TMPDIR}/toggles.conf"
  export TOGGLES_STATE_DIR="${BATS_TEST_TMPDIR}/state"
  write_conf
}

@test "arnold dm toggle reads rule state and sets explicit targets" {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat >"$BATS_TEST_TMPDIR/bin/intake" <<'EOF'
#!/usr/bin/env bash
if [ "$1 $2" = "rules list" ]; then
  cat "$BATS_TEST_TMPDIR/rules.json"
else
  printf '%s\n' "$*" >> "$BATS_TEST_TMPDIR/actions"
fi
EOF
  chmod +x "$BATS_TEST_TMPDIR/bin/intake"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  export TOGGLES_CONF="${BATS_TEST_DIRNAME}/../../scripts/__toggles.conf"
  printf '[{"id":"arnold-dm-skip","enabled":true}]\n' > "$BATS_TEST_TMPDIR/rules.json"
  run "$SCRIPT" __preview arnold-dm-skip
  [ "$status" -eq 0 ]
  [[ "$output" == *"state:  skip"* ]]
  run "$SCRIPT" __run arnold-dm-skip off
  [ "$status" -eq 0 ]
  [[ "$(cat "$BATS_TEST_TMPDIR/actions")" == 'rules disable events-slack arnold-dm-skip --by gordon --why toggle board' ]]
  printf '[{"id":"arnold-dm-skip","enabled":false}]\n' > "$BATS_TEST_TMPDIR/rules.json"
  run "$SCRIPT" __preview arnold-dm-skip
  [[ "$output" == *"state:  deliver"* ]]
  run "$SCRIPT" __run arnold-dm-skip on
  [ "$status" -eq 0 ]
  [[ "$(tail -n 1 "$BATS_TEST_TMPDIR/actions")" == 'rules enable events-slack arnold-dm-skip --by gordon --why toggle board' ]]
  printf '[]\n' > "$BATS_TEST_TMPDIR/rules.json"
  run "$SCRIPT" __flip arnold-dm-skip
  [[ "$(wc -l < "$BATS_TEST_TMPDIR/actions")" -eq 2 ]]
  [[ "$(cat "$TOGGLES_STATE_DIR/arnold-dm-skip.last")" == *refused* ]]
}

# Fake toggles only: flag files under the test tmpdir, never the real seeds,
# never a real tmux, never /tmp/timeoff_mode.
write_conf() {
  cat >"$TOGGLES_CONF" <<EOF
alpha_status() { [ -f "${FLAGS}/alpha" ]; }
alpha_on() { touch "${FLAGS}/alpha"; }
alpha_off() { rm -f "${FLAGS}/alpha"; }

beta_status() { [ -f "${FLAGS}/beta" ]; }
beta_on() { touch "${FLAGS}/beta"; }
beta_off() { rm -f "${FLAGS}/beta"; }

broken_status() { echo "sensor offline" >&2; return 2; }
broken_on() { touch "${FLAGS}/broken"; }
broken_off() { rm -f "${FLAGS}/broken"; }

chain_status() { [ -f "${FLAGS}/chain" ]; }
chain_on() {
	touch "${FLAGS}/chain_step1"
	/bin/sh -c 'echo "step2 blew up" >&2; exit 7'
	touch "${FLAGS}/chain_step3"
	touch "${FLAGS}/chain"
}
chain_off() { rm -f "${FLAGS}/chain"; }

toggle_register "alpha" "alpha_status" "alpha_on" "alpha_off"
toggle_register "beta" "beta_status" "beta_on" "beta_off" \
	"Beta guards the beta flag used by the fake suite."
toggle_register "broken" "broken_status" "broken_on" "broken_off"
toggle_register "chain" "chain_status" "chain_on" "chain_off"
EOF
}

@test "render tags every toggle with its current state" {
  touch "${FLAGS}/alpha"

  run "$SCRIPT" __render

  [ "$status" -eq 0 ]
  [[ "$output" == *"[on ] alpha"* ]]
  [[ "$output" == *"[off] beta"* ]]
}

@test "flip turns an off toggle on and an on toggle off" {
  run "$SCRIPT" __flip alpha
  [ "$status" -eq 0 ]
  [ -f "${FLAGS}/alpha" ]
  [[ "$(<"${TOGGLES_STATE_DIR}/alpha.last")" == *"alpha: off -> on"* ]]

  run "$SCRIPT" __flip alpha
  [ "$status" -eq 0 ]
  [ ! -f "${FLAGS}/alpha" ]
  [[ "$(<"${TOGGLES_STATE_DIR}/alpha.last")" == *"alpha: on -> off"* ]]
}

@test "a multi-selection flips each toggle independently" {
  touch "${FLAGS}/alpha"

  # Board rows passed through raw, tag and all, the way fzf hands over {+}
  run "$SCRIPT" __flip '[on ] alpha' '[off] beta'

  [ "$status" -eq 0 ]
  [ ! -f "${FLAGS}/alpha" ]
  [ -f "${FLAGS}/beta" ]
}

@test "a composite action stops at the first failing step" {
  run "$SCRIPT" __flip chain

  [ "$status" -eq 0 ]
  [ -f "${FLAGS}/chain_step1" ]
  [ ! -f "${FLAGS}/chain_step3" ]
  [ ! -f "${FLAGS}/chain" ]

  result="$(<"${TOGGLES_STATE_DIR}/chain.last")"
  [[ "$result" == *"outcome: failed (exit 7)"* ]]
  [[ "$result" == *"step2 blew up"* ]]
}

@test "an unreadable state renders the unknown tag and blocks the flip" {
  run "$SCRIPT" __render
  [[ "$output" == *"[?? ] broken"* ]]

  run "$SCRIPT" __flip broken

  [ "$status" -eq 0 ]
  [ ! -f "${FLAGS}/broken" ]
  result="$(<"${TOGGLES_STATE_DIR}/broken.last")"
  [[ "$result" == *"refused"* ]]
  [[ "$result" == *"sensor offline"* ]]
}

@test "preview shows the state, the pending action and the last result" {
  run "$SCRIPT" __flip alpha
  [ -f "${FLAGS}/alpha" ]

  run "$SCRIPT" __preview '[on ] alpha'

  [ "$status" -eq 0 ]
  [[ "$output" == *"toggle: alpha"* ]]
  [[ "$output" == *"state:  on"* ]]
  [[ "$output" == *"runs alpha_off to switch to off"* ]]
  [[ "$output" == *"alpha_off ()"* ]]
  [[ "$output" == *"last result:"* ]]
  [[ "$output" == *"outcome: ok (exit 0)"* ]]
}

@test "preview explains a state it cannot read instead of offering a flip" {
  run "$SCRIPT" __preview broken

  [ "$status" -eq 0 ]
  [[ "$output" == *"state:  unknown"* ]]
  [[ "$output" == *"refuses"* ]]
  [[ "$output" == *"sensor offline"* ]]
  [[ "$output" == *"(nothing run yet)"* ]]
}

@test "labels rename the two states in tags, records and preview" {
  cat >>"$TOGGLES_CONF" <<EOF
gamma_status() { [ -f "${FLAGS}/gamma" ]; }
gamma_on() { touch "${FLAGS}/gamma"; }
gamma_off() { rm -f "${FLAGS}/gamma"; }
toggle_register "gamma" "gamma_status" "gamma_on" "gamma_off" "Gamma switches between travel and home." "travel" "home"
EOF

  run "$SCRIPT" __render
  [ "$status" -eq 0 ]
  [[ "$output" == *"[home  ] gamma"* ]]
  [[ "$output" == *"[off   ] alpha"* ]]

  run "$SCRIPT" __flip gamma
  [ "$status" -eq 0 ]
  [ -f "${FLAGS}/gamma" ]
  [[ "$(<"${TOGGLES_STATE_DIR}/gamma.last")" == *"gamma: home -> travel"* ]]

  run "$SCRIPT" __preview "[travel] gamma"
  [ "$status" -eq 0 ]
  [[ "$output" == *"state:  travel"* ]]
  [[ "$output" == *"switch to home"* ]]
}

@test "preview shows the registered description paragraph" {
  run "$SCRIPT" __preview "[off] beta"

  [ "$status" -eq 0 ]
  [[ "$output" == *"Beta guards the beta flag used by the fake suite."* ]]
}

@test "a toggle without a description still previews cleanly" {
  run "$SCRIPT" __preview "[off] alpha"

  [ "$status" -eq 0 ]
  [[ "$output" == *"state:  off"* ]]
  [[ "$output" != *"Beta guards"* ]]
}

# The suite above runs against a fake conf, so it proves nothing about the
# real one. This sources the actual file with a stubbed toggle_register: a
# syntax error, a top-level side effect that fails, or a duplicate name shows
# up here instead of at board launch. No status action ever runs.
@test "ctrl-e runs a toggle's own edit action and falls back to the config" {
  cat >>"$TOGGLES_CONF" <<EOF
toggle_edit_action "alpha" "touch ${FLAGS}/alpha_edited"
EOF

  run "$SCRIPT" __edit '[off] alpha'
  [ "$status" -eq 0 ]
  [ -f "${FLAGS}/alpha_edited" ]

  fake_editor="${BATS_TEST_TMPDIR}/fake-editor"
  cat >"$fake_editor" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$1" > "${BATS_TEST_TMPDIR}/edit.log"
EOF
  chmod +x "$fake_editor"

  run env EDITOR="$fake_editor" "$SCRIPT" __edit '[off] beta'
  [ "$status" -eq 0 ]
  [[ "$(<"${BATS_TEST_TMPDIR}/edit.log")" == "$TOGGLES_CONF" ]]
}

setup_agent_stub() {
  export TOGGLES_TMUX="${BATS_TEST_TMPDIR}/tmux"
  export TMUX="dummy-session"
  export TMUX_LOG="${BATS_TEST_TMPDIR}/tmux.log"
  cat >"$TOGGLES_TMUX" <<'EOF'
#!/usr/bin/env bash
printf '<%s>' "$@" >>"$TMUX_LOG"
printf '\n' >>"$TMUX_LOG"
if [[ "$1" == new-window ]]; then printf '%%99\n'; fi
EOF
  chmod +x "$TOGGLES_TMUX"
}

@test "agent opens the code repository and sends its waiting prompt to the new pane" {
  setup_agent_stub
  repo="${BATS_TEST_TMPDIR}/code-repo"
  mkdir -p "$repo/sub"
  git -C "$repo" init -q
  touch "$repo/sub/file.sh"
  printf 'toggle_register "coded" "true" "true" "true" "Code: %s/sub/file.sh. Plan: later"\n' "$repo" >>"$TOGGLES_CONF"

  run "$SCRIPT" __agent '[off] coded'
  [ "$status" -eq 0 ]
  mapfile -t calls <"$TMUX_LOG"
  [ "${calls[0]}" = "<new-window><-P><-F><#{pane_id}><-c><$repo><-n><coded>" ]
  [ "${calls[1]}" = '<send-keys><-t><%99><c "Toggle board: coded, registered in scripts/__toggles.conf of ~/dev/dotfiles. Do nothing yet. Wait for my instructions."><Enter>' ]
}

@test "agent falls back to the config repository when code is absent or missing" {
  setup_agent_stub
  repo="${BATS_TEST_TMPDIR}/conf-repo"
  mkdir -p "$repo/sub"
  git -C "$repo" init -q
  cp "$TOGGLES_CONF" "$repo/sub/toggles.conf"
  export TOGGLES_CONF="$repo/sub/toggles.conf"
  printf 'toggle_register "missing" "true" "true" "true" "Code: %s/missing/file.sh."\n' "$repo" >>"$TOGGLES_CONF"

  run "$SCRIPT" __agent '[off] alpha'
  [ "$status" -eq 0 ]
  run "$SCRIPT" __agent '[off] missing'
  [ "$status" -eq 0 ]
  mapfile -t calls <"$TMUX_LOG"
  [ "${calls[0]}" = "<new-window><-P><-F><#{pane_id}><-c><$repo><-n><alpha>" ]
  [ "${calls[2]}" = "<new-window><-P><-F><#{pane_id}><-c><$repo><-n><missing>" ]
}

@test "agent expands home and uses a code directory outside git" {
  setup_agent_stub
  export HOME="${BATS_TEST_TMPDIR}/home"
  mkdir -p "$HOME/code"
  touch "$HOME/code/file.sh"
  printf '%s\n' 'toggle_register "home-code" "true" "true" "true" "Code: ~/code/file.sh."' >>"$TOGGLES_CONF"

  run "$SCRIPT" __agent '[off] home-code'
  [ "$status" -eq 0 ]
  mapfile -t calls <"$TMUX_LOG"
  [ "${calls[0]}" = "<new-window><-P><-F><#{pane_id}><-c><$HOME/code><-n><home-code>" ]
}

@test "agent requires tmux and makes no tmux calls outside a session" {
  setup_agent_stub
  unset TMUX
  run "$SCRIPT" __agent '[off] alpha'
  [ "$status" -ne 0 ]
  [[ "$output" == *"tmux session is required"* ]]
  [ ! -e "$TMUX_LOG" ]
}

@test "ctrl-a launches the selected row and closes the popup chain" {
  setup_agent_stub
  mkdir -p "${BATS_TEST_TMPDIR}/bin"
  cat >"${BATS_TEST_TMPDIR}/bin/fzf" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$FZF_ARGS"
cat >/dev/null
printf 'ctrl-a\n[off] alpha\n'
EOF
  chmod +x "${BATS_TEST_TMPDIR}/bin/fzf"
  export FZF_ARGS="${BATS_TEST_TMPDIR}/fzf-args"
  export PATH="${BATS_TEST_TMPDIR}/bin:$PATH"
  marker="${BATS_TEST_TMPDIR}/return-marker"

  run "$SCRIPT" --return-marker "$marker"
  [ "$status" -eq 0 ]
  [ ! -e "$marker" ]
  grep -Fx -- '--expect=ctrl-c,ctrl-a' "$FZF_ARGS"
  grep -F '<-n><alpha>' "$TMUX_LOG"
}

@test "an info action prints live output in the preview and only there" {
  cat >>"$TOGGLES_CONF" <<EOF
toggle_info_action "alpha" "echo scored-42-rows"
EOF

  run "$SCRIPT" __preview "[off] alpha"
  [ "$status" -eq 0 ]
  [[ "$output" == *"info:"* ]]
  [[ "$output" == *"scored-42-rows"* ]]

  run "$SCRIPT" __preview "[off] beta"
  [ "$status" -eq 0 ]
  [[ "$output" != *"info:"* ]]
}

@test "the real config parses and registers unique toggle names" {
  run bash -c '
    declare -A seen=()
    toggle_register() {
      if [ -n "${seen[$1]:-}" ]; then
        echo "duplicate toggle: $1"
        exit 1
      fi
      seen[$1]=1
    }
    toggle_edit_action() { :; }
    toggle_info_action() { :; }
    source "$1"
    echo "registered ${#seen[@]}"
  ' _ "${BATS_TEST_DIRNAME}/../../scripts/__toggles.conf"
  [ "$status" -eq 0 ]
  [[ "$output" =~ ^registered\ [0-9]+$ ]]
  [ "${output#registered }" -ge 1 ]
}

setup_injection_guard() {
  export HOME="${BATS_TEST_TMPDIR}/guard-home"
  export TOGGLES_CONF="${BATS_TEST_DIRNAME}/../../scripts/__toggles.conf"
  export INJECTION_GUARD_STATE="${BATS_TEST_TMPDIR}/guard-state"
  export INJECTION_GUARD_BIN="${BATS_TEST_TMPDIR}/guard-stub"
  export INJECTION_GUARD_CALLS="${BATS_TEST_TMPDIR}/guard-calls"
  mkdir -p "$HOME" "$INJECTION_GUARD_STATE"
  cat >"$INJECTION_GUARD_BIN" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$INJECTION_GUARD_CALLS"
case "$1" in
  on) touch "$INJECTION_GUARD_STATE/enabled" ;;
  off) rm -f "$INJECTION_GUARD_STATE/enabled" ;;
  status) : ;;
  *) exit 1 ;;
esac
EOF
  chmod +x "$INJECTION_GUARD_BIN"
}

@test "injection guard status follows the flag" {
  setup_injection_guard
  run "$SCRIPT" __preview injection-guard
  [ "$status" -eq 0 ]
  [[ "$output" == *"state:  off"* ]]

  touch "$INJECTION_GUARD_STATE/enabled"
  run "$SCRIPT" __preview injection-guard
  [ "$status" -eq 0 ]
  [[ "$output" == *"state:  on"* ]]
  [ "$(cat "$INJECTION_GUARD_CALLS")" = "$(printf 'status\nstatus')" ]
}

@test "injection guard on calls the guard and verifies the flag" {
  setup_injection_guard
  run "$SCRIPT" __run injection-guard on
  [ "$status" -eq 0 ]
  [ -e "$INJECTION_GUARD_STATE/enabled" ]
  run "$SCRIPT" __preview injection-guard
  [ "$status" -eq 0 ]
  [[ "$output" == *"state:  on"* ]]
  [ "$(cat "$INJECTION_GUARD_CALLS")" = "$(printf 'on\nstatus')" ]
}

@test "injection guard off calls the guard and verifies the flag" {
  setup_injection_guard
  touch "$INJECTION_GUARD_STATE/enabled"
  run "$SCRIPT" __run injection-guard off
  [ "$status" -eq 0 ]
  [ ! -e "$INJECTION_GUARD_STATE/enabled" ]
  run "$SCRIPT" __preview injection-guard
  [ "$status" -eq 0 ]
  [[ "$output" == *"state:  off"* ]]
  [ "$(cat "$INJECTION_GUARD_CALLS")" = "$(printf 'off\nstatus')" ]
}

@test "injection guard actions fail when the flag does not change" {
  setup_injection_guard
  printf '#!/usr/bin/env bash\nexit 0\n' >"$INJECTION_GUARD_BIN"
  run "$SCRIPT" __run injection-guard on
  [ "$status" -ne 0 ]
  touch "$INJECTION_GUARD_STATE/enabled"
  run "$SCRIPT" __run injection-guard off
  [ "$status" -ne 0 ]
}

@test "Gordon pane digest toggle defaults on and controls shared off flag" {
  export HOME="${BATS_TEST_TMPDIR}/gordon-home"
  export XDG_STATE_HOME="${BATS_TEST_TMPDIR}/gordon-state"
  export TOGGLES_CONF="${BATS_TEST_DIRNAME}/../../scripts/__toggles.conf"
  flag="$XDG_STATE_HOME/gordon/pane-arrival-digest.off"

  run "$SCRIPT" __preview "[active] gordon-pane-digest"
  [ "$status" -eq 0 ]
  [[ "$output" == *"state:  active"* ]]
  [ ! -e "$flag" ]

  run "$SCRIPT" __run gordon-pane-digest off
  [ "$status" -eq 0 ]
  [ -e "$flag" ]

  run "$SCRIPT" __run gordon-pane-digest on
  [ "$status" -eq 0 ]
  [ ! -e "$flag" ]
}

@test "agent profiles toggle defaults full and controls the launch flag" {
  export HOME="${BATS_TEST_TMPDIR}/profiles-home"
  export XDG_STATE_HOME="${BATS_TEST_TMPDIR}/profiles-state"
  export TOGGLES_CONF="${BATS_TEST_DIRNAME}/../../scripts/__toggles.conf"
  flag="$XDG_STATE_HOME/agent-profiles/enabled"

  run "$SCRIPT" __preview "[full] agent-profiles"
  [ "$status" -eq 0 ]
  [[ "$output" == *"state:  full"* ]]
  [ ! -e "$flag" ]

  run "$SCRIPT" __run agent-profiles on
  [ "$status" -eq 0 ]
  [ -e "$flag" ]

  run "$SCRIPT" __run agent-profiles off
  [ "$status" -eq 0 ]
  [ ! -e "$flag" ]
}

@test "Slack DM toggle writes live state and falls back to feed environment" {
  export HOME="${BATS_TEST_TMPDIR}/slack-home"
  export XDG_STATE_HOME="${BATS_TEST_TMPDIR}/slack-state"
  export TOGGLES_CONF="${BATS_TEST_DIRNAME}/../../scripts/__toggles.conf"
  state="$XDG_STATE_HOME/slack-feed/dms"

  run env SLACK_FEED_SKIP_DMS=1 "$SCRIPT" __preview "[off] slack-dms"
  [ "$status" -eq 0 ]
  [[ "$output" == *"state:  off"* ]]
  [ ! -e "$state" ]

  run env SLACK_FEED_SKIP_DMS=0 "$SCRIPT" __preview "[on] slack-dms"
  [ "$status" -eq 0 ]
  [[ "$output" == *"state:  on"* ]]

  run "$SCRIPT" __run slack-dms on
  [ "$status" -eq 0 ]
  [ "$(<"$state")" = on ]

  run env SLACK_FEED_SKIP_DMS=1 "$SCRIPT" __preview "[on] slack-dms"
  [ "$status" -eq 0 ]
  [[ "$output" == *"state:  on"* ]]

  run "$SCRIPT" __run slack-dms off
  [ "$status" -eq 0 ]
  [ "$(<"$state")" = off ]

  run env SLACK_FEED_SKIP_DMS=0 "$SCRIPT" __preview "[off] slack-dms"
  [ "$status" -eq 0 ]
  [[ "$output" == *"state:  off"* ]]
  # Off is a privacy pause for every agent path, not only the feed.
  [[ "$output" == *"Off pauses DMs for every agent"* ]]
  [[ "$output" == *"agent Slack reads of DMs, Slack files"* ]]
}

@test "voice-mode off persists in a flag the unit reads at login, and never disables" {
  stub="${BATS_TEST_TMPDIR}/bin"
  mkdir -p "$stub"
  printf '#!/bin/sh\necho "$*" >>"%s/calls"\n' "$BATS_TEST_TMPDIR" >"$stub/systemctl"
  chmod +x "$stub/systemctl"
  export HOME="${BATS_TEST_TMPDIR}/home" TOGGLES_CONF="${BATS_TEST_DIRNAME}/../../scripts/__toggles.conf"
  flag="$HOME/.local/state/klod-voice/no-listening"
  PATH="$stub:$PATH" run "$SCRIPT" __run voice-mode off
  [ -e "$flag" ]
  PATH="$stub:$PATH" run "$SCRIPT" __run voice-mode on
  [ ! -e "$flag" ]
  grep -Fx -- '--user stop voice-mode.service' "$BATS_TEST_TMPDIR/calls"
  grep -Fx -- '--user enable --now voice-mode.service' "$BATS_TEST_TMPDIR/calls"
  # disable also deletes the unit's link, so the next start finds no unit.
  ! grep -q disable "$BATS_TEST_TMPDIR/calls"
  grep -Fx 'ConditionPathExists=!%h/.local/state/klod-voice/no-listening' \
    "${BATS_TEST_DIRNAME}/../../.config/systemd/user/voice-mode.service"
}

setup_classif_toggle() {
  export HOME="${BATS_TEST_TMPDIR}/classif-home"
  mkdir -p "$HOME/.claude/config" "$HOME/.config/classif" \
    "$HOME/dev/dotfiles/.config/classif" "$HOME/.local/state/classif-vm"
  cat >"$HOME/.claude/config/quick-decisions.json" <<'EOF'
{
  "provider": "classif",
  "classif_hosts": "127.0.0.1:11435=winnow:12b-q4_K_M",
  "openai_project": null
}
EOF
  printf '127.0.0.1:11435=winnow:12b-q4_K_M\n' >"$HOME/dev/dotfiles/.config/classif/hosts"
  ln -s "$HOME/dev/dotfiles/.config/classif/hosts" "$HOME/.config/classif/hosts"
  HELPER="${BATS_TEST_DIRNAME}/../../scripts/__classif_vm_toggle.py"
}

@test "my classif toggle selects interactive VM or PC without changing automation" {
  setup_classif_toggle
  cp "$HOME/.claude/config/quick-decisions.json" "$BATS_TEST_TMPDIR/quick-decisions.json"
  run python3 "$HELPER" status
  [ "$status" -eq 0 ]

  run python3 "$HELPER" pc
  [ "$status" -eq 0 ]
  run python3 "$HELPER" status
  [ "$status" -eq 1 ]
  [ -L "$HOME/.config/classif/hosts" ]
  grep -Fx 'localhost:11434=winnow:12b-q4_K_M' "$HOME/.config/classif/hosts"
  [ -e "$HOME/.local/state/classif-vm/pc-mode" ]
  cmp "$BATS_TEST_TMPDIR/quick-decisions.json" "$HOME/.claude/config/quick-decisions.json"

  run python3 "$HELPER" vm
  [ "$status" -eq 0 ]
  run python3 "$HELPER" status
  [ "$status" -eq 0 ]
  grep -Fx '127.0.0.1:11435=winnow:12b-q4_K_M' "$HOME/.config/classif/hosts"
  [ ! -e "$HOME/.local/state/classif-vm/pc-mode" ]
  cmp "$BATS_TEST_TMPDIR/quick-decisions.json" "$HOME/.claude/config/quick-decisions.json"
}

@test "my classif toggle refuses mismatched interactive route without acting" {
  setup_classif_toggle
  printf '127.0.0.1:11435=winnow:12b-q4_K_M\n' >"$HOME/.config/classif/hosts"
  touch "$HOME/.local/state/classif-vm/pc-mode"
  run python3 "$HELPER" status
  [ "$status" -eq 2 ]
  [[ "$output" == *"disagree"* ]]
}

@test "game action spec inherits the host selected by the toggle" {
  run python3 -c 'import json,sys; assert "hosts" not in json.load(open(sys.argv[1]))' \
    "${BATS_TEST_DIRNAME}/../../.config/classif/specs/game-action.json"
  [ "$status" -eq 0 ]
}

@test "automation tunnel can start in PC mode" {
  ! grep -q 'pc-mode' "${BATS_TEST_DIRNAME}/../../.config/systemd/user/classif-vm-tunnel.service"
}

@test "classif hosts contain one interactive endpoint" {
  hosts="${BATS_TEST_DIRNAME}/../../.config/classif/hosts"
  run bash -c 'grep -vE "^[[:space:]]*(#|$)" "$1"' _ "$hosts"
  [ "$status" -eq 0 ]
  [[ "$output" = "localhost:11434=winnow:12b-q4_K_M" || "$output" = "127.0.0.1:11435=winnow:12b-q4_K_M" ]]
}

@test "automation context toggle reads on without the off flag and flips it" {
  export HOME="${BATS_TEST_TMPDIR}/automation-home"
  export TOGGLES_CONF="${BATS_TEST_DIRNAME}/../../scripts/__toggles.conf"
  export AUTOMATION_STATE="${BATS_TEST_TMPDIR}/automation-state"
  mkdir -p "$HOME"
  run "$SCRIPT" __run automation-context off
  [ "$status" -eq 0 ]
  [ -f "$AUTOMATION_STATE/delivery-off" ]
  run "$SCRIPT" __run automation-context on
  [ "$status" -eq 0 ]
  [ ! -e "$AUTOMATION_STATE/delivery-off" ]
}

@test "explicit run records the action and actor once" {
  export TOGGLES_ACTOR="test agent"
  run "$SCRIPT" __run alpha on
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  result="$(<"$TOGGLES_STATE_DIR/alpha.last")"
  [[ "$result" =~ ^[0-9-]+\ [0-9:]+\ \ flip\ alpha:\ off\ -\>\ on ]]
  [[ "$result" == *$'action: alpha_on\nby: test agent\noutcome: ok (exit 0)'* ]]
  [ "$(wc -l <"$TOGGLES_STATE_DIR/flips.log")" -eq 1 ]
  IFS=$'\t' read -r time name from to outcome rc by <"$TOGGLES_STATE_DIR/flips.log"
  [ "$name" = alpha ] && [ "$from" = off ] && [ "$to" = on ]
  [ "$outcome" = ok ] && [ "$rc" = 0 ] && [ "$by" = 'test agent' ]
}

@test "board flip and nested action create one log entry each" {
  export TOGGLES_ACTOR=board
  run "$SCRIPT" __flip alpha
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$TOGGLES_STATE_DIR/flips.log")" -eq 1 ]
  [[ "$(<"$TOGGLES_STATE_DIR/flips.log")" == *$'\talpha\toff\ton\tok\t0\tboard' ]]
  run "$SCRIPT" __flip alpha
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$TOGGLES_STATE_DIR/flips.log")" -eq 2 ]
}

@test "board exports its actor to fzf" {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat >"$BATS_TEST_TMPDIR/bin/fzf" <<'STUB'
#!/usr/bin/env bash
cat >/dev/null
"$SCRIPT_FOR_FZF" __flip alpha
STUB
  chmod +x "$BATS_TEST_TMPDIR/bin/fzf"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH" SCRIPT_FOR_FZF="$SCRIPT" TOGGLES_ACTOR=other
  run "$SCRIPT"
  [ "$status" -eq 0 ]
  [[ "$(<"$TOGGLES_STATE_DIR/flips.log")" == *$'\tboard' ]]
}

@test "invalid runs refuse before writing state" {
  run "$SCRIPT" __run absent on
  [ "$status" -eq 1 ]
  [[ "$output" == *'unknown toggle'* ]]
  run "$SCRIPT" __run alpha sideways
  [ "$status" -eq 2 ]
  [[ "$output" == *'invalid target'* ]]
  [ ! -e "$TOGGLES_STATE_DIR" ]
  [ ! -e "$FLAGS/alpha" ]
}

@test "actor fallback order uses explicit actor, Codex, Claude, then shell" {
  unset TOGGLES_ACTOR CLAUDECODE CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID
  run "$SCRIPT" __run alpha on
  [ "$status" -eq 0 ]
  grep -Fx 'by: shell' "$TOGGLES_STATE_DIR/alpha.last"
  export CLAUDECODE=1 CLAUDE_CODE_SESSION_ID=abcdefgh1234
  run "$SCRIPT" __run alpha off
  [ "$status" -eq 0 ]
  grep -Fx 'by: claude abcdefgh' "$TOGGLES_STATE_DIR/alpha.last"
  export CODEX_THREAD_ID=12345678abcd
  run "$SCRIPT" __run alpha on
  [ "$status" -eq 0 ]
  grep -Fx 'by: codex 12345678' "$TOGGLES_STATE_DIR/alpha.last"
  export TOGGLES_ACTOR=chosen
  run "$SCRIPT" __run alpha off
  [ "$status" -eq 0 ]
  grep -Fx 'by: chosen' "$TOGGLES_STATE_DIR/alpha.last"
}

@test "explicit run reports failures and can act on unreadable state" {
  export TOGGLES_ACTOR=tester
  run bash -c '"$1" __run chain on 2>"$2"' _ "$SCRIPT" "$BATS_TEST_TMPDIR/stderr"
  [ "$status" -eq 7 ]
  [ -z "$output" ]
  [[ "$(<"$BATS_TEST_TMPDIR/stderr")" == *'step2 blew up'* ]]
  grep -F $'\tchain\toff\ton\tfailed\t7\ttester' "$TOGGLES_STATE_DIR/flips.log"
  run "$SCRIPT" __run broken on
  [ "$status" -eq 0 ]
  [ -f "$FLAGS/broken" ]
  grep -F $'\tbroken\t??\ton\tok\t0\ttester' "$TOGGLES_STATE_DIR/flips.log"
}

@test "preview detects drift only after an external change from a successful flip" {
  export TOGGLES_ACTOR=tester
  run "$SCRIPT" __run alpha on
  [ "$status" -eq 0 ]
  run "$SCRIPT" __preview alpha
  [[ "$output" != *'drift:'* ]]
  rm "$FLAGS/alpha"
  run "$SCRIPT" __preview alpha
  [ "$status" -eq 0 ]
  [[ "$output" == *$'state:  off\ndrift:  changed since the last recorded flip (on at '* ]]
  [[ "$output" == *' by tester)'* ]]
  run "$SCRIPT" __flip broken
  run "$SCRIPT" __preview broken
  [[ "$output" != *'drift:'* ]]
}

@test "preview detects drift from a legacy last result" {
  mkdir -p "$TOGGLES_STATE_DIR"
  cat >"$TOGGLES_STATE_DIR/alpha.last" <<'LAST'
2026-01-02 03:04:05  flip alpha: off -> on
action: alpha_on
outcome: ok (exit 0)
output:
  (none)
LAST
  run "$SCRIPT" __preview alpha
  [ "$status" -eq 0 ]
  [[ "$output" == *'drift:  changed since the last recorded flip (on at 2026-01-02 03:04:05 by -)'* ]]
}

@test "preview history keeps the last five flips in chronological order" {
  export TOGGLES_ACTOR=tester
  for target in on off on off on off; do "$SCRIPT" __run alpha "$target"; done
  "$SCRIPT" __run beta on
  run "$SCRIPT" __preview alpha
  [ "$status" -eq 0 ]
  history="${output#*$'history:\n'}"
  [ "$(printf '%s\n' "$history" | wc -l)" -eq 5 ]
  [[ "$history" == *$'on -> off  ok  by tester\n'* ]]
  [[ "${history##*$'\n'}" == *'on -> off  ok  by tester' ]]
}

@test "json reports each state and reason without creating state files" {
  run "$SCRIPT" __json
  [ "$status" -eq 0 ]
  [ ! -e "$TOGGLES_STATE_DIR" ]
  [ "$(printf '%s\n' "$output" | wc -l)" -eq 4 ]
  printf '%s\n' "$output" | jq -e -s '
    map(.name) == ["alpha", "beta", "broken", "chain"] and
    all(.[]; (.status_rc | type) == "number" and (.status_ms | type) == "number" and .drift == false and .last == null) and
    (.[0].state == "off" and .[0].label == "off") and
    (.[2].state == "unknown" and .[2].label == "??" and .[2].status_rc == 2 and .[2].reason == "sensor offline")' >/dev/null
}

@test "json reports the last flip and drift" {
  export TOGGLES_ACTOR=tester
  "$SCRIPT" __run alpha on
  rm "$FLAGS/alpha"
  run "$SCRIPT" __json
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | jq -e -s '.[0] | .state == "off" and .drift == true and .last.from == "off" and .last.to == "on" and .last.outcome == "ok" and .last.by == "tester"' >/dev/null
}

@test "history filters by name and reports an empty log" {
  run "$SCRIPT" __history alpha
  [ "$output" = '(no flips logged)' ]
  export TOGGLES_ACTOR=tester
  "$SCRIPT" __run alpha on
  "$SCRIPT" __run beta on
  "$SCRIPT" __run alpha off
  run "$SCRIPT" __history alpha
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | wc -l)" -eq 2 ]
  [[ "$output" == *'  alpha  off -> on  ok  by tester'* ]]
  [[ "$output" == *'  alpha  on -> off  ok  by tester'* ]]
  [[ "$output" != *beta* ]]
  run "$SCRIPT" __history missing
  [ "$output" = '(no flips logged)' ]
}

@test "successful action output goes to stdout and labels appear in records" {
  cat >>"$TOGGLES_CONF" <<'CONF'
labeled_status() { return 1; }
labeled_on() { echo completed; }
toggle_register "labeled" "labeled_status" "labeled_on" "true" "" "ready" "idle"
CONF
  export TOGGLES_ACTOR=tester
  run bash -c '"$1" __run labeled on 2>"$2"' _ "$SCRIPT" "$BATS_TEST_TMPDIR/stderr"
  [ "$status" -eq 0 ]
  [ "$output" = completed ]
  [ ! -s "$BATS_TEST_TMPDIR/stderr" ]
  grep -F $'\tlabeled\tidle\tready\tok\t0\ttester' "$TOGGLES_STATE_DIR/flips.log"
}

@test "json reports a missing jq and leaves the state directory absent" {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  ln -s "$(command -v readlink)" "$BATS_TEST_TMPDIR/bin/readlink"
  ln -s "$(command -v dirname)" "$BATS_TEST_TMPDIR/bin/dirname"
  run env PATH="$BATS_TEST_TMPDIR/bin" /bin/bash "$SCRIPT" __json
  [ "$status" -eq 2 ]
  [[ "$output" == *'jq is required'* ]]
  [ ! -e "$TOGGLES_STATE_DIR" ]
}

@test "history limits results to the last twenty" {
  export TOGGLES_ACTOR=tester
  for ((i=0; i<22; i++)); do "$SCRIPT" __run alpha on; done
  run "$SCRIPT" __history
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | wc -l)" -eq 20 ]
}
