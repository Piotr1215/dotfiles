#!/usr/bin/env bash
# Open agent://<name> links: switch tmux to that agent and raise its terminal.
# Gordon names agents by tmux session in Slack, and finding one by name in the
# roster was the slow part (Piotr, 11 Dec: "a custom target like agent://... that
# I would click and it would take me to the agent session"). The desktop entry
# agent-url-handler.desktop routes x-scheme-handler/agent here; __tmux_jump.sh
# does the resolving, switching and raising, as for the cockpit's jump hints.
#
# Usage: __agent_url.sh agent://<name>   open a link
#        __agent_url.sh --install        register the handler for this user
set -eo pipefail

script_dir=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")
desktop_name=agent-url-handler.desktop

# Show a desktop notice; the handler has no terminal to print to.
notice() {
  if command -v notify-send >/dev/null 2>&1; then notify-send "agent link" "$1" || true; fi
}

# Print the agent name in agent://NAME or agent:NAME, one trailing slash allowed.
# Fails for any other scheme, a path, a query, or a name tmux would not give.
agent_name() {
  local uri="$1" name
  case "${uri,,}" in
    agent://*) name="${uri:8}" ;;
    agent:*) name="${uri:6}" ;;
    *) return 1 ;;
  esac
  name="${name%/}"
  [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]] || return 1
  printf '%s\n' "$name"
}

# Record each link that arrives, so a click that does nothing shows whether the
# handler ran at all. The log rolls to agent-url.log.1 past 64 KB.
log_click() {
  local dir="${XDG_STATE_HOME:-$HOME/.local/state}" log
  log="$dir/agent-url.log"
  mkdir -p "$dir" 2>/dev/null || return 0
  if [[ -f "$log" ]] && (( $(stat -c %s "$log" 2>/dev/null || echo 0) > 65536 )); then
    mv -f "$log" "$log.1" 2>/dev/null || true
  fi
  printf '%s %s %s\n' "$(date -Is)" "$1" "${2:0:200}" >> "$log" 2>/dev/null || true
}

# Link the desktop entry into the applications folder and make it the default
# handler for agent:// links. The link is relative, as stow makes it, so the
# dotfiles stow check owns it.
install_handler() {
  local apps="${XDG_DATA_HOME:-$HOME/.local/share}/applications"
  mkdir -p "$apps"
  ln -sfnr "$(dirname "$script_dir")/.local/share/applications/$desktop_name" "$apps/$desktop_name"
  xdg-mime default "$desktop_name" x-scheme-handler/agent
  update-desktop-database "$apps" >/dev/null 2>&1 || true
  printf 'agent:// opens with %s\n' "$(xdg-mime query default x-scheme-handler/agent)"
}

main() {
  local uri="${1:-}" name
  if [[ "$uri" == --install ]]; then install_handler; return; fi
  if ! name=$(agent_name "$uri"); then
    log_click rejected "$uri"
    notice "not an agent link: ${uri:0:80}"
    exit 1
  fi
  log_click open "$name"
  exec "${AGENT_URL_JUMP:-$script_dir/__tmux_jump.sh}" "$name"
}

main "$@"
