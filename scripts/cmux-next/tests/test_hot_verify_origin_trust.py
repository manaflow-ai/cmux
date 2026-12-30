#!/usr/bin/env python3
"""Unit tests for hot-verify origin trust across PR merges, pushes, and force-pushes during flow-before."""
from __future__ import annotations

import importlib.util
import json
import subprocess
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]
HV_PATH = ROOT / "scripts/cmux-next/hot-verify.py"

spec = importlib.util.spec_from_file_location("hot_verify_origin_trust_mod", HV_PATH)
assert spec is not None and spec.loader is not None
hv = importlib.util.module_from_spec(spec)
spec.loader.exec_module(hv)


class HotVerifyOriginTrustTest(unittest.TestCase):
    HEAD = "a" * 40
    NEW_HEAD = "b" * 40

    def _side(self):
        side = mock.Mock(env=lambda: {}, state=lambda: {})
        side.name = "side"
        return side

    def test_merged_pr_branch_deleted_succeeds_via_gh_pr_metadata(self) -> None:
        """PR merged & branch deleted during flow-before: ls-remote succeeds without HEAD, gh confirms same-repo."""
        planned = {"head": self.HEAD, "pr": 90950}

        def fake_run(argv, **_kw):
            if "for-each-ref" in argv:
                return subprocess.CompletedProcess(argv, 0, "", "")
            if "ls-remote" in argv:
                return subprocess.CompletedProcess(argv, 0, f"{self.NEW_HEAD}\trefs/heads/feat-cmux-next\n", "")
            if argv[0] == "gh":
                payload = {"isCrossRepository": False, "headRefOid": self.HEAD, "commits": [{"oid": self.HEAD}]}
                return subprocess.CompletedProcess(argv, 0, json.dumps(payload), "")
            return subprocess.CompletedProcess(argv, 0, "", "")

        with mock.patch.object(hv, "published_web_key", return_value=None), \
                mock.patch.object(hv.shutil, "which", return_value="/usr/bin/tool"), \
                mock.patch.object(hv, "base_tip", return_value="origin/feat-cmux-next"), \
                mock.patch.object(hv, "web_checkout", return_value=Path("/tree")), \
                mock.patch.object(hv, "free_port", return_value=1), \
                mock.patch.object(hv.subprocess, "run", side_effect=fake_run):
            done = hv.apply_web(Path("/nonexistent"), planned, None, self._side(), Path("/nonexistent"))
        self.assertEqual(done["how"], "dev server")

    def test_followup_push_during_flow_before_succeeds_via_pr_commits(self) -> None:
        """Same-repo PR received a new commit during flow-before: headRefOid moved, HEAD still in PR commits."""
        planned = {"head": self.HEAD, "pr": 90951}

        def fake_run(argv, **_kw):
            if "for-each-ref" in argv:
                return subprocess.CompletedProcess(argv, 0, "", "")
            if "ls-remote" in argv:
                return subprocess.CompletedProcess(argv, 0, f"{self.NEW_HEAD}\trefs/heads/lane/foo\n", "")
            if argv[0] == "gh":
                payload = {
                    "isCrossRepository": False,
                    "headRefOid": self.NEW_HEAD,
                    "commits": [{"oid": self.HEAD}, {"oid": self.NEW_HEAD}],
                }
                return subprocess.CompletedProcess(argv, 0, json.dumps(payload), "")
            return subprocess.CompletedProcess(argv, 0, "", "")

        with mock.patch.object(hv, "published_web_key", return_value=None), \
                mock.patch.object(hv.shutil, "which", return_value="/usr/bin/tool"), \
                mock.patch.object(hv, "base_tip", return_value="origin/feat-cmux-next"), \
                mock.patch.object(hv, "web_checkout", return_value=Path("/tree")), \
                mock.patch.object(hv, "free_port", return_value=1), \
                mock.patch.object(hv.subprocess, "run", side_effect=fake_run):
            done = hv.apply_web(Path("/nonexistent"), planned, None, self._side(), Path("/nonexistent"))
        self.assertEqual(done["how"], "dev server")

    def test_fork_pr_is_still_rejected(self) -> None:
        """Cross-repository (fork) PR must still raise LookError even if headRefOid matches."""
        planned = {"head": self.HEAD, "pr": 90952}

        def fake_run(argv, **_kw):
            if "for-each-ref" in argv:
                return subprocess.CompletedProcess(argv, 0, "", "")
            if "ls-remote" in argv:
                return subprocess.CompletedProcess(argv, 0, f"{self.NEW_HEAD}\trefs/heads/feat-cmux-next\n", "")
            if argv[0] == "gh":
                payload = {"isCrossRepository": True, "headRefOid": self.HEAD, "commits": [{"oid": self.HEAD}]}
                return subprocess.CompletedProcess(argv, 0, json.dumps(payload), "")
            if "merge-base" in argv:
                return subprocess.CompletedProcess(argv, 1, "", "")
            return subprocess.CompletedProcess(argv, 0, "", "")

        with mock.patch.object(hv, "published_web_key", return_value=None), \
                mock.patch.object(hv.shutil, "which", return_value="/usr/bin/tool"), \
                mock.patch.object(hv, "base_tip", return_value="origin/feat-cmux-next"), \
                mock.patch.object(hv, "web_checkout") as web_checkout, \
                mock.patch.object(hv.subprocess, "run", side_effect=fake_run):
            with self.assertRaisesRegex(hv.LookError, "is on no branch of origin"):
                hv.apply_web(Path("/nonexistent"), planned, None, self._side(), Path("/nonexistent"))
        web_checkout.assert_not_called()

    def test_squash_landed_refreshes_stale_origin_base_when_gh_unavailable(self) -> None:
        """PR squash-merged during flow-before and gh unavailable: squash_landed fetches fresh base tip."""
        planned = {"head": self.HEAD, "pr": 90953}
        seen_fetch = []

        def fake_run(argv, **_kw):
            if "for-each-ref" in argv:
                return subprocess.CompletedProcess(argv, 0, "", "")
            if "ls-remote" in argv:
                return subprocess.CompletedProcess(argv, 0, "", "")
            if "merge-base" in argv:
                return subprocess.CompletedProcess(argv, 1, "", "")
            if "fetch" in argv:
                seen_fetch.append(argv)
                return subprocess.CompletedProcess(argv, 0, "", "")
            if "log" in argv:
                if "FETCH_HEAD" in argv:
                    return subprocess.CompletedProcess(argv, 0, "Land PR during capture (#90953)\n", "")
                return subprocess.CompletedProcess(argv, 0, "", "")
            return subprocess.CompletedProcess(argv, 0, "", "")

        with mock.patch.object(hv, "published_web_key", return_value=None), \
                mock.patch.object(hv.shutil, "which", side_effect=lambda cmd: "/bin/bun" if cmd == "bun" else None), \
                mock.patch.object(hv, "base_tip", return_value="origin/feat-cmux-next"), \
                mock.patch.object(hv, "web_checkout", return_value=Path("/tree")), \
                mock.patch.object(hv, "free_port", return_value=1), \
                mock.patch.object(hv.subprocess, "run", side_effect=fake_run):
            done = hv.apply_web(Path("/nonexistent"), planned, None, self._side(), Path("/nonexistent"))
        self.assertEqual(done["how"], "dev server")
        self.assertEqual(len(seen_fetch), 1)

    def test_origin_verified_captured_before_flow_before_survives_force_push(self) -> None:
        """When origin_verified was recorded at look start, force-pushing during flow-before still trusts HEAD."""
        planned = {"head": self.HEAD, "pr": 90954, "origin_verified": True}

        def fake_run(argv, **_kw):
            if "ls-remote" in argv or argv[0] == "gh":
                raise AssertionError(f"should not re-query origin when already verified: {argv}")
            return subprocess.CompletedProcess(argv, 0, "", "")

        with mock.patch.object(hv, "published_web_key", return_value=None), \
                mock.patch.object(hv.shutil, "which", return_value="/bin/bun"), \
                mock.patch.object(hv, "web_checkout", return_value=Path("/tree")), \
                mock.patch.object(hv, "free_port", return_value=1), \
                mock.patch.object(hv.subprocess, "run", side_effect=fake_run):
            done = hv.apply_web(Path("/nonexistent"), planned, None, self._side(), Path("/nonexistent"))
        self.assertEqual(done["how"], "dev server")


if __name__ == "__main__":
    unittest.main()
