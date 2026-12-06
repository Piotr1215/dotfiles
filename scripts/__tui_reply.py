#!/usr/bin/env python3
"""Open a selected task's pending reply without starting or changing the task."""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('handoff_navigate', ROOT / '__handoff_navigate.py')
nav = importlib.util.module_from_spec(spec)
spec.loader.exec_module(nav)

def own_draft_pending(task):
    latest = None
    for note in sorted(task.get('annotations', []), key=lambda a: a.get('entry', '')):
        text = note.get('description', '').strip().lower()
        if text.startswith('draft:'):
            latest = 'draft' if text[6:].strip() else None
        elif text.startswith('sent:'):
            latest = 'sent'
    return latest == 'draft'

def find_reply(task, rows):
    if own_draft_pending(task):
        return task
    refs = [a.get('description', '').strip().split(':', 1)[1].strip()
            for a in task.get('annotations', [])
            if a.get('description', '').strip().lower().startswith('reply:')]
    for ref in reversed(refs):
        matches = [r for r in rows if r.get('uuid') == ref and r.get('status') in ('pending', 'waiting')
                   and {'piotr', 'draft'} <= set(r.get('tags', [])) and nav.newest_note(r, 'draft')]
        if matches:
            return matches[0]
    return None

def find_job(task):
    """The open reply job the task is linked to, by the reply trace's rule (a slack: or target: note naming the thread).
    Piotr, 6 Dec: "key 2 opens the desk on the thread's open reply job when the task has one. Otherwise it works as it does today.\""""
    job_bin = os.environ.get('REPLY_JOB_BIN', str(Path.home() / '.claude/scripts/__reply_job.py'))
    try:
        result = subprocess.run([job_bin, 'list', '--json'], capture_output=True, text=True, check=True, timeout=3)
        jobs = json.loads(result.stdout)
    except (OSError, ValueError, subprocess.SubprocessError):
        return None
    if not isinstance(jobs, list):
        return None
    for job in jobs:
        if not isinstance(job, dict):
            continue
        key, channel, thread = (job.get(field) for field in ('key', 'channel', 'thread'))
        if not all(isinstance(value, str) and value for value in (key, channel, thread)):
            continue
        needle = f'{channel}/top' if thread == 'top' else 'p' + thread.replace('.', '')
        if any(str(a.get('description', '')).startswith(('slack:', 'target:'))
               and needle in a['description'] for a in task.get('annotations') or []):
            return key
    return None

def open_desk(key):
    """Raise the reply desk on the job; False when it cannot start, so key 2 falls back to the task's own reply."""
    desk_bin = os.environ.get('REPLY_DESK_BIN', str(Path.home() / '.claude/scripts/__reply_desk.py'))
    try:
        subprocess.Popen([desk_bin, '--key', key], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                         stderr=subprocess.DEVNULL, start_new_session=True)
    except OSError:
        return False
    return True

def main(args):
    dry = '--print' in args
    notice = '--notice' in args
    args = [a for a in args if a not in ('--print', '--notice')]
    if len(args) != 1 or not nav.UUID.fullmatch(args[0]):
        print('Select a task first.')
        return 1
    task_bin = os.environ.get('TUI_TASK_COMMAND', 'task')
    try:
        result = subprocess.run([task_bin, 'rc.context=none', 'rc.hooks=off', 'rc.gc=off',
                                 'rc.verbose=nothing', 'export'], capture_output=True, text=True, check=True, timeout=2)
        rows = json.loads(result.stdout)
    except (OSError, ValueError, subprocess.SubprocessError):
        if notice:
            return 0
        raise
    selected = next((r for r in rows if r.get('uuid') == args[0]), None)
    key = find_job(selected) if selected and not notice else None
    if key and dry:
        print('desk: ' + key)
        return 0
    if key and open_desk(key):
        return 0
    reply = find_reply(selected, rows) if selected else None
    if not reply:
        if not notice:
            print('No pending reply for this task.')
            if not dry:
                try:
                    subprocess.Popen(['notify-send', 'No pending reply for this task.'],
                                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
                except OSError:
                    pass
        return 0
    draft = nav.newest_note(reply, 'draft')
    urls = nav.prefer_linear(reply, nav.annotation_urls(reply))
    if notice:
        try:
            result = subprocess.run(['notify-send', '--expire-time=30000', '--action=open=Open reply',
                                     'Pending reply', draft], capture_output=True, text=True, timeout=35)
            if result.stdout.strip() == 'open':
                return main(args)
        except (OSError, subprocess.SubprocessError):
            pass
        return 0
    if dry:
        print('reply: ' + reply['uuid'])
        print('open: ' + (urls[0] if urls else '(no destination)'))
        print('draft: ' + draft)
        return 0
    if urls:
        nav.navigate_many(urls, nav.window_id('alacritty'))
    if not nav.copy_to_clipboard(draft):
        print('Could not copy reply; copy it below:')
    print(draft)
    return 0

if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
