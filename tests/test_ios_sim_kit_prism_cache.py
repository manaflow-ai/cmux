#!/usr/bin/env python3
"""Unit tests for CmuxMobileKit repo-fixture closure keying in reuse_package_results.py
and prismd L1 AC wiring + deduped xcresulttool parsing in cmux-next-ios-sim.sh (Wave 38)."""
from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

CI = Path(__file__).resolve().parents[1] / "scripts" / "ci"
SIM = CI / "cmux-next-ios-sim.sh"
sys.path.insert(0, str(CI))
import reuse_package_results as rpr  # noqa: E402


def _git(repo: Path, *args: str) -> str:
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        capture_output=True,
        text=True,
        check=True,
    ).stdout.strip()


def _commit(repo: Path, msg: str) -> str:
    _git(repo, "add", "-A")
    _git(repo, "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", msg)
    return _git(repo, "rev-parse", "HEAD")


class IosSimKitPrismCacheTests(unittest.TestCase):
    def setUp(self) -> None:
        git_env = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
        git_env.start()
        self.addCleanup(git_env.stop)

    def test_mobile_kit_closure_tracks_ios_sim_repo_fixtures(self) -> None:
        with tempfile.TemporaryDirectory(dir="/tmp", prefix="ios-kit-fx-") as td:
            repo = Path(td) / "repo"
            (repo / "cmux-next-ios" / "CmuxMobileKit" / "Sources" / "Kit").mkdir(parents=True)
            (repo / "scripts" / "ci").mkdir(parents=True)
            (repo / "schemas" / "deeplinks").mkdir(parents=True)
            (repo / "docs").mkdir(parents=True)

            (repo / "cmux-next-ios" / "CmuxMobileKit" / "Package.swift").write_text(
                'let package = Package(name: "CmuxMobileKit")\n', encoding="utf-8"
            )
            (repo / "cmux-next-ios" / "CmuxMobileKit" / "Sources" / "Kit" / "k.swift").write_text(
                "let k = 1\n", encoding="utf-8"
            )
            (repo / "scripts" / "ci" / "ios-sim-repo-fixtures.txt").write_text(
                "# fixture list\nschemas/deeplinks/agent-link.json\n", encoding="utf-8"
            )
            (repo / "schemas" / "deeplinks" / "agent-link.json").write_text('{"v":1}\n', encoding="utf-8")
            (repo / "docs" / "note.md").write_text("v1\n", encoding="utf-8")
            _git(repo, "init", "-q")
            _commit(repo, "init")

            k1 = rpr._local_swiftpm_closure_key(repo, "cmux-next-ios/CmuxMobileKit")
            self.assertIsNotNone(k1)

            # Unrelated docs/ edit preserves closure key.
            (repo / "docs" / "note.md").write_text("v2\n", encoding="utf-8")
            _commit(repo, "docs")
            self.assertEqual(rpr._local_swiftpm_closure_key(repo, "cmux-next-ios/CmuxMobileKit"), k1)

            # Editing a fixture named in ios-sim-repo-fixtures.txt MUST invalidate the key!
            (repo / "schemas" / "deeplinks" / "agent-link.json").write_text('{"v":2}\n', encoding="utf-8")
            _commit(repo, "edit fixture")
            k2 = rpr._local_swiftpm_closure_key(repo, "cmux-next-ios/CmuxMobileKit")
            self.assertIsNotNone(k2)
            self.assertNotEqual(k2, k1)

    def test_ios_sim_kit_section_probes_prismd_records_after_filter_and_avoids_duplicate_xcresulttool(self) -> None:
        src = SIM.read_text(encoding="utf-8")
        kit_start = src.index("# --- Tests ---")
        kit_end = src.index("# --- UI test profile", kit_start)
        body = src[kit_start:kit_end]

        probe_pos = body.index("--package cmux-next-ios/CmuxMobileKit")
        sim_create_pos = body.index('test_udid="$(CMUX_CI_SIM_WARM_OK=1 sim_create')
        filter_pos = body.index("ios_sim_test_filter.py")
        record_pos = body.index('--suite-record "$kit_prism_filter"')
        self.assertLess(probe_pos, sim_create_pos)
        self.assertLess(filter_pos, record_pos)
        # Duplicate direct xcrun xcresulttool calls on kit.xcresult were removed in favor of keep_test_logs.
        self.assertNotIn("xcrun xcresulttool", body)
        self.assertIn('keep_test_logs "$work/test.log" "$work/kit.xcresult" kit', body)
        self.assertIn('counts="$(cat "$out/kit-tests-counts.txt"', body)


if __name__ == "__main__":
    unittest.main()
