#!/usr/bin/env bash
# Build the vim-marks extension and register its native messaging host.
#
# LibreWolf runs the host outside its sandbox through xdg-desktop-portal, which
# reads the manifest from ~/.mozilla/native-messaging-hosts. The two prefs that
# needs are set by __firefox_tab_detach_install.sh.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EXT_DIR="${SCRIPT_DIR}/../.config/firefox-extensions/vim-marks"
HOSTS_DIR="${HOSTS_DIR:-$HOME/.mozilla/native-messaging-hosts}"
OUT_DIR="${OUT_DIR:-$HOME/.local/share/vim-marks}"

# Write the host manifest here rather than keep it in the repo: it needs the
# absolute path of this checkout.
write_host_manifest() {
	mkdir -p "$HOSTS_DIR"
	jq -n --arg path "${SCRIPT_DIR}/__vim_marks_host.py" '{
		name: "vim_marks",
		description: "Read the Vimium C marks of a browser profile",
		path: $path,
		type: "stdio",
		allowed_extensions: ["vim-marks@dotfiles"]
	}' >"${HOSTS_DIR}/vim_marks.json"
}

# Firefox reads the manifest at the root of the zip, so zip from inside.
build_xpi() {
	mkdir -p "$OUT_DIR"
	rm -f "${OUT_DIR}/vim-marks.xpi"
	(cd "$EXT_DIR" && zip -q -X "${OUT_DIR}/vim-marks.xpi" manifest.json background.js panel.js landing.js landing.css)
}

write_host_manifest
build_xpi
echo "${OUT_DIR}/vim-marks.xpi"
