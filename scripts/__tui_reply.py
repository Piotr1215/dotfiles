#!/usr/bin/env python3
"""Open a selected task's pending reply without starting or changing the task."""
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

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
        if channel == 'linear':
            # A Linear comment job names its issue as the thread; the task carries the same id when Linear sync made it.
            if thread == task.get('linear_issue_id'):
                return key
            continue
        # The reply trace's needle forms: a reply link inside the thread names the root as thread_ts=.
        needles = (f'{channel}/top',) if thread == 'top' else ('p' + thread.replace('.', ''), f'thread_ts={thread}')
        if any(str(a.get('description', '')).startswith(('slack:', 'target:'))
               and any(n in a['description'] for n in needles) for a in task.get('annotations') or []):
            return key
    return None

THREAD_LINK = re.compile(r'/archives/([CDG][A-Z0-9]+)/p(\d{10})(\d{6})(?:\S*?[?&]thread_ts=(\d{10}\.\d{6}))?')
THREAD_REF = re.compile(r'^(?:slack|target):\s*(?:slack:)?([CDG][A-Z0-9]+)/(\d{10}\.\d{6}|top)\b')
CONTEXT_SKIP = ('slack:', 'target:', 'link:', 'intake:', 'trace:', 'reply-sent:', 'linear', 'tab:')

def task_thread(task):
    """The Slack thread the task's newest slack: or target: note names, as (channel, thread ts or 'top'), else None."""
    notes = sorted(task.get('annotations') or [], key=lambda a: str(a.get('entry', '')), reverse=True)
    for note in notes:
        text = str(note.get('description', '')).strip()
        if not text.startswith(('slack:', 'target:')):
            continue
        link = THREAD_LINK.search(text)
        if link:
            return link[1], link[4] or f'{link[2]}.{link[3]}'
        ref = THREAD_REF.match(text)
        if ref:
            return ref[1], ref[2]
    return None

def start_job(task, thread):
    """Open a reply job on the task's thread and return its key, or None when the job tool fails.
    Piotr, 6 Dec: "can hitting 2 on no reply create one?". The drafter reads the thread; the steer says which task it serves."""
    job_bin = os.environ.get('REPLY_JOB_BIN', str(Path.home() / '.claude/scripts/__reply_job.py'))
    title = str(task.get('description', '')).strip()
    notes = [str(a.get('description', '')).strip()[:300]
             for a in sorted(task.get('annotations') or [], key=lambda a: str(a.get('entry', '')))
             if not str(a.get('description', '')).strip().lower().startswith(CONTEXT_SKIP)][-3:]
    words = f"Reply here for task {task.get('uuid', '')[:8]}: {title}" + (". Notes: " + ' | '.join(notes) if notes else '')
    try:
        result = subprocess.run([job_bin, 'open', '--ch', thread[0], '--thread', thread[1], '--label', title[:60], '--words', words],
                                capture_output=True, text=True, check=True, timeout=15)
        key = json.loads(result.stdout).get('key')
    except (OSError, ValueError, AttributeError, subprocess.SubprocessError):
        return None
    return key if isinstance(key, str) and key else None

def open_desk(key):
    """Raise the reply desk on the job; False when it cannot start, so key 2 falls back to the task's own reply."""
    desk_bin = os.environ.get('REPLY_DESK_BIN', str(Path.home() / '.claude/scripts/__reply_desk.py'))
    try:
        subprocess.Popen([desk_bin, '--key', key], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                         stderr=subprocess.DEVNULL, start_new_session=True)
    except OSError:
        return False
    return True

def notify(text):
    try:
        subprocess.Popen(['notify-send', text], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    except OSError:
        pass

def locate(task):
    """Hand a task that names no thread and no draft to the drafter, which works out where its reply belongs, opens the job there
    and the desk follows. Piotr, 7 Dec: "if drafter can place a draft in the system like this it's good". Runs detached, since
    finding the place takes a minute; False when it cannot start, so key 2 says there is nothing to open."""
    title = str(task.get('description', '')).strip() or task['uuid'][:8]
    try:
        subprocess.Popen([sys.executable, str(Path(__file__).resolve()), '--locate', task['uuid']], stdin=subprocess.DEVNULL,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    except OSError:
        return False
    print(f'Finding where to reply: {title}')
    notify(f'Finding where to reply: {title}')
    return True

ARM_S = 15

def armed(task):
    """True on the second press of 2 on the same task within ARM_S seconds; the first press only asks. A locate runs two model
    calls and opens a job, so a stray press must cost nothing, as a and d on the desk ask first (side review, 7 Dec: "a stray press
    is no longer harmless")."""
    folder = Path(os.environ.get('TUI_REPLY_ARM_DIR') or Path(os.environ.get('XDG_RUNTIME_DIR') or '/tmp') / 'tui-reply-arm')
    mark = folder / task['uuid']
    try:
        if mark.exists() and time.time() - mark.stat().st_mtime <= ARM_S:
            mark.unlink(missing_ok=True)
            return True
        folder.mkdir(parents=True, exist_ok=True)
        mark.touch()
    except OSError:
        return False
    title = str(task.get('description', '')).strip() or task['uuid'][:8]
    print(f'Press 2 again to find where to reply: {title}')
    notify(f'Press 2 again to find where to reply: {title}')
    return False

def run_locate(uuid):
    """The detached half of locate: __reply_job.py from-task picks the place and opens the job, then the desk opens on it."""
    job_bin = os.environ.get('REPLY_JOB_BIN', str(Path.home() / '.claude/scripts/__reply_job.py'))
    try:
        result = subprocess.run([job_bin, 'from-task', uuid], capture_output=True, text=True, timeout=1200)
        data = json.loads(result.stdout) if result.returncode == 0 else None
        error = (result.stderr.strip().splitlines() or ['no answer'])[-1]
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        data, error = None, str(exc) or type(exc).__name__
    if isinstance(data, dict) and isinstance(data.get('key'), str) and data['key']:
        if not open_desk(data['key']):
            notify(f'Reply job {data["key"]} is open; the desk did not start')
        return 0
    if isinstance(data, dict) and data.get('action') == 'none':
        notify('No place to reply: ' + str(data.get('why') or 'nobody is waiting on this task'))
        return 0
    notify('Could not find where to reply: ' + error[:200])
    return 1

def main(args):
    if len(args) == 2 and args[0] == '--locate' and nav.UUID.fullmatch(args[1]):
        return run_locate(args[1])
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
    thread = task_thread(selected) if selected and not reply and not notice else None
    if thread and dry:
        print(f'new job: {thread[0]}/{thread[1]}')
        return 0
    if thread:
        key = start_job(selected, thread)
        if key and open_desk(key):
            return 0
    if not reply and selected and not thread and not notice:
        if dry:
            print('locate: ' + selected['uuid'])
            return 0
        if not armed(selected):
            return 0
        if locate(selected):
            return 0
    if not reply:
        if not notice:
            print('No pending reply for this task.')
            if not dry:
                notify('No pending reply for this task.')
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
