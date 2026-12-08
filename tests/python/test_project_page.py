import importlib.util
import copy
import json
import subprocess
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('project_page', Path(__file__).resolve().parents[2] / 'scripts/__project_page.py')
page = importlib.util.module_from_spec(spec)
spec.loader.exec_module(page)


def connection(nodes):
    return {'nodes': nodes, 'pageInfo': {'hasNextPage': False, 'endCursor': None}}


def fixture():
    issue = {'identifier': 'DEVOPS-123', 'title': 'Fix builds', 'url': 'https://linear.app/test/123', 'updatedAt': '2026-11-11T10:00:00+00:00', 'completedAt': None, 'priority': 1, 'state': {'name': 'In Progress', 'type': 'started'}, 'assignee': {'name': 'Piotr', 'isMe': True}, 'projectMilestone': {'id': 'm', 'name': 'First'}, 'labels': connection([{'name': 'Blocked'}]), 'attachments': connection([{'url': 'https://github.com/a/b/pull/1', 'title': 'PR'}, {'url': 'https://x.slack.com/archives/C/p1', 'title': 'Thread'}]), 'history': connection([{'createdAt': '2026-11-11T09:00:00+00:00', 'fromState': {'name': 'Todo'}, 'toState': {'name': 'In Progress'}}]), 'comments': connection([{'createdAt': '2026-11-11T09:30:00+00:00', 'url': 'https://linear.app/comment'}]), 'inverseRelations': connection([])}
    pr = {'url': 'https://github.com/a/b/pull/1', 'title': 'Fix', 'state': 'OPEN', 'createdAt': '2026-11-11T08:00:00+00:00', 'mergedAt': None, 'statusCheckRollup': [{'conclusion': 'SUCCESS'}], 'reviewRequests': [{'login': 'piotr'}]}
    return {'project': {'name': 'Test', 'url': 'https://linear.app/project', 'targetDate': '2026-12-01', 'projectUpdates': connection([{'createdAt': '2026-11-10', 'health': 'onTrack', 'url': 'https://linear.app/update'}]), 'projectMilestones': connection([{'id': 'm', 'name': 'First'}]), 'issues': [issue]}, 'prs': {pr['url']: pr}, 'tasks': [{'description': 'Task', 'status': 'pending', 'tags': ['piotr'], 'project': 'ci-infrastructure-improvements'}], 'github_login': 'piotr', 'deck': 'https://example.com/deck', 'ci_events': []}


class ProjectPageTest(unittest.TestCase):
    def test_summary_keeps_cited_sentences_and_bold_heading(self):
        response = ('DEVOPS-123 moved to Released after a/b#1 was merged.\n'
                    'An unsupported statement. another unsupported statement (DEVOPS-999).\n**Next steps**\n\n'
                    '- Walk through the network (DEVOPS-123, Todo).\n'
                    '- Invented issue (DEVOPS-999).\n')
        def run(cmd, **kwargs):
            Path(cmd[cmd.index('--out') + 1]).write_text(response)
            return unittest.mock.Mock(returncode=0)
        with patch.object(page.subprocess, 'run', side_effect=run):
            result = page.summary(fixture())
        self.assertEqual(result, 'DEVOPS-123 moved to Released after a/b#1 was merged.\nNext steps\n- Walk through the network (DEVOPS-123, Todo).')

    def test_render_all_sections_and_escape(self):
        data = fixture()
        data['project']['issues'][0]['title'] = '<script>'
        todo = copy.deepcopy(data['project']['issues'][0])
        todo.update(identifier='DEVOPS-124', title='Next work', state={'name': 'Todo', 'type': 'unstarted'})
        done = copy.deepcopy(todo)
        done.update(identifier='DEVOPS-125', title='Finished work', state={'name': 'Done', 'type': 'completed'}, completedAt='2026-11-10T10:00:00+00:00')
        data['project']['issues'].extend([todo, done])
        data['tasks'][0]['annotations'] = [{'description': 'target: slack:C123/1234567890.123456'}]
        result = page.render(data, 'Work continues (DEVOPS-123).\nNext steps\n- Fix builds (DEVOPS-123)', '2026-11-11T12:00:00+00:00')
        for name in ('Where it stands', 'Changed in the last 24 hours', 'Waiting on Piotr', 'In progress', 'Next', 'Done in the last 14 days', 'Blocked', 'Conversations', 'Links'):
            self.assertIn(name, result)
        for text in ('&lt;script&gt;', 'First: 1/3', 'CI green', 'new comment', 'Thread', 'Project deck', 'content="300"', 'DEVOPS-124 Next work', 'DEVOPS-125 Finished work', 'https://loft-labs-inc.slack.com/archives/C123/p1234567890123456'):
            self.assertIn(text, result)
        self.assertNotIn('<script>', result)

    def test_refresh_writes_json_and_no_html_or_model(self):
        data = fixture()
        with tempfile.TemporaryDirectory() as tmp, patch.object(page, 'STATE', Path(tmp)), patch.object(page.view, 'linear_key', return_value='stub'), patch.object(page.view, 'task_json', return_value=data['tasks']), patch.object(page, 'collect_project', return_value=data['project']), patch.object(page, 'read_prs', return_value=(data['prs'], [])), patch.object(page, 'deck_url', return_value=data['deck']), patch.object(page.subprocess, 'run') as run, patch.object(page, 'summary') as summary:
            run.return_value.stdout = 'piotr\n'
            page.main()
            self.assertTrue((Path(tmp) / 'ci-infra.json').exists())
            self.assertFalse((Path(tmp) / 'ci-infra.html').exists())
            summary.assert_not_called()

    def test_github_collection_uses_attached_prs(self):
        data = fixture()
        pr = next(iter(data['prs'].values()))
        with patch.object(page.subprocess, 'run') as run:
            run.return_value.returncode = 0
            run.return_value.stdout = json.dumps(pr)
            self.assertEqual(page.read_prs(data['project']['issues']), (data['prs'], []))
            self.assertEqual(run.call_count, 1)
            self.assertIn('statusCheckRollup', run.call_args.args[0][-1])

    def test_transient_github_errors_retry_and_preserve_previous(self):
        data = fixture()
        url = next(iter(data['prs']))
        failure = subprocess.CompletedProcess([], 1, '', 'HTTP 504: 504 Gateway Timeout')
        with patch.object(page.subprocess, 'run', return_value=failure) as run, patch.object(page.time, 'sleep') as sleep, patch('sys.stderr') as stderr:
            self.assertEqual(page.read_prs(data['project']['issues'], data['prs']), (data['prs'], [url]))
            self.assertEqual(run.call_count, 3)
            self.assertEqual(sleep.call_count, 2)
            self.assertIn(url, ''.join(call.args[0] for call in stderr.write.call_args_list))
        with patch.object(page.subprocess, 'run', return_value=failure), patch.object(page.time, 'sleep'), patch('sys.stderr'):
            self.assertEqual(page.read_prs(data['project']['issues']), ({}, [url]))

    def test_timeout_retries_and_auth_failure_does_not(self):
        data = fixture()
        pr = next(iter(data['prs'].values()))
        success = subprocess.CompletedProcess([], 0, json.dumps(pr), '')
        with patch.object(page.subprocess, 'run', side_effect=[subprocess.TimeoutExpired('gh', 60), success]) as run, patch.object(page.time, 'sleep'):
            self.assertEqual(page.read_prs(data['project']['issues']), (data['prs'], []))
            self.assertEqual(run.call_count, 2)
        denied = subprocess.CompletedProcess([], 1, '', 'HTTP 403: Forbidden')
        with patch.object(page.subprocess, 'run', return_value=denied) as run, self.assertRaisesRegex(RuntimeError, 'HTTP 403'):
            page.read_prs(data['project']['issues'])
        self.assertEqual(run.call_count, 1)

    def test_linear_timeout_preserves_page_and_retries(self):
        data = fixture()
        with tempfile.TemporaryDirectory() as tmp, patch.object(page, 'STATE', Path(tmp)), patch.object(page.view, 'linear_key', return_value='stub'), patch.object(page.view, 'task_json', return_value=[]), patch.object(page.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, 'piotr', '')), patch.object(page, 'collect_project', side_effect=TimeoutError('The read operation timed out')) as collect, patch.object(page.time, 'sleep') as sleep, patch('sys.stderr') as stderr:
            path = Path(tmp) / 'ci-infra.json'
            path.write_text(json.dumps(data))
            before = path.read_bytes()
            self.assertIsNone(page.main())
            self.assertEqual(path.read_bytes(), before)
            self.assertEqual(collect.call_count, 3)
            self.assertEqual([call.args[0] for call in sleep.call_args_list], [1, 2])
            warning = ''.join(call.args[0] for call in stderr.write.call_args_list)
            self.assertIn('WARN Linear', warning)
            self.assertIn('retry the service', warning)

    def test_read_retry_recovers_and_propagates_other_errors(self):
        with patch.object(page.time, 'sleep') as sleep:
            operation = unittest.mock.Mock(side_effect=[TimeoutError(), 'ok'])
            self.assertEqual(page.retry_read('Linear', operation), 'ok')
            sleep.assert_called_once_with(1)
        with self.assertRaisesRegex(ValueError, 'bad data'):
            page.retry_read('Linear', unittest.mock.Mock(side_effect=ValueError('bad data')))

    def test_refresh_records_unavailable_pr_and_keeps_cached_data(self):
        data = fixture()
        url = next(iter(data['prs']))
        failure = subprocess.CompletedProcess([], 1, '', 'HTTP 504: Gateway Timeout')
        login = subprocess.CompletedProcess([], 0, 'piotr\n', '')
        with tempfile.TemporaryDirectory() as tmp, patch.object(page, 'STATE', Path(tmp)), patch.object(page.view, 'linear_key', return_value='stub'), patch.object(page.view, 'task_json', return_value=[]), patch.object(page, 'collect_project', return_value=data['project']), patch.object(page, 'deck_url', return_value=None), patch.object(page.subprocess, 'run', side_effect=[login, failure, failure, failure]), patch.object(page.time, 'sleep'), patch('sys.stderr'):
            path = Path(tmp) / 'ci-infra.json'
            path.write_text(json.dumps(data))
            page.main()
            result = json.loads(path.read_text())
            self.assertEqual(result['prs'], data['prs'])
            self.assertEqual(result['unavailable_prs'], [url])
            self.assertEqual(result['ci_events'], [])

    def test_next_skips_empty_next_milestone(self):
        data = fixture()
        issue = data['project']['issues'][0]
        issue['state'] = {'name': 'Todo', 'type': 'unstarted'}
        data['project']['projectMilestones']['nodes'].insert(0, {'id': 'empty', 'name': 'Empty', 'status': 'next', 'sortOrder': -1})
        result = page.render(data, '', '2026-11-11T12:00:00+00:00')
        next_section = result.split('<h2>Next</h2>', 1)[1].split('</section>', 1)[0]
        self.assertIn('DEVOPS-123', next_section)

    def test_ci_status(self):
        self.assertEqual(page.ci({'statusCheckRollup': [{'conclusion': 'FAILURE'}]}), 'red')
        self.assertEqual(page.ci({'statusCheckRollup': [{'state': 'PENDING'}]}), 'pending')
        self.assertEqual(page.ci({'statusCheckRollup': [{'conclusion': 'SUCCESS'}]}), 'green')


if __name__ == '__main__':
    unittest.main()
