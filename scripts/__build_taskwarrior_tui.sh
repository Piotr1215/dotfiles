#!/usr/bin/env bash
set -euo pipefail

dotfiles="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
installer="$dotfiles/scripts/__taskwarrior_tui_install.py"
export PATH="${CARGO_HOME:-$HOME/.cargo}/bin:$PATH"

if [[ "${1:-}" == --setup && $# == 1 ]]; then
  mkdir -p -- "$HOME/.local/bin"
  staged="$(mktemp "$HOME/.local/bin/.taskwarrior-tui-install.XXXXXX")"
  trap 'rm -f -- "$staged"' EXIT
  install -m755 -- "$installer" "$staged"
  mv -T -- "$staged" "$HOME/.local/bin/taskwarrior-tui-install"
  units="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
  for kind in service timer; do
    unit="taskwarrior-tui-update.$kind"
    source_unit="$dotfiles/install/systemd/$unit"
    if ! [[ "$source_unit" -ef "$units/$unit" ]]; then
      install -Dm644 -- "$source_unit" "$units/$unit"
    fi
  done
  systemctl --user daemon-reload
  systemctl --user enable --now taskwarrior-tui-update.timer
else
  exec python3 "$installer" --dotfiles "$dotfiles" "$@"
fi
