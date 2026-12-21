import contextlib
import io
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import deploy
import validate_service as verify


class DeliveryTest(unittest.TestCase):
    def setUp(self):
        self.conf = deploy.load(deploy.HERE / 'topology.example.json')
        for ranks in self.conf['groups'].values():
            for member in ranks:
                member['pod'] = member['pod'].replace('replace-', 'test-')
                member['container'] = 'test-container'
        self.conf['context'] = 'test-context'
        self.conf['namespace'] = 'test-ns'
        self.actual = {}
        count = 0
        for name, ranks in self.conf['groups'].items():
            self.actual[name] = []
            for e in ranks:
                count += 1
                self.actual[name].append({**e, 'address': f'192.0.2.{count}', 'node': f'test-node-{count}'})
        self.plan = deploy.make_plan(self.conf, self.actual)

    def test_topology_and_label_generation(self):
        jobs = self.plan['jobs']
        self.assertEqual(len(jobs), 11)
        self.assertEqual([x['env']['NODE_RANK'] for x in jobs[:-1]], list('0101010123'))
        self.assertEqual(jobs[7]['env']['DIST_INIT_HOST'], '192.0.2.7')
        self.assertEqual(jobs[-1]['env']['P2_URL'], 'http://192.0.2.5:32024')
        self.assertEqual(jobs[-1]['env']['D0_URL'], 'http://192.0.2.7:32026')
        self.assertNotIn('EXTRA_METRIC_LABELS', jobs[-1]['env'])
        a, b = [json.loads(x['env']['EXTRA_METRIC_LABELS']) for x in jobs[:2]]
        self.assertEqual(a['task_id'], b['task_id'])
        self.assertNotEqual(a['node'], b['node'])
        self.assertEqual(b['service_instance'], 'p0')

    def exercise_start(self, fail_workers=False):
        calls = []
        with tempfile.TemporaryDirectory() as t:
            file = Path(t) / 'topology.json'
            file.write_text(deploy.dump(self.conf), encoding='utf-8')

            def fanout(c, jobs, action, run_dir):
                calls.append((action, len(jobs)))

            def wait(plan, mode, run_dir, timeout):
                calls.append((mode,))
                if mode == 'workers' and fail_workers:
                    raise RuntimeError('mock unhealthy')

            with patch.object(sys, 'argv', ['deploy.py', 'start', '--yes', '--config', str(file), '--runs-dir', t]), \
                 patch.object(deploy, 'resolve', return_value=self.actual), patch.object(deploy, 'fanout', fanout), \
                 patch.object(deploy, 'wait_phase', wait), patch.object(deploy, 'verify_phase', side_effect=lambda p, m, d: calls.append((m,))), \
                 contextlib.redirect_stdout(io.StringIO()):
                if fail_workers:
                    with self.assertRaisesRegex(RuntimeError, 'mock unhealthy'):
                        deploy.main()
                else:
                    deploy.main()
        return calls

    def test_launch_sequence(self):
        self.assertEqual(self.exercise_start(), [('preflight', 11), ('launch', 10), ('workers',),
                                                 ('argv', 10), ('launch', 1), ('router',), ('smoke',), ('metrics',)])

    def test_unhealthy_workers_prevent_router_start(self):
        self.assertEqual(self.exercise_start(True), [('preflight', 11), ('launch', 10), ('workers',)])

    def test_router_rejects_only_three_healthy_workers(self):
        state = self.plan['readiness']
        ws = [{'url': x['url'], 'worker_type': x['role'], 'is_healthy': True, 'model_id': state['model']} for x in state['workers']]
        with patch.object(verify, 'body', side_effect=lambda url: json.dumps(dict(workers=ws)).encode()):
            with contextlib.redirect_stdout(io.StringIO()):
                verify.router(state)
            ws[2]['is_healthy'] = False
            with self.assertRaises(RuntimeError):
                verify.router(state)

    def test_stream_rejects_abort_and_truncation(self):
        class Response(io.BytesIO):
            headers = {'Content-Type': 'text/event-stream'}
        good = b'data: {"text":"Five","meta_info":{"completion_tokens":2,"finish_reason":{"type":"stop"}}}\n'
        done = b'data: [DONE]\n'
        for payload in [good + done, good, good.replace(b'"stop"', b'"abort"') + done]:
            with patch.object(verify, 'http', return_value=Response(payload)):
                if payload == good + done:
                    with contextlib.redirect_stdout(io.StringIO()):
                        verify.stream_smoke(self.plan['readiness'])
                else:
                    with self.assertRaises(RuntimeError):
                        verify.stream_smoke(self.plan['readiness'])

    def test_bash_if_available(self):
        bash = shutil.which('bash')
        if not bash:
            self.skipTest('bash unavailable on PATH')
        for script in (deploy.HERE / 'launch').glob('*.sh'):
            subprocess.run([bash, '-n'], input=script.read_bytes(), check=True)


if __name__ == '__main__':
    unittest.main()
