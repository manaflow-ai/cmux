#!/usr/bin/env python3
"""Guards for nightly-next pre-build and nightly-next-build speedups in nightly.yml."""
from __future__ import annotations

import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly.yml"


def one_line(value) -> str:
    return re.sub(r"\s+", " ", str(value or "")).strip()


def load_nightly() -> dict:
    return yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))


class NightlyPrebuildSpeedups(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.doc = load_nightly()
        cls.jobs = cls.doc["jobs"]

    def test_handoff_gate_only_runs_on_main_and_allows_skipped_in_decide_and_preflight(self) -> None:
        gate = self.jobs["nightly-handoff-gate"]
        self.assertEqual(one_line(gate.get("if")), "github.ref == 'refs/heads/main'")
        for name in ("runner-preflight", "decide"):
            cond = one_line(self.jobs[name].get("if"))
            self.assertIn("needs.nightly-handoff-gate.result == 'success'", cond)
            self.assertIn("needs.nightly-handoff-gate.result == 'skipped'", cond)
            self.assertIn("!cancelled()", cond)
        self.assertEqual(self.jobs["runner-preflight"]["if"], self.jobs["decide"]["if"])

    def test_resolve_tui_uses_sparse_mirror_checkout_in_one_job_mode(self) -> None:
        steps = self.jobs["resolve-nightly-cmux-tui-client"]["steps"]
        mirror = next(s for s in steps if s.get("id") == "mirror")
        with_block = mirror.get("with") or {}
        self.assertIs(with_block.get("keep-git"), True)
        sparse = one_line(with_block.get("sparse"))
        self.assertIn("needs.decide.outputs.one_job == 'true'", sparse)
        self.assertIn(".github", sparse)
        self.assertIn("scripts", sparse)

    def test_nightly_next_build_overlaps_bash32_and_checks_local_helper_first(self) -> None:
        for job_name in ("nightly-next-build", "nightly-next-prebuild"):
            with self.subTest(job=job_name):
                steps = self.jobs[job_name]["steps"]
                names = [str(s.get("name") or "") for s in steps]
                start = names.index("Start the bash 3.2 parse of the signing and notarize scripts")
                join = names.index("Parse signing and notarize scripts with /bin/bash 3.2")
                release = names.index("Build nightly app (Release)")
                self.assertLess(start, release)
                self.assertGreater(join, release)
                self.assertIn("background_build.py start", str(steps[start].get("run") or ""))
                self.assertIn("background_build.py join", str(steps[join].get("run") or ""))

                zig = names.index("Install Zig")
                local_helper = names.index("Reuse the validated on-host Ghostty CLI helper")
                remote_helper = names.index("Find an earlier helper with the same inputs")
                helper_cache = names.index("Cache the Ghostty CLI helper")
                self.assertLess(zig, local_helper)
                self.assertLess(local_helper, remote_helper)
                self.assertIn("helper-build.sh\" --cache-only", str(steps[local_helper].get("run") or ""))
                self.assertIn("!env.NIGHTLY_LOCAL_HELPER_HIT", one_line(steps[helper_cache].get("if")))

                web_build = next(s for s in steps if s.get("name") == "Build the web bundles (cmux-next)")
                self.assertEqual(
                    (web_build.get("env") or {}).get("WEB_BUNDLE_KEY"),
                    "${{ steps.app-web-key.outputs.key }}",
                )
                self.assertEqual(
                    (web_build.get("env") or {}).get("COLD_CACHE"),
                    "${{ needs.decide.outputs.cold_cache }}",
                )


if __name__ == "__main__":
    unittest.main()
