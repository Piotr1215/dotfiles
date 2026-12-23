#!/usr/bin/env bats
# Alt+l opens lazygit in a popup that closes when lazygit exits, so a lazygit
# that rejects its config looks like a dead key. tmux starts from the desktop
# session, whose PATH has no ~/go/bin: test with that PATH, not a shell's.

setup() {
    REPO="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
    WORK="$(mktemp -d)"
    git -C "$WORK" init -q
}

teardown() { cd /; rm -rf "$WORK"; }

@test "the alt-l popup command starts with the repo's lazygit config" {
    [ -x "$HOME/go/bin/lazygit" ] || skip "lazygit is not installed"
    cmd=$(sed -nE 's/^bind -n M-l popup .* "([^"]+)"$/\1/p' "$REPO/.tmux.conf")
    [ -n "$cmd" ]

    # timeout's 124 means lazygit was still up; a rejected config exits 1.
    cd "$WORK"
    run env PATH="$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin" \
        XDG_STATE_HOME="$WORK/state" \
        LG_CONFIG_FILE="$REPO/.config/lazygit/config.yml" \
        script -qec "stty rows 40 cols 120; timeout 3 env $cmd" /dev/null
    [ "$status" -eq 124 ]
}
