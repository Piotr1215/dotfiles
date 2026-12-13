#!/usr/bin/env bash
set -eo pipefail

script=${BASH_SOURCE[0]}
if [[ -L "$script" ]]; then script=$(readlink -f -- "$script"); fi
script_dir=${script%/*}
if [[ "$script" == "$script_dir" ]]; then script_dir=.; fi

case "${1:-}" in
__select) exec python3 "$script_dir/__side_b_playback.py" "${2:-}" ;;
__conceal) exec python3 "$script_dir/__side_b_playback.py" --conceal ;;
*) exec python3 "$script_dir/__side_b.py" "$@" ;;
esac
