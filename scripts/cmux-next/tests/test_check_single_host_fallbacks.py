#!/usr/bin/env python3
"""Regression tests for Wave 8 parallel + policy fast path in check-single-host-fallbacks.py."""
from __future__ import annotations

import tempfile
import unittest
from pathlib import Path


class Wave8ParallelAndPolicyFastPathTests(unittest.TestCase):
    @staticmethod
    def _load_checker():
        import importlib.util

        script = Path(__file__).resolve().parents[3] / "scripts/cmux-next/check-single-host-fallbacks.py"
        spec = importlib.util.spec_from_file_location("wave8_shf_mod", script)
        assert spec is not None and spec.loader is not None
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod, script

    def test_python39_ast_and_managed_pool_lifecycle(self) -> None:
        import ast
        from unittest import mock

        checker, script = self._load_checker()
        ast.parse(script.read_text(encoding="utf-8"), str(script), feature_version=(3, 9))

        fake_ok = mock.MagicMock()
        fake_ctx = mock.MagicMock()
        fake_ctx.Pool.return_value = fake_ok
        with mock.patch.object(checker.multiprocessing, "get_context", return_value=fake_ctx):
            with checker._managed_fork_pool(2) as pool:
                self.assertIs(pool, fake_ok)
        fake_ok.close.assert_called_once()
        fake_ok.terminate.assert_not_called()
        fake_ok.join.assert_called_once()

        fake_err = mock.MagicMock()
        fake_ctx.Pool.return_value = fake_err
        with mock.patch.object(checker.multiprocessing, "get_context", return_value=fake_ctx):
            with self.assertRaises(KeyboardInterrupt):
                with checker._managed_fork_pool(2) as pool:
                    self.assertIs(pool, fake_err)
                    raise KeyboardInterrupt("stop")
        fake_err.terminate.assert_called_once()
        fake_err.close.assert_not_called()
        fake_err.join.assert_called_once()

    def test_policy_fast_path_matches_full_references_on_mixed_clean_and_failing_workflows(self) -> None:
        from unittest import mock

        checker, _ = self._load_checker()
        policy = {
            "controller_labels": ["ctrl-a", "ctrl-b"],
            "single_host_prefixes": ["single-"],
            "labels": {
                "ctrl-a": {"fallback": "pool-1", "after_minutes": 5},
                "single-ok": {"fallback": "pool-1", "after_minutes": 5},
            },
            "variables": {
                "DECLARED_RUNNER": {"fallback": "pool-1", "after_minutes": 5},
            },
            "nightly_terminal_labels": {"ubuntu-latest": {}},
            "nightly_job_outputs": {"nightly-a.yml:pick.label": {}},
        }
        with tempfile.TemporaryDirectory() as td:
            wf_dir = Path(td) / ".github/workflows"
            wf_dir.mkdir(parents=True)
            (wf_dir / "nightly-a.yml").write_text(
                "name: Nightly A\n"
                "on: workflow_dispatch\n"
                "jobs:\n"
                "  ok_static:\n"
                "    runs-on: ubuntu-latest\n"
                "    steps: []\n"
                "  ok_var:\n"
                "    runs-on: ${{ vars.DECLARED_RUNNER || 'single-ok' }}\n"
                "    steps: []\n"
                "  bad_var_and_label:\n"
                "    runs-on: ${{ vars.UNDECLARED_RUNNER || 'single-bad' }}\n"
                "    steps: []\n"
                "  bad_picker:\n"
                "    runs-on: ${{ needs.pick.outputs.label || needs.pick.outputs.other }}\n"
                "    steps: []\n",
                encoding="utf-8",
            )
            for nightly in (False, True):
                fast = checker.findings([wf_dir], policy, nightly=nightly)
                reads_full = checker.references([wf_dir])
                with mock.patch.object(checker, "references", return_value=reads_full):
                    slow = checker.findings([wf_dir], policy, nightly=nightly)
                self.assertEqual(fast, slow, f"mismatch for nightly={nightly}")
                keys = {f["key"] for f in fast}
                self.assertIn("vars.UNDECLARED_RUNNER", keys)
                self.assertIn("label:single-bad", keys)
                self.assertNotIn("vars.DECLARED_RUNNER", keys)
                self.assertNotIn("label:single-ok", keys)
                if nightly:
                    self.assertIn("nightly-label:nightly-a.yml:single-bad", keys)
                    self.assertIn("nightly-output:nightly-a.yml:pick.other", keys)
                    self.assertNotIn("nightly-output:nightly-a.yml:pick.label", keys)



if __name__ == "__main__":
    unittest.main()
