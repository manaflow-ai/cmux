"""A pull request that only regenerates a committed output a CI check holds to its generator needs no UI look.

cmux#78596 (2026-12-09) regenerated Native/OptChat/optchat-chief/inspector/index.html alone, the Chief memory
inspector page that scripts/cmux-next/build-optchat-inspector-web.sh writes. cmux/ui-proof stayed pending on "Visual
change, no look at this head", and no look could run: hot-verify plans a build for that path and refuses --record. The
nightly's publish waited on #78596. ui_proof_verdict.CHECKED_OUTPUTS lists such outputs. A changed generator keeps the
output visual, and the generator's inputs are judged on their own.
"""

from __future__ import annotations

import os
import pathlib
import re
import sys
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import ui_proof_verdict as u  # noqa: E402

HEAD = "be536ea8e4bc66cae90c642f3073430452f399ba"
INSPECTOR = "Native/OptChat/optchat-chief/inspector/index.html"
GENERATOR = "scripts/cmux-next/build-optchat-inspector-web.sh"


class CheckedOutputsTest(unittest.TestCase):
    def test_regeneration_alone_needs_no_look(self) -> None:
        self.assertEqual(u.kind(INSPECTOR), "app")
        self.assertEqual(u.regenerated([INSPECTOR]), [INSPECTOR])
        self.assertEqual(u.affects([INSPECTOR]), "")
        self.assertEqual(u.affects([INSPECTOR, "docs/a.md", "scripts/ci/x.py"]), "")

    def test_a_changed_generator_keeps_the_output_visual(self) -> None:
        self.assertEqual(u.regenerated([INSPECTOR, GENERATOR]), [])
        self.assertEqual(u.affects([INSPECTOR, GENERATOR]), "app")

    def test_its_visual_inputs_are_judged_as_themselves(self) -> None:
        self.assertEqual(u.affects([INSPECTOR, "webviews/src/optchat-inspector/App.tsx"]), "web")
        self.assertEqual(u.affects([INSPECTOR, "Native/OptChat/x.swift"]), "app")
        # Only a listed output: another file beside it is still a visual change.
        self.assertEqual(u.affects(["Native/OptChat/optchat-chief/inspector/other.html"]), "app")

    def test_the_gate_says_why(self) -> None:
        with mock.patch.dict(os.environ, {"CI_UI_PROOF": ""}), \
                mock.patch.object(u, "changed_files", return_value=[INSPECTOR]):
            state, desc = u.gate_now("manaflow-ai/cmux", "78596", HEAD, "t", [])
        self.assertEqual(state, "success")
        self.assertTrue(desc.startswith(u.REGENERATED), desc)

    def test_the_router_posts_success_at_once(self) -> None:
        import pr_router
        repo = {"full_name": "manaflow-ai/cmux"}
        event = {"pull_request": {"draft": False, "base": {"ref": "feat-cmux-next", "repo": repo},
                                  "head": {"repo": repo}}}
        with mock.patch.dict(os.environ, {"CI_UI_PROOF": ""}):
            self.assertEqual(pr_router.ui_status(event, [INSPECTOR])[0], "success")
            self.assertEqual(pr_router.ui_status(event, [INSPECTOR, GENERATOR])[0], "pending")

    def test_every_entry_is_checked_by_ci(self) -> None:
        # The exemption holds only while CI holds the bytes: the generator has the check mode, it fails on a
        # difference, and a CI file that runs on every base push runs that exact command.
        for entry in u.CHECKED_OUTPUTS:
            with self.subTest(generator=entry["generator"]):
                generator = ROOT / entry["generator"]
                self.assertTrue(generator.is_file())
                script, _, flag = entry["check"].partition(" ")
                self.assertEqual(script, entry["generator"])
                text = generator.read_text()
                self.assertIn(flag, text)
                self.assertRegex(text, r"cmp -s[^\n]*\|\|[^\n]*exit 1")
                self.assertTrue(entry["ci"].startswith(("scripts/ci/", ".github/workflows/")))
                self.assertIn(entry["check"], (ROOT / entry["ci"]).read_text())
                for out in entry["outputs"]:
                    self.assertTrue((ROOT / out).is_file(), out)
        wf = (ROOT / ".github/workflows/web-bundle-matrix.yml").read_text()
        self.assertRegex(wf, r"(?m)^\s*push:\s*\n\s*branches:\s*\[[^\]]*feat-cmux-next")
        self.assertIn("scripts/ci/web-bundle-matrix.sh", wf)


if __name__ == "__main__":
    unittest.main()
