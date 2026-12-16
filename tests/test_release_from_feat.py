#!/usr/bin/env python3
"""Releases and RCs build from feat-cmux-next; no rc/* branch is ever cut or dispatched.

Leo, 2026-12-16: "WHY A RELEASE BRANCH??? WHY IS THERE A RELEASE BRANCH INSTEAD OF JUST MERGING INTO
FEAT-CMUX-NEXT AS NORMAL!??!?!" Fixes merge only into feat-cmux-next, and the release is that commit pinned by SHA.
"""
from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import cmux_release as cli  # noqa: E402
SHA = "a" * 40


class ReleaseFromFeat(unittest.TestCase):
    def test_prepare_never_cuts_or_dispatches_an_rc_ref(self) -> None:
        calls: list[list[str]] = []
        apis: list[str] = []

        def fake_api(path, *, method="GET", payload=None):
            apis.append(f"{method} {path}")
            if path == "releases?per_page=100":
                return 0, []
            if path.startswith("git/matching-refs/tags/"):
                return 0, []
            if path == "releases" and method == "POST":
                return 0, {"id": 7}
            raise AssertionError(f"unexpected api {method} {path}")

        def fake_runner(argv, **kwargs):
            calls.append(list(argv))
            return cli.CommandResult(0, stdout="ok")

        plan = cli.plan_prepare(tag="v2.0.1", from_ref=SHA, variants="all", ensure_tui=True,
                                tui_has_x86_64=lambda _sha, _ref: False, execute=True,
                                api_call=fake_api, runner=fake_runner, target_build="501")
        self.assertEqual(plan.status, "OK", plan.summary)
        flat = " ".join(" ".join(c) for c in calls) + " " + " ".join(apis)
        self.assertNotIn("rc/", flat)
        self.assertNotIn("cut-rc", flat)
        for argv in calls:
            self.assertIn("feat-cmux-next", argv[argv.index("--ref") + 1])
            self.assertEqual(argv[argv.index("--ref") + 1], "feat-cmux-next")
        self.assertTrue(any(f"prepare_sha={SHA}" in c for c in calls))

    def test_no_cut_rc_script_and_no_rc_ref_in_the_cli(self) -> None:
        self.assertFalse((ROOT / "scripts/release/cut-rc.sh").exists())
        text = (ROOT / "scripts/cmux_release.py").read_text(encoding="utf-8")
        self.assertNotIn("cut-rc", text.replace("(no rc/* branch is cut)", ""))
        self.assertIsNone(re.search(r'f"rc/', text))

    def test_intel_tui_comes_from_the_prepare_dispatch_not_every_feat_push(self) -> None:
        # A feat-cmux-next push stays arm64-only (Leo, 2026-11-12: "WHY DO WE KEEP ... BUILDING INTEL MACS ALL THE
        # ... TIME"); a prepare that needs Intel dispatches cmux-tui-artifacts.yml rc_dry=intel on feat-cmux-next.
        text = (ROOT / ".github/workflows/cmux-tui-artifacts.yml").read_text(encoding="utf-8")
        line = next(l for l in text.splitlines() if l.strip().startswith("CMUX_TUI_DARWIN_X86_64:"))
        self.assertNotIn("github.ref == 'refs/heads/feat-cmux-next'", line)
        self.assertIn("inputs.rc_dry == 'intel'", line)
        cli = (ROOT / "scripts/cmux_release.py").read_text(encoding="utf-8")
        self.assertIn('"gh", "workflow", "run", "cmux-tui-artifacts.yml"', cli)
        self.assertIn('"-f", "rc_dry=intel"', cli)

    def test_release_workflow_and_ghostty_stage_accept_feat_cmux_next(self) -> None:
        wf = (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        self.assertIn("github.ref == 'refs/heads/main' || github.ref == 'refs/heads/feat-cmux-next' ||", wf)
        stage = (ROOT / "scripts/cmux-next/release_ghostty_stage.py").read_text(encoding="utf-8")
        self.assertIn("refs/heads/feat-cmux-next", stage)


if __name__ == "__main__":
    unittest.main()
