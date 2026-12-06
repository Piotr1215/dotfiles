#!/usr/bin/env bash
# Credential theft pilot, Piotr 6 Dec: live alerts from day one, alert only.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/home/.aws" "$tmp/home/.ssh" "$tmp/home/.config/solana" "$tmp/home/.electrum/wallets" "$tmp/out"
paths=(.aws/credentials.old .ssh/id_rsa_old .config/solana/id.json .electrum/wallets/default_wallet)
for path in "${paths[@]}"; do touch "$tmp/home/$path"; done
touch "$tmp/home/.aws/keep"
rsync -avn --out-format='%n' --filter="merge $root/.backup_patterns" "$tmp/home/" "$tmp/out/" >"$tmp/list"
for path in "${paths[@]}"; do
    if rg -F -x "$path" "$tmp/list"; then echo "backup included $path" >&2; exit 1; fi
    rg -F -x '${BACKUP_SOURCE_HOME}/'"$path" "$root/.backup_restic_excludes" >/dev/null
done
rg -F -x '.aws/keep' "$tmp/list" >/dev/null
shellcheck "$root/tests/test_tetragon_backup.sh"
echo 'ok rsync dry run, restic excludes and shellcheck'
