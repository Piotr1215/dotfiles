#!/usr/bin/env bash

set -eo pipefail

# Create a temporary directory for our fzf wrapper
WRAPPER_DIR=$(mktemp -d)

# Create an fzf wrapper that filters out links, lays the snippets out in
# columns and adds a tag browser keybinding.
#
# WHY THE AWK: pet's Format string ("[$description]: $command $tags") only
# concatenates. Column = 40 in pet's config does nothing on this path, so the
# lines arrive between 39 and 381 characters long and the command sits at a
# different offset on every row, usually off the right edge behind the prose.
# The awk pads the description to a fixed width and truncates both fields, so
# the command always starts in the same place.
#
# WHY THE TAB: pet maps the line it gets back to a snippet by exact string
# match (cmd/util.go filter()), so a reformatted line returns an empty command.
# The original line rides along after a tab, fzf shows and searches only field
# one (--with-nth=1), and cut hands the untouched original back to pet.
#
# WHY --exact: the default fuzzy match turned "fmt" into 58 of 117 rows by
# finding f, m and t scattered anywhere in the line. Exact substring matching
# returns the one row that actually runs fmt. A leading ' still forces fuzzy.
cat > "$WRAPPER_DIR/fzf" << 'EOF'
#!/usr/bin/env bash
cols=$( { tput cols; } 2>/dev/null < /dev/tty || echo 180 )
desc_w=46
cmd_w=$(( cols - desc_w - 8 ))
[ "$cmd_w" -lt 30 ] && cmd_w=30

# One line per pick, most recent last. The whole pet line is the key, so an
# edited description simply starts a fresh streak rather than crediting the
# wrong snippet.
state="${XDG_STATE_HOME:-$HOME/.local/state}/pet-recency"
mkdir -p "${state%/*}"
[ -f "$state" ] || : > "$state"

# Sort key first, stripped again before fzf sees the line: recently picked
# snippets ascend, everything else keeps file order behind them. fzf falls back
# to input order for equally good matches, so recency also breaks ties mid-query.
tmpd=$(mktemp -d)
trap 'rm -rf "$tmpd"' EXIT

# Cache each description's first appearance in snippet history. Current
# working-tree additions receive today's timestamp and lead until committed.
snippet_file="${PET_SNIPPET_FILE:-$HOME/dev/pet-snippets/pet-snippets.toml}"
snippet_repo=$(git -C "$(dirname "$snippet_file")" rev-parse --show-toplevel 2>/dev/null || true)
added="$tmpd/by-added-order"
if [[ -z "$snippet_repo" ]] || ! python3 - "$snippet_repo" "$(realpath --relative-to="$snippet_repo" "$snippet_file")" "$snippet_file" "$(git -C "$snippet_repo" rev-parse HEAD)" "${XDG_STATE_HOME:-$HOME/.local/state}/pet-added-order.json" "$added" <<'PY'
import json
import subprocess
import sys
import tempfile
import time
import tomllib
from pathlib import Path

repo, relative_path, current_path, head, cache_path, mapping_path = sys.argv[1:]
cache = Path(cache_path)
try:
    cached = json.loads(cache.read_text()) if cache.exists() else {}
except (OSError, ValueError):
    cached = {}
if (
    not isinstance(cached, dict)
    or cached.get("head") != head
    or not isinstance(cached.get("descriptions"), dict)
    or not isinstance(cached.get("commands"), dict)
):
    descriptions = {}
    commands = {}
    try:
        commits = subprocess.run(
            ["git", "-C", repo, "log", "--reverse", "--format=%H %ct", "--", relative_path],
            check=True, text=True, capture_output=True,
        ).stdout.splitlines()
    except (OSError, subprocess.CalledProcessError):
        commits = []
    for commit in commits:
        revision, timestamp = commit.split()
        result = subprocess.run(
            ["git", "-C", repo, "show", f"{revision}:{relative_path}"],
            capture_output=True,
        )
        if result.returncode:
            continue
        try:
            snippets = tomllib.loads(result.stdout.decode()).get("Snippets", [])
        except (UnicodeDecodeError, tomllib.TOMLDecodeError):
            continue
        for snippet in snippets:
            description = snippet.get("Description")
            command = snippet.get("command")
            added_at = descriptions.get(description) or commands.get(command) or int(timestamp)
            if description:
                descriptions.setdefault(description, added_at)
            if command:
                commands.setdefault(command, added_at)
    cached = {"head": head, "descriptions": descriptions, "commands": commands}
    cache.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile("w", dir=cache.parent, delete=False) as temporary:
        json.dump(cached, temporary)
    Path(temporary.name).replace(cache)

try:
    current = tomllib.loads(Path(current_path).read_text())
except (OSError, tomllib.TOMLDecodeError):
    sys.exit(1)
orders = dict(cached.get("descriptions", {}))
commands = dict(cached.get("commands", {}))
now = int(time.time())
for snippet in current.get("Snippets", []):
    description = snippet.get("Description")
    command = snippet.get("command")
    added_at = orders.get(description) or commands.get(command) or now
    if description:
        orders.setdefault(description, added_at)
    if command:
        commands.setdefault(command, added_at)
with open(mapping_path, "w") as mapping:
    for description, timestamp in orders.items():
        mapping.write(f"{timestamp}\t{description}\n")
PY
then
    added=""
fi

grep -v '^\[Link to' | awk -v D="$desc_w" -v C="$cmd_w" -v STATE="$state" '
BEGIN {
    n = 0
    while ((getline line < STATE) > 0) rank[line] = ++n
}
{
    orig = $0
    i = index($0, "]: ")
    if (substr($0, 1, 1) == "[" && i > 0) {
        desc = substr($0, 2, i - 2)
        rest = substr($0, i + 3)
    } else {
        desc = $0
        rest = ""
    }
    if (length(desc) > D) desc = substr(desc, 1, D - 1) "…"
    if (length(rest) > C) rest = substr(rest, 1, C - 1) "…"
    key = (orig in rank) ? (1000000 - rank[orig]) : (2000000 + NR)
    printf "%d\t%-*s  %-*s\t%s\n", key, D, desc, C, rest, orig
}' | sort -t$'\t' -k1,1n -s | cut -f2- > "$tmpd/by-use"

# The same rows in name order. Every description starts with its tool now, so
# sorting on the visible column groups all the git, kubectl and apt entries
# together, which beats the order they happened to be added in over the years.
sort -f -t$'\t' -k1,1 "$tmpd/by-use" > "$tmpd/by-name"

# Keep every row, ordering by the first commit that added its description.
# Entries absent from history remain at the bottom and never disappear.
if [[ -n "$added" && -f "$added" ]]; then
    awk -F '\t' -v ADDED="$added" '
    BEGIN {
        while ((getline line < ADDED) > 0) {
            split(line, field, "\t")
            added[field[2]] = field[1]
        }
    }
    {
        original = $2
        marker = index(original, "]: ")
        description = marker > 0 ? substr(original, 2, marker - 2) : original
        print (description in added ? added[description] : 0) "\t" description "\t" $0
    }' "$tmpd/by-use" | sort -t$'\t' -k1,1nr -k2,2f -s | cut -f3- > "$tmpd/by-added"
else
    cp "$tmpd/by-use" "$tmpd/by-added"
fi

# ctrl-o cycles through recent use, alphabetical and addition order.
selected=$("${PET_FZF_BIN:-/usr/local/bin/fzf}" \
    --exact \
    --delimiter=$'\t' \
    --with-nth=1 \
    --bind "ctrl-g:execute(~/dev/dotfiles/scripts/__snippet_tag_browser.sh)+abort" \
    --bind "ctrl-f:transform-query(printf %s {q} | sed -e \"s/^'//;t\" -e \"s/^/'/\")" \
    --bind "ctrl-o:transform:mode=\$(cat '$tmpd/mode' 2>/dev/null || echo 0); mode=\$(((mode + 1) % 3)); printf '%s' \"\$mode\" > '$tmpd/mode'; case \"\$mode\" in 0) echo 'reload(cat $tmpd/by-use)+change-header(ctrl-g: tag   |   ctrl-f: fuzzy   |   ctrl-o: recent / a-z / added)' ;; 1) echo 'reload(cat $tmpd/by-name)+change-header(ctrl-g: tag   |   ctrl-f: fuzzy   |   ctrl-o: a-z / added / recent)' ;; 2) echo 'reload(cat $tmpd/by-added)+change-header(ctrl-g: tag   |   ctrl-f: fuzzy   |   ctrl-o: added / recent / a-z)' ;; esac" \
    --header " ctrl-g: tag   |   ctrl-f: fuzzy   |   ctrl-o: recent / a-z / added" \
    "$@" < "$tmpd/by-use")

[ -n "$selected" ] || exit 0

original=$(printf '%s\n' "$selected" | cut -f2-)
printf '%s\n' "$original" >> "$state"
tail -n 500 "$state" > "$state.tmp" && mv "$state.tmp" "$state"

printf '%s\n' "$original"
EOF

chmod +x "$WRAPPER_DIR/fzf"

# Add our wrapper to PATH before the real fzf
export PATH="$WRAPPER_DIR:$PATH"

# Now pet will use our wrapped fzf!
RESULT=$(pet search)

# Clean up
rm -rf "$WRAPPER_DIR"

# Output the result for zsh to capture
if [ -n "$RESULT" ]; then
    echo "$RESULT"
fi
