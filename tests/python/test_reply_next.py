"""Exercise the reply cycle with no Slack, editor, or desktop side effects."""
import json
import os
import subprocess
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[2] / "scripts/__reply_next.sh"
JOB = {"key": "C1-1.000001", "channel": "C1", "thread": "1.000001",
       "label": "infra", "draft": "original\n"}


def executable(path, text):
    path.write_text(text)
    path.chmod(0o755)
    return str(path)


def setup(tmp_path, jobs, action="skip"):
    bindir = tmp_path / "bin"
    bindir.mkdir()
    state = tmp_path / "state"
    state.write_text(json.dumps({"jobs": jobs, "calls": []}))
    job = executable(bindir / "job", '''#!/usr/bin/env python3
import json, os, sys
p = os.environ['STATE']; s = json.load(open(p)); a = sys.argv[1:]; s['calls'].append(a)
if a[0] == 'next':
    if not s['jobs']:
        json.dump(s, open(p, 'w')); sys.exit(3)
    print(json.dumps(s['jobs'][0]))
elif a[0] == 'refresh':
    item = s['jobs'][0]; moved = item.get('moved', False)
    if moved: s['jobs'].pop(0)
    print(json.dumps({'moved': moved}))
json.dump(s, open(p, 'w'))
''')
    launcher = executable(bindir / "launch", '''#!/usr/bin/env python3
import json, os, sys
open(os.environ['LAUNCH'], 'w').write(json.dumps(sys.argv[1:]))
''')
    terminal = executable(bindir / "terminal", '''#!/usr/bin/env python3
import os, sys
p = sys.argv[-1]; action = os.environ['ACTION']
if action == 'save': open(p, 'w').write('edited reply\\nsecond line\\n')
if action == 'steer': open(p, 'w').write('>> make it shorter\\nignore me\\n')
''')
    executable(bindir / "xclip", '#!/bin/sh\ncat > "$CLIP"\n')
    executable(bindir / "xdotool", '#!/bin/sh\nprintf "%s\\n" "$*" >> "$XDOS"\n[ "$1" != search ] || echo 123\n')
    executable(bindir / "notify-send", '#!/bin/sh\nprintf "%s\\n" "$*" >> "$TOAST"\n')
    env = {**os.environ, "PATH": f"{bindir}:{os.environ['PATH']}", "REPLY_JOB_BIN": job,
           "SLACK_LAUNCH_BIN": launcher, "REPLY_POPUP_BIN": terminal, "REPLY_SLACK_SETTLE": "0", "STATE": str(state),
           "SLACK_TEAM_ID": "T123", "ACTION": action, "LAUNCH": str(tmp_path / "launch"),
           "CLIP": str(tmp_path / "clip"), "XDOS": str(tmp_path / "xdos"), "TOAST": str(tmp_path / "toast"),
           "TMPDIR": str(tmp_path)}
    return env, state


def run(env):
    subprocess.run([str(SCRIPT)], env=env, check=True, timeout=10)


def test_no_jobs(tmp_path):
    env, state = setup(tmp_path, [])
    run(env)
    assert (tmp_path / 'toast').read_text().strip() == '-a reply-job no ready replies'
    assert json.loads(state.read_text())['calls'] == [['next', '--json']]


def test_moved_then_next_saves_to_clipboard(tmp_path):
    moved = {**JOB, 'key': 'C0-top', 'moved': True}
    env, state = setup(tmp_path, [moved, JOB], 'save')
    run(env)
    assert json.loads(state.read_text())['calls'] == [['next', '--json'], ['refresh', 'C0-top'],
        ['next', '--json'], ['refresh', JOB['key']]]
    assert json.loads((tmp_path / 'launch').read_text()) == ['slack://channel?team=T123&id=C1&message=1.000001&thread_ts=1.000001']
    assert (tmp_path / 'clip').read_text() == 'edited reply\nsecond line\n'
    xdos = (tmp_path / 'xdos').read_text().splitlines()
    assert xdos[-2:] == ['search --class Slack', 'windowactivate 123']  # Slack gets the keyboard for the paste
    assert sorted(xdos[:-2]) == ['search --sync --limit 1 --class ^reply-job$', 'windowactivate --sync 123']  # the editor got it first
    assert 'pasted to clipboard: infra' in (tmp_path / 'toast').read_text()
    assert not list(tmp_path.glob('tmp.*/draft'))


def test_steer_and_top_channel(tmp_path):
    env, state = setup(tmp_path, [{**JOB, 'thread': 'top'}], 'steer')
    run(env)
    assert json.loads(state.read_text())['calls'][-1] == ['open', '--ch', 'C1', '--thread', 'top',
        '--words', 'make it shorter', '--label', 'infra']
    assert json.loads((tmp_path / 'launch').read_text()) == ['slack://channel?team=T123&id=C1']
    assert not (tmp_path / 'clip').exists()
    assert not (tmp_path / 'toast').exists()


def test_quit_without_save_skips(tmp_path):
    env, state = setup(tmp_path, [JOB])
    run(env)
    assert len(json.loads(state.read_text())['calls']) == 2
    assert not (tmp_path / 'clip').exists()
    assert not (tmp_path / 'toast').exists()
