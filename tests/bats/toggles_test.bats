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
    toggle_units() {
      [ -n "${seen[$1]:-}" ] || { echo "unknown toggle: $1"; exit 1; }
      case "$2" in follows|needs|always) ;; *) echo "invalid mode: $2"; exit 1 ;; esac
      [ "$#" -ge 3 ] || exit 1
    }
    toggle_health_action() { [ -n "${seen[$1]:-}" ] && [ -n "$2" ]; }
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

@test "classif auto-unload frees the model a minute after a call and hot pins it" {
  export HOME="${BATS_TEST_TMPDIR}/keep-home"
  unset XDG_CONFIG_HOME
  mkdir -p "$HOME/.local/bin" "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\nexit 0\n' >"$HOME/.local/bin/classif"
  printf '#!/bin/sh\nexit 22\n' >"$BATS_TEST_TMPDIR/bin/curl"
  chmod +x "$HOME/.local/bin/classif" "$BATS_TEST_TMPDIR/bin/curl"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  export TOGGLES_CONF="${BATS_TEST_DIRNAME}/../../scripts/__toggles.conf"
  keep="$HOME/.config/classif/keep_alive"

  run "$SCRIPT" __preview classif-autounload
  [[ "$output" == *"state:  unknown"* ]]
  [[ "$output" == *"30 minutes"* ]]

  run "$SCRIPT" __run classif-autounload on
  [ "$status" -eq 0 ]
  [ "$(cat "$keep")" = 60s ]
  [ ! -L "$keep" ]
  run "$SCRIPT" __preview classif-autounload
  [[ "$output" == *"state:  auto-unload"* ]]

  run "$SCRIPT" __run classif-autounload off
  [ "$status" -eq 0 ]
  [ "$(cat "$keep")" = -1 ]
  run "$SCRIPT" __preview classif-autounload
  [[ "$output" == *"state:  hot"* ]]

  printf '30m\n' >"$keep"
  run "$SCRIPT" __preview classif-autounload
  [[ "$output" == *"state:  unknown"* ]]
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

# Register one fake flag toggle and a systemctl that reads fixture blocks.
setup_health() {
  export TOGGLES_SYSTEMCTL="$BATS_TEST_TMPDIR/systemctl"
  export UNIT_FIXTURES="$BATS_TEST_TMPDIR/units"
  mkdir -p "$UNIT_FIXTURES"
  cat >"$TOGGLES_SYSTEMCTL" <<'STUB'
#!/usr/bin/env bash
for arg in "$@"; do
  case "$arg" in
    *.service|*.timer) cat "$UNIT_FIXTURES/$arg"; printf '\n' ;;
  esac
done
STUB
  chmod +x "$TOGGLES_SYSTEMCTL"
  cat >"$TOGGLES_CONF" <<CONF
health_status() { [ -f "$FLAGS/health" ]; }
toggle_register "health" "health_status" "true" "true" "" "running" "paused"
CONF
}

# Write one systemctl show block in the order systemctl may emit properties.
health_unit() {
  local active="$1" result="${2:-success}" type="${3:-simple}" restarts="${4:-0}" load="${5:-loaded}"
  cat >"$UNIT_FIXTURES/example.service" <<UNIT
Type=$type
RemainAfterExit=no
Result=$result
NRestarts=$restarts
Id=example.service
LoadState=$load
ActiveState=$active
SubState=dead
ActiveEnterTimestamp=Sun 2026-12-06 09:00:00 UTC
UNIT
}

@test "follows reports a dead unit on, an active unit off, and expected down" {
  setup_health
  echo 'toggle_units "health" follows example.service' >>"$TOGGLES_CONF"
  health_unit inactive
  touch "$FLAGS/health"
  run "$SCRIPT" __json
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.health == "degraded" and .problems == ["example.service inactive while health is running"] and .units[0].expect == "active" and .units[0].since == "Sun 2026-12-06 09:00:00 UTC"' >/dev/null
  rm "$FLAGS/health"
  run "$SCRIPT" __health
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  run "$SCRIPT" __expected-down
  [ "$output" = example.service ]
  health_unit active
  run "$SCRIPT" __health
  [ "$status" -eq 1 ]
  [ "$output" = $'health\tdegraded\texample.service active while health is paused' ]
}

@test "needs off allows inactive while always off expects active" {
  setup_health
  health_unit inactive
  echo 'toggle_units "health" needs example.service' >>"$TOGGLES_CONF"
  run "$SCRIPT" __health
  [ "$status" -eq 0 ]
  sed -i 's/needs example/always example/' "$TOGGLES_CONF"
  run "$SCRIPT" __health
  [ "$status" -eq 1 ]
  [[ "$output" == *'example.service inactive while health is paused'* ]]
}

@test "a work unit that rests in ufp home is not a fault" {
  setup_health
  health_unit inactive
  echo 'toggle_units "health" always example.service' >>"$TOGGLES_CONF"
  export XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/config"
  mkdir -p "$XDG_CONFIG_HOME/systemd/user/ufp-work.target.wants"
  touch "$XDG_CONFIG_HOME/systemd/user/ufp-work.target.wants/example.service"
  sed -i '1a [[ "$*" == *is-active* ]] \&\& exit "${WORK_TARGET:-3}"' "$TOGGLES_SYSTEMCTL"
  run "$SCRIPT" __health
  [ "$status" -eq 0 ]
  WORK_TARGET=0 run "$SCRIPT" __health
  [ "$status" -eq 1 ]
}

@test "a start skipped by its condition is not a failure" {
  # 19 Dec 2026: ufp home skips the work timers, and the board called one failed.
  setup_health
  echo 'toggle_units "health" follows example.service' >>"$TOGGLES_CONF"
  touch "$FLAGS/health"
  health_unit inactive exec-condition oneshot
  run "$SCRIPT" __health
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  health_unit failed exec-condition oneshot
  run "$SCRIPT" __health
  [ "$status" -eq 1 ]
  health_unit inactive exec-condition
  run "$SCRIPT" __health
  [ "$status" -eq 1 ]
  [ "$output" = $'health\tdegraded\texample.service inactive while health is running' ]
  rm "$FLAGS/health"
  run "$SCRIPT" __expected-down
  [ "$output" = example.service ]
}

@test "oneshot failures are degraded but inactive successful oneshots are fine" {
  setup_health
  echo 'toggle_units "health" follows example.service' >>"$TOGGLES_CONF"
  touch "$FLAGS/health"
  health_unit inactive exit-code oneshot
  run "$SCRIPT" __health
  [ "$status" -eq 1 ]
  [[ "$output" == *'example.service failed (exit-code)'* ]]
  health_unit inactive success oneshot
  run "$SCRIPT" __json
  echo "$output" | jq -e '.health == "ok" and .units[0].expect == "none"' >/dev/null
}

@test "missing units and repeated restarts are problems" {
  setup_health
  echo 'toggle_units "health" follows example.service' >>"$TOGGLES_CONF"
  health_unit inactive success simple 0 not-found
  run "$SCRIPT" __health
  [ "$status" -eq 1 ]
  [[ "$output" == *'example.service not installed'* ]]
  health_unit inactive success simple 3
  run "$SCRIPT" __health
  [ "$status" -eq 1 ]
  [[ "$output" == *'example.service restarted 3 times since it started'* ]]
}

@test "unknown toggle state has no active expectation" {
  setup_health
  echo 'toggle_units "health" follows example.service' >>"$TOGGLES_CONF"
  echo 'health_status() { return 2; }' >>"$TOGGLES_CONF"
  health_unit inactive
  run "$SCRIPT" __json
  echo "$output" | jq -e '.health == "unknown" and .problems == [] and .units[0].expect == "none"' >/dev/null
  run "$SCRIPT" __health
  [ "$status" -eq 3 ]
  [ "$output" = $'health\tunknown\t' ]
}

@test "a crash never counts as expected down" {
  # The monitor skips expected-down units. When a status reads the unit itself,
  # a crash reads as off, so only a clean stop the board recorded may be listed.
  setup_health
  echo 'toggle_units "health" follows example.service' >>"$TOGGLES_CONF"
  health_unit failed exit-code
  run "$SCRIPT" __expected-down
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  health_unit inactive
  mkdir -p "$TOGGLES_STATE_DIR"
  printf '2026-12-06 09:00:00\thealth\tpaused\trunning\tok\t0\tshell\n' >"$TOGGLES_STATE_DIR/flips.log"
  run "$SCRIPT" __expected-down
  [ -z "$output" ]
  printf '2026-12-06 09:05:00\thealth\trunning\tpaused\tok\t0\tboard\n' >>"$TOGGLES_STATE_DIR/flips.log"
  run "$SCRIPT" __expected-down
  [ "$output" = example.service ]
}

@test "an unreadable state only matters where the expectation depends on it" {
  setup_health
  cat >>"$TOGGLES_CONF" <<'CONF'
bare_status() { return 2; }
toggle_register "bare" "bare_status" "true" "true"
CONF
  run "$SCRIPT" __health
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  echo 'toggle_units "health" always example.service' >>"$TOGGLES_CONF"
  echo 'health_status() { return 2; }' >>"$TOGGLES_CONF"
  health_unit inactive
  run "$SCRIPT" __health
  [ "$status" -eq 1 ]
  [[ "$output" == *'example.service inactive while health is'* ]]
}

@test "health actions report degraded and unknown, and never run when off" {
  setup_health
  cat >>"$TOGGLES_CONF" <<'CONF'
probe() { echo "probe reason"; return "$(cat "$PROBE_RC")"; }
toggle_health_action "health" probe
CONF
  export PROBE_RC="$BATS_TEST_TMPDIR/probe-rc"
  echo 1 >"$PROBE_RC"
  run "$SCRIPT" __health
  [ "$status" -eq 0 ]
  touch "$FLAGS/health"
  run "$SCRIPT" __health
  [ "$status" -eq 1 ]
  [ "$output" = $'health\tdegraded\tprobe reason' ]
  echo 2 >"$PROBE_RC"
  run "$SCRIPT" __json
  echo "$output" | jq -e '.health == "unknown" and .health_reason == "probe reason" and .problems == []' >/dev/null
  run "$SCRIPT" __health
  [ "$status" -eq 3 ]
  echo 0 >"$PROBE_RC"
  run "$SCRIPT" __health
  [ "$status" -eq 0 ]
}

@test "preview shows units and read-only views never create the state directory" {
  setup_health
  echo 'toggle_units "health" follows example.service' >>"$TOGGLES_CONF"
  health_unit inactive
  touch "$FLAGS/health"
  run "$SCRIPT" __preview health
  [ "$status" -eq 0 ]
  [[ "$output" == *$'units:\n  example.service  inactive/dead  result=success  restarts=0  expect=active\nproblem: example.service inactive while health is running'* ]]
  run "$SCRIPT" __json
  run "$SCRIPT" __health
  run "$SCRIPT" __expected-down
  [ ! -e "$TOGGLES_STATE_DIR" ]
}

@test "health prefers degraded when another toggle is unknown" {
  setup_health
  cat >>"$TOGGLES_CONF" <<'CONF'
toggle_register "unknown" "exit 2" "true" "true"
toggle_units "unknown" needs example.service
toggle_units "health" follows example.service
CONF
  health_unit inactive
  touch "$FLAGS/health"
  run "$SCRIPT" __health
  [ "$status" -eq 1 ]
  [[ "$output" == *$'unknown\tunknown\t'* ]]
}

# Run the real CronJob probe with read-only kubectl fixtures.
run_cronjob_health() {
  bash -c '
    toggle_register() { :; }
    toggle_edit_action() { :; }
    toggle_info_action() { :; }
    toggle_units() { :; }
    toggle_health_action() { :; }
    source "$1"
    homelab_kubectl() {
      case "$2" in
        cronjob) cat "$cronjob_FIXTURE" ;;
        jobs) cat "$JOBS_FIXTURE" ;;
      esac
    }
    cronjob_health demo
  ' _ "${BATS_TEST_DIRNAME}/../../scripts/__toggles.conf"
}

@test "cronjob health uses its schedule and newest owned job" {
  export cronjob_FIXTURE="$BATS_TEST_TMPDIR/cron.json" JOBS_FIXTURE="$BATS_TEST_TMPDIR/jobs.json"
  cat >"$cronjob_FIXTURE" <<'JSON'
{"metadata":{"uid":"our-cron","creationTimestamp":"2026-12-01T00:00:00Z"},"spec":{"schedule":"0 * * * *"},"status":{"lastScheduleTime":"2026-12-06T12:00:00Z","lastSuccessfulTime":"2026-12-06T11:01:00Z"}}
JSON
  cat >"$JOBS_FIXTURE" <<'JSON'
{"items":[{"metadata":{"name":"older","creationTimestamp":"2026-12-06T10:00:00Z","ownerReferences":[{"kind":"CronJob","uid":"our-cron"}]},"status":{"failed":1}},{"metadata":{"name":"newest","creationTimestamp":"2026-12-06T12:00:00Z","ownerReferences":[{"kind":"CronJob","uid":"our-cron"}]},"status":{"succeeded":1}},{"metadata":{"name":"other","creationTimestamp":"2026-12-06T12:01:00Z","ownerReferences":[{"kind":"CronJob","uid":"other-cron"}]},"status":{"failed":1}}]}
JSON
  run run_cronjob_health
  [ "$status" -eq 0 ]
  sed -i 's/11:01:00Z/10:59:00Z/' "$cronjob_FIXTURE"
  run run_cronjob_health
  [ "$status" -eq 1 ]
  [[ "$output" == *'last success is more than one schedule behind'* ]]
  sed -i 's/"succeeded":1/"failed":1/' "$JOBS_FIXTURE"
  run run_cronjob_health
  [ "$status" -eq 1 ]
  [[ "$output" == *'newest job newest failed'* ]]
  rm "$JOBS_FIXTURE"
  run run_cronjob_health
  [ "$status" -eq 2 ]
}

@test "multiple unit blocks use one systemctl call and preserve distinct properties" {
  setup_health
  health_unit active
  cp "$UNIT_FIXTURES/example.service" "$UNIT_FIXTURES/other.service"
  sed -i 's/example.service/other.service/; s/ActiveState=active/ActiveState=inactive/; s/Type=simple/Type=oneshot/; s/RemainAfterExit=no/RemainAfterExit=yes/' "$UNIT_FIXTURES/other.service"
  echo 'toggle_units "health" follows example.service other.service' >>"$TOGGLES_CONF"
  touch "$FLAGS/health"
  mv "$TOGGLES_SYSTEMCTL" "$TOGGLES_SYSTEMCTL.inner"
  cat >"$TOGGLES_SYSTEMCTL" <<'STUB'
#!/usr/bin/env bash
printf 'call\n' >>"$UNIT_FIXTURES/calls"
exec "$0.inner" "$@"
STUB
  chmod +x "$TOGGLES_SYSTEMCTL"
  run "$SCRIPT" __json
  [ "$status" -eq 0 ]
  echo "$output" | jq -e '.units | length == 2 and .[0].active == "active" and .[1].active == "inactive" and .[1].expect == "active"' >/dev/null
  [ "$(wc -l <"$UNIT_FIXTURES/calls")" -eq 1 ]
}

@test "homelab toggles unreadable off the home LAN are no fault, at home they are" {
  setup_health
  cat >>"$TOGGLES_CONF" <<'CONF'
health_status() { echo "homelab API 192.0.2.1:6443 unreachable (off the LAN?)" >&2; return 2; }
toggle_health_action "health" true
CONF
  printf '#!/bin/sh\nexit "$(cat "%s/away")"\n' "$BATS_TEST_TMPDIR" >"$BATS_TEST_TMPDIR/net-place"
  chmod +x "$BATS_TEST_TMPDIR/net-place"
  export TOGGLES_NET_PLACE="$BATS_TEST_TMPDIR/net-place"
  echo 1 >"$BATS_TEST_TMPDIR/away"
  run "$SCRIPT" __health
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  echo 0 >"$BATS_TEST_TMPDIR/away"
  run "$SCRIPT" __health
  [ "$status" -eq 3 ]
  [[ "$output" == *$'health\tunknown'* ]]
}
