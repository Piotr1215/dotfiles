import importlib.util
import json
from pathlib import Path
import subprocess

path = Path(__file__).resolve().parents[2] / 'scripts/__task_reply_reconcile.py'
spec = importlib.util.spec_from_file_location('reconcile', path)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
TASK = '926280b1-b742-42af-9524-46b716abbc6b'
DRAFT = '11f6585d-2e90-487c-b800-a119ac9a0f68'

def row(uuid, *notes, tags=(), status='pending'):
    return {'uuid': uuid, 'status': status, 'tags': list(tags), 'annotations': [{'description': n} for n in notes]}

def test_add_remove_and_sent(monkeypatch):
    task = row(TASK, f'reply: {DRAFT}')
    draft = row(DRAFT, f'task: {TASK}', 'draft: hello', tags=['piotr', 'draft'])
    calls = []
    def run(argv, **kwargs):
        calls.append(argv)
        return subprocess.CompletedProcess(argv, 0, json.dumps([task, draft]) if argv[-1] == 'export' else '')
    monkeypatch.setattr(module.time, 'sleep', lambda _: None)
    monkeypatch.setattr(module.subprocess, 'run', run)
    assert module.main([TASK]) == 0
    assert calls[-1][-3:] == ['modify', '+reply', 'reply_state:pending']
    task['tags'] = ['reply']
    task['reply_state'] = 'pending'
    draft['status'] = 'completed'
    calls.clear()
    assert module.main([DRAFT]) == 0
    assert calls[-1][-3:] == ['modify', '-reply', 'reply_state:check']
    task['reply_state'] = 'check'
    task['annotations'] = [{'description': 'draft: hello'}, {'description': 'sent: posted'}]
    calls.clear()
    assert module.main([TASK]) == 0
    assert calls[-1][-2:] == ['modify', '-reply']
    draft['status'] = 'deleted'
    task['annotations'] = [{'description': f'reply: {DRAFT}'}]
    calls.clear()
    assert module.main([DRAFT]) == 0
    assert calls[-1][-2:] == ['modify', '-reply']

def test_broken_lookup_does_not_change_tasks(monkeypatch):
    monkeypatch.setattr(module.time, 'sleep', lambda _: None)
    def fail(*args, **kwargs):
        raise subprocess.TimeoutExpired('task', 2)
    monkeypatch.setattr(module.subprocess, 'run', fail)
    assert module.main([TASK]) == 0

def test_waits_until_changed_row_is_committed(monkeypatch):
    owner = row(TASK, f'reply: {DRAFT}', tags=['reply'])
    draft = row(DRAFT, f'task: {TASK}', 'draft: hello', tags=['piotr', 'draft'])
    calls = []
    def run(argv, **kwargs):
        calls.append(argv)
        if argv[-1] == 'export':
            snapshot = dict(draft, status='pending' if len(calls) == 1 else 'completed')
            return subprocess.CompletedProcess(argv, 0, json.dumps([owner, snapshot]))
        return subprocess.CompletedProcess(argv, 0, '')
    monkeypatch.setattr(module.time, 'sleep', lambda _: None)
    monkeypatch.setattr(module.subprocess, 'run', run)
    assert module.main([DRAFT, 'completed', '2']) == 0
    assert calls[-1][-2:] == ['modify', '-reply']
    assert len(calls) == 3

def test_other_pending_reply_keeps_marker(monkeypatch):
    second = 'b7950234-902d-431f-87a0-f7d4775426a3'
    owner = row(TASK, f'reply: {DRAFT}', f'reply: {second}', tags=['reply'])
    owner['reply_state'] = 'pending'
    closed = row(DRAFT, f'task: {TASK}', 'draft: one', tags=['piotr', 'draft'], status='completed')
    pending = row(second, f'task: {TASK}', 'draft: two', tags=['piotr', 'draft'])
    calls = []
    def run(argv, **kwargs):
        calls.append(argv)
        return subprocess.CompletedProcess(argv, 0, json.dumps([owner, closed, pending]))
    monkeypatch.setattr(module.time, 'sleep', lambda _: None)
    monkeypatch.setattr(module.subprocess, 'run', run)
    assert module.main([DRAFT]) == 0
    assert len(calls) == 1

def test_unlinked_classification_is_preserved(monkeypatch):
    owner = row(TASK, tags=[])
    owner['reply_state'] = 'none'
    calls = []
    def run(argv, **kwargs):
        calls.append(argv)
        return subprocess.CompletedProcess(argv, 0, json.dumps([owner]))
    monkeypatch.setattr(module.time, 'sleep', lambda _: None)
    monkeypatch.setattr(module.subprocess, 'run', run)
    assert module.main([TASK]) == 0
    assert len(calls) == 1
