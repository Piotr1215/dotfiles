#!/usr/bin/env bats

# Test suite for __git_manage_worktrees.sh
#
# Focus: the main (primary) worktree must NEVER be deletable. A regression here
# once did `rm -rf` on the loft-prod main clone via the prune fallback path.

SCRIPT="/home/decoder/dev/dotfiles/scripts/__git_manage_worktrees.sh"

setup() {
    TEST_DIR="$(mktemp -d)"
    MAIN="${TEST_DIR}/main"
    LINKED="${TEST_DIR}/linked"

    git init -q "$MAIN"
    git -C "$MAIN" -c user.email=t@t.io -c user.name=tester \
        commit -q --allow-empty -m init
    git -C "$MAIN" worktree add -q -b feature "$LINKED" >/dev/null 2>&1

    # The sweep logs what it removes; keep test rows out of the real log.
    export TEST_DIR MAIN LINKED SCRIPT XDG_STATE_HOME="${TEST_DIR}/state"
}

teardown() {
    [ -n "${TEST_DIR:-}" ] && rm -rf "$TEST_DIR"
}

@test "is_main_worktree tells the main worktree apart from a linked one" {
    run bash -c '
        cd "$MAIN"
        source "$SCRIPT"
        if is_main_worktree "$MAIN";   then echo "MAIN=main";     else echo "MAIN=linked";   fi
        if is_main_worktree "$LINKED"; then echo "LINKED=main";   else echo "LINKED=linked"; fi
    '
    [ "$status" -eq 0 ]
    [[ "$output" == *"MAIN=main"* ]]
    [[ "$output" == *"LINKED=linked"* ]]
}

@test "remove_finished_entry refuses the main worktree and leaves it intact" {
    run bash -c '
        cd "$MAIN"
        source "$SCRIPT"
        remove_finished_entry FW "$MAIN" "master" "test"
    '
    [ "$status" -eq 0 ]
    [[ "$output" == *"REFUSING to remove main worktree"* ]]
    # The real clone and its git dir must survive untouched.
    [ -d "$MAIN" ]
    [ -e "$MAIN/.git" ]
}

@test "remove_finished_entry still removes a genuine linked worktree" {
    run bash -c '
        cd "$MAIN"
        source "$SCRIPT"
        remove_finished_entry FW "$LINKED" "feature" "test"
    '
    [ "$status" -eq 0 ]
    [[ "$output" == *"removed worktree"* ]]
    [ ! -d "$LINKED" ]
}

@test "is_main_worktree is not fooled by a trailing slash on the main path" {
    run bash -c '
        cd "$MAIN"
        source "$SCRIPT"
        if is_main_worktree "$MAIN/"; then echo "guarded"; else echo "UNGUARDED"; fi
    '
    [ "$status" -eq 0 ]
    [[ "$output" == *"guarded"* ]]
}

# ---- finished work whose remote branch survives the merge ----

# A repo with an origin that keeps merged branches, a fake gh that serves
# $PRS ("branch state oid number" lines), and a stub of the sweep's check.
setup_remote() {
    git -C "$MAIN" config user.email t@t.io
    git -C "$MAIN" config user.name tester
    git -C "$MAIN" branch -M main
    git clone -q --bare "$MAIN" "$TEST_DIR/origin.git"
    git -C "$TEST_DIR/origin.git" branch -q -D feature
    git -C "$MAIN" remote add origin "$TEST_DIR/origin.git"
    git -C "$MAIN" fetch -q origin
    export PRS="$TEST_DIR/prs" PRUNER_DIR="$TEST_DIR/sweep" PATH="$TEST_DIR/bin:$PATH"
    : > "$PRS"
    mkdir -p "$TEST_DIR/bin" "$PRUNER_DIR"
    cat > "$TEST_DIR/bin/gh" <<'GH'
#!/usr/bin/env bash
[ -n "${GH_DOWN:-}" ] && exit 1
case "$1" in
    repo) echo "acme/widgets main" ;;
    api)  [ -n "${GRAPHQL_DOWN:-}" ] && exit 1; tr ' ' '\t' < "$PRS" ;;
esac
GH
    chmod +x "$TEST_DIR/bin/gh"
    cat > "$PRUNER_DIR/__prune_worker_worktrees.py" <<'PY'
import os, subprocess, time
DAY = 86400
IDLE = float(os.environ.get('IDLE_DAYS', '0'))
def moved(path): return time.time() - IDLE * DAY - 60
def over(path, now): return 'idle' if IDLE >= 14 else None
def release(path, why, dry=False, now=None):
    if (path / 'work.txt').exists(): return 'kept: uncommitted work'
    if not dry: subprocess.run(['git', '-C', str(path), 'worktree', 'remove', '--force', str(path)], check=True)
    return 'removed'
PY
}

# Branch $1 with $2 commits, pushed, whose PR number $4 is in state $3.
pushed_branch() {
    git -C "$MAIN" checkout -q -b "$1" main
    for _ in $(seq "$2"); do git -C "$MAIN" commit -q --allow-empty -m "$1"; done
    git -C "$MAIN" push -q -u origin "$1"
    echo "$1 $3 $(git -C "$MAIN" rev-parse HEAD) $4" >> "$PRS"
    git -C "$MAIN" checkout -q main
}

scan() {
    run bash -c 'cd "$MAIN"; source "$SCRIPT"; scan_all; scan_finished
        printf "FIN %s\n" "${finished[@]}"; printf "HELD %s\n" "${held[@]}"; printf "OK %s\n" "${ok[@]}"'
    [ "$status" -eq 0 ]
}

@test "a merged PR ends its branch even when the remote branch survives" {
    setup_remote
    pushed_branch done/one 2 MERGED 7
    scan
    [[ "$output" == *"FIN BR||done/one|PR #7 merged, nothing unpushed"* ]]
}

@test "a branch behind its merged PR is finished too" {
    setup_remote
    pushed_branch done/behind 3 MERGED 8
    git -C "$MAIN" branch -q -f done/behind done/behind~1
    scan
    [[ "$output" == *"FIN BR||done/behind|PR #8 merged, nothing unpushed"* ]]
}

@test "commits made after the merge keep the branch" {
    setup_remote
    pushed_branch done/extra 1 MERGED 9
    git -C "$MAIN" checkout -q done/extra
    git -C "$MAIN" commit -q --allow-empty -m later
    git -C "$MAIN" checkout -q main
    scan
    [[ "$output" == *"HELD done/extra|PR #9 merged, 1 commit(s) never pushed"* ]]
    [[ "$output" != *"FIN BR||done/extra"* ]]
}

@test "an open PR keeps a branch only while it has unpushed commits" {
    setup_remote
    pushed_branch review 1 OPEN 11
    scan
    [[ "$output" == *"FIN BR||review|PR #11 open, nothing unpushed"* ]]
    git -C "$MAIN" checkout -q review
    git -C "$MAIN" commit -q --allow-empty -m more
    git -C "$MAIN" checkout -q main
    scan
    [[ "$output" == *"HELD review|PR #11 open, 1 commit(s) never pushed"* ]]
}

@test "the default branch is never finished, even as the head of a merged PR" {
    setup_remote
    echo "main MERGED $(git -C "$MAIN" rev-parse main) 12" >> "$PRS"
    git -C "$MAIN" checkout -q -b elsewhere
    scan
    [[ "$output" != *"FIN BR||main"* ]]
}

@test "never pushed commits are kept with the reason, empty branches go" {
    setup_remote
    git -C "$MAIN" checkout -q -b local-only
    git -C "$MAIN" commit -q --allow-empty -m mine
    git -C "$MAIN" checkout -q main
    git -C "$MAIN" branch -q empty main
    scan
    [[ "$output" == *"HELD local-only|no PR, 1 commit(s) never pushed"* ]]
    [[ "$output" == *"FIN BR||empty|no PR, nothing unpushed"* ]]
}

@test "a pushed branch without a PR goes" {
    setup_remote
    pushed_branch wip 1 MERGED 1
    : > "$PRS"
    scan
    [[ "$output" == *"FIN BR||wip|no PR, nothing unpushed"* ]]
}

@test "nothing is judged when GitHub cannot be read" {
    setup_remote
    pushed_branch done/one 1 MERGED 7
    git -C "$MAIN" branch -q empty main
    GH_DOWN=1 scan
    [[ "$output" != *"FIN BR"* ]]
    GRAPHQL_DOWN=1 scan
    [[ "$output" != *"FIN BR"* ]]
}

@test "a merged worktree is finished, one with uncommitted work is kept" {
    setup_remote
    pushed_branch done/wt 1 MERGED 14
    pushed_branch done/dirty 1 MERGED 15
    git -C "$MAIN" worktree add -q "$TEST_DIR/wt" done/wt
    git -C "$MAIN" worktree add -q "$TEST_DIR/dirty" done/dirty
    touch "$TEST_DIR/dirty/work.txt"
    scan
    [[ "$output" == *"FIN FW|$TEST_DIR/wt|done/wt|PR #14 merged, nothing unpushed"* ]]
    [[ "$output" == *"HELD $TEST_DIR/dirty|PR #15 merged, nothing unpushed, uncommitted work"* ]]
    [[ "$output" != *"OK $TEST_DIR/wt"* ]]
}

@test "a new worktree stays, an old one with own commits loses only the copy" {
    setup_remote
    scan
    [[ "$output" != *"$LINKED"* ]]
    git -C "$LINKED" commit -q --allow-empty -m mine
    IDLE_DAYS=20 scan
    [[ "$output" == *"FIN FK|$LINKED|feature|"*"branch stays"* ]]
}

@test "a finished entry loses its branch only when the branch is spent" {
    setup_remote
    git -C "$LINKED" commit -q --allow-empty -m mine
    pushed_branch done/wt 1 MERGED 14
    git -C "$MAIN" worktree add -q "$TEST_DIR/wt" done/wt
    run bash -c 'cd "$MAIN"; source "$SCRIPT"
        remove_finished_entry FW "$TEST_DIR/wt" done/wt "PR #14 merged"
        remove_finished_entry FK "$LINKED" feature "idle"
        remove_finished_entry FW "$MAIN" main "never"'
    [ "$status" -eq 0 ]
    [ ! -d "$TEST_DIR/wt" ]
    [ ! -d "$LINKED" ]
    [ -d "$MAIN/.git" ]
    [[ "$output" == *"deleted branch: done/wt (was "* ]]
    [[ "$output" == *"REFUSING to remove main worktree"* ]]
    git -C "$MAIN" show-ref --verify --quiet refs/heads/feature
    run git -C "$MAIN" show-ref --verify --quiet refs/heads/done/wt
    [ "$status" -ne 0 ]
}

@test "a gone upstream ends a worktree, but uncommitted work still keeps it" {
    setup_remote
    pushed_branch gone/clean 1 MERGED 20
    pushed_branch gone/dirty 1 MERGED 21
    git -C "$MAIN" worktree add -q "$TEST_DIR/clean" gone/clean
    git -C "$MAIN" worktree add -q "$TEST_DIR/dirty" gone/dirty
    touch "$TEST_DIR/dirty/work.txt"
    git -C "$TEST_DIR/origin.git" branch -q -D gone/clean gone/dirty
    git -C "$MAIN" fetch -q --prune
    scan
    [[ "$output" == *"FIN FW|$TEST_DIR/clean|gone/clean|upstream gone"* ]]
    [[ "$output" == *"HELD $TEST_DIR/dirty|upstream gone, uncommitted work"* ]]
    [[ "$output" != *"FIN FW|$TEST_DIR/dirty"* ]]
}

@test "work that appears after the prompt still keeps the worktree" {
    setup_remote
    touch "$LINKED/work.txt"
    run bash -c 'cd "$MAIN"; source "$SCRIPT"; remove_finished_entry FW "$LINKED" feature "test"'
    [[ "$output" == *"kept worktree: $LINKED (uncommitted work)"* ]]
    [ -f "$LINKED/work.txt" ]
    git -C "$MAIN" show-ref --verify --quiet refs/heads/feature
}

@test "old commits of a rebased or closed PR go once GitHub has them" {
    setup_remote
    pushed_branch rebased 1 MERGED 30
    pushed_branch closed 1 CLOSED 31
    git -C "$MAIN" checkout -q rebased
    git -C "$MAIN" commit -q --allow-empty --amend -m "before the rebase"
    git -C "$MAIN" checkout -q main
    scan
    [[ "$output" == *"HELD rebased|PR #30 merged, 1 commit(s) never pushed"* ]]
    echo "- ON_GITHUB $(git -C "$MAIN" rev-parse rebased) 0" >> "$PRS"
    echo "- ON_GITHUB $(git -C "$MAIN" rev-parse closed) 0" >> "$PRS"
    scan
    [[ "$output" == *"FIN BR||rebased|PR #30 merged, nothing unpushed"* ]]
    [[ "$output" == *"FIN BR||closed|PR #31 closed, nothing unpushed"* ]]
}

@test "a branch pushed under another name goes once GitHub has its commits" {
    setup_remote
    git -C "$MAIN" checkout -q -b scratch main
    git -C "$MAIN" commit -q --allow-empty -m scratch
    git -C "$MAIN" checkout -q main
    scan
    [[ "$output" == *"HELD scratch|no PR, 1 commit(s) never pushed"* ]]
    echo "- ON_GITHUB $(git -C "$MAIN" rev-parse scratch) 0" > "$PRS"
    scan
    [[ "$output" == *"FIN BR||scratch|no PR, nothing unpushed"* ]]
}

@test "an open PR worktree goes after an idle day, not while it is fresh" {
    setup_remote
    pushed_branch review 1 OPEN 40
    git -C "$MAIN" worktree add -q "$TEST_DIR/wt" review
    scan
    [[ "$output" != *"$TEST_DIR/wt|review|PR"* ]]
    [[ "$output" == *"OK $TEST_DIR/wt|review"* ]]
    IDLE_DAYS=1 scan
    [[ "$output" == *"FIN FW|$TEST_DIR/wt|review|idle 1 day(s), PR #40 open, nothing unpushed"* ]]
}

@test "a change that reached main under another commit is finished" {
    setup_remote
    git -C "$MAIN" checkout -q -b picked
    echo change > "$MAIN/file"
    git -C "$MAIN" add file
    git -C "$MAIN" commit -q -m picked
    git -C "$MAIN" checkout -q -b landing main
    git -C "$MAIN" commit -q --allow-empty -m other
    git -C "$MAIN" cherry-pick picked >/dev/null
    git -C "$MAIN" update-ref refs/remotes/origin/main landing
    git -C "$MAIN" checkout -q main
    scan
    [[ "$output" == *"FIN BR||picked|no PR, its changes are merged"* ]]
}
