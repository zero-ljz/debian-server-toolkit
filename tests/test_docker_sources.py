"""Check source selection against APT's own parser without network or root."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / 'ccc.sh'
REPO = 'https://download.docker.com/linux/ubuntu'


class DockerSourcesTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.sources = self.root / 'sources.list.d'
        self.sources.mkdir()
        self.config = self.root / 'apt.conf'
        self.config.write_text(f'Dir::Etc::sourcelist "/dev/null";\n'
                               f'Dir::Etc::sourceparts "{self.sources}";\n')

    def detect(self):
        return subprocess.run(['bash', str(SCRIPT), '_existing_docker_repo', 'ubuntu', 'noble', 'amd64'],
                              env=dict(os.environ, APT_CONFIG=str(self.config)), capture_output=True, text=True)

    def deb822(self, extra=''):
        (self.sources / 'vendor.sources').write_text(
            f'Types: deb\nURIs: {REPO}\nSuites: noble\nComponents: stable\nArchitectures: amd64\n'
            f'Signed-By: /etc/apt/keyrings/docker.asc\n{extra}')

    def test_reuse_deb822_and_ignore_disabled_stanzas(self):
        self.deb822('Enabled: no\n')
        result = self.detect()
        self.assertEqual((result.returncode, result.stdout), (0, ''))
        self.deb822()
        result = self.detect()
        self.assertEqual((result.returncode, result.stdout), (0, REPO))

    def test_stop_on_existing_signed_by_conflict(self):
        self.deb822()
        (self.sources / 'legacy.list').write_text(f'deb [signed-by=/custom.gpg] {REPO} noble stable\n')
        self.assertNotEqual(self.detect().returncode, 0)

    def test_list_reuse_and_incompatible_targets(self):
        source = self.sources / 'vendor.list'
        for arch, suite, component, expected in [('amd64', 'noble', 'stable', 0),
                                                 ('amd64', 'jammy', 'stable', 1),
                                                 ('arm64', 'noble', 'stable', 1),
                                                 ('amd64', 'noble', 'test', 1)]:
            with self.subTest(arch=arch, suite=suite, component=component):
                source.write_text(f'deb [arch={arch}] {REPO} {suite} {component}\n')
                self.assertEqual(self.detect().returncode, expected)
