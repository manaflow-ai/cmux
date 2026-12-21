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

    def test_workflow_only_skips_graph_but_keeps_sample_and_comment_rules(self) -> None:
        workflow = ".github/workflows/ci-web.yml"
        head = "a" * 40
        with mock.patch.object(wa, "Selector", FakeSelector), \
             mock.patch.object(wa, "changed", return_value=[workflow]), \
             mock.patch.object(wps.subprocess, "run", return_value=mock.Mock(stdout=head)), \
             mock.patch.object(wps, "git_show", side_effect=["x: 1", "x: 2", "x: 1", "# note\nx: 1"]):
            ctx = {}
            cls, shards, _, direct = wps.classify(ROOT, "base", head, 24, ctx)
            self.assertEqual((cls, shards, direct), ("sampled", sorted({1, *wps.sampled_shards(head, 24)}), {1: []}))
            self.assertTrue(ctx["has_selected"])
            self.assertIsNone(ctx["selected"])  # --files-out uses the full split of each selected shard.
            self.assertEqual(wps.classify(ROOT, "base", head, 24)[:2], ("fast", [1]))
            self.assertEqual(FakeSelector.instances, 0)

    def test_slow_parent_blob_cannot_prove_a_comment_only_change(self) -> None:
        with mock.patch.object(wps.subprocess, "run", side_effect=wps.subprocess.TimeoutExpired("git", 10)) as run:
            self.assertIsNone(wps.git_show(ROOT, "base", ".github/workflows/ci-web.yml"))
            self.assertLess(run.call_args.kwargs["timeout"], 150)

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

    def test_sampled_wide_overflow_distributes_touched_tests_across_extra_shards(self) -> None:
        """A wide/batched PR (e.g. preload.ts + gallery helper touching 676 tests) must not stuff >FOLD_MAX tests into shard 1."""
        head = "b" * 40
        count = 24
        sample = wps.sampled_shards(head, count)
        # 24 shards * 28 tests = 672 tests total (28 in shard 1, 56 in 2 sampled shards, 588 outside).
        split_map: dict[int, set[str]] = {
            s: {f"webviews/src/gallery/t{s:02d}_{i:02d}.test.ts" for i in range(28)}
            for s in range(1, count + 1)
        }
        all_tests = {t for files in split_map.values() for t in files}

        class WideOverflowSelector(FakeSelector):
            def __init__(self, repo: Path):
                super().__init__(repo)
                self.graph = FakeGraph(
                    tests=all_tests,
                    importers={"webviews/src/galleryFrame.ts": all_tests},
                )

        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            (td_path / "webviews" / "src").mkdir(parents=True)
            (td_path / "webviews" / "test").mkdir(parents=True)
            (td_path / "webviews" / "test" / "preload.ts").write_text("// preload\n")
            (td_path / "webviews" / "src" / "galleryFrame.ts").write_text("export const frame = 1;\n")
            with mock.patch.object(wa, "Selector", WideOverflowSelector), \
                 mock.patch.object(wa, "changed", return_value=["webviews/test/preload.ts", "webviews/src/galleryFrame.ts"]), \
                 mock.patch.object(wps, "full_to_batch", return_value=True), \
                 mock.patch.object(wps, "fast_why", return_value=""), \
                 mock.patch.object(wps.subprocess, "run", return_value=mock.Mock(stdout=head)), \
                 mock.patch.object(wps, "all_shard_files", return_value={s: set(f) for s, f in split_map.items()}):
                cls, shards, why, own = wps.classify(td_path, "HEAD^1", head, count)

        self.assertEqual(cls, "sampled")
        # Shard 1 only runs its own 28 touched tests (never stuffed with the 588 outside tests).
        self.assertEqual(len(own[1]), 28)
        # Sampled shards run their full split (absent from `own`), and extra shards each hold <= FOLD_MAX tests.
        for s in sample:
            self.assertIn(s, shards)
            self.assertNotIn(s, own)
        extra = [s for s in shards if s != 1 and s not in sample]
        self.assertEqual(len(extra), (588 + wps.FOLD_MAX - 1) // wps.FOLD_MAX)
        for s in extra:
            self.assertIn(s, own)
            self.assertLessEqual(len(own[s]), wps.FOLD_MAX)
            self.assertGreater(len(own[s]), 0)
        # Every touched test in non-sampled shards + shard 1 is covered exactly once.
        covered = set(own[1])
        for s in extra:
            self.assertTrue(covered.isdisjoint(own[s]))
            covered |= set(own[s])
        expected_covered = {
            t.removeprefix(wa.WEB) for s, files in split_map.items() if s not in sample for t in files
        }
        self.assertEqual(covered, expected_covered)
        self.assertIn(f"{len(extra)} extra shards", why)

    def test_sampled_small_hits_stay_folded_into_shard1_and_pick_overflow_spreads(self) -> None:
        head = "c" * 40
        count = 12
        sample = wps.sampled_shards(head, count)
        needed = [s for s in range(2, count + 1) if s not in sample]
        # 1) <= FOLD_MAX outside tests stay folded into shard 1 (exact legacy behavior).
        small_split = {s: set() for s in range(1, count + 1)}
        small_split[needed[0]] = {"webviews/src/x.test.ts", "webviews/src/y.test.ts"}

        class SmallSelector(FakeSelector):
            def __init__(self, repo: Path):
                super().__init__(repo)
                self.graph = FakeGraph(
                    tests=small_split[needed[0]],
                    importers={"webviews/src/x.ts": small_split[needed[0]]},
                )

        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            (td_path / "webviews" / "src").mkdir(parents=True)
            (td_path / "webviews" / "src" / "x.ts").write_text("export const x = 1;\n")
            (td_path / "webviews" / "src" / "big.ts").write_text("export const big = 1;\n")

            with mock.patch.object(wa, "Selector", SmallSelector), \
                 mock.patch.object(wa, "changed", return_value=[".github/workflows/ci-web.yml", "webviews/src/x.ts"]), \
                 mock.patch.object(wps.subprocess, "run", return_value=mock.Mock(stdout=head)), \
                 mock.patch.object(wps, "all_shard_files", return_value={s: set(f) for s, f in small_split.items()}):
                shards, why, own = wps.pick(td_path, "HEAD^1", head, count)
            self.assertEqual(shards, sorted({1, *sample}))
            self.assertEqual(own, {1: ["src/x.test.ts", "src/y.test.ts"]})
            self.assertIn("2 touched tests in shard 1", why)

            # 2) > FOLD_MAX outside tests in pick() spread across extra shards without overloading shard 1.
            big_split = {s: {f"webviews/src/t{s}_{i:02d}.test.ts" for i in range(10)} for s in range(1, count + 1)}
            all_big = {t for files in big_split.values() for t in files}

            class BigSelector(FakeSelector):
                def __init__(self, repo: Path):
                    super().__init__(repo)
                    self.graph = FakeGraph(tests=all_big, importers={"webviews/src/big.ts": all_big})

            with mock.patch.object(wa, "Selector", BigSelector), \
                 mock.patch.object(wa, "changed", return_value=[".github/workflows/ci-web.yml", "webviews/src/big.ts"]), \
                 mock.patch.object(wps.subprocess, "run", return_value=mock.Mock(stdout=head)), \
                 mock.patch.object(wps, "all_shard_files", return_value={s: set(f) for s, f in big_split.items()}):
                shards2, _, own2 = wps.pick(td_path, "HEAD^1", head, count)
            self.assertEqual(len(own2[1]), 10)
            extra2 = [s for s in shards2 if s != 1 and s not in sample]
            # 9 needed shards * 10 tests = 90 outside tests -> ceil(90/40) = 3 extra shards.
            self.assertEqual(len(extra2), 3)
            for s in extra2:
                self.assertLessEqual(len(own2[s]), wps.FOLD_MAX)


    def test_large_or_slow_touched_sets_balance_across_multiple_shards_by_duration(self) -> None:
        outside = [f"test/unit-{i:02d}.test.tsx" for i in range(76)] + [
            "test/slow-browser-a.test.ts",
            "test/slow-browser-b.test.ts",
            "test/slow-browser-c.test.ts",
            "test/slow-browser-d.test.ts",
        ]
        durations = {f: 1.5 for f in outside}
        durations["test/slow-browser-a.test.ts"] = 276.0
        durations["test/slow-browser-b.test.ts"] = 120.0
        durations["test/slow-browser-c.test.ts"] = 54.0
        durations["test/slow-browser-d.test.ts"] = 39.0
        hits = {2: {"webviews/test/slow-browser-a.test.ts"}, 5: {"webviews/test/slow-browser-b.test.ts"},
                9: {"webviews/test/slow-browser-c.test.ts"}}
        self.assertFalse(wps.should_fold(outside, durations))
        chosen, packed = wps.split_outside(outside, hits, count=24, durations=durations)
        self.assertEqual(len(chosen), 4)
        self.assertEqual(sorted(f for files in packed.values() for f in files), sorted(outside))
        owner = {f: s for s, files in packed.items() for f in files}
        self.assertNotEqual(owner["test/slow-browser-a.test.ts"], owner["test/slow-browser-b.test.ts"])
        self.assertFalse(wps.should_fold(["test/slow-browser-a.test.ts", "test/slow-browser-b.test.ts"], durations))
        self.assertTrue(wps.should_fold(["test/unit-00.test.tsx", "test/unit-01.test.tsx"], durations))

    def test_base_red_files_skips_base_flaky_files(self) -> None:
        import json, subprocess, sys
        script = Path(__file__).resolve().parents[1] / "scripts" / "ci" / "webviews_test_history.py"
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            head = td_path / "head.json"
            head.write_text(json.dumps({"test/a.test.ts > flaky": False, "test/new.test.ts > x": False}))
            flaky = td_path / "base-flaky"
            flaky.write_text("test/a.test.ts > flaky\n")
            done = subprocess.run(
                [sys.executable, str(script), "base-red-files", "", "--names", str(head), "--flaky", str(flaky)],
                check=True, capture_output=True, text=True,
            )
            self.assertEqual(done.stdout, "test/a.test.ts\n")

if __name__ == "__main__":
    unittest.main()
