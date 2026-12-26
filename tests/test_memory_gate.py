#!/usr/bin/env python3
"""memory_gate.py's verdict and memory_bisect.py's search, on canned harness lines (no build, no daemons)."""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
sys.path.insert(0, os.path.join(ROOT, "scripts", "measure"))
import memory_bisect  # noqa: E402
import memory_gate  # noqa: E402
import memory_item_nightly as nightly  # noqa: E402


def row(arm: str, i: int, value: float, name: str = "infinite_items.n100.mb_per_item") -> str:
    return f"{arm} r{i} PERF_ROW " + json.dumps({"name": name, "p50": value, "p95": value, "unit": "MB", "floor": 0.1})


def log(before, after) -> list[str]:
    lines = ["INFINITE-AB before=abc after=def repeat=3 counts=100 days=1", "BEFORE r1 INFINITE n=100 rss_mb=40"]
    for i, (b, a) in enumerate(zip(before, after), 1):
        lines += [row("BEFORE", i, b), row("AFTER", i, a)]
    return lines


class Verdict(unittest.TestCase):
    def state(self, before, after, **kw):
        rows = memory_gate.parse(log(before, after))
        return memory_gate.verdict(rows, memory_gate.DEFAULT_METRICS, kw.get("tolerance", 0.10), kw.get("floor", 0.05))

    def test_same_build_is_flat(self):
        self.assertEqual(self.state([0.40, 0.42, 0.41], [0.41, 0.43, 0.40])[0], "flat")

    def test_a_real_growth_is_flagged(self):
        state, judged = self.state([0.40, 0.42, 0.41], [0.55, 0.56, 0.54])
        self.assertEqual(state, "grew")
        self.assertAlmostEqual(judged["infinite_items.n100.mb_per_item"]["delta"], 0.14, places=3)

    def test_growth_inside_the_before_spread_is_noise(self):
        # The after median beats the before median by 20 %, but one before sample was as high: no verdict.
        self.assertEqual(self.state([0.40, 0.41, 0.52], [0.49, 0.50, 0.51])[0], "flat")

    def test_growth_under_the_floor_is_flat(self):
        self.assertEqual(self.state([0.10, 0.10, 0.10], [0.13, 0.13, 0.13])[0], "flat")

    def test_a_shrink_is_flat(self):
        self.assertEqual(self.state([0.40, 0.42, 0.41], [0.20, 0.21, 0.22])[0], "flat")

    def test_no_rows_is_no_data(self):
        self.assertEqual(memory_gate.verdict(memory_gate.parse(["noise", "BEFORE r1 PERF_ROW {bad"]),
                                             memory_gate.DEFAULT_METRICS, 0.1, 0.05)[0], "no-data")

    def test_cli_exit_codes(self):
        import tempfile
        for after, code in (([0.41, 0.42, 0.40], 0), ([0.60, 0.61, 0.62], 1)):
            with tempfile.NamedTemporaryFile("w", suffix=".log", delete=False) as fh:
                fh.write("\n".join(log([0.40, 0.42, 0.41], after)) + "\n")
            try:
                self.assertEqual(memory_gate.main(["verdict", fh.name, "--markdown"]), code)
            finally:
                os.unlink(fh.name)


class Bisect(unittest.TestCase):
    shas = [f"{i:040x}" for i in range(1, 12)]

    def run_bisect(self, first_bad: int, skip=()):
        probes = []

        def is_bad(sha):
            probes.append(sha)
            i = self.shas.index(sha)
            return None if i in skip else i >= first_bad
        return memory_bisect.bisect(self.shas, is_bad, log=lambda s: None), probes

    def test_finds_each_first_bad(self):
        for first in range(len(self.shas)):
            found, probes = self.run_bisect(first)
            self.assertEqual(found, self.shas[first])
            self.assertLessEqual(len(probes), 5)

    def test_clean_range_names_none(self):
        found, probes = memory_bisect.bisect(self.shas, lambda s: False, log=lambda s: None), None
        self.assertIsNone(found)

    def test_skipped_commit_is_stepped_over(self):
        found, probes = self.run_bisect(6, skip={5})
        self.assertEqual(found, self.shas[6])

    def test_judge_reads_interleaved_runs(self):
        values = {"good": 0.40, "probe": 0.60}

        def measure(bindir):
            return ["INFINITE n=100", "PERF_ROW " + json.dumps({"name": "infinite_items.n100.mb_per_item",
                                                                  "p50": values[bindir]})]
        args = types.SimpleNamespace(repeat=3, metric="infinite_items.n100.mb_per_item", tolerance=0.1,
                                     floor_mb=0.05, direction="grew")
        build = {"G": "good", "P": "probe", "S": None}.get
        is_bad = memory_bisect.make_judge(build, measure, "G", args, log=lambda s: None)
        self.assertTrue(is_bad("P"))
        self.assertIsNone(is_bad("S"))
        values["probe"] = 0.41
        self.assertFalse(is_bad("P"))
        args.direction = "shrank"
        values["probe"] = 0.20
        self.assertTrue(is_bad("P"))


class Gate(unittest.TestCase):
    """memory-gate-linux.sh in a repository of its own, with a stand-in for the harness that builds and measures."""

    def setUp(self):
        self.root = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.root)
        measure = os.path.join(self.root, "scripts", "measure")
        os.makedirs(measure)
        for name in ("memory-gate-linux.sh", "memory_gate.py"):
            shutil.copy(os.path.join(ROOT, "scripts", "measure", name), measure)
        rows = "\n".join(log([0.40, 0.42, 0.41], [0.55, 0.56, 0.54]))
        self.write("scripts/measure/infinite-items-linux.sh", f"#!/bin/bash\necho HARNESS\ncat <<'ROWS'\n{rows}\nROWS\n")
        os.chmod(os.path.join(measure, "infinite-items-linux.sh"), 0o755)
        self.write("cmux-tui/main.rs", "one")
        self.git("init", "-q")
        self.commit()

    def write(self, path, text):
        path = os.path.join(self.root, path)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(text)

    def git(self, *args):
        subprocess.run(["git", "-C", self.root, "-c", "user.name=t", "-c", "user.email=t@example.com", *args],
                       check=True, capture_output=True)

    def commit(self):
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "x")

    def gate(self, base="HEAD^1"):
        env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_") and k != "GITHUB_STEP_SUMMARY"}
        return subprocess.run(["bash", "scripts/measure/memory-gate-linux.sh", f"base={base}"], cwd=self.root, env=env,
                              capture_output=True, text=True)

    def test_a_commit_that_leaves_the_build_alone_is_not_measured(self):
        self.write("web/page.tsx", "x")
        self.commit()
        done = self.gate()
        self.assertEqual((done.returncode, "HARNESS" in done.stdout), (0, False), done.stdout + done.stderr)
        self.assertIn("nothing to measure", done.stdout)

    def test_a_change_to_the_build_or_the_harness_is_measured(self):
        for path in ("cmux-tui/main.rs", "scripts/measure/infinite-items.py"):
            with self.subTest(path):
                self.write(path, "two")
                self.commit()
                done = self.gate()
                self.assertEqual((done.returncode, "HARNESS" in done.stdout), (1, True), done.stdout + done.stderr)

    def test_a_base_this_checkout_lacks_is_measured(self):
        self.assertIn("HARNESS", self.gate("0" * 40).stdout)


class Nightly(unittest.TestCase):
    """memory_item_nightly.py on canned builds and a canned harness: which two it takes, and what its run ends with."""

    def run_main(self, *argv, published=("new", "old"), listed=None, lines=()):
        listed = listed or {None: ["newest", "new", "mid", "old"], "then": ["mid", "old"]}
        measured = []

        def measure(arms, repeat, counts, days, extra, log):
            measured.append({arm: folder.name for arm, folder in arms.items()})
            log.write_text("\n".join(lines) + "\n")

        def fetch(sha, into):
            return into.with_name(sha)
        with mock.patch.object(nightly, "commits", lambda repo, until, auth: listed[until]), \
                mock.patch.object(nightly, "manifest", lambda sha: {"cmux-tui": "0"} if sha in published else None), \
                mock.patch.object(nightly, "fetch", fetch), mock.patch.object(nightly, "measure", measure), \
                mock.patch.dict(os.environ, {"GITHUB_STEP_SUMMARY": ""}):
            return nightly.main(["--since", "then", *argv]), measured

    def test_it_takes_the_newest_published_build_of_each_side(self):
        code, measured = self.run_main(lines=log([1.0, 1.01, 1.02], [1.0, 1.02, 1.01]))
        self.assertEqual((code, measured), (0, [{"BEFORE": "old", "AFTER": "new"}]))

    def test_growth_warns_until_it_is_enforced(self):
        grew = log([1.0, 1.01, 1.02], [1.4, 1.41, 1.42])
        self.assertEqual(self.run_main(lines=grew)[0], 0)
        self.assertEqual(self.run_main("--enforce", lines=grew)[0], 1)

    def test_a_run_that_measured_nothing_says_so(self):
        self.assertEqual(self.run_main(lines=["BEFORE r1 Traceback"])[0], 2)
        self.assertEqual(self.run_main(published=())[0], 2)

    def test_no_newer_build_than_the_base_is_flat_at_once(self):
        self.assertEqual(self.run_main(published=("old",)), (0, []))

    def test_itself_is_one_build_on_both_sides(self):
        self.assertEqual(self.run_main("--self", lines=log([1.0], [1.0]))[1], [{"BEFORE": "new", "AFTER": "new"}])

    def test_a_refused_download_is_no_missing_build(self):
        def refuse(request, timeout):
            raise nightly.urllib.error.HTTPError(request.full_url, code, "no", {}, None)
        with mock.patch.object(nightly.urllib.request, "urlopen", refuse), mock.patch.object(nightly.time, "sleep"):
            code = 404
            self.assertIsNone(nightly.manifest("0" * 40))
            code = 403
            with self.assertRaises(nightly.NoData):
                nightly.manifest("0" * 40)

    def test_a_file_that_is_not_the_manifests_is_not_run(self):
        with tempfile.TemporaryDirectory() as tmp, \
                mock.patch.object(nightly, "manifest", lambda sha: dict.fromkeys(nightly.BINARIES, "0" * 64)), \
                mock.patch.object(nightly, "get", lambda url: b"other"), self.assertRaises(nightly.NoData):
            nightly.fetch("a" * 40, Path(tmp) / "after")


if __name__ == "__main__":
    unittest.main()
