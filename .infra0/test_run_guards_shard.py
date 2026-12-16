#!/usr/bin/env python3
"""run_guards.py --shard I/N: the shards together run each guard file exactly once, balanced by measured time.

Leo, 2026-12-08: "but what kinds of jobs are actually imbalanced, cpu/ram wise?" then "let's keep improving those!".
"""
from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import run_guards  # noqa: E402


class Shard(unittest.TestCase):
    def test_every_file_once_and_unmeasured_files_count_at_the_median(self) -> None:
        paths = [f"t{i}.py" for i in range(50)]
        times = {f"t{i}.py": float(i) for i in range(40)}
        got = [run_guards.shard(paths, k, 3, times) for k in range(3)]
        self.assertEqual(sorted(p for g in got for p in g), sorted(paths))
        self.assertEqual(sum(len(g) for g in got), len(paths))

    def test_the_real_manifest_splits_within_a_tenth_of_its_mean(self) -> None:
        times = json.loads(run_guards.TIMES.read_text())
        paths = run_guards.guards(HERE)
        loads = [sum(times.get(p, 0) for p in run_guards.shard(paths, k, 3, times)) for k in range(3)]
        mean = sum(loads) / 3
        self.assertLess(max(loads) - min(loads), 0.1 * mean, loads)

    def test_rounded_zero_costs_do_not_pile_up_in_one_shard(self) -> None:
        paths = [f"guard{i:02}.py" for i in range(54)]
        # The unknown-file median also rounds to zero in this fixture.
        times = {path: 0.0 for path in paths[:48]}
        groups = [run_guards.shard(paths, k, 3, times) for k in range(3)]
        self.assertEqual([len(group) for group in groups], [18, 18, 18])
        self.assertEqual(sorted(p for group in groups for p in group), sorted(paths))

    def test_a_duplicate_manifest_line_plans_once_instead_of_redding_every_shard(self) -> None:
        # Two PRs that each add the same guards.txt line merge cleanly and used to red
        # every shard with "duplicate guard paths", freezing ci-stable (2026-12-14).
        with tempfile.TemporaryDirectory() as tmp:
            Path(tmp, "guards.txt").write_text("# c\ntests/a.py\ntests/b.py\n\ntests/a.py\n")
            self.assertEqual(run_guards.guards(Path(tmp)), ["tests/a.py", "tests/b.py"])

    def test_a_shard_runs_longest_first(self) -> None:
        times = {"a": 1, "b": 9, "c": 5, "d": 2}
        self.assertEqual(run_guards.shard(["a", "b", "c", "d"], 0, 2, times), ["b"])
        self.assertEqual(run_guards.shard(["a", "b", "c", "d"], 1, 2, times), ["c", "d", "a"])

    def test_checkout_independent_prechecks_run_on_one_shard(self) -> None:
        workflow = (HERE.parent / ".github/workflows/cmux-guards.yml").read_text()
        job = workflow.split("\n  guard-shard:\n", 1)[1].split("\n  guards:\n", 1)[0]
        before_base = job.split("      - name: base copy of cmux/", 1)[0]
        checks = re.findall(r"^      - name: (Verify[^\n]*)\n        if: ([^\n]+)", before_base, re.M)
        self.assertGreaterEqual(len(checks), 11)
        for name, condition in checks:
            with self.subTest(name=name):
                self.assertEqual(condition, "${{ !cancelled() && matrix.shard == 1 }}")
        self.assertIn("matrix:\n        shard: [1, 2, 3]", job)
        self.assertIn("actions/cache/restore@", before_base)
        self.assertIn("actions/cache/save@", before_base)
        self.assertIn("raw.githubusercontent.com/manaflow-ai/cmux/refs/heads/main/scripts/ci/delivery_workflows.py", job)
        self.assertIn("      - name: cmux guard tests (cmux/run_guards.py)\n"
                      "        id: guards\n        if: ${{ !cancelled() }}", job)


class ProductCommit(unittest.TestCase):
    def workflow(self) -> str:
        return (HERE.parent / ".github/workflows/cmux-guards.yml").read_text()

    def resolver(self) -> str:
        resolve_job = self.workflow().split("  resolve-product:\n", 1)[1].split("  guard-shard:\n", 1)[0]
        return "\n".join(line[10:] for line in resolve_job.split("        run: |\n", 1)[1].splitlines())

    def test_all_shards_consume_the_one_resolved_sha(self) -> None:
        workflow = self.workflow()
        shard_job = workflow.split("  guard-shard:\n", 1)[1].split("  guards:\n", 1)[0]
        self.assertIn("    needs: resolve-product", shard_job)
        self.assertIn("ref: ${{ needs.resolve-product.outputs.sha }}", shard_job)
        self.assertIn('test "$(git -C cmux rev-parse HEAD)" = "$CMUX_SHA"', shard_job)
        self.assertNotIn("ref: ${{ inputs.cmux_ref", shard_job)

    def test_resolver_handles_branches_tags_exact_shas_and_missing_refs(self) -> None:
        # Run the actual workflow script against a local repository, without network.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            remote = root / "remote"
            remote.mkdir()
            def git(*args: str) -> str:
                return subprocess.check_output(["git", "-C", str(remote), *args], text=True).strip()
            git("init", "-q")
            git("-c", "user.name=test", "-c", "user.email=test@example.invalid",
                "commit", "--allow-empty", "-qm", "first")
            first = git("rev-parse", "HEAD")
            git("branch", "feat-cmux-next")
            git("branch", "both")
            git("-c", "user.name=test", "-c", "user.email=test@example.invalid", "tag", "-a", "annotated", "-m", "tag")
            git("-c", "user.name=test", "-c", "user.email=test@example.invalid",
                "commit", "--allow-empty", "-qm", "second")
            second = git("rev-parse", "HEAD")
            git("tag", "both")
            git("tag", "lightweight")
            script = self.resolver().replace("https://github.com/manaflow-ai/cmux.git", str(remote))
            for ref, expected in (
                ("refs/heads/feat-cmux-next", first), ("feat-cmux-next", first),
                ("annotated", first), ("refs/tags/annotated", first),
                ("lightweight", second), ("both", first), ("refs/tags/both", second),
                (first.upper(), first), ("missing", None), ("refs/heads/*", None),
            ):
                with self.subTest(ref=ref):
                    output = root / "output"
                    output.unlink(missing_ok=True)
                    result = subprocess.run(["bash", "-c", script], env={
                        **os.environ, "CMUX_REF": ref, "GITHUB_OUTPUT": str(output),
                    }, capture_output=True, text=True, timeout=15)
                    if expected is None:
                        self.assertNotEqual(result.returncode, 0)
                        self.assertFalse(output.exists())
                    else:
                        self.assertEqual(result.returncode, 0, result.stderr)
                        self.assertEqual(output.read_text(), f"sha={expected}\n")


if __name__ == "__main__":
    unittest.main()
