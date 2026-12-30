#!/usr/bin/python3 -I
"""PROJECT: coolercontrol
Run the Razer Laptop Cooling Pad (USB 1532:0f43) under serval by temperature, quiet first.

  __cooling_pad.py status              speed, temperatures and what set the speed
  __cooling_pad.py hold RPM [MINUTES]  keep one speed (default 60 minutes); real heat still raises it
  __cooling_pad.py auto                back to automatic
  __cooling_pad.py blink [TIMES] [--color blue]  blink the lights (default 3 times, red), then put them back
  __cooling_pad.py run                 the loop; cooling-pad.service starts it when the pad is plugged in
  __cooling_pad.py park                sent when the loop ends: a safe middle speed, or the lowest at shutdown
  sudo __cooling_pad.py install        copy to /usr/local/lib, add the udev rule and unit, start

Owner: the sysadmin agent. Piotr, 29 Dec 2026: the pad's buttons give three speeds, the middle one
is loud for whoever sits on the sofa, and it never follows the heat.

Why not a CoolerControl plugin: its Custom Device plugin starts a shell per reading every second,
reports a failed write as done, and logs an error a second while the pad is unplugged.

The pad takes 500 to 3200 rpm in steps of 50 and only confirms the speed it was asked for: it has
no tachometer. Speeds change rarely and slowly, because a changing hum is what people hear: the
temperatures are averaged, a drop waits, and each step is 50 rpm. Replayed over the 14 hours of
readings before it was installed: about 6 changes an hour, below 1500 rpm for over 90% of the time.
USB packets as in https://github.com/cortezbuilds/plasma-razer-cooling-pad (MIT), after
https://github.com/Benson5650/FanControl.RazerCoolingPadPlugin. The light packets are in
https://github.com/hbmartin/razer-cooling-pad-mac (MIT).
"""
import argparse
import fcntl
import glob
import json
import math
import os
import shutil
import signal
import subprocess
import sys
import time

DEV = '/dev/cooling-pad'
RUN = '/run/cooling-pad'
LIB = '/usr/local/lib/cooling-pad/cooling-pad.py'
LOW, HIGH, STEP = 500, 3200, 50
PARK = 1500      # the loop is gone or blind: enough air for any load, below the loud range
TICK = 2         # seconds between readings
DROP_WAIT = 180  # seconds a lower speed must stay wanted
LOUD = 1800      # rpm; from here up a drop waits only a third of that
MARGIN = 250     # rpm; smaller differences are left alone
REFRESH = 60     # seconds; sends the speed again, for a resume or a press on the pad's button
# (temperature, rpm). CPU and GPU averages carry the normal day; "fast" is the short CPU average
# and only matters when the processor is close to its limit.
CURVES = {
    'cpu': [(60, 600), (72, 900), (80, 1200), (86, 1600), (91, 2300), (95, 3200)],
    'gpu': [(55, 600), (66, 900), (73, 1200), (78, 1600), (83, 2400), (87, 3200)],
    'fast': [(90, 600), (94, 2000), (98, 3200)],
}
COLORS = {'red': (255, 0, 0), 'green': (0, 255, 0), 'blue': (0, 0, 255), 'white': (255, 255, 255)}
STEADY = 'green'   # Piotr, 30 Dec: a steady green, so he sees a red blink on it
WINDOWS = {'cpu': 45, 'gpu': 20, 'fast': 8}
# The path names both the pad and its first interface; ATTRS could not, they sit on different parents.
RULE = ('SUBSYSTEM=="hidraw", DEVPATH=="*:1.0/0003:1532:0F43.*", SYMLINK+="cooling-pad", '
        'TAG+="systemd", ENV{SYSTEMD_WANTS}+="cooling-pad.service"\n')
UNIT = f"""[Unit]
Description=Cooling pad speed by temperature (dotfiles scripts/__cooling_pad.py)
BindsTo=dev-cooling\\x2dpad.device
After=dev-cooling\\x2dpad.device
# Two minutes of failed starts end in a failed unit, which intake hands to the sysadmin.
StartLimitIntervalSec=300
StartLimitBurst=20

[Service]
ExecStart={LIB} run
ExecStopPost=-{LIB} park
Restart=on-failure
RestartSec=5
Group=decoder
UMask=0002
RuntimeDirectory=cooling-pad
RuntimeDirectoryMode=0775
CapabilityBoundingSet=
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateNetwork=yes
DevicePolicy=closed
DeviceAllow=char-hidraw rw
"""


def frame(transaction, args):
    """One 91-byte report; args start at the data size, then class, command and values."""
    report = bytearray(91)
    report[2] = transaction
    report[6:6 + len(args)] = bytes(args)
    report[89] = checksum(report)
    return report


def packet(rpm):
    return frame(2, [3, 13, 1, 1, 5, rpm // STEP, 0])


def checksum(report):
    value = 0
    for byte in report[3:89]:
        value ^= byte
    return value


def parse(report):
    if (report[1] != 2 or report[6:11] != bytes([3, 13, 1, 1, 5]) or report[89] != checksum(report)
            or not LOW <= report[11] * STEP <= HIGH):
        raise OSError('the pad gave no valid answer')
    return report[11] * STEP


def exchange(report, path):
    with open(path, 'rb+', buffering=0) as device:
        fcntl.flock(device, fcntl.LOCK_EX)
        fcntl.ioctl(device, 0xC05B4806, report)
        for _ in range(4):
            time.sleep(0.1)
            reply = bytearray(91)
            fcntl.ioctl(device, 0xC05B4807, reply)
            if reply[1] != 1:
                break
    return reply


def send(rpm, path=DEV):
    """Set the speed and return the one the pad confirms."""
    got = parse(exchange(packet(rpm), path))
    if got != rpm:
        raise OSError(f'asked for {rpm} rpm, the pad confirmed {got}')
    return got


def ask(args, path=DEV):
    """Send one light command (size, class, command, values) and return the pad's answer to it."""
    for _ in range(3):   # one lost packet must not leave the lights changed
        reply = exchange(frame(0x1F, args), path)
        if reply[1] == 2 and reply[7:9] == bytes(args[1:3]) and reply[89] == checksum(reply):
            return reply
    raise OSError('the pad gave no valid answer about its lights')


def light(level=None):
    """Set the brightness (0 to 255) or only read it; the pad is told not to store it."""
    if level is not None:
        ask([3, 15, 0x04, 0, 0, level])
    got = ask([3, 15, 0x84, 0, 0, 0])[11]
    if level not in (None, got):
        raise OSError(f'asked for brightness {level}, the pad reads {got}')
    return got


def effect(values=None):
    """Set the colour effect from the values an earlier call returned, or only read it."""
    if values is not None:
        ask([12, 15, 0x02, *values])
    got = bytes(ask([12, 15, 0x82, 0, 0])[9:21])
    # Store, zone and the last byte are the pad's own; effect, direction, speed and colours count.
    if values is not None and got[2:6] != bytes(values[2:6]):
        raise OSError('the pad did not take the light effect')
    return got


def steady(color):
    effect([0, 5, 1, 0, 0, 1, *color, 0, 0, 0])


def blink(times, color=None):
    """Blink and return the brightness it was put back to; dark lights blink on."""
    before, shown = light(), effect() if color else None
    level = 255 if color else before
    other = 0 if level >= 64 else 255
    try:
        if color:
            light(0)
            steady(color)
        for _ in range(times):
            light(level if color else other)
            time.sleep(0.6)
            light(other if color else level)
            time.sleep(0.6)
    finally:
        try:
            if shown:
                effect(shown)
        finally:
            light(before)
    return light()


def answer_blink():
    """Do the blink an agent asked for with a file, and leave the result in another."""
    try:
        with open(f'{RUN}/blink', encoding='ascii') as handle:
            times, _, name = handle.read().strip().partition(' ')
            times, color = min(max(int(times), 1), 10), COLORS.get(name)
    except FileNotFoundError:
        return
    except ValueError:
        times, color = 1, None
    os.remove(f'{RUN}/blink')
    try:
        result = f'blinked {times} times, brightness back at {blink(times, color)} of 255'
    except OSError as error:   # lights never stop the fan loop
        result = f'failed: {error}'
    save(f'{RUN}/blinked', result + '\n')


def curve(points, temp):
    if temp <= points[0][0]:
        return points[0][1]
    for (t0, r0), (t1, r1) in zip(points, points[1:]):
        if temp <= t1:
            return r0 + (r1 - r0) * (temp - t0) / (t1 - t0)
    return points[-1][1]


class Control:
    """Temperatures in, speed out. No clock and no hardware of its own, so a recorded day can be replayed."""

    def __init__(self, rpm=PARK):
        self.rpm = self.goal = rpm
        self.avg, self.last, self.low_since, self.why, self.holding = {}, None, None, 'start', False

    def step(self, now, cpu, gpu, hold=None):
        first = self.last is None
        gap = TICK if first else max(0.0, now - self.last)
        if gap > 30:   # the laptop slept: old averages mean nothing
            self.avg = {}
        self.last = now
        for name, value in (('cpu', cpu), ('fast', cpu), ('gpu', gpu)):
            old = self.avg.get(name, value)
            self.avg[name] = old + (value - old) * (1 - math.exp(-gap / WINDOWS[name]))
        wants = {name: curve(points, self.avg[name]) for name, points in CURVES.items()}
        self.why = max(wants, key=wants.get)
        want = wants[self.why]
        if first:   # a start is silent: straight to the wanted speed, and one hot reading is no reason to roar
            self.goal = min(want, PARK)
            self.rpm = round(self.goal / STEP) * STEP
        if hold is not None:
            if want < 2000:   # below real heat, his choice wins
                want, self.why = hold, 'hold'
            self.goal, self.low_since = want, None
        elif first or self.holding:   # a hold that ends goes straight back to automatic
            self.goal, self.low_since = self.goal if first else want, None
        elif want >= self.goal + MARGIN or (want >= HIGH and self.goal < HIGH):
            self.goal, self.low_since = want, None
        elif want <= self.goal - MARGIN or (want <= 600 < self.goal):
            self.low_since = now if self.low_since is None else self.low_since
            if now - self.low_since >= DROP_WAIT / (3 if self.goal >= LOUD else 1):
                self.goal, self.low_since = want, None
        else:
            self.low_since = None
        self.holding = hold is not None
        goal = min(HIGH, max(LOW, round(self.goal / STEP) * STEP))
        pace = STEP * (8 if self.goal >= 2000 and goal > self.rpm else 2)
        self.rpm += max(-pace, min(pace, goal - self.rpm))
        return self.rpm


def sensors():
    for name in glob.glob('/sys/class/hwmon/hwmon*/name'):
        with open(name, encoding='ascii') as handle:
            if handle.read().strip() == 'system76':
                base = os.path.dirname(name)
                return base + '/temp1_input', base + '/temp2_input'
    raise OSError('no system76 temperature sensors')


def read(path):
    with open(path, encoding='ascii') as handle:
        value = int(handle.read()) / 1000
    if not 1 <= value <= 120:
        raise OSError(f'{path} reads {value}')
    return value


def held(now):
    try:
        with open(f'{RUN}/hold', encoding='ascii') as handle:
            rpm, until = map(int, handle.read().split())
    except (OSError, ValueError):
        return None
    return rpm if now < until and LOW <= rpm <= HIGH else None


def save(path, text):
    with open(path + '.new', 'w', encoding='utf-8') as handle:
        handle.write(text)
    os.replace(path + '.new', path)


def run():
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    control, sent, sent_at, blind = Control(), None, 0.0, 0
    try:
        steady(COLORS[STEADY])   # the pad forgets it when unplugged, and plugging it in starts this loop
    except OSError as error:   # lights never stop the fan loop
        print(f'lights left as they are: {error}', flush=True)
    while True:
        now = time.monotonic()
        cpu = gpu = None
        try:
            cpu, gpu = (read(path) for path in sensors())
            blind = 0
            rpm = control.step(now, cpu, gpu, held(time.time()))
        except (OSError, ValueError) as error:
            blind += 1
            if blind == 5:
                print(f'no temperatures ({error}); pad at {PARK} rpm or more', flush=True)
            rpm = control.rpm if blind < 5 else max(PARK, control.rpm)
        if rpm != sent or now - sent_at >= REFRESH:
            send(rpm)   # a failure ends the loop; systemd starts it again
            sent, sent_at = rpm, now
        save(f'{RUN}/status.json', json.dumps({
            'time': int(time.time()), 'rpm': rpm, 'goal': round(control.goal), 'by': control.why if not blind else 'blind',
            'cpu_c': cpu, 'gpu_c': gpu, 'average_c': {k: round(v, 1) for k, v in control.avg.items()}}) + '\n')
        answer_blink()
        time.sleep(TICK)


def install():
    os.makedirs(os.path.dirname(LIB), exist_ok=True)
    shutil.copyfile(os.path.realpath(__file__), LIB + '.new')
    os.chmod(LIB + '.new', 0o755)
    os.replace(LIB + '.new', LIB)
    save('/etc/udev/rules.d/71-cooling-pad.rules', RULE)
    save('/etc/systemd/system/cooling-pad.service', UNIT)
    for cmd in (['systemctl', 'daemon-reload'], ['udevadm', 'control', '--reload-rules'],
                ['udevadm', 'trigger', '--action=add', '--subsystem-match=hidraw'], ['udevadm', 'settle'],
                ['systemctl', 'restart', 'cooling-pad.service']):
        subprocess.run(cmd, check=True, timeout=60)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('verb', choices=('status', 'hold', 'auto', 'blink', 'run', 'park', 'install'))
    ap.add_argument('rpm', nargs='?', type=int, help='speed for hold, times for blink')
    ap.add_argument('minutes', nargs='?', type=int, default=60)
    ap.add_argument('--color', choices=COLORS, default='red', help='blink in this colour')
    args = ap.parse_args()
    if args.verb in ('status', 'hold', 'auto', 'blink') and not os.path.isdir(RUN):
        sys.exit('the pad is not plugged in, or cooling-pad.service is not running')
    if args.verb == 'hold':
        if args.rpm is None or not LOW <= args.rpm <= HIGH:
            ap.error(f'hold needs a speed from {LOW} to {HIGH}')
        save(f'{RUN}/hold', f'{args.rpm} {int(time.time()) + args.minutes * 60}\n')
    elif args.verb == 'auto':
        if os.path.exists(f'{RUN}/hold'):
            os.remove(f'{RUN}/hold')
    elif args.verb == 'blink':
        times = 3 if args.rpm is None else args.rpm
        if not 1 <= times <= 10:
            ap.error('blink needs 1 to 10 times')
        if os.path.exists(f'{RUN}/blinked'):
            os.remove(f'{RUN}/blinked')
        save(f'{RUN}/blink', f'{times} {args.color}\n')
        for _ in range(100):   # the loop looks every two seconds
            time.sleep(0.2)
            if os.path.exists(f'{RUN}/blinked'):
                break
        else:
            sys.exit('no answer from cooling-pad.service in 20 seconds')
        with open(f'{RUN}/blinked', encoding='utf-8') as handle:
            result = handle.read().strip()
        if result.startswith('failed'):
            sys.exit(result)
        print(result)
    elif args.verb == 'status':
        with open(f'{RUN}/status.json', encoding='utf-8') as handle:
            print(handle.read(), end='')
    elif args.verb == 'park':
        if os.path.exists(DEV):   # quiet when the computer is going off, safe when only the loop ended
            state = subprocess.run(['systemctl', 'is-system-running'], text=True, capture_output=True, timeout=5, check=False)
            send(LOW if state.stdout.strip() == 'stopping' else PARK)
    else:
        {'run': run, 'install': install}[args.verb]()
    return 0


if __name__ == '__main__':
    sys.exit(main())
