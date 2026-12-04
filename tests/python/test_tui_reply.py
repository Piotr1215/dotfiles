import importlib.util
import json
from pathlib import Path
import subprocess

PATH = Path(__file__).resolve().parents[2] / 'scripts/__tui_reply.py'
spec = importlib.util.spec_from_file_location('tui_reply', PATH)
reply = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reply)
TASK = '926280b1-b742-42af-9524-46b716abbc6b'
DRAFT = '11f6585d-2e90-487c-b800-a119ac9a0f68'

def row(uuid, *notes, tags=(), status='pending'):
    return {'uuid': uuid, 'status': status, 'tags': list(tags),
            'annotations': [{'description': n} for n in notes]}

def test_linked_reply_and_closed_reply():
    task = row(TASK, f'reply: {DRAFT}')
    draft = row(DRAFT, 'draft: hello', tags=['piotr', 'draft'])
    assert reply.find_reply(task, [task, draft]) == draft
    draft['status'] = 'completed'
    assert reply.find_reply(task, [task, draft]) is None

def test_draft_on_task():
    task = row(TASK, 'draft: hello')
    assert reply.find_reply(task, [task]) == task

def test_shortcut_print_and_missing(monkeypatch, capsys):
    task = row(TASK, f'reply: {DRAFT}')
    draft = row(DRAFT, 'draft: hello', tags=['piotr', 'draft'])
    monkeypatch.setattr(reply.subprocess, 'run', lambda *a, **k: subprocess.CompletedProcess(a, 0, json.dumps([task, draft])))
    monkeypatch.setattr(reply.nav, 'annotation_urls', lambda row: ['https://linear.app/loft/issue/IT-1358'])
    assert reply.main([TASK, '--print']) == 0
    assert capsys.readouterr().out == f'reply: {DRAFT}\nopen: https://linear.app/loft/issue/IT-1358\ndraft: hello\n'
    task['annotations'] = []
    assert reply.main([TASK, '--print']) == 0
    assert capsys.readouterr().out == 'No pending reply for this task.\n'

def test_key_two_runs_selected_task_dry_run(tmp_path):
    import os
    task = row(TASK, f'reply: {DRAFT}')
    draft = row(DRAFT, 'target: slack:C0735R36BJS/1796228892.487949 https://loft-labs-inc.slack.com/archives/C0735R36BJS/p1796228892487949', 'draft: hello', tags=['piotr', 'draft'])
    fake = tmp_path / 'task'
    fake.write_text('#!/bin/sh\ncat ' + str(tmp_path / 'rows.json') + '\n')
    fake.chmod(0o755)
    (tmp_path / 'rows.json').write_text(json.dumps([task, draft]))
    result = subprocess.run([str(PATH.parent / '__tui_shortcut_2.sh'), TASK, '--print'],
                            env={**os.environ, 'TUI_TASK_COMMAND': str(fake)}, capture_output=True, text=True, check=True)
    assert f'reply: {DRAFT}' in result.stdout
    assert 'open: https://loft-labs-inc.slack.com/archives/C0735R36BJS/p1796228892487949' in result.stdout
    assert 'draft: hello' in result.stdout

def test_close_notice_only_for_pending_reply(monkeypatch, capsys):
    task = row(TASK, f'reply: {DRAFT}', status='completed')
    draft = row(DRAFT, 'draft: hello', tags=['piotr', 'draft'])
    calls = []
    def run(argv, **kwargs):
        calls.append(argv)
        return subprocess.CompletedProcess(argv, 0, json.dumps([task, draft]) if argv[0] == 'task' else '')
    monkeypatch.setattr(reply.subprocess, 'run', run)
    monkeypatch.setattr(reply.nav, 'annotation_urls', lambda row: [])
    assert reply.main([TASK, '--notice']) == 0
    assert calls[-1][:3] == ['notify-send', '--expire-time=30000', '--action=open=Open reply']
    draft['status'] = 'completed'
    calls.clear()
    assert reply.main([TASK, '--notice']) == 0
    assert len(calls) == 1
    assert capsys.readouterr().out == ''

def test_close_notice_broken_lookup_fails_silently(monkeypatch, capsys):
    def broken(*args, **kwargs):
        raise subprocess.TimeoutExpired('task', 2)
    monkeypatch.setattr(reply.subprocess, 'run', broken)
    assert reply.main([TASK, '--notice']) == 0
    assert capsys.readouterr().out == ''

def test_close_notice_broken_link_does_not_notify(monkeypatch, capsys):
    task = row(TASK, 'reply: nonexistent', status='completed')
    calls = []
    def run(argv, **kwargs):
        calls.append(argv)
        return subprocess.CompletedProcess(argv, 0, json.dumps([task]))
    monkeypatch.setattr(reply.subprocess, 'run', run)
    assert reply.main([TASK, '--notice']) == 0
    assert len(calls) == 1
    assert capsys.readouterr().out == ''

def test_sent_on_task_clears_own_reply():
    task = row(TASK, 'draft: hello', 'sent: posted')
    assert reply.find_reply(task, [task]) is None
    task['annotations'].append({'description': 'draft: revised'})
    assert reply.find_reply(task, [task]) == task

def test_missing_reply_notifies_in_interactive_mode(monkeypatch, capsys):
    task = row(TASK)
    calls = []
    monkeypatch.setattr(reply.subprocess, 'run', lambda *a, **k: subprocess.CompletedProcess(a, 0, json.dumps([task])))
    monkeypatch.setattr(reply.subprocess, 'Popen', lambda argv, **kwargs: calls.append(argv))
    assert reply.main([TASK]) == 0
    assert capsys.readouterr().out == 'No pending reply for this task.\n'
    assert calls == [['notify-send', 'No pending reply for this task.']]
