"""The bug-fix proof-section warning that gh-merge-green prints."""
import importlib.util
import json
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/pr_proof_section.py"
spec = importlib.util.spec_from_file_location("pr_proof_section", SCRIPT)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class ProofSectionTests(unittest.TestCase):
    def test_bug_fix_titles_and_label(self):
        for title in ("fix: x", "fix(sidebar): x", "fix!: x", "bugfix: x", "Fix the sidebar", "fixes a crash", "  FIX: y", "Bug fix: x", "Fixing the crash"):
            with self.subTest(title=title):
                self.assertTrue(module.is_bug_fix({"title": title}))
        for title in ("feat: x", "fixture cleanup", "perf: prefix fix", "docs: fix typo", "fix-ups for docs", "Fixups"):
            with self.subTest(title=title):
                self.assertFalse(module.is_bug_fix({"title": title}))
        self.assertTrue(module.is_bug_fix({"title": "sidebar", "labels": [{"name": "bug"}]}))

    def test_observed_heading_or_bold_line_counts(self):
        for body in ("## Observed / Not run\n- ok", "### Observed\n", "**Observed**: ran it", "#Observed", "- **Observed:** ran it", "> ## Observed"):
            with self.subTest(body=body):
                self.assertTrue(module.has_proof_section(body))
        for body in ("", "We observed it.", "<!-- ## Observed -->", "## Testing\nObserved: ok", "### Observed behavior\nIt crashes.",
                     "```md\n## Observed\n```"):
            with self.subTest(body=body):
                self.assertFalse(module.has_proof_section(body))

    def test_warns_only_for_bug_fix_with_body_and_no_section(self):
        self.assertIsNotNone(module.warning({"title": "fix: x", "body": "## Summary"}))
        self.assertIsNone(module.warning({"title": "fix: x", "body": "## Observed\n"}))
        self.assertIsNone(module.warning({"title": "feat: x", "body": ""}))
        # No body field (old metadata or a stub): nothing to judge.
        self.assertIsNone(module.warning({"title": "fix: x"}))

    def test_perf_change_needs_perf_title_and_numbers_first(self):
        body = "**Measured:** revisit p50 46.6 → 7.4 ms\n**Bench:** `bun webviews/bench/million-event-chat.bench.ts`\n\n## What\n"
        self.assertEqual(module.perf_warnings({"title": "perf(agent chat): revisit from memory, p50 46.6 → 7.4 ms", "body": body}), [])
        found = module.perf_warnings({"title": "Agent chat: older pages from memory", "body": body})
        self.assertEqual(len(found), 1)
        self.assertIn("perf(scope)", found[0])
        late = "## What\n" + "\n".join(f"line {i}" for i in range(20)) + "\nDuress: p50 46.6 -> 7.4 ms\n"
        found = module.perf_warnings({"title": "perf: x", "body": late})
        self.assertEqual(len(found), 1)
        self.assertIn("before → after", found[0])
        self.assertEqual(len(module.perf_warnings({"title": "x", "body": "frame p95 is flat"})), 2)

    def test_perf_rule_skips_harnesses_and_non_perf_bodies(self):
        for title in ("bench: chat-felt-open", "measure: resize drag", "wip: duress lane"):
            with self.subTest(title=title):
                self.assertEqual(module.perf_warnings({"title": title, "body": "p95 12 ms"}), [])
        for body in ("## Summary\nThe sidebar keeps its group.", "<!-- p95 -->", "```\np95\n```"):
            with self.subTest(body=body):
                self.assertFalse(module.is_perf_change({"title": "Sidebar", "body": body}))
        self.assertEqual(module.perf_warnings({"title": "perf: x"}), [])

    def test_before_after_forms(self):
        for line in ("46.6 → 7.4 ms", "85% → 56%", "1,100 -> 0", "568 MB → 512 MB", "p50 1956 -> 1444 ms"):
            with self.subTest(line=line):
                self.assertTrue(module.numbers_first(line))
        self.assertFalse(module.numbers_first("step 1 -> step two"))

    def test_cli_prints_both_kinds(self):
        stdin = json.dumps({"title": "fix: faster list", "body": "bench p95 is 12 ms"})
        result = subprocess.run([sys.executable, str(SCRIPT)], input=stdin, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0)
        self.assertIn("Observed / Not run", result.stderr)
        self.assertIn("perf(scope)", result.stderr)

    def test_cli_never_fails(self):
        for stdin in ("not json", "[]", json.dumps({"title": "fix: x", "body": ""})):
            with self.subTest(stdin=stdin):
                result = subprocess.run([sys.executable, str(SCRIPT)], input=stdin, capture_output=True, text=True)
                self.assertEqual(result.returncode, 0)


if __name__ == "__main__":
    unittest.main()
