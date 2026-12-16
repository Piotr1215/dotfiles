#!/usr/bin/env python3
# PROJECT: cron-manager
"""Check user timers for stops and missed triggers.

Inactive timers are stopped. Active timers without a repeating schedule are OK.
A repeating timer is overdue after twice its cadence, plus its randomized
delay, since the later of its last trigger and activation. While its service
is still running the timer cannot fire again, so that is ok until the run
outlasts twice the cadence or an hour, whichever is longer. Calendar cadence is the largest of 32 elapse
gaps per spec; multiple calendar and monotonic cadences use the smallest.

A timer is also marked lost when systemd will never fire it again this boot:
elapsed, no next elapse, a repeating OnUnit*Sec trigger, no calendar and an
idle service. Persistent=true loads the stamp file as a last trigger, so a
daemon-reload or restart that finds OnBootSec already past drops it as a spent
one-time trigger (systemd timer.c), and OnUnitActiveSec has no base until the
service runs. The cron-watch nudge heals it by starting the service once.
"""

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile


# Read both systemd reports, or a test fixture containing their raw outputs.
def read_timers():
    if 'TIMER_CHECK_FIXTURE' in os.environ:
        fixture = json.loads(Path(os.environ['TIMER_CHECK_FIXTURE']).read_text())
        return fixture['list_timers'], fixture['show']
    env = dict(os.environ)
    env.setdefault('XDG_RUNTIME_DIR', f'/run/user/{os.getuid()}')
    timers = json.loads(subprocess.run(
        ['systemctl', '--user', 'list-timers', '--all', '--output=json'],
        check=True, capture_output=True, text=True, env=env).stdout)
    if not timers:
        return timers, ''
    # The services ride along in the same call: a running one explains a late trigger.
    units = [t['unit'] for t in timers]
    units += sorted({t['activates'] for t in timers if t.get('activates')})
    show = subprocess.run(['systemctl', '--user', 'show', *units, '-p',
                           'Id,ActiveState,SubState,NextElapseUSecMonotonic,TimersCalendar,TimersMonotonic,ActiveEnterTimestamp,RandomizedDelayUSec,InactiveExitTimestamp'],
                          check=True, capture_output=True, text=True, env=env).stdout
    return timers, show


# Preserve repeated timer properties from each systemctl show block.
def parse_show(output):
    result = {}
    for block in re.split(r'\n\s*\n', output.strip()):
        properties = {}
        for line in block.splitlines():
            if '=' in line:
                key, value = line.split('=', 1)
                properties.setdefault(key, []).append(value)
        if properties.get('Id'):
            result[properties['Id'][0]] = properties
    return result


# Parse systemd's combined time-span notation into seconds.
def parse_span(value):
    units = {'us': 1e-6, 'ms': 1e-3, 's': 1, 'sec': 1, 'min': 60,
             'h': 3600, 'd': 86400, 'w': 604800, 'month': 2629800, 'y': 31557600}
    matches = list(re.finditer(r'(\d+(?:\.\d+)?)\s*(month|min|sec|ms|us|[shdwy])', value))
    if not matches or re.sub(r'(\d+(?:\.\d+)?)\s*(month|min|sec|ms|us|[shdwy])', '', value).strip():
        raise ValueError(f'invalid systemd time span: {value}')
    return sum(float(m.group(1)) * units[m.group(2)] for m in matches)


# Include overnight gaps in daytime hourly schedules as well as weekday gaps.
def calendar_interval(spec, cache):
    cache_key = f'32-elapses:{spec}'
    if cache_key not in cache:
        env = dict(os.environ, TZ='UTC')
        output = subprocess.run(['systemd-analyze', 'calendar', '--iterations=32',
                                 '--base-time=2024-01-05 00:00:00 UTC', spec],
                                check=True, capture_output=True, text=True, env=env).stdout
        dates = re.findall(r'(?:Next elapse|Iteration #\d+):\s+\w+ (\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)', output)
        times = [datetime.strptime(s, '%Y-%m-%d %H:%M:%S').replace(tzinfo=timezone.utc) for s in dates]
        if len(times) < 2:
            raise ValueError(f'cannot determine calendar interval: {spec}')
        cache[cache_key] = max((b - a).total_seconds() for a, b in zip(times, times[1:]))
    return cache[cache_key]


# Find all recurring calendar and unit-relative monotonic schedules.
def interval(properties, cache):
    intervals = []
    for value in properties.get('TimersCalendar', []):
        for spec in re.findall(r'OnCalendar=(.*?)\s*;', value):
            intervals.append(calendar_interval(spec.strip(), cache))
    for value in properties.get('TimersMonotonic', []):
        for span in re.findall(r'OnUnit(?:Active|Inactive)USec=(.*?)\s*;', value):
            intervals.append(parse_span(span.strip()))
    return min(intervals) if intervals else None


# Render concise elapsed times for notices.
def human(seconds):
    seconds = max(0, int(seconds))
    for unit, size in [('d', 86400), ('h', 3600), ('m', 60)]:
        if seconds >= size:
            return f'{seconds // size}{unit}'
    return f'{seconds}s'


# Parse the local timestamp emitted by systemctl show.
def activation(value):
    if not value or value in ('n/a', '-'): return 0
    if value.isdigit(): return int(value) / 1_000_000
    match = re.match(r'^\w+ (\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)', value)
    if not match: raise ValueError(f'invalid activation timestamp: {value}')
    return datetime.strptime(match.group(1), '%Y-%m-%d %H:%M:%S').astimezone().timestamp()


RUNNING = ('active', 'activating', 'reloading', 'deactivating')


# True when the timer has no trigger left this boot although it should repeat.
def lost(properties, service=None):
    if properties.get('ActiveState', [''])[0] != 'active' or properties.get('SubState', [''])[0] != 'elapsed':
        return False
    if properties.get('NextElapseUSecMonotonic', [''])[0] != 'infinity':
        return False
    if any('OnCalendar=' in value for value in properties.get('TimersCalendar', [])):
        return False
    if not any(re.search(r'OnUnit(?:Active|Inactive)USec=', value) for value in properties.get('TimersMonotonic', [])):
        return False
    return (service or {}).get('ActiveState', [''])[0] not in RUNNING


# Decide one timer's health, in priority order.
def verdict(timer, properties, cache, now, service=None):
    state = properties['ActiveState'][0]
    if state != 'active':
        return 'stopped', f'timer is {state}'
    cadence = interval(properties, cache)
    if cadence is None:
        return 'ok', 'no repeating schedule'
    last = int(timer.get('last') or 0) / 1_000_000
    # A service started by hand resets OnUnitActiveSec too, so its last start counts as a run.
    started = activation((service or {}).get('InactiveExitTimestamp', [''])[0])
    reference = max(last, started, activation(properties.get('ActiveEnterTimestamp', [''])[0]))
    age = max(0, now - reference)
    service_state = (service or {}).get('ActiveState', [''])[0]
    if service_state in RUNNING:
        # A oneshot never enters active; it left inactive when this run began.
        start = activation(service.get('InactiveExitTimestamp', [''])[0]) or activation(service.get('ActiveEnterTimestamp', [''])[0])
        running = max(0, now - start) if start else 0
        if running <= max(2 * cadence, 3600):
            return 'ok', f'service running for {human(running)}'
        return 'overdue', f'service running for {human(running)}, blocking a {human(cadence)} cadence'
    delay = properties.get('RandomizedDelayUSec', ['0'])[0]
    delay = 0 if delay in ('', '0') else parse_span(delay)
    if age > 2 * cadence + delay:
        return 'overdue', f'no trigger for {human(age)} against a {human(cadence)} cadence'
    return 'ok', f'last ran {human(now - last)} ago' if last else 'not due yet'


# Replace JSON state atomically without exposing a partial document.
def write_json(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    name = None
    try:
        with tempfile.NamedTemporaryFile(mode='w', dir=path.parent, prefix='.timer.', delete=False) as target:
            name = target.name
            json.dump(data, target)
            target.write('\n')
        os.replace(name, path)
    finally:
        if name is not None and os.path.exists(name): os.unlink(name)


# Read systemd, judge each timer, and publish the snapshot.
def check(as_json=False):
    state_dir = Path(os.environ.get('CRON_STATE_DIR', '~/.local/state/cron-jobs')).expanduser()
    cache_path = state_dir / '.timer-intervals.json'
    try:
        cache = json.loads(cache_path.read_text())
    except FileNotFoundError:
        cache = {}
    before = dict(cache)
    timers, show = read_timers()
    properties = parse_show(show)
    now = datetime.fromisoformat(os.environ['TIMER_CHECK_NOW'].replace('Z', '+00:00')) if 'TIMER_CHECK_NOW' in os.environ else datetime.now(timezone.utc)
    totals = dict.fromkeys(('ok', 'stopped', 'overdue'), 0)
    results = {}
    for timer in timers:
        unit = timer['unit']
        service = properties.get(timer.get('activates'))
        result, detail = verdict(timer, properties[unit], cache, now.timestamp(), service)
        results[unit] = {'verdict': result, 'detail': detail, 'service': timer['activates']}
        if lost(properties[unit], service):
            results[unit].update(lost=True, detail=f'{detail}; lost its boot trigger, no next elapse')
        totals[result] += 1
    snapshot = {'at': now.astimezone(timezone.utc).isoformat(timespec='seconds').replace('+00:00', 'Z'), 'timers': results, 'totals': totals}
    if cache != before: write_json(cache_path, cache)
    write_json(state_dir / '.timers.json', snapshot)
    if as_json:
        print(json.dumps(snapshot))
    else:
        print('timers: {ok} ok, {stopped} stopped, {overdue} overdue'.format(**totals))
        for unit, result in results.items():
            if result['verdict'] != 'ok' or result.get('lost'): print(f"{result['verdict']} {unit}: {result['detail']}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    check_parser = sub.add_parser('check')
    check_parser.add_argument('--json', action='store_true')
    args = parser.parse_args()
    try:
        check(args.json)
    except (OSError, UnicodeError, subprocess.CalledProcessError, ValueError, KeyError, TypeError) as exc:
        print(f'timer check failed: {exc}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
