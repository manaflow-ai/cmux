#!/usr/bin/env python3
"""rc/dry/<name> is the RC build that publishes nothing (Leo, 2026-12-10: "making it good without actually releasing").

decide.cjs runs in node with a GitHub stub (every API read fails, as on a first run): an rc/dry/ ref keeps the RC
track and its three variants (universal + thin arm64 + thin x86_64, both compile slices), so the Intel build is
compiled without signing or notarization, while should_publish is false (the branch-dogfood publish path: workflow artifacts
only, no tag, release, feed or appcast). An rc/<version> ref still publishes, and any other branch stays arm64.
"""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
DECIDE = ROOT / "scripts/ci/nightly-steps/decide.cjs"
HARNESS = r"""
// Runs decide.cjs as actions/github-script would, with a GitHub stub, and prints its outputs as JSON.
const fs = require('fs');
const [,, file, ref, eventName] = process.argv;
const outputs = {};
const core = {
  setOutput: (k, v) => { outputs[k] = String(v); }, notice: () => {}, warning: () => {}, info: () => {},
  setFailed: (m) => { outputs.__failed = m; }, debug: () => {}, error: () => {},
  summary: new Proxy({}, { get: (t, p) => (p === 'write' ? async () => {} : p === 'then' ? undefined : function () { return core.summary; }) }),
};
const fail = async () => { const e = new Error('stub: no GitHub'); e.status = 404; throw e; };
const any = new Proxy(function () {}, { get: (t, p) => (p === 'then' ? undefined : any), apply: () => fail() });
const github = { rest: any, request: fail, paginate: async () => [], graphql: fail };
const context = { ref, eventName, sha: 'a'.repeat(40), repo: { owner: 'o', repo: 'r' }, payload: {}, runId: 1, runAttempt: 1 };
const exec = { getExecOutput: async () => ({ exitCode: 1, stdout: '', stderr: '' }), exec: async () => 1 };
const path = require('path');
require(path.resolve(file))({ require, __original_require__: require, github, octokit: github, getOctokit: () => github, context, core, exec, glob: {}, io: {} })
  .then(() => console.log(JSON.stringify(outputs)), (e) => { console.log(JSON.stringify({ ...outputs, __threw: String(e) })); });
"""


def decide(ref: str, event: str = "push", rc_dry: str = "", ok: bool = True) -> dict:
    env = {k: v for k, v in os.environ.items() if k != "RC_DRY"}
    if rc_dry:
        env["RC_DRY"] = rc_dry
    with tempfile.TemporaryDirectory() as tmp:
        harness = Path(tmp) / "harness.js"
        harness.write_text(HARNESS, encoding="utf-8")
        out = subprocess.run(["node", str(harness), str(DECIDE), ref, event], capture_output=True, text=True,
                             check=True, timeout=120, stdin=subprocess.DEVNULL, env=env)
    result = json.loads(out.stdout.strip().splitlines()[-1])
    if ok:
        assert "__threw" not in result and "__failed" not in result, result
    return result


@unittest.skipUnless(shutil.which("node"), "node is not installed")
class RcPrepareTests(unittest.TestCase):
    ref = "refs/heads/rc/v2.0.0"
    pin = "a" * 40  # context.sha in the stub

    def test_prepare_requires_every_selected_variant_and_keeps_rc_signing(self) -> None:
        for mode, variants, archs in (
            ("arm64", ["arm64"], "arm64"),
            ("x86_64", ["x86_64"], "x86_64"),
            ("universal", ["universal"], "arm64 x86_64"),
            ("all", ["arm64", "x86_64", "universal"], "arm64 x86_64"),
        ):
            with self.subTest(mode=mode), patch.dict(os.environ, {"RC_PREPARE_SHA": self.pin, "RC_VARIANTS": mode}):
                d = decide(self.ref, "workflow_dispatch")
                self.assertEqual(d["should_publish"], "false")
                self.assertEqual(d["no_publish"], "true")
                self.assertEqual(d["rc_prepare_only"], "true")
                self.assertEqual(d["head_sha"], self.pin)
                self.assertEqual(json.loads(d["variants"]), variants)
                self.assertEqual(d["compile_archs"], archs)
                self.assertEqual(d["optional_variants"], "")
                self.assertEqual(d["environment"], "release")
                self.assertEqual(d["sign_channel"], "rc")
                self.assertEqual(d["profile_channel"], "RC")
                for key in ("should_build", "force"):
                    self.assertEqual(d[key], "true", key)
                for key in ("rc_dry_run", "build_only", "fast_build", "notary_paused", "notary_test", "one_job"):
                    self.assertEqual(d[key], "false", key)

    def test_prepare_rejects_wrong_source_event_or_mode_before_signing(self) -> None:
        cases = [
            (ref, "workflow_dispatch", {}) for ref in (
                "refs/heads/main", "refs/heads/nightly-next", "refs/heads/feat-cmux-next",
                "refs/heads/rc/check", "refs/heads/rc-dry/check", "refs/tags/rc/v2.0.0",
            )
        ]
        cases.extend((self.ref, event, {}) for event in ("push", "schedule"))
        cases.extend((self.ref, "workflow_dispatch", env) for env in (
            {"RC_PREPARE_SHA": " "}, {"RC_PREPARE_SHA": "a" * 7}, {"RC_PREPARE_SHA": "b" * 40},
            {"RC_VARIANTS": ""}, {"RC_VARIANTS": "auto"}, {"RC_VARIANTS": "split"},
            {"FAST_BUILD": "true"}, {"BUILD_ONLY": "true"}, {"SEED_ONLY": "true"},
            {"CONTINUE_ONLY": "true"}, {"LOOP_RETRY": "1"}, {"UNSIGNED_RUN": "12"},
            {"REPUBLISH_RUN": "12"}, {"NOTARY_PROBE": "true"}, {"NOTARY_IMPORT_PART": "full"},
            {"NOTARY_TEST_BROWSER_DATA": "true"}, {"NOTARY_TEST_PASSWORDS": "true"}, {"RC_DRY": "intel"},
        ))
        for ref, event, overrides in cases:
            env = {"RC_PREPARE_SHA": self.pin, "RC_VARIANTS": "arm64", **overrides}
            with self.subTest(ref=ref, event=event, overrides=overrides), patch.dict(os.environ, env):
                d = decide(ref, event, rc_dry=env.get("RC_DRY", ""), ok=False)
                self.assertIn("__failed", d)
                for key in ("environment", "should_build", "should_publish", "sign_channel"):
                    self.assertNotIn(key, d)

    def test_ordinary_dispatch_still_publishes(self) -> None:
        with patch.dict(os.environ, {"RC_PREPARE_SHA": "", "RC_VARIANTS": "all"}):
            d = decide(self.ref, "workflow_dispatch")
        self.assertEqual(d["rc_prepare_only"], "false")
        self.assertEqual(d["should_publish"], "true")
        self.assertEqual(d["no_publish"], "false")
        self.assertEqual(d["optional_variants"], "x86_64 universal")


@unittest.skipUnless(shutil.which("node"), "node is not installed")
class RcDryRunTests(unittest.TestCase):
    def test_rc_dry_ref_builds_every_rc_variant_and_publishes_nothing(self) -> None:
        for ref in ("refs/heads/rc-dry/intel-check", "refs/heads/rc/dry/intel-1"):
          for event in ("push", "workflow_dispatch"):
            d = decide(ref, event)
            self.assertEqual(d["track"], "rc")
            self.assertEqual(json.loads(d["variants"]), ["arm64", "x86_64"])
            self.assertEqual(d["compile_archs"], "arm64 x86_64")
            self.assertEqual(d["should_build"], "true")
            self.assertEqual(d["should_publish"], "false", event)
            self.assertEqual(d["rc_dry_run"], "true")
            # No secrets: the signing and publishing jobs' environment is empty.
            self.assertEqual(d["environment"], "", ref)

    def test_rc_dry_input_on_feat_cmux_next_is_the_rc_dry_run(self) -> None:
        # rc-intel-dry-run.yml dispatches nightly.yml on feat-cmux-next with rc_dry=intel (decide reads RC_DRY):
        # moving an rc-dry/ ref to the tip needs the workflows scope, which the App token must not get.
        d = decide("refs/heads/feat-cmux-next", "workflow_dispatch", rc_dry="intel")
        self.assertEqual(d["track"], "rc")
        self.assertEqual(json.loads(d["variants"]), ["arm64", "x86_64"])
        self.assertEqual(d["compile_archs"], "arm64 x86_64")
        self.assertEqual(d["should_build"], "true")
        self.assertEqual(d["should_publish"], "false")
        self.assertEqual(d["rc_dry_run"], "true")
        self.assertEqual(d["environment"], "")

    def test_rc_dry_input_overrides_publishing_branches(self) -> None:
        for branch in ("main", "nightly-next", "rc/v2.0.1"):
            with self.subTest(branch=branch):
                outputs = decide(f"refs/heads/{branch}", "workflow_dispatch", rc_dry="intel")
                self.assertEqual(outputs["track"], "rc")
                self.assertEqual(outputs["rc_dry_run"], "true")
                self.assertEqual(outputs["should_build"], "true")
                self.assertEqual(outputs["should_publish"], "false")
                self.assertEqual(outputs["environment"], "")
                self.assertEqual(outputs["compile_archs"], "arm64 x86_64")

    def test_rc_dry_rejects_modes_that_skip_a_fresh_intel_build(self) -> None:
        for mode in ({"FAST_BUILD": "true"}, {"SEED_ONLY": "true"}, {"LOOP_RETRY": "1"},
                     {"UNSIGNED_RUN": "123", "UNSIGNED_ATTEMPT": "1"},
                     {"REPUBLISH_RUN": "123", "REPUBLISH_ATTEMPT": "1"}):
            with self.subTest(mode=mode), patch.dict(os.environ, mode):
                outputs = decide("refs/heads/nightly-next", "workflow_dispatch", rc_dry="intel", ok=False)
                self.assertIn("must compile both architectures", outputs["__failed"])
                self.assertNotIn("should_publish", outputs)

    def test_rc_dry_input_only_counts_on_dispatch_and_known_values(self) -> None:
        d = decide("refs/heads/feat-cmux-next", "push", rc_dry="intel")
        self.assertEqual(d["rc_dry_run"], "false")
        self.assertEqual(d["track"], "nightly")
        d = decide("refs/heads/feat-cmux-next", "workflow_dispatch", rc_dry="arm", ok=False)
        self.assertIn("rc_dry", d.get("__failed", ""))

    def test_a_versioned_rc_still_publishes(self) -> None:
        d = decide("refs/heads/rc/v2.0.0")
        self.assertEqual(d["track"], "rc")
        self.assertEqual(json.loads(d["variants"]), ["arm64", "x86_64"])
        self.assertEqual(d["optional_variants"], "x86_64")
        self.assertEqual(d["compile_archs"], "arm64 x86_64")
        self.assertEqual(d["feeds"], "appcast-arm64.xml appcast-x86_64.xml")
        self.assertEqual(d["should_publish"], "true")
        self.assertEqual(d["rc_dry_run"], "false")
        self.assertEqual(d["environment"], "release")

    def test_rc_universal_opt_in_restores_universal_variant_and_legacy_feed(self) -> None:
        with patch.dict(os.environ, {"RC_INCLUDE_UNIVERSAL": "true"}):
            d = decide("refs/heads/rc/v2.0.0")
        self.assertEqual(json.loads(d["variants"]), ["arm64", "x86_64", "universal"])
        self.assertEqual(d["optional_variants"], "x86_64 universal")
        self.assertEqual(d["feeds"], "appcast-arm64.xml appcast-x86_64.xml appcast.xml")

    def test_rc_variants_dispatch_supports_all_split_and_individual(self) -> None:
        cases = [
            ("all", ["arm64", "x86_64", "universal"], "x86_64 universal", "arm64 x86_64", "appcast-arm64.xml appcast-x86_64.xml appcast.xml"),
            ("split", ["arm64", "x86_64"], "x86_64", "arm64 x86_64", "appcast-arm64.xml appcast-x86_64.xml"),
            ("arm64", ["arm64"], "", "arm64", "appcast-arm64.xml"),
            ("x86_64", ["x86_64"], "", "x86_64", "appcast-x86_64.xml"),
            ("universal", ["universal"], "", "arm64 x86_64", "appcast.xml"),
        ]
        for mode, want_variants, want_opt, want_archs, want_feeds in cases:
            with self.subTest(mode=mode), patch.dict(os.environ, {"RC_VARIANTS": mode}):
                d = decide("refs/heads/rc/v2.0.0", "workflow_dispatch")
                self.assertEqual(json.loads(d["variants"]), want_variants)
                self.assertEqual(d["optional_variants"], want_opt)
                self.assertEqual(d["compile_archs"], want_archs)
                self.assertEqual(d["feeds"], want_feeds)
                self.assertEqual(d["should_build"], "true")

    def test_rc_variants_rejects_unknown_value_and_arm64_on_intel_dry_run(self) -> None:
        with patch.dict(os.environ, {"RC_VARIANTS": "bogus"}):
            d = decide("refs/heads/rc/v2.0.0", "workflow_dispatch", ok=False)
            self.assertIn("variants must be one of", d.get("__failed", ""))
        with patch.dict(os.environ, {"RC_VARIANTS": "arm64"}):
            d = decide("refs/heads/feat-cmux-next", "workflow_dispatch", rc_dry="intel", ok=False)
            self.assertIn("variants=arm64 skips x86_64", d.get("__failed", ""))

    def test_other_branches_stay_arm64_and_unpublished(self) -> None:
        d = decide("refs/heads/lane/x")
        self.assertEqual(d["track"], "nightly")
        self.assertEqual(json.loads(d["variants"]), ["arm64"])
        self.assertEqual(d["should_publish"], "false")



def _run_pool_case(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    result = unittest.TestResult()
    cls(method_name).run(result)
    return (
        cls_name,
        method_name,
        result.testsRun,
        [(str(t), tb) for t, tb in result.failures],
        [(str(t), tb) for t, tb in result.errors],
        [(str(t), r) for t, r in result.skipped],
    )


def _maybe_run_parallel():
    import multiprocessing as mp  # noqa: PLC0415
    import os as _os  # noqa: PLC0415
    import sys as _sys  # noqa: PLC0415
    import time as _time  # noqa: PLC0415
    if (
        len(_sys.argv) > 1
        or _os.environ.get("TEST_NIGHTLY_RC_DRY_RUN_SERIAL") == "1"
        or _sys.platform == "win32"
    ):
        return
    loader = unittest.defaultTestLoader
    items = []
    for name, obj in sorted(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if (
                obj.setUpClass.__func__ is not unittest.TestCase.setUpClass.__func__
                or obj.tearDownClass.__func__ is not unittest.TestCase.tearDownClass.__func__
            ):
                return
            for m in loader.getTestCaseNames(obj):
                items.append((name, m))
    workers = min(8, _os.cpu_count() or 1, len(items))
    if workers <= 1:
        return
    t0 = _time.monotonic()
    ctx = mp.get_context("fork")
    with ctx.Pool(processes=workers) as pool:
        rows = list(pool.imap_unordered(_run_pool_case, items, chunksize=1))
    dt = _time.monotonic() - t0
    total = sum(r[2] for r in rows)
    fails = [f for r in rows for f in r[3]]
    errs = [e for r in rows for e in r[4]]
    skips = [s for r in rows for s in r[5]]
    for label, tb in fails + errs:
        _sys.stderr.write(f"FAIL/ERROR: {label}\n{tb}\n")
    _sys.stderr.write(f"Ran {total} tests in {dt:.3f}s\n\n")
    if fails or errs:
        _sys.stderr.write(f"FAILED (failures={len(fails)}, errors={len(errs)})\n")
        _sys.exit(1)
    suffix = f" (skipped={len(skips)})" if skips else ""
    _sys.stderr.write(f"OK{suffix}\n")
    _sys.exit(0)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
