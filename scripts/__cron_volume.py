#!/usr/bin/env python3
# PROJECT: cron-manager
"""Check cron input counts for missing reports and sustained drops.

Jobs with no counts are unverified; three missing counts after five reports
are blind; fewer than twelve counts are learning, unless five or more never
varied. For the rest, compare the
last two counts with a floor from up to thirty preceding counts: the XmR
lower limit, capped at half the median. Two counts below a floor of
1 or more are blind. Reminders are counted but not judged.
"""

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import subprocess
import statistics
import sys
import tempfile


# Read the crontab without modifying it, or use a supplied fixture.
def read_crontab():
    if 'CRON_VOLUME_CRONTAB' in os.environ:
        return Path(os.environ['CRON_VOLUME_CRONTAB']).read_text()
    return subprocess.run(['crontab', '-l'], check=True, capture_output=True, text=True).stdout


# Find each distinct wrapper job while ignoring comments and the sweep mode.
def cron_jobs(crontab):
    jobs = set()
    for line in crontab.splitlines():
        if line.lstrip().startswith('#'):
            continue
        for match in re.finditer(r'(?<![\w.-])__cron_run\.sh[\'"]?\s+([^\s;|&]+)', line):
            job = match.group(1).strip("'\"")
            if job != '--sweep-stale':
                jobs.add(job)
    return sorted(jobs)


# Read valid history rows; a missing history means no reports yet.
def read_counts(path):
    try:
        with path.open() as source:
            rows = []
            for line in source:
                try:
                    row = json.loads(line)
                except ValueError:
                    continue
                if (isinstance(row, dict) and 'count' in row
                        and (row['count'] is None or type(row['count']) is int)):
                    rows.append(row['count'])
            return rows
    except FileNotFoundError:
        return []


# Apply verdict rules in priority order to the valid rows.
def verdict(rows):
    numeric = [count for count in rows if type(count) is int]
    n = len(numeric)
    if not n:
        return 'unverified', 'reports no count'
    if len(rows) >= 3 and rows[-3:] == [None, None, None]:
        earlier = sum(type(count) is int for count in rows[:-3])
        if earlier >= 5:
            return 'blind', f'stopped reporting a count: its last 3 runs gave none after {earlier} counted runs'
    # A count that never varied, such as a fixed exam size, has nothing left to
    # learn after 5 runs, which matters for weekly jobs. The latest two are
    # left out of that test so a drop in them is judged, not learned.
    flat = n >= 5 and len(set(numeric[:-2])) == 1
    if n < 12 and not flat:
        return 'learning', f'{n} of 12 counted runs'
    baseline = numeric[-32:-2]
    a, b = numeric[-2:]
    mean = sum(baseline) / len(baseline)
    mr = sum(abs(y - x) for x, y in zip(baseline, baseline[1:])) / (len(baseline) - 1)
    # A flat baseline has mr=0, which puts the XmR floor at the mean: a job
    # pinned at a page cap would read blind one item under it. Half the
    # median keeps the floor for real drops.
    floor = min(mean - 2.66 * mr, statistics.median(baseline) / 2)
    # Under a floor of 1 a drop means 0, and a job that usually sees one item,
    # such as an account with a single notification, sees 0 for real when it
    # expires. Judge drops only where a floor of 1 or more exists.
    if floor >= 1 and a < floor and b < floor:
        return 'blind', f'saw {a} then {b} on its last two runs, under its floor {floor:.0f} (usual {mean:.0f} over {len(baseline)} runs)'
    if floor < 1:
        return 'ok', f'saw {b}, floor 0: only a stop is detectable'
    return 'ok', f'saw {b}, floor {floor:.0f}'


def piotr_verdict(path):
    try:
        data = json.loads(path.read_text())
        if not isinstance(data, dict):
            raise ValueError('invalid snapshot')
        if data.get('error'):
            return 'blind', 'task source read failed'
        source, seen = data['source'], data['seen']
        if type(source) is not int or type(seen) is not int or min(source, seen) < 0:
            raise ValueError('invalid counts')
    except FileNotFoundError:
        return 'unverified', 'no source comparison reported yet'
    except (OSError, UnicodeError, ValueError, KeyError):
        return 'blind', 'task source comparison unreadable'
    return ('blind' if seen < source else 'ok'), f'saw {seen}, source held {source}'


# Publish a complete snapshot with a same-directory atomic rename.
def write_snapshot(state_dir, snapshot):
    state_dir.mkdir(parents=True, exist_ok=True)
    name = None
    try:
        with tempfile.NamedTemporaryFile(mode='w', dir=state_dir, prefix='.volume.', delete=False) as target:
            name = target.name
            json.dump(snapshot, target)
            target.write('\n')
        os.replace(name, state_dir / '.volume.json')
    finally:
        if name is not None and os.path.exists(name):
            os.unlink(name)


# Produce both machine-readable state and a concise human-readable report.
def check(as_json=False):
    crontab = read_crontab()
    state_dir = Path(os.environ.get('CRON_STATE_DIR', '~/.local/state/cron-jobs')).expanduser()
    totals = dict.fromkeys(('ok', 'learning', 'unverified', 'blind', 'reminders'), 0)
    jobs = {}
    for job in cron_jobs(crontab):
        if job.startswith('remind-'):
            totals['reminders'] += 1
            continue
        result, detail = (piotr_verdict(state_dir / f'{job}.count.source')
                          if job == '__close_done_piotr_tasks'
                          else verdict(read_counts(state_dir / f'{job}.counts')))
        jobs[job] = {'verdict': result, 'detail': detail}
        totals[result] += 1
    snapshot = {'at': datetime.now(timezone.utc).isoformat(timespec='seconds').replace('+00:00', 'Z'),
                'jobs': jobs, 'totals': totals}
    write_snapshot(state_dir, snapshot)
    if as_json:
        print(json.dumps(snapshot))
    else:
        print('volume: {ok} ok, {learning} learning, {unverified} unverified, {blind} blind; '
              '{reminders} reminders not judged'.format(**totals))
        for job, result in jobs.items():
            if result['verdict'] == 'blind':
                print(f"blind {job}: {result['detail']}")


# Report read or write errors to callers without claiming a successful check.
def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    check_parser = sub.add_parser('check')
    check_parser.add_argument('--json', action='store_true')
    args = parser.parse_args()
    try:
        check(args.json)
    except (OSError, UnicodeError, subprocess.CalledProcessError) as exc:
        print(f'volume check failed: {exc}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
