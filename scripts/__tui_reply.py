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
