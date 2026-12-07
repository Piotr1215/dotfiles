import importlib.util
import json
from pathlib import Path
import subprocess
import time

import pytest

PATH = Path(__file__).resolve().parents[2] / 'scripts/__tui_reply.py'
spec = importlib.util.spec_from_file_location('tui_reply', PATH)
reply = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reply)
TASK = '926280b1-b742-42af-9524-46b716abbc6b'
DRAFT = '11f6585d-2e90-487c-b800-a119ac9a0f68'

@pytest.fixture(autouse=True)
def no_live_reply_jobs(monkeypatch, tmp_path):
    monkeypatch.setenv('REPLY_JOB_BIN', str(tmp_path / 'missing-job-bin'))
    monkeypatch.setenv('TUI_REPLY_LOCK_DIR', str(tmp_path / 'locks'))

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
    assert capsys.readouterr().out == f'locate: {TASK}\n'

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

def test_no_thread_hands_the_task_to_the_drafter(monkeypatch, capsys):
    task = row(TASK)
    task['description'] = 'Consider signed commits'
    calls = []
    monkeypatch.setattr(reply.subprocess, 'run', lambda *a, **k: subprocess.CompletedProcess(a, 0, json.dumps([task])))
    monkeypatch.setattr(reply.subprocess, 'Popen', lambda argv, **kwargs: calls.append(argv))
    assert reply.main([TASK]) == 0
    assert capsys.readouterr().out == 'Finding where to reply: Consider signed commits\n'
    assert calls == [[reply.sys.executable, str(PATH), '--locate', TASK]]

def test_repeat_press_while_locate_runs_does_not_start_another(tmp_path, monkeypatch, capsys):
    import fcntl
    task = row(TASK)
    calls = []
    monkeypatch.setattr(reply.subprocess, 'run', lambda *a, **k: subprocess.CompletedProcess(a, 0, json.dumps([task])))
    monkeypatch.setattr(reply.subprocess, 'Popen', lambda argv, **kwargs: calls.append(argv))
    folder = tmp_path / 'locks'
    folder.mkdir()
    with (folder / TASK).open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        assert reply.main([TASK]) == 0
        assert capsys.readouterr().out.startswith('Already finding where to reply:')
        assert calls == []
    assert reply.main([TASK]) == 0
    assert len(calls) == 1

def test_lock_is_held_by_detached_lookup(tmp_path, monkeypatch, capsys):
    task = row(TASK)
    job = tmp_path / 'job'
    job.write_text("#!/bin/sh\ntouch \"$STUB_DIR/started\"\nsleep 1\necho '{\"state\":\"ok\",\"action\":\"none\"}'\n")
    job.chmod(0o755)
    monkeypatch.setenv('STUB_DIR', str(tmp_path))
    monkeypatch.setenv('REPLY_JOB_BIN', str(job))
    assert reply.locate(task)
    assert wait_for(tmp_path / 'started') == ''
    assert reply.locate(task)
    assert 'Already finding where to reply:' in capsys.readouterr().out

def test_locate_that_cannot_start_reports_failure(monkeypatch, capsys):
    task = row(TASK)
    monkeypatch.setattr(reply.subprocess, 'run', lambda *a, **k: subprocess.CompletedProcess(a, 0, json.dumps([task])))
    def fail(*args, **kwargs):
        raise OSError('no python')
    monkeypatch.setattr(reply.subprocess, 'Popen', fail)
    assert reply.main([TASK]) == 0
    assert capsys.readouterr().out.startswith('Could not start finding where to reply:')

def locate_stub(tmp_path, monkeypatch, answer, code=0):
    job_bin = tmp_path / 'job'
    job_bin.write_text('#!/bin/sh\nprintf "%s\\n" "$@" >> "$STUB_DIR/job.log"\n'
                       f"echo '{answer}'\necho 'reply-job: lookup failed' >&2\nexit {code}\n")
    desk_bin = tmp_path / 'desk'
    desk_bin.write_text('#!/bin/sh\nprintf "%s\\n" "$@" > "$STUB_DIR/desk.log"\n')
    for path in (job_bin, desk_bin):
        path.chmod(0o755)
    monkeypatch.setenv('STUB_DIR', str(tmp_path))
    monkeypatch.setenv('REPLY_JOB_BIN', str(job_bin))
    monkeypatch.setenv('REPLY_DESK_BIN', str(desk_bin))
    notes = []
    monkeypatch.setattr(reply, 'locate_result', lambda text, failure=False: notes.append(text))
    real = reply.subprocess.Popen
    monkeypatch.setattr(reply.subprocess, 'Popen', lambda argv, **kw: notes.append(argv[1]) if argv[0] == 'notify-send' else real(argv, **kw))
    return notes

def wait_for(path):
    deadline = time.monotonic() + 2
    while not path.exists() and time.monotonic() < deadline:
        time.sleep(0.01)
    return path.read_text() if path.exists() else None

def test_locate_opens_the_desk_on_the_job_the_drafter_placed(tmp_path, monkeypatch):
    notes = locate_stub(tmp_path, monkeypatch, '{"state":"ok","key":"C0735R36BJS-1796113519.865749","action":"opened"}')
    assert reply.main(['--locate', TASK]) == 0
    assert (tmp_path / 'job.log').read_text() == f'from-task\n{TASK}\n'
    assert wait_for(tmp_path / 'desk.log') == '--key\nC0735R36BJS-1796113519.865749\n'
    assert notes == []

def test_locate_with_no_place_says_why(tmp_path, monkeypatch):
    notes = locate_stub(tmp_path, monkeypatch, '{"state":"ok","action":"none","why":"nobody asked about it"}')
    assert reply.main(['--locate', TASK]) == 0
    assert notes == ['No place to reply: nobody asked about it']
    assert not (tmp_path / 'desk.log').exists()

def test_locate_failure_names_the_error(tmp_path, monkeypatch):
    notes = locate_stub(tmp_path, monkeypatch, '', code=1)
    assert reply.main(['--locate', TASK]) == 1
    assert notes == ['Could not find where to reply: reply-job: lookup failed']

def test_locate_result_uses_tmux_and_only_notifies_unshown_failures(monkeypatch, capsys):
    calls = []
    monkeypatch.setattr(reply.subprocess, 'run', lambda argv, **kwargs: calls.append(argv))
    monkeypatch.setattr(reply, 'notify', lambda text: calls.append(['notify-send', text]))
    reply.locate_result('No place to reply')
    reply.locate_result('Lookup failed', failure=True)
    assert calls == [['tmux', 'display-message', 'No place to reply'],
                     ['tmux', 'display-message', 'Lookup failed']]
    def no_tmux(*args, **kwargs):
        raise OSError('no tmux')
    monkeypatch.setattr(reply.subprocess, 'run', no_tmux)
    reply.locate_result('No place to reply')
    reply.locate_result('Lookup failed', failure=True)
    assert capsys.readouterr().out == 'No place to reply\n'
    assert calls[-1] == ['notify-send', 'Lookup failed']

def test_linear_job_on_the_tasks_issue_opens_the_desk(tmp_path, monkeypatch, capsys):
    task = row(TASK)
    task['linear_issue_id'] = 'DEVOPS-2092'
    stub_commands(tmp_path, monkeypatch, task, [{'key': 'linear-DEVOPS-2045', 'channel': 'linear', 'thread': 'DEVOPS-2045'},
                                               {'key': 'linear-DEVOPS-2092', 'channel': 'linear', 'thread': 'DEVOPS-2092'}])
    assert reply.main([TASK, '--print']) == 0
    assert capsys.readouterr().out == 'desk: linear-DEVOPS-2092\n'

def stub_commands(tmp_path, monkeypatch, task, jobs):
    (tmp_path / 'rows.json').write_text(json.dumps([task]))
    (tmp_path / 'jobs.json').write_text(json.dumps(jobs))
    task_bin = tmp_path / 'task'
    job_bin = tmp_path / 'job'
    desk_bin = tmp_path / 'desk'
    task_bin.write_text('#!/bin/sh\ncat "$STUB_DIR/rows.json"\n')
    job_bin.write_text('#!/bin/sh\nprintf "%s\\n" "$@" >> "$STUB_DIR/job.log"\n'
                       'cat "$STUB_DIR/jobs.json"\nexit "${JOB_EXIT:-0}"\n')
    desk_bin.write_text('#!/bin/sh\nprintf "%s\\n" "$@" > "$STUB_DIR/desk.log"\n')
    for path in (task_bin, job_bin, desk_bin):
        path.chmod(0o755)
    monkeypatch.setenv('STUB_DIR', str(tmp_path))
    monkeypatch.setenv('TUI_TASK_COMMAND', str(task_bin))
    monkeypatch.setenv('REPLY_JOB_BIN', str(job_bin))
    monkeypatch.setenv('REPLY_DESK_BIN', str(desk_bin))
    monkeypatch.delenv('JOB_EXIT', raising=False)
    return job_bin

def test_linked_thread_opens_first_job(tmp_path, monkeypatch, capsys):
    """Piotr, 6 Dec: "key 2 opens the desk on the thread's open reply job when the task has one"."""
    task = row(TASK, 'slack:https://slack.example/archives/C123/p1796076764160429', 'draft: old')
    jobs = [{'key': 'first', 'channel': 'C123', 'thread': '1796076764.160429', 'state': 'drafting'},
            {'key': 'second', 'channel': 'C123', 'thread': '1796076764.160429', 'state': 'ready'}]
    stub_commands(tmp_path, monkeypatch, task, jobs)
    assert reply.main([TASK, '--print']) == 0
    assert capsys.readouterr().out == 'desk: first\n'
    assert not (tmp_path / 'desk.log').exists()
    assert reply.main([TASK]) == 0
    deadline = time.monotonic() + 2
    while (not (tmp_path / 'desk.log').exists() or
           (tmp_path / 'desk.log').read_text() != '--key\nfirst\n') and time.monotonic() < deadline:
        time.sleep(0.01)
    assert (tmp_path / 'desk.log').read_text() == '--key\nfirst\n'
    assert (tmp_path / 'job.log').read_text() == 'list\n--json\nlist\n--json\n'

def test_top_job_and_target_annotation(tmp_path, monkeypatch, capsys):
    job = {'key': 'channel-job', 'channel': 'C123', 'thread': 'top', 'state': 'ready'}
    for prefix in ('slack:', 'target:'):
        stub_commands(tmp_path, monkeypatch, row(TASK, prefix + 'C123/top'), [job])
        assert reply.main([TASK, '--print']) == 0
        assert capsys.readouterr().out == 'desk: channel-job\n'

def test_prose_thread_uses_existing_reply(tmp_path, monkeypatch, capsys):
    task = row(TASK, 'See https://slack.example/archives/C123/p1796076764160429', 'draft: hello')
    jobs = [{'key': 'job', 'channel': 'C123', 'thread': '1796076764.160429', 'state': 'ready'}]
    stub_commands(tmp_path, monkeypatch, task, jobs)
    assert reply.main([TASK, '--print']) == 0
    assert capsys.readouterr().out == f'reply: {TASK}\nopen: (no destination)\ndraft: hello\n'

@pytest.mark.parametrize('failure', ['missing', 'exit', 'json', 'shape', 'timeout'])
def test_job_list_failure_uses_existing_reply(tmp_path, monkeypatch, capsys, failure):
    task = row(TASK, 'slack:C123/top', 'draft: hello')
    job_bin = stub_commands(tmp_path, monkeypatch, task, [])
    if failure == 'missing':
        job_bin.unlink()
    elif failure == 'exit':
        monkeypatch.setenv('JOB_EXIT', '1')
    elif failure == 'json':
        (tmp_path / 'jobs.json').write_text('{')
    elif failure == 'shape':
        (tmp_path / 'jobs.json').write_text('{}')
    else:
        run = reply.subprocess.run
        def timeout(argv, **kwargs):
            if argv[0] == str(job_bin):
                raise subprocess.TimeoutExpired(argv, 3)
            return run(argv, **kwargs)
        monkeypatch.setattr(reply.subprocess, 'run', timeout)
    assert reply.main([TASK, '--print']) == 0
    assert capsys.readouterr().out == f'reply: {TASK}\nopen: (no destination)\ndraft: hello\n'

def test_desk_that_cannot_start_falls_back_to_the_tasks_reply(tmp_path, monkeypatch, capsys):
    task = row(TASK, 'slack:C123/top', 'draft: hello')
    stub_commands(tmp_path, monkeypatch, task, [{'key': 'job', 'channel': 'C123', 'thread': 'top', 'state': 'ready'}])
    monkeypatch.setenv('REPLY_DESK_BIN', str(tmp_path / 'no-desk'))
    monkeypatch.setattr(reply.nav, 'copy_to_clipboard', lambda text: True)
    assert reply.main([TASK]) == 0
    assert capsys.readouterr().out == 'hello\n'

def test_notice_never_lists_jobs(tmp_path, monkeypatch, capsys):
    task = row(TASK, 'slack:C123/top')
    stub_commands(tmp_path, monkeypatch, task,
                  [{'key': 'job', 'channel': 'C123', 'thread': 'top', 'state': 'ready'}])
    assert reply.main([TASK, '--notice']) == 0
    assert capsys.readouterr().out == ''
    assert not (tmp_path / 'job.log').exists()
    assert not (tmp_path / 'desk.log').exists()

def test_task_thread_reads_the_newest_tie_note():
    task = {'annotations': [
        {'entry': '20261206T090000Z', 'description': 'target: slack:C111/top'},
        {'entry': '20261206T100000Z', 'description': 'slack: https://x.slack.com/archives/C222/p1796076764160429?thread_ts=1796070000.000100&cid=C222'},
        {'entry': '20261206T110000Z', 'description': 'see https://x.slack.com/archives/C333/p1796076764160429'}]}
    assert reply.task_thread(task) == ('C222', '1796070000.000100')
    assert reply.task_thread({'annotations': task['annotations'][:1]}) == ('C111', 'top')
    assert reply.task_thread({'annotations': [{'description': 'slack:https://x/archives/D9/p1796076764160429'}]}) == ('D9', '1796076764.160429')
    assert reply.task_thread({'annotations': task['annotations'][2:]}) is None

def test_key_two_without_a_job_opens_one_for_the_tasks_thread(tmp_path, monkeypatch, capsys):
    """Piotr, 6 Dec: "can hitting 2 on no reply create one?"."""
    task = row(TASK, 'brief: move the key to the vault', 'slack: https://x.slack.com/archives/C123/p1796076764160429')
    task['description'] = 'Move the key'
    job_bin = stub_commands(tmp_path, monkeypatch, task, [])
    job_bin.write_text('#!/bin/sh\nprintf "%s\\n" "$@" >> "$STUB_DIR/job.log"\n'
                       'if [ "$1" = open ]; then echo \'{"state":"ok","key":"C123-1796076764.160429","action":"opened"}\'; else echo "[]"; fi\n')
    assert reply.main([TASK, '--print']) == 0
    assert capsys.readouterr().out == 'new job: C123/1796076764.160429\n'
    assert (tmp_path / 'job.log').read_text() == 'list\n--json\n'
    assert reply.main([TASK]) == 0
    deadline = time.monotonic() + 2
    while not (tmp_path / 'desk.log').exists() and time.monotonic() < deadline:
        time.sleep(0.01)
    assert (tmp_path / 'desk.log').read_text() == '--key\nC123-1796076764.160429\n'
    opened = (tmp_path / 'job.log').read_text().split('list\n--json\n')[-1].splitlines()
    assert opened == ['open', '--ch', 'C123', '--thread', '1796076764.160429', '--label', 'Move the key', '--words',
                      'Reply here for task 926280b1: Move the key. Notes: brief: move the key to the vault']

def test_a_reply_link_inside_the_thread_finds_the_open_job(tmp_path, monkeypatch, capsys):
    task = row(TASK, 'slack: https://x.slack.com/archives/C123/p1796076999000001?thread_ts=1796076764.160429&cid=C123')
    stub_commands(tmp_path, monkeypatch, task, [{'key': 'root-job', 'channel': 'C123', 'thread': '1796076764.160429'}])
    assert reply.main([TASK, '--print']) == 0
    assert capsys.readouterr().out == 'desk: root-job\n'
