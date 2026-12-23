#!/usr/bin/env bash
# PROJECT: git-housekeeping
# Manage git worktrees and orphan branches in the current repo.
#
# Usage:
#   __git_manage_worktrees.sh list    show worktrees + orphan branches in sections
#   __git_manage_worktrees.sh prune   interactively delete finished work: a gone
#                                     upstream, a merged PR, or no own commits.
#                                     Says why each leftover is kept.
#   __git_manage_worktrees.sh sync    fast-forward pull every worktree
#
# Scoped to the current repo (git's own commands are scoped to cwd's gitdir).
set -eo pipefail

cmd="${1:-list}"

case "$cmd" in
    -h|--help)
        sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'
        exit 0
        ;;
    list|prune|sync) ;;
    *)
        echo "unknown command: $cmd" >&2
        echo "usage: $0 {list|prune|sync}" >&2
        exit 2
        ;;
esac

if ! git rev-parse --git-dir >/dev/null 2>&1; then
    echo "not inside a git repo" >&2
    exit 1
fi

# True when $1 is the repository's MAIN (primary) worktree — the original clone
# that must never be deleted. Identified authoritatively: the main worktree's
# git dir IS the common git dir, whereas a linked worktree's git dir lives under
# <common>/worktrees/<name>. This compares resolved git dirs, not path strings,
# so symlinks and trailing slashes cannot fool it.
#
# This script used to fall back to `rm -rf`, which once wiped the loft-prod main
# clone. The fallback is gone and removal is still gated on this check.
is_main_worktree() {
    local wt="$1" git_dir common_dir
    git_dir=$(git -C "$wt" rev-parse --absolute-git-dir 2>/dev/null) || return 1
    common_dir=$(git -C "$wt" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
    [[ "$git_dir" == "$common_dir" ]]
}

# Refresh remote-tracking refs so deleted branches are reflected locally.
refresh_remotes() {
    git fetch --all --prune --quiet 2>&1 || \
        echo "warn: fetch --prune failed; results may be stale" >&2
}

# Classify a worktree by its upstream state.
# Echoes one of: GONE | UNPUSHED | NO_UPSTREAM | OK | DETACHED
classify_worktree() {
    local branch_ref="$1"
    if [[ "$branch_ref" == "DETACHED" ]]; then
        echo "DETACHED"; return
    fi
    local branch="${branch_ref#refs/heads/}"
    local matched="" remote
    while IFS= read -r remote; do
        [[ -z "$remote" ]] && continue
        if git show-ref --verify --quiet "refs/remotes/$remote/$branch"; then
            matched="$remote/$branch"; break
        fi
    done < <(git remote)
    if [[ -n "$matched" ]]; then
        echo "OK"; return
    fi
    local upstream
    upstream=$(git for-each-ref --format='%(upstream:short)' "$branch_ref" 2>/dev/null)
    if [[ -z "$upstream" ]]; then
        echo "NO_UPSTREAM"; return
    fi
    if ! git show-ref --verify --quiet "refs/remotes/$upstream"; then
        echo "GONE"; return
    fi
    echo "UNPUSHED"
}

# Emit "path\tbranch_ref" rows for every worktree (DETACHED for headless).
enumerate_worktrees() {
    git worktree list --porcelain | awk '
        /^worktree / { wt=$2 }
        /^branch /   { print wt"\t"$2 }
        /^detached/  { print wt"\tDETACHED" }
    '
}

# Pretty-print one worktree row.
print_row() {
    printf "  %-95s  %s\n" "$1" "${2} → ${3:-<none>}"
}

# True when some remote has a branch named $1.
on_some_remote() {
    local remote
    while IFS= read -r remote; do
        [[ -n "$remote" ]] && git show-ref --verify --quiet "refs/remotes/$remote/$1" && return 0
    done < <(git remote)
    return 1
}

# Populate the global state arrays.
declare -ga gone=() no_upstream=() unpushed=() ok=() detached=() gone_branches=()
scan_all() {
    gone=(); no_upstream=(); unpushed=(); ok=(); detached=(); gone_branches=()

    while IFS=$'\t' read -r wt branch_ref; do
        local state branch upstream
        state=$(classify_worktree "$branch_ref")
        branch="${branch_ref#refs/heads/}"
        [[ "$branch_ref" == "DETACHED" ]] && branch=""
        upstream=$(git for-each-ref --format='%(upstream:short)' "$branch_ref" 2>/dev/null || true)
        local row="${wt}|${branch}|${upstream}"
        case "$state" in
            GONE)        gone+=("$row") ;;
            NO_UPSTREAM) no_upstream+=("$row") ;;
            UNPUSHED)    unpushed+=("$row") ;;
            OK)          ok+=("$row") ;;
            DETACHED)    detached+=("$row") ;;
        esac
    done < <(enumerate_worktrees)

    # Dangling branches: local branches with no attached worktree, where one
    # of the following is true:
    #   1. Their configured upstream ref no longer exists (PR merged, branch
    #      deleted on remote).
    #   2. Their name matches the agent timestamp pattern `*/YYYYMMDD-HHMMSS`
    #      and they have no remote sibling — these are throwaway branches.
    # Meaningful branches that were never pushed (dependabot/*, feature names,
    # one-off experiments) are left alone — they belong to humans.
    local wt_branches
    wt_branches=$(git worktree list --porcelain | awk '/^branch / { sub("refs/heads/","",$2); print $2 }')
    while IFS='|' read -r br up_short up_full; do
        [[ -z "$br" ]] && continue
        # Skip if checked out by some worktree.
        if [[ -n "$wt_branches" ]] && grep -qFx "$br" <<< "$wt_branches"; then
            continue
        fi
        # Rule 1: upstream config points to a now-missing ref.
        local is_gone="false"
        if [[ -n "$up_full" ]] && ! git show-ref --verify --quiet "$up_full"; then
            is_gone="true"
        fi
        # Rule 2: timestamp pattern AND no remote sibling.
        local is_timestamp="false"
        if [[ "$br" =~ /[0-9]{8}-[0-9]{6}$ ]] && ! on_some_remote "$br"; then
            is_timestamp="true"
        fi
        if [[ "$is_gone" == "true" || "$is_timestamp" == "true" ]]; then
            gone_branches+=("${br}|${up_short:-<none>}")
        fi
    done < <(git for-each-ref --format='%(refname:short)|%(upstream:short)|%(upstream)' refs/heads/)
}

# ---------------- finished work the remote still carries ----------------

# A repo with delete_branch_on_merge off keeps every merged branch on the
# remote, so "upstream gone" never comes true there and nothing was ever
# pruned. The PR itself says whether the work is over.
#
# Every worktree, whatever ended it, goes through release() in the daily sweep's
# script: it keeps uncommitted work, git-ignored secrets and live sessions. The
# force-remove used here before erased uncommitted files without saying so.
PRUNER_DIR="${PRUNER_DIR:-$HOME/.claude/scripts}"

# branch -> "<head oid>:<pr number> ..." newest first / "OPEN|CLOSED:<number>"
# on_github: tips GitHub has, so deleting the local branch loses nothing.
declare -gA pr_merged=() pr_other=() on_github=()
default_branch=""

# Read the PRs of every local branch, 50 branches a query. Any failure leaves
# default_branch empty, and then no branch is judged: an unseen open PR must
# never look like finished work.
load_prs() {
    pr_merged=(); pr_other=(); on_github=(); default_branch=""
    local repo queries query rows br state oid num
    repo=$(gh repo view --json nameWithOwner,defaultBranchRef \
        --jq '"\(.nameWithOwner) \(.defaultBranchRef.name)"' 2>/dev/null) || repo=""
    if [[ -z "$repo" ]]; then
        echo "warn: GitHub repo not readable; merged PRs not checked" >&2
        return 0
    fi
    queries=$(git for-each-ref --format='%(objectname) %(refname:lstrip=2)' refs/heads/ | jq -Rnr --arg repo "${repo%% *}" '
        ($repo / "/") as [$owner, $name] | [inputs] as $all
        | range(0; $all | length; 50) as $i
        | $all[$i:$i + 50] | to_entries
        | map("o\(.key): object(oid: \(.value | split(" ")[0] | @json)) { oid }"
            + " b\(.key): pullRequests(headRefName: \(.value | split(" ")[1] | @json), first: 20,"
            + " orderBy: {field: CREATED_AT, direction: DESC}) { nodes { headRefName state headRefOid number } }")
        | "query { repository(owner: \($owner | @json), name: \($name | @json)) { \(join(" ")) } }"')
    while IFS= read -r query; do
        [[ -z "$query" ]] && continue
        if ! rows=$(gh api graphql -f query="$query" \
            --jq '.data.repository[] | select(. != null)
                | if .oid then ["-", "ON_GITHUB", .oid, 0]
                  else .nodes[] | [.headRefName, .state, .headRefOid, .number] end | @tsv' 2>/dev/null); then
            echo "warn: PR lookup failed; merged PRs not checked" >&2
            return 0
        fi
        while IFS=$'\t' read -r br state oid num; do
            [[ -z "$br" ]] && continue
            if [[ "$state" == "ON_GITHUB" ]]; then
                on_github[$oid]=1
            elif [[ "$state" == "MERGED" ]]; then
                pr_merged[$br]+="$oid:$num "
            elif [[ "$state" == "OPEN" || -z "${pr_other[$br]:-}" ]]; then
                pr_other[$br]="$state:$num"
            fi
        done <<< "$rows"
    done <<< "$queries"
    default_branch="${repo#* }"
}

# True when the default branch of some remote already has every change of $1
# under another commit. Merge commits cannot be compared, so they mean no.
same_changes_in_default() {
    local remote base
    while IFS= read -r remote; do
        base="refs/remotes/$remote/$default_branch"
        git show-ref --verify --quiet "$base" || continue
        [[ -z "$(git rev-list --merges --max-count=1 "$base..$1")" ]] || continue
        grep -q '^+' <<< "$(git cherry "$base" "$1")" || return 0
    done < <(git remote)
    return 1
}

# Say whether branch $1 is over: "spent|<why>", "held|<why>" when it looks
# finished but still holds something, or nothing when it is simply in use.
#
# A PR that was rebased leaves the local branch on its old commits, which are
# not in the merged head. They were pushed once, so GitHub still has them, and
# that is the question here: would deleting the branch lose a commit?
judge_branch() {
    local br="$1" tip pair alone over=""
    [[ -z "$default_branch" || "$br" == "$default_branch" ]] && return 0
    [[ "${pr_other[$br]:-}" == OPEN:* ]] && return 0
    tip=$(git rev-parse --verify --quiet "refs/heads/$br") || return 0
    if [[ -n "${pr_merged[$br]:-}" ]]; then
        for pair in ${pr_merged[$br]}; do
            if [[ "$tip" == "${pair%%:*}" ]] || git merge-base --is-ancestor "$tip" "${pair%%:*}" 2>/dev/null; then
                echo "spent|PR #${pair#*:} merged"; return 0
            fi
        done
        pair="${pr_merged[$br]%% *}"
        over="PR #${pair#*:} merged"
    elif [[ -n "${pr_other[$br]:-}" ]]; then
        over="PR #${pr_other[$br]#*:} closed"
    elif on_some_remote "$br"; then
        return 0
    fi
    # Without a PR this is a branch pushed under another name, or one whose
    # remote copy was deleted: a branch still on a remote returned above.
    if [[ -n "${on_github[$tip]:-}" ]]; then
        echo "spent|${over:-no PR}, commits are on GitHub"; return 0
    fi
    alone=$(git rev-list --count "$tip" --not --remotes) || return 0
    if [[ -z "$over" && "$alone" == "0" ]]; then
        echo "spent|no commits of its own"
    elif same_changes_in_default "$tip"; then
        echo "spent|${over:-no PR}, same changes are in $default_branch"
    else
        echo "held|${over:-no PR}, $alone commit(s) never pushed"
    fi
}

# Read worktree paths on stdin; print "path<TAB>idle days<TAB>over or -<TAB>verdict".
# $1 is check (touch nothing) or remove, $2 the reason the sweep log records.
release_worktrees() {
    python3 -I -c '
import sys, time
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import __prune_worker_worktrees as sweep
for line in sys.stdin:
    path, now = Path(line.rstrip("\n")), time.time()
    try:
        moved = sweep.moved(path)
        idle, over = int((now - moved) / sweep.DAY) if moved else 0, sweep.over(path, now) or "-"
        verdict = sweep.release(path, sys.argv[3], dry=sys.argv[2] != "remove")
    except Exception as error:
        idle, over, verdict = 0, "-", "kept: " + str(error)[:120]
    print(path, idle, over, " ".join(verdict.split()), sep="\t", flush=True)
' "$PRUNER_DIR" "$1" "${2:-manual prune}"
}

# Fill finished (kind|worktree|branch|why) and held (name|why), and take their
# rows out of the other sections. Kinds: FW worktree and branch, FK worktree
# only because its branch still holds something, BR branch.
declare -ga finished=() held=()
scan_finished() {
    finished=(); held=()
    load_prs
    local row wt branch why verdict idle over judged paths=""
    local upstream
    local -A claimed=() ended=()
    for row in "${gone[@]}"; do
        ended[${row%%|*}]="upstream gone"
    done
    # Never pushed and nothing ahead of its upstream: no commit to lose.
    for row in "${unpushed[@]}"; do
        IFS='|' read -r wt branch upstream <<< "$row"
        [[ "$(git -C "$wt" rev-list --count "${upstream}..HEAD" 2>/dev/null)" == "0" ]] && ended[$wt]="no commits of its own"
    done
    for row in "${gone[@]}" "${no_upstream[@]}" "${unpushed[@]}" "${ok[@]}" "${detached[@]}"; do
        is_main_worktree "${row%%|*}" || paths+="${row%%|*}"$'\n'
    done
    if [[ -n "$paths" ]]; then
        while IFS=$'\t' read -r wt idle over verdict; do
            branch=$(git -C "$wt" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
            judged=""
            [[ -n "$branch" ]] && judged=$(judge_branch "$branch")
            why="${judged#*|}"
            # A new worktree has no commits of its own yet, so only a merged PR
            # ends it at once. Anything else must have been idle first.
            if [[ -n "${ended[$wt]:-}" ]]; then
                why="${ended[$wt]}"
            elif [[ "$judged" != "spent|PR "* ]]; then
                if [[ "$over" == "-" && ( -n "$branch" || "$idle" -lt 2 ) ]]; then
                    [[ "$judged" == held* ]] && { held+=("$wt|$why"); claimed[$wt]=1; }
                    continue
                fi
                why="idle $idle days${why:+, $why}"
            fi
            claimed[$wt]=1
            if [[ "$verdict" != "removed" ]]; then
                held+=("$wt|$why, ${verdict#kept: }")
            elif [[ "$judged" == spent* || -z "$branch" || -n "${ended[$wt]:-}" ]]; then
                finished+=("FW|$wt|$branch|$why")
            else
                finished+=("FK|$wt|$branch|$why, branch stays")
            fi
        done < <(printf '%s' "$paths" | release_worktrees check || echo "warn: worktree check failed; worktrees not judged" >&2)
    fi

    local taken
    taken=$(git worktree list --porcelain | sed -n 's|^branch refs/heads/||p'; printf '%s\n' "${gone_branches[@]%%|*}")
    while IFS= read -r branch; do
        grep -qFx -- "$branch" <<< "$taken" && continue
        judged=$(judge_branch "$branch")
        case "$judged" in
            spent*) finished+=("BR||$branch|${judged#*|}") ;;
            held*)  held+=("$branch|${judged#*|}") ;;
        esac
    done < <(git for-each-ref --format='%(refname:lstrip=2)' refs/heads/)

    local -n section
    for section in gone no_upstream unpushed ok detached; do
        local -a keep=()
        for row in "${section[@]}"; do
            [[ -n "${claimed[${row%%|*}]:-}" ]] || keep+=("$row")
        done
        section=("${keep[@]}")
    done
}

print_held() {
    local row
    for row in "${held[@]}"; do
        printf "  %-95s  %s\n" "${row%%|*}" "${row#*|}"
    done
}

# ---------------- list ----------------

cmd_list() {
    scan_all
    scan_finished
    echo
    echo "=== FINISHED — prune offers these (${#finished[@]}) ==="
    local kind
    for row in "${finished[@]}"; do
        IFS='|' read -r kind wt branch why <<< "$row"
        printf "  %-95s  %s\n" "${wt:-$branch}" "$why"
    done

    echo
    echo "=== KEPT — looks finished but holds something (${#held[@]}) ==="
    print_held

    echo
    echo "=== UPSTREAM GONE — worktrees (${#gone[@]}) ==="
    local row
    for row in "${gone[@]}"; do
        IFS='|' read -r wt branch upstream <<< "$row"
        print_row "$wt" "$branch" "$upstream"
    done

    echo
    echo "=== DANGLING BRANCHES — no worktree, no remote sibling (${#gone_branches[@]}) ==="
    for row in "${gone_branches[@]}"; do
        IFS='|' read -r br up <<< "$row"
        printf "  %-95s  %s\n" "$br" "→ $up"
    done

    echo
    echo "=== UNPUSHED — branch never pushed (${#unpushed[@]}) ==="
    for row in "${unpushed[@]}"; do
        IFS='|' read -r wt branch upstream <<< "$row"
        print_row "$wt" "$branch" "$upstream"
    done

    echo
    echo "=== NO UPSTREAM (${#no_upstream[@]}) ==="
    for row in "${no_upstream[@]}"; do
        IFS='|' read -r wt branch upstream <<< "$row"
        print_row "$wt" "$branch" "$upstream"
    done

    echo
    echo "=== DETACHED HEAD (${#detached[@]}) ==="
    for row in "${detached[@]}"; do
        IFS='|' read -r wt _ _ <<< "$row"
        printf "  %s\n" "$wt"
    done

    echo
    echo "=== HEALTHY (${#ok[@]}) ==="
    for row in "${ok[@]}"; do
        IFS='|' read -r wt branch upstream <<< "$row"
        print_row "$wt" "$branch" "$upstream"
    done
    echo
}

# ---------------- prune ----------------

# Ask y/n/a/q. Sets global REPLY_CHOICE.
# Args: $1=idx, $2=total, $3=kind(FW|FK|BR), $4=wt, $5=branch, $6=upstream
REPLY_CHOICE=""
prompt_one() {
    local idx="$1" total="$2" kind="$3" wt="$4" branch="$5" upstream="$6"
    local header
    if [[ "$kind" != "BR" ]]; then
        header="[$idx/$total] (worktree) $wt"
    else
        header="[$idx/$total] (branch)   $branch"
    fi
    while true; do
        printf "%s\n        branch:   %s → %s\n        prune? [y]es [n]o [a]ll [q]uit: " \
            "$header" "$branch" "$upstream" >&2
        local ans=""
        if ! read -r ans </dev/tty; then
            REPLY_CHOICE="q"; echo >&2; return
        fi
        case "$ans" in
            y|Y|yes)  REPLY_CHOICE="y"; return ;;
            n|N|no)   REPLY_CHOICE="n"; return ;;
            a|A|all)  REPLY_CHOICE="a"; return ;;
            q|Q|quit) REPLY_CHOICE="q"; return ;;
            *)        echo "  (please answer y, n, a, or q)" >&2 ;;
        esac
    done
}

# Delete a local branch and print the commit that brings it back.
delete_branch() {
    local tip
    tip=$(git rev-parse --short "refs/heads/$1" 2>/dev/null || true)
    if git branch -D -- "$1" >/dev/null 2>&1; then
        echo "deleted branch: $1 (was $tip)"
    else
        echo "failed to delete branch: $1" >&2
    fi
}

# Remove a finished worktree through the sweep's own check, which runs again
# here because the prompts may have taken a while.
remove_finished_entry() {
    local kind="$1" wt="$2" branch="$3" why="$4" verdict
    if is_main_worktree "$wt"; then
        echo "REFUSING to remove main worktree: $wt" >&2
        return
    fi
    verdict=$(printf '%s\n' "$wt" | release_worktrees remove "$why" | cut -f4) || verdict=""
    if [[ "$verdict" != "removed" ]]; then
        echo "kept worktree: $wt (${verdict#kept: })" >&2
        return
    fi
    echo "removed worktree: $wt"
    [[ "$kind" == "FW" && -n "$branch" ]] && delete_branch "$branch"
    return 0
}

cmd_prune() {
    scan_all
    scan_finished

    local candidates=()
    local row
    for row in "${gone_branches[@]}"; do
        IFS='|' read -r br up <<< "$row"
        candidates+=("BR||$br|$up")
    done
    candidates+=("${finished[@]}")

    if [[ ${#held[@]} -gt 0 ]]; then
        echo "Kept, look at these yourself (${#held[@]}):"
        print_held
        echo
    fi
    if [[ ${#candidates[@]} -eq 0 ]]; then
        echo "nothing to prune"
        return
    fi

    # Count by kind for the summary line.
    local wt_total=0 br_total=0
    for row in "${candidates[@]}"; do
        IFS='|' read -r kind _ _ _ <<< "$row"
        if [[ "$kind" == "BR" ]]; then br_total=$((br_total + 1)); else wt_total=$((wt_total + 1)); fi
    done

    local repo_top
    repo_top=$(git rev-parse --show-toplevel 2>/dev/null || echo "?")
    echo "Repo: $repo_top"
    echo "Found ${#candidates[@]} prune candidate(s): ${wt_total} worktree(s), ${br_total} branch(es)."
    local i=0
    for row in "${candidates[@]}"; do
        i=$((i + 1))
        IFS='|' read -r kind wt branch upstream <<< "$row"
        if [[ "$kind" != "BR" ]]; then
            printf "  %d. (worktree) %s\n        branch: %s → %s\n" "$i" "$wt" "$branch" "$upstream"
        else
            printf "  %d. (branch)   %s → %s\n" "$i" "$branch" "$upstream"
        fi
    done
    echo

    local selected=()
    local accept_all="false"
    local total=${#candidates[@]}
    i=0
    for row in "${candidates[@]}"; do
        i=$((i + 1))
        IFS='|' read -r kind wt branch upstream <<< "$row"
        if [[ "$accept_all" == "true" ]]; then
            selected+=("$row"); continue
        fi
        prompt_one "$i" "$total" "$kind" "$wt" "$branch" "$upstream"
        case "$REPLY_CHOICE" in
            y) selected+=("$row") ;;
            n) ;;
            a) selected+=("$row"); accept_all="true" ;;
            q) echo "aborted by user" >&2; return ;;
        esac
    done

    if [[ ${#selected[@]} -eq 0 ]]; then
        echo "nothing selected"
        return
    fi

    echo
    echo "pruning ${#selected[@]} item(s)..."
    for row in "${selected[@]}"; do
        IFS='|' read -r kind wt branch upstream <<< "$row"
        case "$kind" in
            BR) delete_branch "$branch" ;;
            *)  remove_finished_entry "$kind" "$wt" "$branch" "$upstream" ;;
        esac
    done
    git worktree prune
}

# ---------------- sync ----------------

# Fast-forward a single worktree from its upstream ref. Lets git decide whether
# the merge is safe; only refuses when tracked changes would actually conflict.
sync_one() {
    local wt="$1" branch="$2" upstream="$3"
    if [[ ! -d "$wt" ]]; then
        echo "skip (missing): $wt" >&2; return
    fi

    local local_sha upstream_sha
    local_sha=$(git -C "$wt" rev-parse HEAD 2>/dev/null)
    upstream_sha=$(git -C "$wt" rev-parse "refs/remotes/$upstream" 2>/dev/null)
    if [[ "$local_sha" == "$upstream_sha" ]]; then
        echo "up-to-date: $wt ($branch)"; return
    fi
    if ! git -C "$wt" merge-base --is-ancestor "$local_sha" "$upstream_sha" 2>/dev/null; then
        local counts ahead behind
        counts=$(git -C "$wt" rev-list --left-right --count "$local_sha...$upstream_sha" 2>/dev/null)
        ahead=$(awk '{print $1}' <<< "$counts")
        behind=$(awk '{print $2}' <<< "$counts")
        echo "skip (diverged, ↑${ahead} ↓${behind}): $wt ($branch)" >&2
        return
    fi

    local err rc
    err=$(git -C "$wt" merge --ff-only "refs/remotes/$upstream" 2>&1)
    rc=$?
    if [[ $rc -eq 0 ]]; then
        echo "synced: $wt ($branch ← $upstream)"
    else
        local reason
        reason=$(grep -E 'would be overwritten|Your local changes|cannot pull|refusing' <<< "$err" | head -1)
        [[ -z "$reason" ]] && reason="$(head -1 <<< "$err")"
        echo "skip (merge refused: ${reason}): $wt ($branch)" >&2
    fi
}

cmd_sync() {
    scan_all
    local candidates=("${ok[@]}" "${unpushed[@]}")
    if [[ ${#candidates[@]} -eq 0 ]]; then
        echo "nothing to sync"
        return
    fi
    echo "syncing ${#candidates[@]} worktree(s)..."
    local row
    for row in "${candidates[@]}"; do
        IFS='|' read -r wt branch upstream <<< "$row"
        sync_one "$wt" "$branch" "$upstream"
    done
}

# ---------------- main ----------------

# Skip the dispatch when sourced (e.g. by tests) so functions can be exercised
# in isolation without touching remotes or the working tree.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    refresh_remotes

    case "$cmd" in
        list)  cmd_list ;;
        prune) cmd_prune ;;
        sync)  cmd_sync ;;
    esac
fi
