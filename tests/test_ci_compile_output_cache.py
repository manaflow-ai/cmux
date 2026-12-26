#!/usr/bin/env python3
"""Compile-output hook contract; fixtures execute no compiler or downloaded code."""
from __future__ import annotations

import concurrent.futures
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
LIB = ROOT / "scripts/ci/lib/compile-output-cache.sh"


class CompileOutputCacheTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # Pre-create read-only executable stubs once on the main thread so worker threads never
        # write executable files concurrently (avoiding Linux ETXTBSY) and producer uses pure sh.
        cls._stub_tmp = tempfile.TemporaryDirectory(prefix="compile-output-stubs-")
        stub_root = Path(cls._stub_tmp.name)
        cls._default_helper = stub_root / "installed helper"
        cls._default_helper.write_text('''#!/usr/bin/env python3
import json, os, pathlib, signal, sys, time
a=sys.argv[2:]; op=sys.argv[1]
with open(os.environ['CALLS'], 'a') as f: f.write(json.dumps([op,a])+'\\n')
def arg(name): return a[a.index(name)+1]
state=pathlib.Path(arg('--state-file'))
if op=='restore':
    state.write_text(json.dumps(a))
    if os.environ.get('INSTALL_THEN'):
        out=pathlib.Path(arg('--output-dir'))
        if os.environ.get('REPLACE_OUTPUT')=='1': out.rename(out.with_name('previous-products'))
        install=out if out.exists() else out.with_name('staged-products')
        install.mkdir(parents=True,exist_ok=True)
        (install/('partial' if os.environ['INSTALL_THEN']=='incomplete' else 'product')).write_bytes(b'installed cache bytes')
        if install!=out: install.rename(out)
        if os.environ['INSTALL_THEN']=='timeout': time.sleep(30)
        if os.environ['INSTALL_THEN']=='signal': os.kill(os.getpid(),signal.SIGTERM)
        sys.exit(0 if os.environ['INSTALL_THEN']=='incomplete' else 37)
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
        cls._default_helper.chmod(0o755)
        cls._exec_helper = stub_root / "installed exec helper"
        cls._exec_helper.write_text('''#!/usr/bin/env python3
import json, os, pathlib, signal, stat, subprocess, sys, tempfile, time
op=sys.argv[1]; a=sys.argv[2:]
with open(os.environ['CALLS'],'a') as f: f.write(json.dumps([op,a])+'\\n')
def arg(name): return a[a.index(name)+1]
mode=os.environ.get('EXECUTION_MODE','producer')
if op=='capabilities':
 print(json.dumps({'protocol': 2, 'operations': ['run'], 'receipt': 'execution-v1' if mode!='unsupported' else 'other'}))
 sys.exit(0)
receipt=pathlib.Path(arg('--receipt-file')); ticket=pathlib.Path(arg('--state-file'))
assert receipt.is_absolute() and ticket.is_absolute() and stat.S_ISREG(receipt.lstat().st_mode)
assert not receipt.read_bytes() and not ticket.read_bytes()
source=pathlib.Path(arg('--source-root')).resolve(); output=pathlib.Path(arg('--output-dir')).resolve()
assert source not in receipt.resolve().parents and output not in receipt.resolve().parents
spec=json.loads(pathlib.Path(arg('--execution-spec')).read_text()); command=a[a.index('--')+1:]
invocation=arg('--invocation-id')
assert len(invocation)==32 and all(c in '0123456789abcdef' for c in invocation)
def write(state, **values):
 record={'protocol': 2, 'invocation_id': invocation, 'state': state, **values}
 if mode=='stale': record['invocation_id']='0'*32
 if mode=='wrong-protocol': record['protocol']=True
 fd,name=tempfile.mkstemp(dir=receipt.parent)
 with os.fdopen(fd,'w') as f: json.dump(record,f); f.flush(); os.fsync(f.fileno())
 os.replace(name,receipt)
 fd=os.open(receipt.parent,os.O_RDONLY); os.fsync(fd); os.close(fd)
if mode.startswith('unavailable') or spec['argv']!=command or pathlib.Path(spec['cwd']).resolve()!=source:
 write('unavailable',producer_started=0 if mode=='unavailable-integer' else False,exit_code=125); sys.exit(125)
if mode=='hit' or mode=='empty-hit':
 if mode=='hit': output.mkdir(); (output/'product').write_text('compiled bytes')
 write('complete',producer_started=False,outcome='hit',producer_exit=None,exit_code=0); sys.exit(0)
write('started',producer_started=True)
if mode=='cancel': os.kill(os.getpid(),signal.SIGTERM)
if mode=='slow': time.sleep(2)
status=subprocess.run(command,cwd=spec['cwd'],env=spec['environment']).returncode
if mode=='missing': receipt.unlink(); sys.exit(125)
if mode=='started': sys.exit(125)
if mode=='malformed': receipt.write_text('{'); sys.exit(125)
if mode=='nonobject': receipt.write_text('null'); sys.exit(125)
write('complete',producer_started=True,outcome='producer',producer_exit=status,exit_code=status)
sys.exit(37 if mode=='disagreement' else status)
''')
        cls._exec_helper.chmod(0o755)
        cls._default_producer = stub_root / "producer"
        cls._default_producer.write_text('''#!/bin/sh
set -eu
n=0
if [ -f "$COUNT" ]; then
  IFS= read -r n < "$COUNT" || true
fi
printf '%s' "$((n + 1))" > "$COUNT"
if [ "${PRODUCER_STATUS:-0}" != "0" ]; then
  exit "${PRODUCER_STATUS}"
fi
mkdir -p "$1"
printf 'compiled bytes' > "$1/product"
''')
        cls._default_producer.chmod(0o755)

    @classmethod
    def tearDownClass(cls):
        cls._stub_tmp.cleanup()

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="compile-output-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.output = self.root / "products with spaces"
        self.calls = self.root / "calls.jsonl"
        self.count = self.root / "producer-count"
        self.helper = self._default_helper
        self.producer = self._default_producer

    def run_hook(self, required="product", source=None, *, root=None, output=None, calls=None, count=None, helper=None, producer=None, **extra):
        use_root = root or self.root
        use_output = output or self.output
        use_calls = calls or self.calls
        use_count = count or self.count
        use_helper = helper or self.helper
        use_producer = producer or self.producer
        env = {**os.environ, "CMUX_COMPILE_CACHE_HELPER": str(use_helper),
               "RUNNER_TEMP": str(use_root), "CALLS": str(use_calls), "COUNT": str(use_count), **extra}
        command = ['bash', '-euo', 'pipefail', '-c',
                   'source "$1"; shift; cmux_compile_cache_run "$@"', 'fixture', str(LIB),
                   'fixture-recipe', str(source or use_root), str(use_output), required, '--',
                   str(use_producer), str(use_output), 'literal $(never run); spaced argument']
        return subprocess.run(command, env=env, text=True, capture_output=True, timeout=12)

    def execution_fixture(self, *, root=None, output=None, count=None, producer=None, **environment):
        use_root = root or self.root
        use_output = output or self.output
        use_count = count or self.count
        use_producer = producer or self.producer
        source = use_root / 'source'; source.mkdir(exist_ok=True)
        spec = use_root / 'execution.json'
        spec.write_text(json.dumps({'schema': 1, 'cwd': str(source),
            'argv': [str(use_producer), str(use_output), 'literal $(never run); spaced argument'],
            'environment': {'PATH': os.environ['PATH'], 'COUNT': str(use_count), **environment}}))
        if root is None:
            self.helper = self._exec_helper
        return source, spec

    def run_execution(self, mode='producer', **environment):
        source, spec = self.execution_fixture(**environment)
        return self.run_hook(source=source, EXECUTION_MODE=mode, AMBIENT_ONLY='must not reach producer',
            CMUX_COMPILE_CACHE_EXECUTION_SPEC=str(spec), CMUX_COMPILE_CACHE_PRODUCER_TIMEOUT_SECONDS='10',
            CMUX_COMPILE_CACHE_TIMEOUT_SECONDS='1')

    def test_execution_runs_exact_argv_environment_and_cwd(self):
        self.producer = self.root / "custom-producer"
        self.producer.write_text('''#!/usr/bin/env python3
import json,os,pathlib,sys
p=pathlib.Path(os.environ['COUNT']); p.write_text(json.dumps({'environment':dict(os.environ),'cwd':os.getcwd(),'argv':sys.argv[1:]}))
''')
        self.producer.chmod(0o755)
        result = self.run_execution(ADMITTED='literal spaced value')
        self.assertEqual(result.returncode, 0, result.stderr)
        value = json.loads(self.count.read_text())
        self.assertNotIn('AMBIENT_ONLY', value['environment'])
        self.assertEqual(value['environment']['ADMITTED'], 'literal spaced value')
        self.assertEqual(os.path.realpath(value["cwd"]), os.path.realpath(self.root/"source"))
        self.assertEqual(value['argv'], [str(self.output), 'literal $(never run); spaced argument'])
        self.assertEqual([r[0] for r in self.records()], ['capabilities', 'run'])
        args = self.records()[1][1]
        self.assertFalse(Path(args[args.index('--receipt-file')+1]).exists())
        self.assertFalse(Path(args[args.index('--state-file')+1]).exists())

    def test_execution_unsupported_capability_preserves_original_producer(self):
        result = self.run_execution('unsupported')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.count.read_text(), '1')
        self.assertEqual([r[0] for r in self.records()], ['capabilities'])

    def test_execution_unavailable_receipt_allows_one_original_producer(self):
        result = self.run_execution('unavailable')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.count.read_text(), '1')

    def test_execution_fallback_requires_explicit_boolean_false(self):
        result = self.run_execution('unavailable-integer')
        self.assertEqual(result.returncode, 70, result.stderr)
        self.assertFalse(self.count.exists())

    def test_execution_mismatched_spec_can_fallback_before_start(self):
        source, spec = self.execution_fixture()
        value = json.loads(spec.read_text()); value['argv'] = ['wrong original arguments']
        spec.write_text(json.dumps(value))
        result = self.run_hook(source=source, CMUX_COMPILE_CACHE_EXECUTION_SPEC=str(spec),
                               CMUX_COMPILE_CACHE_PRODUCER_TIMEOUT_SECONDS='10')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.count.read_text(), '1')

    def test_execution_mismatched_cwd_can_fallback_before_start(self):
        source, spec = self.execution_fixture()
        value = json.loads(spec.read_text()); value['cwd'] = str(self.root)
        spec.write_text(json.dumps(value))
        result = self.run_hook(source=source, CMUX_COMPILE_CACHE_EXECUTION_SPEC=str(spec),
                               CMUX_COMPILE_CACHE_PRODUCER_TIMEOUT_SECONDS='10')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.count.read_text(), '1')

    def test_execution_rejects_unbounded_producer_deadlines_before_run(self):
        deadlines = ('', '0', '-1', 'nan', 'inf', 'invalid')

        def _run_case(item):
            idx, deadline = item
            sub = self.root / f"dl-{idx}"
            sub.mkdir()
            out = sub / "products with spaces"
            calls = sub / "calls.jsonl"
            cnt = sub / "producer-count"
            source, spec = self.execution_fixture(root=sub, output=out, count=cnt)
            result = self.run_hook(
                source=source, root=sub, output=out, calls=calls, count=cnt, helper=self._exec_helper,
                CMUX_COMPILE_CACHE_EXECUTION_SPEC=str(spec),
                CMUX_COMPILE_CACHE_PRODUCER_TIMEOUT_SECONDS=deadline,
            )
            recs = [json.loads(line) for line in calls.read_text().splitlines()] if calls.exists() else []
            return result, cnt.exists(), recs

        with concurrent.futures.ThreadPoolExecutor(max_workers=len(deadlines)) as pool:
            outcomes = list(pool.map(_run_case, enumerate(deadlines)))

        all_recs = []
        for deadline, (result, count_exists, recs) in zip(deadlines, outcomes):
            all_recs.extend(recs)
            with self.subTest(deadline=deadline):
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertFalse(count_exists)
        self.assertTrue(all(record[0] == 'capabilities' for record in all_recs))

    def test_execution_interruption_after_started_never_runs_original(self):
        result = self.run_execution('cancel')
        self.assertEqual(result.returncode, 143, result.stderr)
        self.assertFalse(self.count.exists())

    def test_execution_producer_status_is_preserved_including_unavailable_code(self):
        statuses = (0, 23, 125, 127, 130, 143)

        def _run_case(item):
            idx, status = item
            sub = self.root / f"st-{idx}"
            sub.mkdir()
            out = sub / "products with spaces"
            calls = sub / "calls.jsonl"
            cnt = sub / "producer-count"
            source, spec = self.execution_fixture(root=sub, output=out, count=cnt, PRODUCER_STATUS=str(status))
            result = self.run_hook(
                source=source, root=sub, output=out, calls=calls, count=cnt, helper=self._exec_helper,
                EXECUTION_MODE='producer', AMBIENT_ONLY='must not reach producer',
                CMUX_COMPILE_CACHE_EXECUTION_SPEC=str(spec), CMUX_COMPILE_CACHE_PRODUCER_TIMEOUT_SECONDS='10',
                # Not what this test is about: a slow start on a loaded runner must not read as "no cache".
                CMUX_COMPILE_CACHE_TIMEOUT_SECONDS='60',
            )
            return result, cnt.read_text() if cnt.exists() else ''

        with concurrent.futures.ThreadPoolExecutor(max_workers=len(statuses)) as pool:
            outcomes = list(pool.map(_run_case, enumerate(statuses)))

        for status, (result, cnt_val) in zip(statuses, outcomes):
            with self.subTest(status=status):
                self.assertEqual(result.returncode, status, result.stderr)
                self.assertEqual(cnt_val, '1')

    def test_execution_ambiguous_receipts_never_retry_producer(self):
        modes = ('missing', 'started', 'stale', 'wrong-protocol', 'disagreement', 'malformed', 'nonobject')

        def _run_case(item):
            idx, mode = item
            sub = self.root / f"md-{idx}"
            sub.mkdir()
            out = sub / "products with spaces"
            calls = sub / "calls.jsonl"
            cnt = sub / "producer-count"
            source, spec = self.execution_fixture(root=sub, output=out, count=cnt)
            result = self.run_hook(
                source=source, root=sub, output=out, calls=calls, count=cnt, helper=self._exec_helper,
                EXECUTION_MODE=mode, AMBIENT_ONLY='must not reach producer',
                CMUX_COMPILE_CACHE_EXECUTION_SPEC=str(spec), CMUX_COMPILE_CACHE_PRODUCER_TIMEOUT_SECONDS='10',
                # Not what this test is about: a slow start on a loaded runner must not read as "no cache".
                CMUX_COMPILE_CACHE_TIMEOUT_SECONDS='60',
            )
            return result, cnt.read_text() if cnt.exists() else ''

        with concurrent.futures.ThreadPoolExecutor(max_workers=min(len(modes), os.cpu_count() or 4)) as pool:
            outcomes = list(pool.map(_run_case, enumerate(modes)))

        for mode, (result, cnt_val) in zip(modes, outcomes):
            with self.subTest(mode=mode):
                self.assertEqual(result.returncode, 70, result.stderr)
                self.assertEqual(cnt_val, '1')

    def test_execution_hit_requires_products_and_never_runs_original(self):
        result = self.run_execution('hit')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.count.exists())

    def test_execution_claimed_hit_without_products_is_inconclusive(self):
        result = self.run_execution('empty-hit')
        self.assertEqual(result.returncode, 70, result.stderr)
        self.assertFalse(self.count.exists())

    def test_execution_producer_is_not_limited_by_cache_watchdog(self):
        result = self.run_execution('slow')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.count.read_text(), '1')

    def test_detached_job_forwards_managed_adapter_inputs(self):
        workflow = (ROOT / ".github/workflows/nightly-pr-build.yml").read_text()
        forwarding = workflow.split("          compile_cache_env=()", 1)[1].split('          "$client" run', 1)[0]
        values = {name: str(self.root / (name + " with spaces")) for name in (
            "CMUX_COMPILE_CACHE_HELPER", "CMUX_COMPILE_CACHE_TOOLCHAIN_MANIFEST",
            "CMUX_COMPILE_CACHE_ENVIRONMENT_MANIFEST")}
        result = subprocess.run(["bash", "-euo", "pipefail", "-c",
                                 "compile_cache_env=()\n" + forwarding + '\nprintf "%s\\n" "${compile_cache_env[@]}"'],
                                env={**os.environ, **values}, text=True, capture_output=True, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), [item for k, v in values.items() for item in ("--env", k + "=" + v)])

    def test_workflows_forward_input_manifest_paths_with_helper(self):
        keys = ("CMUX_COMPILE_CACHE_HELPER", "CMUX_COMPILE_CACHE_TOOLCHAIN_MANIFEST",
                "CMUX_COMPILE_CACHE_ENVIRONMENT_MANIFEST")
        for name, count in (("nightly-pr-build.yml", 1), ("nightly-golden-compile.yml", 1), ("nightly.yml", 5)):
            text = (ROOT / ".github/workflows" / name).read_text()
            for key in keys:
                self.assertEqual(text.count(key + ": ${{ vars." + key + " }}"), count, (name, key))

    def test_execution_verifier_changes_route_to_release_compile(self):
        result = subprocess.run(['python3', '-c',
            'import sys; sys.path.insert(0,sys.argv[1]); import nightly_pr_build as n; '
            'assert n.route(["scripts/ci/lib/compile-output-execution.py"])["swift"]',
            str(ROOT/'scripts/ci')], text=True, capture_output=True, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)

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

    def test_inconclusive_restore_without_products_never_runs_producer(self):
        result = self.run_hook(RESTORE_SIGNAL='70')
        self.assertEqual(result.returncode, 70, result.stderr)
        self.assertFalse(self.output.exists())
        self.assertFalse(self.count.exists())
        self.assertEqual([r[0] for r in self.records()], ['restore'])

    def test_inconclusive_restore_with_unchanged_products_never_runs_producer(self):
        self.output.mkdir()
        (self.output/'unrelated').write_text('keep')
        result = self.run_hook(RESTORE_SIGNAL='70')
        self.assertEqual(result.returncode, 70, result.stderr)
        self.assertEqual(list(self.output.iterdir()), [self.output/'unrelated'])
        self.assertEqual((self.output/'unrelated').read_text(), 'keep')
        self.assertFalse(self.count.exists())
        self.assertEqual([r[0] for r in self.records()], ['restore'])

    def test_nonzero_after_atomic_install_never_runs_producer(self):
        result = self.run_hook(INSTALL_THEN='nonzero')
        self.assertEqual(result.returncode, 70, result.stderr)
        self.assertFalse(self.count.exists())
        self.assertEqual((self.output/'product').read_bytes(), b'installed cache bytes')
        self.assertEqual([r[0] for r in self.records()], ['restore'])

    def test_deadline_after_atomic_install_never_runs_producer(self):
        result = self.run_hook(INSTALL_THEN='timeout', CMUX_COMPILE_CACHE_TIMEOUT_SECONDS='1')
        self.assertEqual(result.returncode, 70, result.stderr)
        self.assertFalse(self.count.exists())
        self.assertEqual((self.output/'product').read_bytes(), b'installed cache bytes')

    def test_cancel_after_atomic_install_preserves_cancellation(self):
        result = self.run_hook(INSTALL_THEN='signal')
        self.assertEqual(result.returncode, 143, result.stderr)
        self.assertFalse(self.count.exists())
        self.assertEqual((self.output/'product').read_bytes(), b'installed cache bytes')

    def test_incomplete_install_is_inconclusive_even_on_zero_status(self):
        result = self.run_hook(INSTALL_THEN='incomplete')
        self.assertEqual(result.returncode, 70, result.stderr)
        self.assertFalse(self.count.exists())
        self.assertEqual((self.output/'partial').read_bytes(), b'installed cache bytes')

    def test_replaced_existing_products_never_run_producer_after_failed_restore(self):
        self.output.mkdir()
        (self.output/'unrelated').write_text('keep')
        result = self.run_hook(INSTALL_THEN='nonzero', REPLACE_OUTPUT='1')
        self.assertEqual(result.returncode, 70, result.stderr)
        self.assertFalse(self.count.exists())
        self.assertEqual((self.output/'product').read_bytes(), b'installed cache bytes')
        self.assertEqual((self.output.with_name('previous-products')/'unrelated').read_text(), 'keep')

    def test_mutated_existing_products_never_run_producer_after_failed_restore(self):
        self.output.mkdir()
        (self.output/'unrelated').write_text('keep')
        result = self.run_hook(INSTALL_THEN='nonzero')
        self.assertEqual(result.returncode, 70, result.stderr)
        self.assertFalse(self.count.exists())
        self.assertEqual((self.output/'unrelated').read_text(), 'keep')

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


if __name__ == '__main__':
    unittest.main()
