#!/usr/bin/env bats
#
# BROWSER must name the mode-aware launcher, not a fixed browser. On 8 Nov an
# `aws sso login` opened LibreWolf in work mode: .zprofile had baked
# BROWSER=librewolf into every shell at login, and `ufp work` only fixed the
# one shell it ran in. Chrome was never consulted. google-chrome and flatpak are
# stubs, and the mode flag is a temp file, so no test opens a real browser.

setup() {
  bats_require_minimum_version 1.5.0
  root="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
  launcher="$root/scripts/__open_browser.sh"
  export TIMEOFF_MODE_FILE="$BATS_TEST_TMPDIR/timeoff_mode" LOG="$BATS_TEST_TMPDIR/log"
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  for exe in google-chrome flatpak; do
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" %s "$@" >> "$LOG"\n' "$exe" > "$BATS_TEST_TMPDIR/bin/$exe"
    chmod +x "$BATS_TEST_TMPDIR/bin/$exe"
  done
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}

stub_chrome_zygote() {
  cat >> "$BATS_TEST_TMPDIR/bin/google-chrome" <<'EOF'
printf '%s\n' \
  '[100:100:0100/000000.502299:ERROR:content/zygote/zygote_linux.cc:662] write: Broken pipe (32)' \
  '[1:1:0100/000000.503283:ERROR:content/zygote/zygote_main_linux.cc:197] Failed sending zygote boot message: Broken pipe (32)' \
  'Another Chrome diagnostic' >&2
if [[ "${CHROME_HANDOFF:-}" == yes ]]; then
  printf '%s\n' 'Opening in existing browser session.'
fi
exit "${CHROME_STATUS:-0}"
EOF
}

@test ".zprofile points BROWSER at the launcher in work and home mode" {
  for mode in work home; do
    [ "$mode" = home ] && touch "$TIMEOFF_MODE_FILE"
    run env -i HOME="$BATS_TEST_TMPDIR" TIMEOFF_MODE_FILE="$TIMEOFF_MODE_FILE" \
      zsh -fc "source '$root/.zprofile'; print -r -- \$BROWSER"
    [ "$status" -eq 0 ]
    [ "$output" = "$BATS_TEST_TMPDIR/dev/dotfiles/scripts/__open_browser.sh" ]
  done
}

@test "ufp work and ufp home both leave BROWSER on the launcher and flip the mode flag" {
  for exe in xdg-settings tmux __tmux_active_task.sh; do
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" %s "$@" >> "$LOG"\n' "$exe" > "$BATS_TEST_TMPDIR/bin/$exe"
    chmod +x "$BATS_TEST_TMPDIR/bin/$exe"
  done
  awk '/^function ufp\(\) \{/,/^}/' "$root/.zsh_functions" > "$BATS_TEST_TMPDIR/ufp.zsh"
  run env HOME="$BATS_TEST_TMPDIR" zsh -fc "source '$BATS_TEST_TMPDIR/ufp.zsh'
    ufp home >/dev/null; print -r -- \"home \$BROWSER \$([[ -f \$TIMEOFF_MODE_FILE ]] && echo flag)\"
    ufp work >/dev/null; print -r -- \"work \$BROWSER \$([[ -f \$TIMEOFF_MODE_FILE ]] && echo flag)\""
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "home $BATS_TEST_TMPDIR/dev/dotfiles/scripts/__open_browser.sh flag" ]
  [ "${lines[1]}" = "work $BATS_TEST_TMPDIR/dev/dotfiles/scripts/__open_browser.sh " ]
}

@test "work mode opens the URL in Chrome's loft.sh profile" {
  run "$launcher" https://example.com/login
  [ "$status" -eq 0 ]
  mapfile -t args < "$LOG"
  [ "${args[*]}" = "google-chrome --profile-directory=Profile 1 https://example.com/login" ]
}

@test "a successful Chrome handoff hides the two startup pipe messages" {
  stub_chrome_zygote
  run --separate-stderr env CHROME_HANDOFF=yes "$launcher" https://example.com/login
  [ "$status" -eq 0 ]
  [ "$output" = 'Opening in existing browser session.' ]
  [ "$stderr" = 'Another Chrome diagnostic' ]
}

@test "Chrome startup and launch failures retain the pipe messages" {
  stub_chrome_zygote
  run --separate-stderr "$launcher" https://example.com/login
  [ "$status" -eq 0 ]
  [[ "$stderr" == *'write: Broken pipe (32)'*'Failed sending zygote boot message'* ]]

  run --separate-stderr env CHROME_HANDOFF=yes CHROME_STATUS=7 "$launcher" https://example.com/login
  [ "$status" -eq 7 ]
  [[ "$stderr" == *'write: Broken pipe (32)'*'Failed sending zygote boot message'* ]]
}

@test "home mode opens the URL in LibreWolf's Home profile" {
  touch "$TIMEOFF_MODE_FILE"
  run "$launcher" https://example.com/login
  [ "$status" -eq 0 ]
  mapfile -t args < "$LOG"
  [ "${args[*]}" = "flatpak run io.gitlab.librewolf-community -P Home https://example.com/login" ]
}

@test "a client that honours BROWSER, as the aws cli does, reaches the launcher" {
  run env BROWSER="$launcher" python3 -I -c 'import webbrowser; webbrowser.open("https://example.com/sso")'
  [ "$status" -eq 0 ]
  mapfile -t args < "$LOG"
  [ "${args[*]}" = "google-chrome --profile-directory=Profile 1 https://example.com/sso" ]
}
