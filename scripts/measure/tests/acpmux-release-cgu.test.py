import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "acpmux-release-cgu.sh"
MOCK = r'''#!/usr/bin/env python3
import hashlib, json, os, pathlib, shutil, sys
assert pathlib.Path.cwd().name == 'cmux-tui'
if sys.argv[1:] == ['fetch', '--locked']:
    sys.exit(0)
assert os.environ['RUSTC_WRAPPER'] == os.environ['RUSTC_WORKSPACE_WRAPPER'] == ''
assert os.environ['CARGO_PROFILE_RELEASE_LTO'] in ('thin', 'off', 'fat')
assert os.environ['CARGO_INCREMENTAL'] in ('0', '1')
assert '--locked' in sys.argv and '--offline' in sys.argv
units = next(a for a in sys.argv if a.startswith('profile.release.package.acpmux.codegen-units=')).split('=')[1]
target = pathlib.Path(os.environ['CARGO_TARGET_DIR'])
assert target.name == 'target-' + units
source = pathlib.Path('crates/acpmux/src/config.rs').read_bytes()
if os.environ.get('FAIL_EDIT') and b'const _:' in source:
    sys.exit(9)
state = target / 'state'
key = hashlib.sha256(source).hexdigest()
fresh = state.exists() and state.read_text() == key
target.mkdir(parents=True, exist_ok=True)
state.write_text(key)
binary = target / 'acpmux'
shutil.copyfile('/bin/true', binary)
print(json.dumps({'reason': 'compiler-artifact', 'fresh': fresh, 'executable': str(binary), 'target': {'name': 'acpmux', 'kind': ['bin']}}))
'''


class ProfileMatrixTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.repo = root / 'repo'
        self.repo.mkdir()
        self.source = self.repo / 'cmux-tui/crates/acpmux/src/config.rs'
        self.source.parent.mkdir(parents=True)
        self.source.write_text('pub const X: u8 = 0;\n')
        self.original = self.source.read_bytes()
        self.git('init', '-q')
        self.git('add', '.')
        self.git('-c', 'user.name=Test', '-c', 'user.email=test@example.com', 'commit', '-qm', 'fixture')
        bin_dir = root / 'bin'
        bin_dir.mkdir()
        for name, content in [('cargo', MOCK), ('rustc', '#!/bin/sh\necho mock-rustc\n')]:
            path = bin_dir / name
            path.write_text(content)
            path.chmod(0o755)
        self.env = dict(os.environ, PATH=f'{bin_dir}:{os.environ["PATH"]}', HOME=str(root / 'home'), CARGO_TARGET_DIR=str(root / 'caller-target'), RUSTC_WRAPPER='should-be-disabled')
        Path(self.env['CARGO_TARGET_DIR']).mkdir()
        (Path(self.env['CARGO_TARGET_DIR']) / 'sentinel').touch()

    def git(self, *args):
        subprocess.run(['git', *args], cwd=self.repo, check=True, stdout=subprocess.DEVNULL)

    def run_matrix(self, *args, **env):
        return subprocess.run(['bash', str(SCRIPT), *args], cwd=self.repo, env=dict(self.env, **env), text=True, capture_output=True)

    def test_distinct_cold_no_change_and_edit_phases(self):
        result = self.run_matrix('units=1,16', 'rounds=2', 'lto=off', 'incremental=1')
        self.assertEqual(result.returncode, 0, result.stderr)
        rows = [json.loads(line.split(' ', 1)[1]) for line in result.stdout.splitlines() if line.startswith('ACPMUX-CGU-PHASE ')]
        self.assertEqual([(r['units'], r['phase'], r['compiled_units']) for r in rows], [(u, p, n) for u in (1, 16) for p, n in [('cold', 1), ('no-change', 0), ('edit', 1), ('edit', 1)]])
        self.assertTrue(all(r['lto'] == 'off' and r['incremental'] == 1 for r in rows))
        self.assertEqual(self.source.read_bytes(), self.original)
        self.assertTrue((Path(self.env['CARGO_TARGET_DIR']) / 'sentinel').exists())

    def test_failed_edit_restores_source(self):
        result = self.run_matrix('units=1', FAIL_EDIT='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.source.read_bytes(), self.original)

    def test_staged_edit_is_rejected(self):
        self.source.write_text('staged edit\n')
        self.git('add', '.')
        result = self.run_matrix('units=1')
        self.assertEqual(result.returncode, 2)
        self.assertEqual(self.source.read_text(), 'staged edit\n')


if __name__ == '__main__':
    unittest.main()
