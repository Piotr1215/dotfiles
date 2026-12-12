skip_global_compinit=1

# Editor lives here, not .zshrc: .zshrc is interactive-only, so anything spawned
# from a non-interactive zsh (scripts, detached tmux panes) inherited no $EDITOR
# and fell back to /usr/bin/vi -> vim.tiny. Claude Code's ctrl+g resolves
# $VISUAL -> $EDITOR -> first of code/vi/nano, and spawns the binary directly,
# so the `vim=nvim` alias never applies.
export EDITOR=nvim
export VISUAL=nvim

# Non-interactive shells need the same ripgrep defaults as interactive shells.
if [[ -f "$HOME/.ripgreprc" ]]; then
    export RIPGREP_CONFIG_PATH="$HOME/.ripgreprc"
fi

# Agents must be able to trust a search result. rg reads ~/.ripgreprc
# (--hidden, skip .git); fd has no config file, so plain fd missed every
# dot-path (.zshrc, .claude/) and agents concluded files did not exist. This
# lives here, not .zshrc, because Codex runs commands in a non-login,
# non-interactive zsh that reads only .zshenv (measured 6 Dec 2026).
# Piotr's own shells keep his fd alias. `fd --no-hidden` or `command fd` opts out.
if [[ -n $CLAUDECODE || -n $CODEX_MANAGED_BY_NPM ]]; then
    fd() { command fd --hidden --exclude .git "$@"; }
fi

# chelp lists Claude Code's commands and flags. A function here, not an alias in
# .zsh_aliases: Claude Code's ! prompt runs a shell that loads no aliases, so
# `! chelp flags` said "command not found" (Piotr, 13 Dec 2026).
chelp() { __claude_extended_help.sh "$@"; }

if [ -e /home/decoder/.nix-profile/etc/profile.d/nix.sh ]; then . /home/decoder/.nix-profile/etc/profile.d/nix.sh; fi # added by Nix installer
. "$HOME/.cargo/env"
