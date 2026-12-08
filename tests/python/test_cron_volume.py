import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = Path(os.environ.get('CRON_VOLUME_TEST_SCRIPT', ROOT / 'scripts' / '__cron_volume.py'))
spec = importlib.util.spec_from_file_location('cron_volume', SCRIPT)
volume = importlib.util.module_from_spec(spec)
spec.loader.exec_module(volume)


class VerdictTest(unittest.TestCase):
    def test_unverified_without_numeric_rows(self):
        self.assertEqual(volume.verdict([]), ('unverified', 'reports no count'))
        self.assertEqual(volume.verdict([None] * 5), ('unverified', 'reports no count'))

    def test_learning_up_to_eleven_counted_runs(self):
        self.assertEqual(volume.verdict([3, 4] * 5 + [3]), ('learning', '11 of 12 counted runs'))
        self.assertEqual(volume.verdict([3, None]), ('learning', '1 of 12 counted runs'))

    def test_a_count_that_never_varied_is_judged_after_five_runs(self):
        self.assertEqual(volume.verdict([193] * 4), ('learning', '4 of 12 counted runs'))
        self.assertEqual(volume.verdict([193] * 5), ('ok', 'saw 193, floor 96'))
        self.assertEqual(volume.verdict([193] * 5 + [40, 30]),
                         ('blind', 'saw 40 then 30 on its last two runs, under its floor 96 (usual 193 over 5 runs)'))
        self.assertEqual(volume.verdict([193, 192, 193, 193, 193]), ('learning', '5 of 12 counted runs'))

    def test_a_floor_under_one_only_detects_a_stop(self):
        self.assertEqual(volume.verdict([1] * 12 + [0, 0]), ('ok', 'saw 0, floor 0: only a stop is detectable'))
        self.assertEqual(volume.verdict([2] * 12 + [0, 0]),
                         ('blind', 'saw 0 then 0 on its last two runs, under its floor 1 (usual 2 over 12 runs)'))

    def test_ok_at_twelve_counted_runs(self):
        self.assertEqual(volume.verdict([10] * 12), ('ok', 'saw 10, floor 5'))

    def test_flat_baseline_tolerates_a_small_dip(self):
        self.assertEqual(volume.verdict([200] * 30 + [199, 198]), ('ok', 'saw 198, floor 100'))
        self.assertEqual(volume.verdict([200] * 30 + [99, 98]),
                         ('blind', 'saw 99 then 98 on its last two runs, under its floor 100 (usual 200 over 30 runs)'))

    def test_two_low_runs_are_blind(self):
        self.assertEqual(volume.verdict([10, 12] * 5 + [4, 3]),
                         ('blind', 'saw 4 then 3 on its last two runs, under its floor 6 (usual 11 over 10 runs)'))

    def test_one_low_run_is_not_blind_and_floor_is_strict(self):
        self.assertEqual(volume.verdict([10] * 10 + [10, 1]), ('ok', 'saw 1, floor 5'))
        self.assertEqual(volume.verdict([10] * 10 + [1, 10]), ('ok', 'saw 10, floor 5'))

    def test_stopped_counting_after_five(self):
        self.assertEqual(volume.verdict([4] * 5 + [None] * 3),
                         ('blind', 'stopped reporting a count: its last 3 runs gave none after 5 counted runs'))
        self.assertEqual(volume.verdict([4] * 4 + [None] * 3), ('learning', '4 of 12 counted runs'))
        self.assertEqual(volume.verdict([4, 5, 4, 5, 4] + [None] * 2), ('learning', '5 of 12 counted runs'))

    def test_nonpositive_floor_is_ok_even_if_last_two_zero(self):
        self.assertEqual(volume.verdict([0, 10] * 5 + [0, 0]),
                         ('ok', 'saw 0, floor 0: only a stop is detectable'))
        self.assertEqual(volume.verdict([0] * 12),
                         ('ok', 'saw 0, floor 0: only a stop is detectable'))

    def test_only_last_thirty_baseline_counts_are_used(self):
        self.assertEqual(volume.verdict([100] * 20 + [10] * 30 + [2, 1]),
                         ('blind', 'saw 2 then 1 on its last two runs, under its floor 5 (usual 10 over 30 runs)'))


class IntegrationTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.state = self.root / 'state'
        self.state.mkdir()
        self.crontab = self.root / 'crontab'
        self.env = dict(os.environ, CRON_STATE_DIR=str(self.state), CRON_VOLUME_CRONTAB=str(self.crontab))

    def run_check(self, *args):
        return subprocess.run([sys.executable, str(SCRIPT), 'check', *args], env=self.env,
                              capture_output=True, text=True)

    def test_report_and_snapshot_with_reminders_malformed_lines_and_duplicates(self):
        self.crontab.write_text('''# /bin/__cron_run.sh ignored -- true
* * * * * /bin/__cron_run.sh no-count -- true
* * * * * /bin/__cron_run.sh low -- true
* * * * * /bin/__cron_run.sh low -- true
* * * * * /bin/__cron_run.sh remind-one -- true
* * * * * /bin/__cron_run.sh --sweep-stale
''')
        rows = [json.dumps({'ts': i, 'state': 'hit', 'count': value})
                for i, value in enumerate([10] * 10 + [2, 1])]
        (self.state / 'low.counts').write_text('\n'.join(rows[:5] + ['bad json', '[]', '{}',
                                                          '{"count": true}'] + rows[5:]) + '\n')
        result = self.run_check()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), [
            'volume: 0 ok, 0 learning, 1 unverified, 1 blind; 1 reminders not judged',
            'blind low: saw 2 then 1 on its last two runs, under its floor 5 (usual 10 over 10 runs)'])
        snapshot = json.loads((self.state / '.volume.json').read_text())
        self.assertRegex(snapshot['at'], r'^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$')
        self.assertEqual(snapshot['totals'], {'ok': 0, 'learning': 0, 'unverified': 1,
                                               'blind': 1, 'reminders': 1})
        self.assertEqual(set(snapshot['jobs']), {'low', 'no-count'})
        self.assertEqual(snapshot['jobs']['low']['verdict'], 'blind')
        result = self.run_check('--json')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout), json.loads((self.state / '.volume.json').read_text()))

    def test_atomic_snapshot_replaces_old_file_from_same_directory(self):
        dest = self.state / '.volume.json'
        dest.write_text('{"old": true}')
        real_replace = os.replace
        def observe(src, target):
            self.assertEqual(dest.read_text(), '{"old": true}')
            self.assertEqual(Path(src).parent, self.state)
            self.assertEqual(Path(target), dest)
            self.assertEqual(json.loads(Path(src).read_text()), {'new': True})
            real_replace(src, target)
        with mock.patch.object(volume.os, 'replace', side_effect=observe) as replace:
            volume.write_snapshot(self.state, {'new': True})
        self.assertEqual(replace.call_count, 1)
        self.assertEqual(json.loads(dest.read_text()), {'new': True})
        self.assertEqual(list(self.state.iterdir()), [dest])

    def test_unreadable_crontab_fails_without_snapshot(self):
        self.env['CRON_VOLUME_CRONTAB'] = str(self.root / 'missing')
        result = self.run_check()
        self.assertEqual(result.returncode, 1)
        self.assertIn('volume check failed:', result.stderr)
        self.assertFalse((self.state / '.volume.json').exists())

    def test_piotr_source_comparison_from_real_small_board(self):
        import shutil
        task = shutil.which('task')
        if not task:
            self.skipTest('task is not installed')
        taskdata = self.root / 'taskdata'
        taskdata.mkdir()
        taskrc = self.root / 'taskrc'
        taskrc.write_text(f'data.location={taskdata}\nhooks=off\nconfirmation=off\n')
        env = dict(self.env, TASKRC=str(taskrc), TASKDATA=str(taskdata))
        for i in range(3):
            subprocess.run([task, 'rc.context=none', 'add', '+piotr', f'test {i}'], env=env,
                           check=True, capture_output=True)
        bindir = self.root / 'bin'
        bindir.mkdir()
        stub = bindir / 'task'
        stub.write_text(f'''#!/bin/bash
if [[ " $* " == *" count "* && ${{FAIL_COUNT:-0}} == 1 ]]; then exit 1; fi
if [[ " $* " == *" export "* && ${{SHORT_EXPORT:-0}} == 1 ]]; then
  "{task}" "$@" | jq '.[0:2]'
else
  exec "{task}" "$@"
fi
''')
        stub.chmod(0o755)
        env.update(PATH=f'{bindir}:' + env['PATH'], CRON_COUNT_FILE=str(self.state / '__close_done_piotr_tasks.count'))
        self.crontab.write_text('* * * * * /bin/__cron_run.sh __close_done_piotr_tasks -- true\n')
        closer = os.environ.get('CRON_CLOSER_TEST_SCRIPT', str(Path.home() / '.claude/scripts/__close_done_piotr_tasks.sh'))
        for flags, expected in [({}, 'ok'), ({'SHORT_EXPORT': '1'}, 'blind'), ({'FAIL_COUNT': '1'}, 'blind')]:
            subprocess.run(['bash', closer], env={**env, **flags}, check=True, capture_output=True)
            result = self.run_check('--json')
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(json.loads(result.stdout)['jobs']['__close_done_piotr_tasks']['verdict'], expected)


if __name__ == '__main__':
    unittest.main()
