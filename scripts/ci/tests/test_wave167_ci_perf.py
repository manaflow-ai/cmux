#!/usr/bin/env python3
"""Wave 167 CI performance verification tests.

Covers:
1. package_interface_fingerprint: parallel base + head Swift interface builds.
2. fleet_replay_gate: parallel base/head compare() and streaming git-archive->tar pipe.
"""
from __future__ import annotations

import io
import os
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

CI_DIR = Path(__file__).resolve().parents[1]
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))

import fleet_replay_gate  # noqa: E402
import package_interface_fingerprint as pif  # noqa: E402


class Wave167CiPerfTests(unittest.TestCase):
    def test_package_interface_fingerprint_builds_base_and_head_concurrently(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pkg = root / "Packages/Core/DemoPkg"
            (pkg / "Sources/DemoPkg").mkdir(parents=True)
            (pkg / "Package.swift").write_text("// swift-tools-version: 6.0\n", encoding="utf-8")
            work = root / "work"
            work.mkdir()
            base_copy = work / "base-src/Packages/Core/DemoPkg"
            base_copy.mkdir(parents=True)
            (base_copy / "Package.swift").write_text("// swift-tools-version: 6.0\n", encoding="utf-8")

            barrier = threading.Barrier(2, timeout=5.0)

            def fake_build(package: Path, modules: tuple[str, ...], scratch: Path) -> str:
                barrier.wait()
                return f"public struct Demo {{}} // {modules}"

            with mock.patch.dict(pif.ALLOWLIST, {"DemoPkg": ("DemoPkg",)}, clear=True), \
                    mock.patch.object(pif, "extract_base", return_value=base_copy):
                receipt = pif.fingerprint(
                    root,
                    "HEAD^1",
                    ["Packages/Core/DemoPkg/Sources/DemoPkg/A.swift"],
                    work,
                    build=fake_build,
                )

            self.assertEqual(receipt["class"], "interface_equivalent")
            self.assertTrue(receipt["would_skip_app_compile"])
            self.assertEqual(receipt["packages"]["DemoPkg"]["interface"], "equivalent")

    def test_fleet_replay_gate_compare_runs_base_and_head_sides_concurrently(self) -> None:
        barrier = threading.Barrier(2, timeout=5.0)
        sample = {
            "wait_p95_s": 400,
            "idle_while_queued_core_h": 4.0,
            "never_started": 1,
        }

        def fake_run_side(ref: str, cwd: Path) -> dict:
            barrier.wait()
            return dict(sample)

        buf = io.StringIO()
        with mock.patch.object(fleet_replay_gate, "run_side", side_effect=fake_run_side), \
                mock.patch("sys.stdout", buf):
            rc = fleet_replay_gate.compare("base-sha", "head-sha", Path("."))

        self.assertEqual(rc, 0)
        self.assertIn("PASS: no regression past the fleet-replay bounds", buf.getvalue())

    def test_fleet_replay_gate_archive_tree_streams_git_archive_to_tar(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            dest = Path(tmp) / "dest"
            (repo / "cmux/scripts/ci").mkdir(parents=True)
            (repo / "cmux/scripts/ci/sentinel.txt").write_text("streamed-ok\n", encoding="utf-8")
            env = {
                **os.environ,
                "GIT_AUTHOR_NAME": "t",
                "GIT_AUTHOR_EMAIL": "t@t",
                "GIT_COMMITTER_NAME": "t",
                "GIT_COMMITTER_EMAIL": "t@t",
                "GIT_CONFIG_GLOBAL": os.devnull,
                "GIT_CONFIG_NOSYSTEM": "1",
            }
            subprocess.run(["git", "-C", str(repo), "init", "-q"], check=True, env=env)
            subprocess.run(["git", "-C", str(repo), "add", "."], check=True, env=env)
            subprocess.run(["git", "-C", str(repo), "commit", "-qm", "init"], check=True, env=env)

            prev_cwd = os.getcwd()
            try:
                os.chdir(repo)
                fleet_replay_gate.archive_tree("HEAD", dest)
            finally:
                os.chdir(prev_cwd)

            self.assertEqual(
                (dest / "cmux/scripts/ci/sentinel.txt").read_text(encoding="utf-8"),
                "streamed-ok\n",
            )


if __name__ == "__main__":
    unittest.main()
