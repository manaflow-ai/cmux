#!/usr/bin/env python3
"""Differential and single-pass verification for webviews_pr_shards.py --files-out."""
from __future__ import annotations

import contextlib
import io
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import webviews_affected as wa  # noqa: E402
import webviews_pr_shards as wps  # noqa: E402


class FakeGraph:
    def __init__(self, tests: set[str], importers: dict[str, set[str]]):
        self.tests = tests
        self.importers = importers


class FakeSelector:
    instances = 0

    def __init__(self, repo: Path):
        FakeSelector.instances += 1
        self.root = repo
        self.preload: set[str] = set()
        self.always: set[str] = set()
        self.text: dict[str, str] = {}
        self.graph = FakeGraph(
            tests={
                "webviews/src/a.test.ts",
                "webviews/src/b.test.ts",
                "webviews/src/c.test.ts",
            },
            importers={
                "webviews/src/a.ts": {"webviews/src/a.test.ts"},
                "webviews/src/b.ts": {"webviews/src/b.test.ts"},
            },
        )

    def select(self, files: list[str]) -> tuple[set[str] | None, str]:
        if any(f.endswith("package.json") for f in files):
            return None, "all"
        out = set()
        for f in files:
            if f in self.graph.tests:
                out.add(f)
            out |= self.graph.importers.get(f, set())
        return out, "selected"


class WebviewsPrShardsFilesOutTests(unittest.TestCase):
    def setUp(self) -> None:
        FakeSelector.instances = 0

    def _run_main(self, argv: list[str]) -> tuple[int, str, str]:
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = wps.main(argv)
        return rc, out.getvalue(), err.getvalue()

    def test_files_out_matches_files_of_and_avoids_second_selector_and_split(self) -> None:
        split_map = {
            1: {"webviews/src/a.test.ts"},
            2: {"webviews/src/b.test.ts"},
            3: {"webviews/src/c.test.ts"},
            4: set(),
        }
        split_calls: list[tuple] = []

        def fake_all_shard_files(repo, count, selected, shards=None):
            split_calls.append((count, selected, tuple(shards) if shards is not None else None))
            return {s: set(files) for s, files in split_map.items()}

        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            (td_path / "webviews" / "src").mkdir(parents=True)
            (td_path / "webviews" / "src" / "a.ts").write_text("export const a = 1;\n")
            (td_path / "webviews" / "src" / "b.ts").write_text("export const b = 2;\n")
            direct_out = td_path / "direct.json"
            files_out = td_path / "files.txt"
            changed = ["webviews/src/a.ts", "webviews/src/b.ts"]
            with mock.patch.object(wa, "Selector", FakeSelector), \
                 mock.patch.object(wa, "changed", return_value=changed), \
                 mock.patch.object(wps, "fast_why", return_value=""), \
                 mock.patch.object(wps, "all_shard_files", side_effect=fake_all_shard_files):
                rc, stdout, _ = self._run_main([
                    "--repo", str(td_path),
                    "--base", "HEAD^1",
                    "--head", "HEAD",
                    "--count", "4",
                    "--direct-out", str(direct_out),
                    "--files-out", str(files_out),
                ])
                self.assertEqual(rc, 0)
                # Single Selector construction and single all_shard_files pass!
                self.assertEqual(FakeSelector.instances, 1)
                self.assertEqual(len(split_calls), 1)
                matrix = json.loads(stdout)
                shards_arg = ",".join(str(e["shard"]) for e in matrix)
                single_pass_files = files_out.read_text()

                # Differential check against legacy two-pass --files-of
                rc2, two_pass_files, _ = self._run_main([
                    "--repo", str(td_path),
                    "--base", "HEAD^1",
                    "--head", "HEAD",
                    "--count", "4",
                    "--files-of", shards_arg,
                    "--direct-in", str(direct_out),
                ])
                self.assertEqual(rc2, 0)
                self.assertEqual(single_pass_files, two_pass_files)
                self.assertEqual(single_pass_files.splitlines(), ["src/a.test.ts", "src/b.test.ts"])

    def test_files_out_removed_when_all_shards_picked(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            files_out = td_path / "files.txt"
            files_out.write_text("stale.test.ts\n")
            with mock.patch.object(wa, "Selector", FakeSelector), \
                 mock.patch.object(wa, "changed", return_value=["webviews/package.json"]), \
                 mock.patch.object(wps, "full_to_batch", return_value=False):
                rc, stdout, _ = self._run_main([
                    "--repo", str(td_path),
                    "--base", "HEAD^1",
                    "--head", "HEAD",
                    "--count", "4",
                    "--files-out", str(files_out),
                ])
                self.assertEqual(rc, 0)
                self.assertEqual(len(json.loads(stdout)), 4)
                self.assertFalse(files_out.exists())


if __name__ == "__main__":
    unittest.main()
