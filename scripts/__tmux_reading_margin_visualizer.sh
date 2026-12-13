#!/usr/bin/env bash
# Keep the home margin's spectrum quiet unless Side B is actively playing.

set -eo pipefail

margin_pane="${1:-}"
if [[ -z "$margin_pane" ]]; then
  printf 'usage: %s margin-pane-id\n' "${0##*/}" >&2
  exit 1
fi

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec python3 "$script_dir/__side_b_spectrum.py" "$margin_pane"
