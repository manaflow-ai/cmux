#!/usr/bin/env python3
"""ios_verify tries a gh call that got HTTP 401 once more on the job's token: a pool token expires an hour after its
mint, and a long verify run's last `gh pr view` lost the proof to it (job 141654347767, 2026-11-30)."""
from __future__ import annotations

import os
import subprocess
import sys
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import ios_verify  # noqa: E402


def fake_run(seen: list):
    def run(cmd, **kw):
        token = (kw.get("env") or os.environ).get("GH_TOKEN")
        seen.append(token)
        if token == "job":
            return subprocess.CompletedProcess(cmd, 0, '{"ok": 1}', "")
        return subprocess.CompletedProcess(cmd, 1, "", "HTTP 401: Bad credentials (https://api.github.com/graphql)")
    return run


class TokenExpiryTest(unittest.TestCase):
    def test_401_retried_on_job_token(self) -> None:
        seen: list = []
        with mock.patch.dict(os.environ, {"GH_TOKEN": "pool", "IOS_VERIFY_GH_FALLBACK_TOKEN": "job"}), \
                mock.patch.object(ios_verify.subprocess, "run", fake_run(seen)):
            self.assertEqual(ios_verify.gh_json("pr", "view", "5"), {"ok": 1})
        self.assertEqual(seen, ["pool", "job"])

    def test_no_fallback_still_fails(self) -> None:
        seen: list = []
        env = {"GH_TOKEN": "pool"}
        with mock.patch.dict(os.environ, env), mock.patch.object(ios_verify.subprocess, "run", fake_run(seen)):
            os.environ.pop("IOS_VERIFY_GH_FALLBACK_TOKEN", None)
            with self.assertRaises(SystemExit) as e:
                ios_verify.gh_json("pr", "view", "5")
        self.assertIn("401", str(e.exception))
        self.assertEqual(seen, ["pool"])

    def test_fallback_scrubbed_from_head_scripts(self) -> None:
        self.assertIn("IOS_VERIFY_GH_FALLBACK_TOKEN", ios_verify.SCRUBBED)


if __name__ == "__main__":
    unittest.main()
