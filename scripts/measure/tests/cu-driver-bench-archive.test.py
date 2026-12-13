#!/usr/bin/env python3
"""cu-driver-bench.sh copies the A/B into the guest with `git archive "$rev" PATHS`, and git archive
refuses a pathspec the rev lacks. #37003 removed scripts/build-cmux-cua.sh and skills/cmux-cua while
the script still named them, so every suite past the probe exited 4 ("could not copy the A/B into the
guest"). The paths it always sends must exist in the tree; any other path goes through the
existence-checked loop, never straight onto the git archive line.
"""
from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path
# tests/git_fixture_env.py, loaded by path (`python3 -I` puts no script folder on sys.path): it drops inherited
# GIT_DIR / GIT_INDEX_FILE / GIT_CONFIG redirects and turns off git's background maintenance in temp repos.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), '..', '..', '..', 'tests', "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / "scripts/measure/cu-driver-bench.sh"


class CuDriverBenchArchivePaths(unittest.TestCase):
    def setUp(self) -> None:
        self.text = SCRIPT.read_text(encoding="utf-8")

    def test_always_sent_paths_exist(self) -> None:
        m = re.search(r"^archive_paths=\(([^)]*)\)", self.text, re.M)
        self.assertIsNotNone(m, "cu-driver-bench.sh no longer builds archive_paths")
        paths = m.group(1).split()
        self.assertTrue(paths)
        for p in paths:
            self.assertTrue((ROOT / p).exists(), f"cu-driver-bench.sh always archives {p}, which is gone")

    def test_archive_line_names_no_literal_path(self) -> None:
        lines = [l for l in self.text.splitlines() if re.search(r'git archive (-o "\$ab_tar" )?"\$rev"', l)]
        self.assertTrue(lines, "no git archive line found")
        for line in lines:
            args = line.split('"$rev"', 1)[1].split("|", 1)[0].split("2>", 1)[0].split()
            self.assertEqual(args, ['"${archive_paths[@]}"'], f"literal paths on the archive line: {line.strip()}")

    def test_falls_back_to_the_working_tree_when_git_archive_fails(self) -> None:
        # Step 59151033ab92 (2026-11-29): git archive died on a blob its promisor bundle could no longer serve.
        self.assertIn('git ls-files -z -- "${archive_paths[@]}" | tar -c -f "$ab_tar" --null -T -', self.text)
        self.assertIn("<\"$ab_tar\" || { finish \"could not copy the A/B into the guest\"", self.text)

    def test_fallback_tars_tracked_files_from_disk(self) -> None:
        import subprocess
        import tarfile
        import tempfile
        with tempfile.TemporaryDirectory() as d:
            run = lambda *a: subprocess.run(a, cwd=d, check=True, capture_output=True)  # noqa: E731
            run("git", "init", "-q")
            Path(d, "a").mkdir()
            Path(d, "a/one.txt").write_text("1")
            Path(d, "a/stray.txt").write_text("untracked")
            run("git", "add", "a/one.txt")
            out = Path(d, "ab.tar")
            subprocess.run(["bash", "-c", 'git ls-files -z -- a | tar -c -f "$0" --null -T -', str(out)],
                           cwd=d, check=True)
            with tarfile.open(out) as t:
                self.assertEqual(t.getnames(), ["a/one.txt"])


if __name__ == "__main__":
    sys.exit(unittest.main())
