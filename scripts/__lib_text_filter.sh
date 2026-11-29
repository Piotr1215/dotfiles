#!/usr/bin/env bash
# PROJECT: text-rewrite
# What the AI filters in ~/.config/text-filters share. A filter gets the text on
# stdin and the box in $PROMPT, and prints the whole new text.
#
# $TEXT_KIND is html when the text is formatted; the result has to be HTML too.
#
# Functions:
#   filter_model     tell the box which model is at work
#   filter_events    log what the model does, and the reply from Claude's event stream
#   filter_message   the note, the label, the text and what was piped in, as the agent gets them
#   filter_reply     the new text without the tags, if they came back
#   filter_folder    the folder to work in: the session's, else the one given
#   filter_work      a private folder for this call
#   filter_clean_env run a command on the account ufp selects, without this session's agent variables

# The box puts a --- line between what the person writes and the label of the text.
# The request is in the text, so what they write is a note, and usually there is none.
FILTER_NOTE=$'\n'"${PROMPT:-}"$'\n' FILTER_LABEL=""
if [[ "$FILTER_NOTE" == *$'\n---\n'* ]]; then
    FILTER_LABEL=$(sed -e '/./,$!d' <<< "${FILTER_NOTE#*$'\n---\n'}")
    FILTER_NOTE=${FILTER_NOTE%%$'\n---\n'*}
fi
FILTER_NOTE=${FILTER_NOTE#"${FILTER_NOTE%%[![:space:]]*}"}
FILTER_NOTE=${FILTER_NOTE%"${FILTER_NOTE##*[![:space:]]}"}
FILTER_SCRIPTS=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")

# The form of the reply. Claude Code and Codex both hold the model to it.
# shellcheck disable=SC2034 # the filters read it
FILTER_SCHEMA='{"type":"object","properties":{"text":{"type":"string","description":"The complete new text"}},"required":["text"],"additionalProperties":false}'

filter_model() { [[ -z "${TEXT_MODEL_FILE:-}" ]] || printf '%s\n' "$1" > "$TEXT_MODEL_FILE"; }

# Log a model's events for the strip and, from Claude's, print the reply. An error
# also comes as a result, so it must not be taken for the new text.
filter_events() { python3 -I "$FILTER_SCRIPTS/__text_rewrite_events.py" "$1"; }

# What is metadata, what is the note, what is the text and what was piped in, each
# between its own tags, and nothing else: the agent works out the rest. The tags of the
# last two are random for each call, so nothing in them can close them.
filter_message() {
    local id tag
    id=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')
    tag="text-$id"
    printf '<metadata>\n- Called with: ;;%s\n' "${0##*/}"
    [[ -z "$FILTER_LABEL" ]] || printf '%s\n' "$FILTER_LABEL"
    [[ "${TEXT_KIND:-plain}" != html ]] || printf '%s\n' '- Format: HTML from a rich text editor. The new text is HTML too, with the tags, links and attributes of everything that stays, and each <img data-keep="..."> exactly once.'
    [[ -z "${TEXT_PIPE_FROM:-}" ]] || printf -- '- In a chain: the text is the result of %s\n' "$TEXT_PIPE_FROM"
    [[ -z "${TEXT_PIPED:-}" ]] || printf -- '- Piped in from %s, and not in the field: what is in <piped-%s>\n' "${TEXT_PIPED_FROM:-the chain}" "$id"
    [[ -z "${TEXT_CONTEXT:-}" ]] || printf '%s\n' "$TEXT_CONTEXT"
    printf '</metadata>\n\n'
    [[ -z "$FILTER_NOTE" ]] || printf '<note>\n%s\n</note>\n\n' "$FILTER_NOTE"
    printf '<%s>\n' "$tag"
    cat
    printf '\n</%s>\n' "$tag"
    [[ -z "${TEXT_PIPED:-}" ]] || { printf '\n<piped-%s>\n' "$id"; command cat "$TEXT_PIPED"; printf '\n</piped-%s>\n' "$id"; }
}

# The agent puts the new text between the tags the text came in. Those are random, so
# nothing that was in the text can pass for them. The last pair counts: a model that
# corrects itself writes a second one. A reply without them is taken whole.
filter_reply() { perl -0777 -pe 's/.*<(text-[0-9a-f]{16})>\n?(.*?)\n?<\/\1>.*/$2/s; s/<\/?text-[0-9a-f]{16}>//g'; }

# A model is told the folder it runs in, so it runs in the one the text belongs to.
filter_folder() {
    if [[ -d "${TEXT_CWD:-}" && -x "$TEXT_CWD" ]]; then printf '%s\n' "$TEXT_CWD"; else printf '%s\n' "$1"; fi
}

# In memory, not on disk: it can hold the keys of MCP servers.
filter_work() { mktemp -d -p "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}" text-agent.XXXXXX; }

# AutoKey passes on the environment of whatever last restarted it, sometimes an
# agent's. Its keys would bill another account and its settings would change the call.
#
# The account is ufp's: work, unless the flag file of ufp home is there, read at
# each call. A work login that is missing fails the call, it never falls back.
filter_clean_env() {
    local name unset=() account=(AGENT_ACCOUNT=home)
    while IFS= read -r name; do unset+=(-u "$name"); done < <(compgen -e | grep -E '^(ANTHROPIC_|OPENAI_|CLAUDE|CODEX_|AGENT_|TMUX)' || true)
    [[ -f "${TIMEOFF_MODE_FILE:-/tmp/timeoff_mode}" ]] \
        || account=(AGENT_ACCOUNT=work "CLAUDE_CONFIG_DIR=$HOME/.claude-work" "CODEX_HOME=$HOME/.codex-work")
    env "${unset[@]}" AGENT_LAUNCH=1 PR_WATCH_GUARD=off "${account[@]}" "$@"
}
