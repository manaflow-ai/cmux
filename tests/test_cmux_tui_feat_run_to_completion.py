#!/usr/bin/env python3
"""feat-cmux-next tree builds run to completion, then the next one builds the head current then.

Leo (2026-12-06): "let a run finish, then do the next one at the most up-to-date at that point."

1. One feat-cmux-next tree build at a time (base-coalesce.yml, until_done), and it always finishes and
   publishes: no job cancels a queued feat-cmux-next run (supersede-feat-runs is gone), tree-preflight has a
   group of its own per run (no shared feat push group to replace a waiting one), and neither inspect nor
   cmux-next-daemon-tests skips publishing because a newer push landed (tree-preflight passes no
   --trunk-tip-only).
2. When it ends, next-feat-build dispatches this workflow on feat-cmux-next with queue=true unless the head
   is still the commit just built; that dispatch joins the queue like a push (queue_dispatch), so every push
   that landed meanwhile collapses into one build of the head.
3. The nightly tick promotes the newest commit with a published tree (RFD 0021); that is the tick's, not here.

Run: python3 tests/test_cmux_tui_feat_run_to_completion.py
"""
from __future__ import annotations

import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-tui-artifacts.yml"
COALESCE = ROOT / ".github/workflows/base-coalesce.yml"
QUEUE_EXPR = "${{ github.event_name == 'workflow_dispatch' && inputs.queue == true }}"


def load(path: Path) -> dict:
    return yaml.safe_load(path.read_text(encoding="utf-8"))


def triggers(doc: dict) -> dict:
    return doc.get("on", doc.get(True))


class RunToCompletion(unittest.TestCase):
    def setUp(self) -> None:
        self.doc = load(WORKFLOW)
        self.jobs = self.doc["jobs"]
        self.text = WORKFLOW.read_text(encoding="utf-8")

    def test_no_stale_abandon_paths(self) -> None:
        self.assertNotIn("supersede-feat-runs", self.jobs)
        for name, job in self.jobs.items():
            with self.subTest(job=name):
                self.assertNotIn("supersede-feat-runs", job.get("needs", []) if isinstance(job.get("needs"), list)
                                 else [job.get("needs")])
        steps_text = yaml.safe_dump(self.jobs)
        for gone in ("--trunk-tip-only", "cmux-tui-feat-push-preflight", "cmux_tui_feat_supersede",
                     "Superseded feat-cmux-next push", "--coalesce-base"):
            with self.subTest(gone=gone):
                self.assertNotIn(gone, steps_text)

    def test_preflight_has_a_group_per_run(self) -> None:
        conc = self.jobs["tree-preflight"]["concurrency"]
        self.assertEqual(conc["group"], "${{ format('cmux-tui-preflight-{0}-{1}', github.run_id, github.run_attempt) }}")
        self.assertFalse(conc["cancel-in-progress"])

    def test_dispatch_queue_input(self) -> None:
        queue = triggers(self.doc)["workflow_dispatch"]["inputs"]["queue"]
        self.assertEqual(queue["type"], "boolean")
        self.assertFalse(queue["default"])

    def test_every_coalesce_call_passes_the_queue_flag(self) -> None:
        for name in ("coalesce", "coalesce-failed", "coalesce-ended"):
            with self.subTest(job=name):
                job = self.jobs[name]
                self.assertEqual(job["uses"], "./.github/workflows/base-coalesce.yml")
                self.assertEqual(job["with"]["queue_dispatch"], QUEUE_EXPR)

    def test_base_coalesce_takes_a_queue_dispatch_like_a_push(self) -> None:
        doc = load(COALESCE)
        self.assertFalse(triggers(doc)["workflow_call"]["inputs"]["queue_dispatch"]["default"])
        gate = "(github.event_name == 'push' || (inputs.queue_dispatch && github.event_name == 'workflow_dispatch'))"
        gated = [name for name, job in doc["jobs"].items() if gate in str(job.get("if", ""))]
        self.assertGreaterEqual(len(gated), 2, gated)

    def test_next_feat_build_follows_every_feat_build(self) -> None:
        job = self.jobs["next-feat-build"]
        self.assertEqual(sorted(job["needs"]), ["coalesce", "coalesce-ended"])
        cond = job["if"]
        for part in ("always()", "github.ref == 'refs/heads/feat-cmux-next'", "needs.coalesce.outputs.flight != ''"):
            with self.subTest(part=part):
                self.assertIn(part, cond)
        self.assertEqual(job["permissions"], {"actions": "write", "contents": "read"})
        self.assertIn("next-feat-build", self.jobs["drop-build-artifacts"]["needs"])

    def _run_step(self, head: str, sha: str) -> tuple[int, str]:
        script = self.jobs["next-feat-build"]["steps"][0]["run"]
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "gh.log"
            gh = Path(tmp) / "gh"
            gh.write_text(f'#!/bin/bash\necho "$*" >> {log}\nif [[ "$1" == api ]]; then echo "{head}"; fi\n')
            gh.chmod(gh.stat().st_mode | stat.S_IEXEC)
            env = {**os.environ, "PATH": f"{tmp}:{os.environ['PATH']}", "SHA": sha, "GH_TOKEN": "x",
                   "GITHUB_REPOSITORY": "manaflow-ai/cmux"}
            proc = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True)
            return proc.returncode, log.read_text() if log.exists() else ""

    def test_an_unchanged_head_starts_nothing(self) -> None:
        code, calls = self._run_step("a" * 40, "a" * 40)
        self.assertEqual(code, 0)
        self.assertNotIn("workflow run", calls)

    def test_a_newer_head_starts_one_queued_build(self) -> None:
        code, calls = self._run_step("b" * 40, "a" * 40)
        self.assertEqual(code, 0)
        self.assertIn("workflow run cmux-tui-artifacts.yml --repo manaflow-ai/cmux --ref feat-cmux-next -f queue=true",
                      calls)

    def test_an_unreadable_head_fails(self) -> None:
        code, calls = self._run_step("", "a" * 40)
        self.assertNotEqual(code, 0)
        self.assertNotIn("workflow run", calls)


if __name__ == "__main__":
    unittest.main(verbosity=2)
