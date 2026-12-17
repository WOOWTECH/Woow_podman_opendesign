"""Offline compatibility checks. Exercise only the checkout and in-memory inputs."""
import hashlib
import io
import json
import tarfile
from pathlib import Path
import subprocess
import sys
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'scripts'))
import align032_pod as sync


class AgentConnect(unittest.TestCase):
    def test_checkout(self):
        version, revision = sync.check_checkout()
        self.assertEqual(version, '0.3.2')
        self.assertEqual(revision, '0.17.5-r2-17794edecfc3')

    def test_both_lockfiles_must_change(self):
        for path in ('package-lock.json', 'vendor/pi-paseo/runtime/package-lock.json'):
            lock = json.loads((ROOT / 'paseo/runtime' / path).read_bytes())
            with self.subTest(path=path):
                lock['packages']['node_modules/cross-spawn']['version'] = '7.0.6'
                with self.assertRaisesRegex(ValueError, 'cross-spawn'):
                    sync.check_spawn(lock, '7.1.2')
                lock['packages']['node_modules/cross-spawn']['version'] = '7.1.2'
                sync.check_spawn(lock, '7.1.2')
                lock['packages']['node_modules/a/node_modules/cross-spawn'] = {'version': '7.0.6'}
                with self.assertRaisesRegex(ValueError, 'cross-spawn'):
                    sync.check_spawn(lock, '7.1.2')

    def test_daemon_probe_rejects_stale_source(self):
        runtime = ROOT / 'paseo/runtime'
        for name, ok in [('SOURCE.json', True), ('package.json', False)]:
            digest = hashlib.sha256((runtime / name).read_bytes()).hexdigest()
            result = subprocess.run(['node', '--input-type=module', '-', digest, '--checkout'],
                                    input=(ROOT / 'tests/check-agent-connect.mjs').read_bytes(),
                                    capture_output=True, cwd=runtime)
            self.assertEqual(result.returncode == 0, ok)

    def test_unpublished_release_refused(self):
        for release in ({}, {'tag_name': 'v0.3.1'}, {'draft': True}, {'prerelease': True}):
            with self.assertRaises(ValueError):
                sync.verify_metadata(release)

    def test_archive_paths_and_links_refused(self):
        for path, kind in [('package/../outside', tarfile.REGTYPE),
                           ('/etc/hosts', tarfile.REGTYPE),
                           ('package/ui/link', tarfile.SYMTYPE),
                           ('package/SOURCE.json', tarfile.REGTYPE)]:
            stream = io.BytesIO()
            with tarfile.open(fileobj=stream, mode='w:gz') as archive:
                member = tarfile.TarInfo(path)
                member.type = kind
                archive.addfile(member)
            with self.assertRaisesRegex(ValueError, 'archive member'):
                sync.unpack(stream.getvalue())

    def test_version_plan(self):
        planned = sync.version_plan()
        self.assertEqual(planned['VERSION'], b'4.6.1\n')
        self.assertIn(b'ARG BUILD_VERSION=4.6.1\n', planned['Dockerfile.full'])
        for unit in ('open-design', 'open-design-terminal', 'open-design-mcp'):
            self.assertIn(b'Image=localhost/woow-open-design:4.6.1\n', planned['quadlet/' + unit + '.container'])

    def test_cannot_reuse_old_revision(self):
        with self.assertRaisesRegex(ValueError, 'revision'):
            sync.check_revision('0.3.2', '0.17.5-r2-186f173be43b')


if __name__ == '__main__':
    unittest.main()
