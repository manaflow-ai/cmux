#!/usr/bin/env python3
"""Compile-output hook contract; fixtures execute no compiler or downloaded code."""
from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
LIB = ROOT / "scripts/ci/lib/compile-output-cache.sh"


class CompileOutputCacheTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="compile-output-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.output = self.root / "products with spaces"
        self.calls = self.root / "calls.jsonl"
        self.count = self.root / "producer-count"
        self.helper = self.root / "installed helper"
        self.helper.write_text('''#!/usr/bin/env python3
import json, os, pathlib, sys, time
a=sys.argv[2:]; op=sys.argv[1]
with open(os.environ['CALLS'], 'a') as f: f.write(json.dumps([op,a])+'\\n')
def arg(name): return a[a.index(name)+1]
state=pathlib.Path(arg('--state-file'))
if op=='restore':
    state.write_text(json.dumps(a))
    if os.environ.get('RESTORE_SIGNAL'): sys.exit(int(os.environ['RESTORE_SIGNAL']))
    if os.environ.get('HANG')=='1': time.sleep(30)
    if os.environ.get('HIT')=='1':
        if os.environ.get('NO_OUTPUT')!='1':
            out=pathlib.Path(arg('--output-dir')); out.mkdir(parents=True,exist_ok=True)
            (out/'product').write_bytes(b'compiled bytes')
        sys.exit(0)
    sys.exit(7)
assert json.loads(state.read_text())==a
sys.exit(int(os.environ.get('PUBLISH_STATUS','0')))
''')
        self.helper.chmod(0o755)
        self.producer = self.root / "producer"
        self.producer.write_text('''#!/usr/bin/env python3
import os, pathlib, sys
p=pathlib.Path(os.environ['COUNT']); p.write_text(str(int(p.read_text())+1) if p.exists() else '1')
if os.environ.get('PRODUCER_STATUS','0')!='0': sys.exit(int(os.environ['PRODUCER_STATUS']))
out=pathlib.Path(sys.argv[1]); out.mkdir(parents=True,exist_ok=True); (out/'product').write_bytes(b'compiled bytes')
''')
        self.producer.chmod(0o755)

    def run_hook(self, required="product", **extra):
        env = {**os.environ, "CMUX_COMPILE_CACHE_HELPER": str(self.helper),
               "RUNNER_TEMP": str(self.root), "CALLS": str(self.calls), "COUNT": str(self.count), **extra}
        command = ['bash', '-euo', 'pipefail', '-c',
                   'source "$1"; shift; cmux_compile_cache_run "$@"', 'fixture', str(LIB),
                   'fixture-recipe', str(self.root), str(self.output), required, '--',
                   str(self.producer), str(self.output), 'literal $(never run); spaced argument']
        return subprocess.run(command, env=env, text=True, capture_output=True, timeout=12)

    def records(self):
        return [json.loads(s) for s in self.calls.read_text().splitlines()] if self.calls.exists() else []

    def test_unconfigured_preserves_producer(self):
        result = self.run_hook(CMUX_COMPILE_CACHE_HELPER="")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.count.read_text(), '1')
        self.assertEqual(self.records(), [])

    def test_relative_helper_is_not_executed(self):
        result = self.run_hook(CMUX_COMPILE_CACHE_HELPER='./installed helper')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.records(), [])

    def test_missing_helper_falls_back(self):
        result = self.run_hook(CMUX_COMPILE_CACHE_HELPER=str(self.root/'missing'))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.count.read_text(), '1')

    def test_miss_publishes_same_ticket_and_literal_argv(self):
        result = self.run_hook()
        self.assertEqual(result.returncode, 0, result.stderr)
        records = self.records()
        self.assertEqual([r[0] for r in records], ['restore', 'publish'])
        self.assertEqual(records[0][1], records[1][1])
        self.assertEqual(records[0][1][-1], 'literal $(never run); spaced argument')
        args = records[0][1]
        self.assertFalse(Path(args[args.index('--state-file')+1]).exists())
        self.assertEqual(self.count.read_text(), '1')

    def test_hit_skips_producer_and_publication(self):
        result = self.run_hook(HIT='1')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.count.exists())
        self.assertEqual([r[0] for r in self.records()], ['restore'])
        self.assertEqual((self.output/'product').read_bytes(), b'compiled bytes')

    def test_claimed_hit_without_required_product_falls_back(self):
        result = self.run_hook(HIT='1', NO_OUTPUT='1')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.count.read_text(), '1')

    def test_empty_products_directory_is_not_a_hit(self):
        self.output.mkdir()
        result = self.run_hook(required='.', HIT='1', NO_OUTPUT='1')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.count.read_text(), '1')

    def test_compile_failure_preserved_and_never_published(self):
        result = self.run_hook(PRODUCER_STATUS='37')
        self.assertEqual(result.returncode, 37, result.stderr)
        self.assertEqual([r[0] for r in self.records()], ['restore'])

    def test_publish_failure_does_not_fail_compile(self):
        result = self.run_hook(PUBLISH_STATUS='29')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('publication unavailable', result.stderr)

    def test_unavailable_restore_keeps_ordinary_incremental_build(self):
        self.output.mkdir()
        (self.output/'unrelated').write_text('keep')
        result = self.run_hook()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.output/'unrelated').read_text(), 'keep')
        self.assertEqual(self.count.read_text(), '1')

    def test_hung_restore_has_deadline_and_falls_back(self):
        result = self.run_hook(HANG='1', CMUX_COMPILE_CACHE_TIMEOUT_SECONDS='1')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.count.read_text(), '1')

    def test_adapter_cancellation_does_not_start_producer(self):
        result = self.run_hook(RESTORE_SIGNAL='143')
        self.assertEqual(result.returncode, 143, result.stderr)
        self.assertFalse(self.count.exists())
        self.assertEqual([r[0] for r in self.records()], ['restore'])

    def test_invalid_timeout_does_not_run_adapter(self):
        result = self.run_hook(CMUX_COMPILE_CACHE_TIMEOUT_SECONDS='0')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.records(), [])

    def test_entrypoints_share_wrapper_and_workflows_forward_opt_in(self):
        for path, recipe in (
            ('scripts/cmux-next/check-release-compile.sh', 'next-pr'),
            ('scripts/ci/nightly-golden-compile.sh', 'root-golden'),
            ('scripts/ci/nightly-steps/app-build-release.sh', 'root-nightly'),
        ):
            text = (ROOT/path).read_text()
            self.assertIn('source ', text)
            self.assertIn('scripts/ci/lib/compile-output-cache.sh', text)
            self.assertIn('cmux_compile_cache_run '+recipe+' ', text)
        for path in ('nightly.yml', 'nightly-pr-build.yml', 'nightly-golden-compile.yml'):
            text = (ROOT/'.github/workflows'/path).read_text()
            self.assertIn('CMUX_COMPILE_CACHE_HELPER: ${{ vars.CMUX_COMPILE_CACHE_HELPER }}', text)
        self.assertIn('--env "CMUX_COMPILE_CACHE_HELPER=$CMUX_COMPILE_CACHE_HELPER"',
                      (ROOT/'.github/workflows/nightly-pr-build.yml').read_text())


if __name__ == '__main__':
    unittest.main()
