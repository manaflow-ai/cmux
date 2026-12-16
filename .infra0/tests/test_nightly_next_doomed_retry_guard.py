#!/usr/bin/env python3
"""Unit tests for doomed-SHA retry preemption in scripts/ci/nightly_next_retry_guard.py."""
from __future__ import annotations

import importlib.util
from pathlib import Path
import subprocess
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
GUARD = ROOT / "scripts/ci/nightly_next_retry_guard.py"
spec = importlib.util.spec_from_file_location("retry_guard", GUARD)
guard = importlib.util.module_from_spec(spec)
spec.loader.exec_module(guard)

SHA = "a" * 40
TIP = "b" * 40


class DoomedRetryGuardTest(unittest.TestCase):
    def test_preempts_when_compile_check_failed_and_tip_moved(self) -> None:
        with patch("sys.argv", [str(GUARD), "owner/repo", SHA, "100", "--tip", TIP]),              patch.object(guard, "active_push", return_value=None),              patch.object(guard, "compile_check_failed", return_value=True):
            self.assertEqual(guard.main(), 0)

    def test_preempts_when_own_run_failed_deterministic_build_step_and_tip_moved(self) -> None:
        jobs = {"jobs": [{"name": "nightly-next-one", "conclusion": "failure", "steps": [
            {"name": "Build nightly app (Release)", "conclusion": "failure"},
        ]}]}
        with patch("sys.argv", [str(GUARD), "owner/repo", SHA, "100", "--tip", TIP]),              patch.object(guard, "active_push", return_value=None),              patch.object(guard, "compile_check_failed", return_value=False),              patch.object(guard, "api", return_value=jobs):
            self.assertEqual(guard.main(), 0)

    def test_retries_on_transient_notary_or_dmg_flake_even_when_tip_moved(self) -> None:
        jobs = {"jobs": [{"name": "nightly-next-one", "conclusion": "failure", "steps": [
            {"name": "Notarize app ticket through final DMG", "conclusion": "failure"},
        ]}]}
        with patch("sys.argv", [str(GUARD), "owner/repo", SHA, "100", "--tip", TIP]),              patch.object(guard, "active_push", return_value=None),              patch.object(guard, "compile_check_failed", return_value=False),              patch.object(guard, "api", return_value=jobs):
            self.assertEqual(guard.main(), 1)

    def test_retries_when_tip_has_not_moved_or_is_omitted(self) -> None:
        for argv in ([str(GUARD), "owner/repo", SHA, "100"], [str(GUARD), "owner/repo", SHA, "100", "--tip", SHA]):
            with self.subTest(argv=argv),                  patch("sys.argv", argv),                  patch.object(guard, "active_push", return_value=None),                  patch.object(guard, "compile_check_failed", return_value=True):
                self.assertEqual(guard.main(), 1)

    def test_api_timeout_fails_open_and_allows_retry(self) -> None:
        with patch("sys.argv", [str(GUARD), "owner/repo", SHA, "100", "--tip", TIP]),              patch.object(guard, "active_push", side_effect=subprocess.TimeoutExpired("gh", 5)),              patch.object(guard, "compile_check_failed", return_value=False),              patch.object(guard, "api", side_effect=subprocess.TimeoutExpired("gh", 5)):
            self.assertEqual(guard.main(), 1)


if __name__ == "__main__":
    unittest.main()
