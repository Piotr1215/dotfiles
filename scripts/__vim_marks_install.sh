#!/usr/bin/env bash
# Register the native messaging host of the vim-marks extension in LibreWolf and
# Chrome, and build the extension for LibreWolf. Chrome loads its folder as it is.
#
# LibreWolf runs the host outside its sandbox through xdg-desktop-portal, which
# reads the manifest from ~/.mozilla/native-messaging-hosts. The two prefs that
# needs are set by __firefox_tab_detach_install.sh.
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EXT_DIR="${SCRIPT_DIR}/../.config/vim-marks"
HOSTS_DIR="${HOSTS_DIR:-$HOME/.mozilla/native-messaging-hosts}"
CHROME_HOSTS_DIR="${CHROME_HOSTS_DIR:-$HOME/.config/google-chrome/NativeMessagingHosts}"
OUT_DIR="${OUT_DIR:-$HOME/.local/share/vim-marks}"

# Write a host manifest into the folder $1 rather than keep it in the repo: it
# needs the absolute path of this checkout. $2 is who may call the host, as json.
write_host_manifest() {
	mkdir -p "$1"
	jq -n --arg path "${SCRIPT_DIR}/__vim_marks_host.py" --argjson callers "$2" '{
		name: "vim_marks",
		description: "Read the Vimium C marks of a browser profile",
		path: $path,
		type: "stdio"
	} + $callers' >"$1/vim_marks.json"
}

# Chrome derives the id of an unpacked extension from the key in its manifest:
# the first half of its sha256, with the hex digits moved to a-p.
chrome_id() {
	jq -r .key "${EXT_DIR}/manifest.json" | base64 -d | sha256sum | cut -c1-32 | tr 0-9a-f a-p
}

# Firefox reads the manifest at the root of the zip, so zip from inside. It runs
# the background as scripts, a key that Chrome shows as an error.
build_xpi() {
	local build
	build="$(mktemp -d)"
	cp "$EXT_DIR"/{background,panel,landing}.js "$EXT_DIR/landing.css" "$build"
	jq '.background = {scripts: [.background.service_worker]}' "${EXT_DIR}/manifest.json" >"${build}/manifest.json"
	mkdir -p "$OUT_DIR"
	rm -f "${OUT_DIR}/vim-marks.xpi"
	(cd "$build" && zip -q -X "${OUT_DIR}/vim-marks.xpi" ./*)
	rm -rf "$build"
}

write_host_manifest "$HOSTS_DIR" '{"allowed_extensions": ["vim-marks@dotfiles"]}'
write_host_manifest "$CHROME_HOSTS_DIR" "{\"allowed_origins\": [\"chrome-extension://$(chrome_id)/\"]}"
build_xpi
echo "LibreWolf: ${OUT_DIR}/vim-marks.xpi"
echo "Chrome:    $(realpath "$EXT_DIR")"
