#!/usr/bin/env bash
set -eo pipefail

script_dir=$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")
if [[ ${1:-} == __select ]]; then
	exec python3 "$script_dir/__side_b_playback.py" "${2:-}"
fi
exec python3 "$script_dir/__side_b.py" "$@"
