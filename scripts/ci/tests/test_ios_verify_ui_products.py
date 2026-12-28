#!/usr/bin/env python3
"""Hermetic tests for shared ui-build + products=JOB orchestration in ios_verify.py."""

from __future__ import annotations

import json
import os
from pathlib import Path
import sys
import types
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]
SCRIPTS_CI = ROOT / "scripts" / "ci"
if str(SCRIPTS_CI) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_CI))
if "select_flows" not in sys.modules:
    flow_dir = ROOT / "cmux-next-ios" / "FlowSuite"
    if flow_dir.is_dir():
        sys.path.insert(0, str(flow_dir))
    else:
        stub = types.ModuleType("select_flows")
        stub.__file__ = str(SCRIPTS_CI / "ios_verify.py")
        stub.MAX_UI_PER_SHARD = 6
        stub.MAX_KIT_PER_SHARD = 25
        sys.modules["select_flows"] = stub

import ios_verify  # noqa: E402
import proof_record  # noqa: E402

HEAD = "a" * 40
BUILD_ID = "1234567890abcdef12345678"
ARTIFACT = "sha256:" + ("f" * 64)


class IosVerifyUiProductsTests(unittest.TestCase):
    def test_is_warm_ui_step_eligibility(self) -> None:
        self.assertTrue(ios_verify.is_warm_ui_step(
            {"mode": "test", "args": ["test", "ui=A,B", "video", "slim"]}))
        self.assertTrue(ios_verify.is_warm_ui_step(
            {"mode": "test", "args": ["test", "ui=CmuxMobileAppUITests/A", "config=debug"]}))
        self.assertFalse(ios_verify.is_warm_ui_step(
            {"mode": "test", "args": ["test", "ui=LaunchTTIColdUITests", "video", "slim"]}))
        self.assertFalse(ios_verify.is_warm_ui_step(
            {"mode": "test", "args": ["test", "ui=A,StartupColdLiveUITests", "video", "slim"]}))
        self.assertFalse(ios_verify.is_warm_ui_step(
            {"mode": "test", "args": ["test", "only=Kit/A", "ui=B", "video", "slim"]}))
        self.assertFalse(ios_verify.is_warm_ui_step(
            {"mode": "test", "args": ["test", "ui=A", "profile"]}))
        self.assertFalse(ios_verify.is_warm_ui_step(
            {"mode": "test", "args": ["test", "ui=A", "duress=heavy"]}))
        self.assertFalse(ios_verify.is_warm_ui_step(
            {"mode": "test", "args": ["test", "ui=A", "config=demo"]}))
        self.assertFalse(ios_verify.is_warm_ui_step(
            {"mode": "pair-e2e", "args": ["pair-e2e"]}))

    def test_resolve_ui_products_builds_once_and_rewrites_warm_ui_shards(self) -> None:
        steps = [
            {"name": "sim 1/3: 2 ui", "mode": "test", "args": ["test", "ui=A,B", "video", "slim"], "worker": None},
            {"name": "sim 2/3: 2 ui", "mode": "test", "args": ["test", "ui=C,D", "video", "slim"], "worker": None},
            {"name": "pair-e2e: pair", "mode": "pair-e2e", "args": ["pair-e2e"], "worker": None},
        ]
        build_run = {"name": "ui-build: debug", "mode": "ui-build", "worker": None,
                     "args": ["ui-build", "config=debug"], "step": BUILD_ID, "result": "pass",
                     "exit": 0, "seconds": 120, "tail": ""}
        with mock.patch.object(ios_verify, "head_takes_ui_products", return_value=True), \
             mock.patch.object(ios_verify, "dispatch_step", return_value=build_run) as disp, \
             mock.patch.object(ios_verify, "job_artifact", return_value=ARTIFACT):
            rewritten, got_build = ios_verify.resolve_ui_products(steps, {}, HEAD, 99, "1", 600, "auto")

        self.assertEqual(got_build, build_run)
        self.assertEqual(disp.call_count, 1)
        sent_step = disp.call_args.args[0]
        self.assertEqual(sent_step["mode"], "ui-build")
        self.assertEqual(sent_step["args"], ["ui-build", "config=debug"])
        self.assertTrue(ios_verify.report_check_name(sent_step).startswith(ios_verify.REPORT_CHECK_PREFIX))

        for i in (0, 1):
            self.assertIn("config=debug", rewritten[i]["args"])
            self.assertIn(f"products={BUILD_ID}", rewritten[i]["args"])
            self.assertEqual(rewritten[i]["inputs"], {"ui-products": ARTIFACT})
        self.assertEqual(rewritten[2], steps[2])
        self.assertNotIn("inputs", rewritten[2])

    def test_resolve_ui_products_short_circuits_on_detached_queued_fail(self) -> None:
        steps = [
            {"name": "sim 1/2: 1 ui", "mode": "test", "args": ["test", "ui=A", "video", "slim"], "worker": None},
            {"name": "sim 2/2: 1 ui", "mode": "test", "args": ["test", "ui=B", "video", "slim"], "worker": None},
        ]
        for state in ("detached", "queued", "fail"):
            build_run = {"name": "ui-build: debug", "mode": "ui-build", "worker": None,
                         "args": ["ui-build", "config=debug"], "step": BUILD_ID, "result": state,
                         "exit": 1 if state == "fail" else None, "seconds": 10, "tail": "compile error"}
            with mock.patch.object(ios_verify, "head_takes_ui_products", return_value=True), \
                 mock.patch.object(ios_verify, "dispatch_step", return_value=build_run), \
                 mock.patch.object(ios_verify, "job_artifact") as art:
                rewritten, got_build = ios_verify.resolve_ui_products(steps, {}, HEAD, 99, "1", 600, "fleet")
            self.assertEqual(rewritten, steps)
            self.assertEqual(got_build, build_run)
            art.assert_not_called()

        # A failed ui-build row produces a valid proof record and is not treated as a screenshot test_run.
        fail_run = {"name": "ui-build: debug", "mode": "ui-build", "args": ["ui-build", "config=debug"],
                    "step": BUILD_ID, "result": "fail", "exit": 1, "seconds": 90}
        self.assertEqual(ios_verify.test_runs([fail_run]), [])
        record = {
            "kind": proof_record.KIND, "version": proof_record.VERSION, "suite": ios_verify.SUITE,
            "repo": "manaflow-ai/cmux", "pr": 99, "head_sha": HEAD,
            "selection": {"flows": ["f1"], "kit": [], "ui": ["A", "B"], "swift": [], "scripts": [], "compile": True},
            "runs": [fail_run], "verdict": ios_verify.verdict([fail_run], []),
            "timing": {"pushed_at": "2026-12-28T00:00:00Z", "proof_at": "2026-12-28T00:02:00Z", "push_to_proof_s": 120},
            "tool": "scripts/ci/ios_verify.py@abc",
        }
        self.assertEqual(record["verdict"], "fail")
        self.assertEqual(proof_record.problems(record), [])

    def test_resolve_ui_products_skips_or_falls_back_cleanly(self) -> None:
        two_steps = [
            {"name": "sim 1/2: 1 ui", "mode": "test", "args": ["test", "ui=A", "video", "slim"], "worker": None},
            {"name": "sim 2/2: 1 ui", "mode": "test", "args": ["test", "ui=B", "video", "slim"], "worker": None},
        ]
        # Single shard -> skip ui-build
        with mock.patch.object(ios_verify, "dispatch_step") as disp:
            rewritten, got = ios_verify.resolve_ui_products(two_steps[:1], {}, HEAD, 99, "1", 600, "fleet")
        self.assertIsNone(got)
        self.assertEqual(rewritten, two_steps[:1])
        disp.assert_not_called()

        # Disabled via env -> skip
        with mock.patch.dict(os.environ, {"CMUX_IOS_VERIFY_UI_PRODUCTS": "0"}), \
             mock.patch.object(ios_verify, "dispatch_step") as disp:
            rewritten, got = ios_verify.resolve_ui_products(two_steps, {}, HEAD, 99, "1", 600, "fleet")
        self.assertIsNone(got)
        disp.assert_not_called()

        # Explicit slot route -> skip
        with mock.patch.object(ios_verify, "dispatch_step") as disp:
            rewritten, got = ios_verify.resolve_ui_products(two_steps, {}, HEAD, 99, "1", 600, "slot")
        self.assertIsNone(got)
        disp.assert_not_called()

        # Controller error -> fallback to per-shard builds
        err_run = {"name": "ui-build: debug", "mode": "ui-build", "result": "error", "tail": "invalid ci-step"}
        with mock.patch.object(ios_verify, "head_takes_ui_products", return_value=True), \
             mock.patch.object(ios_verify, "dispatch_step", return_value=err_run):
            rewritten, got = ios_verify.resolve_ui_products(two_steps, {}, HEAD, 99, "1", 600, "fleet")
        self.assertIsNone(got)
        self.assertEqual(rewritten, two_steps)

        # Missing artifact digest -> fallback
        ok_no_art = {"name": "ui-build: debug", "mode": "ui-build", "step": BUILD_ID, "result": "pass", "tail": ""}
        with mock.patch.object(ios_verify, "head_takes_ui_products", return_value=True), \
             mock.patch.object(ios_verify, "dispatch_step", return_value=ok_no_art), \
             mock.patch.object(ios_verify, "job_artifact", return_value=None):
            rewritten, got = ios_verify.resolve_ui_products(two_steps, {}, HEAD, 99, "1", 600, "fleet")
        self.assertIsNone(got)
        self.assertEqual(rewritten, two_steps)

    def test_dispatch_step_flags_and_run_step_fallback(self) -> None:
        cmds: list[list[str]] = []

        def fake_stream(cmd, tag, env=None, timeout=None):
            cmds.append(list(cmd))
            return 0, f"step {BUILD_ID}"

        build_step = {"name": "ui-build: debug", "mode": "ui-build", "args": ["ui-build", "config=debug"], "worker": None}
        shard_step = {
            "name": "sim 1/2: 1 ui",
            "mode": "test",
            "args": ["test", "ui=A", "video", "slim", "config=debug", f"products={BUILD_ID}"],
            "inputs": {"ui-products": ARTIFACT},
            "worker": None,
        }
        with mock.patch.object(ios_verify, "detach_on", return_value=False), \
             mock.patch.object(ios_verify, "xcode_label", return_value="xcode-27.2"), \
             mock.patch.object(ios_verify, "stream", side_effect=fake_stream):
            ios_verify.dispatch_step(build_step, HEAD, 99, False, "1", 600)
            ios_verify.dispatch_step(shard_step, HEAD, 99, False, "1", 600)

        self.assertNotIn("--sim-features", cmds[0])
        self.assertIn("ui-build", cmds[0])
        self.assertIn("--sim-features", cmds[1])
        self.assertIn("--input", cmds[1])
        self.assertIn(f"ui-products={ARTIFACT}", cmds[1])

        # run_step skips slot_step when inputs is set and falls back on UI_PRODUCTS_REFUSAL
        sent: list[tuple[list[str], dict | None, str]] = []

        def fake_dispatch(step, head, pr, strict, tries, queue_s):
            sent.append((list(step["args"]), step.get("inputs"), tries))
            if step.get("inputs"):
                return {"result": "fail", "tail": 'invalid ci-step: got "products=..."'}
            return {"result": "pass", "tail": ""}

        with mock.patch.object(ios_verify, "slot_step") as slot_mock, \
             mock.patch.object(ios_verify, "dispatch_step", side_effect=fake_dispatch):
            res = ios_verify.run_step(shard_step, HEAD, 99, False, "1", [], set(), 600, via="auto")
        slot_mock.assert_not_called()
        self.assertEqual(res["result"], "pass")
        self.assertEqual(len(sent), 2)
        self.assertEqual(sent[1][0], ["test", "ui=A", "video", "slim"])
        self.assertIsNone(sent[1][1])
        self.assertEqual(sent[1][2], "1-noproducts")


if __name__ == "__main__":
    unittest.main()
