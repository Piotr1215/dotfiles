#!/usr/bin/env bash
# PROJECT: cron-manager
#
# Run a cron job only while Piotr is at work. Some jobs exist only for his work
# day or hand their result to Gordon, who is off when Piotr is (Piotr, 19 Dec
# 2026: "gordon will not come back", "2 weeks off"). Away means `ufp home`: the
# flag file, the same one __kendra_fn.py away reads, tested here without
# starting Python on every tick. PTO is no second switch, it only makes the
# computer start in ufp home. The jobs come back at `ufp work`, with nothing to
# undo here.
#
# Usage in crontab, inside the state wrapper:
#   ... __cron_run.sh <job> -- __cron_at_work.sh <command...>
#
# Exit 75 while away: the job reads as skipped, neither late nor failed, and
# __cron_every.sh does not count it as done. __cron_run.sh sees this gate on its
# own command line and ends a paused tick before it starts anything; the test
# here covers a run without that wrapper.
set -eo pipefail

if [ $# -eq 0 ]; then
    echo "usage: $(basename "$0") <command...>" >&2
    exit 64
fi

if [ -e "${KENDRA_FN_TIMEOFF_FLAG:-/tmp/timeoff_mode}" ]; then
    echo "away (ufp home): runs again at ufp work"
    exit 75
fi
exec "$@"
