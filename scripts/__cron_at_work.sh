#!/usr/bin/env bash
# PROJECT: cron-manager
#
# Run a cron job only while Piotr is at work. Some jobs exist only for his work
# day or hand their result to Gordon, who is off when Piotr is (Piotr, 19 Dec
# 2026: "gordon will not come back", "2 weeks off"). Away means `ufp home`, as
# __kendra_fn.py away reads it. PTO is no second switch, it only makes the
# computer start in ufp home. The jobs come back at `ufp work`, with nothing to
# undo here.
#
# Usage in crontab, inside the state wrapper:
#   ... __cron_run.sh <job> -- __cron_at_work.sh <command...>
#
# Exit 75 while away: __cron_run.sh records "skipped" with the reason, so the
# job reads as neither late nor failed, and __cron_every.sh does not count it as
# done. If the away check itself breaks, the job runs.
set -eo pipefail

if [ $# -eq 0 ]; then
    echo "usage: $(basename "$0") <command...>" >&2
    exit 64
fi

if reason=$("${AWAY_BIN:-$HOME/.claude/scripts/__kendra_fn.py}" away 2>/dev/null); then
    echo "away (${reason}): runs again at ufp work"
    exit 75
fi
exec "$@"
