"""Exercise the USB-C re-probe command against a temporary sysfs fixture."""

import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
UNIT = ROOT / '.config/systemd/system/ucsi-reprobe.service'

# Stands in for sleep: notes each unbind and bind, and adds a port after the
# bind number in HEAL_ON, as the kernel does when a probe works.
SLEEP_STUB = '''#!/usr/bin/env python3
import os
from pathlib import Path
root = Path(os.environ['FIXTURE'])
bind, unbind, calls = root / 'driver/bind', root / 'driver/unbind', root / 'calls'
if bind.exists() and bind.read_text():
    with calls.open('a') as log:
        log.write(f'{unbind.read_text().strip()} {bind.read_text().strip()}\\n')
    bind.write_text('')
    unbind.write_text('')
    if len(calls.read_text().splitlines()) == int(os.environ['HEAL_ON']):
        (root / 'typec/port0').mkdir()
'''


class UcsiReprobeTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='ucsi-reprobe-test-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        match = re.search(r"(?ms)^ExecStart=/bin/sh -c '([^']*)'", UNIT.read_text())
        self.assertIsNotNone(match, 'could not extract ExecStart')
        self.script = match.group(1).replace('$$', '$')
        for name in ('driver', 'typec', 'bin'):
            (self.root / name).mkdir()
        (self.root / 'calls').write_text('')
        stub = self.root / 'bin/sleep'
        stub.write_text(SLEEP_STUB)
        stub.chmod(0o755)

    def run_service(self, heal_on=0):
        script = self.script
        for old, new in (('/sys/bus/platform/drivers/ucsi_acpi', self.root / 'driver'),
                         ('/sys/class/typec', self.root / 'typec')):
            self.assertIn(old, script)
            script = script.replace(old, str(new))
        self.assertNotIn('/sys/', script, 'fixture script still references real sysfs')
        env = {'PATH': f'{self.root}/bin:{os.environ["PATH"]}', 'DEVICE': 'USBC000:00',
               'FIXTURE': str(self.root), 'HEAL_ON': str(heal_on)}
        return subprocess.run(['/bin/sh', '-c', script], env=env,
                              capture_output=True, text=True, timeout=60)

    def reprobes(self):
        return (self.root / 'calls').read_text().splitlines()

    def test_ports_already_up_changes_nothing(self):
        (self.root / 'typec/port0').mkdir()
        result = self.run_service()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.reprobes(), [])
        self.assertIn('up after 0 re-probes', result.stdout)

    def test_one_reprobe_brings_the_ports_back(self):
        result = self.run_service(heal_on=1)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.reprobes(), ['USBC000:00 USBC000:00'])
        self.assertIn('up after 1 re-probes', result.stdout)

    def test_the_third_reprobe_still_counts(self):
        result = self.run_service(heal_on=3)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(self.reprobes()), 3)

    def test_gives_up_after_three_and_fails_the_unit(self):
        result = self.run_service()
        self.assertEqual(result.returncode, 1)
        self.assertEqual(len(self.reprobes()), 3)
        self.assertIn('no usb-c ports after 3 re-probes', result.stderr)


if __name__ == '__main__':
    unittest.main()
