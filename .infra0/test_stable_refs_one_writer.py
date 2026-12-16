#!/usr/bin/env python3
"""Detector: cmux/publish_stable.py `move` is the one writer of cmux-infra's stable and ci-stable (RFD 0284 amendment 2).

2026-12-09: cmux-stable.yml ran the public scan before it moved `stable`, but cmux-guards.yml's advance-ci-stable moved
ci-stable, the ref cmux's NIGHTLY actually reads, with cmux/ci_stable.py and no scan at all. This fails when any workflow
moves either ref another way (ci_stable.py or advance_stable.py run directly, a git push, update-ref or REST ref write
naming them), when either job stops calling `publish_stable.py move`, when ci_stable.py or advance_stable.py gets a
command line again or another file imports them, and when `move` stops holding the ref on a scan hit.
"""
import io
import re
import subprocess
import sys
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
sys.path.insert(0, str(HERE))
import publish_stable  # noqa: E402

REF = r"\b(?:ci-)?stable\b"
WRITES = re.compile(r"\b(?:ci_stable|advance_stable)\.py\b"
                    rf"|\bgit\b[^\n]*\bpush\b[^\n]*{REF}"
                    rf"|\bupdate-ref\b[^\n]*{REF}"
                    rf"|git/refs[^\n]*{REF}")
ONE_WRITER = re.compile(r"\bpublish_stable\.py move --ref (?:ci-stable|stable)\b")
A, B = "a" * 40, "b" * 40


def workflow_lines():
    for wf in sorted((ROOT / ".github" / "workflows").glob("*.y*ml")):
        for n, line in enumerate(wf.read_text().splitlines(), 1):
            if not line.lstrip().startswith("#"):
                yield wf.name, n, line


class Workflows(unittest.TestCase):
    def test_no_workflow_moves_a_stable_ref_but_through_publish_stable(self):
        bad = [f"{name}:{n}: {line.strip()}" for name, n, line in workflow_lines()
               if WRITES.search(line) and not ONE_WRITER.search(line)]
        self.assertEqual(bad, [], "move stable/ci-stable only with `python3 -I cmux/publish_stable.py move --ref REF`")

    def test_both_jobs_move_through_publish_stable_with_the_public_checkout(self):
        guards = (ROOT / ".github/workflows/cmux-guards.yml").read_text().split("\n  advance-ci-stable:\n", 1)[1]
        self.assertIn("publish_stable.py move --ref ci-stable --sha \"$GITHUB_SHA\" --public cmux-public", guards)
        stable = (ROOT / ".github/workflows/cmux-stable.yml").read_text()
        self.assertIn("publish_stable.py move --ref stable --sha \"$SHA\" --public cmux-public", stable)
        self.assertIn("publish_stable.py move --ref stable --rollback \"$ROLLBACK\" --public cmux-public", stable)
        for text in (guards, stable):
            self.assertIn("path: cmux-public", text)
            self.assertIn("vendor/leo-workspace/machines/fleet-registry.json", text)

    def test_skipped_guard_events_cannot_occupy_the_publication_group(self):
        # Workflow-level concurrency applies before the advance job's if.
        # GitHub can replace a pending green publication with a red event
        # whose only job would have been skipped.
        text = (ROOT / ".github/workflows/cmux-stable.yml").read_text()
        top, jobs = text.split("\njobs:\n", 1)
        self.assertNotRegex(top, r"(?m)^concurrency:")
        advance = jobs.split("  advance:\n", 1)[1]
        self.assertIn("github.event_name == 'workflow_dispatch'", advance)
        self.assertIn("github.event.workflow_run.event == 'push'", advance)
        self.assertIn("github.event.workflow_run.conclusion == 'success'", advance)
        self.assertIn("    concurrency:\n      group: cmux-stable\n      cancel-in-progress: false", advance)
        self.assertEqual(text.count("group: cmux-stable"), 1)

    def test_a_file_in_sparse_checkout_is_not_cone_mode(self):
        # Cone mode fails `git sparse-checkout set` on a file path once a reused workspace holds the file
        # (run 48758352596: "'vendor/leo-workspace/machines/fleet-registry.json' is not a directory").
        for name in ("cmux-guards.yml", "cmux-stable.yml"):
            text = (ROOT / ".github" / "workflows" / name).read_text()
            files = text.count("            /vendor/leo-workspace/machines/fleet-registry.json\n")
            self.assertGreater(files, 0, name)
            self.assertNotIn("            vendor/leo-workspace/machines/fleet-registry.json\n", text, name)
            self.assertEqual(text.count("sparse-checkout-cone-mode: false"), files, name)

    def test_pull_requests_get_the_same_scan(self):
        text = (ROOT / ".github/workflows/cmux-guards.yml").read_text()
        job = text.split("\n  public-scan:\n", 1)[1].split("\n  advance-ci-stable:\n", 1)[0]
        self.assertIn("github.event_name == 'pull_request'", job)
        self.assertIn("cmux/public_scan.py --repo . --sha HEAD --public cmux-public", job)

    def test_the_detector_catches_each_old_route(self):
        for line in ('python3 -IB cmux/ci_stable.py advance "$GITHUB_SHA"', "python3 -I cmux/advance_stable.py --sha x",
                     "git push origin HEAD:refs/heads/ci-stable", "git update-ref refs/heads/stable $SHA",
                     "gh api -X PATCH repos/o/r/git/refs/heads/stable -f sha=$SHA"):
            self.assertTrue(WRITES.search(line) and not ONE_WRITER.search(line), line)


class Modules(unittest.TestCase):
    def test_the_movers_are_libraries_imported_only_by_publish_stable(self):
        for name in ("ci_stable.py", "advance_stable.py"):
            self.assertNotIn("__main__", (HERE / name).read_text(), f"{name} has a command line again")
        importer = re.compile(r"^\s*(?:import|from)\s+(?:ci_stable|advance_stable)\b"
                              r"|run_path\(.*\b(?:ci_stable|advance_stable)\.py", re.M)
        tracked = subprocess.run(["git", "-C", str(ROOT), "ls-files", "-z", "--", "*.py"],
                                 capture_output=True, text=True, check=True).stdout.split("\0")
        out = [f for f in filter(None, tracked) if importer.search((ROOT / f).read_text(errors="replace"))]
        self.assertEqual(sorted(f for f in out if not Path(f).name.startswith("test_")), ["cmux/publish_stable.py"])


class Move(unittest.TestCase):
    def run_move(self, argv, hits=()):
        calls = []

        def scan(repo, sha, public, counts):
            calls.append(("scan", sha, public))
            counts["excused"] = 3
            return list(hits)

        def advance_ci(repo, sha):
            calls.append(("ci-stable", sha))
            return True, f"ci-stable -> {sha[:12]}"

        def advance_st(args):
            calls.append(("stable", *args))
            return 0

        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            rc = publish_stable.move(argv, scan=scan, advance_ci=advance_ci, advance_stable_main=advance_st)
        return rc, calls, out.getvalue(), err.getvalue()

    def test_a_hit_holds_ci_stable_and_names_file_and_line(self):
        rc, calls, out, err = self.run_move(["--ref", "ci-stable", "--sha", B, "--public", "pub"],
                                            ["scripts/ci/a.py:3: fleet host 'box-7'"])
        self.assertEqual(rc, 1)
        self.assertEqual(calls, [("scan", B, Path("pub"))])
        self.assertIn("::error file=cmux/scripts/ci/a.py,line=3::public scan: fleet host 'box-7'", out)
        self.assertIn("ci-stable holds", err)

    def test_a_hit_holds_stable_and_a_rollback_too(self):
        for argv in (["--ref", "stable", "--sha", B], ["--ref", "stable", "--rollback", A]):
            rc, calls, _, _ = self.run_move(argv, ["tests/t.py:9: fleet host 'box-7'"])
            self.assertEqual((rc, [c[0] for c in calls]), (1, ["scan"]))

    def test_clean_moves_each_ref_its_own_forward_way(self):
        self.assertEqual(self.run_move(["--ref", "ci-stable", "--sha", B])[:2], (0, [("scan", B, None), ("ci-stable", B)]))
        self.assertEqual(self.run_move(["--ref", "stable", "--sha", B])[1][-1], ("stable", "--sha", B))
        self.assertEqual(self.run_move(["--ref", "stable", "--rollback", A])[1][-1], ("stable", "--rollback", A))

    def test_ci_stable_never_rolls_back(self):
        with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            publish_stable.move(["--ref", "ci-stable", "--rollback", A])

    def test_an_unannotatable_hit_is_still_an_error(self):
        self.assertEqual(publish_stable.annotate("(scanner unavailable at abc: x)"),
                         "::error::public scan: (scanner unavailable at abc: x)")


if __name__ == "__main__":
    unittest.main()
