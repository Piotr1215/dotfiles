#!/usr/bin/env bash
# PROJECT: taskwarrior-sync
# See: __lib_taskwarrior_interop.sh, ops-autonomous-worker.md, skills/gordon/
# Related: task-resume-annotations (uses linear_issue_id for stable refs)
#
# Synchronizes Linear issues assigned to me with Taskwarrior.
#
# Key behaviors:
# 1. For unassigned Linear issues: Deletes them from Taskwarrior (since they're no longer relevant to you)
# 2. For completed Linear issues: Only marks as done if truly in a completed state
#    (Released, Canceled, Done, Ready for Release, Duplicate, Archived)
# 3. The +backlog tag is now Taskwarrior-internal and doesn't sync with Linear
#    (users can add/remove this tag manually without affecting Linear)
# 4. Include Triage issues assigned to me or in a team queue I cover.
# 5. Outside those queues, a Triage issue I assigned myself can still move to
#    Todo after Linear finishes its triage pass (PHASE 2a).
# 6. An issue delegated to Ops Bot syncs like the rest, tagged +opsbot and
#    hidden with a far wait. It gets no prep, +fresh, +updated or Linear write.
#    `task opsbot` lists these, open and recently done.
#
# Note: GitHub issue sync was removed in v1.0-with-github-sync (no GitHub issues assigned)

# shellcheck disable=SC2155,SC1091,SC2016
source "$(dirname "${BASH_SOURCE[0]}")/__lib_taskwarrior_interop.sh"
source "$HOME/.claude/scripts/__task_read_retry.sh"

set -eo pipefail

# Set new line and tab for word splitting
IFS=$'\n\t'

# A task hidden with a future `wait:` has status "waiting", not "pending", so a
# bare `status:pending` lookup cannot see it. The sync then decided no task
# existed for the issue and created a duplicate (DEVOPS-1706, 21 Oct). Every
# lookup that decides whether a task exists, or which tasks to update or
# delete, uses this filter instead. Updates never touch `wait:`, so a waiting
# task stays hidden.
TASK_LIVE_FILTER=( '(status:pending or status:waiting)' )

# Linear user id of Ops Bot. An issue delegated to it keeps Piotr as assignee,
# so it stays in his feed. Its task syncs like his own work, tagged +opsbot and
# hidden from his board; the opsbot report in .taskrc shows it.
LINEAR_OPSBOT_ID=84848f62-ed6d-4081-9c60-669edde86913

# Retry transient database contention while preserving the final command output.
task_with_retry() { task_retry_command task "$@"; }

# Run task with the active context disabled, so a context such as `work` cannot
# hide a task from a lookup or a uuid-addressed update. rc.context=none goes at
# the end, or before `--` where that ends option parsing (`add`, `annotate`),
# so argument positions that tests match on stay put. `_get` takes only DOM
# references and a uuid reference ignores context, so it passes through.
task() {
    if [[ "${triage_dry_run:-false}" == true ]]; then
        task_with_retry rc.hooks=off rc.context=none "$@"
        return
    fi
    if [[ "${SELECTED_SYNC:-0}" == 1 ]]; then
        task_with_retry rc.hooks=off rc.context=none rc.uda.linear_status.type=string \
            rc.uda.view_kind.type=string rc.uda.view_title.type=string \
            rc.uda.view_state.type=string rc.uda.view_issue.type=string "$@"
        return
    fi
    if (($# == 0)) || [[ "$1" == _get ]]; then
        task_with_retry "$@"
        return
    fi
    local args=("$@") i
    for i in "${!args[@]}"; do
        if [[ "${args[i]}" == -- ]]; then
            task_with_retry "${args[@]:0:i}" rc.context=none "${args[@]:i}"
            return
        fi
    done
    task_with_retry "${args[@]}" rc.context=none
}

# An unset or undefined optional UDA can make _get fail. Preserve that existing
# empty-value behavior, but never hide a database lock after retries are spent.
task_get_optional() (
    local output status err
    err=$(mktemp) || return 1
    trap 'rm -f "$err"' EXIT
    if output=$(task _get "$1" 2>"$err"); then
        printf '%s\n' "$output"
    else
        status=$?
        if grep -Eqi 'database is locked|SQLITE_BUSY' "$err"; then
            cat "$err" >&2
            return "$status"
        fi
        printf '\n'
    fi
)

# Read a task from the current stage snapshot, or directly for single refreshes.
sync_task_export() {
    local uuid="$1"
    if [[ -v sync_stage_snapshot ]]; then
        jq -ce --arg uuid "$uuid" '[.[] | select(.uuid == $uuid)] | if length == 1 then . else error("expected one task") end' <<<"$sync_stage_snapshot"
    else
        task "$uuid" export
    fi
}

# Read a field from the current stage snapshot without a per-task _get.
sync_task_field() {
    local uuid="$1" field="$2"
    if [[ -v sync_stage_snapshot ]]; then
        jq -er --arg uuid "$uuid" --arg field "$field" '[.[] | select(.uuid == $uuid)] | if length == 1 then (.[0][$field] // "") else error("expected one task") end' <<<"$sync_stage_snapshot"
    else
        task_get_optional "$uuid.$field"
    fi
}

# Track annotations added within a stage so later links remain idempotent.
sync_note_annotation() {
    local uuid="$1" note="$2"
    if [[ -v sync_stage_snapshot ]]; then
        sync_stage_snapshot=$(jq -c --arg uuid "$uuid" --arg note "$note" 'map(if .uuid == $uuid then .annotations = ((.annotations // []) + [{description:$note}]) else . end)' <<<"$sync_stage_snapshot") || return 1
    fi
}

# Team prefix → project mapping (edit here when teams rename)
declare -A TEAM_PREFIX_PROJECT=(
    ["DOC"]="docs-maintenance"
    ["DEVOPS"]="operations"
    ["ENGAI"]="ai"
)
# Team prefix → repo mapping (only for teams that need repo set)
declare -A TEAM_PREFIX_REPO=(
    ["DOC"]="vcluster-docs"
)

# How many attachment links of ONE kind may be mirrored onto a single task.
# The cap exists for the reading end, not the writing end: taskopen presents a
# numbered list of actionable annotations, and Piotr has to pick from it. Linear
# routinely carries far more than that (DOC-1675 alone holds 14 attachments, 13
# of them PRs), so an uncapped mirror turns every pick into a hunt. Overflow is
# always logged by attach_link_annotations, never silently dropped.
LINK_ANNOTATION_CAP="${LINK_ANNOTATION_CAP:-3}"

# ====================================================
# LOGGING FUNCTIONS
# ====================================================

# Logger with timestamp
log() {
    echo "[$(date +'%Y-%m-%dT%H:%M:%S%z')]: $*"
}

# Strip emoji and symbol Unicode characters from descriptions to prevent matching failures
# Emojis in Linear issue titles cause grep -Fxq and jq string comparison to break,
# leading to duplicate task creation (e.g. DEVOPS-634 created 19 duplicates)
sanitize_description() {
    local desc="$1"
    # Remove 4-byte UTF-8 sequences (U+10000+: emoticons, flags, symbols)
    # Remove 3-byte emoji ranges:
    #   U+2300-23FF (misc technical: ⌚⏰), U+2600-27BF (symbols: ☀✅✨❌),
    #   U+2B00-2BFF (arrows/stars: ⭐⬆), U+FE00-FE0F (variation selectors)
    # Remove zero-width joiner (U+200D)
    # Then collapse whitespace and trim
    printf '%s' "$desc" | LC_ALL=C sed \
        -e 's/\xf0[\x80-\xbf][\x80-\xbf][\x80-\xbf]//g' \
        -e 's/\xe2[\x8c-\x8f][\x80-\xbf]//g' \
        -e 's/\xe2[\x98-\x9e][\x80-\xbf]//g' \
        -e 's/\xe2[\xac-\xaf][\x80-\xbf]//g' \
        -e 's/\xef\xb8[\x80-\x8f]//g' \
        -e 's/\xe2\x80\x8d//g' \
        -e 's/  */ /g' -e 's/^ //' -e 's/ $//'
}

# Keep Taskwarrior descriptions within the task title limit.
shorten_linear_title() {
    local title="$1" short_title
    if (( ${#title} <= 60 )); then printf '%s' "$title"; return; fi
    short_title="${title:0:60}"
    [[ "${title:60:1}" =~ [[:space:]] ]] || short_title="${short_title%[[:space:]]*}"
    [[ -n "$short_title" ]] || short_title="${title:0:60}"
    printf '%s' "${short_title%"${short_title##*[![:space:]]}"}"
}

# Function to trim leading and trailing whitespace (hardened against command injection)
trim_whitespace() {
    local input="$1"
    # Use parameter expansion instead of sed to avoid command injection
    input="${input#"${input%%[![:space:]]*}"}"  # Remove leading whitespace
    input="${input%"${input##*[![:space:]]}"}"  # Remove trailing whitespace
    echo "$input"
}

# Convert an ISO-8601 timestamp to a Unix epoch.
# Returns 0 for empty, "null", or unparseable input so callers can compare
# safely without tripping on missing watermarks (e.g. brand-new tasks).
#
# TaskWarrior `export` renders dates in basic-ISO UTC (YYYYMMDDTHHMMSSZ), which
# `date -d` cannot parse. Normalize that form to extended ISO (with the explicit
# Z) first so it is read as UTC, matching the Linear updatedAt side (already
# extended ISO with Z, possibly with a .NNN fraction). Canonicalizing both sides
# to UTC keeps the watermark comparison timezone-unambiguous.
ts_to_epoch() {
    local ts="$1"
    if [[ -z "$ts" || "$ts" == "null" ]]; then
        echo 0
        return
    fi
    if [[ "$ts" =~ ^([0-9]{4})([0-9]{2})([0-9]{2})T([0-9]{2})([0-9]{2})([0-9]{2})Z$ ]]; then
        ts="${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]}T${BASH_REMATCH[4]}:${BASH_REMATCH[5]}:${BASH_REMATCH[6]}Z"
    fi
    date -d "$ts" +%s 2>/dev/null || echo 0
}

# ====================================================
# PHASE 1: ENVIRONMENT AND SETUP
# ====================================================

# Validate necessary environment variables
validate_env_vars() {
    local required_vars=(LINEAR_API_KEY LINEAR_USER_ID)
    for var in "${required_vars[@]}"; do
        if [[ -z "${!var}" ]]; then
            echo "Error: Environment variable $var is not set." >&2
            exit 1
        fi
    done
}

# ====================================================
# PHASE 2: DATA FETCHING
# ====================================================

# Shape a Linear feed for the common Taskwarrior sync path.
normalize_linear_issues() {
    jq -c '

        ([.data.user.assignedIssues.nodes[].attachments.nodes[]?
          | select(.sourceType == "slack")
          | select(.metadata.channelName != null)
          | {key: (.metadata.channelId // (.url | capture("/archives/(?<c>[A-Za-z0-9]+)/") | .c)),
             value: .metadata.channelName}]
         | from_entries) as $channels
        | .data.user.assignedIssues.nodes[]
        | ([(.history.nodes[]? | {at: .createdAt, who: .actor.id}),
            (.comments.nodes[]? | {at: .createdAt, who: .user.id})]
           | map(select(.at != null and .who != null))
           | sort_by(.at) | last) as $last_actor
        | {
            id: .id,
            previous_identifiers: (.previousIdentifiers // []),
            description: .title,
            repository: "linear",
            html_url: .url,
            issue_id: (.identifier // (.url | split("/") | .[-2])),
            team: .team.key,
            is_triage: (if .state.type then .state.type == "triage" else .state.name == "Triage" end),
            triage_queue: (.triage_queue // false),
            project: .project.name,
            status: .state.name,
            due_date: .dueDate,
            priority: .priority,
            updated_at: .updatedAt,
            cycle_number: .cycle.number,
            created_at: .createdAt,
            requester: .creator.name,
            delegate_id: .delegate.id,
            delegate_known: has("delegate"),
            labels: ([.labels.nodes[]?.name | sub("^kind-"; "")] | join(",")),
            last_actor_id: $last_actor.who,
            last_actor_at: $last_actor.at,
            pr_url: ([.attachments.nodes[]? | select(.url != null and (.url | test("github.com.*/pull/"))) | .url] | .[0] // null),
            slack_urls: ([.attachments.nodes[]?
                          | select(.url != null and (.url | test("//[^/]*slack\\.com/archives/")))
                          | . as $a
                          | ($a.url | capture("/archives/(?<c>[A-Za-z0-9]+)/") | .c) as $cid
                          | (($a.metadata.channelName // $channels[$cid]) // null) as $cname
                          | if $cname then "\($a.url) # #\($cname)" else $a.url end]
                         | unique),
            link_urls: ([.attachments.nodes[]?
                         | select(.url != null and (.url | test("^https?://")))
                         | select((.sourceType // "") | test("^(slack|github)$") | not)
                         | select(.url | test("^https?://uploads\\.linear\\.app/") | not)
                         | .url] | unique)
        }' <<<"$1"
}

# Fetch a complete connection before emitting any nodes.
get_linear_connection() (
    local query="$1" variables="$2" connection="$3" label="$4" node_check="$5"
    local response
    local exit_code
    local temp_response
    local max_retries=3
    local retry_count=0
    local wait_time=2

    # Create temporary file for response (with proper cleanup)
    if ! temp_response=$(mktemp); then
        echo "Error: Failed to create temporary file" >&2
        return 1
    fi

    # Ensure cleanup on exit
    # Expand the temporary path now so the exit trap retains it.
    # shellcheck disable=SC2064
    trap "rm -f '$temp_response'" EXIT

    local cursor="" cursor_json payload has_next next_cursor
    local -A seen_cursors=()
    local page_count=0
    : > "$temp_response"
    while :; do
        retry_count=0
        wait_time=2
        # Retry loop for each API page.
        while [[ $retry_count -lt $max_retries ]]; do
            # Make API call with explicit error handling and timeouts
            local curl_stderr
            curl_stderr=$(mktemp)
            # shellcheck disable=SC2064
            trap "rm -f '$temp_response' '$curl_stderr'" EXIT

            cursor_json=$(jq -cn --arg cursor "$cursor" '$cursor | if . == "" then null else . end')
            payload=$(jq -cn --arg query "$query" --argjson vars "$variables" --argjson cursor "$cursor_json" \
                '{query: $query, variables: ($vars + {cursor: $cursor})}') || return 1
            exit_code=0
            response=$(curl -sS -w "\n%{http_code}" \
                --connect-timeout 10 \
                --max-time 30 \
                -X POST \
                -H "Content-Type: application/json" \
                -H "Authorization: ${LINEAR_API_KEY}" \
                --data "$payload" \
                https://api.linear.app/graphql 2>"$curl_stderr") || exit_code=$?

            if [[ $exit_code -eq 0 ]]; then
                rm -f "$curl_stderr"
                break
            fi

            # Log error and retry if not last attempt
            local error_msg
            error_msg=$(cat "$curl_stderr" 2>/dev/null || echo "Unknown error")
            retry_count=$((retry_count + 1))

            if [[ $retry_count -lt $max_retries ]]; then
                echo "Warning: Linear API request failed (attempt $retry_count/$max_retries, curl exit code: $exit_code)" >&2
                echo "Details: $error_msg" >&2
                echo "Retrying in ${wait_time}s..." >&2
                sleep "$wait_time"
                wait_time=$((wait_time * 2))  # Exponential backoff
                rm -f "$curl_stderr"
            else
                echo "Error: Linear API request failed after $max_retries attempts (curl exit code: $exit_code)" >&2
                echo "Details: $error_msg" >&2
                rm -f "$temp_response" "$curl_stderr"
                return 1
            fi
        done
    
        local http_code=$(echo "$response" | tail -1)
        local content=$(echo "$response" | head -n -1)
    
        if [[ "$http_code" != 200 ]]; then
            echo "Error: Linear API returned HTTP $http_code" >&2
            echo "Response: $content" >&2
            rm -f "$temp_response"
            return 1
        fi
    
        # Validate JSON response
        if ! jq -e 'type == "object"' <<<"$content" >/dev/null 2>&1; then
            echo "Error: Invalid JSON response from Linear API" >&2
            echo "Response: $content" >&2
            rm -f "$temp_response"
            return 1
        fi
    
        # Check for API errors in the response
        local errors
        errors=$(jq -r '.errors | select(. != null and . != [])' <<<"$content")
        if [[ -n "$errors" ]]; then
            echo "Error: Linear API returned errors: $errors" >&2
            rm -f "$temp_response"
            return 1
        fi
    
        # Require a valid connection and explicit page state before cleanup.
        local page
        if ! page=$(jq -ce "$connection | select((.nodes | type == \"array\") and (.pageInfo.hasNextPage | type == \"boolean\") and all(.nodes[]; $node_check))" <<<"$content"); then
            echo "Error: Linear feed INCOMPLETE for $label: invalid nodes or pageInfo" >&2
            rm -f "$temp_response"
            return 2
        fi
        jq -c '.nodes[]' <<<"$page" >> "$temp_response" || return 1
        has_next=$(jq -r '.pageInfo.hasNextPage' <<<"$page")
        page_count=$((page_count + 1))
        [[ "$has_next" == false ]] && break
        next_cursor=$(jq -r '.pageInfo.endCursor | strings' <<<"$page")
        if [[ -z "$next_cursor" || -n "${seen_cursors[$next_cursor]+set}" || "$page_count" -ge 100 ]]; then
            echo "Error: Linear feed INCOMPLETE for $label: missing or repeated cursor, or page limit reached" >&2
            rm -f "$temp_response"
            return 2
        fi
        seen_cursors["$next_cursor"]=1
        cursor="$next_cursor"
    done

    jq -sc '.' "$temp_response"
)

LINEAR_ISSUE_FIELDS='id identifier delegate { id } team { key } previousIdentifiers title url state { name type } project { name } dueDate priority updatedAt cycle { number } history(first: 1) { nodes { createdAt actor { id } } } comments(first: 1) { nodes { createdAt user { id } } } attachments { nodes { url sourceType metadata } } createdAt creator { name } labels(first: 10) { nodes { name } }'
LINEAR_ISSUE_CHECK='(.id | type == "string" and length > 0) and (.title | type == "string") and (.url | type == "string" and length > 0) and (.state.name | type == "string" and length > 0)'

# Find all teams this user currently covers, including later pages.
get_triage_teams() {
    local teams
    teams=$(get_linear_connection \
        'query($cursor: String) { teams(first: 50, after: $cursor) { nodes { id key triageResponsibility { currentUser { id } } } pageInfo { hasNextPage endCursor } } }' \
        '{}' '.data.teams' 'triage teams' \
        '(.id | type == "string" and length > 0) and (.key | type == "string" and length > 0) and has("triageResponsibility") and (.triageResponsibility == null or (.triageResponsibility | has("currentUser") and (.currentUser == null or (.currentUser.id | type == "string" and length > 0))))') || return
    jq -c --arg user "$LINEAR_USER_ID" '.[] | select(.triageResponsibility.currentUser.id == $user)' <<<"$teams"
}

# Merge assigned issues and every owned queue. Prefer the queue entry on
# overlap so a manually assigned queue issue still cannot move to Todo.
get_linear_issues() {
    local assigned teams team team_id team_key nodes combined
    local -a queues=()
    assigned=$(get_linear_connection \
        'query($user: String!, $cursor: String) { user(id: $user) { id name assignedIssues(first: 50, after: $cursor, filter: { state: { name: { nin: ["Released", "Canceled", "Done", "Ready for Release", "Duplicate", "Archived"] } } }) { nodes { '"$LINEAR_ISSUE_FIELDS"' } pageInfo { hasNextPage endCursor } } } }' \
        "$(jq -cn --arg user "$LINEAR_USER_ID" '{user: $user}')" \
        '.data.user.assignedIssues' 'assigned issues' "$LINEAR_ISSUE_CHECK") || return
    teams=$(get_triage_teams) || return
    while IFS= read -r team; do
        [[ -n "$team" ]] || continue
        team_id=$(jq -r '.id' <<<"$team") || return 1
        team_key=$(jq -r '.key' <<<"$team") || return 1
        nodes=$(get_linear_connection \
            'query($team: String!, $cursor: String) { team(id: $team) { issues(first: 50, after: $cursor, filter: { state: { type: { eq: "triage" } } }) { nodes { '"$LINEAR_ISSUE_FIELDS"' } pageInfo { hasNextPage endCursor } } } }' \
            "$(jq -cn --arg team "$team_id" '{team: $team}')" \
            '.data.team.issues' "$team_key Triage" "$LINEAR_ISSUE_CHECK and .state.type == \"triage\"") || return
        log "Triage queue $team_key: $(jq 'length' <<<"$nodes") issues fetched" >&2
        nodes=$(jq -c 'map(.triage_queue = true)' <<<"$nodes") || return 1
        queues+=("$nodes")
    done <<<"$teams"

    combined=$(printf '%s\n' "${queues[@]}" "$assigned" | jq -sc \
        '{data: {user: {assignedIssues: {nodes: (add | unique_by(.id))}}}}') || return 1
    normalize_linear_issues "$combined"
}

# Classify the responsibility on an issue lookup. Missing fields are unknown.
issue_queue_ownership() {
    jq -r --arg user "$LINEAR_USER_ID" '
      if (.team | type) != "object" or (.team | has("triageResponsibility") | not) then "unknown"
      elif .team.triageResponsibility == null then "elsewhere"
      elif (.team.triageResponsibility | has("currentUser") | not) then "unknown"
      elif .team.triageResponsibility.currentUser == null then "elsewhere"
      elif (.team.triageResponsibility.currentUser.id | type == "string" and length > 0) | not then "unknown"
      elif .team.triageResponsibility.currentUser.id == $user then "mine"
      else "elsewhere"
      end' <<<"$1"
}

# Verify missing issues directly. The feed can predate an assignment or a
# move into a Triage queue. Keep tasks when ownership cannot be verified.
check_linear_issue_status() {
    local issue_id="$1" reply issue status state_type assignee
    reply=$(linear_graphql "$(jq -cn --arg id "$issue_id" '{
        query: "query($id: String!) { issue(id: $id) { id state { name type } assignee { id } team { triageResponsibility { currentUser { id } } } } }",
        variables: {id: $id}}')") || { echo active; return; }
    issue=$(jq -ce 'select((.errors // []) == []) | .data.issue | select((.id | type == "string" and length > 0) and (.state.name | type == "string" and length > 0))' <<<"$reply" 2>/dev/null) || { echo active; return; }
    status=$(jq -r '.state.name' <<<"$issue")
    state_type=$(jq -r '.state.type // empty' <<<"$issue")
    assignee=$(jq -r 'if has("assignee") then .assignee.id // "" else "unknown" end' <<<"$issue")

    if [[ "$status" =~ ^(Released|Canceled|Done|Ready\ for\ Release|Duplicate|Archived)$ || "$state_type" =~ ^(completed|canceled)$ ]]; then
        echo "completed"
    elif [[ "$assignee" == "$LINEAR_USER_ID" || "$assignee" == unknown ]]; then
        echo "active"
    elif [[ "$state_type" == triage || ( -z "$state_type" && "$status" == Triage ) ]]; then
        if [[ "$(issue_queue_ownership "$issue")" == elsewhere ]]; then
            echo "unassigned_triage"
        else
            echo "active"
        fi
    else
        echo "unassigned"
    fi
}

# ====================================================
# PHASE 2a: TRIAGE TO TODO
#
# Piotr, 26 Oct 2026: "on the issues I assign for myself, feel free to change
# status from triage to todo once the automated loop runs so they sync with our
# taskwarrior". Keep this transition for self-assigned issues outside queues
# Piotr covers.
#
# Moved only when a fresh lookup shows all of:
#   - state type still triage. An issue that left Triage is never touched
#     (DEVOPS-1735 went Triage -> Parked by someone else).
#   - assigned to LINEAR_USER_ID.
#   - Piotr made the assignment: the newest history entry that set the assignee
#     to LINEAR_USER_ID has actor LINEAR_USER_ID, no botActor, and no
#     triageResponsibilityAutoAssigned flag. Creator and asksRequester prove
#     nothing: DEVOPS triage responsibility auto-assigns every issue entering
#     Triage to him, including asks he files for someone else with a :ticket:
#     reaction. That auto-assignment records the asksRequester as actor, so
#     only the flag tells it apart (DEVOPS-1738, 26 Oct 14:58:18: actor Piotr,
#     botActor null, triageResponsibilityAutoAssigned true; he then reassigned
#     it to Caue). An issue created already assigned has no assignment entry
#     at all (DEVOPS-1730); it counts as his only when he created it outside
#     Linear Asks (creator LINEAR_USER_ID, asksRequester null) and the history
#     page is whole. Triage responsibility always writes an entry, so its
#     assignments still stay. Unreadable history means the issue stays.
#   - Linear's triage agent has commented. Its pass sets the project and labels
#     through history first and posts its comment, from the "Linear" workflow
#     bot, last (DEVOPS-1736: project 13:20:06, label 13:21:02, comment
#     13:21:11). A project alone can be set mid-pass.
# ====================================================

# POST one GraphQL body to Linear and print the raw reply.
linear_graphql() {
    curl -s --fail-with-body --connect-timeout 10 --max-time 30 -X POST \
        -H "Content-Type: application/json" \
        -H "Authorization: $LINEAR_API_KEY" \
        --data "$1" \
        https://api.linear.app/graphql
}

# Print the fresh lookup reply triage_to_todo_verdict reads. Linear returns
# history newest first, so the 50 entries hold the latest assignment unless 50
# later changes buried it; hasNextPage tells the verdict the page is partial.
triage_issue_lookup() {
    linear_graphql "$(jq -nc --arg id "$1" '{
        query: "query($id: String!) { issue(id: $id) { id state { name type } assignee { id } creator { id } asksRequester { id } history(first: 50) { pageInfo { hasNextPage } nodes { createdAt actor { id } botActor { type name } toAssignee { id } triageResponsibilityAutoAssigned } } comments(first: 50) { nodes { botActor { name type } } } team { states(filter: { type: { eq: \"unstarted\" } }) { nodes { id name type } } triageResponsibility { currentUser { id } } } } }",
        variables: {id: $id}}')"
}

# Read an issue lookup reply on stdin and echo "move <todo-state-id>" or
# "skip <reason>". Any reply it cannot read is a skip.
#
# $who is "mine" when Piotr made the assignment. With an assignment entry, the
# entry decides. Without one, the issue was created already assigned, and it
# counts as his only when the reply is error free, the history page is whole
# (so no entry was cut off), he is the creator, and asksRequester is null (not
# filed through Linear Asks).
triage_to_todo_verdict() {
    jq -r --arg me "$LINEAR_USER_ID" '
        . as $r
        | .data.issue as $i
        | if $i == null then "skip lookup returned no issue"
          elif $i.state.type != "triage" then "skip no longer in Triage (\($i.state.name))"
          elif $i.team.triageResponsibility.currentUser.id == $me then "skip issue is in my team Triage queue"
          elif ($i.assignee.id // "") != $me then "skip not assigned to me"
          elif ($i.history.nodes | type) != "array"
            then "skip cannot tell who assigned it: issue history unreadable"
          else ([$i.history.nodes[] | select(.toAssignee.id? == $me)] | sort_by(.createdAt) | last) as $a
            | (if $a == null then
                 (if $r.errors == null and $i.history.pageInfo.hasNextPage == false
                     and ($i.creator.id // "") == $me
                     and ($i | has("asksRequester")) and $i.asksRequester == null
                  then "mine"
                  else "skip cannot tell who assigned it: no assignment to me in issue history, and I did not create it outside Linear Asks"
                  end)
               elif $a.triageResponsibilityAutoAssigned == true
                 then "skip Linear triage responsibility assigned it, not me"
               elif $a.botActor != null then "skip bot \($a.botActor.name // $a.botActor.type) assigned it, not me"
               elif ($a.actor.id // "") != $me then "skip someone else assigned it to me"
               else "mine" end) as $who
            | if $who != "mine" then $who
              elif ([$i.comments.nodes[]? | select(.botActor.type == "workflow" and .botActor.name == "Linear")] | length) == 0
                then "skip Linear triage pass has not commented yet"
              else ([$i.team.states.nodes[]? | select(.type == "unstarted" and .name == "Todo")] | first) as $todo
                | if $todo == null then "skip team has no Todo state" else "move \($todo.id)" end
              end
          end' 2>/dev/null || echo "skip unreadable lookup"
}

# Move one Triage issue to its team's Todo state when triage_to_todo_verdict
# allows it. Returns 0 only when Linear confirms the move, so the caller can sync
# the issue as Todo on this same run; any other outcome leaves it in Triage.
move_triage_issue_to_todo() {
    local issue_number="$1"
    local reply verdict issue_uuid state_id result

    [[ -n "$issue_number" ]] || return 1

    reply=$(triage_issue_lookup "$issue_number") || reply=""
    verdict=$(triage_to_todo_verdict <<<"$reply")
    if [[ "$verdict" != "move "* ]]; then
        log "Triage $issue_number stays in Triage: ${verdict#skip }"
        return 1
    fi

    state_id="${verdict#move }"
    issue_uuid=$(jq -r '.data.issue.id' <<<"$reply")
    result=$(linear_graphql "$(jq -nc --arg id "$issue_uuid" --arg state "$state_id" '{
        query: "mutation($id: String!, $state: String!) { issueUpdate(id: $id, input: { stateId: $state }) { success issue { state { name type } } } }",
        variables: {id: $id, state: $state}}')") || result=""
    if [[ "$(jq -r '.data.issueUpdate.success // false' <<<"$result" 2>/dev/null)" == "true" ]]; then
        log "TRIAGE->TODO: moved $issue_number from Triage to Todo (assigned to me by me, Linear triage pass done)"
        return 0
    fi

    log "WARN: TRIAGE->TODO: move failed for $issue_number, left in Triage: $(jq -c '.errors // .' <<<"$result" 2>/dev/null || echo "no reply")"
    return 1
}

# ====================================================
# PHASE 2b: GITHUB PR LIVE STATE
#
# Linear NEVER removes an attachment when its PR closes, so the presence of a
# pr_url proves only that a PR once existed. GitHub is the sole source of truth
# for whether that PR is still live, and this file had no GitHub call at all,
# which is why +review kept being re-stamped on tasks whose PR was long dead.
#
# Every resolution is answered from the in-run memo first, then the on-disk TTL
# cache, and only then from `gh`. The sync runs every 30 minutes over every
# assigned issue, so an uncached call per task per run would be pure waste.
# ====================================================

# In-run memo: one sync pass never asks GitHub twice about the same PR.
# -g because this file is also sourced from inside a function by the test
# harness, where a plain `declare -A` would be function-local and every
# subscript would then be read as an arithmetic expression.
declare -gA PR_STATE_MEMO=()

# Cross-run cache. TTL is deliberately longer than the 30-minute sync interval
# so a steady state costs zero API calls; override both for tests.
PR_STATE_CACHE_FILE="${PR_STATE_CACHE_FILE:-${XDG_CACHE_HOME:-$HOME/.cache}/taskwarrior-sync/pr-state.tsv}"
PR_STATE_CACHE_TTL="${PR_STATE_CACHE_TTL:-3600}"

# Look up a still-usable cached state for a PR url.
# Echoes the state and returns 0 on a hit, returns 1 on a miss or a stale entry.
# MERGED never expires: GitHub cannot reopen a merged PR, so that verdict is
# terminal and re-asking would only burn rate limit.
pr_state_cache_get() {
    local pr_url="$1"
    local now cached_url cached_state cached_at

    [[ -r "$PR_STATE_CACHE_FILE" ]] || return 1
    now=$(date +%s)

    while IFS=$'\t' read -r cached_url cached_state cached_at; do
        [[ "$cached_url" == "$pr_url" ]] || continue
        [[ "$cached_at" =~ ^[0-9]+$ ]] || return 1
        if [[ "$cached_state" == "MERGED" ]] || (( now - cached_at < PR_STATE_CACHE_TTL )); then
            echo "$cached_state"
            return 0
        fi
        return 1
    done < "$PR_STATE_CACHE_FILE"

    return 1
}

# Record a freshly resolved PR state, replacing any earlier entry for that url.
# Cache writes are best-effort: a cache we cannot write costs an API call next
# run, which must never be a reason to fail the sync.
pr_state_cache_put() {
    local pr_url="$1"
    local pr_state="$2"
    local cache_dir tmp_file

    cache_dir=$(dirname "$PR_STATE_CACHE_FILE")
    mkdir -p "$cache_dir" 2>/dev/null || return 0

    tmp_file="${PR_STATE_CACHE_FILE}.$$"
    : >"$tmp_file" 2>/dev/null || return 0
    if [[ -r "$PR_STATE_CACHE_FILE" ]]; then
        awk -F'\t' -v url="$pr_url" '$1 != url' "$PR_STATE_CACHE_FILE" >"$tmp_file" 2>/dev/null || true
    fi
    printf '%s\t%s\t%s\n' "$pr_url" "$pr_state" "$(date +%s)" >>"$tmp_file" 2>/dev/null || {
        rm -f "$tmp_file"
        return 0
    }
    mv -f "$tmp_file" "$PR_STATE_CACHE_FILE" 2>/dev/null || rm -f "$tmp_file"

    return 0
}

# Resolve a GitHub PR url to OPEN, CLOSED, MERGED, or UNKNOWN.
# UNKNOWN is the deliberate fail-safe verdict for a gh failure, a timeout, or an
# unrecognized answer, and callers MUST leave the existing tag state untouched
# on it. A tag wrongly stripped on a network blip makes live work look fresh and
# invites a duplicate dispatch, which is worse than a tag left stale for a run.
# UNKNOWN is never cached, so the next run retries.
resolve_pr_state() {
    local pr_url="$1"
    local pr_state

    if [[ -z "$pr_url" || "$pr_url" == "null" ]]; then
        echo "UNKNOWN"
        return 0
    fi

    if [[ -n "${PR_STATE_MEMO[$pr_url]:-}" ]]; then
        echo "${PR_STATE_MEMO[$pr_url]}"
        return 0
    fi

    if pr_state=$(pr_state_cache_get "$pr_url"); then
        PR_STATE_MEMO["$pr_url"]="$pr_state"
        echo "$pr_state"
        return 0
    fi

    if ! pr_state=$(timeout 15 gh pr view "$pr_url" --json state -q .state 2>/dev/null); then
        echo "Warning: could not resolve GitHub state for $pr_url - treating as UNKNOWN" >&2
        echo "UNKNOWN"
        return 0
    fi

    pr_state=$(trim_whitespace "$pr_state")
    case "$pr_state" in
        OPEN|CLOSED|MERGED) ;;
        *)
            echo "Warning: unexpected GitHub state '$pr_state' for $pr_url - treating as UNKNOWN" >&2
            echo "UNKNOWN"
            return 0
            ;;
    esac

    PR_STATE_MEMO["$pr_url"]="$pr_state"
    pr_state_cache_put "$pr_url" "$pr_state"
    echo "$pr_state"

    return 0
}

# Summarize the live state of every GitHub PR annotated on a task, given that
# task's export JSON. Echoes exactly one verdict:
#   open    - at least one annotated PR is still OPEN
#   unknown - none open, but at least one could not be resolved
#   closed  - every annotated PR is CLOSED or MERGED
#   none    - the task carries no /pull/ annotation at all
# Callers keep +review on open and unknown, and may strip it on closed and none.
task_pr_review_verdict() {
    local task_json="$1"
    local pr_urls pr_url pr_state
    local saw_pr="false"
    local saw_unknown="false"

    pr_urls=$(echo "$task_json" | jq -r '.[0].annotations[]? | (.description // "") | select(test("github.com.*/pull/"))')

    while IFS= read -r pr_url; do
        [[ -z "$pr_url" ]] && continue
        saw_pr="true"
        pr_state=$(resolve_pr_state "$pr_url")
        case "$pr_state" in
            OPEN)
                echo "open"
                return 0
                ;;
            CLOSED|MERGED) ;;
            *) saw_unknown="true" ;;
        esac
    done <<<"$pr_urls"

    if [[ "$saw_pr" != "true" ]]; then
        echo "none"
    elif [[ "$saw_unknown" == "true" ]]; then
        echo "unknown"
    else
        echo "closed"
    fi

    return 0
}

# Decide whether an issue that is STILL OPEN in Linear looks closable, judged
# only by the fate of the PRs attached to it. Every issue reaching this point is
# open by construction: get_linear_issues filters Released/Canceled/Done/Ready
# for Release/Duplicate/Archived out of the feed, so the feed IS the open set.
#
# An OPEN PR is the only state that means "still going". Everything else is a
# finished PR: closed unmerged says the attempt was abandoned, merged says the
# work landed. Either way nothing is in flight, and Piotr's call is that both
# shapes are worth surfacing, since a merged PR with the issue still open is
# usually an issue nobody went back to close.
#
# Echoes exactly one verdict:
#   closable - at least one annotated PR, and not one of them still OPEN
#   live     - at least one annotated PR is OPEN
#   unknown  - none open, but at least one could not be resolved
#   none     - the task carries no /pull/ annotation at all
# Only `closable` may mark the task. Resolution rides the same memo and TTL
# cache as task_pr_review_verdict, so within one run this costs no extra call.
task_pr_closable_verdict() {
    local task_json="$1"
    local pr_urls pr_url pr_state
    local saw_finished="false"
    local saw_unknown="false"

    # SCAN the annotation text for PR urls, never take the whole annotation.
    # Only 12 of the 41 PR-bearing annotations on the live board are a bare url:
    # the other 29 carry a prefix ("pr-url:", "PR:", "log:PR created -- ") or sit
    # inside a paragraph an agent wrote. Handing that whole string to
    # `gh pr view` fails, which reads as UNKNOWN, and UNKNOWN never marks, so
    # this silently saw almost nothing. scan also picks up a second PR mentioned
    # mid-sentence, and unique keeps the same url quoted twice from costing two
    # lookups. The character classes stop at the PR number, so trailing prose or
    # punctuation is left behind.
    pr_urls=$(echo "$task_json" \
        | jq -r '[.[0].annotations[]? | (.description // "") | scan("https://github\\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/pull/[0-9]+")] | unique | .[]')

    while IFS= read -r pr_url; do
        [[ -z "$pr_url" ]] && continue
        pr_state=$(resolve_pr_state "$pr_url")
        case "$pr_state" in
            OPEN)
                echo "live"
                return 0
                ;;
            CLOSED|MERGED) saw_finished="true" ;;
            *) saw_unknown="true" ;;
        esac
    done <<<"$pr_urls"

    # Unknown outranks finished: a single unresolved PR could be the open one,
    # and marking an issue closable on a network blip is a wrong call on the board.
    if [[ "$saw_unknown" == "true" ]]; then
        echo "unknown"
    elif [[ "$saw_finished" == "true" ]]; then
        echo "closable"
    else
        echo "none"
    fi

    return 0
}

# ====================================================
# PHASE 3: TASK MANAGEMENT
# ====================================================

# Safely attempt to complete or delete a task based on its status and deletability
handle_task_completion() {
    local task_uuid="$1"
    local task_description="$2"
    local action="$3"
    
    # Validate task UUID
    if [[ -z "$task_uuid" || "$task_uuid" == "null" ]]; then
        log "WARNING: Cannot complete task - invalid task UUID: '$task_uuid'"
        return
    fi

    # Handle live tasks only. Taskwarrior 3 export calls a hidden task pending,
    # but `_get status` calls it waiting, so checking pending alone left every
    # hidden Ops Bot task open after its issue finished (ENGAI-558, 15 Dec).
    local status
    status=$(task_get_optional "$task_uuid".status) || return

    if [[ "$status" != "pending" && "$status" != "waiting" ]]; then
        return
    fi

    local is_deletable
    is_deletable=$(task_get_optional "$task_uuid".deletable) || return

    if [[ "$is_deletable" == "true" && "$action" == "delete" ]]; then
        log "Deleting task $task_uuid: $task_description"
        task rc.confirmation=no "$task_uuid" delete
    else
        log "Marking task $task_uuid as completed: $task_description"
        mark_task_completed "$task_uuid"
    fi
}

# Manage specific Project and Session settings
manage_project_settings() {
    local task_uuid="$1"
    local project_name="$2"
    local issue_number="$3"
    
    # Validate task UUID
    if [[ -z "$task_uuid" || "$task_uuid" == "null" ]]; then
        log "WARNING: Cannot manage project settings - invalid task UUID: '$task_uuid'"
        return
    fi

    # Handle project setting
    if [[ -n "$project_name" ]] && [[ "$project_name" != "null" ]]; then
        # Convert to lowercase, replace spaces with single hyphen, then remove duplicate hyphens
        local formatted_project
        formatted_project=$(echo "$project_name" | tr '[:upper:]' '[:lower:]' | tr ' ' '-' | sed 's/-\+/-/g')
        task rc.confirmation=no modify "$task_uuid" project:"$formatted_project"

        if echo "$formatted_project" | grep -qi 'vclustercloud-maintenance'; then
            task rc.confirmation=no modify "$task_uuid" repo:hosted-platform
        elif echo "$formatted_project" | grep -qi 'loft.rocks'; then
            task rc.confirmation=no modify "$task_uuid" repo:loft-prod
        elif echo "$formatted_project" | grep -qi 'vnode'; then
            task rc.confirmation=no modify "$task_uuid" repo:vnode-docs
        fi
    else
        # Use team prefix config for project assignment
        local prefix
        for prefix in "${!TEAM_PREFIX_PROJECT[@]}"; do
            if [[ "$issue_number" == "${prefix}-"* ]]; then
                task rc.confirmation=no modify "$task_uuid" project:"${TEAM_PREFIX_PROJECT[$prefix]}"
                break
            fi
        done
    fi

    # Set repo based on team prefix config
    local prefix
    for prefix in "${!TEAM_PREFIX_REPO[@]}"; do
        if [[ "$issue_number" == "${prefix}-"* ]]; then
            local mapped_repo=${TEAM_PREFIX_REPO[$prefix]##*/}
            task rc.confirmation=no modify "$task_uuid" repo:"${mapped_repo:-no-repo}"
            break
        fi
    done
}

# Update the dedicated report markers in one write.
update_linear_triage_marker() {
    local task_uuid="$1" row="$2" is_triage="$3" team="$4"
    local -a changes=()
    if [[ "$is_triage" == true ]]; then
        jq -e '(.tags // []) | index("linear_triage") != null' <<<"$row" >/dev/null || changes+=(+linear_triage)
        if [[ -n "$team" ]] && ! jq -e --arg team "$team" '.linear_team == $team' <<<"$row" >/dev/null; then
            changes+=("linear_team:$team")
        fi
        if jq -e '(.tags // []) | index("fresh") != null' <<<"$row" >/dev/null; then
            changes+=(-fresh)
        fi
        if jq -e '(.tags // []) | index("updated") != null' <<<"$row" >/dev/null; then
            changes+=(-updated)
        fi
    elif jq -e '(.tags // []) | index("linear_triage") != null' <<<"$row" >/dev/null; then
        changes+=(-linear_triage)
    fi
    if ((${#changes[@]})); then
        task rc.confirmation=no modify "$task_uuid" "${changes[@]}"
    fi
}

# Keep the Triage view's columns in step with Linear: the full title, who
# filed the issue, when, and its labels. Writes only the fields that differ, so
# a steady feed costs no Taskwarrior write.
update_linear_triage_details() {
    local task_uuid="$1" issue_line="$2" title="$3" row
    local -a changes=()
    row=$(sync_task_export "$task_uuid" | jq -c '.[0] // {}') || return
    mapfile -t changes < <(jq -rn --argjson row "$row" --argjson issue "$issue_line" --arg title "$title" '
        {linear_title: $title,
         linear_requester: ($issue.requester // ""),
         linear_created: (($issue.created_at // "") | sub("\\.[0-9]+Z$"; "Z") | gsub("[-:]"; "")),
         linear_labels: ($issue.labels // "")}
        | to_entries[] | select(($row[.key] // "") != .value) | "\(.key):\(.value)"') || return
    if ((${#changes[@]})); then
        task rc.confirmation=no modify "$task_uuid" "${changes[@]}"
    fi
}

# Update task tags and priority based on Linear issue status
update_task_status() {
    local task_uuid="$1"
    local issue_status="$2"
    local issue_priority="$3"
    local is_triage="${4:-}" team="${5:-}"
    
    # Validate task UUID
    if [[ -z "$task_uuid" || "$task_uuid" == "null" ]]; then
        log "WARNING: Cannot update task status - invalid task UUID: '$task_uuid'"
        return
    fi
    
    # Check if task has +backlog or +review tags using task export JSON
    local task_json
    local has_backlog="false"
    local has_review="false"
    local has_fresh="false"

    # Use task export JSON for this specific task
    task_json=$(sync_task_export "$task_uuid") || return
    if [[ -z "$is_triage" ]]; then
        is_triage=false
        [[ "$issue_status" == Triage ]] && is_triage=true
    fi
    update_linear_triage_marker "$task_uuid" "$(jq -c '.[0] // {}' <<<"$task_json")" "$is_triage" "$team" || return

    # Check for special tags
    if [[ -n "$task_json" ]]; then
        has_backlog=$(echo "$task_json" | jq -r '.[0].tags | if . then contains(["backlog"]) else false end')
        has_review=$(echo "$task_json" | jq -r '.[0].tags | if . then contains(["review"]) else false end')
        has_fresh=$(echo "$task_json" | jq -r '.[0].tags | if . then contains(["fresh"]) else false end')
        log "Special tag check: has_backlog=$has_backlog, has_review=$has_review, has_fresh=$has_fresh"
    fi

    # Always sync status from Linear - Linear is the source of truth
    # No special handling for +backlog tag - it should be synced like other tags
    # Removed the special backlog handling - now syncing all statuses
    
    # Normal status sync logic from Linear
    if [[ "$issue_status" =~ [Bb]acklog || "$issue_status" == "Idea" ]]; then
        log "Issue status is Backlog/Idea, adding +backlog tag, removing +next and +hold tags"
        task rc.confirmation=no modify "$task_uuid" +backlog -next -hold
    elif [[ "$issue_status" == "Todo" || "$issue_status" == "In Progress" || "$issue_status" == "Investigating" ]]; then
        log "Issue status is Todo/In Progress/Investigating, removing +backlog and +hold tags"
        task rc.confirmation=no modify "$task_uuid" -backlog -hold
        # Remove fresh tag only when actual work starts (In Progress/Investigating), not Todo
        if [[ "$has_fresh" == "true" && "$issue_status" != "Todo" ]]; then
            log "Work has started (status=$issue_status), removing +fresh tag"
            task rc.confirmation=no modify "$task_uuid" -fresh
        fi
    elif [[ "$issue_status" == "In Review" ]]; then
        log "Issue status is In Review, adding +review tag and removing +backlog and +hold tags"
        task rc.confirmation=no modify "$task_uuid" +review -backlog -hold
        # Remove fresh tag when in review
        if [[ "$has_fresh" == "true" ]]; then
            log "Issue is in review, removing +fresh tag"
            task rc.confirmation=no modify "$task_uuid" -fresh
        fi
    elif [[ "$issue_status" == "Parked" ]]; then
        log "Issue status is Parked, adding +backlog and +hold tags"
        task rc.confirmation=no modify "$task_uuid" +backlog +hold
    fi
    
    # +triage requests manual agent triage. Remove the legacy sync tag without
    # touching +triaged, which records a previous triage pass.
    local has_triage=$(echo "$task_json" | jq -r '.[0].tags | if . then (index("triage") != null) else false end')
    if [[ "$has_triage" == "true" ]]; then
        log "Removing legacy +triage tag from Linear task"
        task rc.confirmation=no modify "$task_uuid" -triage
    fi
    
    # Update priority based on Linear priority (only for non-backlog/review tasks)
    if [[ -n "$issue_priority" && ("$issue_priority" == "1" || "$issue_priority" == "2") ]]; then
        # Check current priority
        local current_priority
        current_priority=$(sync_task_field "$task_uuid" priority) || return
        if [[ "$current_priority" != "H" ]]; then
            log "Setting priority:H for High/Urgent Linear issue (priority=$issue_priority)"
            task rc.confirmation=no modify "$task_uuid" priority:H
        fi
    elif [[ -n "$issue_priority" && "$issue_priority" != "1" && "$issue_priority" != "2" ]]; then
        # Remove high priority if Linear priority changed
        local current_priority
        current_priority=$(sync_task_field "$task_uuid" priority) || return
        if [[ "$current_priority" == "H" ]]; then
            log "Removing priority:H as Linear priority changed (priority=$issue_priority)"
            task rc.confirmation=no modify "$task_uuid" priority:
        fi
    fi
    
    # Check if the +review tag should be removed based on current Linear status.
    # +review has TWO meanings that must both be honored:
    #   1. Linear status == "In Review"  (set in the branch above), and
    #   2. the task has an attached GitHub PR that is still OPEN.
    # Piotr's reports surface +review but hide +pr tasks via -pr, so +review
    # is the glanceable "this task has an open PR" signal. A
    # Todo/In-Progress task with an open PR must therefore KEEP +review.
    # The mere presence of a /pull/ annotation is NOT enough: the annotation, like
    # the Linear attachment it mirrors, outlives the PR, so a closed PR used to
    # hold +review forever and hide live ownerless work from dispatch. Ask GitHub.
    # Net invariant: +review present iff (status == In Review) OR (open PR).
    if [[ "$has_review" == "true" && "$issue_status" != "In Review" ]]; then
        local pr_verdict
        pr_verdict=$(task_pr_review_verdict "$task_json")
        case "$pr_verdict" in
            open)
                log "Task has +review and status is '$issue_status' but an OPEN PR is attached - keeping +review (PR-glance signal)"
                ;;
            unknown)
                # Fail safe: a network blip must not strip the tag and let live
                # work be dispatched a second time.
                log "Task has +review and status is '$issue_status' but PR state is unresolved - keeping +review (fail-safe)"
                ;;
            *)
                log "Task has +review tag but Linear status is '$issue_status' and no open PR (verdict=$pr_verdict) - removing +review tag"
                task rc.confirmation=no modify "$task_uuid" -review

                # Re-run the status update logic now that review tag is removed
                if [[ -v sync_stage_snapshot ]]; then
                    # The review removal hook can change status tags. Reapply
                    # the Linear status without reading an intermediate row.
                    if [[ "$issue_status" =~ [Bb]acklog || "$issue_status" == Idea ]]; then
                        task rc.confirmation=no modify "$task_uuid" +backlog -next -hold || return
                    elif [[ "$issue_status" == Todo || "$issue_status" == "In Progress" || "$issue_status" == Investigating ]]; then
                        task rc.confirmation=no modify "$task_uuid" -backlog -hold || return
                        if [[ "$issue_status" != Todo ]]; then task rc.confirmation=no modify "$task_uuid" -fresh || return; fi
                    elif [[ "$issue_status" == Parked ]]; then
                        task rc.confirmation=no modify "$task_uuid" +backlog +hold || return
                    fi
                else
                    update_task_status "$task_uuid" "$issue_status" "$issue_priority"
                fi
                ;;
        esac
    fi
}

# ====================================================
# PHASE 4: SYNCHRONIZATION OPERATIONS
# ====================================================

# Mirror a Linear-attached GitHub PR onto a task as an annotation, idempotently.
# Linear stores PRs as issue attachments (the same source linear.get-prs reads),
# but get_linear_issues historically never requested that connection, so a PR
# attached in Linear never landed on the task. We ride the annotation channel the
# +wt worktree hook already scans for /pull/ URLs (on-modify-worktree-linear-pr-
# handler.py), rather than a github_pr UDA: an undefined UDA would be mis-parsed
# into the task description. Re-running the sync must never duplicate the
# annotation, so skip when the exact URL is already present. Exact-match via
# jq index (not substring) avoids the +triage/+triaged style collision.
#
# The annotation is unconditional history: it records that a PR existed and the
# +wt hook still needs it. The +review tag is not, and is gated on the PR being
# OPEN right now (see resolve_pr_state). Takes the Linear status as a third
# argument because "In Review" grants +review independently of any PR.
attach_pr_link() {
    local task_uuid="$1"
    local pr_url="$2"
    local issue_status="$3"

    [[ -z "$pr_url" || "$pr_url" == "null" ]] && return 0
    [[ -z "$task_uuid" || "$task_uuid" == "null" ]] && return 0

    # Read the task once; drive both the +review glance-tag and the annotation.
    local task_json
    task_json=$(sync_task_export "$task_uuid") || return

    # The +review glance-tag tracks the PR's LIVE state, never the mere existence
    # of a Linear attachment. Piotr's reports surface +review while hiding
    # +pr tasks via -pr, so +review (NOT +pr) is the correct "this
    # task has an open PR" signal; stamping +pr here would hide the task from
    # report.current/backlog/byrepo/byproject. Idempotent via jq index (exact
    # element, not contains which is substring in jq). Checked independently of
    # the annotation below so an already-synced task that carries the PR
    # annotation but predates this gets +review backfilled on the next sync.
    # update_task_status resolves the same live state, so the two agree.
    local has_review_tag pr_live_state
    has_review_tag=$(echo "$task_json" | jq -r '.[0].tags | if . then (index("review") != null) else false end')
    pr_live_state=$(resolve_pr_state "$pr_url")

    case "$pr_live_state" in
        OPEN)
            if [[ "$has_review_tag" != "true" ]]; then
                log "Adding +review tag (PR is OPEN, glanceable signal): $pr_url"
                task rc.confirmation=no modify "$task_uuid" +review
            fi
            ;;
        CLOSED|MERGED)
            # Linear status "In Review" is an independent signal for +review and
            # must keep working even when the PR behind it is dead.
            if [[ "$issue_status" == "In Review" ]]; then
                log "PR is $pr_live_state but Linear status is In Review - keeping +review: $pr_url"
            elif [[ "$has_review_tag" == "true" ]]; then
                # $pr_url is Linear's FIRST PR attachment (get_linear_issues takes
                # .[0]), but a task routinely carries several PRs. Judging the tag
                # on this one alone strips +review off a task whose OTHER PR is
                # still open, which is exactly what update_task_status decided to
                # keep three lines earlier in the same run. Ask the task's own
                # annotations before stripping; `unknown` keeps the tag for the
                # same fail-safe reason update_task_status keeps it.
                local sibling_verdict
                sibling_verdict=$(task_pr_review_verdict "$task_json")
                if [[ "$sibling_verdict" == "open" || "$sibling_verdict" == "unknown" ]]; then
                    log "PR is $pr_live_state but another PR on this task is $sibling_verdict - keeping +review: $pr_url"
                else
                    log "Removing +review tag (PR is $pr_live_state, Linear status is '$issue_status'): $pr_url"
                    task rc.confirmation=no modify "$task_uuid" -review
                fi
            else
                log "Not adding +review (PR is $pr_live_state, Linear status is '$issue_status'): $pr_url"
            fi
            ;;
        *)
            # Fail safe on an unresolved state: touch nothing.
            log "PR state unresolved - leaving +review as-is: $pr_url"
            ;;
    esac

    # Mirror the PR URL as an annotation (the channel the +wt worktree hook
    # scans for /pull/ URLs). Idempotent: skip when the exact URL is already
    # present. Exact-match via jq index (not substring) avoids collisions.
    local has_pr
    has_pr=$(echo "$task_json" \
        | jq -r --arg u "$pr_url" '.[0].annotations // [] | map(.description) | index($u) != null')
    if [[ "$has_pr" == "true" ]]; then
        return 0
    fi

    log "Attaching PR link annotation: $pr_url"
    annotate_task "$task_uuid" "$pr_url" || return
    sync_note_annotation "$task_uuid" "$pr_url"
}

# Reduce a url to the part that identifies it across re-fetches: everything
# before the query string and the fragment. Linear hands the SAME Slack thread
# back with its query parameters in either order (both ?cid=..&thread_ts=.. and
# ?thread_ts=..&cid=.. are live on the board right now), so an exact-string
# comparison would read a parameter reshuffle as a brand-new link and annotate
# the same thread again on some later sync. The path alone
# (/archives/<CHANNEL>/p<TIMESTAMP>) already pins a Slack message uniquely, and
# the same rule is correct for the other link kinds.
link_identity() {
    local url="$1"
    # Cut the trailing " # #channel" comment FIRST. Annotations carry the
    # channel name after the url for readability, and it must not become part
    # of the link's identity, or renaming a Slack channel would look like a new
    # link and annotate the thread twice.
    url="${url%%[[:space:]]*}"
    url="${url%%#*}"
    url="${url%%\?*}"
    echo "$url"
}

# Mirror Linear attachment links onto a task as taskopen-labelled annotations.
#
# Written as "<label>: <url>" WITH the space, because that space is what makes
# taskopen see a label at all: its annotation grammar is `(?:(\S+):\s+)?(.*)`,
# so the older space-less "PR:https://..." form parses as one anonymous blob and
# every action has to re-match the raw text. With a real label, .taskopenrc can
# select on labelregex and `taskopen slack` can alias straight to one action
# instead of printing every annotation on the task as a numbered choice.
#
# Add-only and idempotent. A link already present under ANY prefix is skipped,
# matched on link_identity rather than the literal string, so re-running the
# 30-minute sync never grows the list.
attach_link_annotations() {
    local task_uuid="$1"
    local label="$2"
    local urls="$3"

    [[ -z "$task_uuid" || "$task_uuid" == "null" ]] && return 0
    [[ -z "$urls" ]] && return 0

    local task_json
    task_json=$(sync_task_export "$task_uuid") || return
    [[ -z "$task_json" ]] && return 0

    # Every url already annotated on this task, whatever prefix or prose wraps
    # it, reduced to its identity. scan (not the whole annotation) because these
    # links share the annotation channel with agent-written sentences.
    local existing_ids=""
    local seen_url
    while IFS= read -r seen_url; do
        [[ -z "$seen_url" ]] && continue
        existing_ids+="$(link_identity "$seen_url")"$'\n'
    done < <(echo "$task_json" \
        | jq -r '[.[0].annotations[]? | (.description // "") | scan("https?://[^[:space:]]+")] | unique | .[]')

    local attached=0
    local skipped=0
    local url identity
    while IFS= read -r url; do
        [[ -z "$url" || "$url" == "null" ]] && continue
        identity=$(link_identity "$url")

        # Already on the task (this run or an earlier one): never re-annotate.
        if grep -Fxq -- "$identity" <<<"$existing_ids"; then
            continue
        fi

        # Cap counts only links we would actually ADD, so a task that already
        # carries three Slack threads does not report a phantom overflow.
        if (( attached >= LINK_ANNOTATION_CAP )); then
            skipped=$((skipped + 1))
            continue
        fi

        log "Attaching $label link annotation: $url"
        annotate_task "$task_uuid" "$label: $url" || return
        sync_note_annotation "$task_uuid" "$label: $url" || return
        existing_ids+="$identity"$'\n'
        attached=$((attached + 1))
    done <<<"$urls"

    # Never truncate silently: a capped run must say what it left behind and how
    # to see the rest, or the short list reads as "that was everything".
    if (( skipped > 0 )); then
        log "WARNING: $skipped further $label link(s) not annotated (cap LINK_ANNOTATION_CAP=$LINK_ANNOTATION_CAP); open the Linear issue for the full set, or raise the cap to mirror more"
    fi

    return 0
}

# Mark an open Linear issue with no PR still in flight as a close candidate,
# with +issue_ready.
#
# Both finished states count, merged as well as closed unmerged. See
# task_pr_closable_verdict for the reasoning: OPEN is the only state that means
# work is still going.
#
# Linear never closes an issue when its PR closes or merges, and it never drops
# the attachment either, so a finished attempt leaves the issue sitting open
# with nothing behind it. Those are the issues Piotr wants to spot at a glance
# and close in a batch, so the sync stamps them on the 30-minute run instead of
# leaving him to open each PR by hand.
#
# `task +issue_ready status:pending` lists exactly the issues marked here.
#
# Add-only and idempotent. The tag survives a PR being reopened, which is rare
# and visible, whereas a sync that also stripped it could undo a tag Piotr
# set by hand, the same fight the +fresh backfill lost before.
mark_closable_issue() {
    local task_uuid="$1"
    local issue_status="$2"

    [[ -z "$task_uuid" || "$task_uuid" == "null" ]] && return 0

    # Held statuses are never closable, whatever happened to the PR. A backlog,
    # idea or parked issue is deliberately not being worked on, so its PR being
    # closed is the expected consequence of parking it, not evidence the issue
    # died. DEVOPS-1117 proved this on the first live run: loft-prod#544 was
    # closed unmerged, but the issue is in Backlog on purpose and is still real
    # work. Only an issue someone is supposedly acting on (Todo, In Progress,
    # Investigating, In Review) is contradicted by having no live PR left.
    if [[ "$issue_status" =~ [Bb]acklog || "$issue_status" == "Idea" || "$issue_status" == "Parked" ]]; then
        return 0
    fi

    local task_json verdict has_marker
    task_json=$(sync_task_export "$task_uuid") || return
    [[ -z "$task_json" ]] && return 0

    verdict=$(task_pr_closable_verdict "$task_json")
    if [[ "$verdict" != "closable" ]]; then
        return 0
    fi

    # Exact match via jq index, never contains: contains is substring in jq and
    # would fire on any future tag with "issue_ready" inside it.
    has_marker=$(echo "$task_json" | jq -r '.[0].tags | if . then (index("issue_ready") != null) else false end')
    if [[ "$has_marker" == "true" ]]; then
        return 0
    fi

    log "Issue is open but no attached PR is still open - adding +issue_ready (likely closable)"
    task rc.confirmation=no modify "$task_uuid" +issue_ready
}

# Create a new task for an issue and annotate it
create_and_annotate_task() {
    local issue_description="$1"
    local issue_repo_name="$2"
    local issue_url="$3"
    local issue_number="$4"
    local project_name="$5"
    local issue_status="$6"
    local issue_due_date="$7"
    local issue_priority="$8"
    local cycle_number="$9"
    local issue_updated_at="${10}"
    local issue_pr_url="${11}"
    local issue_slack_urls="${12}"
    local issue_link_urls="${13}"
    local full_title="${14:-$issue_description}"
    local is_triage="${15:-false}" team="${16:-}" is_opsbot="${17:-false}"

    log "Creating new task for issue: $issue_description"
    
    # Determine if fresh tag should be added based on status
    # Fresh tag should be added for statuses where work hasn't started yet.
    # Ops Bot's work is not Piotr's to triage, so it never starts fresh.
    local fresh_tag=""
    if [[ "$is_triage" != true && "$is_opsbot" != true && ! "$issue_status" =~ ^(In\ Progress|Investigating|In\ Review)$ ]]; then
        fresh_tag="+fresh"
    fi
    
    local task_uuid
    # Don't add +linear tag - it's redundant with linear_issue_id field
    local tag_args=()
    [[ "$issue_repo_name" != "linear" ]] && tag_args+=("+$issue_repo_name")
    [[ -n "$fresh_tag" ]] && tag_args+=("$fresh_tag")
    if [[ "$is_triage" == true ]]; then
        tag_args+=(+linear_triage "linear_team:$team")
    fi
    # Created hidden, so a delegated issue never reaches Piotr's board.
    [[ "$is_opsbot" == true ]] && tag_args+=(+opsbot wait:2099-01-01 "linear_status:$issue_status")
    [[ "${SELECTED_SYNC:-0}" == 1 ]] && tag_args+=("+work")
    task_uuid=$(create_task "$issue_description" "${tag_args[@]}" "project:$project_name" "linear_issue_id:$issue_number")
    
    if [[ -n "$task_uuid" ]]; then
        annotate_task "$task_uuid" "$issue_url"
        (( ${#full_title} > 60 )) && annotate_task "$task_uuid" "linear-title: $full_title"
        if [[ "${sync_stage:-}" == identity ]]; then
            manage_project_settings "$task_uuid" "$project_name" "$issue_number" || return
            SYNC_CREATED_UUID="$task_uuid"
            return 0
        fi
        attach_pr_link "$task_uuid" "$issue_pr_url" "$issue_status" || return
        attach_link_annotations "$task_uuid" "slack" "$issue_slack_urls" || return
        attach_link_annotations "$task_uuid" "link" "$issue_link_urls" || return
        log "Task created and annotated for: $issue_description"
        # Keep the default until the issue's repository is known. The hook can
        # derive a repository from the Linear ID when the value is no-repo.
        
        # Manage project settings
        manage_project_settings "$task_uuid" "$project_name" "$issue_number"
        
        # Check task for special tags right after creation
        # This handles cases where tags might have been added via hooks
        update_task_status "$task_uuid" "$issue_status" "$issue_priority" "$is_triage" "$team" || return

        # An issue can arrive with its PR already finished (merged or abandoned
        # before the issue was ever assigned), so judge closability on creation
        # too.
        if [[ "$is_triage" != true ]]; then
            mark_closable_issue "$task_uuid" "$issue_status" || return
        fi
        
        # Set due date if present
        if [[ -n "$issue_due_date" && "$issue_due_date" != "null" ]]; then
            log "Setting due date to: $issue_due_date"
            task rc.confirmation=no modify "$task_uuid" due:"$issue_due_date"
        fi
        
        # Set priority:H for High or Urgent Linear issues
        if [[ -n "$issue_priority" && ("$issue_priority" == "1" || "$issue_priority" == "2") ]]; then
            log "Setting priority:H for High/Urgent Linear issue (priority=$issue_priority)"
            task rc.confirmation=no modify "$task_uuid" priority:H
        fi

        # Set cycle UDA if cycle number exists
        if [[ -n "$cycle_number" && "$cycle_number" != "null" ]]; then
            log "Setting cycle:$cycle_number"
            task rc.confirmation=no modify "$task_uuid" cycle:"$cycle_number"
        fi

        # Seed the new_activity watermark with the current Linear updatedAt.
        # No +updated tag: this is the initial baseline, not a re-surface signal.
        if [[ -n "$issue_updated_at" && "$issue_updated_at" != "null" ]]; then
            log "Seeding new_activity watermark to $issue_updated_at"
            task rc.confirmation=no modify "$task_uuid" new_activity:"$issue_updated_at"
        fi
    else
        log "Error: Failed to create task for: $issue_description" >&2
        return 1
    fi
}

# Newly created Linear tasks are queued for prep after the full sync succeeds.
# Queueing is durable so a concurrent sync never loses IDs when the prep runner
# lock is held. The next successful trigger drains the pending queue.
queue_issue_prep_ids() {
    local issue_ids="$1"
    local launch="${2:-yes}"
    local state_dir="${ISSUE_PREP_SYNC_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/gordon/issue-prep-sync}"
    local queue_file="$state_dir/pending-issue-ids"
    local queue_lock="$state_dir/queue.lock"
    local log_file="$state_dir/worker.log"
    local issue_id
    mkdir -p "$state_dir" || { log "WARN: cannot create prep state directory $state_dir"; return 1; }

    {
        flock -x 9 || return 1
        if [[ -n "$issue_ids" ]]; then
            while IFS= read -r issue_id; do
                [[ -n "$issue_id" ]] && printf '%s\n' "$issue_id" >> "$queue_file"
            done <<< "$issue_ids"
            sort -u "$queue_file" -o "$queue_file"
        fi
    } 9>"$queue_lock" || return 1

    [[ "$launch" == yes ]] || return 0
    [[ -s "$queue_file" ]] || compgen -G "$state_dir/snapshot.*" >/dev/null || return 0

    if [[ "${ISSUE_PREP_SYNC_TEST_NO_LAUNCH:-0}" == 1 ]]; then
        log "Issue prep IDs queued for test: $queue_file"
        return 0
    fi
    log "Queueing detached issue prep worker"
    nohup env AGENT_LAUNCH=1 CODEX_HOME="$HOME/.codex-work" ISSUE_PREP_SYNC_WORKER=1 \
        ISSUE_PREP_SYNC_STATE_DIR="$state_dir" ISSUE_PREP_BATCH_SCRIPT="${ISSUE_PREP_BATCH_SCRIPT:-$HOME/.claude/scripts/__issue_prep_batch.py}" \
        ISSUE_PREP_PYTHON="${ISSUE_PREP_PYTHON:-python3}" "$BASH" "${BASH_SOURCE[0]}" \
        >>"$log_file" 2>&1 </dev/null 7>&- &
}

run_issue_prep_sync_worker() {
    local state_dir="${ISSUE_PREP_SYNC_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/gordon/issue-prep-sync}"
    local queue_file="$state_dir/pending-issue-ids"
    local queue_lock="$state_dir/queue.lock"
    local runner_lock="$state_dir/runner.lock"
    local snapshot output
    local batch_script="${ISSUE_PREP_BATCH_SCRIPT:-$HOME/.claude/scripts/__issue_prep_batch.py}"
    local python="${ISSUE_PREP_PYTHON:-python3}"

    exec 8>"$runner_lock"
    flock -n 8 || { log "Prep worker already running; queued IDs remain pending"; return 0; }
    {
        flock -x 9 || return 1
        local abandoned_snapshot
        for abandoned_snapshot in "$state_dir"/snapshot.*; do
            [[ -f "$abandoned_snapshot" ]] || continue
            cat "$abandoned_snapshot" >> "$queue_file"
            rm -f "$abandoned_snapshot"
        done
        if [[ -s "$queue_file" ]]; then
            sort -u "$queue_file" -o "$queue_file"
        fi
    } 9>"$queue_lock" || return 1

    while :; do
        snapshot="$state_dir/snapshot.$$"
        output="$state_dir/result.$$"
        {
            flock -x 9 || return 1
            [[ -s "$queue_file" ]] || break
            mv "$queue_file" "$snapshot"
        } 9>"$queue_lock" || return 1

        if "$python" "$batch_script" prepare --issues-file "$snapshot" --output "$output"; then
            log "Issue prep completed for $(wc -l < "$snapshot" | tr -d ' ') queued issue(s)"
            rm -f "$snapshot" "$output"
        else
            local failed_ids retry_ids="" issue_id retry_file="$state_dir/retried-issue-ids"
            local failure_copy="$state_dir/failed-batch-$(date +%Y%m%dT%H%M%S%N)-$$.json"
            failed_ids=$(python3 - "$output" "$snapshot" <<'PY'
import json
import pathlib
import sys

output_path, issues_path = map(pathlib.Path, sys.argv[1:])
issues = {line.strip().upper() for line in issues_path.read_text().splitlines() if line.strip()}
failed = set(issues)
try:
    summary = json.loads(output_path.read_text())
    failed = {str(item.get("issue", "")).upper() for item in summary.get("results", [])
              if item.get("status") in {"failed", "failed_refresh_cleared"}}
    failed.update(str(item).upper() for item in summary.get("unmatched_issue_ids", []))
except (OSError, json.JSONDecodeError, AttributeError, TypeError):
    pass
print("\n".join(sorted(issues & failed)))
PY
)
            if [[ -f "$output" ]]; then
                cp "$output" "$failure_copy"
            else
                printf '{"error":"prep batch exited without a result file","issues_file":"%s"}\n' "$snapshot" > "$failure_copy"
            fi
            while IFS= read -r issue_id; do
                [[ -n "$issue_id" ]] || continue
                if grep -Fqx "$issue_id" "$retry_file" 2>/dev/null; then
                    log "Issue prep retry exhausted for $issue_id; failure evidence: $failure_copy"
                else
                    printf '%s\n' "$issue_id" >> "$retry_file"
                    retry_ids+="$issue_id"$'\n'
                fi
            done <<< "$failed_ids"
            log "WARN: issue prep batch failed; one later-sync retry queued for $(printf '%s' "$retry_ids" | sed '/^$/d' | paste -sd, -)"
            {
                flock -x 9 || return 1
                if [[ -n "$retry_ids" ]]; then
                    printf '%s' "$retry_ids" >> "$queue_file"
                    sort -u "$queue_file" -o "$queue_file"
                fi
            } 9>"$queue_lock"
            rm -f "$snapshot" "$output"
            return 1
        fi
    done
}

# Keep a delegated task off Piotr's board without losing its notes: +opsbot and
# a far wait. Restore only a wait this sync installed when delegation ends.
sync_opsbot_wait() {
    local uuid="$1" delegate="$2" row
    [[ -n "$uuid" && "$uuid" != null ]] || return 0
    row=$(sync_task_export "$uuid") || return 1
    row=$(jq -ce 'if length == 1 then .[0] else error("expected one task") end' <<<"$row") || return 1
    if [[ "$delegate" == "$LINEAR_OPSBOT_ID" ]]; then
        # Taskwarrior 3 exports a hidden task as pending with a future wait, so
        # status alone cannot tell a hidden task from one still to hide. A
        # repeat mod changed nothing yet cost __tw.sh 10 to 50 s per task per run.
        if jq -e '.status == "pending" and ((((.tags // []) | index("opsbot")) == null) or ((.wait // "") == ""))' <<<"$row" >/dev/null; then
            "${LINEAR_SYNC_TW:-$HOME/.claude/scripts/__tw.sh}" mod "$uuid" +opsbot wait:2099-01-01 || return 1
        fi
    elif jq -e '(.tags // []) | index("opsbot") != null' <<<"$row" >/dev/null; then
        "${LINEAR_SYNC_TW:-$HOME/.claude/scripts/__tw.sh}" mod "$uuid" -opsbot wait: || return 1
    fi
}

# Synchronize a single issue with Taskwarrior
sync_to_taskwarrior() {
    local issue_line="$1"
    local full_title is_triage triage_queue team
    local issue_id issue_description issue_repo_name issue_url task_uuid issue_number project_name issue_status issue_due_date issue_priority cycle_number issue_updated_at last_actor_id last_actor_at pr_url slack_urls link_urls

    issue_id=$(echo "$issue_line" | jq -r '.id')
    issue_description=$(echo "$issue_line" | jq -r '.description')
    full_title="$issue_description"
    issue_description=$(sanitize_description "$issue_description")
    issue_description=$(shorten_linear_title "$issue_description")
    issue_repo_name=$(echo "$issue_line" | jq -r '.repository' | awk -F/ '{print $NF}')
    issue_url=$(echo "$issue_line" | jq -r '.html_url')
    issue_number=$(echo "$issue_line" | jq -r '.issue_id')
    project_name=$(echo "$issue_line" | jq -r '.project')
    issue_status=$(echo "$issue_line" | jq -r '.status')
    is_triage=$(jq -r 'if has("is_triage") then .is_triage else .status == "Triage" end' <<<"$issue_line")
    triage_queue=$(jq -r '.triage_queue // false' <<<"$issue_line")
    team=$(jq -r '.team // (.issue_id | split("-") | first)' <<<"$issue_line")
    issue_due_date=$(echo "$issue_line" | jq -r '.due_date // empty')
    issue_priority=$(echo "$issue_line" | jq -r '.priority // empty')
    cycle_number=$(echo "$issue_line" | jq -r '.cycle_number // empty')
    # Strip fractional seconds (.NNN) but keep the trailing Z. TaskWarrior's
    # date parser ignores the Z when a fraction is present and stores the
    # wall-clock as LOCAL time, shifting the watermark by the UTC offset (e.g.
    # -2h in Europe/Berlin) so every already-triaged issue compares "newer" and
    # is perpetually re-flagged +updated. Writing the second-precision UTC form
    # makes TaskWarrior store the correct instant. This single point feeds all
    # three write sites (new-task seed, silent-seed, bump).
    issue_updated_at=$(echo "$issue_line" | jq -r '.updated_at // empty' | sed -E 's/\.[0-9]+Z$/Z/')
    # Who moved the issue last, and when: the newer of its newest history entry
    # and its newest comment. Both empty when Linear exposes neither (bot and
    # integration writes carry a botActor and no user), which the watermark rule
    # below reads as "unknown", not as "someone else".
    #
    # Those two connections come from `first: 1`, NOT `last: 1`. Linear orders
    # them newest first, so `last: 1` hands back the OLDEST entry on the issue.
    # Read as the newest it is silently wrong: on DEVOPS-1358 it returned an
    # 11:48:38 write by us for a bump made at 11:50:14 by a workflow bot.
    last_actor_id=$(echo "$issue_line" | jq -r '.last_actor_id // empty')
    last_actor_at=$(echo "$issue_line" | jq -r '.last_actor_at // empty')
    # First github.com/.../pull/ URL among the Linear issue's attachments, if any.
    pr_url=$(echo "$issue_line" | jq -r '.pr_url // empty')
    # Slack thread permalinks and other reference links, newline separated.
    # Newline rather than space because IFS is $'\n\t' in this file, so a
    # space-joined list would arrive at the callee as one unsplittable token.
    slack_urls=$(echo "$issue_line" | jq -r '(.slack_urls // []) | .[]')
    link_urls=$(echo "$issue_line" | jq -r '(.link_urls // []) | .[]')
    # Every stage needs this: Ops Bot's tasks skip prep, +fresh, +updated and
    # Linear writes, and carry the Linear status for the opsbot report.
    local is_opsbot
    is_opsbot=$(jq -r --arg bot "$LINEAR_OPSBOT_ID" '.delegate_id == $bot' <<<"$issue_line")

    if [[ -z "${sync_stage:-}" || "$sync_stage" == identity ]]; then
        log "Processing Issue ID: $issue_id, Description: $issue_description"
    fi

    if [[ -z "${sync_stage:-}" || "$sync_stage" == identity ]]; then
        # UUID annotations survive Linear team moves. Older tasks have only the
        # identifier, so consult Linear's former identifiers before matching titles.
        local existing_task_uuid="" previous_id matches uuid_marker uuid_match
        uuid_marker="linear uuid: $issue_id"
        if [[ -n "${SELECTED_NATIVE_UUID:-}" ]]; then
            existing_task_uuid="$SELECTED_NATIVE_UUID"
        elif [[ "${SELECTED_SYNC:-0}" != 1 && -n "$issue_number" ]]; then
            if [[ -v sync_live_snapshot ]]; then
                # Taskwarrior's unmodified string filter is a substring match.
                existing_task_uuid=$(jq -r --arg id "$issue_number" '[.[] | select((.linear_issue_id // "") | contains($id))][0].uuid // empty' <<<"$sync_live_snapshot") || return 1
            else
                local identifier_export
                identifier_export=$(task "linear_issue_id:$issue_number" "${TASK_LIVE_FILTER[@]}" export) || return
                existing_task_uuid=$(jq -r '.[0].uuid // empty' <<<"$identifier_export" 2>/dev/null || echo "")
            fi
        fi

        if [[ "${SELECTED_SYNC:-0}" != 1 && "$issue_id" =~ ^[0-9a-fA-F-]{36}$ ]]; then
            local uuid_export uuid_status
            if [[ -v sync_live_snapshot ]]; then
                # The description fallback includes unlinked +github tasks, but
                # UUID identity matching has always covered linked tasks only.
                uuid_export=$(jq -c '[.[] | select((.linear_issue_id // "") != "")]' <<<"$sync_live_snapshot") || return 1
            elif uuid_export=$(task 'linear_issue_id.any:' "${TASK_LIVE_FILTER[@]}" export); then
                :
            else
                uuid_status=$?
                log "Task export failed for $issue_number (exit status $uuid_status)"
                return 1
            fi
            if [[ -z "$uuid_export" ]]; then
                log "Empty task export for $issue_number"
                return 1
            fi
            if uuid_match=$(jq -r --arg marker "$uuid_marker" '[.[] | select(any(.annotations[]?; .description == $marker)) | .uuid] | if length > 1 then error("duplicate Linear UUID") else .[0] // empty end' <<<"$uuid_export"); then
                :
            else
                uuid_status=$?
                log "Task UUID lookup failed for $issue_number (jq exit status $uuid_status; duplicate UUID is ambiguous)"
                return 1
            fi
            if [[ -n "$uuid_match" ]]; then
                if [[ -n "$existing_task_uuid" && "$existing_task_uuid" != null && "$existing_task_uuid" != "$uuid_match" ]]; then
                    log "Conflicting task identities for $issue_number; leaving both unchanged"
                    SYNC_FAILURE_REASON="conflicting task identities"
                    return 1
                fi
                existing_task_uuid="$uuid_match"
            fi
        fi
        if [[ (-z "$existing_task_uuid" || "$existing_task_uuid" == null) && "${SELECTED_SYNC:-0}" != 1 ]]; then
            while IFS= read -r previous_id; do
                [[ -n "$previous_id" ]] || continue
                if [[ -v sync_live_snapshot ]]; then
                    matches=$(jq -r --arg id "$previous_id" '[.[] | select(.linear_issue_id == $id) | .uuid] | if length > 1 then error("duplicate former identifier") else .[0] // empty end' <<<"$sync_live_snapshot") || {
                        log "Ambiguous former identifier $previous_id"; return 1
                    }
                else
                    matches=$(task "linear_issue_id:$previous_id" "${TASK_LIVE_FILTER[@]}" export | jq -r --arg id "$previous_id" '[.[] | select(.linear_issue_id == $id) | .uuid] | if length > 1 then error("duplicate former identifier") else .[0] // empty end') || {
                        log "Former identifier lookup failed for $previous_id"; return 1
                    }
                fi
                if [[ -n "$matches" ]]; then
                    existing_task_uuid="$matches"; break
                fi
            done < <(jq -r '.previous_identifiers[]?' <<<"$issue_line")
        fi
        if [[ "${triage_dry_run:-false}" != true && -n "$existing_task_uuid" && "$existing_task_uuid" != null && -n "$issue_number" ]]; then
            local old_identifier
            old_identifier=$(sync_task_field "$existing_task_uuid" linear_issue_id) || return
            if [[ -n "$old_identifier" && "$old_identifier" != "$issue_number" ]] && { [[ -n "${uuid_match:-}" && "$uuid_match" == "$existing_task_uuid" ]] || jq -e --arg id "$old_identifier" '(.previous_identifiers // []) | index($id) != null' <<<"$issue_line" >/dev/null; }; then
                task rc.confirmation=no modify "$existing_task_uuid" "linear_issue_id:$issue_number" || return
                if [[ -v sync_live_snapshot ]]; then
                    sync_live_snapshot=$(jq -c --arg uuid "$existing_task_uuid" --arg id "$issue_number" 'map(if .uuid == $uuid then .linear_issue_id = $id else . end)' <<<"$sync_live_snapshot") || return 1
                    [[ ! -v sync_stage_snapshot ]] || sync_stage_snapshot="$sync_live_snapshot"
                fi
            fi
        fi

        # A deleted linked row records a deliberate choice. Do not recreate it,
        # even when the issue was moved to another Linear team.
        if [[ (-z "$existing_task_uuid" || "$existing_task_uuid" == null) && "${SELECTED_SYNC:-0}" != 1 ]]; then
            local deleted_export deleted_match
            if [[ -v sync_deleted_snapshot ]]; then
                deleted_export="$sync_deleted_snapshot"
            elif ! deleted_export=$(task 'linear_issue_id.any:' status:deleted export); then
                log "Task deleted-row export failed for $issue_number"
                return 1
            fi
            if ! deleted_match=$(jq -er --arg id "$issue_number" --arg marker "$uuid_marker" --argjson previous "$(jq -c '.previous_identifiers // []' <<<"$issue_line")" '[.[] | select(.linear_issue_id == $id or (.linear_issue_id as $old | $previous | index($old) != null) or any(.annotations[]?; .description == $marker))] | length > 0' <<<"$deleted_export"); then
                # jq -e returns 1 for a valid false result, but more for invalid input.
                [[ "$deleted_match" == false ]] || {
                    log "Task deleted-row lookup failed for $issue_number"; return 1
                }
            fi
            if [[ "$deleted_match" == true ]]; then
                log "WARN: Skipping deleted task for $issue_number"
                return 0
            fi
        fi

        # Keep the existing self-assignment transition outside owned queues.
        # Ops Bot owns a delegated issue's Linear state, so leave it alone.
        if [[ "$is_triage" == true && "$triage_queue" != true && "$is_opsbot" != true && "${SELECTED_SYNC:-0}" != 1 && "${triage_only:-false}" != true ]] &&
            move_triage_issue_to_todo "$issue_number"; then
            issue_status="Todo"
            is_triage=false
        fi

        # If not found by linear_issue_id, try by description
        if [[ -z "$existing_task_uuid" && "$is_triage" != true && "${SELECTED_SYNC:-0}" != 1 ]]; then
            local description_export
            if [[ -v sync_stage_snapshot ]]; then
                description_export="$sync_stage_snapshot"
            else
                description_export=$(task '( +github or linear_issue_id.any: )' "${TASK_LIVE_FILTER[@]}" export) || return
            fi
            existing_task_uuid=$(jq -r --arg desc "$issue_description" '[.[] | select(.description == $desc) | .uuid][0] // empty' <<<"$description_export" 2>/dev/null || echo "")
            if [[ -n "$existing_task_uuid" ]]; then
                local linked_issue
                linked_issue=$(sync_task_field "$existing_task_uuid" linear_issue_id) || return
                if [[ -n "$linked_issue" && "$linked_issue" != "$issue_number" ]]; then
                    existing_task_uuid=""
                fi
            fi
        fi

        task_uuid="$existing_task_uuid"

        if [[ "${triage_dry_run:-false}" == true ]]; then
            if [[ -z "$task_uuid" || "$task_uuid" == null ]]; then
                log "TRIAGE WOULD ADD $team $issue_number"
            else
                log "TRIAGE EXISTS $team $issue_number"
            fi
            return 0
        fi

        # Hide or restore an existing task as delegation changes. A new task for
        # a delegated issue is created hidden, in create_and_annotate_task.
        if [[ "$(jq -r '.delegate_known // false' <<<"$issue_line")" == true ]]; then
            sync_opsbot_wait "$task_uuid" "$(jq -r '.delegate_id // empty' <<<"$issue_line")" || return 1
        fi

        # Carry a Linear title rename onto the task, so its description keeps
        # matching the feed. Only for a match by linear_issue_id: that match is
        # authoritative, while a description match already means the titles agree.
        if [[ -n "$task_uuid" && "$task_uuid" != "null" && -n "$issue_number" ]]; then
            local current_description current_identifier
            if [[ -v sync_stage_snapshot ]]; then
                current_description=$(sync_task_field "$task_uuid" description) || return
            else
                current_description=$(task _get "$task_uuid".description) || return
            fi
            current_identifier=$(sync_task_field "$task_uuid" linear_issue_id) || return
            if [[ -n "$current_description" && "$current_description" != "$issue_description" ]] &&
                [[ "$current_identifier" == "$issue_number" ]]; then
                log "Linear title changed for $issue_number - updating task description"
                task rc.confirmation=no modify "$task_uuid" "description:$issue_description" || return
                if [[ -v sync_stage_snapshot ]]; then
                    sync_live_snapshot=$(jq -c --arg uuid "$task_uuid" --arg desc "$issue_description" 'map(if .uuid == $uuid then .description = $desc else . end)' <<<"$sync_live_snapshot") || return
                    sync_stage_snapshot="$sync_live_snapshot"
                fi
            fi
        fi

    else
        task_uuid="${sync_uuids[sync_index]}"
        issue_status="${sync_statuses[sync_index]}"
        is_triage="${sync_triages[sync_index]}"
        uuid_marker="linear uuid: $issue_id"
    fi

    if [[ -z "$task_uuid" || "$task_uuid" == "null" ]]; then
        log "No valid existing task found - creating new task"
        create_and_annotate_task "$issue_description" "$issue_repo_name" "$issue_url" "$issue_number" "$project_name" "$issue_status" "$issue_due_date" "$issue_priority" "$cycle_number" "$issue_updated_at" "$pr_url" "$slack_urls" "$link_urls" "$full_title" "$is_triage" "$team" "$is_opsbot" || return
        if [[ -n "$issue_number" ]]; then
            local created_task_uuid created_export added_marker=""
            if [[ "${sync_stage:-}" == identity ]]; then
                created_task_uuid="${SYNC_CREATED_UUID:-}"
                [[ -n "$created_task_uuid" ]] || {
                    log "ERROR: task creation returned no UUID for $issue_number"; return 1
                }
                created_export=$(jq -cn --arg uuid "$created_task_uuid" --arg id "$issue_number" --arg desc "$issue_description" '[{uuid:$uuid,linear_issue_id:$id,description:$desc}]') || return
            else
                created_export=$(task "linear_issue_id:$issue_number" "${TASK_LIVE_FILTER[@]}" export) || return
                created_task_uuid=$(jq -r '.[0].uuid // empty' <<<"$created_export" 2>/dev/null)
            fi
            if [[ -n "$created_task_uuid" && "$created_task_uuid" != "null" ]]; then
                if [[ "$issue_id" =~ ^[0-9a-fA-F-]{36}$ ]]; then
                    annotate_task "$created_task_uuid" "$uuid_marker" || return
                    added_marker="$uuid_marker"
                fi
                if [[ -v sync_live_snapshot ]]; then
                    sync_live_snapshot=$(jq -c --argjson rows "$created_export" --arg marker "$added_marker" '
                            . + [$rows[0] | if $marker != "" then .annotations = ((.annotations // []) + [{description:$marker}]) else . end]
                        ' <<<"$sync_live_snapshot") || return 1
                fi
                if [[ "${sync_stage:-}" == identity ]]; then
                    sync_uuids[sync_index]="$created_task_uuid"
                    sync_statuses[sync_index]="$issue_status"
                    sync_triages[sync_index]="$is_triage"
                    sync_latest[sync_index]=""
                    if [[ "$is_triage" == true ]]; then
                        log "TRIAGE ADDED $team $issue_number"
                    elif [[ "$is_opsbot" == true ]]; then
                        log "OPSBOT ADDED $issue_number (hidden, no prep)"
                    else
                        SYNC_NEW_ISSUE_IDS+=("$issue_number")
                    fi
                    return 0
                fi
                if [[ "$is_triage" == true ]]; then
                    update_linear_triage_details "$created_task_uuid" "$issue_line" "$(sanitize_description "$full_title")" || return
                    log "TRIAGE ADDED $team $issue_number"
                elif [[ "$is_opsbot" == true ]]; then
                    log "OPSBOT ADDED $issue_number (hidden, no prep)"
                else
                    SYNC_NEW_ISSUE_IDS+=("$issue_number")
                fi
            fi
        fi
    else
        # Fix any issues with newlines in task_uuid
        task_uuid=$(echo "$task_uuid" | tr -d '\n')
        if [[ -z "${sync_stage:-}" || "$sync_stage" == identity ]]; then
            log "Task already exists for: $issue_description (UUID: $task_uuid)"
        fi

        # Check if task should have fresh tag but doesn't
        local task_json latest_annotation
        task_json=$(sync_task_export "$task_uuid") || return
        # Capture before this sync attaches its own link annotations.
        latest_annotation=$(echo "$task_json" | jq -r '[.[0].annotations[]?.entry // empty] | max // empty')
        if [[ -z "${sync_stage:-}" || "$sync_stage" == identity ]]; then
            if ((${#full_title} > 60)) && ! jq -e --arg marker "linear-title: $full_title" 'any(.[0].annotations[]?; .description == $marker)' <<<"$task_json" >/dev/null; then
                annotate_task "$task_uuid" "linear-title: $full_title"
            fi
            if [[ "$issue_id" =~ ^[0-9a-fA-F-]{36}$ ]] && ! jq -e --arg marker "$uuid_marker" 'any(.[0].annotations[]?; .description == $marker)' <<<"$task_json" >/dev/null; then
                annotate_task "$task_uuid" "$uuid_marker" || return
                if [[ -v sync_live_snapshot ]]; then
                    sync_live_snapshot=$(jq -c --arg uuid "$task_uuid" --arg marker "$uuid_marker" 'map(if .uuid == $uuid then .annotations = ((.annotations // []) + [{description:$marker}]) else . end)' <<<"$sync_live_snapshot") || return 1
                fi
            fi
            if [[ "${sync_stage:-}" == identity ]]; then
                sync_uuids[sync_index]="$task_uuid"
                sync_statuses[sync_index]="$issue_status"
                sync_triages[sync_index]="$is_triage"
                sync_latest[sync_index]="$latest_annotation"
                return 0
            fi
        fi
        if [[ -n "${sync_stage:-}" ]]; then latest_annotation="${sync_latest[sync_index]}"; fi
        if [[ -z "${sync_stage:-}" || "$sync_stage" == status ]]; then
            if [[ -n "$task_json" ]]; then
                local has_fresh=$(echo "$task_json" | jq -r '.[0].tags | if . then contains(["fresh"]) else false end')
                local has_started=$(echo "$task_json" | jq -r '.[0].tags | if . then contains(["started"]) else false end')
                local has_review=$(echo "$task_json" | jq -r '.[0].tags | if . then contains(["review"]) else false end')
                local has_start_time=$(echo "$task_json" | jq -r '.[0].start // empty')
                # Exact match (index, not contains): `contains(["triage"])` would match
                # "triaged" by substring, and here the reverse confusion is just as bad.
                local has_triaged=$(echo "$task_json" | jq -r '.[0].tags | if . then (index("triaged") != null) else false end')

                # Remove fresh tag if task has review tag (they are mutually exclusive)
                if [[ "$has_fresh" == "true" && "$has_review" == "true" ]]; then
                    log "Task has both +fresh and +review tags - removing +fresh tag (mutually exclusive)"
                    task rc.confirmation=no modify "$task_uuid" -fresh
                # Add fresh tag if:
                # - Task doesn't have fresh tag
                # - Task doesn't have started tag
                # - Task doesn't have review tag (mutually exclusive)
                # - Task has never been started (no start time in history)
                # - Task has never been triaged: +fresh means "the sync just brought
                #   this in, nobody has looked at it". Once Gordon triages it the task
                #   is known work, and a held/queued/backlog task legitimately sits for
                #   days with no +started, no +review and no start time, so the four
                #   checks above all pass and this block kept re-adding +fresh on every
                #   30-min run. Piotr would strip it by hand and the next sync put it
                #   straight back (seen on DEVOPS-1082 +queued and DOC-1628 +backlog).
                #   +triaged is the durable "already seen" marker, so it vetoes here.
                # - Issue status indicates work hasn't actually started (Todo is still fresh)
                elif [[ "$has_fresh" == "false" && "$has_started" == "false" && "$has_review" == "false" && -z "$has_start_time" ]] &&
                    [[ "$has_triaged" == "false" && "$is_triage" != true && "$is_opsbot" != true ]] &&
                    [[ ! "$issue_status" =~ ^(In\ Progress|Investigating|In\ Review)$ ]]; then
                    log "Adding missing +fresh tag to existing task"
                    task rc.confirmation=no modify "$task_uuid" +fresh
                fi
            fi

            # Update task status based on current Linear issue status
            update_task_status "$task_uuid" "$issue_status" "$issue_priority" "$is_triage" "$team" || return
            # The project view refresh writes linear_status only for visible
            # tasks, so the sync keeps it for the hidden ones the opsbot report lists.
            if [[ "$is_opsbot" == true && "$(jq -r '.[0].linear_status // empty' <<<"$task_json")" != "$issue_status" ]]; then
                task rc.confirmation=no modify "$task_uuid" "linear_status:$issue_status" || return
            fi
            if [[ "$is_triage" == true ]]; then
                update_linear_triage_details "$task_uuid" "$issue_line" "$(sanitize_description "$full_title")" || return
            fi

        fi
        if [[ -z "${sync_stage:-}" || "$sync_stage" == links ]]; then
            # Backfill the Linear-attached PR onto already-synced tasks (idempotent).
            attach_pr_link "$task_uuid" "$pr_url" "$issue_status" || return

            # Same backfill for Slack threads and other reference links. Tasks that
            # predate this feature pick their links up on the next sync.
            attach_link_annotations "$task_uuid" "slack" "$slack_urls" || return
            attach_link_annotations "$task_uuid" "link" "$link_urls" || return

        fi
        if [[ -z "${sync_stage:-}" || "$sync_stage" == closability ]]; then
            # Runs AFTER attach_pr_link so a PR annotation mirrored on this very run
            # is already visible to the verdict, instead of waiting 30 minutes.
            if [[ "$is_triage" != true ]]; then
                mark_closable_issue "$task_uuid" "$issue_status" || return
            fi

        fi
        if [[ -z "${sync_stage:-}" || "$sync_stage" == activity ]]; then
            # Re-surface the issue when Linear shows newer activity than our watermark.
            # new_activity stores the last-seen Linear updatedAt.
            #
            # First contact (empty stored watermark): seed it silently with no +updated.
            # An empty watermark is not a real "0" baseline. Every existing task would
            # otherwise compare real-updatedAt > empty and get flagged at once (first-run
            # flood). Seeding silently matches the new-task seeding behavior.
            #
            # Genuine change (stored watermark non-empty AND issue_updated_at strictly
            # newer): bump the watermark and mark the task +updated so triage re-looks.
            # A +fresh task is already queued for auto-batch, so it needs no +updated.
            #
            # Our own writes are the exception. updatedAt does not say who moved the
            # issue, so every comment or status change we made came back as a +updated
            # nudge on the next run half an hour later, and triage re-read work it had
            # just done. When we are the one who moved it, bump the watermark and stay
            # quiet. The bump still has to happen: leaving it would keep the same write
            # "newer" forever and re-fire on every run.
            #
            # The actor only counts when its own timestamp falls inside the window the
            # watermark just crossed. Linear moves updatedAt for things that leave no
            # history entry and no comment (attachment re-sync above all), so the
            # newest actor can predate the bump by a long way: DEVOPS-1018 was bumped
            # 2026-08-04T17:06:32Z with its newest history entry sitting on
            # 2026-07-23T14:50:33Z, twelve days earlier. Reading that actor without the
            # window would have called an unattributable bump ours and swallowed a real
            # nudge.
            #
            # Unknown actor (no history, no comment, or a bot write, which carries a
            # botActor and no user) keeps the old behavior and tags +updated. A missed
            # nudge is worse than an extra one.
            if [[ -n "$issue_updated_at" && "$issue_updated_at" != "null" ]]; then
                local stored_activity stored_epoch updated_epoch actor_epoch annotation_epoch has_fresh_tag
                # Read the watermark from export, not `_get`. `_get` renders the
                # stored instant as a timezone-naive local wall clock (no Z), which
                # `ts_to_epoch` would then compare against the explicit-UTC Linear
                # side and skew by the local offset, re-flagging every issue every
                # run. Export renders it as explicit-UTC basic-ISO (YYYYMMDDTHHMMSSZ),
                # which ts_to_epoch normalizes to a UTC epoch.
                stored_activity=$(jq -r '.[0].new_activity // empty' <<<"$task_json")
                if [[ -z "$stored_activity" || "$stored_activity" == "null" ]]; then
                    log "No new_activity watermark yet, seeding silently to $issue_updated_at (no +updated)"
                    task rc.confirmation=no modify "$task_uuid" new_activity:"$issue_updated_at"
                else
                    stored_epoch=$(ts_to_epoch "$stored_activity")
                    updated_epoch=$(ts_to_epoch "$issue_updated_at")
                    if [[ "$updated_epoch" -gt "$stored_epoch" ]]; then
                        log "Linear activity is newer than watermark (was: $stored_activity), bumping new_activity to $issue_updated_at"
                        task rc.confirmation=no modify "$task_uuid" new_activity:"$issue_updated_at"
                        actor_epoch=$(ts_to_epoch "$last_actor_at")
                        annotation_epoch=$(ts_to_epoch "$latest_annotation")
                        if [[ "$annotation_epoch" -gt "$updated_epoch" ]]; then
                            log "Task annotation covers Linear activity ($latest_annotation), watermark bumped without +updated"
                        elif [[ -n "$last_actor_id" && "$last_actor_id" == "$LINEAR_USER_ID" && "$actor_epoch" -gt "$stored_epoch" ]]; then
                            log "Newest activity in this window is our own write ($last_actor_at), watermark bumped without +updated"
                        elif [[ "$is_opsbot" == true ]]; then
                            log "Issue is delegated to Ops Bot, watermark bumped without +updated"
                        else
                            has_fresh_tag=$(sync_task_export "$task_uuid" | jq -r '.[0].tags | if . then contains(["fresh"]) else false end') || return
                            if [[ "$has_fresh_tag" != "true" && "$is_triage" != true ]]; then
                                log "Task is past fresh, adding +updated to re-surface for triage"
                                task rc.confirmation=no modify "$task_uuid" +updated
                            fi
                        fi
                    fi
                fi
            fi

            # Update due date
            if [[ -n "$issue_due_date" && "$issue_due_date" != "null" ]]; then
                log "Setting due date to: $issue_due_date"
                task rc.confirmation=no modify "$task_uuid" due:"$issue_due_date"
            elif [[ "$issue_due_date" == "null" || -z "$issue_due_date" ]]; then
                # Check if task currently has a due date
                local current_due
                current_due=$(sync_task_field "$task_uuid" due) || return
                if [[ -n "$current_due" ]]; then
                    log "Removing due date (was: $current_due)"
                    task rc.confirmation=no modify "$task_uuid" due:
                fi
            fi

            # Update cycle UDA
            if [[ -n "$cycle_number" && "$cycle_number" != "null" ]]; then
                # Check if cycle needs updating
                local current_cycle
                current_cycle=$(sync_task_field "$task_uuid" cycle) || return
                if [[ "$current_cycle" != "$cycle_number" ]]; then
                    log "Updating cycle to: $cycle_number (was: $current_cycle)"
                    task rc.confirmation=no modify "$task_uuid" cycle:"$cycle_number"
                fi
            elif [[ "$cycle_number" == "null" || -z "$cycle_number" ]]; then
                # Check if task currently has a cycle
                local current_cycle
                current_cycle=$(sync_task_field "$task_uuid" cycle) || return
                if [[ -n "$current_cycle" ]]; then
                    log "Removing cycle (was: $current_cycle)"
                    task rc.confirmation=no modify "$task_uuid" cycle:
                fi
            fi
        fi
    fi
}

# Use the regular identity and write path for Triage rows only. Preview stops
# after identity resolution, before any Taskwarrior write.
sync_triage_only() {
    local triage_only=true triage_dry_run="$1"
    local feed issues status=0
    validate_env_vars
    feed=$(get_linear_issues) || {
        status=$?
        log "ERROR: Triage sync requires a complete Linear feed (status $status)"
        return "$status"
    }
    issues=$(jq -c 'select(.is_triage)' <<<"$feed") || return
    if [[ -z "$issues" ]]; then
        log "No Triage issues found"
        return 0
    fi
    sync_issues_to_taskwarrior "$issues" || {
        status=$?
        log "ERROR: Triage sync failed for $(printf '%s\n' "${SYNC_FAILED_ISSUE_IDS[@]}" | paste -sd, -)"
        return "$status"
    }
    log "Triage sync finished (dry-run: $triage_dry_run)"
}

# Synchronize all issues to Taskwarrior
sync_issues_to_taskwarrior() {
    local issues="$1" sync_status=0 line sync_stage sync_index i
    local sync_live_snapshot sync_deleted_snapshot sync_stage_snapshot SYNC_CREATED_UUID
    local -a sync_uuids=() sync_statuses=() sync_triages=() sync_latest=() sync_failed=() sync_lines=()
    local -A sync_last_index=()
    SYNC_NEW_ISSUE_IDS=()
    SYNC_FAILED_ISSUE_IDS=()
    mapfile -t sync_lines < <(jq -c '.' <<<"$issues")
    sync_live_snapshot=$(task '( +github or linear_issue_id.any: )' "${TASK_LIVE_FILTER[@]}" export) || {
        log "ERROR: live task snapshot failed; retry the sync after other Taskwarrior commands finish"
        for line in "${sync_lines[@]}"; do log "WARNING: could not read task for $(jq -r '.issue_id // "unknown"' <<<"$line")"; done
        return 1
    }
    sync_deleted_snapshot=$(task 'linear_issue_id.any:' status:deleted export) || {
        log "ERROR: deleted task snapshot failed; retry the sync after other Taskwarrior commands finish"
        for line in "${sync_lines[@]}"; do log "WARNING: could not read task for $(jq -r '.issue_id // "unknown"' <<<"$line")"; done
        return 1
    }
    jq -e 'type == "array"' <<<"$sync_live_snapshot" >/dev/null || { log "ERROR: invalid live task snapshot"; return 1; }
    jq -e 'type == "array"' <<<"$sync_deleted_snapshot" >/dev/null || { log "ERROR: invalid deleted task snapshot"; return 1; }
    for sync_stage in identity status links closability activity; do
        for i in "${!sync_lines[@]}"; do
            sync_index="$i" line="${sync_lines[i]}"
            if [[ "$sync_stage" != identity && ( -n "${sync_failed[i]:-}" || -z "${sync_uuids[i]:-}" ) ]]; then continue; fi
            # A feed can repeat the same task after a team move. The last row
            # determines status and activity; links from every row still merge.
            if [[ "$sync_stage" == status || "$sync_stage" == closability || "$sync_stage" == activity ]]; then
                [[ "${sync_last_index[${sync_uuids[i]}]}" == "$i" ]] || continue
            fi
            if [[ "$sync_stage" == identity ]]; then sync_stage_snapshot="$sync_live_snapshot"; fi
            SYNC_FAILURE_REASON=""
            SYNC_CREATED_UUID=""
            if sync_to_taskwarrior "$line"; then
                :
            else
                sync_status=$?
                sync_failed[i]=1
                SYNC_FAILED_ISSUE_IDS+=("$(jq -r '.issue_id // "unknown"' <<<"$line")${SYNC_FAILURE_REASON:+: $SYNC_FAILURE_REASON}")
            fi
        done
        # All deleted or skipped rows need no further snapshots or writes.
        if [[ "$sync_stage" == identity && ${#sync_uuids[@]} -eq 0 ]]; then break; fi
        if [[ "$sync_stage" == identity ]]; then
            for i in "${!sync_lines[@]}"; do
                [[ -n "${sync_uuids[i]:-}" && -z "${sync_failed[i]:-}" ]] || continue
                sync_last_index["${sync_uuids[i]}"]="$i"
            done
        fi
        sync_stage_snapshot=$(task '( +github or linear_issue_id.any: )' "${TASK_LIVE_FILTER[@]}" export) || {
            log "ERROR: task snapshot after $sync_stage failed; retry the sync after other Taskwarrior commands finish"
            for i in "${!sync_lines[@]}"; do
                [[ -n "${sync_uuids[i]:-}" && -z "${sync_failed[i]:-}" ]] || continue
                SYNC_FAILED_ISSUE_IDS+=("$(jq -r '.issue_id // "unknown"' <<<"${sync_lines[i]}")")
            done
            return 1
        }
        jq -e 'type == "array"' <<<"$sync_stage_snapshot" >/dev/null || { log "ERROR: invalid task snapshot after $sync_stage"; return 1; }
    done
    return "$sync_status"
}

# ====================================================
# PHASE 5: CLEANUP AND MAINTENANCE
# ====================================================

# Keep Gordon and Piotr handoffs when a linked issue is reassigned.
delete_reassigned_task() {
    local task_json="$1" task_uuid="$2"
    local cutoff now note="linear sync: kept after reassignment because of a recent ask annotation"
    cutoff=$(date -u -d '7 days ago' +%Y%m%dT%H%M%SZ) || return 1
    now=$(date -u +%Y%m%dT%H%M%SZ) || return 1
    if jq -e --arg cutoff "$cutoff" --arg now "$now" 'any(.annotations[]?; (.entry // "") >= $cutoff and (.entry // "") <= $now and ((.description // "") | test("^(brief|what|draft):"; "i")))' <<<"$task_json" >/dev/null; then
        log "Issue is confirmed unassigned from me. Skipping deletion: recent ask annotation on $task_uuid."
        if ! jq -e --arg note "$note" 'any(.annotations[]?; .description == $note)' <<<"$task_json" >/dev/null; then
            task rc.confirmation=no "$task_uuid" annotate "$note" || return
        fi
        return 0
    fi
    if jq -e '((.tags // []) | index("gordon") == null and index("piotr") == null)' <<<"$task_json" >/dev/null; then
        log "Issue is confirmed unassigned from me. Deleting linked task."
        task rc.confirmation=no "$task_uuid" delete
    else
        log "Issue is confirmed unassigned from me. Keeping handoff task."
    fi
}

# Recheck a task's issue before either cleanup pass acts on a feed miss.
reconcile_absent_linear_task() {
    local row="$1" markers_only="${2:-false}"
    local uuid issue_id verdict
    uuid=$(jq -r '.uuid' <<<"$row")
    issue_id=$(jq -r '.linear_issue_id' <<<"$row")
    verdict=$(check_linear_issue_status "$issue_id") || return
    if [[ "$verdict" == completed || "$verdict" == unassigned ]]; then
        update_linear_triage_marker "$uuid" "$row" false "" || return
    fi
    if [[ "$markers_only" == true || "$(jq -r '.status' <<<"$row")" == waiting ]]; then
        return 0
    fi
    case "$verdict" in
        completed)
            log "Issue is completed (Released/Canceled/Done/Ready for Release). Marking task as done."
            handle_task_completion "$uuid" "$(jq -r '.description' <<<"$row")" complete
            ;;
        unassigned|unassigned_triage) delete_reassigned_task "$row" "$uuid" ;;
        *) log "Issue $issue_id is absent from the feed but still assigned to me, in my Triage queue, or unverifiable. Keeping task." ;;
    esac
}

# Include former identifiers until the corresponding task has been updated.
feed_issue_identifiers() {
    jq -r '.issue_id // empty, .previous_identifiers[]?' <<<"$1"
}

# Compare existing Taskwarrior tasks with current issues and mark as completed if not present
#
# $2 is the feed's Linear issue ids, one per line. A task whose id is in the
# feed is live whatever its description says, so it is never touched here.
# Matching only by description deleted a task every time its Linear title was
# renamed: the create pass then rebuilt it bare 30 minutes later, losing its
# tags, annotations and triage (DEVOPS-1018, DEVOPS-1537, DEVOPS-1562 on
# 2026-09-28/29). Tasks absent from the feed are find_and_clean_reassigned_tasks'
# job, which decides by id.
compare_and_clean_tasks() {
    local issues_descriptions="$1"
    local feed_issue_ids="${2:-}"

    log "Starting comparison of Taskwarrior tasks and current issues."

    # OPTIMIZATION: Only get PENDING tasks with Linear issue IDs
    # This massively reduces the number of tasks to process
    local task_export
    task_export=$(task 'linear_issue_id.any:' "${TASK_LIVE_FILTER[@]}" export)

    # Remove any empty or null entries (extra safety check)
    task_export=$(echo "$task_export" | jq -c '[.[] | select(.status == "pending")]')

    # Extract all issue descriptions into a temporary file for faster processing
    local issues_file
    local cleanup_needed=false
    
    if ! issues_file=$(mktemp); then
        echo "Error: Failed to create temporary file" >&2
        return 1
    fi
    cleanup_needed=true

    # Ensure cleanup on ALL exit paths
    trap 'if [[ "$cleanup_needed" == true ]]; then rm -f "$issues_file"; fi' EXIT ERR
    
    echo "$issues_descriptions" | tr -d '\r' | grep -v '^$' | while IFS= read -r issue; do
        sanitize_description "${issue,,}" >>"$issues_file"
    done

    # Debug count
    local tasks_count
    tasks_count=$(echo "$task_export" | jq -r '.[] | .uuid' | wc -l)
    log "Processing $tasks_count pending tasks for comparison"

    # Process each task in a single pass using jq
    echo "$task_export" | jq -c '.[]' | while IFS= read -r task_json; do
        local task_uuid=$(echo "$task_json" | jq -r '.uuid')
        local description=$(echo "$task_json" | jq -r '.description')
        local status=$(echo "$task_json" | jq -r '.status')

        # Extra check - skip any non-pending tasks
        if [[ "$status" != "pending" ]]; then
            continue
        fi

        local trimmed_desc=$(trim_whitespace "$description")
        local lower_desc=$(sanitize_description "${trimmed_desc,,}")
        local linear_issue_id=$(echo "$task_json" | jq -r '.linear_issue_id // empty')

        # Exact line match: a substring test would let DEVOPS-10 claim DEVOPS-1018.
        if [[ -n "$linear_issue_id" && -n "$feed_issue_ids" ]] && \
           grep -Fxq "$linear_issue_id" <<< "$feed_issue_ids"; then
            continue
        fi

        # Fast grep search instead of bash loop
        if ! grep -Fxq "$lower_desc" "$issues_file"; then
            if [[ -n "$linear_issue_id" && "$linear_issue_id" != "null" ]]; then
                # Task has Linear ID and is not in current issues - check its actual status
                log "Task with Linear ID not found in current issues: $trimmed_desc"

                reconcile_absent_linear_task "$task_json"
            else
                # Regular GitHub/Linear task - mark as completed
                log "No matching issue found for task: $trimmed_desc"
                handle_task_completion "$task_uuid" "$trimmed_desc" "complete"
            fi
        fi
    done

    # Clean up temp file
    rm -f "$issues_file"
    cleanup_needed=false

    log "Comparison of Taskwarrior tasks and issues completed."
}

# Find tasks that have linear_issue_id but are no longer in our Linear feed
find_and_clean_reassigned_tasks() {
    local linear_issues="$1" markers_only="${2:-false}"
    
    log "Checking for reassigned Linear tasks..."

    # OPTIMIZATION: Only get pending tasks with linear_issue_id
    local tasks_with_linear_id
    tasks_with_linear_id=$(task 'linear_issue_id.any:' "${TASK_LIVE_FILTER[@]}" export)

    # Remove any empty or null entries (extra safety check)
    tasks_with_linear_id=$(jq -c --argjson markers_only "$markers_only" '[.[] | select(
        (.status == "pending" and ($markers_only | not)) or ((.tags // []) | index("linear_triage") != null)
    )]' <<<"$tasks_with_linear_id") || return

    if [[ -z "$tasks_with_linear_id" || "$tasks_with_linear_id" == "[]" ]]; then
        log "No pending tasks with linear_issue_id found."
        return
    fi

    # Debug count
    local tasks_count
    tasks_count=$(echo "$tasks_with_linear_id" | jq -r '.[] | .uuid' | wc -l)
    log "Processing $tasks_count pending tasks with linear_issue_id"

    # Get all linear issue IDs from the Linear API response
    local all_linear_issue_ids
    all_linear_issue_ids=$(feed_issue_identifiers "$linear_issues") || return

    # Process each task with a linear_issue_id
    echo "$tasks_with_linear_id" | jq -c '.[]' | while IFS= read -r task_data; do
        local linear_issue_id
        linear_issue_id=$(jq -r '.linear_issue_id' <<<"$task_data")

        # If the task has a linear_issue_id but it's not in our current Linear issues,
        # it means the task was likely reassigned to someone else or completed
        if ! grep -Fxq -- "$linear_issue_id" <<<"$all_linear_issue_ids"; then
            reconcile_absent_linear_task "$task_data" "$markers_only"
        fi
    done
}

# ====================================================
# PHASE 6: MAIN EXECUTION
# ====================================================

# Refresh one exact row without running feed cleanup or writing to Linear.
selected_sync() {
    local uuid="$1" row current_row row_identity current_identity key response code content issue normalized state assignee is_view native
    local is_triage queue_ownership team
    [[ "$uuid" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]] || { echo "Invalid task UUID" >&2; return 1; }
    SELECTED_SYNC=1
    row=$(task "$uuid" export) || return 1
    row=$(jq -ce --arg uuid "$uuid" 'if type == "array" and length == 1 and .[0].uuid == $uuid then .[0] else error("task not found") end' <<<"$row") || return 1
    if jq -e '((.tags // []) | index("view")) != null and ((.view_key // "") | startswith("issue:") | not)' <<<"$row" >/dev/null; then
        echo "Selected view row is not an issue" >&2
        return 1
    fi
    row_identity=$(jq -ce 'select(.status == "pending" or .status == "waiting") | {uuid,status,linear_issue_id,view_issue,view_key,is_view: ((.tags // []) | index("view") != null)}' <<<"$row") || { echo "Selected task is not live" >&2; return 1; }
    key=$(jq -r '[.linear_issue_id, .view_issue] | map(select(type == "string" and length > 0)) | .[0] // empty' <<<"$row")
    if [[ -z "$key" ]]; then
        key=$(jq -r 'if ((.tags // []) | index("view")) and ((.view_key // "") | startswith("issue:")) then .view_key[6:] else empty end' <<<"$row")
    fi
    if jq -e '((.tags // []) | index("view")) != null' <<<"$row" >/dev/null && [[ "$(jq -r '.view_key' <<<"$row")" != "issue:$key" ]]; then
        echo "Selected view issue identity does not match its key" >&2
        return 1
    fi
    [[ "$key" =~ ^[A-Za-z][A-Za-z0-9]*-[0-9]+$ ]] || { echo "Selected row has no valid Linear issue" >&2; return 1; }
    validate_env_vars
    local payload
    payload=$(jq -n --arg id "$key" --arg fields "$LINEAR_ISSUE_FIELDS" '{
        query: ("query($id: String!) { issue(id: $id) { " + $fields + " assignee { id } team { triageResponsibility { currentUser { id } } } } }"),
        variables: {id: $id}}')
    response=$(curl -s -w '\n%{http_code}' --connect-timeout 10 --max-time 30 -X POST -H 'Content-Type: application/json' -H "Authorization: ${LINEAR_API_KEY}" --data "$payload" https://api.linear.app/graphql) || { echo "Linear request failed" >&2; return 1; }
    code=${response##*$'\n'}
    content=${response%$'\n'*}
    [[ "$code" == 200 ]] || { echo "Linear returned HTTP $code" >&2; return 1; }
    issue=$(jq -ce --arg key "$key" 'select(type == "object" and ((.errors // []) | length == 0)) | .data.issue | select(type == "object" and .identifier == $key and (.id | type == "string" and length > 0) and (.title | type == "string") and (.url | type == "string" and length > 0) and (.state.name | type == "string" and length > 0) and (.state.type | type == "string" and length > 0) and (has("assignee")) and (.assignee == null or (.assignee.id | type == "string" and length > 0)))' <<<"$content") || { echo "Invalid Linear issue response" >&2; return 1; }
    # The common normalizer expects a feed; use the authoritative identifier instead
    # of deriving it from a potentially changed URL shape.
    normalized=$(jq -cn --argjson issue "$issue" '{data:{user:{assignedIssues:{nodes:[$issue]}}}}' | { read -r feed; normalize_linear_issues "$feed"; } | jq -c --arg key "$key" '.issue_id = $key') || return 1
    # The selection may have been changed or retired while the request was in flight.
    current_row=$(task "$uuid" export) || return 1
    current_identity=$(jq -ce --arg uuid "$uuid" 'if type == "array" and length == 1 and .[0].uuid == $uuid then .[0] else error("task not found") end | select(.status == "pending" or .status == "waiting") | {uuid,status,linear_issue_id,view_issue,view_key,is_view: ((.tags // []) | index("view") != null)}' <<<"$current_row") || { echo "Selected task is no longer live" >&2; return 1; }
    [[ "$row_identity" == "$current_identity" ]] || { echo "Selected task changed during refresh" >&2; return 1; }
    state=$(jq -r '.state.name' <<<"$issue")
    assignee=$(jq -r '.assignee.id // empty' <<<"$issue")
    is_triage=$(jq -r '.is_triage' <<<"$normalized")
    team=$(jq -r '.team // (.issue_id | split("-") | first)' <<<"$normalized")
    queue_ownership=elsewhere
    if [[ "$is_triage" == true ]]; then
        queue_ownership=$(issue_queue_ownership "$issue") || return
        if [[ "$assignee" != "$LINEAR_USER_ID" && "$queue_ownership" == unknown ]]; then
            echo "Could not verify the Linear triage responsibility for $key" >&2
            return 1
        fi
    fi
    is_view=$(jq -r '((.tags // []) | index("view")) != null and (.view_key // "") == ("issue:" + $key)' --arg key "$key" <<<"$row")
    if [[ "$is_view" == true ]]; then
        local title description
        title=$(jq -r '.title' <<<"$issue" | tr '\n\r' '  ' | sed 's/  */ /g; s/^ //; s/ $//')
        description="no task · $key $state · $title"
        task rc.confirmation=no modify "$uuid" "description:$description" "view_kind:issue" "view_title:${title:0:200}" "view_state:$state" "view_issue:$key"
    else
        task rc.confirmation=no modify "$uuid" "linear_status:$state"
        update_linear_triage_marker "$uuid" "$(jq -c '.[0]' <<<"$current_row")" "$is_triage" "$team" || return
        if [[ "$state" == Backlog ]]; then
            task rc.confirmation=no modify "$uuid" +backlog -next -hold
        elif [[ "$state" =~ ^(Todo|In\ Progress|Investigating|In\ Review)$ ]]; then
            task rc.confirmation=no modify "$uuid" -backlog
        fi
    fi
    if [[ "$(jq -r '.state.type' <<<"$issue")" =~ ^(completed|canceled)$ ]]; then
        if [[ "$is_view" == true ]]; then task rc.confirmation=no "$uuid" "done"; else handle_task_completion "$uuid" "$(jq -r '.description' <<<"$row")" complete; fi
        return
    fi
    if [[ "$is_view" == true && "$is_triage" == true && "$queue_ownership" != mine ]]; then
        log "Issue $key remains in $state; retained selected view row"
        return 0
    fi
    if [[ "$assignee" != "$LINEAR_USER_ID" && "$queue_ownership" != mine ]]; then
        if [[ "$is_view" != true ]]; then
            delete_reassigned_task "$(jq -c '.[0]' <<<"$current_row")" "$uuid"
        else
            log "Issue $key is assigned elsewhere; retained selected view row"
        fi
        return
    fi
    SYNC_NEW_ISSUE_IDS=()
    if [[ "$is_view" != true ]]; then
        SELECTED_NATIVE_UUID="$uuid"
    else
        SELECTED_NATIVE_UUID=$(task "linear_issue_id:$key" "${TASK_LIVE_FILTER[@]}" export | jq -r --arg key "$key" '[.[] | select(.linear_issue_id == $key and (.status == "pending" or .status == "waiting") and ((.tags // []) | index("view") | not))][0].uuid // empty') || return 1
    fi
    sync_to_taskwarrior "$normalized" || return
    if [[ "$is_view" == true ]]; then
        native=$(task "linear_issue_id:$key" "${TASK_LIVE_FILTER[@]}" export | jq -r --arg key "$key" '[.[] | select(.linear_issue_id == $key and (.status == "pending" or .status == "waiting") and ((.tags // []) | index("view") | not))][0].uuid // empty')
        if [[ -n "$native" && "$native" != "$uuid" ]]; then
            task rc.confirmation=no modify "$native" "linear_status:$state"
            task rc.confirmation=no "$uuid" "done"
        fi
    fi
}

# Write the successfully fetched issue count to the cron metric file when configured.
write_cron_issue_count() {
    local issues="$1" count
    [[ -n "${CRON_COUNT_FILE:-}" ]] || return 0
    if [[ -z "$issues" ]]; then
        count=0
    elif ! count=$(jq -sr 'map(if type == "array" then .[] else . end) | length' <<<"$issues" 2>/dev/null); then
        return 0
    fi
    printf '%s\n' "$count" >"$CRON_COUNT_FILE" 2>/dev/null || true
}

# Keep the nudge independent of the sync's pipes and Taskwarrior locks. The
# inherited fd 9 holds this separate lock for the lifetime of the nudge.
start_auto_triage_nudge() (
    local lock_file="${XDG_RUNTIME_DIR:-/tmp}/auto-triage-nudge-${UID}.lock"
    local log_dir="${XDG_STATE_HOME:-$HOME/.local/state}/cron-jobs"
    local nudge_log="$log_dir/__sync_with_notify.auto-triage.log"
    mkdir -p "$log_dir" || return 1
    exec 9>"$lock_file" || return 1
    local lock_status=0
    flock -n -E 75 9 || lock_status=$?
    if [[ "$lock_status" -eq 75 ]]; then
        log "Skipping auto-triage nudge: another nudge is running"
        return 0
    elif [[ "$lock_status" -ne 0 ]]; then
        log "WARN: could not acquire auto-triage nudge lock (status $lock_status)"
        return 1
    fi
    log "Triggering auto-triage nudge"
    # Same bound as __cron_run.sh keeps for job logs: 1 MiB, one generation.
    if [[ -f "$nudge_log" ]] && (( $(stat -c %s "$nudge_log" 2>/dev/null || echo 0) > 1048576 )); then
        mv -f "$nudge_log" "${nudge_log}.1"
    fi
    setsid bash -c '"$1" || printf "%s\n" "WARN: auto-triage nudge failed (continuing)"' _ \
        "$HOME/.claude/scripts/__auto_triage_nudge.sh" \
        </dev/null >>"$nudge_log" 2>&1 7>&- 8>&- &
)

# Main function to orchestrate the synchronization
main() {
    # Phase 1: Environment and Setup
    log "Phase 1: Validating environment variables"
    validate_env_vars

    # Phase 2: Data Fetching
    log "Phase 2: Fetching issues from Linear"
    local linear_issues
    local fetch_status=0
    linear_issues=$(get_linear_issues) || fetch_status=$?

    if [[ -z "$linear_issues" ]]; then
        if [[ "$fetch_status" -ne 0 ]]; then
            log "GUARD: Linear fetch failed (status $fetch_status); cleanup skipped."
            return "$fetch_status"
        fi
        log "No issues retrieved from Linear. Checking existing Triage tags only."
        find_and_clean_reassigned_tasks "" true
        local cleanup_status=$?
        if [[ "$cleanup_status" -eq 0 ]]; then
            write_cron_issue_count "$linear_issues"
        fi
        return "$cleanup_status"
    fi

    # Phase 3 & 4: Task Management & Synchronization
    log "Phase 3 & 4: Running synchronization operations"

    # DESTRUCTIVE-CLEANUP GUARD: get_linear_issues returns non-zero on any
    # curl/HTTP/JSON/GraphQL error or an incomplete paginated feed. Both
    # cleanup passes complete/delete any task whose Linear issue is absent from
    # the feed, so running them on an incomplete feed mass-completes live tasks
    # (the reported incident). Run the destructive passes ONLY when fetch_status
    # is 0 (complete, error-free); otherwise skip them and log loudly.
    # A failed page produces no feed, so incomplete data cannot reach cleanup.
    if [[ "$fetch_status" -eq 0 ]]; then
        find_and_clean_reassigned_tasks "$linear_issues"
    else
        log "GUARD: SKIPPING find_and_clean_reassigned_tasks — Linear fetch incomplete/errored (status $fetch_status); refusing to complete/delete tasks on a partial feed."
    fi

    local sync_status=0
    sync_issues_to_taskwarrior "$linear_issues" || sync_status=$?
    local prep_ids=""
    if [[ ${#SYNC_NEW_ISSUE_IDS[@]} -gt 0 ]]; then
        prep_ids="$(printf '%s\n' "${SYNC_NEW_ISSUE_IDS[@]}" | sort -u)"
    fi
    local prep_state_dir="${ISSUE_PREP_SYNC_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/gordon/issue-prep-sync}"
    local pending_prep=false
    [[ -s "$prep_state_dir/pending-issue-ids" ]] && pending_prep=true
    compgen -G "$prep_state_dir/snapshot.*" >/dev/null && pending_prep=true
    if [[ "$fetch_status" -eq 0 && "$sync_status" -eq 0 && ( -n "$prep_ids" || "$pending_prep" == true ) ]]; then
        if ! queue_issue_prep_ids "$(printf '%s\n' "${SYNC_NEW_ISSUE_IDS[@]}" | sort -u)"; then
            sync_status=1
            SYNC_FAILED_ISSUE_IDS+=("${SYNC_NEW_ISSUE_IDS[@]}")
            log "ERROR: could not queue issue IDs for prep"
        fi
    elif [[ "$fetch_status" -ne 0 || "$sync_status" -ne 0 ]]; then
        if [[ -n "$prep_ids" ]]; then
            queue_issue_prep_ids "$prep_ids" no || log "WARN: could not queue new issue IDs for prep"
        fi
        log "Skipping issue prep trigger because Linear sync did not complete successfully"
    else
        log "No newly created issue tasks to prep"
    fi

    # Phase 5: Cleanup and Maintenance
    log "Phase 5: Performing cleanup and maintenance"

    if [[ "$fetch_status" -eq 0 ]]; then
        local all_descriptions
        all_descriptions=$(echo "$linear_issues" | jq -r '.description' 2>/dev/null)
        local all_issue_ids
        all_issue_ids=$(feed_issue_identifiers "$linear_issues")
        compare_and_clean_tasks "$all_descriptions" "$all_issue_ids"
    else
        log "GUARD: SKIPPING compare_and_clean_tasks — Linear fetch incomplete/errored (status $fetch_status); tasks left untouched."
    fi

    if [[ "$fetch_status" -ne 0 || "$sync_status" -ne 0 ]]; then
        local failed_ids
        failed_ids=$(printf '%s\n' "${SYNC_FAILED_ISSUE_IDS[@]}" | paste -sd, -)
        log "ERROR: Linear sync failed${failed_ids:+ for $failed_ids} (fetch status $fetch_status, sync status $sync_status); issue prep skipped"
        if [[ "$fetch_status" -ne 0 ]]; then return "$fetch_status"; fi
        return "$sync_status"
    fi

    log "Synchronization completed successfully"

    # Notify triage agent (both manual and cron invocations).
    # Previously this lived only in __sync_with_notify.sh, so manual runs
    # of this script never produced a nudge — see triage thread 2026-05-12.
    if [[ -x "$HOME/.claude/scripts/__auto_triage_nudge.sh" ]]; then
        start_auto_triage_nudge || log "WARN: could not start auto-triage nudge (continuing)"
    fi
    write_cron_issue_count "$linear_issues"
}

# Serialize feed and selected refreshes through the lookup and add steps.
run_locked_issue_sync() (
    local lock_dir="${TASKDATA:-${XDG_STATE_HOME:-$HOME/.local/state}/taskwarrior-sync}"
    mkdir -p "$lock_dir" || return 1
    exec 7>"$lock_dir/linear-sync.lock" || return 1
    local lock_status=0 sync_status=0
    flock -x -n -E 75 7 || lock_status=$?
    if [[ "$lock_status" -eq 75 ]]; then
        log "Skipping Linear sync: another sync is running"
        return 0
    elif [[ "$lock_status" -ne 0 ]]; then
        log "ERROR: could not acquire Linear sync lock (status $lock_status)"
        return "$lock_status"
    fi
    # Keep the lock in this shell only. Even a child that ignores timeout's
    # signals cannot retain the lock after the supervised sync ends.
    timeout --kill-after=10s "${LINEAR_SYNC_TIMEOUT:-45m}" \
        env LINEAR_SYNC_LOCKED=1 bash "${BASH_SOURCE[0]}" "$@" 7>&- || sync_status=$?
    if [[ "$sync_status" -eq 124 || "$sync_status" -eq 137 ]]; then
        log "ERROR: Linear sync exceeded its time limit"
    fi
    return "$sync_status"
)

# Execute the main function or the detached prep worker. Legacy shortcuts pass
# selected UUIDs to bulk sync; --task is the explicit single-issue contract.
# Parse the entry point before dispatch, then exit in the same parsed command.
# Bash can otherwise resume at a stale file offset if this long run's script is
# edited in place while the sync is executing.
dispatch_issue_sync() {
    local usage="Usage: $0 [--task UUID | --triage-only [--dry-run]]" arg
    if [[ "${LINEAR_SYNC_LOCKED:-0}" == 1 ]]; then
        unset LINEAR_SYNC_LOCKED
        case "$1" in
            main) shift; main "$@" ;;
            selected_sync) shift; selected_sync "$@" ;;
            sync_triage_only) shift; sync_triage_only "$@" ;;
            *) "$@" ;;
        esac
    elif [[ "$1" == --triage-only ]]; then
        if [[ $# -eq 1 ]]; then
            run_locked_issue_sync sync_triage_only false
        elif [[ $# -eq 2 && "$2" == --dry-run ]]; then
            run_locked_issue_sync sync_triage_only true
        else
            echo "$usage" >&2
            return 1
        fi
    elif [[ "$1" == --task ]]; then
        if [[ $# -ne 2 ]]; then echo "$usage" >&2; return 1; fi
        run_locked_issue_sync selected_sync "$2"
    elif [[ $# -gt 0 ]]; then
        for arg in "$@"; do
            if [[ ! "$arg" =~ ^[[:xdigit:]]{8}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{4}-[[:xdigit:]]{12}$ ]]; then
                echo "$usage" >&2
                return 1
            fi
        done
        run_locked_issue_sync main
    elif [[ "${ISSUE_PREP_SYNC_WORKER:-0}" == 1 ]]; then
        run_issue_prep_sync_worker
    else
        run_locked_issue_sync main
    fi
}
dispatch_issue_sync "$@"; exit $?
