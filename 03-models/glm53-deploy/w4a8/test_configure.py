import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import configure
import deploy


class Assignment(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / 'topology.json'
        self.args = ['configure.py', '--context', 'lab', '--namespace', 'lab',
                     '--output', str(self.path)]
        self.items = []
        for role, count in deploy.GROUPS.items():
            self.args.append('--' + role)
            for rank in range(count):
                i = len(self.items) + 1
                name = f'{role}-{rank}'
                self.args.append(name)
                state = dict(name='worker', ready=True, image='test', imageID='digest',
                             containerID=name, state=dict(running={}))
                self.items.append(dict(metadata=dict(name=name, uid=name),
                    spec=dict(nodeName=name, containers=[dict(name='worker')]),
                    status=dict(phase='Running', podIP=f'192.0.2.{i}', containerStatuses=[state])))

    def generate(self):
        with patch('sys.argv', self.args), patch.object(deploy, 'kube',
                return_value=json.dumps(dict(items=self.items))):
            configure.main()

    def test_selection(self):
        self.items[-1]['spec']['containers'].append(dict(name='sidecar'))
        with self.assertRaisesRegex((ValueError, RuntimeError), 'specify'):
            self.generate()
        self.args[-1] += ':worker'
        self.generate()
        config = deploy.load(self.path)
        self.assertEqual(config['groups']['router'][0]['expected_image_id'], 'digest')
        with self.assertRaises(FileExistsError):
            self.generate()

    def test_duplicate(self):
        self.args[-1] = self.args[-3]
        with self.assertRaisesRegex((ValueError, RuntimeError), 'duplicate'):
            self.generate()
        self.assertFalse(self.path.exists())
