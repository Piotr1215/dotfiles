#!/usr/bin/env python3
"""Reconcile a task's reply marker after Taskwarrior commits a change."""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('tui_reply', ROOT / '__tui_reply.py')
reply = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reply)

def owners(changed, rows):
    if 'draft' not in changed.get('tags', []):
        return [changed]
    refs = [a.get('description', '').split(':', 1)[1].strip().split()[0]
            for a in changed.get('annotations', [])
            if a.get('description', '').strip().lower().startswith('task:')
            and a.get('description', '').split(':', 1)[1].strip()]
    result = []
    for ref in refs:
        found = [r for r in rows if r.get('uuid', '').startswith(ref)]
        if len(found) == 1:
            result.append(found[0])
    return result

def main(args):
    if len(args) not in (1, 3):
        return 0
    task_bin = os.environ.get('TUI_TASK_COMMAND', 'task')
    try:
        opts = ['rc.context=none', 'rc.hooks=off', 'rc.gc=off', 'rc.verbose=nothing']
        changed = None
        for _ in range(3):
            time.sleep(0.25)
            result = subprocess.run([task_bin, *opts, 'export'], capture_output=True, text=True, check=True, timeout=1)
            rows = json.loads(result.stdout)
            changed = next((r for r in rows if r.get('uuid') == args[0]), None)
            if changed and (len(args) == 1 or (changed.get('status') == args[1] and
                            len(changed.get('annotations') or []) >= int(args[2]))):
                break
        else:
            return 0
        for task in owners(changed, rows):
            pending = bool(reply.find_reply(task, rows))
            marked = 'reply' in task.get('tags', [])
            changes = []
            if pending != marked:
                changes.append('+reply' if pending else '-reply')
            if pending and task.get('reply_state') != 'pending':
                changes.append('reply_state:pending')
            elif not pending and task.get('reply_state') == 'pending':
                # A settled draft may have been answered by someone else, or
                # removed. A missing pending draft alone does not prove a send.
                changes.append('reply_state:check')
            if changes:
                subprocess.run([task_bin, *opts, 'rc.confirmation=off', task['uuid'], 'modify', *changes],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=2, check=True)
    except (OSError, ValueError, TypeError, subprocess.SubprocessError):
        pass
    return 0

if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
