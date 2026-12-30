import importlib.util
from pathlib import Path

import pytest

SPEC = importlib.util.spec_from_file_location('cooling_pad', Path(__file__).parents[2] / 'scripts/__cooling_pad.py')
pad = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(pad)


def feed(control, seconds, cpu, gpu, start=0, hold=None):
    speeds = [control.step(now, cpu, gpu, hold) for now in range(start, start + seconds, pad.TICK)]
    return speeds


def test_packet_asks_for_the_speed_and_parses_back():
    report = pad.packet(1250)
    assert (len(report), report[11] * 50) == (91, 1250)
    report[1] = 2
    assert pad.parse(report) == 1250


@pytest.mark.parametrize('spoil', [{1: 1}, {11: 0}, {89: 0}])
def test_a_bad_answer_is_an_error(spoil):
    report = pad.packet(1250)
    report[1] = 2
    for index, value in spoil.items():
        report[index] = value
    with pytest.raises(OSError):
        pad.parse(report)


def test_a_cool_laptop_gets_the_quiet_speed():
    assert feed(pad.Control(), 600, 50, 45)[-1] == 600


def test_a_start_goes_straight_to_the_wanted_speed_and_never_roars():
    assert pad.Control().step(0, 50, 45) == 600
    assert pad.Control().step(0, 99, 45) == pad.PARK


@pytest.mark.parametrize('state,speed', [('running', pad.PARK), ('degraded', pad.PARK), ('stopping', pad.LOW)])
def test_park_is_quiet_only_at_shutdown(monkeypatch, tmp_path, state, speed):
    sent = []
    monkeypatch.setattr(pad, 'DEV', str(tmp_path))
    monkeypatch.setattr(pad, 'send', sent.append)
    monkeypatch.setattr(pad.subprocess, 'run', lambda *_, **__: pad.subprocess.CompletedProcess([], 1, state + '\n'))
    monkeypatch.setattr(pad.sys, 'argv', ['pad', 'park'])
    pad.main()
    assert sent == [speed]


def test_a_short_spike_is_not_heard():
    control = pad.Control()
    feed(control, 600, 55, 50)
    assert max(feed(control, 6, 92, 50, start=600)) == 600


def test_lasting_heat_gets_full_speed():
    control = pad.Control()
    feed(control, 600, 55, 50)
    assert feed(control, 180, 99, 50, start=600)[-1] == pad.HIGH


def test_a_hot_graphics_card_alone_raises_it():
    control = pad.Control()
    feed(control, 600, 55, 50)
    assert feed(control, 180, 60, 84, start=600)[-1] >= 2300


def test_every_speed_is_one_the_pad_takes_and_steps_stay_small():
    control, speeds = pad.Control(), []
    for block, temp in enumerate((50, 80, 99, 70, 88, 40)):
        speeds += feed(control, 300, temp, temp - 10, start=block * 300)
    assert all(pad.LOW <= s <= pad.HIGH and s % 50 == 0 for s in speeds)
    assert max(abs(b - a) for a, b in zip(speeds, speeds[1:])) <= 400


def test_wobbling_heat_leaves_the_speed_alone():
    control = pad.Control()
    feed(control, 600, 74, 60)
    speeds = {control.step(600 + i * 2, 74 + (4 if i // 30 % 2 else -4), 60) for i in range(600)}
    assert len(speeds) == 1


def test_hold_wins_until_the_heat_is_real():
    control = pad.Control()
    assert feed(control, 300, 82, 70, hold=600)[-1] == 600
    assert feed(control, 180, 99, 80, start=300, hold=600)[-1] == pad.HIGH


def test_the_end_of_a_hold_goes_back_to_automatic_at_once():
    control = pad.Control()
    feed(control, 300, 50, 45, hold=1500)
    assert feed(control, 24, 50, 45, start=300)[-1] == 600


def test_the_loop_speeds_up_when_it_loses_the_sensors(monkeypatch, tmp_path):
    sent, clock = [], iter(range(0, 1000, 2))
    monkeypatch.setattr(pad, 'RUN', str(tmp_path))
    monkeypatch.setattr(pad, 'send', sent.append)
    monkeypatch.setattr(pad.time, 'monotonic', lambda: next(clock))
    monkeypatch.setattr(pad.signal, 'signal', lambda *_: None)
    good = tmp_path / 'temp'
    good.write_text('45000')
    monkeypatch.setattr(pad, 'sensors', lambda: (str(good), str(good)))
    ticks = iter(range(400))

    def sleep(_):
        tick = next(ticks)
        if tick == 350:
            good.unlink()
        if tick == 380:
            raise SystemExit
    monkeypatch.setattr(pad.time, 'sleep', sleep)
    with pytest.raises(SystemExit):
        pad.run()
    assert 600 in sent and sent[-1] == pad.PARK


class Lights:
    """A pad that keeps a brightness and can fail on the nth packet."""

    def __init__(self, level, fail_at=None):
        self.level, self.fail_at, self.seen, self.count = level, fail_at, [], 0

    def __call__(self, report, _path):
        self.count += 1
        reply = bytearray(report)
        reply[1] = 3 if self.count == self.fail_at else 2
        if report[8] == 0x04 and reply[1] == 2:
            self.level = report[11]
            self.seen.append(self.level)
        reply[11] = self.level
        reply[89] = pad.checksum(reply)
        return reply


@pytest.fixture
def quick(monkeypatch, tmp_path):
    monkeypatch.setattr(pad, 'RUN', str(tmp_path))
    monkeypatch.setattr(pad.time, 'sleep', lambda _: None)
    return tmp_path


@pytest.mark.parametrize('level,other', [(255, 0), (100, 0), (0, 255)])
def test_a_blink_puts_the_lights_back(monkeypatch, quick, level, other):
    lights = Lights(level)
    monkeypatch.setattr(pad, 'exchange', lights)
    assert pad.blink(3) == level
    assert (lights.seen.count(other), lights.level) == (3, level)


def test_a_blink_that_fails_halfway_still_puts_them_back_and_spares_the_loop(monkeypatch, quick):
    lights = Lights(200, fail_at=3)
    monkeypatch.setattr(pad, 'exchange', lights)
    (quick / 'blink').write_text('3\n')
    pad.answer_blink()
    assert lights.level == 200
    assert (quick / 'blinked').read_text().startswith('failed')
    assert not (quick / 'blink').exists()


def test_no_request_touches_nothing(monkeypatch, quick):
    monkeypatch.setattr(pad, 'exchange', lambda *_: pytest.fail('sent'))
    pad.answer_blink()
    assert not (quick / 'blinked').exists()
