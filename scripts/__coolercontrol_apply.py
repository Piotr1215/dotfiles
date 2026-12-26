#!/usr/bin/env -S python3 -I
"""PROJECT: coolercontrol
Write serval's CoolerControl setup: fan profiles, modes and alerts. Run as root.

  __coolercontrol_apply.py            print the config.toml and modes.json it would write
  __coolercontrol_apply.py --apply    back up, write, check, restart; put the old files back on failure

Owner: the sysadmin agent. A change made in the CoolerControl window is
overwritten by --apply, so carry it here.

What serval's hardware does (sweep, 26 Dec 2026, BIOS 1.07.13S3):
- 0% stops both fans at once. Whether the firmware steps in when the laptop then
  heats up is untested, so every curve keeps at least 15%, about 1400 rpm.
- The system76 driver always reads pwm back as 0, so CoolerControl shows no duty.
  Judge the fans by rpm: 20% 1850, 30% 2700, 50% 4200, 70% 5400, 100% 7000.
- A clean stop of coolercontrold gives the fans back to the firmware.
- The firmware runs the CPU fan alone up to 4500 rpm (53%) at 92 C and leaves the
  GPU fan at 2550. The curves run both fans together and stay near that speed
  under load, because 100% is a loud whine; it is kept for 97 C and a hot GPU.
  Same load, 12 threads for 75 s on Performance: CPU 85 C against 90, GPU 57
  against 62, at 90 and 93 W, one run each.
- After a crash the fans hold their speed and systemd brings the daemon back in
  about 5 s.

Both fans follow the hotter demand of CPU and GPU. The temperatures are smoothed
over 10 s: single-core bursts jump 30 C in 2 s, and the fans audibly followed
each one. Heat limits stay with cpu-tcc-offset and cpu-profile-auto.
Games run on the Battery profile, so Quiet must still cool a busy GPU.
"""
import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

ETC = Path('/etc/coolercontrol')
# sha256 ids CoolerControl derives from the device, stable over boots and hwmon numbers.
SYSTEM76 = 'ea62eeaca0e55a49f308ee03339dde955e3a3aafacae6cbfc7dce8cc2bce5430'
SENSORS = '19e098e312e1b1b39163a343ea22b6ea17f18ec1a803ffe0ce44f5bacd6076ee'
SMOOTH_S = 10
FANS = ('fan1', 'fan2')
CURVES = {
    'Quiet': {'cpu': [(50, 15), (65, 22), (75, 32), (85, 45), (92, 70), (97, 100)],
              'gpu': [(50, 15), (65, 25), (75, 40), (83, 60), (87, 100)]},
    'Balanced': {'cpu': [(45, 18), (60, 24), (70, 34), (80, 46), (87, 54), (93, 75), (97, 100)],
                 'gpu': [(45, 18), (60, 28), (70, 40), (80, 60), (87, 100)]},
    'Performance': {'cpu': [(45, 20), (60, 28), (70, 40), (80, 52), (92, 62), (97, 100)],
                    'gpu': [(45, 20), (60, 32), (70, 45), (80, 65), (87, 100)]},
}
POWER_MODES = {'power-saver': 'Quiet', 'balanced': 'Balanced', 'performance': 'Performance'}
OURS = re.compile(r'^\[\[?(profiles|functions|custom_sensors|device-settings|power_profile_modes)\b')


def uid(*parts):
    return '-'.join(('serval', *parts)).lower()


def tables():
    out = ['[[profiles]]', 'uid = "0"', 'name = "Unmanaged"', 'p_type = "Default"', 'function = "0"', '',
           '[[functions]]', 'uid = "0"', 'name = "Default Function"', 'f_type = "Identity"', '',
           '[[functions]]', f'uid = "{uid("steady")}"', 'name = "Steady"', 'f_type = "Standard"',
           'duty_minimum = 2', 'duty_maximum = 100', 'step_size_min_decreasing = 0', 'step_size_max_decreasing = 0',
           'response_delay = 3', 'deviance = 3.0', 'only_downward = true', 'threshold_hopping = true', '']
    for part, temp in (('cpu', 'temp1'), ('gpu', 'temp2')):
        out += ['[[custom_sensors]]', f'id = "{part}_smooth"', 'cs_type = "ExponentialMovingAvg"',
                f'time_window_seconds = {SMOOTH_S}', '', '[[custom_sensors.sources]]',
                f'temp_source = {{ temp_name = "{temp}", device_uid = "{SYSTEM76}" }}', 'weight = 1', '']
    for mode, parts in CURVES.items():
        for part, curve in parts.items():
            points = ', '.join(f'[{float(t)}, {d}]' for t, d in curve)
            out += ['[[profiles]]', f'uid = "{uid(mode, part)}"', f'name = "{mode} {part.upper()}"', 'p_type = "Graph"',
                    f'speed_profile = [{points}]',
                    f'temp_source = {{ temp_name = "{part}_smooth", device_uid = "{SENSORS}" }}',
                    f'function_uid = "{uid("steady")}"', '']
        members = ', '.join(f'"{uid(mode, part)}"' for part in parts)
        out += ['[[profiles]]', f'uid = "{uid(mode)}"', f'name = "{mode}"', 'p_type = "Mix"',
                f'member_profile_uids = [{members}]', 'mix_function_type = "Max"', 'function_uid = "0"', '']
    out += [f'[device-settings.{SYSTEM76}]', *(f'{fan} = {{ profile_uid = "{uid("balanced")}" }}' for fan in FANS), '',
            '[power_profile_modes]', *(f'{power} = "{uid("mode", mode)}"' for power, mode in POWER_MODES.items()), '']
    return '\n'.join(out)


def config(current):
    """The current file without the tables this script owns, comments kept, plus ours."""
    kept, skip = [], False
    for line in current.splitlines():
        if line.startswith('['):
            skip = bool(OURS.match(line))
        if not skip or line.lstrip().startswith('#'):
            kept.append(line)
    text = re.sub(r'\n{3,}', '\n\n', '\n'.join(kept)).rstrip()
    return f'{text}\n\n{tables()}'


def modes():
    def mode(name, setting):
        return {'uid': uid('mode', name), 'name': name,
                'all_device_settings': {SYSTEM76: {fan: {'channel_name': fan, **setting} for fan in FANS}} if setting else {}}
    rows = [mode(name, {'profile_uid': uid(name)}) for name in CURVES] + [mode('Firmware', None)]
    return json.dumps({'modes': rows, 'order': [row['uid'] for row in rows],
                       'current_active_mode': uid('mode', 'balanced'), 'previous_active_mode': None})


def alerts():
    def alert(name, metric, channels, low, high, wait):
        return {'uid': uid('alert', name.replace(' ', '-')), 'name': name, 'min': low, 'max': high, 'state': 'Inactive',
                'channel_sources': [{'device_uid': SYSTEM76, 'channel_name': c, 'channel_metric': metric} for c in channels],
                'channel_source': {'device_uid': SYSTEM76, 'channel_name': channels[0], 'channel_metric': metric},
                'warmup_duration': wait, 'cooldown_duration': 10.0}
    return json.dumps({'alerts': [alert('Fan stopped', 'RPM', FANS, 300.0, 20000.0, 15.0),
                                  alert('CPU at 100 C', 'Temp', ['temp1'], 0.0, 100.0, 15.0)]})


def run(*cmd):
    return subprocess.run(cmd, text=True, capture_output=True, timeout=120, check=False)


def write(path, text):
    mode = path.stat().st_mode & 0o777
    with tempfile.NamedTemporaryFile('w', dir=path.parent, delete=False) as handle:
        handle.write(text)
    os.chmod(handle.name, mode)
    os.replace(handle.name, path)


def healthy():
    """Service up, config valid, both fans turning."""
    if run('systemctl', 'is-active', '--quiet', 'coolercontrold').returncode:
        return 'coolercontrold is not running'
    if run('coolercontrold', 'check').returncode:
        return 'coolercontrold check failed'
    base = next(p.parent for p in Path('/sys/class/hwmon').glob('hwmon*/name') if p.read_text().strip() == 'system76')
    speeds = [int((base / f'{fan}_input').read_text()) for fan in FANS]
    return '' if min(speeds) > 300 else f'a fan is not turning: {speeds}'


def apply(files):
    keep = Path(tempfile.mkdtemp(prefix='coolercontrol-before.'))
    for name in files:
        shutil.copy2(ETC / name, keep / name)
    run('systemctl', 'stop', 'coolercontrold')
    for name, text in files.items():
        write(ETC / name, text)
    checked = run('coolercontrold', 'check')
    run('systemctl', 'start', 'coolercontrold')
    time.sleep(20)
    problem = healthy() if checked.returncode == 0 else checked.stdout + checked.stderr
    if problem:
        run('systemctl', 'stop', 'coolercontrold')
        for name in files:
            shutil.copy2(keep / name, ETC / name)
        run('systemctl', 'start', 'coolercontrold')
        print(f'put the old files back: {problem}', file=sys.stderr)
        return 1
    print(f'applied; the files from before are in {keep}')
    return 0


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--apply', action='store_true')
    args = ap.parse_args()
    files = {'config.toml': config((ETC / 'config.toml').read_text()), 'modes.json': modes(), 'alerts.json': alerts()}
    if args.apply:
        if os.geteuid():
            ap.error('--apply needs root')
        return apply(files)
    print(tables(), files['modes.json'], files['alerts.json'], sep='\n')
    return 0


if __name__ == '__main__':
    sys.exit(main())
