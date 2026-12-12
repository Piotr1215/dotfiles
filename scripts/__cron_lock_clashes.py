#!/usr/bin/env python3
# PROJECT: cron-manager
# Count cron runs that failed on "database is locked" in a time window, per job,
# split into the Taskwarrior lock group and everything else, plus the wrapper's
# recurrence preflights that hit the lock (they alert as taskwarrior-recurrence). It measures the
# CRON_LOCK=taskwarrior change (4bea32a1): before it, the four Taskwarrior
# writers hit the lock about 40 times a week. Reads the wrapper logs in
# ~/.local/state/cron-jobs (and their one rotated generation) only.
#
# Usage: __cron_lock_clashes.py --since 2026-12-12T12:50 [--until ISO] [--group taskwarrior]
# Exit 0 always; prints one SUMMARY line last.
import argparse, datetime as dt, pathlib, re, subprocess, collections

ap = argparse.ArgumentParser()
ap.add_argument('--since', required=True)
ap.add_argument('--until')
ap.add_argument('--group', default='taskwarrior')
a = ap.parse_args()
since = dt.datetime.fromisoformat(a.since).replace(tzinfo=None)
until = dt.datetime.fromisoformat(a.until).replace(tzinfo=None) if a.until else dt.datetime.now()
cron = subprocess.run(['crontab', '-l'], capture_output=True, text=True).stdout
members = {m[1] for m in re.finditer(rf'CRON_LOCK={re.escape(a.group)} .*?__cron_run\.sh (\S+) ', cron)}
state_dir = pathlib.Path.home() / '.local/state/cron-jobs'
stamp = re.compile(r'^\[(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)\]')
hits = collections.Counter()
recur = collections.Counter()
for log in state_dir.glob('*.log*'):
    if not re.search(r'\.log(\.1)?$', log.name):
        continue
    job = re.sub(r'\.log(\.1)?$', '', log.name)
    block, start = [], None
    for line in log.read_text(errors='replace').splitlines():
        m = stamp.match(line)
        if '=== run start:' in line and m:
            block, start = [], dt.datetime.strptime(m[1], '%Y-%m-%d %H:%M:%S')
        block.append(line)
        if m and 'recurrence expansion failed' in line and 'database is locked' in line:
            t = dt.datetime.strptime(m[1], '%Y-%m-%d %H:%M:%S')
            if since <= t < until:
                recur[job] += 1
        if 'run end:' in line and 'state=error' in line and start and since <= start < until:
            if any('database is locked' in b for b in block):
                hits[job] += 1
            start = None
group = sum(n for j, n in hits.items() if j in members)
other = sum(n for j, n in hits.items() if j not in members)
for job, n in hits.most_common():
    print(f"{job}: {n} failed runs{' (group ' + a.group + ')' if job in members else ''}")
for job, n in recur.most_common():
    print(f"{job}: {n} recurrence preflights locked{' (group ' + a.group + ')' if job in members else ''}")
print(f"SUMMARY: {a.group} group {group} locked-db failures, other jobs {other}, "
      f"recurrence preflights locked {sum(recur.values())}, "
      f"window {since:%Y-%m-%d %H:%M} to {until:%Y-%m-%d %H:%M}, members {','.join(sorted(members)) or 'none'}")
