""";;msg in a Linear comment box (Chrome): __slack_msg.py takes the Linear path.

Piotr, 7 Dec, with a Linear comment open on DEVOPS-2045: "I would like us to extend the MSG ... which would work in the same
way how the MSG works, but instead help me with responses in linear". Every outside command (xdotool, xprop, xclip,
notify-send, the intake emitter) is a stub on PATH; nothing here touches his windows, clipboard or Linear.
"""
import importlib.util
import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

MSG = Path(__file__).resolve().parents[2] / "scripts/__slack_msg.py"
spec = importlib.util.spec_from_file_location("slack_msg_linear", MSG)
slack_msg = importlib.util.module_from_spec(spec)
spec.loader.exec_module(slack_msg)

INBOX = "Inbox › DEVOPS-2045 self-host renovate, uninstall the hosted mend renovate app - Google Chrome"


@pytest.mark.parametrize("title,want", [
    (INBOX, ("DEVOPS-2045", "self-host renovate, uninstall the hosted mend renovate app")),
    ("DEVOPS-2045 self-host renovate - Google Chrome", ("DEVOPS-2045", "self-host renovate")),
    ("My issues › Active › ENG-7 fix it - Google Chrome", ("ENG-7", "fix it")),
    ("DEVOPS-2045 fix renovate by Piotr1215 · Pull Request #12 · loft-sh/x · GitHub - Google Chrome", None),
    ("Installed GitHub App - vCluster QA Bot - Google Chrome", None),
    ("Inbox - Linear - Google Chrome", None),
    ("DEVOPS-2045: fix - Google Chrome", None),
])
def test_only_linear_title_shapes_name_an_issue(title, want):
    assert slack_msg.linear_issue_of(title) == want


def run(tmp_path, *, title=INBOX, window_class="google-chrome", box="say we ship Monday ;;msg", clip="old clip", emit_code=0):
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    calls, clipfile = tmp_path / "calls", tmp_path / "clip"
    if clip is not None:
        clipfile.write_text(clip)
    (bin_dir / "xdotool").write_text(f'''#!/bin/sh
if [ "$1" = getactivewindow ]; then echo 123; exit 0; fi
if [ "$1" = getwindowname ]; then printf '%s\\n' "$FAKE_TITLE"; exit 0; fi
printf '%s\\n' "xdotool $*" >> "{calls}"
case "$*" in *ctrl+c*) [ -n "$FAKE_BOX_SET" ] && printf '%s' "$FAKE_BOX" > "{clipfile}";; esac
''')
    (bin_dir / "xprop").write_text('#!/bin/sh\nprintf \'WM_CLASS = "x", "%s"\\n\' "$FAKE_WINDOW_CLASS"\n')
    (bin_dir / "xclip").write_text(f'''#!/bin/sh
case "$*" in *-o*) [ -f "{clipfile}" ] && cat "{clipfile}" || exit 1;; *) cat > "{clipfile}";; esac
''')
    (bin_dir / "notify-send").write_text(f'#!/bin/sh\nprintf "%s\\n" "notify-send $*" >> "{calls}"\n')
    (bin_dir / "emit").write_text(f'#!/usr/bin/env python3\nimport json, sys\nopen("{tmp_path / "emit.json"}", "w").write(json.dumps(sys.argv[1:]))\nsys.exit({emit_code})\n')
    for f in bin_dir.iterdir():
        f.chmod(0o755)
    env = {**os.environ, "SLACK_PLACE_SOCK": str(tmp_path / "no-slack.sock"), "XDG_STATE_HOME": str(tmp_path / "state"),
           "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}", "SLACK_MSG_EMIT": str(bin_dir / "emit"),
           "FAKE_TITLE": title, "FAKE_WINDOW_CLASS": window_class, "FAKE_BOX": box or "", "FAKE_BOX_SET": "1" if box is not None else ""}
    code = subprocess.run([sys.executable, str(MSG), "6"], env=env, timeout=15).returncode
    emitted = json.loads((tmp_path / "emit.json").read_text()) if (tmp_path / "emit.json").exists() else None
    return code, emitted, calls.read_text() if calls.exists() else "", clipfile.read_text() if clipfile.exists() else None


def test_msg_in_a_linear_box_reads_clears_and_emits_a_linear_request(tmp_path):
    code, emitted, calls, clip = run(tmp_path)
    assert code == 0
    assert emitted == ["--source", "slack-msg", "--kind", "reply-request", "--title", "say we ship Monday",
                       "--meta", "place=linear", "--meta", "issue=DEVOPS-2045", "--meta", "how=page",
                       "--meta", "label=DEVOPS-2045 self-host renovate, uninstall the hosted mend renovate app"]
    lines = calls.splitlines()
    assert lines[0].count("BackSpace") == 6
    assert "xdotool key --clearmodifiers ctrl+a ctrl+c" in lines[1]
    assert lines[-1] == "xdotool key --clearmodifiers ctrl+a BackSpace"
    assert "notify-send" not in calls
    assert clip == "old clip"  # his clipboard is back as it was


def test_an_empty_linear_box_still_asks_for_a_draft(tmp_path):
    code, emitted, _, clip = run(tmp_path, box=None)
    assert code == 0 and emitted[emitted.index("--title") + 1] == "(no words)"
    assert clip == "old clip"


def test_a_failed_emit_leaves_his_words_on_the_clipboard(tmp_path):
    code, _, calls, clip = run(tmp_path, emit_code=7)
    assert code == 1
    assert clip == "say we ship Monday"
    assert "your words are on the clipboard" in calls and ";;msg failed" in calls


def test_chrome_on_another_page_takes_the_old_toast_and_touches_nothing(tmp_path):
    code, emitted, calls, clip = run(tmp_path, title="Installed GitHub App - vCluster QA Bot - Google Chrome")
    assert code == 1 and emitted is None
    assert "ctrl+a" not in calls and "ctrl+c" not in calls
    assert ";;msg failed" in calls and "Slack place helper is not running" in calls
    assert clip == "old clip"


def test_a_github_page_naming_an_issue_never_takes_the_linear_path(tmp_path):
    code, emitted, calls, _ = run(tmp_path, title="DEVOPS-2045 fix renovate by Piotr1215 · Pull Request #12 · loft-sh/x · GitHub - Google Chrome")
    assert code == 1 and emitted is None and "ctrl+c" not in calls
