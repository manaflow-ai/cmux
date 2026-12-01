#!/usr/bin/env python3
"""scripts/ci/fast_gate_static_checks.py: routing by changed inputs, and only a red or a finding the base lacks fails."""
from __future__ import annotations

import importlib.util
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("fgsc", ROOT / "scripts/ci/fast_gate_static_checks.py")
mod = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mod)


class Test(unittest.TestCase):
    def test_every_guard_script_exists(self):
        for name, argv, _ in mod.GUARDS:
            script = next(a for a in argv if a.startswith("scripts/"))
            self.assertTrue((ROOT / script).is_file(), (name, script))

    def test_routing(self):
        names = lambda ch: [g[0] for g in mod.selected(ch)]
        self.assertEqual(names(["README.md", "docs/x.md"]), [])
        self.assertEqual(names(["cmux-tui/src/main.rs"]), ["No literal state roots (per-build isolation S7, cx-is1kf.8)"])
        self.assertEqual(len(names(["Packages/macOS/CmuxNext/Sources/A.swift"])),
                         len([g for g in mod.GUARDS if mod.ADDED not in g[2]]))
        self.assertIn("Reduce Motion audit", names(["webviews/src/x.tsx"]))
        self.assertNotIn("Main-thread concurrency", names(["webviews/src/x.tsx"]))

    def test_an_added_path_anywhere_runs_the_relevance_map_guard(self):
        # #70655 added docs/lifecycle/machines.md, #70854 .github/cloud-prod-test-sweep/request: no unit, merged green.
        guard = "Every tracked path has a relevance-map unit"
        names = lambda ch, add=(): [g[0] for g in mod.selected(ch, list(add))]
        self.assertIn(guard, names(["docs/lifecycle/machines.md"], ["docs/lifecycle/machines.md"]))
        self.assertIn(guard, names(["docs/benches/relevance-map.toml"]))
        self.assertNotIn(guard, names(["docs/x.md"]))

    def test_the_relevance_map_guard_fails_a_fixture_pr_adding_an_unmapped_folder(self):
        # Regression proof, before/after: a tree with a map whose units cover it passes; the same tree plus a file in
        # a new top-level folder (what #70655 did) fails with that path, and only the merge's line is the change's.
        import shutil
        import subprocess
        import tempfile
        script = ROOT / "scripts/bench/check-tracked-paths-mapped.py"
        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp)
            for rel in ("scripts/bench/benchlib/__init__.py", "scripts/bench/benchlib/relevance.py"):
                (t / rel).parent.mkdir(parents=True, exist_ok=True)
                if (ROOT / rel).is_file():
                    shutil.copyfile(ROOT / rel, t / rel)
                else:
                    (t / rel).write_text("")
            (t / "docs/benches").mkdir(parents=True)
            (t / "docs/benches/relevance-map.toml").write_text(
                '[[unit]]\nname = "docs:benches"\npaths = ["docs/benches/**"]\n\n'
                '[[unit]]\nname = "scripts:bench"\npaths = ["scripts/bench/**"]\n')
            run = lambda: subprocess.run([sys.executable, "-I", str(script), str(t)], capture_output=True, text=True)
            before = run()
            self.assertEqual(before.returncode, 0, before.stdout + before.stderr)
            (t / "lifecycle").mkdir()
            (t / "lifecycle/machines.md").write_text("x\n")
            after = run()
            self.assertEqual(after.returncode, 1, after.stdout + after.stderr)
            self.assertIn("unmapped: lifecycle/machines.md", after.stdout)
            self.assertEqual(mod.added_findings(after.stdout, before.stdout), ["unmapped: lifecycle/machines.md"])

    def test_only_a_new_red_fails(self):
        merge = {"a": (1, "", 0.0), "b": (1, "", 0.0), "c": (0, "", 0.0)}
        base = {"a": (0, "", 0.0), "b": (1, "", 0.0)}
        self.assertEqual(mod.judge(merge, base), ["a"])

    def test_a_finding_added_to_a_red_base_fails(self):
        # 2026-12-01: excusing a guard whole while the base was red let pull requests add to it (checks job 0/9).
        base_out = ("concurrency: Sources/A.swift:452: sleep\n"
                    "check-concurrency: 1 violation(s).\n")
        same = ("concurrency: Sources/A.swift:460: sleep\n"  # an edit above moved it: the same finding
                "check-concurrency: 1 violation(s).\n")
        added = base_out.replace("1 violation", "2 violation") + "concurrency: Sources/B.swift:9: sleep\n"
        fixed_one = "check-concurrency: 0 violation(s).\n"
        base = {"g": (1, base_out, 0.0)}
        self.assertEqual(mod.judge({"g": (1, same, 0.0)}, base), [])
        self.assertEqual(mod.judge({"g": (1, added, 0.0)}, base), ["g"])
        self.assertEqual(mod.judge({"g": (1, fixed_one, 0.0)}, base), [])
        self.assertEqual(mod.added_findings(added, base_out),
                         ["check-concurrency: 2 violation(s).", "concurrency: Sources/B.swift:9: sleep"])

    def test_a_raised_count_is_the_changes(self):
        base_out = "x.rs has 12 process-scan line(s), baseline 10\n"
        self.assertEqual(mod.added_findings("x.rs has 13 process-scan line(s), baseline 10\n", base_out),
                         ["x.rs has 13 process-scan line(s), baseline 10"])
        self.assertEqual(mod.added_findings("x.rs has 11 process-scan line(s), baseline 10\n", base_out), [])

    def test_roots_and_durations_are_masked(self):
        merge = "/home/r/work/cmux/Packages/A.swift: bad (took 3.2s)\n"
        base = "/tmp/static-checks-base-abc/Packages/A.swift: bad (took 9s)\n"
        self.assertEqual(mod.added_findings(merge, base, ("/home/r/work/cmux", "/tmp/static-checks-base-abc")), [])

    def test_a_base_with_no_result_leaves_the_red_the_merges(self):
        self.assertEqual(mod.judge({"g": (1, "x\n", 0.0)}, {}), ["g"])


if __name__ == "__main__":
    unittest.main()
