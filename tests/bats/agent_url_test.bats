#!/usr/bin/env bats

# agent://<name> links from Slack land in __agent_url.sh through the desktop entry
# agent-url-handler.desktop. These tests pin that a well-formed link hands exactly
# the agent name to the jump script, that anything else never reaches tmux, and
# that --install registers the entry as the scheme's default handler.

setup() {
  SCRIPT="${BATS_TEST_DIRNAME}/../../scripts/__agent_url.sh"
  DESKTOP="${BATS_TEST_DIRNAME}/../../.local/share/applications/agent-url-handler.desktop"
  export XDG_STATE_HOME="${BATS_TEST_TMPDIR}/state"
  export XDG_DATA_HOME="${BATS_TEST_TMPDIR}/data"
  JUMPED="${BATS_TEST_TMPDIR}/jumped"
  BIN="${BATS_TEST_TMPDIR}/bin"
  mkdir -p "$BIN"
  # The jump script is the seam: it records the name it was given.
  cat > "$BIN/jump" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$JUMPED"
EOS
  # notify-send and xdg-mime are stubbed so no popup or real registration happens.
  cat > "$BIN/notify-send" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "${BATS_TEST_TMPDIR}/notices"
EOS
  cat > "$BIN/xdg-mime" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "${BATS_TEST_TMPDIR}/xdg-mime"
[ "\$1" = query ] && echo agent-url-handler.desktop
exit 0
EOS
  chmod +x "$BIN"/*
  export PATH="$BIN:$PATH"
  export AGENT_URL_JUMP="$BIN/jump"
}

@test "agent://<session> jumps to that session name" {
  run "$SCRIPT" "agent://refresh-linear-token-customer-engineering-deploy"
  [ "$status" -eq 0 ]
  [ "$(cat "$JUMPED")" = "refresh-linear-token-customer-engineering-deploy" ]
}

@test "the short form, a trailing slash and an upper case scheme all jump" {
  "$SCRIPT" "agent:gordon"
  "$SCRIPT" "agent://vcluster-pro-pr2858-conflict/"
  "$SCRIPT" "AGENT://eng-infra-config-DEVOPS-1017"
  run cat "$JUMPED"
  [ "${lines[0]}" = gordon ]
  [ "${lines[1]}" = vcluster-pro-pr2858-conflict ]
  [ "${lines[2]}" = eng-infra-config-DEVOPS-1017 ]
}

@test "links that are not a plain agent name never reach the jump" {
  for uri in "" "https://example.com" "agent://" "agent:///x" "agent://a/b" \
             "agent://a?x=1" "agent://a#frag" "agent://a%3Bb" "agent://a;rm" \
             "agent://a b" "agent://-t" "agent://.." "agent://a:1"; do
    run "$SCRIPT" "$uri"
    [ "$status" -eq 1 ] || { echo "accepted: $uri"; return 1; }
  done
  [ ! -e "$JUMPED" ]
  grep -q "not an agent link" "${BATS_TEST_TMPDIR}/notices"
}

@test "every link is logged, rejected ones too" {
  "$SCRIPT" "agent://task"
  run "$SCRIPT" "mailto:x"
  run cat "$XDG_STATE_HOME/agent-url.log"
  [[ "${lines[0]}" == *" open task" ]]
  [[ "${lines[1]}" == *" rejected mailto:x" ]]
}

@test "the desktop entry passes the link to the script for the agent scheme" {
  grep -qx 'MimeType=x-scheme-handler/agent;' "$DESKTOP"
  grep -qx 'Exec=/home/decoder/dev/dotfiles/scripts/__agent_url.sh %u' "$DESKTOP"
  grep -qx 'NoDisplay=true' "$DESKTOP"
}

@test "--install links the entry and makes it the agent scheme default" {
  run "$SCRIPT" --install
  [ "$status" -eq 0 ]
  link="$XDG_DATA_HOME/applications/agent-url-handler.desktop"
  [ -L "$link" ]
  [ "$(readlink -f "$link")" = "$(readlink -f "$DESKTOP")" ]
  grep -qx 'default agent-url-handler.desktop x-scheme-handler/agent' "${BATS_TEST_TMPDIR}/xdg-mime"
  [[ "$output" == *"agent-url-handler.desktop"* ]]
}
