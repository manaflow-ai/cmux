#!/usr/bin/env python3
"""scripts/static-analysis/ratchet.py: a change fails only on a zizmor finding it adds that is in the explicit
ZIZMOR_HOLES allowlist (High severity, the repository's own .github/, each audit's own condition) or on a gitleaks
secret it commits; every other new finding is a warning, and a finding already on the base never counts."""

from __future__ import annotations

import importlib.util
import os
import sys
import unittest
from collections import Counter
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("sa_ratchet", ROOT / "scripts/static-analysis/ratchet.py")
ratchet = importlib.util.module_from_spec(spec)
sys.modules["sa_ratchet"] = ratchet
spec.loader.exec_module(ratchet)

WF = ".github/workflows/x.yml"

HEAD_CHECKOUT = """on: pull_request_target
jobs:
  build:
    steps:
      - uses: actions/checkout@v4
        with:
          persist-credentials: false
          ref: ${{ github.event.pull_request.head.sha }}
      - run: make
"""

BASE_CHECKOUT = """on: pull_request_target
jobs:
  label:
    steps:
      - uses: actions/checkout@v4
      - run: gh api repos/o/r/commits/${{ github.event.pull_request.head.sha }}
      - uses: actions/labeler@v5
        with:
          ref: ${{ github.event.pull_request.head.sha }}
"""


def finding(path: str, ident: str, severity: str, row: int, confidence: str = "High") -> dict:
    def loc(kind: str, p: str) -> dict:
        return {"symbolic": {"key": {"Local": {"verbatim_path": p}}, "kind": kind},
                "concrete": {"location": {"start_point": {"row": row}}}}
    return {"ident": ident, "determinations": {"severity": severity, "confidence": confidence},
            "locations": [loc("Related", "other.yml"), loc("Primary", path)]}


class RatchetTest(unittest.TestCase):
    def test_the_hole_allowlist_is_exactly_this(self) -> None:
        # Widening what fails a pull request is a decision, not a drive-by: change this set and the docstring together.
        self.assertEqual(set(ratchet.ZIZMOR_HOLES), {
            "template-injection", "dangerous-triggers", "cache-poisoning", "artipacked", "insecure-commands",
            "hardcoded-container-credentials", "bot-conditions"})

    def test_counts_key_by_primary_location_and_list_unaudited_files(self) -> None:
        counts = ratchet.zizmor_counts(
            [finding("a.yml", "template-injection", "High", 3), finding("a.yml", "template-injection", "High", 9),
             finding("b.yml", "artipacked", "Medium", 1, "Low")],
            "== files: 3 audited\nzizmor failed: .github/workflows/release.yml (exit 1)\n")
        self.assertEqual(counts, Counter({
            "a.yml|template-injection|High|High": 2,
            "b.yml|artipacked|Medium|Low": 1,
            f".github/workflows/release.yml|{ratchet.CRASH}|-|-": 1,
        }))
        self.assertEqual(ratchet.finding_key(finding("a.yml", "x", "Low", 4))[1:], ("a.yml", 5))

    def test_a_moved_line_keeps_its_key(self) -> None:
        self.assertEqual(ratchet.zizmor_counts([finding("a.yml", "x", "Low", 3)], ""),
                         ratchet.zizmor_counts([finding("a.yml", "x", "Low", 30)], ""))

    def test_only_what_the_head_adds_over_the_base_is_new(self) -> None:
        base = Counter({f"{WF}|a|High|High": 2, ".github/old.yml|b|Low|High": 1})
        head = Counter({f"{WF}|a|High|High": 3, ".github/new.yml|b|Low|High": 1, f"{WF}|c|Medium|Low": 1})
        self.assertEqual(ratchet.new_findings(base, head, {".github/old.yml": ".github/new.yml"}),
                         {f"{WF}|a|High|High": (2, 3), f"{WF}|c|Medium|Low": (0, 1)})
        self.assertEqual(ratchet.new_findings(base, base, {}), {})

    def test_checks_out_head(self) -> None:
        self.assertTrue(ratchet.checks_out_head(HEAD_CHECKOUT))
        self.assertFalse(ratchet.checks_out_head(BASE_CHECKOUT))
        self.assertTrue(ratchet.checks_out_head("      - run: gh pr checkout ${{ github.head_ref }}\n"))
        self.assertTrue(ratchet.checks_out_head("      - run: git fetch origin refs/pull/1/head && "
                                                "git checkout refs/pull/1/head\n"))

    def test_is_hole(self) -> None:
        self.assertTrue(ratchet.is_hole(f"{WF}|template-injection|High|High", ""))
        self.assertTrue(ratchet.is_hole(".github/actions/a/action.yml|cache-poisoning|High|Low", ""))
        # Not under .github/: a fixture GitHub never runs.
        self.assertFalse(ratchet.is_hole("tests/fixtures/action.yml|template-injection|High|High", ""))
        # Below High, or an audit outside the allowlist.
        self.assertFalse(ratchet.is_hole(f"{WF}|template-injection|Medium|High", ""))
        self.assertFalse(ratchet.is_hole(f"{WF}|unpinned-uses|High|High", ""))
        self.assertFalse(ratchet.is_hole(f"{WF}|{ratchet.CRASH}|-|-", ""))
        # artipacked only at High confidence.
        self.assertTrue(ratchet.is_hole(f"{WF}|artipacked|High|High", ""))
        self.assertFalse(ratchet.is_hole(f"{WF}|artipacked|High|Low", ""))
        # dangerous-triggers only when the workflow takes the head into its workspace.
        self.assertTrue(ratchet.is_hole(f"{WF}|dangerous-triggers|High|Medium", HEAD_CHECKOUT))
        self.assertFalse(ratchet.is_hole(f"{WF}|dangerous-triggers|High|Medium", BASE_CHECKOUT))

    def test_blocking_by_default_and_off_only_when_zero(self) -> None:
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("CMUX_STATIC_ANALYSIS_BLOCKING", None)
            self.assertTrue(ratchet.blocking())
            self.assertEqual(ratchet.verdict(["k"]), 1)
            self.assertEqual(ratchet.verdict([]), 0)
        with mock.patch.dict(os.environ, {"CMUX_STATIC_ANALYSIS_BLOCKING": "0"}):
            self.assertFalse(ratchet.blocking())
            self.assertEqual(ratchet.verdict(["k"]), 0)
        self.assertEqual(ratchet.annotate("error", "a.yml", "m", 4), "::error file=a.yml,line=4::m")
        self.assertEqual(ratchet.annotate("warning", "a.yml", "m"), "::warning file=a.yml::m")

    def test_a_shape_only_finding_in_a_test_file_warns_and_a_provider_token_fails_anywhere(self) -> None:
        for path in ("cmux-tui/crates/cmux-voice/src/provider_tests.rs", "webviews/src/pages/x/card.test.tsx",
                     "cmux-tui/crates/cmux-tui/tests/terminal_host_recovery/lazy_start.rs", "tests/test_x.py",
                     "Packages/macOS/CmuxNext/Tests/CmuxNextAppTests/SettingsModelsTests.swift"):
            self.assertFalse(ratchet.gitleaks_fails({"RuleID": "generic-api-key", "File": path}), path)
            self.assertTrue(ratchet.gitleaks_fails({"RuleID": "github-pat", "File": path}), path)
        for path in ("cmux-tui/crates/cmux-voice/src/provider.rs", "scripts/deploy.sh", "webviews/src/latest.ts",
                     "config/contest.json"):
            self.assertTrue(ratchet.gitleaks_fails({"RuleID": "generic-api-key", "File": path}), path)

    def test_the_workflows_ship_failing_on(self) -> None:
        self.assertIn('CMUX_STATIC_ANALYSIS_BLOCKING: "1"', (ROOT / ".github/workflows/ci-guards.yml").read_text())
        guards = (ROOT / ".github/workflows/cmux-next-guards.yml").read_text()
        self.assertIn('CMUX_STATIC_ANALYSIS_BLOCKING: "1"', guards)
        self.assertIn("ratchet.py zizmor --base HEAD^1 --head HEAD", guards)
        self.assertIn("ratchet.py gitleaks --base HEAD^1 --head HEAD", guards)



class RatchetWave1Tests(unittest.TestCase):
    def test_batch_git_blobs_and_missing_error(self) -> None:
        import subprocess
        import tempfile
        with tempfile.TemporaryDirectory(prefix="sa-w1-git.") as td:
            repo = Path(td)
            subprocess.run(["git", "init", "-q", str(repo)], check=True)
            subprocess.run(["git", "-C", str(repo), "config", "user.email", "t@t"], check=True)
            subprocess.run(["git", "-C", str(repo), "config", "user.name", "t"], check=True)
            (repo / ".github/workflows").mkdir(parents=True)
            (repo / ".github/workflows/a.yml").write_bytes(b"name: A\non: push\n")
            (repo / ".github/workflows/b with space.yml").write_bytes(b"name: B\non: pull_request\n")
            (repo / ".github/workflows/odd\nname.yml").write_bytes(b"name: Odd\non: push\n")
            subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True)
            subprocess.run(["git", "-C", str(repo), "commit", "-q", "-m", "init"], check=True)
            head = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True).strip()

            with mock.patch.object(ratchet, "ROOT", repo):
                self.assertEqual(ratchet._batch_git_blobs(head, []), {})
                blobs = ratchet._batch_git_blobs(head, [".github/workflows/a.yml", ".github/workflows/b with space.yml"])
                self.assertEqual(blobs[".github/workflows/a.yml"], b"name: A\non: push\n")
                self.assertEqual(blobs[".github/workflows/b with space.yml"], b"name: B\non: pull_request\n")
                odd = ".github/workflows/odd\nname.yml"
                blobs = ratchet._batch_git_blobs(head, [".github/workflows/a.yml", odd])
                self.assertEqual(blobs[odd], b"name: Odd\non: push\n")
                with self.assertRaises(subprocess.CalledProcessError):
                    ratchet._batch_git_blobs(head, [".github/workflows/nonexistent.yml"])

    def test_zizmor_empty_base_skips_base_tool_and_sets_skip_plain(self) -> None:
        import contextlib
        import io
        import json
        import subprocess
        import tempfile
        with tempfile.TemporaryDirectory(prefix="sa-w1-ziz.") as td:
            repo = Path(td)
            subprocess.run(["git", "init", "-q", str(repo)], check=True)
            subprocess.run(["git", "-C", str(repo), "config", "user.email", "t@t"], check=True)
            subprocess.run(["git", "-C", str(repo), "config", "user.name", "t"], check=True)
            wf = repo / ".github/workflows/new.yml"
            wf.parent.mkdir(parents=True)
            wf.write_text(HEAD_CHECKOUT)
            subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True)
            subprocess.run(["git", "-C", str(repo), "commit", "-q", "-m", "add wf"], check=True)
            head = subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True).strip()

            calls = []

            def fake_run_tool(script, out_dir, extra_env):
                calls.append(dict(extra_env))
                out_dir.mkdir(parents=True, exist_ok=True)
                f = finding(".github/workflows/new.yml", "dangerous-triggers", "High", 0, "Medium")
                (out_dir / "zizmor.json").write_text(json.dumps([f]))
                (out_dir / "zizmor.txt").write_text("")

            buf = io.StringIO()
            with mock.patch.object(ratchet, "ROOT", repo), \
                 mock.patch.object(ratchet, "changed_audited", return_value=([".github/workflows/new.yml"], {}, [])), \
                 mock.patch.object(ratchet, "run_tool", fake_run_tool), \
                 contextlib.redirect_stdout(buf):
                rc = ratchet.zizmor(head, head, False)
            self.assertEqual(rc, 1)
            self.assertEqual(len(calls), 1)
            self.assertEqual(calls[0].get("ZIZMOR_SKIP_PLAIN"), "1")

    def test_ast_grep_filter_raw_fd_and_escape_cache(self) -> None:
        import contextlib
        import io
        import json
        import tempfile
        spec_ag = importlib.util.spec_from_file_location("sa_ag_filter_w1", ROOT / "scripts/static-analysis/ast-grep/filter.py")
        ag_filter = importlib.util.module_from_spec(spec_ag)
        spec_ag.loader.exec_module(ag_filter)
        with tempfile.TemporaryDirectory(prefix="sa-w1-ag.") as td:
            root = Path(td)
            src = root / "sample.swift"
            src.write_text("// ok-escape\nlet a = 1\nlet b = 2\n")
            matches = [
                {"ruleId": "r1", "file": str(src), "range": {"start": {"line": 1}},
                 "lines": "let a = 1", "message": "msg", "note": "n", "metadata": {"escape": "ok-escape"}},
                {"ruleId": "r1", "file": str(src), "range": {"start": {"line": 2}},
                 "lines": "let b = 2", "message": "msg", "note": "n", "metadata": {"escape": "ok-escape"}},
            ]
            rtxt = root / "r.txt"
            rjson = root / "r.json"
            ag_filter.lines_of.clear()
            ag_filter._escape_cache.clear()
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                ag_filter.main(["filter.py", str(rtxt), str(rjson)], stdin=io.StringIO("\n".join(json.dumps(m) for m in matches) + "\n"))
            self.assertEqual(buf.getvalue().strip(), "1")
            self.assertEqual(len(json.loads(rjson.read_text())), 1)
            self.assertIn("let b = 2", rtxt.read_text())
            self.assertIn("ok-escape", ag_filter._escape_cache)


if __name__ == "__main__":
    unittest.main()
