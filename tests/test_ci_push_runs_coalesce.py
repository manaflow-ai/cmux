#!/usr/bin/env python3
"""Base push workflows that answer every commit since their last verdict coalesce their pending push runs.

At 2026-12-11 00:52Z the controller feed listed 1235 queued cmux-linux jobs: 423 from feat-cmux-next push or dispatch
runs, 383 of them for heads a newer push had already replaced (74 merges at about 12 jobs each), and 89 main jobs, all
superseded. Each merge started its runs, which waited about 2 h for a runner, by which time newer merges existed.

The workflows in COALESCED check the range since the last commit they verified (head compile and tip compile bisect
it to the first red merge; base linux routes and names the merges since its recorded green tip; the two seeds build
only the newest tip), so a skipped head loses nothing. Each has one workflow-level group per branch for a first-attempt
push with `cancel-in-progress: false`: GitHub keeps one run going and one pending, a newer push replaces the pending
run before any of its jobs is created, and a started run always finishes. A re-run (run_attempt > 1) and a dispatch get
a group of their own, so a rescue re-run of an older push never replaces the newest pending one (cmux-next workflow
notes, note-367). When a coalesced run goes red, base-red-watch (cmuxterm-hq fleet-reconcilers, commit_bisect) bisects
the first-parent commits from the last green run to the red head, the skipped merges included, and drops the replaced
runs (no jobs) before it counts runs (COALESCED_WORKFLOWS). Leo: "good recovery and bisecting either automatically".

NEVER lists base push workflows that must see every push and so keep a group unique to each push: per-commit
publishes and deploys, nightly, and a lint scoped to each push's own diff. Adding one of them to COALESCED is refused.
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
import cmux_next_expr  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"

COALESCED = (
    "cmux-next-head-compile.yml",
    "cmux-next-tip-compile.yml",
    "cmux-next-base-linux.yml",
    "cmux-next-live-code-seed.yml",
    "cmux-next-fast-tier-seed.yml",
)
NEVER = {
    "cmux-tui-artifacts.yml": "publishes each feat-cmux-next commit's tree as immutable objects (nxdog88-v1)",
    "nightly-pr-build.yml": "nightly: never coalesced or cancelled (never-cancel-nightly)",
    "app-pointer-shadow.yml": "the NIGHTLY pointer shadow judges each commit",
    "cmux-machine-channel.yml": "deploys the Cloud machine channel; its stages coalesce per job",
    "cmux-next-web-lint.yml": "lints each push's own changed files (github.event.before); a skipped push is unlinted",
}


def load(name: str) -> dict:
    return yaml.safe_load((WORKFLOWS / name).read_text(encoding="utf-8"))


def group_of(doc: dict, **github) -> str:
    conc = doc.get("concurrency")
    group = conc.get("group") if isinstance(conc, dict) else conc
    context = {"github.event_name": "push", "github.ref": "refs/heads/feat-cmux-next",
               "github.ref_name": "feat-cmux-next", "github.sha": "a" * 40, "github.run_id": "100",
               "github.run_attempt": "1", "github.workflow": doc.get("name", ""),
               "github.repository_owner": "manaflow-ai"}
    context.update({f"github.{k}": v for k, v in github.items()})
    return str(cmux_next_expr.evaluate(str(group), context))


class PushRunsCoalesce(unittest.TestCase):
    def test_pushes_to_one_branch_share_one_group_that_never_cancels(self):
        for name in COALESCED:
            with self.subTest(workflow=name):
                doc = load(name)
                conc = doc.get("concurrency")
                self.assertIsInstance(conc, dict, "a workflow-level concurrency group")
                self.assertIs(conc.get("cancel-in-progress"), False, "a started run always finishes")
                first = group_of(doc, sha="a" * 40, run_id="100")
                self.assertEqual(first, group_of(doc, sha="b" * 40, run_id="200"),
                                 "a newer push replaces the pending one")
                self.assertIn("feat-cmux-next", first)
                self.assertNotEqual(first, group_of(doc, ref="refs/heads/main", ref_name="main"),
                                    "each branch coalesces on its own")

    def test_a_rerun_and_a_dispatch_never_replace_the_newest_pending_push(self):
        for name in COALESCED:
            with self.subTest(workflow=name):
                doc = load(name)
                push = group_of(doc)
                self.assertNotEqual(push, group_of(doc, run_attempt="2", run_id="100"), "a re-run (note-367)")
                self.assertNotEqual(group_of(doc, run_attempt="2", run_id="100"),
                                    group_of(doc, run_attempt="2", run_id="200"))
                self.assertNotEqual(group_of(doc, event_name="workflow_dispatch", run_id="300"),
                                    group_of(doc, event_name="workflow_dispatch", run_id="301"))

    def test_no_job_group_equals_the_workflow_group(self):
        # A job group equal to its own workflow's group waits for itself forever; the run group's `-run-` names
        # appear in no job group.
        for name in COALESCED:
            with self.subTest(workflow=name):
                doc = load(name)
                stem = name.rsplit(".", 1)[0]
                self.assertTrue(group_of(doc).startswith(f"{stem}-run-push-"), group_of(doc))
                for job_name, job in (doc.get("jobs") or {}).items():
                    conc = (job or {}).get("concurrency")
                    jg = str(conc.get("group") if isinstance(conc, dict) else conc or "")
                    self.assertNotIn(f"{stem}-run-", jg, job_name)

    def test_base_linux_pushes_alternate_between_two_lanes(self):
        # cmux-next base linux takes 62 to 68 min on a red base (its alone steps run on red, then the failed steps once
        # more). With one push group, a base verdict landed once per run: 2026-12-12 runs 48991046578, 48998441955 and
        # 49005353888 ended 16:38, 17:43 and 18:50Z, and the 55 push runs between them were replaced while pending.
        # A PR merged with the base after a run started waited up to two runs (about 2 h) for a verdict at or after its
        # merge base. Two lanes by run number let a second run start while one runs; base-coalesce's 30-minute window
        # still starts at most one run per window, so a verdict lands about every 30 min.
        doc = load("cmux-next-base-linux.yml")
        groups = [group_of(doc, run_number=str(n), run_id=str(1000 + n)) for n in range(1, 9)]
        self.assertEqual(len(set(groups)), 2, groups)
        self.assertEqual(groups[0::2], [groups[0]] * 4, "odd run numbers share one lane")
        self.assertEqual(groups[1::2], [groups[1]] * 4, "even run numbers share the other lane")
        for group in groups:
            self.assertTrue(group.startswith("cmux-next-base-linux-run-push-"), group)
            self.assertIn("feat-cmux-next", group)
        legs = doc["jobs"]["linux"]
        leg = legs["concurrency"]
        self.assertIs(leg.get("cancel-in-progress"), False, "a started leg always finishes")
        shard = str(leg["group"]).replace("${{ matrix.key }}", "linux-1of4")

        def leg_group(run_number: str) -> str:
            return str(cmux_next_expr.evaluate(shard, {"github.event_name": "push", "github.ref_name": "feat-cmux-next",
                                                       "github.run_number": run_number}))
        self.assertNotEqual(leg_group("7"), leg_group("8"), "each lane's legs hold their own group")
        self.assertEqual(leg_group("7"), leg_group("9"))
        self.assertEqual(leg_group("8"), leg_group("10"))

    def test_workflows_that_see_every_push_stay_per_push(self):
        self.assertFalse(set(COALESCED) & set(NEVER))
        for name, why in NEVER.items():
            with self.subTest(workflow=name, why=why):
                doc = load(name)
                self.assertNotEqual(group_of(doc, sha="a" * 40, run_id="100"),
                                    group_of(doc, sha="b" * 40, run_id="200"), why)


if __name__ == "__main__":
    unittest.main(verbosity=2)
