"""Tests for the cmux-doctor ratchet (baseline.tsv, ratchet-policy.json, --ratchet, --write-baseline)."""
from __future__ import annotations

import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

DOCTOR_DIR = pathlib.Path(__file__).resolve().parents[1]
CLI = DOCTOR_DIR / "cmux-doctor.py"
sys.path.insert(0, str(DOCTOR_DIR))

import ratchet  # noqa: E402
from engine import Finding  # noqa: E402

BAD = "export const same = (a: unknown, b: unknown) => JSON.stringify(a) === JSON.stringify(b);\n"
WARN_ONLY = "const cache = new Map<string, string>();\nexport function put(k: string) { cache.set(k, k); }\n"


def git(root: pathlib.Path, *args: str) -> str:
    env = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@e", GIT_COMMITTER_NAME="t",
               GIT_COMMITTER_EMAIL="t@e", GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
    return subprocess.run(["git", "-C", str(root), *args], check=True, capture_output=True, text=True,
                          env=env).stdout


def finding(rule: str, file: str, line: int, snippet: str) -> Finding:
    return Finding(rule_id=rule, pack="webviews", severity="warn", file=file, line=line, message="m", hint="h",
                   snippet=snippet)


POLICY = {"json-stringify-equality": {"mode": "block"}, "unbounded-module-map": {"mode": "warn"}}


class CompareTests(unittest.TestCase):
    def test_backlog_never_blocks(self) -> None:
        f = finding("json-stringify-equality", "a.ts", 3, "x === y")
        base = ratchet.load_baseline(pathlib.Path("/nonexistent"))
        base[ratchet.finding_key(f)] += 1
        result = ratchet.compare([f], base, POLICY, None)
        self.assertFalse(result.failed())
        self.assertEqual(result.new, [])

    def test_line_shift_is_not_new(self) -> None:
        old = finding("json-stringify-equality", "a.ts", 3, "x  ===  y")
        moved_down = finding("json-stringify-equality", "a.ts", 40, "x === y")
        base = ratchet.load_baseline(pathlib.Path("/nonexistent"))
        base[ratchet.finding_key(old)] += 1
        self.assertFalse(ratchet.compare([moved_down], base, POLICY, None).failed())

    def test_new_blocking_finding_fails_and_warn_rule_does_not(self) -> None:
        empty = ratchet.load_baseline(pathlib.Path("/nonexistent"))
        warn = ratchet.compare([finding("unbounded-module-map", "a.ts", 1, "m")], empty, POLICY, None)
        self.assertFalse(warn.failed())
        self.assertEqual(len(warn.new), 1)
        block = ratchet.compare([finding("json-stringify-equality", "a.ts", 1, "x")], empty, POLICY, None)
        self.assertTrue(block.failed())

    def test_a_second_copy_of_a_baselined_line_is_new(self) -> None:
        f1 = finding("json-stringify-equality", "a.ts", 1, "x")
        f2 = finding("json-stringify-equality", "a.ts", 9, "x")
        base = ratchet.load_baseline(pathlib.Path("/nonexistent"))
        base[ratchet.finding_key(f1)] += 1
        result = ratchet.compare([f1, f2], base, POLICY, None)
        self.assertEqual([f.line for f in result.new], [9])

    def test_fixed_finding_is_reported_never_blocks(self) -> None:
        f = finding("unbounded-module-map", "a.ts", 1, "m")
        base = ratchet.load_baseline(pathlib.Path("/nonexistent"))
        base[ratchet.finding_key(f)] += 1
        result = ratchet.compare([], base, POLICY, None)
        self.assertEqual(len(result.fixed), 1)
        self.assertFalse(result.failed())
        # A --changed run judges only the files it scanned: an untouched file's backlog is not "fixed".
        self.assertEqual(ratchet.compare([], base, POLICY, {"other.ts"}).fixed, [])

    def test_rename_is_moved_not_new(self) -> None:
        old = finding("json-stringify-equality", "old.ts", 1, "x")
        new = finding("json-stringify-equality", "new.ts", 1, "x")
        base = ratchet.load_baseline(pathlib.Path("/nonexistent"))
        base[ratchet.finding_key(old)] += 1
        result = ratchet.compare([new], base, POLICY, {"old.ts", "new.ts"})
        self.assertFalse(result.failed())
        self.assertEqual(len(result.moved), 1)

    def test_changed_mode_counts_only_added_lines(self) -> None:
        f = finding("json-stringify-equality", "a.ts", 5, "x")
        empty = ratchet.load_baseline(pathlib.Path("/nonexistent"))
        self.assertFalse(ratchet.compare([f], empty, POLICY, {"a.ts"}, {"a.ts": {1, 2}}).failed())
        self.assertTrue(ratchet.compare([f], empty, POLICY, {"a.ts"}, {"a.ts": {5}}).failed())
        self.assertTrue(ratchet.compare([f], empty, POLICY, {"a.ts"}, {"a.ts": {-1}}).failed())


class CliTests(unittest.TestCase):
    """The CLI end to end in a scratch git repo: --write-baseline, then --ratchet --changed against its base."""

    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = pathlib.Path(self.tmp.name)
        src = self.root / "webviews" / "src"
        src.mkdir(parents=True)
        (src / "old.ts").write_text(BAD, encoding="utf-8")
        self.baseline = self.root / "baseline.tsv"
        self.policy = self.root / "policy.json"
        self.policy.write_text(json.dumps({"rules": POLICY}), encoding="utf-8")
        git(self.root, "init", "-q", "-b", "main")
        git(self.root, "add", "-A")
        git(self.root, "commit", "-qm", "base")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def run_cli(self, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(CLI), "--root", str(self.root), "--pack", "webviews", "--baseline",
             str(self.baseline), "--policy", str(self.policy), *args],
            capture_output=True, text=True,
        )

    def test_baseline_is_read_from_the_judged_root_and_a_tree_without_one_is_skipped(self) -> None:
        # The pre-push hook runs the CLI from its trusted copy and passes no --baseline: the pushed tree's own
        # baseline is data read from --root, and a tree from before the ratchet is not judged.
        cmd = [sys.executable, str(CLI), "--root", str(self.root), "--pack", "webviews", "--policy", str(self.policy)]
        skipped = subprocess.run([*cmd, "--ratchet"], capture_output=True, text=True)
        self.assertEqual(skipped.returncode, 0, skipped.stderr)
        self.assertIn("ratchet skipped", skipped.stderr)
        self.assertEqual(subprocess.run([*cmd, "--write-baseline"], capture_output=True, text=True).returncode, 0)
        self.assertTrue((self.root / "scripts" / "cmux-doctor" / "baseline.tsv").is_file())
        self.assertEqual(subprocess.run([*cmd, "--ratchet"], capture_output=True, text=True).returncode, 0)

    def test_ratchet_end_to_end(self) -> None:
        wrote = self.run_cli("--write-baseline")
        self.assertEqual(wrote.returncode, 0, wrote.stderr)
        self.assertIn("json-stringify-equality\twebviews/src/old.ts\t", self.baseline.read_text())
        self.assertEqual(self.run_cli("--ratchet").returncode, 0)
        # Backlog untouched, an unrelated change: passes.
        (self.root / "webviews" / "src" / "warn.ts").write_text(WARN_ONLY, encoding="utf-8")
        ok = self.run_cli("--ratchet", "--changed", "--base", "main")
        self.assertEqual(ok.returncode, 0, ok.stdout)
        self.assertIn("new [warn] unbounded-module-map", ok.stdout)
        # A new blocking finding on an added line: refused.
        (self.root / "webviews" / "src" / "new.ts").write_text(BAD.replace("same", "alike"), encoding="utf-8")
        bad = self.run_cli("--ratchet", "--changed", "--base", "main")
        self.assertEqual(bad.returncode, 1, bad.stdout)
        self.assertIn("new [block] json-stringify-equality webviews/src/new.ts:1", bad.stdout)
        self.assertIn("OOPS: webviews/src/new.ts:1 adds json-stringify-equality; fix: ", bad.stdout)
        # Fixing the backlog: reported, never refused; --write-baseline shrinks it.
        (self.root / "webviews" / "src" / "new.ts").unlink()
        (self.root / "webviews" / "src" / "old.ts").write_text("export const same = 1;\n", encoding="utf-8")
        fixed = self.run_cli("--ratchet", "--changed", "--base", "main")
        self.assertEqual(fixed.returncode, 0, fixed.stdout)
        self.assertIn("fixed, still in baseline.tsv", fixed.stdout)
        self.assertEqual(self.run_cli("--write-baseline").returncode, 0)
        self.assertNotIn("json-stringify-equality", self.baseline.read_text())
        self.assertEqual(self.run_cli("--ratchet", "--changed", "--base", "main").returncode, 0)


    def test_sparse_checkout_never_rewrites_or_fixes_a_missing_root(self) -> None:
        self.assertEqual(self.run_cli("--write-baseline").returncode, 0)
        with self.baseline.open("a", encoding="utf-8") as out:
            out.write("swift-tracking-area-invisiblerect\tPackages/macOS/CmuxNext/Sources/A.swift\tlet area = x\n")
        before = self.baseline.read_text()
        cmd = [sys.executable, str(CLI), "--root", str(self.root), "--pack", "all", "--baseline", str(self.baseline),
               "--policy", str(self.policy)]
        refused = subprocess.run([*cmd, "--write-baseline"], capture_output=True, text=True)
        self.assertEqual(refused.returncode, 2, refused.stdout + refused.stderr)
        self.assertEqual(self.baseline.read_text(), before)
        judged = subprocess.run([*cmd, "--ratchet"], capture_output=True, text=True)
        self.assertEqual(judged.returncode, 0, judged.stdout)


class CommittedPolicyTests(unittest.TestCase):
    def test_every_rule_has_a_policy_and_blocking_rules_were_measured_low(self) -> None:
        from packs import BUILTIN_PACKS

        policy = ratchet.load_policy()
        rule_ids = {r.id for pack in BUILTIN_PACKS.values() for r in pack.rules}
        self.assertEqual(set(policy), rule_ids)
        for rule_id, row in policy.items():
            self.assertIn(row["mode"], ("block", "warn"), rule_id)
            if row["mode"] == "block":
                self.assertGreaterEqual(row["sampled"], 10, rule_id)
                self.assertLessEqual(row["false_positives"] / row["sampled"], 0.1, rule_id)

    def test_committed_baseline_parses(self) -> None:
        self.assertTrue(ratchet.BASELINE_PATH.is_file())
        self.assertGreater(sum(ratchet.load_baseline().values()), 0)


if __name__ == "__main__":
    unittest.main()
