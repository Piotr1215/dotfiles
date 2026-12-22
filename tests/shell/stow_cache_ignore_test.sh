#!/usr/bin/env bash
set -eo pipefail

repo=$(cd "$(dirname "$0")/../.." && pwd)
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
mkdir -p "$fixture/packages/dotfiles/.pytest_cache/v/cache" "$fixture/home/.pytest_cache/v/cache"
cp "$repo/.stow-local-ignore" "$fixture/packages/dotfiles/.stow-local-ignore"
printf 'package cache\n' >"$fixture/packages/dotfiles/.pytest_cache/v/cache/nodeids"
printf 'home cache\n' >"$fixture/home/.pytest_cache/v/cache/nodeids"
printf 'config\n' >"$fixture/packages/dotfiles/.sample-config"
printf 'repo rules\n' >"$fixture/packages/dotfiles/AGENTS.md"
printf '@AGENTS.md\n' >"$fixture/packages/dotfiles/CLAUDE.md"

output=$(stow -n -v -d "$fixture/packages" -t "$fixture/home" -R dotfiles 2>&1)
[[ "$output" == *'LINK: .sample-config'* ]]
[[ "$output" != *'existing target is'* ]]
[[ $(<"$fixture/home/.pytest_cache/v/cache/nodeids") == 'home cache' ]]
# In the home folder these would load for every project under it.
[[ "$output" != *'LINK: AGENTS.md'* && "$output" != *'LINK: CLAUDE.md'* ]]
printf 'ok: pytest cache and repo agent files are ignored, real dotfiles remain eligible\n'
