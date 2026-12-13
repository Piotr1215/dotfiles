#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
extension_dir="$repo_root/.local/share/gnome-shell/extensions/side-b@dotfiles"
temp_dir="$(mktemp -d)"
trap 'python3 -c "import shutil,sys; shutil.rmtree(sys.argv[1])" "$temp_dir"' EXIT

node --check "$extension_dir/extension.js"
gnome-extensions pack "$extension_dir" --out-dir "$temp_dir" --force
test -s "$temp_dir/side-b@dotfiles.shell-extension.zip"
python3 - "$extension_dir/metadata.json" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as metadata_file:
    metadata = json.load(metadata_file)

assert metadata["uuid"] == "side-b@dotfiles"
assert "46" in metadata["shell-version"]
PY
