import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

SCRIPT = Path(os.environ.get('TIMER_CHECK_TEST_SCRIPT', Path(__file__).resolve().parents[2] / 'scripts/__timer_check.py'))
spec = importlib.util.spec_from_file_location('timer_check', SCRIPT)
timer_check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(timer_check)
NOW = 1_800_000_000


def prop(state='active', monotonic='OnUnitActiveUSec=1h', activated=None, calendars=()):
    activated = int((NOW - 3600 if activated is None else activated) * 1_000_000)
    return {'ActiveState': [state], 'TimersMonotonic': [f'{{ {monotonic} ; next_elapse=1h }}'],
            'TimersCalendar': [f'{{ OnCalendar={s} ; next_elapse=x }}' for s in calendars],
            'ActiveEnterTimestamp': [str(activated)]}


def timer(last):
    return {'unit': 'demo.timer', 'activates': 'demo.service', 'last': int(last * 1_000_000)}


class TimerRules(unittest.TestCase):
    def judge(self, last, properties):
        return timer_check.verdict(timer(last), properties, {}, NOW)

    def test_stopped_precedes_other_rules(self):
        self.assertEqual(self.judge(0, prop('inactive', 'OnBootUSec=1h')), ('stopped', 'timer is inactive'))

    def test_only_boot_or_startup_is_not_repeating(self):
        for schedule in ('OnBootUSec=1h', 'OnStartupUSec=15min'):
            self.assertEqual(self.judge(0, prop(monotonic=schedule)), ('ok', 'no repeating schedule'))

    def test_ok_and_never_triggered(self):
        self.assertEqual(self.judge(NOW - 1200, prop()), ('ok', 'last ran 20m ago'))
        self.assertEqual(self.judge(0, prop(activated=NOW - 120)), ('ok', 'not due yet'))
        self.assertEqual(self.judge(NOW - 7200, prop(activated=NOW - 10000))[0], 'ok')

    def test_overdue(self):
        self.assertEqual(self.judge(NOW - 10800, prop(activated=NOW - 20000)),
                         ('overdue', 'no trigger for 3h against a 1h cadence'))

    def test_running_service_is_not_overdue_until_it_outlasts_the_cadence(self):
        busy = {'ActiveState': ['activating'], 'ActiveEnterTimestamp': [''], 'InactiveExitTimestamp': [str(int((NOW - 1020) * 1_000_000))]}
        self.assertEqual(timer_check.verdict(timer(NOW - 1020), prop(monotonic='OnUnitActiveUSec=5min', activated=NOW - 20000), {}, NOW, busy),
                         ('ok', 'service running for 17m'))
        hung = {'ActiveState': ['active'], 'ActiveEnterTimestamp': [str(int((NOW - 7200) * 1_000_000))]}
        self.assertEqual(timer_check.verdict(timer(NOW - 7200), prop(monotonic='OnUnitActiveUSec=5min', activated=NOW - 20000), {}, NOW, hung),
                         ('overdue', 'service running for 2h, blocking a 5m cadence'))
        idle = {'ActiveState': ['inactive'], 'ActiveEnterTimestamp': ['0']}
        self.assertEqual(timer_check.verdict(timer(NOW - 1020), prop(monotonic='OnUnitActiveUSec=5min', activated=NOW - 20000), {}, NOW, idle)[0],
                         'overdue')

    def test_randomized_delay_extends_the_window(self):
        late = prop(monotonic='OnUnitActiveUSec=5min', activated=NOW - 20000)
        self.assertEqual(timer_check.verdict(timer(NOW - 660), late, {}, NOW)[0], 'overdue')
        late['RandomizedDelayUSec'] = ['1min']
        self.assertEqual(timer_check.verdict(timer(NOW - 660), late, {}, NOW)[0], 'ok')

    def test_service_started_by_hand_counts_as_a_run(self):
        healed = {'ActiveState': ['inactive'], 'InactiveExitTimestamp': [str(int((NOW - 60) * 1_000_000))]}
        stale = prop(monotonic='OnUnitActiveUSec=5min', activated=NOW - 1080)
        self.assertEqual(timer_check.verdict(timer(NOW - 34000), stale, {}, NOW)[0], 'overdue')
        self.assertEqual(timer_check.verdict(timer(NOW - 34000), stale, {}, NOW, healed)[0], 'ok')

    def test_lost_boot_trigger(self):
        # Live signature of agent-session-metrics.timer on 16 Dec 2026 after a reload at boot+5min+1s.
        dead = dict(prop(monotonic='OnUnitActiveUSec=5min'), SubState=['elapsed'], NextElapseUSecMonotonic=['infinity'])
        idle = {'ActiveState': ['inactive']}
        self.assertTrue(timer_check.lost(dead, idle))
        self.assertTrue(timer_check.lost(dead))
        self.assertFalse(timer_check.lost(dead, {'ActiveState': ['activating']}))
        self.assertFalse(timer_check.lost(dict(dead, SubState=['waiting']), idle))
        self.assertFalse(timer_check.lost(dict(dead, NextElapseUSecMonotonic=['4min 3s']), idle))
        self.assertFalse(timer_check.lost(dict(dead, ActiveState=['inactive']), idle))
        self.assertFalse(timer_check.lost(dict(dead, TimersMonotonic=['{ OnBootUSec=5min ; next_elapse=5min }']), idle))
        calendar = dict(dead, TimersCalendar=['{ OnCalendar=*-*-* 10:00:00 ; next_elapse=x }'])
        self.assertFalse(timer_check.lost(calendar, idle))

    def test_recent_activation_after_reboot(self):
        self.assertEqual(self.judge(NOW - 86400, prop(activated=NOW - 600))[0], 'ok')

    def test_span_parsing(self):
        for value, seconds in [('15min', 900), ('1h 30min', 5400), ('1d', 86400), ('3min 12.5s', 192.5)]:
            self.assertEqual(timer_check.parse_span(value), seconds)
        with self.assertRaises(ValueError):
            timer_check.parse_span('nonsense')

    def test_calendar_weekday_largest_gap(self):
        self.assertEqual(timer_check.calendar_interval('Mon..Fri 18:00', {}), 72 * 3600)

    def test_calendar_daytime_window_ignores_stale_short_cache(self):
        schedule = '*-*-* 09..21:40:00'
        cache = {schedule: 3600}
        self.assertEqual(timer_check.calendar_interval(schedule, cache), 12 * 3600)
        properties = prop(monotonic='OnBootUSec=1min', calendars=[schedule], activated=NOW - 86400)
        self.assertEqual(timer_check.verdict(timer(NOW - 3 * 3600), properties, cache, NOW)[0], 'ok')

    def test_several_calendar_and_mixed_choose_smallest(self):
        properties = prop(monotonic='OnUnitInactiveUSec=30min', calendars=['daily', 'hourly'])
        with mock.patch.object(timer_check, 'calendar_interval', side_effect=[86400, 3600]):
            self.assertEqual(timer_check.interval(properties, {}), 1800)
        properties = prop(monotonic='OnBootUSec=1min', calendars=['daily', 'hourly'])
        with mock.patch.object(timer_check, 'calendar_interval', side_effect=[86400, 3600]):
            self.assertEqual(timer_check.interval(properties, {}), 3600)


class TimerCLI(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.fixture = self.root / 'fixture.json'
        self.env = dict(os.environ, CRON_STATE_DIR=str(self.root / 'state'),
                        TIMER_CHECK_FIXTURE=str(self.fixture), TIMER_CHECK_NOW='2026-01-05T00:00:00Z', TZ='UTC')

    def run_check(self, *args, env=None):
        return subprocess.run([sys.executable, str(SCRIPT), 'check', *args], env=env or self.env,
                              text=True, capture_output=True)

    def write_fixture(self, show, last=1767570600):
        self.fixture.write_text(json.dumps({'list_timers': [{'unit': 'demo.timer', 'activates': 'demo.service',
                                                            'last': last * 1000000, 'next': 0}], 'show': show}))

    def test_snapshot_totals_and_atomic_write(self):
        self.write_fixture('Id=demo.timer\nActiveState=inactive\nActiveEnterTimestamp=Mon 2026-01-05 00:00:00 UTC\n')
        state = self.root / 'state'
        state.mkdir()
        (state / '.timers.json').write_text('old')
        result = self.run_check('--json')
        self.assertEqual(result.returncode, 0, result.stderr)
        data = json.loads(result.stdout)
        self.assertEqual(json.loads((state / '.timers.json').read_text()), data)
        self.assertEqual(data['totals'], {'ok': 0, 'stopped': 1, 'overdue': 0})
        self.assertEqual(data['timers']['demo.timer']['service'], 'demo.service')
        self.assertEqual(sorted(p.name for p in state.iterdir()), ['.timers.json'])
        with mock.patch.object(timer_check.os, 'replace', wraps=os.replace) as replace:
            timer_check.write_json(state / '.timers.json', data)
            self.assertEqual(replace.call_count, 1)
            self.assertEqual(Path(replace.call_args.args[0]).parent, state)

    def test_lost_timer_is_marked_in_snapshot(self):
        self.write_fixture('Id=demo.timer\nActiveState=active\nSubState=elapsed\nNextElapseUSecMonotonic=infinity\n'
                           'TimersMonotonic={ OnUnitActiveUSec=5min ; next_elapse=0 }\n'
                           'TimersMonotonic={ OnBootUSec=5min ; next_elapse=5min }\n'
                           'ActiveEnterTimestamp=Mon 2026-01-05 00:00:00 UTC\n\n'
                           'Id=demo.service\nActiveState=inactive\n', last=0)
        result = self.run_check('--json')
        self.assertEqual(result.returncode, 0, result.stderr)
        entry = json.loads(result.stdout)['timers']['demo.timer']
        self.assertEqual(entry, {'verdict': 'ok', 'detail': 'not due yet; lost its boot trigger, no next elapse',
                                 'service': 'demo.service', 'lost': True})
        self.assertIn('ok demo.timer: not due yet; lost its boot trigger', self.run_check().stdout)

    def test_cache_reused_with_analyze_stub(self):
        bin_dir = self.root / 'bin'
        bin_dir.mkdir()
        log = self.root / 'analyze.log'
        stub = bin_dir / 'systemd-analyze'
        stub.write_text('#!/bin/sh\necho "$*" >>"$ANALYZE_LOG"\nprintf "Next elapse: Fri 2024-01-05 18:00:00 UTC\\nIteration #2: Mon 2024-01-08 18:00:00 UTC\\nIteration #3: Tue 2024-01-09 18:00:00 UTC\\nIteration #4: Wed 2024-01-10 18:00:00 UTC\\nIteration #5: Thu 2024-01-11 18:00:00 UTC\\n"\n')
        stub.chmod(0o755)
        self.env.update(PATH=str(bin_dir) + os.pathsep + os.environ['PATH'], ANALYZE_LOG=str(log))
        self.write_fixture('TimersCalendar={ OnCalendar=Mon..Fri 18:00 ; next_elapse=x }\nId=demo.timer\nActiveState=active\nActiveEnterTimestamp=Mon 2026-01-05 00:00:00 UTC\n')
        for _ in range(2):
            result = self.run_check()
            self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(log.read_text().splitlines()), 1)
        self.assertEqual(json.loads((self.root / 'state/.timer-intervals.json').read_text())['32-elapses:Mon..Fri 18:00'], 259200)

    def test_systemctl_uses_user_runtime_without_session_environment(self):
        calls = []
        def fake_run(args, **kwargs):
            calls.append((args, kwargs['env']))
            return subprocess.CompletedProcess(args, 0, '[]', '')
        with mock.patch.dict(os.environ, {}, clear=True), mock.patch.object(timer_check.subprocess, 'run', side_effect=fake_run):
            self.assertEqual(timer_check.read_timers(), ([], ''))
        self.assertEqual(calls[0][1]['XDG_RUNTIME_DIR'], f'/run/user/{os.getuid()}')

    def test_systemctl_batches_all_timer_properties_in_one_call(self):
        rows = [{'unit': 'a.timer'}, {'unit': 'b.timer'}]
        responses = [subprocess.CompletedProcess([], 0, json.dumps(rows), ''),
                     subprocess.CompletedProcess([], 0, 'Id=a.timer\n\nId=b.timer\n', '')]
        with mock.patch.dict(os.environ, {}, clear=True), mock.patch.object(timer_check.subprocess, 'run', side_effect=responses) as run:
            self.assertEqual(timer_check.read_timers(), (rows, 'Id=a.timer\n\nId=b.timer\n'))
        self.assertEqual(run.call_count, 2)
        self.assertEqual(run.call_args.args[0], ['systemctl', '--user', 'show', 'a.timer', 'b.timer', '-p',
                                                'Id,ActiveState,SubState,NextElapseUSecMonotonic,TimersCalendar,TimersMonotonic,ActiveEnterTimestamp,RandomizedDelayUSec,InactiveExitTimestamp'])

    def test_systemctl_show_includes_each_service_once(self):
        rows = [{'unit': 'a.timer', 'activates': 'a.service'}, {'unit': 'b.timer', 'activates': 'a.service'}]
        responses = [subprocess.CompletedProcess([], 0, json.dumps(rows), ''),
                     subprocess.CompletedProcess([], 0, 'Id=a.timer\n', '')]
        with mock.patch.dict(os.environ, {}, clear=True), mock.patch.object(timer_check.subprocess, 'run', side_effect=responses) as run:
            timer_check.read_timers()
        self.assertEqual(run.call_args.args[0][3:6], ['a.timer', 'b.timer', 'a.service'])

    def test_snapshot_write_failure_returns_one(self):
        self.write_fixture('Id=demo.timer\nActiveState=inactive\n')
        state = self.root / 'state'
        state.mkdir()
        (state / '.timers.json').mkdir()
        result = self.run_check()
        self.assertEqual(result.returncode, 1)
        self.assertIn('timer check failed', result.stderr)
        self.assertEqual([p.name for p in state.iterdir()], ['.timers.json'])

    def test_systemctl_failure_returns_one(self):
        bin_dir = self.root / 'bin'
        bin_dir.mkdir()
        command = bin_dir / 'systemctl'
        command.write_text('#!/bin/sh\necho bus-failed >&2\nexit 1\n')
        command.chmod(0o755)
        env = dict(self.env, PATH=str(bin_dir) + os.pathsep + os.environ['PATH'])
        del env['TIMER_CHECK_FIXTURE']
        result = self.run_check(env=env)
        self.assertEqual(result.returncode, 1)
        self.assertIn('timer check failed', result.stderr)
        self.assertFalse((self.root / 'state/.timers.json').exists())


if __name__ == '__main__':
    unittest.main()
