"""scripts/ci/head_tier.py and its use in the pr router: a draft head runs the cheap tier only."""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock
import unittest.mock
from pathlib import Path

# CI_HEAVY_AT_LAND and CI_SAME_HEAD_LAND_CARRY are on by default; tests of the other rules read decide() with them
# off (the same-head rule would read the API on every ready-to-land label), and their own tests set them.
_HEAVY_AT_LAND = unittest.mock.patch.dict(os.environ, {"CI_HEAVY_AT_LAND": "0", "CI_SAME_HEAD_LAND_CARRY": "0"})


def setUpModule() -> None:
    _HEAVY_AT_LAND.start()


def tearDownModule() -> None:
    _HEAVY_AT_LAND.stop()


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import head_tier  # noqa: E402
import pr_router  # noqa: E402

# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402

_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", str(Path(__file__).resolve().parent / "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)


def event(draft: bool, labels: tuple[str, ...] = (), action: str = "synchronize") -> dict:
    return {"action": action, "pull_request": {"draft": draft, "labels": [{"name": n} for n in labels]}}


class TierTests(unittest.TestCase):
    def test_draft_is_cheap(self) -> None:
        self.assertEqual(head_tier.tier("pull_request", event(True))[0], "cheap")

    def test_ready_is_full(self) -> None:
        self.assertEqual(head_tier.tier("pull_request", event(False))[0], "full")

    def test_full_ci_label_makes_a_draft_full(self) -> None:
        self.assertEqual(head_tier.tier("pull_request", event(True, ("full-ci",)))[0], "full")

    def test_switch_off_makes_a_draft_full(self) -> None:
        self.assertEqual(head_tier.tier("pull_request", event(True), "0")[0], "full")

    def test_other_events_and_unreadable_payloads_are_full(self) -> None:
        self.assertEqual(head_tier.tier("push", event(True))[0], "full")
        self.assertEqual(head_tier.tier("pull_request", {})[0], "full")


class RouterTests(unittest.TestCase):
    CALLEES = {
        "heavy.yml": {"types": ["opened", "synchronize", "ready_for_review"]},
        "cheap.yml": {"types": ["opened", "synchronize", "ready_for_review"], "draft": True},
    }

    def test_a_draft_starts_only_draft_callees(self) -> None:
        start, why = pr_router.route(event(True), self.CALLEES, ["a.py"])
        self.assertEqual(start, ["cheap.yml"])
        self.assertIn("ready for review", why["heavy.yml"])

    def test_marking_ready_starts_everything(self) -> None:
        start, _ = pr_router.route(event(False, action="ready_for_review"), self.CALLEES, ["a.py"])
        self.assertEqual(start, ["cheap.yml", "heavy.yml"])

    def test_full_ci_and_the_switch_start_everything_on_a_draft(self) -> None:
        self.assertEqual(pr_router.route(event(True, ("full-ci",)), self.CALLEES, ["a.py"])[0],
                         ["cheap.yml", "heavy.yml"])
        self.assertEqual(pr_router.route(event(True), self.CALLEES, ["a.py"], "0")[0], ["cheap.yml", "heavy.yml"])

    SWIFT = {"swift.yml": {"types": ["opened", "synchronize", "ready_for_review", "labeled"],
                           "paths": ["Packages/**"]}}

    def test_full_ci_still_routes_by_paths(self) -> None:
        # cmux#58044: a lane VM's land handoff adds full-ci to every PR; it started every callee whatever the paths.
        for action, added in (("synchronize", ""), ("labeled", "full-ci")):
            ev = event(False, ("full-ci",), action)
            if added:
                ev["label"] = {"name": added}
            start, why = pr_router.route(ev, self.SWIFT, ["scripts/ci/a.py"])
            self.assertEqual(start, [], action)
            self.assertIn("path filter", why["swift.yml"])
            self.assertEqual(pr_router.route(ev, self.SWIFT, ["Packages/A/b.swift"])[0], ["swift.yml"], action)

    def test_full_ci_with_unknown_files_starts_everything(self) -> None:
        self.assertEqual(pr_router.route(event(False, ("full-ci",)), self.SWIFT, None)[0], ["swift.yml"])

    def test_a_callees_own_label_still_starts_it_whatever_the_paths(self) -> None:
        callees = {"swift.yml": dict(self.SWIFT["swift.yml"], labels=["swift-ci"])}
        ev = event(False, ("swift-ci",), "labeled")
        ev["label"] = {"name": "swift-ci"}
        self.assertEqual(pr_router.route(ev, callees, ["scripts/ci/a.py"])[0], ["swift.yml"])

    def test_full_ci_beats_fast_track(self) -> None:
        old = os.environ.get("CMUX_FAST_TRACK")
        try:
            os.environ["CMUX_FAST_TRACK"] = "1"
            files = ["docs/a.md"]
            if not pr_router.fast_track.classify(files)[0]:
                self.skipTest("fast-track does not classify docs/a.md here")
            heavy = {"heavy.yml": self.CALLEES["heavy.yml"]}
            self.assertEqual(pr_router.route(event(False), heavy, files)[0], [])
            self.assertEqual(pr_router.route(event(False, ("full-ci",)), heavy, files)[0], ["heavy.yml"])
        finally:
            if old is None:
                os.environ.pop("CMUX_FAST_TRACK", None)
            else:
                os.environ["CMUX_FAST_TRACK"] = old

    def test_every_real_callee_that_skips_drafts_listens_to_ready_for_review(self) -> None:
        for name, config in pr_router.load_manifest().items():
            if not config.get("draft"):
                self.assertIn("ready_for_review", config["types"], name)


def land_event(draft: bool = False, labels: tuple[str, ...] = (), action: str = "synchronize",
               base: str = "feat-cmux-next", head_repo: str = "manaflow-ai/cmux", added: str = "") -> dict:
    ev = event(draft, labels, action)
    ev["pull_request"]["base"] = {"ref": base, "repo": {"full_name": "manaflow-ai/cmux"}}
    ev["pull_request"]["head"] = {"repo": {"full_name": head_repo}}
    if added:
        ev["label"] = {"name": added}
    return ev


class LandTierTests(unittest.TestCase):
    """The land rule: only the head handed off to land (`ready-to-land`) runs the full tier."""

    def tier(self, ev: dict, land: str = "1") -> str:
        return head_tier.tier("pull_request", ev, land_switch=land)[0]

    def test_a_ready_head_not_handed_off_is_cheap(self) -> None:
        self.assertEqual(self.tier(land_event()), "cheap")
        self.assertIn("ready-to-land", head_tier.tier("pull_request", land_event(), land_switch="1")[1])

    def test_the_land_label_and_full_ci_make_it_full(self) -> None:
        self.assertEqual(self.tier(land_event(labels=("ready-to-land",))), "full")
        self.assertEqual(self.tier(land_event(labels=("full-ci",), action="labeled", added="full-ci")), "full")

    def test_full_ci_is_one_shot_into_feat_cmux_next(self) -> None:
        """full-ci gives the full tier on its own labeled event only: a later push is cheap again (goal
        ci-runner-min-per-day-500k), unless CI_FULL_CI_ONE_SHOT=0 or the base is another branch."""
        later = land_event(labels=("full-ci",))
        self.assertEqual(self.tier(later), "cheap")
        self.assertEqual(self.tier(land_event(labels=("full-ci", "other"), action="labeled", added="other")), "cheap")
        self.assertEqual(head_tier.tier("pull_request", later, land_switch="1", one_shot="0")[0], "full")
        self.assertEqual(self.tier(land_event(labels=("full-ci",), base="main")), "full")
        self.assertEqual(self.tier(land_event(labels=("full-ci", "ready-to-land"))), "full")
        with mock.patch.dict(os.environ, {"CI_FULL_CI_ONE_SHOT": "0"}):
            self.assertTrue(head_tier.full_ci_applies(later))
        with mock.patch.dict(os.environ, {"CI_FULL_CI_ONE_SHOT": "1"}):
            self.assertFalse(head_tier.full_ci_applies(later))
            start, why = pr_router.route(later, RouterTests.CALLEES, ["a.py"], decided=("cheap", "land rule"))
            self.assertEqual(start, ["cheap.yml"])
            start, _ = pr_router.route(land_event(labels=("full-ci",), action="labeled", added="full-ci"),
                                       RouterTests.CALLEES, ["a.py"], decided=("full", "full-ci label"))
            self.assertEqual(start, ["cheap.yml", "heavy.yml"])

    def test_a_draft_stays_cheap_even_with_the_land_label(self) -> None:
        self.assertEqual(self.tier(land_event(draft=True, labels=("ready-to-land",))), "cheap")

    def test_the_switch_forks_and_other_bases_keep_the_full_tier(self) -> None:
        self.assertEqual(self.tier(land_event(), land="0"), "full")
        self.assertEqual(self.tier(land_event(head_repo="someone/cmux")), "full")
        self.assertEqual(self.tier(land_event(base="main")), "full")
        self.assertEqual(head_tier.tier("pull_request", land_event())[0], "full")  # land_switch defaults off

    def test_a_ready_pr_naming_a_leo_ask_is_handed_off_from_its_first_head(self) -> None:
        # The ask rule: an ask PR runs the landing tier at open, not only once ready-to-land is added.
        ev = land_event(action="opened")
        ev["pull_request"]["body"] = "Leo asked for this (ask-dccba52b6f)."
        decided = head_tier.tier("pull_request", ev, land_switch="1")
        self.assertEqual(decided[0], "full")
        self.assertIn("Leo ask", decided[1])
        # With the hourly full tier rule (production: CI_LAND_FULL_PER_PR=0) it lands on the affected tier, as a
        # ready-to-land head does, and cmux/land-tier is success at once.
        decided = head_tier.tier("pull_request", ev, land_switch="1", land_full_switch="0")
        labelled = head_tier.tier("pull_request", land_event(labels=("ready-to-land",)), land_switch="1",
                                  land_full_switch="0")
        self.assertEqual(decided[0], labelled[0])
        self.assertTrue(head_tier.land_affected(decided))
        old = os.environ.get("CI_LAND_TIER")
        try:
            os.environ["CI_LAND_TIER"] = "1"
            self.assertEqual(pr_router.land_status(ev, decided), "success")
        finally:
            if old is None:
                os.environ.pop("CI_LAND_TIER", None)
            else:
                os.environ["CI_LAND_TIER"] = old

    def test_the_ask_rule_needs_an_ask_id_a_ready_pr_and_its_switch(self) -> None:
        def ev(body: object, draft: bool = False) -> dict:
            e = land_event(draft=draft, action="opened")
            e["pull_request"]["body"] = body
            return e
        self.assertEqual(self.tier(ev("no ask here; task-0123456789; ask-xyz")), "cheap")
        self.assertEqual(self.tier(ev(None)), "cheap")
        self.assertEqual(self.tier(ev("mask-0123456789")), "cheap")  # a word that only ends in ask- is not an id
        self.assertEqual(self.tier(ev("ask-0123456789", draft=True)), "cheap")
        self.assertFalse(head_tier.for_ask(ev("ask-0123456789"), switch="0"))
        self.assertTrue(head_tier.for_ask(ev("ask-0123456789"), switch="1"))
        old = os.environ.get("CI_ASK_LANDING")
        try:
            os.environ["CI_ASK_LANDING"] = "0"
            self.assertEqual(self.tier(ev("ask-0123456789")), "cheap")
        finally:
            if old is None:
                os.environ.pop("CI_ASK_LANDING", None)
            else:
                os.environ["CI_ASK_LANDING"] = old

    def test_the_ask_rule_hands_off_only_the_head_at_open_or_ready_never_a_later_push(self) -> None:
        # lane-9's CI-minutes goal: a push after open must not pay the landing tier again; it waits for ready-to-land.
        for action in ("opened", "reopened", "ready_for_review"):
            e = land_event(action=action)
            e["pull_request"]["body"] = "ask-dccba52b6f"
            self.assertTrue(head_tier.for_ask(e, switch="1"), action)
            self.assertEqual(self.tier(e), "full", action)
        for action in ("synchronize", "edited", "labeled"):
            e = land_event(action=action)
            e["pull_request"]["body"] = "ask-dccba52b6f"
            self.assertFalse(head_tier.for_ask(e, switch="1"), action)
        e = land_event(action="synchronize")
        e["pull_request"]["body"] = "ask-dccba52b6f"
        self.assertEqual(self.tier(e), "cheap")
        e = land_event(action="synchronize", labels=("ready-to-land",))
        e["pull_request"]["body"] = "ask-dccba52b6f"
        self.assertEqual(self.tier(e), "full")  # the label still hands a later push off, as for any PR

    def test_decide_reads_the_switch_from_the_environment(self) -> None:
        old = os.environ.get("CI_LAND_TIER")
        try:
            os.environ["CI_LAND_TIER"] = "0"
            self.assertEqual(head_tier.decide("pull_request", land_event())[0], "full")
            os.environ["CI_LAND_TIER"] = "1"
            self.assertEqual(head_tier.decide("pull_request", land_event())[0], "cheap")
        finally:
            if old is None:
                os.environ.pop("CI_LAND_TIER", None)
            else:
                os.environ["CI_LAND_TIER"] = old

    def test_heavy_at_land_off_changes_nothing(self) -> None:
        for ev in (land_event(), land_event(labels=("full-ci",)), land_event(base="lane/other"),
                   land_event(labels=("full-ci",), action="labeled", added="full-ci"), land_event(draft=True),
                   land_event(head_repo="someone/fork")):
            self.assertEqual(head_tier.tier("pull_request", ev, land_switch="1"),
                             head_tier.tier("pull_request", ev, land_switch="1", heavy_at_land_switch="0"))

    def test_heavy_at_land_runs_the_full_tier_only_on_the_handoff_event(self) -> None:
        # one_shot="0": the later push keeps a sticky full-ci label meaning full, so heavy-at-land is what makes it cheap.
        on = {"land_switch": "1", "heavy_at_land_switch": "1", "one_shot": "0"}
        handoff = land_event(labels=("full-ci",), action="labeled", added="full-ci")
        self.assertEqual(head_tier.tier("pull_request", handoff, **on)[0], "full")
        later = head_tier.tier("pull_request", land_event(labels=("full-ci",)), **on)
        self.assertEqual(later[0], "cheap")
        self.assertIn(head_tier.HEAVY_AT_LAND_REASON, later[1])
        self.assertEqual(head_tier.tier("pull_request", land_event(base="lane/other"), **on)[0], "cheap")
        self.assertEqual(head_tier.tier("pull_request", land_event(head_repo="someone/fork"), **on)[0], "full")
        self.assertEqual(head_tier.tier("push", {}, **on)[0], "full")
        self.assertEqual(head_tier.tier("pull_request", land_event(), **on),
                         head_tier.tier("pull_request", land_event(), land_switch="1"))

    def test_decide_reads_heavy_at_land_from_the_environment(self) -> None:
        ev = land_event(labels=("full-ci",))
        with unittest.mock.patch.dict(os.environ, {"CI_HEAVY_AT_LAND": "1", "CI_IDLE_BASE_MERGE_SKIP": "0",
                                                   "CI_SYNC_MERGE_CHEAP": "0", "CI_GREEN_BASE_MERGE_SKIP": "0",
                                                   "CI_LAND_CARRY": "0", "CI_FULL_CI_ONE_SHOT": "0"}):
            self.assertEqual(head_tier.decide("pull_request", ev)[0], "cheap")
        with unittest.mock.patch.dict(os.environ, {"CI_HEAVY_AT_LAND": "0", "CI_FULL_CI_ONE_SHOT": "0"}):
            self.assertEqual(head_tier.decide("pull_request", ev)[0], "full")

    def test_heavy_at_land_is_on_when_the_variable_is_unset(self) -> None:
        ev = land_event(labels=("full-ci",))
        with unittest.mock.patch.dict(os.environ, {"CI_IDLE_BASE_MERGE_SKIP": "0", "CI_SYNC_MERGE_CHEAP": "0",
                                                   "CI_GREEN_BASE_MERGE_SKIP": "0", "CI_LAND_CARRY": "0"}):
            os.environ.pop("CI_HEAVY_AT_LAND", None)
            self.assertEqual(head_tier.decide("pull_request", ev)[0], "cheap")
        for workflow in ("ci.yml", "cmux-next.yml", "cmux-tui-spec.yml", "pr-router.yml"):
            text = (ROOT / ".github" / "workflows" / workflow).read_text()
            self.assertIn("CI_HEAVY_AT_LAND: ${{ vars.CI_HEAVY_AT_LAND || '1' }}", text, workflow)

    def test_the_router_starts_only_cheap_callees_then_everything_on_the_land_label(self) -> None:
        ev = land_event()
        start, why = pr_router.route(ev, RouterTests.CALLEES, ["a.py"], decided=head_tier.tier(
            "pull_request", ev, land_switch="1"))
        self.assertEqual(start, ["cheap.yml"])
        self.assertIn("ready-to-land", why["heavy.yml"])
        ev = land_event(labels=("ready-to-land",), action="labeled", added="ready-to-land")
        start, _ = pr_router.route(ev, RouterTests.CALLEES, ["a.py"], decided=head_tier.tier(
            "pull_request", ev, land_switch="1"))
        self.assertEqual(start, ["cheap.yml", "heavy.yml"])

    def test_full_ci_added_is_the_land_handoff_from_a_lane_vm(self) -> None:
        # A lane VM's broker never sets ready-to-land (autoland's queue) but lets a lane add full-ci, so land-judge's
        # land_tier asks with full-ci there: the same head must run the full tier and flip cmux/land-tier to success.
        ev = land_event(labels=("full-ci",), action="labeled", added="full-ci")
        decided = head_tier.tier("pull_request", ev, land_switch="1")
        start, _ = pr_router.route(ev, RouterTests.CALLEES, ["a.py"], decided=decided)
        self.assertEqual(start, ["cheap.yml", "heavy.yml"])
        old = os.environ.get("CI_LAND_TIER")
        try:
            os.environ["CI_LAND_TIER"] = "1"
            self.assertEqual(pr_router.land_status(ev, decided), "success")
        finally:
            if old is None:
                os.environ.pop("CI_LAND_TIER", None)
            else:
                os.environ["CI_LAND_TIER"] = old

    def test_full_ci_added_then_taken_off_runs_the_land_tier(self) -> None:
        # land-judge's full-ci pulse on a lane VM (add, then remove a second later) on a ready-to-land head into
        # feat-cmux-next is the land's own handoff (the land pulse rule): it routes as ready-to-land added, the
        # affected land tier, whose cmux/land-tier is success. It once ran the full tier (cmux#52441); with
        # CI_FULL_CI_LAND_PULSE=0 it still does.
        ev = land_event(labels=("ready-to-land",), action="labeled", added="full-ci")
        self.assertTrue(head_tier.land_pulse(ev, "1"))
        with unittest.mock.patch.dict(os.environ, {"CI_FULL_CI_LAND_PULSE": "1", "CI_LAND_TIER": "1"}):
            decided = head_tier.tier("pull_request", ev, land_switch="1", land_full_switch="0")
            self.assertTrue(head_tier.land_affected(decided), decided)
            self.assertEqual(pr_router.land_status(ev, decided), "success")
            self.assertEqual(head_tier.labels_of(ev), {"ready-to-land"})
            self.assertFalse(head_tier.full_ci_applies(ev))
            # it routes exactly as ready-to-land added at this head does
            added = land_event(labels=("ready-to-land",), action="labeled", added="ready-to-land")
            want = head_tier.tier("pull_request", added, land_switch="1", land_full_switch="0")
            self.assertEqual(decided, want)
            self.assertEqual(pr_router.route(ev, RouterTests.CALLEES, ["a.py"], decided=decided),
                             pr_router.route(added, RouterTests.CALLEES, ["a.py"], decided=want))
            # a full-ci still on when GitHub built the payload (kept on purpose) is the full tier, as before
            kept = land_event(labels=("ready-to-land", "full-ci"), action="labeled", added="full-ci")
            self.assertFalse(head_tier.land_pulse(kept))
            self.assertEqual(head_tier.tier("pull_request", kept, land_switch="1", land_full_switch="0"),
                             ("full", "full-ci label"))
        with unittest.mock.patch.dict(os.environ, {"CI_FULL_CI_LAND_PULSE": "0"}):
            decided = head_tier.tier("pull_request", ev, land_switch="1", land_full_switch="0")
            self.assertEqual(decided, ("full", "full-ci label"))
            self.assertEqual(head_tier.labels_of(ev), {"ready-to-land", "full-ci"})
        # only a labeled event adds its label: an unlabeled full-ci is gone
        gone = land_event(labels=("ready-to-land",), action="unlabeled", added="full-ci")
        self.assertEqual(head_tier.labels_of(gone), {"ready-to-land"})

    def test_the_route_job_runs_on_full_ci_added_and_skips_other_labels(self) -> None:
        text = (ROOT / ".github" / "workflows" / "pr-router.yml").read_text()
        cond = re.search(r"^    if: \$\{\{ (.*) \}\}$", text.split("  route:", 1)[1], re.M).group(1)
        group = re.search(r"^  group: (.*)$", text, re.M).group(1)

        def ev(expr: str, action: str, label: str) -> object:
            # GitHub's expression functions as Python ones, so nested format() calls (cmux#76313's group) evaluate.
            values = {"github.event_name": "pull_request", "github.event.pull_request.base.ref": "feat-cmux-next",
                      "github.event.action": action, "github.event.label.name": label,
                      "github.event.pull_request.number": "7", "github.run_id": "99",
                      "github.event.pull_request.head.sha": "sha1"}
            names = {"format": lambda fmt, *args: fmt.format(*("" if a is None else a for a in args)),
                     "contains": lambda hay, needle: hay is not None and needle in hay,
                     "fromJSON": json.loads,
                     "startsWith": lambda text, prefix: str(text or "").startswith(prefix)}
            refs: dict[str, object] = {}

            def ref(m: re.Match) -> str:
                key = f"_r{len(refs)}"
                refs[key] = values.get(m.group(0))  # unset vars and other event fields read as null
                return key

            expr = re.sub(r"\b(?:github|vars)\.[\w.]+", ref, expr)
            expr = expr.replace("&&", " and ").replace("||", " or ").replace("!=", " __NE__ ")
            expr = expr.replace("!", " not ").replace(" __NE__ ", " != ")
            return eval(expr, {"__builtins__": {}}, {**names, **refs})  # noqa: S307 - our own workflow's expression

        # Removing a label routes nothing (pr-router takes no `unlabeled` event either; the shared label guard,
        # tests/test_ci_label_events_skip_full_ci.py, skips removing a coverage label in every workflow).
        for action, label, routes in (("labeled", "ready-to-land", True), ("labeled", "full-ci", True),
                                      ("unlabeled", "ready-to-land", False), ("unlabeled", "full-ci", False),
                                      ("labeled", "risk:low", False), ("synchronize", "", True)):
            with self.subTest(action=action, label=label):
                self.assertEqual(bool(ev(cond, action, label)), routes)
                # A routed label shares the head's group (it supersedes the cheap run); another gets its own.
                parts = re.findall(r"\$\{\{ (.*?) \}\}", group)
                own = any(isinstance(ev(p, action, label), str) and "-label-" in ev(p, action, label) for p in parts)
                self.assertEqual(own, action in ("labeled", "unlabeled") and not routes)

    def test_the_land_status(self) -> None:
        old = os.environ.get("CI_LAND_TIER")
        try:
            os.environ["CI_LAND_TIER"] = "1"
            self.assertEqual(pr_router.land_status(land_event(), ("cheap", "")), "pending")
            self.assertEqual(pr_router.land_status(land_event(), ("none", "")), "pending")
            self.assertEqual(pr_router.land_status(land_event(labels=("ready-to-land",)), ("full", "")), "success")
            self.assertEqual(pr_router.land_status(land_event(draft=True), ("cheap", "")), "")
            self.assertEqual(pr_router.land_status(land_event(head_repo="someone/cmux"), ("full", "")), "")
            os.environ["CI_LAND_TIER"] = "0"
            self.assertEqual(pr_router.land_status(land_event(), ("full", "")), "")
        finally:
            if old is None:
                os.environ.pop("CI_LAND_TIER", None)
            else:
                os.environ["CI_LAND_TIER"] = old

    def test_a_head_with_nothing_to_compile_carries_the_land_tier_at_once(self) -> None:
        # Leo, 2026-12-08: "Ok then we should make things obvious/not have it be needed when it won't need a compile".
        # cmux#77413 (two scripts/measure files) waited on the cheap tier's pending with no job left to run.
        old = os.environ.pop("CI_LAND_COMPILE_FREE", None)
        try:
            free = pr_router.land_status_compile_free
            for files in (["scripts/measure/ui-edit-rebuild.py", "scripts/measure/ui-edit-rebuild.sh"],
                          ["docs/ci/land-tier.md"], ["plans/x.md", "tests/test_x.py"]):
                with self.subTest(files=files):
                    status, desc = free(land_event(), files, "pending")
                    self.assertEqual(status, "success")
                    self.assertIn("Nothing here compiles", desc)
                    self.assertLessEqual(len(desc), 140)  # GitHub's status description cap
            # Anything a build reads keeps the land tier: Swift, a mix, a workflow, CI code, a package's Tests, web.
            for files in (["Sources/App.swift"], ["docs/a.md", "Sources/b.swift"], [".github/workflows/x.yml"],
                          ["scripts/ci/pr_router.py"], ["Packages/Foo/Tests/FooTests/a.swift"], ["web/app/page.tsx"],
                          [], None):
                with self.subTest(files=files):
                    self.assertEqual(free(land_event(), files, "pending"), ("pending", ""))
            # Never turns a success or no status into anything else.
            self.assertEqual(free(land_event(), ["docs/a.md"], "success"), ("success", ""))
            self.assertEqual(free(land_event(), ["docs/a.md"], ""), ("", ""))
            os.environ["CI_LAND_COMPILE_FREE"] = "0"
            self.assertEqual(free(land_event(), ["docs/a.md"], "pending"), ("pending", ""))
        finally:
            if old is None:
                os.environ.pop("CI_LAND_COMPILE_FREE", None)
            else:
                os.environ["CI_LAND_COMPILE_FREE"] = old

    def test_a_landing_head_runs_the_affected_tier_unless_the_switch_restores_the_full_tier(self) -> None:
        landing = land_event(labels=("ready-to-land",))
        decided = head_tier.tier("pull_request", landing, land_switch="1", land_full_switch="0")
        self.assertEqual(decided[0], "cheap")
        self.assertTrue(head_tier.land_affected(decided))
        self.assertIn("CI_LAND_FULL_PER_PR=1", decided[1])
        self.assertEqual(head_tier.tier("pull_request", landing, land_switch="1", land_full_switch="1")[0], "full")
        # full-ci's own labeled event still gives the full tier; the land rule off, a fork or another base keeps it too.
        self.assertEqual(head_tier.tier("pull_request", land_event(labels=("ready-to-land", "full-ci"), action="labeled",
                                                                   added="full-ci"),
                                        land_switch="1", land_full_switch="0")[0], "full")
        for ev, land in ((landing, "0"), (land_event(labels=("ready-to-land",), head_repo="x/cmux"), "1"),
                         (land_event(labels=("ready-to-land",), base="main"), "1")):
            self.assertEqual(head_tier.tier("pull_request", ev, land_switch=land, land_full_switch="0")[0], "full")
        # A head not handed off keeps the land rule's own cheap tier, never land_affected.
        self.assertFalse(head_tier.land_affected(head_tier.tier("pull_request", land_event(), land_switch="1",
                                                                land_full_switch="0")))

    def test_land_ask_rule_a_later_push_of_a_landing_pr_runs_the_cheap_tier_until_land_pulses(self) -> None:
        # 11-28 02Z..05Z: heads of ready-to-land PRs that a later head replaced ran the landing tier (ios fast
        # verdict, landing gates) about 2.6k runner-min in 3 h. Only the head land pulses runs it now.
        push = land_event(labels=("ready-to-land",))
        own = {"base_merge_only": False, "by_github": False}
        decided = head_tier.tier("pull_request", push, facts=own, land_switch="1", land_full_switch="0",
                                 land_ask_switch="1")
        self.assertEqual(decided[0], "cheap")
        self.assertFalse(head_tier.land_affected(decided))
        self.assertIn("CI_LAND_TIER_AT_ASK=0", decided[1])
        old = os.environ.get("CI_LAND_TIER")
        try:
            os.environ["CI_LAND_TIER"] = "1"
            self.assertEqual(pr_router.land_status(push, decided), "pending")
        finally:
            if old is None:
                os.environ.pop("CI_LAND_TIER", None)
            else:
                os.environ["CI_LAND_TIER"] = old
        start, _ = pr_router.route(push, RouterTests.CALLEES, ["a.py"], decided=decided)
        self.assertEqual(start, ["cheap.yml"])
        # An agent's own git merge of the base is a later push too.
        agent_merge = {"base_merge_only": True, "by_github": False}
        self.assertFalse(head_tier.land_affected(head_tier.tier(
            "pull_request", push, facts=agent_merge, land_switch="1", land_full_switch="0", land_ask_switch="1")))
        # Land's own update-branch (a base merge GitHub made), the pulse itself, unread facts and the switch off
        # keep the affected landing tier.
        github_merge = {"base_merge_only": True, "by_github": True}
        pulse = land_event(labels=("ready-to-land",), action="labeled", added="ready-to-land")
        for ev, facts, switch in ((push, github_merge, "1"), (pulse, own, "1"), (push, None, "1"), (push, own, "0")):
            with self.subTest(action=ev["action"], facts=facts, switch=switch):
                self.assertTrue(head_tier.land_affected(head_tier.tier(
                    "pull_request", ev, facts=facts, land_switch="1", land_full_switch="0", land_ask_switch=switch)))
        # full-ci's own labeled event and CI_LAND_FULL_PER_PR=1 keep the full tier.
        self.assertEqual(head_tier.tier("pull_request", push, facts=own, land_switch="1", land_full_switch="1",
                                        land_ask_switch="1")[0], "full")

    def test_land_ask_rule_reads_its_switch_from_the_environment(self) -> None:
        push = land_event(labels=("ready-to-land",))
        old = os.environ.get("CI_LAND_TIER_AT_ASK")
        try:
            os.environ.pop("CI_LAND_TIER_AT_ASK", None)
            self.assertTrue(head_tier.land_ask_rule_applies(push))
            os.environ["CI_LAND_TIER_AT_ASK"] = "0"
            self.assertFalse(head_tier.land_ask_rule_applies(push))
        finally:
            if old is None:
                os.environ.pop("CI_LAND_TIER_AT_ASK", None)
            else:
                os.environ["CI_LAND_TIER_AT_ASK"] = old
        self.assertFalse(head_tier.land_ask_rule_applies(land_event(labels=("ready-to-land",), action="labeled",
                                                                   added="ready-to-land"), "1"))
        self.assertFalse(head_tier.land_ask_rule_applies(land_event(), "1"))

    def test_decide_reads_ci_land_full_per_pr_unset_as_the_affected_tier(self) -> None:
        keys = ("CI_LAND_TIER", "CI_LAND_FULL_PER_PR")
        old = {key: os.environ.get(key) for key in keys}
        landing = land_event(labels=("ready-to-land",))
        try:
            os.environ["CI_LAND_TIER"] = "1"
            os.environ.pop("CI_LAND_FULL_PER_PR", None)
            self.assertEqual(head_tier.decide("pull_request", landing)[0], "cheap")
            os.environ["CI_LAND_FULL_PER_PR"] = "0"
            self.assertEqual(head_tier.decide("pull_request", landing)[0], "cheap")
            os.environ["CI_LAND_FULL_PER_PR"] = "1"
            self.assertEqual(head_tier.decide("pull_request", landing)[0], "full")
        finally:
            for key, value in old.items():
                if value is None:
                    os.environ.pop(key, None)
                else:
                    os.environ[key] = value

    def test_the_affected_landing_head_starts_cheap_callees_and_posts_land_tier_success(self) -> None:
        ev = land_event(labels=("ready-to-land",), action="labeled", added="ready-to-land")
        decided = head_tier.tier("pull_request", ev, land_switch="1", land_full_switch="0")
        start, why = pr_router.route(ev, RouterTests.CALLEES, ["a.py"], decided=decided)
        self.assertEqual(start, ["cheap.yml"])
        self.assertIn("heavy.yml", why)
        old = os.environ.get("CI_LAND_TIER")
        try:
            os.environ["CI_LAND_TIER"] = "1"
            self.assertEqual(pr_router.land_status(ev, decided), "success")
            self.assertEqual(pr_router.land_status(land_event(), head_tier.tier(
                "pull_request", land_event(), land_switch="1", land_full_switch="0")), "pending")
        finally:
            if old is None:
                os.environ.pop("CI_LAND_TIER", None)
            else:
                os.environ["CI_LAND_TIER"] = old

    def test_eager_pulse_routes_as_the_landing_tier(self) -> None:
        # Leo, 2026-12-04, on cmux/land-tier pending "Cheap tier: the full tier runs when ready-to-land or full-ci is
        # added": "but why not just... have that go asap?". Before: next-autoland's full-ci pulse on a ready head
        # nobody had queued ran the whole full tier (or nothing pulsed at all). After: it routes as ready-to-land added
        # (the affected landing tier, cmux/land-tier success), with no merge intent left on the PR.
        def pulse(sender: str = "cmux-bot[bot]", **kw) -> dict:
            ev = land_event(action="labeled", added="full-ci", **kw)
            ev["sender"] = {"login": sender}
            return ev
        with unittest.mock.patch.dict(os.environ, {"CI_LAND_TIER": "1"}):
            os.environ.pop("CMUX_CI_LAND_TIER_EAGER", None)
            os.environ.pop("CI_LAND_TIER_EAGER_PULSERS", None)
            ev = pulse()
            self.assertTrue(head_tier.eager_pulse(ev))
            self.assertEqual(head_tier.labels_of(ev), set())
            self.assertFalse(head_tier.full_ci_applies(ev))
            decided = head_tier.tier("pull_request", ev, land_switch="1", land_full_switch="0")
            self.assertTrue(head_tier.land_affected(decided), decided)
            self.assertEqual(pr_router.land_status(ev, decided), "success")
            added = land_event(labels=("ready-to-land",), action="labeled", added="ready-to-land")
            want = head_tier.tier("pull_request", added, land_switch="1", land_full_switch="0")
            self.assertEqual(decided, want)
            self.assertEqual(pr_router.route(ev, RouterTests.CALLEES, ["a.py"], decided=decided),
                             pr_router.route(added, RouterTests.CALLEES, ["a.py"], decided=want))
            # anyone else's pulse (land-judge's lane fallback through lane-gh-broker), a full-ci kept on, a draft,
            # another base, a fork, or the switch off: the full tier (or the draft's cheap tier), as before
            for name, ev2, env in (
                    ("lane broker", pulse("lane-gh-broker[bot]"), {}),
                    ("no sender", land_event(action="labeled", added="full-ci"), {}),
                    ("kept on", pulse(labels=("full-ci",)), {}),
                    ("draft", pulse(draft=True), {}),
                    ("other base", pulse(base="main"), {}),
                    ("fork", pulse(head_repo="someone/fork"), {}),
                    ("switch off", pulse(), {"CMUX_CI_LAND_TIER_EAGER": "0"})):
                with self.subTest(name), unittest.mock.patch.dict(os.environ, env):
                    self.assertFalse(head_tier.eager_pulse(ev2))
                    self.assertFalse(head_tier.land_affected(
                        head_tier.tier("pull_request", ev2, land_switch="1", land_full_switch="0")))
            # the senders are a switch too
            with unittest.mock.patch.dict(os.environ, {"CI_LAND_TIER_EAGER_PULSERS": "other[bot]"}):
                self.assertFalse(head_tier.eager_pulse(pulse()))
                self.assertTrue(head_tier.eager_pulse(pulse("other[bot]")))

    def test_full_ci_without_ready_to_land_or_off_feat_is_still_the_full_tier(self) -> None:
        # The land pulse rule only reads land's handoff: a full-ci added to a feat PR without ready-to-land, or into
        # another base, is a request for the full tier, as before (cmux#53671 read the pulse's own label).
        with unittest.mock.patch.dict(os.environ, {"CI_FULL_CI_LAND_PULSE": "1"}):
            for ev in (land_event(action="labeled", added="full-ci"),
                       land_event(labels=("ready-to-land",), action="labeled", added="full-ci", base="main"),
                       land_event(labels=("ready-to-land",), action="labeled", added="full-ci",
                                  head_repo="someone/fork")):
                self.assertFalse(head_tier.land_pulse(ev))
                self.assertIn("full-ci", head_tier.labels_of(ev))
            ev = land_event(action="labeled", added="full-ci")
            decided = head_tier.tier("pull_request", ev, land_switch="1", land_full_switch="0")
            self.assertEqual(decided, ("full", "full-ci label"))
            start, _ = pr_router.route(ev, RouterTests.CALLEES, ["a.py"], decided=decided)
            self.assertIn("heavy.yml", start)
        # Only a `labeled` event adds its label: an unlabeled full-ci is gone.
        gone = land_event(labels=("ready-to-land",), action="unlabeled", added="full-ci")
        self.assertEqual(head_tier.labels_of(gone), {"ready-to-land"})
        self.assertEqual(head_tier.tier("pull_request", gone, land_switch="1", land_full_switch="0")[0], "cheap")

    def test_the_land_label_overrides_the_idle_skip(self) -> None:
        facts = {"base_merge_only": True, "own_last": 0}
        self.assertEqual(head_tier.tier("pull_request", land_event(), facts=facts, now=10 * 86400,
                                        land_switch="1")[0], "none")
        self.assertEqual(head_tier.tier("pull_request", land_event(labels=("ready-to-land",)), facts=facts,
                                        now=10 * 86400, land_switch="1")[0], "full")


DAY = 24 * 3600


class BranchRepo(unittest.TestCase):
    """A real repository: a branch with its own commit, then two base merges on top."""

    def git(self, *args: str, when: int | None = None) -> str:
        env = git_fixture_env.fixture_env()
        if when is not None:
            env.update(GIT_AUTHOR_DATE=f"{when} +0000", GIT_COMMITTER_DATE=f"{when} +0000")
        return subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false",
                               *args], cwd=self.dir, env=env, check=True, capture_output=True,
                              text=True).stdout.strip()

    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = self.tmp.name
        self.now = 1_800_000_000
        git_fixture_env.init_repo(self.dir, "-b", "feat-cmux-next")
        self.git("commit", "-q", "--allow-empty", "-m", "base", when=self.now - 10 * DAY)
        self.git("checkout", "-q", "-b", "lane/x")
        self.git("commit", "-q", "--allow-empty", "-m", "own work", when=self.now - 3 * DAY)
        self.own = self.git("rev-parse", "HEAD")
        self.git("checkout", "-q", "feat-cmux-next")
        self.git("commit", "-q", "--allow-empty", "-m", "base moves", when=self.now - 2 * DAY)
        self.git("checkout", "-q", "lane/x")
        self.git("merge", "-q", "--no-ff", "-m", "Merge branch 'feat-cmux-next' into lane/x", "feat-cmux-next",
                 when=self.now - 2 * DAY)
        self.git("checkout", "-q", "feat-cmux-next")
        self.git("commit", "-q", "--allow-empty", "-m", "base moves again", when=self.now - 60)
        self.git("checkout", "-q", "lane/x")
        self.git("merge", "-q", "--no-ff", "-m", "Merge remote-tracking branch 'origin/feat-cmux-next' into lane/x",
                 "feat-cmux-next", when=self.now - 30)
        self.head = self.git("rev-parse", "HEAD")
        self.cwd = os.getcwd()
        os.chdir(self.dir)

    def tearDown(self) -> None:
        os.chdir(self.cwd)
        self.tmp.cleanup()

    @staticmethod
    def event(sha: str, action: str = "synchronize", labels: tuple[str, ...] = ()) -> dict:
        return {"action": action, "pull_request": {"draft": False, "head": {"sha": sha},
                                                   "base": {"ref": "feat-cmux-next"},
                                                   "labels": [{"name": n} for n in labels]}}



class IdleTests(BranchRepo):
    def test_two_base_merges_on_a_branch_idle_three_days_run_nothing(self) -> None:
        facts = head_tier.head_facts(self.event(self.head))
        self.assertEqual(facts, {"base_merge_only": True, "own_last": self.now - 3 * DAY, "by_github": False,
                                 "previous": self.git("rev-parse", "HEAD^1"),
                                 "base_parent": self.git("rev-parse", "HEAD^2")})
        self.assertEqual(head_tier.tier("pull_request", self.event(self.head), facts=facts, now=self.now)[0], "none")

    def test_a_recent_own_commit_is_not_idle(self) -> None:
        facts = head_tier.head_facts(self.event(self.head))
        self.assertEqual(head_tier.tier("pull_request", self.event(self.head), facts=facts,
                                        now=self.now - 2 * DAY - 60, sync_switch="0")[0], "full")

    def test_a_local_base_merge_on_an_active_branch_runs_the_cheap_tier(self) -> None:
        facts = head_tier.head_facts(self.event(self.head))
        fresh = self.now - 3 * DAY + 3600  # the branch's own last commit is an hour old: not idle
        got = head_tier.tier("pull_request", self.event(self.head), facts=facts, now=fresh)
        self.assertEqual(got[0], "cheap", got)
        self.assertEqual(head_tier.tier("pull_request", self.event(self.head), facts=facts, now=fresh,
                                        sync_switch="0")[0], "full")
        self.assertEqual(head_tier.tier("pull_request", self.event(self.head, labels=("full-ci",)), facts=facts,
                                        now=fresh)[0], "cheap")  # full-ci is one-shot into feat-cmux-next
        self.assertEqual(head_tier.tier("pull_request", self.event(self.head, labels=("full-ci",)), facts=facts,
                                        now=fresh, one_shot="0")[0], "full")
        self.assertEqual(head_tier.tier("pull_request", self.event(self.head, "ready_for_review"), facts=facts,
                                        now=fresh)[0], "full")

    def test_a_merge_github_made_keeps_the_full_tier(self) -> None:
        self.git("checkout", "-q", "feat-cmux-next")
        self.git("commit", "-q", "--allow-empty", "-m", "base moves a third time", when=self.now - 20)
        self.git("checkout", "-q", "lane/x")
        env = git_fixture_env.fixture_env()
        env.update(GIT_COMMITTER_NAME="GitHub", GIT_COMMITTER_EMAIL="noreply@github.com",
                   GIT_COMMITTER_DATE=f"{self.now - 10} +0000", GIT_AUTHOR_DATE=f"{self.now - 10} +0000")
        subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", "merge", "-q", "--no-ff", "-m",
                        "Merge branch 'feat-cmux-next' into lane/x", "feat-cmux-next"],
                       cwd=self.dir, env=env, check=True, capture_output=True)
        head = self.git("rev-parse", "HEAD")
        facts = head_tier.head_facts(self.event(head))
        self.assertEqual(facts, {"base_merge_only": True, "own_last": self.now - 3 * DAY, "by_github": True,
                                 "previous": self.git("rev-parse", "HEAD^1"),
                                 "base_parent": self.git("rev-parse", "HEAD^2")})
        self.assertEqual(head_tier.tier("pull_request", self.event(head), facts=facts,
                                        now=self.now - 3 * DAY + 3600)[0], "full")

    def test_an_own_commit_head_is_full(self) -> None:
        facts = head_tier.head_facts(self.event(self.own))
        self.assertEqual(facts, {"base_merge_only": False, "own_last": None, "by_github": False})
        self.assertEqual(head_tier.tier("pull_request", self.event(self.own), facts=facts, now=self.now)[0], "full")

    def test_full_ci_the_switch_and_other_actions_override(self) -> None:
        facts = head_tier.head_facts(self.event(self.head))
        tier = head_tier.tier
        self.assertEqual(tier("pull_request", self.event(self.head, labels=("full-ci",)), facts=facts,
                              now=self.now, one_shot="0")[0], "full")
        self.assertEqual(tier("pull_request", self.event(self.head, labels=("full-ci",)), facts=facts,
                              now=self.now)[0], "none")  # one-shot: a later idle base merge runs nothing
        self.assertEqual(tier("pull_request", self.event(self.head), facts=facts, now=self.now, idle_switch="0",
                              sync_switch="0")[0], "full")
        self.assertEqual(tier("pull_request", self.event(self.head, "ready_for_review"), facts=facts,
                              now=self.now)[0], "full")
        self.assertIsNone(head_tier.head_facts(self.event(self.head, "opened")))

    def test_an_unreadable_head_is_full(self) -> None:
        facts = head_tier.head_facts(self.event("0" * 40))
        self.assertIsNone(facts)
        self.assertEqual(head_tier.tier("pull_request", self.event("0" * 40), facts=facts, now=self.now)[0], "full")

    def test_the_router_starts_nothing_for_an_idle_base_merge(self) -> None:
        decided = head_tier.tier("pull_request", self.event(self.head),
                                 facts=head_tier.head_facts(self.event(self.head)), now=self.now)
        start, why = pr_router.route(self.event(self.head), RouterTests.CALLEES, ["a.py"], decided=decided)
        self.assertEqual(start, [])
        self.assertIn("only merges the base", why["cheap.yml"])


class GreenBaseMergeTests(BranchRepo):
    """The same repository, read before the idle rule's 24 h: the green-head base merge rule alone decides, on a
    head the land rule holds (a ready head into feat-cmux-next from this repository, CI_LAND_TIER on)."""

    @staticmethod
    def event(sha: str, action: str = "synchronize", labels: tuple[str, ...] = ()) -> dict:
        ev = BranchRepo.event(sha, action, labels)
        ev["pull_request"]["base"]["repo"] = {"full_name": "manaflow-ai/cmux"}
        ev["pull_request"]["head"]["repo"] = {"full_name": "manaflow-ai/cmux"}
        return ev

    @staticmethod
    def tier(*args, **kwargs) -> tuple[str, str]:
        kwargs.setdefault("land_switch", "1")
        return head_tier.tier(*args, **kwargs)

    def facts(self, green: bool | None) -> dict:
        facts = head_tier.head_facts(self.event(self.head))
        self.assertEqual(facts["previous"], self.git("rev-parse", "HEAD^1"))
        return {**facts, "previous_green": green}

    def test_a_base_merge_onto_a_green_head_runs_nothing(self) -> None:
        recent = self.now - 2 * DAY - 60  # the idle rule says no
        decided = self.tier("pull_request", self.event(self.head), facts=self.facts(True), now=recent)
        self.assertEqual(decided[0], "none")
        self.assertIn("whose every run passed", decided[1])

    def test_a_red_or_unread_previous_head_keeps_the_cheap_tier(self) -> None:
        recent = self.now - 2 * DAY - 60
        for green in (False, None):
            self.assertEqual(self.tier("pull_request", self.event(self.head), facts=self.facts(green),
                                            now=recent)[0], "cheap", green)

    def test_labels_switches_and_other_bases_keep_the_usual_tier(self) -> None:
        recent = self.now - 2 * DAY - 60
        tier = self.tier
        facts = self.facts(True)
        self.assertEqual(tier("pull_request", self.event(self.head, labels=("full-ci",)), facts=facts,
                              now=recent, one_shot="0")[0], "full")
        self.assertEqual(tier("pull_request", self.event(self.head, labels=("full-ci",)), facts=facts,
                              now=recent)[0], "none")  # one-shot full-ci: the green-head rule holds a later head
        # The labelled base merge rule: a ready-to-land head runs nothing too (the land pulses the label), unless
        # its switch is off.
        self.assertEqual(tier("pull_request", self.event(self.head, labels=("ready-to-land",)), facts=facts,
                              now=recent)[0], "none")
        self.assertEqual(tier("pull_request", self.event(self.head, labels=("ready-to-land",)), facts=facts,
                              now=recent, labelled_switch="0")[0], "full")
        self.assertEqual(tier("pull_request", self.event(self.head), facts=facts, now=recent, green_switch="0")[0],
                         "cheap")
        # Where the green-head rule does not apply, the sync rule's cheap tier (or, with it off, the full tier) stays.
        for sync, usual in (("1", "cheap"), ("0", "full")):
            self.assertEqual(tier("pull_request", self.event(self.head), facts=facts, now=recent, land_switch="0",
                                  sync_switch=sync)[0], usual)
            main = self.event(self.head)
            main["pull_request"]["base"]["ref"] = "main"
            self.assertEqual(tier("pull_request", main, facts=facts, now=recent, sync_switch=sync)[0], usual)
            fork = self.event(self.head)
            fork["pull_request"]["head"]["repo"] = {"full_name": "someone/cmux"}
            self.assertEqual(tier("pull_request", fork, facts=facts, now=recent, sync_switch=sync)[0], usual)
        self.assertEqual(tier("pull_request", self.event(self.head, "ready_for_review"), facts=facts,
                              now=recent)[0], "cheap")

    def test_an_own_commit_head_is_never_green_skipped(self) -> None:
        facts = {**head_tier.head_facts(self.event(self.own)), "previous_green": True}
        self.assertEqual(self.tier("pull_request", self.event(self.own), facts=facts, now=self.now)[0], "cheap")

    def test_short_merge_messages_count_as_base_merges(self) -> None:
        pattern = head_tier.base_merge_message("feat-cmux-next")
        for message in ("Merge branch 'feat-cmux-next' into lane/x",
                        "Merge remote-tracking branch 'origin/feat-cmux-next' into lane/x",
                        "Merge feat-cmux-next into lane/ci14-x", "Merge feat-cmux-next", "Merge origin/feat-cmux-next"):
            self.assertTrue(pattern.match(message), message)
        for message in ("Merge feat-cmux-next-old into lane/x", "Merge branch 'lane/other'",
                        "Merge feat-cmux-next and fix the build", "Merge pull request #1 from x/feat-cmux-next"):
            self.assertFalse(pattern.match(message), message)


    def merge_worded(self, message: str, branch: str = "feat-cmux-next") -> str:
        """A merge of BRANCH on top of the head, worded MESSAGE (an agent's own `git merge -m`)."""
        self.git("checkout", "-q", branch)
        self.git("commit", "-q", "--allow-empty", "-m", f"{branch} moves", when=self.now - 20)
        self.git("checkout", "-q", "lane/x")
        self.git("merge", "-q", "--no-ff", "-m", message, branch, when=self.now - 10)
        return self.git("rev-parse", "HEAD")

    def facts_with_keys(self, sha: str, keys, env: dict | None = None) -> tuple[dict | None, list[str]]:
        calls: list[str] = []
        real = head_tier.own_patch_key
        head_tier.own_patch_key = lambda repo, base, rev, token: calls.append(rev) or keys(rev)
        try:
            with unittest.mock.patch.dict(os.environ, {"GH_TOKEN": "t", "GITHUB_REPOSITORY": "manaflow-ai/cmux",
                                                       **(env or {})}):
                return head_tier.head_facts(self.event(sha)), calls
        finally:
            head_tier.own_patch_key = real

    def test_a_merge_worded_its_own_way_counts_by_its_content(self) -> None:
        sha = self.merge_worded(f"Merge commit '{'c' * 40}' into lane/x")
        facts, calls = self.facts_with_keys(sha, lambda rev: "own change")
        self.assertTrue(facts["base_merge_only"])
        self.assertEqual(facts["merge_read"], "content")
        self.assertEqual(facts["previous"], self.head)
        self.assertEqual(facts["own_last"], self.now - 3 * DAY)  # walked past the worded merge's parents
        self.assertEqual(calls, [sha, self.head])
        self.assertEqual(self.tier("pull_request", self.event(sha), facts={**facts, "previous_green": True},
                                   now=self.now)[0], "none")

    def test_a_merge_that_changes_the_own_change_is_not_a_base_merge(self) -> None:
        sha = self.merge_worded("Merge feat-cmux-next to resync PR head")
        for keys in (lambda rev: rev[:7], lambda rev: None if rev == sha else "k", lambda rev: None):
            facts, _ = self.facts_with_keys(sha, keys)
            self.assertFalse(facts["base_merge_only"])
            self.assertNotIn("merge_read", facts)

    def test_a_merge_of_another_branch_adds_its_change(self) -> None:
        self.git("checkout", "-q", "-b", "lane/other", self.own)
        sha = self.merge_worded("Merge branch 'lane/other' into lane/x", branch="lane/other")
        facts, _ = self.facts_with_keys(sha, lambda rev: "own + other" if rev == sha else "own")
        self.assertFalse(facts["base_merge_only"])

    def test_message_matched_merges_read_no_content(self) -> None:
        facts, calls = self.facts_with_keys(self.head, lambda rev: "k")
        self.assertTrue(facts["base_merge_only"])
        self.assertNotIn("merge_read", facts)
        self.assertEqual(calls, [])

    def test_content_switch_off_counts_by_message_only(self) -> None:
        sha = self.merge_worded(f"Merge commit '{'c' * 40}' into lane/x")
        facts, calls = self.facts_with_keys(sha, lambda rev: "k", env={"CI_CONTENT_BASE_MERGE": "0"})
        self.assertFalse(facts["base_merge_only"])
        self.assertEqual(calls, [])

class SamePatchTests(unittest.TestCase):
    """The same-patch rule: a head whose own change equals the previous head's (a rebase onto a newer base), with
    every run at the previous head green, runs nothing (goal ci-min-per-pr-30)."""

    REPO = {"full_name": "manaflow-ai/cmux"}

    def event(self, labels: tuple[str, ...] = (), before: str = "b" * 40, action: str = "synchronize") -> dict:
        return {"action": action, "before": before, "pull_request": {
            "draft": False, "labels": [{"name": n} for n in labels],
            "base": {"ref": "feat-cmux-next", "repo": self.REPO}, "head": {"sha": "a" * 40, "repo": self.REPO}}}

    @staticmethod
    def compare(*files: tuple[str, str]) -> dict:
        return {"files": [{"filename": name, "status": "modified", "patch": patch} for name, patch in files]}

    def test_the_key_ignores_hunk_lines_context_and_file_order(self) -> None:
        one = self.compare(("a.py", "@@ -10,3 +10,4 @@ def f():\n x\n-old\n+new"), ("b.py", "@@ -1 +1 @@\n-a\n+b"))
        moved = self.compare(("b.py", "@@ -7 +7 @@\n-a\n+b"), ("a.py", "@@ -40,3 +40,4 @@ def g():\n y\n-old\n+new"))
        self.assertEqual(head_tier.patch_key(one), head_tier.patch_key(moved))
        other = self.compare(("a.py", "@@ -10,3 +10,4 @@\n x\n-old\n+newer"), ("b.py", "@@ -1 +1 @@\n-a\n+b"))
        self.assertNotEqual(head_tier.patch_key(one), head_tier.patch_key(other))
        renamed = self.compare(("c.py", "@@ -10,3 +10,4 @@\n x\n-old\n+new"), ("b.py", "@@ -1 +1 @@\n-a\n+b"))
        self.assertNotEqual(head_tier.patch_key(one), head_tier.patch_key(renamed))

    def test_a_compare_not_whole_has_no_key(self) -> None:
        self.assertIsNone(head_tier.patch_key(None))
        self.assertIsNone(head_tier.patch_key({"files": []}))
        self.assertIsNone(head_tier.patch_key({"files": [{"filename": "x.png", "status": "added"}]}))
        self.assertIsNone(head_tier.patch_key(self.compare(*[(f"f{i}", "+x") for i in range(300)])))
        self.assertIsNone(head_tier.own_patch_key("manaflow-ai/cmux", "feat-cmux-next", "a" * 40, ""))

    def tier(self, ev: dict, facts: dict, **kwargs) -> tuple[str, str]:
        kwargs.setdefault("land_switch", "1")
        return head_tier.tier("pull_request", ev, facts=facts, now=time.time(), **kwargs)

    def test_a_rebased_head_onto_a_green_previous_head_runs_nothing(self) -> None:
        facts = {"base_merge_only": False, "own_last": None, "before": "b" * 40, "same_patch_green": True}
        decided = self.tier(self.event(), facts)
        self.assertEqual(decided, ("none", decided[1]))
        self.assertIn("same change as bbbbbbbbbb", decided[1])
        # A sticky full-ci (CI_FULL_CI_ONE_SHOT=0) keeps the full tier; one-shot, a later head's full-ci does not.
        self.assertEqual(self.tier(self.event(("full-ci",)), facts, one_shot="0")[0], "full")
        self.assertEqual(self.tier(self.event(("full-ci",)), facts, one_shot="1")[0], "none")
        self.assertEqual(self.tier(self.event(("ready-to-land",)), facts)[0], "none")
        self.assertEqual(self.tier(self.event(("ready-to-land",)), facts, labelled_switch="0")[0], "full")
        self.assertEqual(self.tier(self.event(), facts, green_switch="0")[0], "cheap")
        self.assertEqual(self.tier(self.event(), {**facts, "same_patch_green": False})[0], "cheap")

    def test_decide_compares_both_heads_and_reads_the_previous_runs(self) -> None:
        calls = []
        real = head_tier.head_facts, head_tier.runs_at, head_tier.own_patch_key, head_tier.pushed_on_top
        green = [{"id": 1, "path": "ci.yml", "status": "completed", "conclusion": "success"}]
        try:
            head_tier.pushed_on_top = lambda *a: False  # a rebase or amend: git cannot tell, the compares do
            head_tier.head_facts = lambda e: {"base_merge_only": False, "own_last": None}
            head_tier.runs_at = lambda *a: calls.append(("runs", a[1])) or green
            head_tier.own_patch_key = lambda repo, base, sha, token: calls.append(("key", sha)) or "k"
            with unittest.mock.patch.dict(os.environ, {"GH_TOKEN": "t", "GITHUB_REPOSITORY": "manaflow-ai/cmux"}):
                self.assertEqual(head_tier.decide("pull_request", self.event())[0], "none")
                self.assertEqual(calls, [("key", "a" * 40), ("key", "b" * 40), ("runs", "b" * 40)])
                head_tier.own_patch_key = lambda repo, base, sha, token: sha[:1]  # the two changes differ
                calls.clear()
                self.assertEqual(head_tier.decide("pull_request", self.event())[0], "cheap")
                self.assertEqual(calls, [])
                head_tier.own_patch_key = lambda *a: None  # unread
                self.assertEqual(head_tier.decide("pull_request", self.event())[0], "cheap")
                head_tier.own_patch_key = lambda *a: "k"
                head_tier.runs_at = lambda *a: [{**green[0], "conclusion": "failure"}]
                self.assertEqual(head_tier.decide("pull_request", self.event())[0], "cheap")
                calls.clear()
                head_tier.own_patch_key = lambda repo, base, sha, token: calls.append(sha) or "k"
                for ev in (self.event(before="0" * 39),):
                    head_tier.decide("pull_request", ev)
                with unittest.mock.patch.dict(os.environ, {"CI_FULL_CI_ONE_SHOT": "0"}):  # a sticky full-ci
                    head_tier.decide("pull_request", self.event(("full-ci",)))
                self.assertEqual(calls, [])
                head_tier.decide("pull_request", self.event(("ready-to-land",)))  # the labelled base merge rule
                self.assertEqual(calls, ["a" * 40, "b" * 40])
                calls.clear()
                with unittest.mock.patch.dict(os.environ, {"CI_LABELLED_BASE_MERGE_SKIP": "0"}):
                    head_tier.decide("pull_request", self.event(("ready-to-land",)))
                self.assertEqual(calls, [])
        finally:
            head_tier.head_facts, head_tier.runs_at, head_tier.own_patch_key, head_tier.pushed_on_top = real


class PushedOnTopTests(BranchRepo):
    """same_patch_facts answers an ordinary push (new commits on the previous head) from git, with no compare read."""

    def commit_file(self, name: str, text: str) -> str:
        Path(self.dir, name).write_text(text)
        self.git("add", name)
        self.git("commit", "-q", "-m", f"edit {name}")
        return self.git("rev-parse", "HEAD")

    def test_new_commits_on_the_previous_head_are_a_new_change_without_a_compare(self) -> None:
        before = self.head
        one = self.commit_file("a.txt", "1\n")
        two = self.commit_file("b.txt", "2\n")
        self.assertTrue(head_tier.pushed_on_top(before, one))
        self.assertTrue(head_tier.pushed_on_top(before, two))
        ev = {"action": "synchronize", "before": before,
              "pull_request": {"draft": False, "head": {"sha": two}, "base": {"ref": "feat-cmux-next"}, "labels": []}}
        with unittest.mock.patch.object(head_tier, "own_patch_key", side_effect=AssertionError("compare read")), \
                unittest.mock.patch.object(head_tier, "runs_at", side_effect=AssertionError("runs read")):
            self.assertEqual(head_tier.same_patch_facts(ev), {"before": before, "same_patch_green": False})

    def test_anything_else_still_reads_the_compares(self) -> None:
        before = self.head
        self.git("commit", "-q", "--allow-empty", "-m", "empty")  # the same tree: could be the same change
        self.assertFalse(head_tier.pushed_on_top(before, self.git("rev-parse", "HEAD")))
        self.assertFalse(head_tier.pushed_on_top(before, before))
        self.assertFalse(head_tier.pushed_on_top(self.own, self.head))  # base merges on the way
        self.git("checkout", "-q", "-b", "lane/rebased", self.own)
        rebased = self.commit_file("a.txt", "1\n")
        self.assertFalse(head_tier.pushed_on_top(before, rebased))  # BEFORE is not an ancestor
        self.assertFalse(head_tier.pushed_on_top("f" * 40, rebased, depth=3))  # unread


class LandCarryTests(BranchRepo):
    """A `ready-to-land` head that only merges the base onto a head whose full tier passed: the land carry rule."""

    event = staticmethod(GreenBaseMergeTests.event)
    tier = staticmethod(GreenBaseMergeTests.tier)

    def landed(self, landed: bool | None, own: bool = False) -> dict:
        sha = self.own if own else self.head
        facts = head_tier.head_facts(self.event(sha))
        return {**facts, "previous_landed": landed}

    def landing(self, sha: str | None = None, labels: tuple[str, ...] = ("ready-to-land",)) -> dict:
        return self.event(sha or self.head, labels=labels)

    def test_a_landing_base_merge_onto_a_passed_full_tier_runs_cheap_and_carries_success(self) -> None:
        decided = self.tier("pull_request", self.landing(), facts=self.landed(True), now=self.now)
        self.assertEqual(decided[0], "cheap")
        self.assertTrue(head_tier.carried(decided))
        with unittest.mock.patch.dict(os.environ, {"CI_LAND_TIER": "1"}):
            self.assertEqual(pr_router.land_status(self.landing(), decided), "success")

    def test_a_merge_github_made_carries_too(self) -> None:
        self.git("checkout", "-q", "feat-cmux-next")
        self.git("commit", "-q", "--allow-empty", "-m", "base moves a third time", when=self.now - 20)
        self.git("checkout", "-q", "lane/x")
        env = git_fixture_env.fixture_env()
        env.update(GIT_COMMITTER_NAME="GitHub", GIT_COMMITTER_EMAIL="noreply@github.com",
                   GIT_COMMITTER_DATE=f"{self.now - 10} +0000", GIT_AUTHOR_DATE=f"{self.now - 10} +0000")
        subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", "merge", "-q", "--no-ff", "-m",
                        "Merge branch 'feat-cmux-next' into lane/x", "feat-cmux-next"],
                       cwd=self.dir, env=env, check=True, capture_output=True)
        facts = head_tier.head_facts(self.event(self.git("rev-parse", "HEAD")))
        self.assertTrue(facts["by_github"])
        decided = self.tier("pull_request", self.landing(self.git("rev-parse", "HEAD")),
                            facts={**facts, "previous_landed": True}, now=self.now)
        self.assertTrue(head_tier.carried(decided), decided)

    def test_a_landed_green_previous_head_carries_rather_than_none(self) -> None:
        """Both the green-head rule and the carry rule fit a ready-to-land update-branch onto a landed head whose
        every run passed: the carry wins, so cmux/land-tier stays success and land-judge pulses nothing (the green
        rule's `none` left it pending, and the pulse's `labeled` event ran the affected tier anyway: #63966 03df0990)."""
        self.git("checkout", "-q", "feat-cmux-next")
        self.git("commit", "-q", "--allow-empty", "-m", "base moves again", when=self.now - 20)
        self.git("checkout", "-q", "lane/x")
        env = git_fixture_env.fixture_env()
        env.update(GIT_COMMITTER_NAME="GitHub", GIT_COMMITTER_EMAIL="noreply@github.com",
                   GIT_COMMITTER_DATE=f"{self.now - 10} +0000", GIT_AUTHOR_DATE=f"{self.now - 10} +0000")
        subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", "merge", "-q", "--no-ff", "-m",
                        "Merge branch 'feat-cmux-next' into lane/x", "feat-cmux-next"],
                       cwd=self.dir, env=env, check=True, capture_output=True)
        facts = head_tier.head_facts(self.event(self.git("rev-parse", "HEAD")))
        landing = self.landing(self.git("rev-parse", "HEAD"))
        decided = self.tier("pull_request", landing,
                            facts={**facts, "previous_landed": True, "previous_green": True}, now=self.now)
        self.assertTrue(head_tier.carried(decided), decided)
        # Not landed there: the green rule's none, as before.
        decided = self.tier("pull_request", landing,
                            facts={**facts, "previous_landed": False, "previous_green": True}, now=self.now)
        self.assertEqual(decided[0], "none", decided)

    def test_an_unproved_previous_head_an_own_commit_full_ci_or_the_switch_keep_the_full_tier(self) -> None:
        for landed in (False, None):
            self.assertEqual(self.tier("pull_request", self.landing(), facts=self.landed(landed),
                                       now=self.now)[0], "full", landed)
        self.assertEqual(self.tier("pull_request", self.landing(self.own), facts=self.landed(True, own=True),
                                   now=self.now)[0], "full")
        # A sticky full-ci (CI_FULL_CI_ONE_SHOT=0) keeps the full tier; one-shot, a later head's full-ci no longer
        # applies, so the base merge carries like any other.
        self.assertEqual(self.tier("pull_request", self.landing(labels=("ready-to-land", "full-ci")),
                                   facts=self.landed(True), now=self.now, one_shot="0")[0], "full")
        self.assertTrue(head_tier.carried(self.tier("pull_request", self.landing(labels=("ready-to-land", "full-ci")),
                                                    facts=self.landed(True), now=self.now, one_shot="1")))
        for switches in ({"carry_switch": "0"}, {"land_switch": "0"}):
            self.assertEqual(self.tier("pull_request", self.landing(), facts=self.landed(True), now=self.now,
                                       **switches)[0], "full", switches)
        decided = self.tier("pull_request", self.landing(), facts=self.landed(False), now=self.now)
        self.assertFalse(head_tier.carried(decided))

    def test_a_head_not_landing_is_unchanged(self) -> None:
        recent = self.now - 2 * DAY - 60
        decided = self.tier("pull_request", self.event(self.head), facts=self.landed(True), now=recent)
        self.assertNotEqual(decided[0], "full")
        self.assertFalse(head_tier.carried(decided))

    def test_decide_reads_the_status_and_runs_only_for_a_landing_base_merge(self) -> None:
        calls = []
        real = head_tier.head_facts, head_tier.runs_at, head_tier.land_status_at
        repo = {"full_name": "manaflow-ai/cmux"}
        ev = {"action": "synchronize", "pull_request": {
            "draft": False, "base": {"ref": "feat-cmux-next", "repo": repo},
            "head": {"sha": "a" * 40, "repo": repo}, "labels": [{"name": "ready-to-land"}]}}
        state = {"value": "success"}
        # The hourly full tier rule (on by default) gives every landing head the cheap tier; pin it off so the carry
        # rule's own full-or-carried verdict shows.
        saved = os.environ.get("CI_LAND_FULL_PER_PR")
        os.environ["CI_LAND_FULL_PER_PR"] = "1"
        # The labelled base merge rule (on by default) gives a green previous head the tier none before the carry
        # rule; pin it off here (LabelledBaseMergeTests covers it). The red-head rerun rule reads the runs first; pin
        # it off too so this test shows the carry rule's own reads (RedBaseMergeTests covers it).
        labelled = unittest.mock.patch.dict(os.environ, {"CI_LABELLED_BASE_MERGE_SKIP": "0",
                                                         "CI_RED_BASE_MERGE_RERUN": "0"})
        labelled.start()
        self.addCleanup(labelled.stop)
        try:
            head_tier.land_status_at = lambda *a: calls.append(("status", a[1])) or state["value"]
            head_tier.runs_at = lambda *a: calls.append(("runs", a[1])) or [
                {"id": 1, "path": "ci.yml", "status": "completed", "conclusion": "success"}]
            head_tier.head_facts = lambda e: {"base_merge_only": False, "own_last": None}
            self.assertEqual(head_tier.decide("pull_request", ev)[0], "full")
            self.assertEqual(calls, [])
            head_tier.head_facts = lambda e: {"base_merge_only": True, "own_last": time.time(), "previous": "b" * 40}
            decided = head_tier.decide("pull_request", ev)
            self.assertTrue(head_tier.carried(decided), decided)
            self.assertEqual(calls, [("status", "b" * 40), ("runs", "b" * 40)])
            calls.clear()
            state["value"] = "pending"  # the previous head ran the cheap tier: nothing to carry, runs not read
            self.assertEqual(head_tier.decide("pull_request", ev)[0], "full")
            self.assertEqual(calls, [("status", "b" * 40)])
        finally:
            head_tier.head_facts, head_tier.runs_at, head_tier.land_status_at = real
            if saved is None:
                os.environ.pop("CI_LAND_FULL_PER_PR", None)
            else:
                os.environ["CI_LAND_FULL_PER_PR"] = saved


class GreenPreviousTests(unittest.TestCase):
    """green_previous over the Actions runs API's workflow_runs."""

    @staticmethod
    def run_(id_: int, path: str, conclusion: str | None, status: str = "completed") -> dict:
        return {"id": id_, "path": path, "status": status, "conclusion": conclusion}

    def test_every_newest_run_green(self) -> None:
        runs = [self.run_(1, "ci.yml", "success"), self.run_(2, "router.yml", "skipped")]
        self.assertTrue(head_tier.green_previous(runs))

    def test_a_newer_rerun_replaces_an_older_cancelled_run(self) -> None:
        runs = [self.run_(1, "ci.yml", "cancelled"), self.run_(5, "ci.yml", "success")]
        self.assertTrue(head_tier.green_previous(runs))
        self.assertFalse(head_tier.green_previous(list(reversed([self.run_(1, "ci.yml", "success"),
                                                                 self.run_(5, "ci.yml", "failure")]))))

    def test_a_later_skipped_run_does_not_hide_an_earlier_failure(self) -> None:
        # cmux#66206 at 24e25b3f4a: pr-router.yml failed (ios fast verdict hung), then a body edit started a
        # skipped run of it; the base merge after read "every run green" and carried land-tier and ios-fast.
        runs = [self.run_(46224822372, "pr-router.yml", "failure"), self.run_(46228835848, "pr-router.yml", "skipped"),
                self.run_(1, "ci.yml", "success")]
        self.assertFalse(head_tier.green_previous(runs))
        self.assertEqual(head_tier.newest_runs(runs)["pr-router.yml"]["id"], 46224822372)
        self.assertFalse(head_tier.passed_there(list(reversed(runs)), "pr-router.yml"))
        ok = [self.run_(5, "pr-router.yml", "success"), self.run_(9, "pr-router.yml", "skipped")]
        self.assertTrue(head_tier.passed_there(ok, "pr-router.yml"))
        self.assertTrue(head_tier.green_previous(ok))

    def test_only_skipped_runs_stay_green(self) -> None:
        runs = [self.run_(3, "x.yml", "skipped"), self.run_(7, "x.yml", "skipped")]
        self.assertTrue(head_tier.green_previous(runs))
        self.assertEqual(head_tier.newest_runs(runs)["x.yml"]["id"], 7)

    def test_a_running_run_after_a_skipped_one_is_not_green(self) -> None:
        runs = [self.run_(9, "ci.yml", "skipped"), self.run_(4, "ci.yml", None, "in_progress")]
        self.assertFalse(head_tier.green_previous(runs))

    def test_red_running_cancelled_or_empty_is_not_green(self) -> None:
        self.assertFalse(head_tier.green_previous([]))
        self.assertFalse(head_tier.green_previous(None))
        self.assertFalse(head_tier.green_previous([self.run_(1, "ci.yml", None, "in_progress")]))
        self.assertFalse(head_tier.green_previous([self.run_(1, "ci.yml", "success"),
                                                   self.run_(2, "x.yml", "cancelled")]))
        self.assertFalse(head_tier.green_previous([self.run_(1, "ci.yml", "failure")]))

    def test_unreadable_inputs_read_nothing(self) -> None:
        self.assertIsNone(head_tier.runs_at("manaflow-ai/cmux", "0" * 40, ""))
        self.assertIsNone(head_tier.runs_at("not a repo", "0" * 40, "t"))

    def test_decide_reads_the_verdict_only_for_a_base_merge(self) -> None:
        calls = []
        real_facts, real_runs = head_tier.head_facts, head_tier.runs_at
        repo = {"full_name": "manaflow-ai/cmux"}
        ev = {"action": "synchronize", "pull_request": {"draft": False, "base": {"ref": "feat-cmux-next", "repo": repo},
                                                        "head": {"sha": "a" * 40, "repo": repo}, "labels": []}}
        try:
            head_tier.runs_at = lambda *a: calls.append(a) or [self.run_(1, "ci.yml", "success")]
            head_tier.head_facts = lambda e: {"base_merge_only": False, "own_last": None}
            self.assertEqual(head_tier.decide("pull_request", ev)[0], "cheap")
            self.assertEqual(calls, [])
            head_tier.head_facts = lambda e: {"base_merge_only": True, "own_last": time.time(), "previous": "b" * 40}
            self.assertEqual(head_tier.decide("pull_request", ev)[0], "none")
            self.assertEqual(calls[0][1], "b" * 40)
        finally:
            head_tier.head_facts, head_tier.runs_at = real_facts, real_runs

# Workflows whose pull request runs skip a draft head (the tail of the draft tier, after ci.yml and cmux-next.yml).
# Every job of each carries DRAFT_TIER_CONDITION, because a job with `!cancelled()` or `always()` runs even when the
# job it needs was skipped, so gating only the root jobs would not gate those. A job that is skipped reports
# "skipped", which a required check accepts; marking the draft ready (`ready_for_review`) runs them on the same head.
# Value: the pull request event the workflow listens to. Anything else with a pull_request trigger is kept on drafts
# (cheap guards, deploys, closed-event cleanups): the list is in the pull request body.
GATED = {
    "auth-refresh-tests.yml": "pull_request",
    "backend-migrations.yml": "pull_request_target",
    "cmux-next-motion-golden.yml": "pull_request",
    "cmux-next-pr-autofix.yml": "pull_request",
    "cmux-next-shell-integration.yml": "pull_request",
    "cmux-vnc.yml": "pull_request",
    "ios-e2e.yml": "pull_request",
    "iroh-v2.yml": "pull_request",
    "measure-swift-typecheck.yml": "pull_request",
    "relay-tls.yml": "pull_request",
    "signing-keychain-macos.yml": "pull_request",
    "test-ios.yml": "pull_request",
}
# Workflows whose pull request runs skip every head that is not handed to land (the tail of the land tier, after
# ci.yml and cmux-next.yml). Leo, 2026-11-23: "de facto, im asking for 99% fewer minutes of ci time, period."
# Every job of each carries LAND_TIER_CONDITION, because a job with `!cancelled()` or `always()` runs even when the
# job it needs was skipped, so gating only the root jobs would not gate those. A skipped job reports "skipped", which
# land-judge counts as passing, so cmux/land-tier stays pending on that head (land_judge rule land_tier) until the
# `ready-to-land` label re-runs each of these (`labeled` in its trigger, the label guard of
# tests/test_ci_label_events_skip_full_ci.py) at the same head. Marking a draft ready runs them only with that label.
# Value: the pull request event the workflow listens to. Anything else with a pull_request trigger is the cheap
# signal kept on every head (pr-body-checks, risk tier, language boundaries, merge freeze, pr-checks, web complexity,
# classic frozen guard) or already skips feat-cmux-next pull requests (scripts/ci/affected_jobs.py PR_SKIP_IF).
GATED = {name: "pull_request" for name in (
    "auth-refresh-tests.yml", "backend.yml", "billing.yml", "chat-open-perf-report.yml",
    "cloud-chief-machine.yml", "cloud-journey-pr.yml", "cloud-vm-guest-install.yml", "cloudflare-relay.yml",
    "cmux-cloud-cli.yml", "cmux-next-car-guards.yml", "cmux-next-fast-gates.yml", "cmux-next-guards.yml",
    "cmux-next-hot-verify.yml", "cmux-next-pr-autofix.yml",
    "cmux-next-shell-integration.yml", "cmux-vm.yml", "cmux-vm-clients.yml", "cmux-vm-cloud.yml", "cmux-vnc.yml",
    "ios-e2e.yml", "iroh-v2.yml", "measure-swift-typecheck.yml", "relay-tls.yml",
    "release-rails.yml", "signing-keychain-macos.yml", "terminal-hang-diagnostics.yml", "test-ios.yml",
    # 17.4k runner-min per 10.8 h on pull request heads (11-25 05:30Z-16:18Z), every push of every head before:
    # rust-workspaces' plan, reads and workspace matrix; cmux-tui-spec's changes router and acpmux/clippy jobs.
    "rust-workspaces.yml", "cmux-tui-spec.yml", "session-move-tests.yml")}
GATED["backend-migrations.yml"] = "pull_request_target"
# Only the draft tier: its one job runs only when the motion-golden label is the one added (a person asks for it).
DRAFT_ONLY = {"cmux-next-motion-golden.yml": "pull_request"}

# backend-migrations applies a migration when a person adds the `backend:apply-migrations` label, draft or not.
KEEP_ON_LABELED = {"backend-migrations.yml"}
# Re-run-only on a pull request (#53046: act_fixer asks for the re-run after a mechanical red), so a cheap head's
# first run never starts them either.
RERUN_ONLY_ON_PULL_REQUEST = {("cmux-next-pr-autofix.yml", "repair")}
# Push-only jobs: their if: excludes a pull request, so no cheap head ever runs them.
# chief-evals, cmux-mobile-ffi, cmux-next-terminal and cmux-rd-windows have no pull_request trigger since #54661
# (advisory-only PR runs off), so no head of theirs is gated.
# tooling-tests-verdict (#66021) saves the base push run's verdict: push on feat-cmux-next only.
NEVER_ON_PULL_REQUEST = {("cmux-next-pr-autofix.yml", "push"), ("cmux-next-guards.yml", "tooling-tests-verdict")}
# Runs on every head: deletes the pull request's preview when it closes; ios-placeholder-bounds (seconds of Python)
# records a pass on every pull request so land-judge's required list can name it; spec-checks (about 35 s of Python)
# catches a spec inventory red before the merge (#56203 merged one on the affected tier); workflow-start-lint's
# egress-new-sites step (under a second of git) catches a new ungated outbound site before the merge (#54956 merged
# two with no fast-gates run).
# Run only on what a gated job they need produced on this head, so that job's gate is theirs: a cheap head whose
# fast-gates or resolve never ran never starts them. fast-gates-fail-fast (#54837) runs once fast-gates failed;
# lane-receipt-audit (#55512) runs once resolve asked for an audit.
AFTER_GATED_FAILURE = {("cmux-next-fast-gates.yml", "fast-gates-fail-fast"): "needs.fast-gates.result == 'failure'",
                       ("cmux-next-fast-gates.yml", "lane-receipt-audit"): "needs.resolve.outputs.receipt_audit == 'true'",
                       ("cmux-next-guards.yml", "tooling-tests-fail-fast"): "needs.tooling-tests.result == 'failure'"}
# Heavy-at-land (#63991): a ready head runs them only at the ready-to-land label event, not on every later push.
HEAVY_AT_LAND_ONLY = {("session-move-tests.yml", "transfer-cli")}
_LAND_FULL = "(contains(github.event.pull_request.labels.*.name, 'ready-to-land') && vars.CI_LAND_FULL_PER_PR == '1')"
_LAND_HEAVY = ("(contains(github.event.pull_request.labels.*.name, 'ready-to-land') && "
               "((vars.CI_HEAVY_AT_LAND || '1') == '0' || github.event.action == 'labeled'))")
KEEP_ON_EVERY_HEAD = {("backend.yml", "preview-cleanup"), ("cmux-next-guards.yml", "ios-placeholder-bounds"),
                      ("cmux-next-guards.yml", "app-store-shelf-pr"), ("cmux-next-guards.yml", "spec-checks"),
                      # workflow-start-lint (#56527): a workflow-only diff ends after its checkout; it gates the heads it
                      # lints, so a land-tier gate on it would skip exactly the pull requests it guards.
                      # Its egress-new-sites step (a job of its own until 2026-11-30) inherits this.
                      ("cmux-next-guards.yml", "workflow-start-lint"),
                      # bash32-syntax (#75974): land-tier gated, it skipped every feat-cmux-next head, so #75676 merged a
                      # script macOS /bin/bash 3.2 cannot parse and the base went red; its paths keep it to *.sh diffs.
                      ("signing-keychain-macos.yml", "bash32-syntax")}
# The per-push compile tier (#67763, RFD 0200's per-push tier): compile-route reads the merge's two parents and starts
# only the compile a head's diff can break, on every head, so a land-tier gate would move those breaks to land. Its
# fail-fast and merged-past-red jobs follow the compiles they report on.
KEEP_ON_EVERY_HEAD |= {("cmux-next-fast-gates.yml", job) for job in (
    "compile-route",
    "static-checks",
    "compile-swift",
    "compile-swift-tests",
    "compile-rust",
    "cargo-locks",
    "compile-ts",
    "compile-swift-fail-fast",
    "compile-swift-tests-fail-fast",
    "compile-rust-fail-fast",
    "cargo-locks-fail-fast",
    "compile-ts-fail-fast",
    "merged-past-red",
)}
# The full-ci base merge carry job (head_tier.full_carry): runs only on the full-ci or ready-to-land label event the
# land tier itself runs on, before that tier's jobs, so it carries the label condition instead of the land condition. It runs only
# where those jobs would (full-ci or CI_LAND_FULL_PER_PR; ios-e2e's PR tailnet gate too), or its runner decides nothing.
FULL_CARRY_JOBS = {(name, "full-carry") for name in ("cmux-next-guards.yml", "ios-e2e.yml", "test-ios.yml",
                                                     "rust-workspaces.yml")}
# Runs for a closed pull request (cancels its hot-verify) or a head handed to land. The look plan also runs on every
# head that carries ready-to-land whatever CI_LAND_FULL_PER_PR says: a look starts on the fleet Mac, not a GitHub
# runner, and the newest 20 merges land within about an hour while a look takes about 2 h (p50 126 min,
# 2026-11-27), so a look that starts only at the merge commit is never posted before NOW reads the PR.
CLOSED_OR_LAND = {("cmux-next-hot-verify.yml", "plan")}
LAND_LABEL = "contains(github.event.pull_request.labels.*.name, 'ready-to-land')"


def draft_tier_condition(event_name: str, keep_labeled: bool = False) -> str:
    """The job-level expression equal to head_tier.tier(..., land_switch="0") == "full" (the draft tier only)."""
    parts = [
        f"github.event_name != '{event_name}'",
        "github.event.pull_request.draft != true",
        "(contains(github.event.pull_request.labels.*.name, 'full-ci') && (github.event.pull_request.base.ref != 'feat-cmux-next' || (github.event.action == 'labeled' && github.event.label.name == 'full-ci') || (vars.CI_FULL_CI_ONE_SHOT || '1') == '0'))",
        "(vars.CI_DRAFT_CHEAP_TIER || '1') == '0'",
    ]
    if keep_labeled:
        parts.insert(1, "github.event.action == 'labeled'")
    return "(" + " || ".join(parts) + ")"


def land_tier_condition(event_name: str, keep_labeled: bool = False) -> str:
    """The job-level expression equal to head_tier.tier(..., land_switch=CI_LAND_TIER,
    land_full_switch=CI_LAND_FULL_PER_PR) == "full", the idle rule aside
    (an idle base merge into a gated workflow runs it as a ready head does)."""
    parts = [
        f"github.event_name != '{event_name}'",
        "(contains(github.event.pull_request.labels.*.name, 'full-ci') && (github.event.pull_request.base.ref != 'feat-cmux-next' || (github.event.action == 'labeled' && github.event.label.name == 'full-ci') || (vars.CI_FULL_CI_ONE_SHOT || '1') == '0'))",
        "(github.event.pull_request.draft == true && (vars.CI_DRAFT_CHEAP_TIER || '1') == '0')",
        "(github.event.pull_request.draft != true && ((contains(github.event.pull_request.labels.*.name, 'ready-to-land')"
        " && vars.CI_LAND_FULL_PER_PR == '1')"
        " || github.event.pull_request.base.ref != 'feat-cmux-next'"
        " || github.event.pull_request.head.repo.full_name != github.repository"
        " || (vars.CI_LAND_TIER || '1') == '0'))",
    ]
    if keep_labeled:
        parts.insert(1, "github.event.action == 'labeled'")
    return "(" + " || ".join(parts) + ")"


def _job_ifs(text: str) -> dict:
    """job id -> the text of its job-level `if:` (None when it has none), by indentation, so comments survive."""
    out: dict = {}
    job = None
    in_jobs = False
    for line in text.splitlines():
        if line.startswith("jobs:"):
            in_jobs = True
            continue
        if not in_jobs:
            continue
        if line and not line.startswith((" ", "#")):
            break
        match = re.match(r"^  ([A-Za-z0-9_-]+):\s*(#.*)?$", line)
        if match:
            job = match.group(1)
            out[job] = None
        elif job and line.startswith("    if:"):
            out[job] = line[len("    if:"):].strip()
        elif job and out.get(job) in (">", ">-", "|", "|-") and line.startswith("      "):
            out[job] += " " + line.strip()  # the rest of a block-scalar if:
    return out


def _trigger_types(text: str, event_name: str, name: str = "") -> str:
    """The workflow's own pull request trigger types, or, for a pr-router callee (scripts/ci/pr_router.json: no
    pull_request trigger of its own into feat-cmux-next), the types the router starts it on."""
    callees = json.loads((ROOT / "scripts" / "ci" / "pr_router.json").read_text())["callees"]
    if event_name == "pull_request" and name in callees:
        return json.dumps(callees[name]["types"])
    block = re.search(rf"^  {event_name}:\n((?:    .*\n|\s*\n)*)", text, re.M)
    assert block, f"no {event_name} trigger"
    types = re.search(r"^    types:\s*(\[[^\]]*\]|(?:\n      - .*)+)", block.group(1), re.M)
    assert types, "the trigger lists no types"
    return types.group(1)


class GatedWorkflowTests(unittest.TestCase):
    """Regression test (run by hand, not a CI job): every gated workflow runs only at the head handed to land."""

    WORKFLOWS = ROOT / ".github" / "workflows"

    def test_every_job_carries_the_condition_and_the_trigger_lists_ready_for_review_and_labeled(self) -> None:
        for name, event_name in GATED.items():
            text = (self.WORKFLOWS / name).read_text()
            expected = land_tier_condition(event_name, name in KEEP_ON_LABELED)
            jobs = _job_ifs(text)
            self.assertTrue(jobs, name)
            for job, condition in jobs.items():
                if (name, job) in NEVER_ON_PULL_REQUEST:
                    self.assertTrue(any(c in (condition or "") for c in
                                        ("github.event_name != 'pull_request'", "github.event_name == 'push'")),
                                    f"{name}: job {job}")
                    continue
                if (name, job) in RERUN_ONLY_ON_PULL_REQUEST:
                    self.assertIn("(github.event_name != 'pull_request' || github.run_attempt > 1)", condition or "",
                                  f"{name}: job {job}")
                    continue
                if (name, job) in FULL_CARRY_JOBS:
                    self.assertIn("github.event.action == 'labeled' && contains(fromJSON('[\"full-ci\",\"ready-to-land\"]'), "
                                  "github.event.label.name)", condition or "", f"{name}: job {job}")
                    # Only where the land tier's jobs run on that label: a bare ready-to-land skips them anyway.
                    self.assertIn("(contains(github.event.pull_request.labels.*.name, 'full-ci') || "
                                  "vars.CI_LAND_FULL_PER_PR == '1')", condition or "", f"{name}: job {job}")
                    if name == "ios-e2e.yml":
                        self.assertIn("vars.IOS_E2E_PR_TAILNET == 'true'", condition or "", f"{name}: job {job}")
                    continue
                if (name, job) in HEAVY_AT_LAND_ONLY:
                    self.assertIn(expected.replace(_LAND_FULL, _LAND_HEAVY), condition or "", f"{name}: job {job}")
                    continue
                if (name, job) in AFTER_GATED_FAILURE:
                    self.assertIn(AFTER_GATED_FAILURE[(name, job)], condition or "", f"{name}: job {job}")
                    continue
                if (name, job) in KEEP_ON_EVERY_HEAD:
                    self.assertNotIn("CI_LAND_TIER", condition or "", f"{name}: job {job}")
                    continue
                self.assertIsNotNone(condition, f"{name}: job {job} has no if:")
                if (name, job) in CLOSED_OR_LAND:
                    self.assertIn(f"(github.event.action == 'closed' || {LAND_LABEL} || {expected})", condition,
                                  f"{name}: job {job}")
                    continue
                self.assertIn(expected, condition, f"{name}: job {job}")
                self.assertNotIn("github.event.pull_request.draft != true ||", condition, f"{name}: job {job}")
            types = _trigger_types(text, event_name, name)
            self.assertIn("ready_for_review", types, name)
            self.assertIn("labeled", types, name)

    def test_draft_only_workflows_keep_the_draft_condition(self) -> None:
        for name, event_name in DRAFT_ONLY.items():
            text = (self.WORKFLOWS / name).read_text()
            for job, condition in _job_ifs(text).items():
                self.assertIn(draft_tier_condition(event_name), condition or "", f"{name}: job {job}")
            self.assertIn("ready_for_review", _trigger_types(text, event_name, name), name)

    def test_the_cmux_next_router_drops_the_cargo_fast_tier_on_a_cheap_head(self) -> None:
        """A later line of an output wins: the cheap tier's fast_tier_cargo=false follows the cargo route's line."""
        text = (ROOT / "scripts" / "ci" / "cmux-next-steps" / "classify-pull-request-paths.sh").read_text()
        route = text.index("fast_tier_cargo_route.py --changed-files")
        cheap = text.index('echo "fast_tier_cargo=false" >> "$GITHUB_OUTPUT"')
        self.assertLess(route, cheap)
        self.assertIn('if [[ "$head_tier" == cheap || "$head_tier" == none ]]; then',
                      text[text.rindex("\n", 0, text.rindex("\n", 0, cheap)):cheap])
        workflow = (self.WORKFLOWS / "cmux-next.yml").read_text()
        self.assertIn(land_tier_condition("pull_request"), _job_ifs(workflow)["pr-red-checks"])

    def test_path_route_labels_drop_a_full_ci_that_does_not_apply(self) -> None:
        """cmux-next.yml's jobs read full-ci from path_route's live labels: the script keeps it only where
        head_tier.full_ci_applies would (its own labeled event into feat-cmux-next, another base, or the switch at 0)."""
        text = (ROOT / "scripts" / "ci" / "cmux-next-steps" / "classify-pull-request-paths.sh").read_text()
        start = text.index('  # full-ci into feat-cmux-next is one-shot')
        block = text[start:text.index("  fi\n", start) + 5]
        workflow = (self.WORKFLOWS / "cmux-next.yml").read_text()
        for line in ("CI_FULL_CI_ONE_SHOT: ${{ vars.CI_FULL_CI_ONE_SHOT || '1' }}",
                     "EVENT_ACTION: ${{ github.event.action }}", "EVENT_LABEL: ${{ github.event.label.name }}"):
            self.assertIn(line, workflow)
        for base in ("feat-cmux-next", "main"):
            for action, label in (("synchronize", ""), ("labeled", "full-ci"), ("labeled", "other")):
                for switch in ("1", "0"):
                    env = git_fixture_env.fixture_env({"PATH": os.environ["PATH"], "PR_BASE_REF": base,
                                                       "EVENT_ACTION": action, "EVENT_LABEL": label,
                                                       "CI_FULL_CI_ONE_SHOT": switch})
                    out = subprocess.run(["bash", "-euo", "pipefail", "-c",
                                          'labels="other,full-ci,ready-to-land"\n' + block + 'echo "$labels"'],
                                         env=env, capture_output=True, text=True, check=True).stdout.strip()
                    ev = land_event(labels=("full-ci",), action=action, base=base, added=label)
                    kept = head_tier.full_ci_applies(ev, switch)
                    self.assertEqual(out, "other,full-ci,ready-to-land" if kept else "other,ready-to-land", env)

    def test_the_condition_matches_head_tier_for_every_input(self) -> None:
        """Evaluate the expression's terms against head_tier.tier over all combinations (the idle rule off)."""
        for event_name in ("pull_request", "pull_request_target"):
            for draft in (True, False):
                for labels in ((), ("full-ci",), ("ready-to-land",), ("other",)):
                    for base in ("feat-cmux-next", "main"):
                        for head_repo in ("manaflow-ai/cmux", "someone/cmux"):
                            for switch in ("1", "0"):
                                for land in ("1", "0"):
                                   for land_full in ("1", "0", ""):
                                     for added in ("", "full-ci"):
                                       if added and "full-ci" not in labels:
                                           continue
                                       ev = land_event(draft, labels, action="labeled" if added else "synchronize",
                                                       base=base, head_repo=head_repo, added=added)
                                       full = head_tier.tier(event_name, ev, switch, idle_switch="0", land_switch=land,
                                                             land_full_switch=land_full, one_shot="1")[0] == "full"
                                       runs = (
                                           ("full-ci" in labels and (base != "feat-cmux-next" or added == "full-ci"))
                                           or (draft and switch == "0")
                                           or (not draft and (("ready-to-land" in labels and land_full == "1")
                                                              or base != "feat-cmux-next"
                                                              or head_repo != "manaflow-ai/cmux" or land == "0"))
                                       )
                                       self.assertEqual(full, runs, (event_name, draft, labels, base, head_repo,
                                                                     switch, land, land_full, added))


# ci-web.yml is a workflow_call callee of ci.yml (job `web`), so it sees the caller's pull request event. Its heavy
# jobs carry the land condition; its verdict jobs (react-apps-check, Web status) still run on every head and accept
# those skips only on a cheap head, read from WEB_LAND_TIER (the same expression). Measured 2026-11-25: the React
# shards, base replay and webviews-typecheck were about 90k runner min/day on feat-cmux-next heads not handed to land.
CI_WEB_LAND_TIER_JOBS = ("react-apps-check-shard", "webviews-typecheck")
CI_WEB_VERDICT_JOBS = ("react-apps-check", "web-status")


class CiWebLandTierTests(unittest.TestCase):
    TEXT = (ROOT / ".github" / "workflows" / "ci-web.yml").read_text()

    def test_the_heavy_jobs_carry_the_land_condition(self) -> None:
        jobs = _job_ifs(self.TEXT)
        for job in CI_WEB_LAND_TIER_JOBS:
            self.assertIn(land_tier_condition("pull_request"), jobs[job] or "", job)

    def test_the_jobs_that_need_the_shards_skip_with_them(self) -> None:
        jobs = _job_ifs(self.TEXT)
        self.assertNotIn("always()", jobs["react-apps-base-check"])
        self.assertIn("!cancelled()", jobs["react-apps-base-check"])
        self.assertIn("needs.react-apps-check-shard.result == 'success'", jobs["react-apps-base-check"])
        self.assertIn("needs.react-apps-check-shard.result != 'skipped'", jobs["webviews-test-durations"])

    def test_the_verdict_jobs_still_run_and_read_the_same_condition(self) -> None:
        jobs = _job_ifs(self.TEXT)
        env = f"WEB_LAND_TIER: ${{{{ {land_tier_condition('pull_request')} }}}}"
        for job in CI_WEB_VERDICT_JOBS:
            self.assertNotIn("CI_LAND_TIER", jobs[job] or "", job)
            start = self.TEXT.index(f"\n  {job}:\n")
            end = self.TEXT.find("\n  # ", start + 1)
            block = self.TEXT[start:] if end < 0 else self.TEXT[start:end]
            self.assertIn(env, block, job)
            self.assertIn('os.environ.get("WEB_LAND_TIER")', block, job)
            self.assertNotIn('os.environ.get("WEB_LAND_TIER") == "true"', block, job)  # an unset flag fails closed
        self.assertIn('may_skip.add("webviews-typecheck")', self.TEXT)

    def test_ci_yml_reruns_web_on_the_land_label(self) -> None:
        ci = (ROOT / ".github" / "workflows" / "ci.yml").read_text()
        self.assertIn("labeled", _trigger_types(ci, "pull_request"))
        self.assertIn('"ready-to-land"', _job_ifs(ci)["web"] or "")


class LandHandoffOnlyTests(unittest.TestCase):
    """land_handoff_only (the machine channel PR head build): only a land's own heads start it, never every
    full-tier push of a PR that keeps ready-to-land or full-ci on (2026-11-26: 168 builds an hour, 17 merges)."""

    CALLEES = {"mc.yml": {"types": ["opened", "synchronize", "reopened", "ready_for_review"],
                          "land_handoff_only": True}}

    def route(self, ev: dict, land_update: bool = False) -> list[str]:
        decided = head_tier.tier("pull_request", ev, land_switch="1")
        return pr_router.route(ev, self.CALLEES, ["cmux-tui/src/a.rs"], decided=decided, land_update=land_update)[0]

    def test_the_land_handoff_skips_it_by_default(self) -> None:
        """72 of 112 PR head builds (13-17Z 2026-11-26) were label handoffs no merge took: the train tip builds."""
        for label in ("ready-to-land", "full-ci"):
            with self.subTest(label=label):
                with unittest.mock.patch.dict(os.environ, {}, clear=False):
                    os.environ.pop("CI_MC_HANDOFF_LABEL_SKIP", None)
                    self.assertEqual(self.route(land_event(labels=(label,), action="labeled", added=label)), [])
                with unittest.mock.patch.dict(os.environ, {"CI_MC_HANDOFF_LABEL_SKIP": "1"}):
                    self.assertEqual(self.route(land_event(labels=(label,), action="labeled", added=label)), [])

    def test_the_land_handoff_starts_it_when_the_skip_is_off(self) -> None:
        with unittest.mock.patch.dict(os.environ, {"CI_MC_HANDOFF_LABEL_SKIP": "0"}):
            for label in ("ready-to-land", "full-ci"):
                with self.subTest(label=label):
                    self.assertEqual(self.route(land_event(labels=(label,), action="labeled", added=label)),
                                     ["mc.yml"])

    def test_the_skip_leaves_other_callees_on_the_handoff(self) -> None:
        callees = dict(self.CALLEES, **{"other.yml": {"types": ["opened", "synchronize", "reopened",
                                                               "ready_for_review"]}})
        ev = land_event(labels=("ready-to-land",), action="labeled", added="ready-to-land")
        decided = head_tier.tier("pull_request", ev, land_switch="1")
        start, why = pr_router.route(ev, callees, ["cmux-tui/src/a.rs"], decided=decided)
        self.assertEqual(start, ["other.yml"])
        self.assertIn("merge train", why["mc.yml"])

    def test_pr_router_passes_the_switch(self) -> None:
        text = (ROOT / ".github" / "workflows" / "pr-router.yml").read_text()
        self.assertIn("CI_MC_HANDOFF_LABEL_SKIP: ${{ vars.CI_MC_HANDOFF_LABEL_SKIP || '1' }}", text)

    def test_a_push_to_a_labeled_pr_does_not(self) -> None:
        for labels in (("ready-to-land",), ("full-ci",), ()):
            for action in ("synchronize", "opened", "reopened", "ready_for_review"):
                with self.subTest(labels=labels, action=action):
                    self.assertEqual(self.route(land_event(labels=labels, action=action)), [])

    def test_another_label_does_not(self) -> None:
        self.assertEqual(self.route(land_event(labels=("ready-to-land", "risk:low"), action="labeled",
                                               added="risk:low")), [])

    def test_lands_update_branch_head_starts_it(self) -> None:
        self.assertEqual(self.route(land_event(labels=("ready-to-land",)), land_update=True), ["mc.yml"])

    def test_land_update_head_needs_the_label_a_synchronize_and_githubs_merge(self) -> None:
        old = head_tier.head_facts
        try:
            head_tier.head_facts = lambda ev: {"base_merge_only": True, "by_github": True}
            self.assertTrue(pr_router.land_update_head(land_event(labels=("ready-to-land",)), self.CALLEES))
            self.assertFalse(pr_router.land_update_head(land_event(labels=("full-ci",)), self.CALLEES))
            self.assertFalse(pr_router.land_update_head(land_event(labels=("ready-to-land",), action="opened"),
                                                        self.CALLEES))
            self.assertFalse(pr_router.land_update_head(land_event(labels=("ready-to-land",)), RouterTests.CALLEES))
            head_tier.head_facts = lambda ev: {"base_merge_only": True, "by_github": False}
            self.assertFalse(pr_router.land_update_head(land_event(labels=("ready-to-land",)), self.CALLEES))
            head_tier.head_facts = lambda ev: {"base_merge_only": False, "by_github": True}
            self.assertFalse(pr_router.land_update_head(land_event(labels=("ready-to-land",)), self.CALLEES))
            head_tier.head_facts = lambda ev: None
            self.assertFalse(pr_router.land_update_head(land_event(labels=("ready-to-land",)), self.CALLEES))
        finally:
            head_tier.head_facts = old

    def test_the_merge_trains_tip_starts_it(self) -> None:
        """lane/merge-train carries `hold`, never ready-to-land: its pushes are the one head a merge's tree can match
        while every member's own head is behind the base (0 of 18 merges matched their head, 2026-11-26 11-13Z)."""
        for action in ("opened", "reopened", "synchronize"):
            with self.subTest(action=action):
                ev = land_event(labels=("hold",), action=action)
                ev["pull_request"]["head"]["ref"] = "lane/merge-train"
                self.assertEqual(self.route(ev), ["mc.yml"])
        ev = land_event(labels=("hold",))
        ev["pull_request"]["head"]["ref"] = "lane/merge-train"
        self.assertEqual(pr_router.route(ev, {"mc.yml": dict(self.CALLEES["mc.yml"], skip_docs_only=True)},
                                         ["docs/a.md"])[0], [])
        fork = land_event(labels=("hold",), head_repo="someone/cmux")
        fork["pull_request"]["head"]["ref"] = "lane/merge-train"
        self.assertEqual(self.route(fork), [])
        other = land_event(labels=("hold",))
        other["pull_request"]["head"]["ref"] = "lane/merge-train-2"
        self.assertEqual(self.route(other), [])

    def test_the_machine_channel_callee_is_land_handoff_only(self) -> None:
        self.assertTrue(pr_router.load_manifest()["cmux-machine-channel.yml"].get("land_handoff_only"))



def _pr_event(labels: tuple[str, ...] = (), action: str = "synchronize") -> dict:
    repo = {"full_name": "manaflow-ai/cmux"}
    return {"action": action, "pull_request": {
        "draft": False, "base": {"ref": "feat-cmux-next", "repo": repo},
        "head": {"sha": "a" * 40, "repo": repo}, "labels": [{"name": n} for n in labels]}}


def _run(id_: int, path: str, conclusion: str | None, status: str = "completed") -> dict:
    return {"id": id_, "path": f".github/workflows/{path}", "status": status, "conclusion": conclusion}


class LabelledBaseMergeTests(unittest.TestCase):
    """Cut (a): a ready-to-land head's base merge onto a green head runs nothing; the land pulses the label."""

    FACTS = {"base_merge_only": True, "own_last": time.time(), "by_github": True, "previous": "b" * 40,
             "previous_green": True}

    def tier(self, ev: dict, **kwargs) -> tuple[str, str]:
        kwargs.setdefault("land_switch", "1")
        return head_tier.tier("pull_request", ev, facts=self.FACTS, now=time.time(), **kwargs)

    def test_a_labelled_base_merge_onto_a_green_head_runs_nothing_and_keeps_the_land_tier_pending(self) -> None:
        ev = _pr_event(("ready-to-land",))
        decided = self.tier(ev)
        self.assertEqual(decided[0], "none")
        with unittest.mock.patch.dict(os.environ, {"CI_LAND_TIER": "1"}):
            # pending with the cheap tier's description: land-judge pulses ready-to-land at this head.
            self.assertEqual(pr_router.land_status(ev, decided), "pending")
        callees = pr_router.load_manifest()
        start, _ = pr_router.route(ev, callees, ["README.md"], decided=decided, land_update=True)
        self.assertEqual(start, [])

    def test_the_land_handoff_full_ci_and_the_switch_run_the_usual_tier(self) -> None:
        # The land's own labeled event (the pulse) is not a synchronize: the land tier runs there.
        self.assertNotEqual(self.tier(_pr_event(("ready-to-land",), "labeled"))[0], "none")
        # A sticky full-ci (CI_FULL_CI_ONE_SHOT=0) runs the full tier; one-shot, its own labeled event does, and a
        # later synchronize falls through to the labelled base merge rule.
        self.assertEqual(self.tier(_pr_event(("ready-to-land", "full-ci")), one_shot="0")[0], "full")
        self.assertEqual(self.tier({**_pr_event(("ready-to-land",), "labeled"), "label": {"name": "full-ci"}})[0],
                         "full")
        self.assertEqual(self.tier(_pr_event(("ready-to-land", "full-ci")), one_shot="1")[0], "none")
        self.assertNotEqual(self.tier(_pr_event(("ready-to-land",)), labelled_switch="0")[0], "none")
        self.assertFalse(head_tier.green_rule_applies(_pr_event(("ready-to-land",)), "1", "1", "0"))
        self.assertTrue(head_tier.green_rule_applies(_pr_event(("ready-to-land",)), "1", "1", "1"))

    def test_a_red_or_unread_previous_head_keeps_the_usual_tier(self) -> None:
        for green in (False, None):
            facts = {**self.FACTS, "previous_green": green}
            decided = head_tier.tier("pull_request", _pr_event(("ready-to-land",)), facts=facts, now=time.time(),
                                     land_switch="1")
            self.assertNotEqual(decided[0], "none", green)


class RedBaseMergeTests(unittest.TestCase):
    """Cut (b): a base merge onto a red head reruns only what was not green there; anything unread runs all."""

    RED = [_run(1, "ci.yml", "success"), _run(2, "cmux-next.yml", "failure"), _run(3, "pr-router.yml", "failure")]

    def decide(self, ev: dict, runs: list | None, workflow: str, env: dict | None = None) -> tuple:
        real = head_tier.head_facts, head_tier.runs_at
        try:
            head_tier.head_facts = lambda e: {"base_merge_only": True, "own_last": time.time(), "by_github": True,
                                              "previous": "b" * 40}
            head_tier.runs_at = lambda *a: runs
            ref = f"manaflow-ai/cmux/.github/workflows/{workflow}@refs/pull/1/merge" if workflow else ""
            with unittest.mock.patch.dict(os.environ, {"GH_TOKEN": "t", "GITHUB_REPOSITORY": "manaflow-ai/cmux",
                                                       "GITHUB_WORKFLOW_REF": ref, **(env or {})}):
                return head_tier.decide_with_facts("pull_request", ev)
        finally:
            head_tier.head_facts, head_tier.runs_at = real

    def test_a_workflow_green_at_the_red_previous_head_runs_nothing(self) -> None:
        decided, facts = self.decide(_pr_event(), self.RED, "ci.yml")
        self.assertEqual(decided[0], "none")
        self.assertTrue(head_tier.rerun(decided), decided)
        self.assertEqual(facts["previous_runs"], self.RED)

    def test_a_workflow_red_cancelled_skipped_running_or_missing_there_runs_its_usual_tier(self) -> None:
        self.assertFalse(head_tier.rerun(self.decide(_pr_event(), self.RED, "cmux-next.yml")[0]))
        for runs in ([_run(1, "ci.yml", "cancelled"), _run(2, "x.yml", "failure")],
                     [_run(1, "ci.yml", "skipped"), _run(2, "x.yml", "failure")],
                     [_run(1, "ci.yml", None, "in_progress"), _run(2, "x.yml", "failure")],
                     [_run(2, "x.yml", "failure")],
                     [_run(5, "ci.yml", "failure"), _run(1, "ci.yml", "success")]):  # the newest run counts
            self.assertNotEqual(self.decide(_pr_event(), runs, "ci.yml")[0][0], "none", runs)

    def test_it_fails_open(self) -> None:
        self.assertNotEqual(self.decide(_pr_event(), None, "ci.yml")[0][0], "none")  # runs unread
        self.assertNotEqual(self.decide(_pr_event(), self.RED, "")[0][0], "none")  # own workflow unknown

    def test_full_ci_the_switch_the_land_handoff_and_forks_run_everything(self) -> None:
        self.assertEqual(self.decide(_pr_event(("full-ci",)), self.RED, "ci.yml", {"CI_FULL_CI_ONE_SHOT": "0"})[0][0],
                         "full")  # a sticky full-ci; one-shot, a later head's full-ci falls through to the rerun rule
        self.assertEqual(self.decide(_pr_event(("full-ci",)), self.RED, "ci.yml", {"CI_FULL_CI_ONE_SHOT": "1"})[0][0],
                         "none")
        self.assertNotEqual(self.decide(_pr_event(), self.RED, "ci.yml", {"CI_RED_BASE_MERGE_RERUN": "0"})[0][0],
                            "none")
        self.assertNotEqual(self.decide(_pr_event(("ready-to-land",), "labeled"), self.RED, "ci.yml")[0][0], "none")
        fork = _pr_event()
        fork["pull_request"]["head"]["repo"] = {"full_name": "someone/cmux"}
        self.assertEqual(self.decide(fork, self.RED, "ci.yml")[0][0], "full")

    def test_a_landing_head_keeps_the_land_tier_pending(self) -> None:
        ev = _pr_event(("ready-to-land",))
        decided = self.decide(ev, self.RED, "ci.yml")[0]
        self.assertEqual(decided[0], "none")
        with unittest.mock.patch.dict(os.environ, {"CI_LAND_TIER": "1"}):
            self.assertEqual(pr_router.land_status(ev, decided), "pending")

    def test_helpers(self) -> None:
        self.assertEqual(head_tier.workflow_file("o/r/.github/workflows/ci.yml@refs/heads/x"), "ci.yml")
        self.assertEqual(head_tier.workflow_file(None), "")
        self.assertTrue(head_tier.passed_there(self.RED, "ci.yml"))
        self.assertFalse(head_tier.passed_there(self.RED, "pr-router.yml"))
        self.assertFalse(head_tier.passed_there(self.RED, ""))
        self.assertFalse(head_tier.passed_there(["junk"], "ci.yml"))


class RouterRerunPlanTests(unittest.TestCase):
    """Cut (b) inside the router: callees and table jobs that passed at the red previous head stay off."""

    @staticmethod
    def job(name: str, conclusion: str | None = "success", seconds: int = 600, status: str = "completed") -> dict:
        return {"name": name, "status": status, "conclusion": conclusion, "started_at": "2026-11-26T10:00:00Z",
                "completed_at": f"2026-11-26T10:{seconds // 60:02d}:{seconds % 60:02d}Z"}

    def names(self) -> dict:
        return pr_router.caller_names(pr_router.ENTRY.read_text())

    def test_caller_names_cover_every_callee(self) -> None:
        names = self.names()
        self.assertEqual(names["pr-pipeline.yml"], ["pr pipeline", "pr web pipeline"])
        self.assertEqual(set(names), set(pr_router.caller_jobs(pr_router.ENTRY.read_text())))

    def test_only_red_cancelled_short_or_absent_reruns(self) -> None:
        jobs = [self.job("pr router"),
                self.job("Swift packages on Linux / test (shared)"),
                self.job("Swift packages on Linux / test (ios)", "skipped", 0),
                self.job("cmux-next fast gates / gate", "failure"),
                self.job("cmux-next size budget / check", "success", 20),  # under a minute: reruns
                self.job("classic API guard / guard", "cancelled"),
                self.job("pr pipeline / linux"),
                self.job("pr pipeline / web-browser", "failure"),
                self.job("iOS link FFI on Linux", "skipped", 0)]  # skipped there: never proved
        carried, rows = pr_router.rerun_plan(jobs, self.names(), ["linux", "web-browser"])
        self.assertEqual(carried, {"swift-linux-packages.yml"})
        self.assertEqual(rows, {"linux"})
        self.assertEqual(pr_router.rerun_plan(None, self.names(), ["linux"]), (set(), set()))

    def test_split_pipeline_receipts_keep_a_red_browser_and_carry_green_linux(self) -> None:
        jobs = [self.job("pr pipeline / linux"),
                self.job("pr pipeline / web-browser", "skipped", 0),
                self.job("pr web pipeline / linux", "skipped", 0),
                self.job("pr web pipeline / web-browser", "failure")]
        carried, rows = pr_router.rerun_plan(jobs, self.names(), ["linux", "web-browser"])
        self.assertNotIn("pr-pipeline.yml", carried)
        self.assertEqual(rows, {"linux"})
        jobs[-1] = self.job("pr web pipeline / web-browser")
        carried, rows = pr_router.rerun_plan(jobs, self.names(), ["linux", "web-browser"])
        self.assertIn("pr-pipeline.yml", carried)
        self.assertEqual(rows, {"linux", "web-browser"})

    def test_route_keeps_carried_callees_off(self) -> None:
        callees = pr_router.load_manifest()
        ev = _pr_event()
        start, why = pr_router.route(ev, callees, None, decided=("full", "ready for review"))
        self.assertIn("swift-linux-packages.yml", start)
        start, why = pr_router.route(ev, callees, None, decided=("full", "ready for review"),
                                     carried={"swift-linux-packages.yml"})
        self.assertNotIn("swift-linux-packages.yml", start)
        self.assertTrue(why["swift-linux-packages.yml"].startswith(head_tier.RERUN_REASON))

    def test_plan_for_fails_open_and_reads_only_a_red_previous_head(self) -> None:
        callees = pr_router.load_manifest()
        runs = [_run(1, "pr-router.yml", "failure")]
        real = pr_router.router_jobs_at
        try:
            pr_router.router_jobs_at = lambda *a: [self.job("Swift packages on Linux / test")]
            facts = {"previous_green": False, "previous_runs": runs}
            self.assertEqual(pr_router.plan_for(("full", ""), facts, callees), ({"swift-linux-packages.yml"}, set()))
            for f in (None, {**facts, "previous_green": None}, {**facts, "previous_green": True},
                      {"previous_green": False}):
                self.assertEqual(pr_router.plan_for(("full", ""), f, callees), (set(), set()), f)
            self.assertEqual(pr_router.plan_for(("none", ""), facts, callees), (set(), set()))
            pr_router.router_jobs_at = lambda *a: None  # unread jobs
            self.assertEqual(pr_router.plan_for(("full", ""), facts, callees), (set(), set()))
        finally:
            pr_router.router_jobs_at = real
        self.assertIsNone(pr_router.router_jobs_at([_run(1, "ci.yml", "failure")], "manaflow-ai/cmux", "t"))
        self.assertIsNone(pr_router.router_jobs_at(runs, "manaflow-ai/cmux", ""))


class SameHeadRerunTests(unittest.TestCase):
    """pr_router.py's same-head rerun rule: a new event at a head the router already ran keeps off the callees whose
    jobs passed there (same sha, same workflow file), before any runner starts; full-ci or the switch runs all."""

    job = staticmethod(RouterRerunPlanTests.job)

    @staticmethod
    def router_run(id_: int) -> dict:
        return {"id": id_, "path": ".github/workflows/pr-router.yml", "status": "completed",
                "conclusion": "failure", "created_at": "2026-11-28T01:00:00Z"}

    def carry(self, event: dict, jobs_by_run: dict, moved=lambda *a: False, decided=("full", "ready-to-land"),
              runs=None, env=None) -> set:
        callees = pr_router.load_manifest()
        runs = [self.router_run(i) for i in jobs_by_run] + [_run(99, "ci.yml", "success")] if runs is None else runs
        with unittest.mock.patch.dict(os.environ, {"GITHUB_RUN_ID": "1000", "GITHUB_REPOSITORY": "manaflow-ai/cmux",
                                                   "GH_TOKEN": "t", **(env or {})}):
            return pr_router.same_head_carry(event, decided, callees, runs_reader=lambda *a: runs,
                                             jobs_reader=lambda run, *a: jobs_by_run.get(run["id"]), moved=moved)

    def test_a_ready_to_land_re_add_keeps_off_what_passed_at_this_head_and_reruns_the_red(self) -> None:
        ev = {**_pr_event(("ready-to-land",), "labeled"), "label": {"name": "ready-to-land"}}
        jobs = [self.job("compile preflight / web bundle build"),
                self.job("Swift packages on Linux / test", "failure"),
                self.job("cmux-next size budget / check", "success", 20),  # short: reruns
                self.job("classic API guard / guard", "cancelled"),
                self.job("pr pipeline / linux")]  # tier-routed steps: never carried by this rule
        self.assertEqual(self.carry(ev, {500: jobs}), {"cmux-next-compile-preflight.yml"})
        start, why = pr_router.route(ev, pr_router.load_manifest(), None, decided=("full", "ready-to-land"),
                                     same_head={"cmux-next-compile-preflight.yml"})
        self.assertNotIn("cmux-next-compile-preflight.yml", start)
        self.assertTrue(why["cmux-next-compile-preflight.yml"].startswith(pr_router.SAME_HEAD_RERUN_REASON))

    def test_the_newest_run_that_ran_a_callee_decides_and_a_skip_looks_further_back(self) -> None:
        ev = _pr_event((), "reopened")
        newer = [self.job("compile preflight / web bundle build", "skipped", 0)]
        older = [self.job("compile preflight / web bundle build")]
        self.assertEqual(self.carry(ev, {600: newer, 500: older}), {"cmux-next-compile-preflight.yml"})
        red = [self.job("compile preflight / web bundle build", "failure")]
        self.assertEqual(self.carry(ev, {600: red, 500: older}), set())
        # An unread newer run may hold a red: nothing older counts.
        self.assertEqual(self.carry(ev, {600: None, 500: older}), set())

    def test_the_current_run_and_other_workflows_are_never_the_earlier_run(self) -> None:
        ev = _pr_event((), "reopened")
        green = [self.job("compile preflight / web bundle build")]
        self.assertEqual(self.carry(ev, {1000: green}), set())
        self.assertEqual(self.carry(ev, {}, runs=[_run(5, "ci.yml", "success")]), set())
        self.assertEqual(self.carry(ev, {}, runs=[]), set())

    def test_skipped_workflows_do_not_evict_the_last_verdict(self) -> None:
        ev = _pr_event((), "reopened")
        green = [self.job("compile preflight / web bundle build")]
        skipped = [_run(i, "pr-router.yml", "skipped") for i in range(501, 505)]
        prior = self.router_run(500)
        self.assertEqual(self.carry(ev, {500: green}, runs=[prior, *skipped]),
                         {"cmux-next-compile-preflight.yml"})
        unread = _run(505, "pr-router.yml", None, "in_progress")
        self.assertEqual(self.carry(ev, {500: green}, runs=[prior, *skipped, unread]), set())

    def test_a_moved_workflow_file_or_unread_history_runs_it(self) -> None:
        ev = _pr_event((), "ready_for_review")
        green = {500: [self.job("compile preflight / web bundle build")]}
        self.assertEqual(self.carry(ev, green, moved=lambda r, b, path, *a: path.endswith("/pr-router.yml")), set())
        self.assertEqual(self.carry(ev, green, moved=lambda r, b, path, *a: path.endswith("-preflight.yml")), set())
        self.assertEqual(self.carry(ev, green, moved=lambda *a: None), set())
        callees = pr_router.load_manifest()
        with unittest.mock.patch.dict(os.environ, {"GITHUB_RUN_ID": "1"}):
            self.assertEqual(pr_router.same_head_carry(ev, ("full", ""), callees, runs_reader=lambda *a: None), set())
        self.assertIsNone(pr_router.workflow_moved("manaflow-ai/cmux", "feat-cmux-next", "x.yml", "", "t"))
        self.assertIsNone(pr_router.workflow_moved("manaflow-ai/cmux", "feat-cmux-next", "x.yml", "2026", ""))

    def test_full_ci_the_switch_a_fork_and_a_none_tier_opt_out(self) -> None:
        green = {500: [self.job("compile preflight / web bundle build")]}
        self.assertEqual(self.carry({**_pr_event(("full-ci",), "labeled"), "label": {"name": "full-ci"}}, green),
                         set())
        self.assertEqual(self.carry({**_pr_event((), "labeled"), "label": {"name": "full-ci"}}, green), set())
        self.assertEqual(self.carry(_pr_event((), "reopened"), green,
                                    env={pr_router.SAME_HEAD_RERUN_VAR: "0"}), set())
        self.assertEqual(self.carry(_pr_event((), "reopened"), green, decided=("none", "carried")), set())
        fork = _pr_event((), "reopened")
        fork["pull_request"]["head"]["repo"] = {"full_name": "someone/cmux"}
        self.assertEqual(self.carry(fork, green), set())
        self.assertEqual(self.carry(_pr_event((), "reopened"), green), {"cmux-next-compile-preflight.yml"})

    def test_the_route_job_passes_the_switch(self) -> None:
        self.assertIn(f"{pr_router.SAME_HEAD_RERUN_VAR}: ${{{{ vars.{pr_router.SAME_HEAD_RERUN_VAR} || '1' }}}}",
                      pr_router.ENTRY.read_text())


class PreflightSameHeadTests(unittest.TestCase):
    """pr-router.yml calls the compile preflight on every head (no `start` gate), so the same-head rerun rule's answer
    for it reaches its web job only through preflight_web (pr_router.py preflight_same_head)."""

    P = "cmux-next-compile-preflight.yml"
    WEB = (True, "a changed file reaches a web bundle: runs")

    def ask(self, same_head=frozenset(), candidates=None, web=None, decided=("full", "ready-to-land"), kept=()):
        seen = []

        def carry(event, asked, callees, candidates=None):
            seen.append((asked, candidates))
            return set(kept)
        got = pr_router.preflight_same_head(_pr_event((), "reopened"), decided, pr_router.load_manifest(),
                                            set(same_head), candidates, web or self.WEB, carry=carry)
        return got, seen

    def test_a_preflight_the_rule_kept_off_skips_its_web_job_without_reading_again(self) -> None:
        (web, why), seen = self.ask(same_head={self.P}, candidates={self.P})
        self.assertFalse(web)
        self.assertTrue(why.startswith(pr_router.SAME_HEAD_RERUN_REASON))
        self.assertEqual(seen, [])

    def test_asked_and_not_proved_runs_without_reading_again(self) -> None:
        self.assertEqual(self.ask(candidates={self.P}), (self.WEB, []))

    def test_a_head_the_rule_never_asked_about_the_preflight_is_asked_on_its_own(self) -> None:
        (web, _), seen = self.ask(candidates=set(), decided=("none", "draft"), kept={self.P})
        self.assertFalse(web)
        self.assertEqual(seen[0][1], {self.P})
        self.assertNotEqual(seen[0][0][0], "none")  # same_head_carry answers nothing for a none tier
        (web, _), _ = self.ask(candidates=set(), kept=())
        self.assertTrue(web)

    def test_no_web_change_reads_nothing_and_a_failing_read_runs_it(self) -> None:
        off = (False, "every changed file is one no web bundle reads: skips")
        self.assertEqual(self.ask(web=off, kept={self.P}), (off, []))

        def boom(*a, **k):
            raise RuntimeError("read")
        got = pr_router.preflight_same_head(_pr_event((), "reopened"), ("full", ""), pr_router.load_manifest(),
                                            set(), None, self.WEB, carry=boom)
        self.assertEqual(got, self.WEB)

    def test_through_the_real_rule_full_ci_still_builds(self) -> None:
        green = {500: [RouterRerunPlanTests.job("compile preflight / web bundle build")]}
        runs = [SameHeadRerunTests.router_run(500)]
        callees = pr_router.load_manifest()

        def carry(event, decided, callees_, candidates=None):
            return pr_router.same_head_carry(event, decided, callees_, runs_reader=lambda *a: runs,
                                             jobs_reader=lambda run, *a: green.get(run["id"]),
                                             moved=lambda *a: False, candidates=candidates)
        env = {"GITHUB_RUN_ID": "1000", "GITHUB_REPOSITORY": "manaflow-ai/cmux", "GH_TOKEN": "t"}
        with unittest.mock.patch.dict(os.environ, env):
            web, _ = pr_router.preflight_same_head(_pr_event((), "ready_for_review"), ("none", "draft"), callees,
                                                   set(), set(), self.WEB, carry=carry)
            self.assertFalse(web)
            full = {**_pr_event(("full-ci",), "labeled"), "label": {"name": "full-ci"}}
            self.assertEqual(pr_router.preflight_same_head(full, ("full", ""), callees, set(), set(), self.WEB,
                                                           carry=carry), self.WEB)


class RustWorkspacesTierTests(unittest.TestCase):
    """rust-workspaces.yml's plan job plans no workspace on a head head_tier gives `none` (goal
    ci-runner-min-per-day-500k): its own run only, never a caller's, and `cheap` still plans (the land carry head
    gets no label pulse, and next_autoland needs `rust workspaces / <root>` on the head it lands)."""

    def setUp(self) -> None:
        import yaml
        text = (ROOT / ".github" / "workflows" / "rust-workspaces.yml").read_text()
        self.plan = yaml.safe_load(text)["jobs"]["plan"]
        self.steps = {step.get("name"): step for step in self.plan["steps"]}

    def test_the_tier_step_reads_head_tier_in_its_own_pull_request_run_and_fails_open(self) -> None:
        step = self.steps["CI tier of this head"]
        self.assertEqual(step.get("id"), "tier")
        self.assertTrue(step.get("continue-on-error"))
        # The step runs head_tier.py bare (#59853 era `tier` argument gave way to tier= and reason= in $GITHUB_OUTPUT).
        self.assertRegex(step["run"], r"python3 (-I )?scripts/ci/head_tier\.py( tier)?\s*$")
        for term in ("github.event_name == 'pull_request'", "base.ref == 'feat-cmux-next'", "inputs.sha == ''",
                     "contains(github.workflow_ref, '/.github/workflows/rust-workspaces.yml@')"):
            self.assertIn(term, step["if"])
        self.assertEqual(self.plan["permissions"], {"actions": "read", "contents": "read"},
                         "callers grant no more: a wider callee permission fails their run at startup")
        names = list(self.steps)
        self.assertLess(names.index("CI tier of this head"), names.index("Plan the workspaces this change reaches"))

    def test_only_none_skips_the_lock_check_and_the_plan(self) -> None:
        # The lock check follows the diff alone, whatever the tier (#68223, after #67155 left cmux-tui/Cargo.lock
        # stale under the post-merge tier's none); #61781 skips it when no manifest, lock or toolchain file moved.
        for name in ("Set up pinned Rust (lock check)", "Every Cargo.lock matches its manifests"):
            self.assertEqual(self.steps[name].get("if"), "${{ steps.diff.outputs.locks != 'false' }}", name)
        plan = self.steps["Plan the workspaces this change reaches"]
        self.assertEqual(plan["env"]["TIER"], "${{ steps.tier.outputs.tier }}")
        self.assertIn('if [[ "$TIER" == none ]]; then\n  echo "jobs=[]" >> "$GITHUB_OUTPUT"', plan["run"])
        self.assertNotIn("cheap", plan["run"])

    def test_the_skip_runs_the_plan_script_on_an_empty_tier(self) -> None:
        """The plan step's shell: `none` writes jobs=[] and exits before the planner; an empty tier (the step
        skipped or failed) reaches the planner."""
        run = self.steps["Plan the workspaces this change reaches"]["run"]
        for tier, planned in (("none", False), ("", True), ("cheap", True), ("full", True)):
            with tempfile.TemporaryDirectory() as tmp:
                out = Path(tmp) / "out"
                script = re.sub(r"\$\(python3 \.github/scripts/rust-workspaces\.py plan [^)]*\)",
                                """$(echo '[{"root": "x"}]')""", run)
                self.assertNotEqual(script, run)
                script = script.replace("python3 -c", ": ")
                env = {**os.environ, "TIER": tier, "GITHUB_OUTPUT": str(out), "BASE_SHA": "", "OWN_ONLY": ""}
                subprocess.run(["bash", "-c", script], env=env, check=True, capture_output=True)
                self.assertEqual(out.read_text().strip(), 'jobs=[{"root": "x"}]' if planned else "jobs=[]", tier)


if __name__ == "__main__":
    unittest.main()


def _labeled(label: str, labels: tuple[str, ...] = ()) -> dict:
    ev = _pr_event(labels, "labeled")
    ev["label"] = {"name": label}
    return ev


class FullCiBaseMergeCarryTests(unittest.TestCase):
    """A full-ci pulse (or ready-to-land) on a head that only merges the base carries the previous head's land tier
    run: all green runs nothing, reds rerun only what was not green, and the full set runs on an overlap, a merge with
    edits of its own, no land tier run there, or anything unread."""

    GREEN = [_run(1, "ci.yml", "success"), _run(2, "pr-router.yml", "success"), _run(3, "cmux-next-guards.yml", "success")]
    RED = [_run(1, "ci.yml", "success"), _run(2, "pr-router.yml", "failure"), _run(3, "cmux-next-guards.yml", "failure")]

    def decide(self, ev: dict, runs: list | None = None, workflow: str = "ci.yml", status: str | None = "success",
               keys: tuple = ("k", "k"), facts: dict | None = None, env: dict | None = None) -> tuple:
        """decide_with_facts with git and the API stubbed: KEYS are own_patch_key's answers at the head and at the
        previous head (the PR's own change, with blobs)."""
        base = {"base_merge_only": True, "own_last": time.time(), "by_github": True, "previous": "b" * 40,
                "base_parent": "c" * 40}
        real = head_tier.head_facts, head_tier.runs_at, head_tier.land_status_at, head_tier.own_patch_key
        answers = {"a" * 40: keys[0], "b" * 40: keys[1]}
        try:
            head_tier.head_facts = lambda e, *a, **k: base if facts is None else facts
            head_tier.runs_at = lambda *a: self.GREEN if runs is None else runs
            head_tier.land_status_at = lambda *a: status
            head_tier.own_patch_key = lambda repo, b, sha, token, blobs=False: answers.get(sha) if blobs else None
            ref = f"manaflow-ai/cmux/.github/workflows/{workflow}@refs/pull/1/merge" if workflow else ""
            with unittest.mock.patch.dict(os.environ, {"GH_TOKEN": "t", "GITHUB_REPOSITORY": "manaflow-ai/cmux",
                                                       "GITHUB_WORKFLOW_REF": ref, "CI_LAND_TIER": "1",
                                                       **(env or {})}):
                return head_tier.decide_with_facts("pull_request", ev)
        finally:
            (head_tier.head_facts, head_tier.runs_at, head_tier.land_status_at, head_tier.own_patch_key) = real

    def test_a_full_ci_pulse_onto_an_all_green_land_tier_run_carries_it(self) -> None:
        for label in ("full-ci", "ready-to-land"):
            ev = _labeled(label, ("ready-to-land",))
            decided, _ = self.decide(ev)
            self.assertEqual(decided[0], "none", (label, decided))
            self.assertTrue(head_tier.full_carried(decided))
            with unittest.mock.patch.dict(os.environ, {"CI_LAND_TIER": "1"}):
                self.assertEqual(pr_router.land_status(ev, decided), "success")
            start, _ = pr_router.route(ev, pr_router.load_manifest(), ["README.md"], decided=decided)
            self.assertEqual(start, [])

    def test_reds_rerun_only_what_was_not_green(self) -> None:
        ev = _labeled("full-ci")
        decided, _ = self.decide(ev, self.RED, "ci.yml")  # green there: runs nothing
        self.assertTrue(head_tier.full_carried(decided), decided)
        decided, facts = self.decide(ev, self.RED, "cmux-next-guards.yml")  # red there: runs again
        self.assertEqual(decided[0], "full")
        decided, facts = self.decide(ev, self.RED, "pr-router.yml")
        self.assertTrue(head_tier.full_rerun(decided), decided)
        self.assertEqual(facts["previous_runs"], self.RED)
        self.assertIs(facts["previous_green"], False)
        real = pr_router.router_jobs_at
        try:  # the router reruns only its jobs that were not green there
            pr_router.router_jobs_at = lambda *a: [RouterRerunPlanTests.job("Swift packages on Linux / test")]
            carried, _ = pr_router.plan_for(decided, facts, pr_router.load_manifest())
        finally:
            pr_router.router_jobs_at = real
        self.assertEqual(carried, {"swift-linux-packages.yml"})
        with unittest.mock.patch.dict(os.environ, {"CI_LAND_TIER": "1"}):
            self.assertEqual(pr_router.land_status(ev, decided), "success")

    def test_case_1_and_2_an_overlap_or_an_edit_of_the_merge_runs_the_full_set(self) -> None:
        # The PR's own change differs before and after the merge (a base change merged into one of its files, a
        # conflict resolved, or a file edited in the merge): the keys differ.
        decided, _ = self.decide(_labeled("full-ci"), keys=("k1", "k2"))
        self.assertEqual(decided, ("full", "full-ci label"))
        for keys in ((None, "k"), ("k", None)):  # a compare of 300 files or more, or a binary file: unread
            self.assertEqual(self.decide(_labeled("full-ci"), keys=keys)[0][0], "full", keys)

    def test_case_2_a_merge_that_is_not_only_a_base_merge_runs_the_full_set(self) -> None:
        own = {"base_merge_only": False, "own_last": None, "by_github": False}
        self.assertEqual(self.decide(_labeled("full-ci"), facts=own)[0][0], "full")

    def test_case_3_no_land_tier_run_at_the_previous_head_runs_the_full_set(self) -> None:
        for status in ("pending", "", "failure"):
            self.assertEqual(self.decide(_labeled("full-ci"), status=status)[0][0], "full", status)

    def test_any_lookup_error_runs_the_full_set(self) -> None:
        self.assertEqual(self.decide(_labeled("full-ci"), status=None)[0][0], "full")  # status unread
        self.assertEqual(self.decide(_labeled("full-ci"), facts={})[0][0], "full")  # git unread
        real = head_tier.runs_at
        try:
            decided, _ = self.decide(_labeled("full-ci"), runs=[])
            self.assertEqual(decided[0], "full")  # no runs at all is not green
        finally:
            head_tier.runs_at = real
        self.assertIsNone(head_tier.full_carry({"base_merge_only": True, "full_landed": True,
                                                "own_change_kept": True}))  # runs unread

    def test_the_switch_turns_it_off(self) -> None:
        decided, _ = self.decide(_labeled("full-ci"), env={"CI_FULL_CI_BASE_MERGE_CARRY": "0"})
        self.assertEqual(decided, ("full", "full-ci label"))

    def test_other_events_labels_and_forks_are_untouched(self) -> None:
        self.assertFalse(head_tier.full_carry_rule_applies(_pr_event(("full-ci",))))  # a synchronize
        self.assertFalse(head_tier.full_carry_rule_applies(_labeled("some-label", ("full-ci",))))
        fork = _labeled("full-ci")
        fork["pull_request"]["head"]["repo"] = {"full_name": "someone/cmux"}
        self.assertFalse(head_tier.full_carry_rule_applies(fork))
        draft = _labeled("full-ci")
        draft["pull_request"]["draft"] = True
        self.assertFalse(head_tier.full_carry_rule_applies(draft))
        self.assertTrue(head_tier.full_carry_rule_applies(_labeled("full-ci")))
        # a synchronize with full-ci on: full-ci gave its full tier once (the one-shot full-ci rule), so it is not
        # the full-ci label's tier; with the one-shot switch off, full-ci is sticky and keeps the full tier
        self.assertNotEqual(self.decide(_pr_event(("full-ci",)))[0], ("full", "full-ci label"))
        with mock.patch.dict(os.environ, {head_tier.ONE_SHOT_VAR: "0"}):
            self.assertEqual(self.decide(_pr_event(("full-ci",)))[0], ("full", "full-ci label"))

    def test_the_patch_key_with_blobs_sees_a_merged_base_change(self) -> None:
        before = {"files": [{"filename": "a.rs", "status": "modified", "sha": "1", "patch": "@@ -1 +1 @@\n-x\n+y"}]}
        after = {"files": [{"filename": "a.rs", "status": "modified", "sha": "2", "patch": "@@ -5 +5 @@\n-x\n+y"}]}
        self.assertEqual(head_tier.patch_key(before), head_tier.patch_key(after))
        self.assertNotEqual(head_tier.patch_key(before, blobs=True), head_tier.patch_key(after, blobs=True))


class SameHeadLandCarryTests(unittest.TestCase):
    """ready-to-land added again to a head whose land tier and every check already passed there runs nothing and keeps
    cmux/land-tier success (goal ci-min-per-pr-30); anything red, running, unread, full-ci or the switch off runs the
    land tier as before."""

    SHA = "a" * 40
    CUTOFF = "2026-11-27T12:00:00Z"
    STATUSES = [{"context": "cmux/land-tier", "state": "success"}, {"context": "cmux/ios-fast", "state": "success"}]

    @staticmethod
    def check(name: str, conclusion: str | None, started: str = "2026-11-27T11:00:00Z", id_: int = 1,
              status: str = "completed") -> dict:
        return {"id": id_, "name": name, "status": status, "conclusion": conclusion, "started_at": started}

    def ev(self, labels: tuple[str, ...] = ("ready-to-land",), added: str = "ready-to-land") -> dict:
        ev = land_event(labels=labels, action="labeled", added=added)
        ev["pull_request"]["head"]["sha"] = self.SHA
        ev["pull_request"]["updated_at"] = self.CUTOFF
        return ev

    def decide(self, ev: dict, checks: list | None, statuses: list | None = None, switch: str = "1") -> tuple:
        real = head_tier.checks_at, head_tier.statuses_at
        try:
            head_tier.checks_at = lambda *a: checks
            head_tier.statuses_at = lambda *a: self.STATUSES if statuses is None else statuses
            with unittest.mock.patch.dict(os.environ, {"GH_TOKEN": "t", "GITHUB_REPOSITORY": "manaflow-ai/cmux",
                                                       "CI_LAND_TIER": "1", "CI_HEAVY_AT_LAND": "1",
                                                       "CI_SAME_HEAD_LAND_CARRY": switch}):
                decided, _ = head_tier.decide_with_facts("pull_request", ev)
                return decided, pr_router.land_status(ev, decided)
        finally:
            head_tier.checks_at, head_tier.statuses_at = real

    GREEN = [check.__func__("web bundle build", "success"), check.__func__("ios fast verdict", "success", id_=2),
             check.__func__("nightly", "skipped", id_=3)]

    def test_a_re_add_onto_an_all_green_head_runs_nothing_and_stays_landed(self) -> None:
        ev = self.ev()
        decided, status = self.decide(ev, self.GREEN)
        self.assertEqual(decided[0], "none", decided)
        self.assertTrue(head_tier.same_head_carried(decided))
        self.assertEqual(status, "success")
        start, _ = pr_router.route(ev, pr_router.load_manifest(), ["README.md"], decided=decided)
        self.assertEqual(start, [])

    def test_a_red_running_or_cancelled_check_runs_the_land_tier(self) -> None:
        for bad in (self.check("linux", "failure", id_=9), self.check("linux", "cancelled", id_=9),
                    self.check("linux", None, id_=9, status="in_progress"), self.check("linux", "timed_out", id_=9)):
            decided, _ = self.decide(self.ev(), self.GREEN + [bad])
            self.assertFalse(head_tier.same_head_carried(decided), (bad, decided))

    def test_a_newer_green_rerun_of_a_red_check_counts(self) -> None:
        checks = self.GREEN + [self.check("linux", "failure", "2026-11-27T10:00:00Z", 9),
                               self.check("linux", "success", "2026-11-27T11:30:00Z", 10)]
        self.assertTrue(head_tier.same_head_carried(self.decide(self.ev(), checks)[0]))

    def test_checks_this_event_started_are_not_its_proof(self) -> None:
        later = [self.check("web bundle build", "success", "2026-11-27T12:00:05Z")]
        self.assertFalse(head_tier.same_head_carried(self.decide(self.ev(), later)[0]))
        running = self.GREEN + [self.check("linux", None, "2026-11-27T12:00:05Z", 9, "queued")]
        self.assertTrue(head_tier.same_head_carried(self.decide(self.ev(), running)[0]))

    def test_a_status_not_success_or_no_land_status_runs_the_land_tier(self) -> None:
        for statuses in ([{"context": "cmux/land-tier", "state": "pending"}],
                         [{"context": "cmux/land-tier", "state": "success"}, {"context": "cmux/ios-fast", "state": "failure"}],
                         [{"context": "cmux/ios-fast", "state": "success"}]):
            self.assertFalse(head_tier.same_head_carried(self.decide(self.ev(), self.GREEN, statuses)[0]), statuses)

    def test_unread_full_ci_first_add_or_switch_off_runs_the_land_tier(self) -> None:
        self.assertFalse(head_tier.same_head_carried(self.decide(self.ev(), None)[0]))
        self.assertFalse(head_tier.same_head_carried(self.decide(self.ev(), [])[0]))
        self.assertFalse(head_tier.same_head_carried(self.decide(self.ev(), self.GREEN, switch="0")[0]))
        self.assertFalse(head_tier.same_head_carried(self.decide(self.ev(labels=("ready-to-land", "full-ci")), self.GREEN)[0]))
        self.assertFalse(head_tier.same_head_carried(self.decide(self.ev(labels=("full-ci",), added="full-ci"), self.GREEN)[0]))
        self.assertFalse(head_tier.same_head_carried(self.decide(self.ev(labels=()), self.GREEN, statuses=[])[0]))

    def test_the_switch_is_in_both_workflows(self) -> None:
        for name in ("pr-router.yml", "ci.yml"):
            text = (ROOT / ".github" / "workflows" / name).read_text()
            self.assertIn("CI_SAME_HEAD_LAND_CARRY: ${{ vars.CI_SAME_HEAD_LAND_CARRY || '1' }}", text)


class PostMergeTierTests(unittest.TestCase):
    """The post-merge tier rule (CI_POST_MERGE_TIER_PR): a batch-covered post-merge-tier workflow plans nothing on a
    feat-cmux-next pull request head; off by default, so nothing changes until the variable is 1."""

    def rule(self, ev: dict, workflow: str = "rust-workspaces.yml", switch: str = "1",
             event_name: str = "pull_request"):
        return head_tier.post_merge_tier(event_name, ev, workflow, switch, root=str(ROOT))

    def test_the_two_largest_batch_covered_workflows_are_in_the_set(self) -> None:
        listed = head_tier.batch_post_merge_workflows(str(ROOT))
        self.assertIn("rust-workspaces.yml", listed)
        self.assertIn("cmux-tui-spec.yml", listed)
        # Post-merge tier but run by a push, not the batch: kept on PRs by this rule.
        self.assertNotIn("test-ios.yml", listed)

    def test_on_a_landing_head_is_none(self) -> None:
        ev = land_event(labels=("ready-to-land",), action="labeled", added="ready-to-land")
        decided = self.rule(ev)
        self.assertEqual(decided[0], "none")
        self.assertIn("post-merge batch", decided[1])
        self.assertEqual(self.rule(ev, workflow="cmux-tui-spec.yml")[0], "none")

    def test_off_by_default_and_when_zero(self) -> None:
        ev = land_event(labels=("ready-to-land",))
        self.assertIsNone(self.rule(ev, switch="0"))
        self.assertIsNone(self.rule(ev, switch=""))
        with unittest.mock.patch.dict(os.environ, {}):
            os.environ.pop("CI_POST_MERGE_TIER_PR", None)
            self.assertIsNone(head_tier.post_merge_tier("pull_request", ev, "rust-workspaces.yml", root=str(ROOT)))

    def test_full_ci_other_bases_forks_pushes_and_other_workflows_keep_their_tier(self) -> None:
        self.assertIsNone(self.rule(land_event(labels=("full-ci",), action="labeled", added="full-ci")))
        self.assertIsNone(self.rule(land_event(base="leo/stack")))
        self.assertIsNone(self.rule(land_event(head_repo="someone/cmux")))
        self.assertIsNone(self.rule(land_event(), event_name="push"))
        for workflow in ("pr-router.yml", "ci.yml", "cmux-next.yml", "test-ios.yml", ""):
            self.assertIsNone(self.rule(land_event(), workflow=workflow), workflow)

    def test_unreadable_config_or_switch_off_is_empty(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(head_tier.batch_post_merge_workflows(tmp), set())
            (Path(tmp) / ".github").mkdir()
            checks = json.loads((ROOT / ".github" / "post-merge-checks.json").read_text())
            checks["merge_tier"]["switch"] = "off"
            (Path(tmp) / ".github" / "post-merge-checks.json").write_text(json.dumps(checks))
            (Path(tmp) / ".github" / "post-merge-batch.json").write_text(
                (ROOT / ".github" / "post-merge-batch.json").read_text())
            self.assertEqual(head_tier.batch_post_merge_workflows(tmp), set())

    def test_config_missing_on_disk_is_read_from_head(self) -> None:
        # A reused pool workspace whose sparse reapply refused has both files in HEAD but not on disk
        # (cmux-tui-spec run 46148570367 planned `full`): the rule reads HEAD's copies.
        with tempfile.TemporaryDirectory() as tmp:
            git = ["git", "-C", tmp, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
            subprocess.run(["git", "init", "-q", tmp], check=True)
            (Path(tmp) / ".github").mkdir()
            for name in ("post-merge-checks.json", "post-merge-batch.json"):
                (Path(tmp) / ".github" / name).write_text((ROOT / ".github" / name).read_text())
            subprocess.run([*git, "add", "-A"], check=True)
            subprocess.run([*git, "commit", "-q", "-m", "c"], check=True)
            want = head_tier.batch_post_merge_workflows(tmp)
            self.assertIn("cmux-tui-spec.yml", want)
            for name in ("post-merge-checks.json", "post-merge-batch.json"):
                (Path(tmp) / ".github" / name).unlink()
            self.assertEqual(head_tier.batch_post_merge_workflows(tmp), want)

    def test_decide_reads_the_run_s_workflow_and_the_switch(self) -> None:
        ev = land_event(labels=("ready-to-land",), action="labeled", added="ready-to-land")
        ref = "manaflow-ai/cmux/.github/workflows/rust-workspaces.yml@refs/pull/1/merge"
        with unittest.mock.patch.dict(os.environ, {"CI_POST_MERGE_TIER_PR": "1", "GITHUB_WORKFLOW_REF": ref}):
            self.assertEqual(head_tier.decide("pull_request", ev)[0], "none")
        router = "manaflow-ai/cmux/.github/workflows/pr-router.yml@refs/pull/1/merge"
        with unittest.mock.patch.dict(os.environ, {"CI_POST_MERGE_TIER_PR": "1", "GITHUB_WORKFLOW_REF": router,
                                                   "CI_SAME_HEAD_LAND_CARRY": "0", "CI_FULL_CI_BASE_MERGE_CARRY": "0",
                                                   "CI_IDLE_BASE_MERGE_SKIP": "0", "CI_SYNC_MERGE_CHEAP": "0",
                                                   "CI_GREEN_BASE_MERGE_SKIP": "0", "CI_LAND_CARRY": "0",
                                                   "CI_RED_BASE_MERGE_RERUN": "0"}):
            self.assertNotEqual(head_tier.decide("pull_request", ev)[0], "none")

    def test_both_workflows_pass_the_switch(self) -> None:
        # rust-workspaces keeps the rule on; cmux-tui-spec went back to tier 2 (RFD 0200's rollback rule): default off.
        for workflow, default in (("cmux-tui-spec.yml", "0"), ("rust-workspaces.yml", "1")):
            text = (ROOT / ".github" / "workflows" / workflow).read_text()
            self.assertIn("CI_POST_MERGE_TIER_PR: ${{ vars.CI_POST_MERGE_TIER_PR || '%s' }}" % default, text, workflow)

    def test_a_sparse_tier_job_checks_out_the_post_merge_config(self) -> None:
        # head_tier.py's post-merge rule reads these two files; a job that runs `head_tier.py tier` from a sparse
        # checkout without them reads no config and plans `full` on every head (cmux-tui-spec.yml, 11-28: 39 PR
        # runs, ~917 runner-min in 3.5 h, after #63989 turned the rule on).
        needed = ("/.github/post-merge-checks.json", "/.github/post-merge-batch.json")
        checked = 0
        for path in sorted((ROOT / ".github" / "workflows").glob("*.yml")):
            text = path.read_text()
            if "head_tier.py tier" not in text or "jobs:" not in text:
                continue
            body = text.split("\njobs:\n", 1)[-1]
            for job in re.split(r"\n(?=  [A-Za-z0-9_-]+:\n)", body):
                if "head_tier.py tier" not in job:
                    continue
                lines = job.splitlines()
                for i, line in enumerate(lines):
                    m = re.match(r"^(\s*)sparse-checkout:\s*(.*)$", line)
                    if not m:
                        continue
                    value = m.group(2).strip()
                    if value.endswith("|"):
                        indent = len(m.group(1))
                        block = []
                        for nxt in lines[i + 1:]:
                            if nxt.strip() and len(nxt) - len(nxt.lstrip()) <= indent:
                                break
                            block.append(nxt.strip())
                        patterns = [b for b in block if b]
                    else:
                        patterns = [value] if value else []
                    if not patterns:
                        continue
                    checked += 1
                    for want in needed:
                        self.assertIn(want, patterns, f"{path.name}: a sparse checkout in a head_tier.py tier job")
        self.assertGreater(checked, 0)


class ReadSparesTests(unittest.TestCase):
    """head_tier.read_with_spares: a spent job-token hour asks the spare read tokens instead of failing open."""

    LIMITED = (403, b'{"message": "API rate limit exceeded for installation ID 1."}', {})

    def _req(self) -> "head_tier.urllib.request.Request":
        return head_tier.urllib.request.Request("https://api.github.com/repos/o/r/actions/runs",
                                                headers={"Authorization": "Bearer job"})

    def test_spent_hour_moves_to_the_next_spare(self) -> None:
        seen: list[str] = []

        def call(req):
            seen.append(req.get_header("Authorization"))
            return self.LIMITED if len(seen) < 3 else (200, b'{"ok": 1}', {})

        with mock.patch.dict(os.environ, {head_tier.READ_TOKENS_VAR: "job app pool1 pool2"}):
            status, body, _ = head_tier.read_with_spares(self._req(), call)
        self.assertEqual(status, 200)
        # The request's own token is not asked twice; pool2 is never needed.
        self.assertEqual(seen, ["Bearer job", "Bearer app", "Bearer pool1"])

    def test_a_permission_refusal_or_success_asks_no_spare(self) -> None:
        for answer in ((200, b"{}", {}), (403, b'{"message": "Resource not accessible by integration"}', {}),
                       (404, b"{}", {})):
            calls: list[int] = []

            def call(req, answer=answer):
                calls.append(1)
                return answer

            with mock.patch.dict(os.environ, {head_tier.READ_TOKENS_VAR: "app pool1"}):
                self.assertEqual(head_tier.read_with_spares(self._req(), call), answer)
            self.assertEqual(len(calls), 1)

    def test_no_spares_keeps_the_rate_limited_answer(self) -> None:
        with mock.patch.dict(os.environ, {head_tier.READ_TOKENS_VAR: "  "}):
            self.assertEqual(head_tier.read_with_spares(self._req(), lambda r: self.LIMITED), self.LIMITED)

    def test_the_app_token_reads_first_and_the_job_token_is_not_asked(self) -> None:
        """The shared GITHUB_TOKEN hour (about 30k/h of demand on a 5k/h budget, 2026-11-29) is asked only when the
        App's own hour cannot answer."""
        seen: list[str] = []

        def call(req):
            seen.append(req.get_header("Authorization"))
            return 200, b'{"ok": 1}', {}

        with mock.patch.dict(os.environ, {head_tier.READ_FIRST_VAR: "app", head_tier.READ_TOKENS_VAR: "app pool1"}):
            self.assertEqual(head_tier.read_with_spares(self._req(), call)[0], 200)
        self.assertEqual(seen, ["Bearer app"])

    def test_an_app_refusal_falls_back_to_the_job_token_then_the_pool(self) -> None:
        """The App read token has no checks: read, so a check-runs read it refuses is asked on the job token; a spent
        job hour then moves to the pool tokens, never back to the App."""
        for app_answer in ((403, b'{"message": "Resource not accessible by integration"}', {}), self.LIMITED,
                           OSError("reset")):
            seen: list[str] = []

            def call(req, app_answer=app_answer):
                seen.append(req.get_header("Authorization"))
                if seen[-1] == "Bearer app":
                    if isinstance(app_answer, Exception):
                        raise app_answer
                    return app_answer
                return self.LIMITED if seen[-1] == "Bearer job" else (200, b"{}", {})

            with mock.patch.dict(os.environ, {head_tier.READ_FIRST_VAR: "app",
                                              head_tier.READ_TOKENS_VAR: "app pool1 pool2"}):
                self.assertEqual(head_tier.read_with_spares(self._req(), call)[0], 200)
            self.assertEqual(seen, ["Bearer app", "Bearer job", "Bearer pool1"])

    def test_no_first_token_keeps_the_job_token_first(self) -> None:
        seen: list[str] = []

        def call(req):
            seen.append(req.get_header("Authorization"))
            return 200, b"{}", {}

        with mock.patch.dict(os.environ, {head_tier.READ_FIRST_VAR: "", head_tier.READ_TOKENS_VAR: "app"}):
            head_tier.read_with_spares(self._req(), call)
        self.assertEqual(seen, ["Bearer job"])

    def test_runs_at_reads_through_a_spent_job_token(self) -> None:
        """The green and carry rules' previous-head runs read (run 46159124593's case): the job token is rate
        limited, the App spare answers, so runs_at returns the runs rather than None (which kept the affected tier)."""
        runs = {"total_count": 1, "workflow_runs": [{"id": 1, "path": "a.yml", "status": "completed",
                                                      "conclusion": "success"}]}

        def fake(req, seconds=None, **_):
            if req.get_header("Authorization") == "Bearer job":
                return self.LIMITED
            return 200, json.dumps(runs).encode(), {}

        import deadline_http
        with mock.patch.dict(os.environ, {head_tier.READ_TOKENS_VAR: "app"}), \
                mock.patch.object(deadline_http, "request", side_effect=fake):
            got = head_tier.runs_at("o/r", "a" * 40, "job")
        self.assertEqual(got, runs["workflow_runs"])
        self.assertTrue(head_tier.green_previous(got))

    def test_router_route_step_passes_the_spares(self) -> None:
        text = (ROOT / ".github" / "workflows" / "pr-router.yml").read_text()
        route = text.split("      - name: Route\n", 1)[1].split("      - name:", 1)[0]
        self.assertIn("CI_ROUTER_READ_TOKENS: ${{ steps.route-read-token.outputs.token }}", route)
        self.assertIn("CI_ROUTER_READ_FIRST: ${{ steps.route-read-token.outputs.token }}", route)
        mint = text.split("      - name: Mint the route read token\n", 1)[1].split("      - name:", 1)[0]
        self.assertIn("continue-on-error: true", mint)
        self.assertIn("permission-actions: read", mint)
        self.assertNotIn("write", mint)


class RouterReadBudgetTests(unittest.TestCase):
    """The router's reads stop once the answer is known (Leo-Ask-Trace: ask-27afebf74d): each test counts the reads
    a fake transport sees and checks the answer is the one every read gave."""

    job = staticmethod(RouterRerunPlanTests.job)
    router_run = staticmethod(SameHeadRerunTests.router_run)
    ENV = {"GITHUB_RUN_ID": "1000", "GITHUB_REPOSITORY": "manaflow-ai/cmux", "GH_TOKEN": "t"}

    def carry(self, ev: dict, jobs_by_run: dict, candidates=None, moved=None):
        reads = {"runs": 0, "jobs": [], "moved": []}
        runs = [self.router_run(i) for i in jobs_by_run]

        def runs_reader(*a):
            reads["runs"] += 1
            return runs

        def jobs_reader(run, *a):
            reads["jobs"].append(run["id"])
            return jobs_by_run.get(run["id"])

        def moved_reader(repo, base, path, since, token):
            reads["moved"].append(path)
            return moved(path) if moved else False

        with unittest.mock.patch.dict(os.environ, self.ENV):
            got = pr_router.same_head_carry(ev, ("full", "ready-to-land"), pr_router.load_manifest(),
                                            runs_reader=runs_reader, jobs_reader=jobs_reader, moved=moved_reader,
                                            candidates=candidates)
        return got, reads

    def every_callee_jobs(self, conclusion: str = "success") -> list:
        names = pr_router.caller_names(pr_router.ENTRY.read_text())
        return [self.job(f"{prefix} / j", conclusion) for callee, prefixes in names.items() for prefix in prefixes]

    def test_older_runs_are_not_read_once_the_newest_decides_every_callee(self) -> None:
        ev = _pr_event((), "reopened")
        newest = self.every_callee_jobs()
        older = self.every_callee_jobs("failure")
        got, reads = self.carry(ev, {700: newest, 600: older, 500: older})
        self.assertEqual(reads["jobs"], [700])  # before: [700, 600, 500]
        self.assertIn("cmux-next-compile-preflight.yml", got)

    def test_a_callee_skipped_in_the_newest_run_still_reads_further_back(self) -> None:
        ev = _pr_event((), "reopened")
        newer = [self.job("compile preflight / web bundle build", "skipped", 0)]
        older = [self.job("compile preflight / web bundle build")]
        got, reads = self.carry(ev, {600: newer, 500: older}, candidates={"cmux-next-compile-preflight.yml"})
        self.assertEqual(got, {"cmux-next-compile-preflight.yml"})
        self.assertEqual(reads["jobs"], [600, 500])

    def test_no_candidate_reads_nothing(self) -> None:
        ev = _pr_event((), "reopened")
        got, reads = self.carry(ev, {500: self.every_callee_jobs()}, candidates=set())
        self.assertEqual((got, reads["runs"], reads["jobs"], reads["moved"]), (set(), 0, [], []))

    def test_a_path_irrelevant_callee_reads_no_receipts(self) -> None:
        ev = _pr_event((), "reopened")
        callee = "classic-api-guard.yml"
        config = {"types": ["reopened"], "draft": True, "paths": ["Sources/**"]}
        start, why, wanted = pr_router.route_candidates(ev, {callee: config}, ["docs/x.md"],
                                                         decided=("full", "ready"))
        got, reads = self.carry(ev, {500: self.every_callee_jobs()}, candidates=wanted)
        self.assertEqual(start, [])
        self.assertEqual(why[callee], "its path filter admits no changed file")
        self.assertEqual((got, reads["runs"], reads["jobs"], reads["moved"]), (set(), 0, [], []))

    def test_the_router_workflow_history_is_asked_once_per_run(self) -> None:
        ev = _pr_event((), "reopened")
        got, reads = self.carry(ev, {500: self.every_callee_jobs()})
        router = f".github/workflows/{pr_router.ENTRY.name}"
        self.assertEqual(reads["moved"].count(router), 1)  # before: once per proved callee
        self.assertEqual(len(reads["moved"]), len(set(reads["moved"])))
        got_moved, _ = self.carry(ev, {500: self.every_callee_jobs()}, moved=lambda path: path == router)
        self.assertEqual(got_moved, set())

    def test_explicit_label_and_step_table_routes_do_not_offer_reuse(self) -> None:
        ev = {**_pr_event((), "labeled"), "label": {"name": "verify"}}
        callees = {"check.yml": {"types": ["labeled"], "labels": ["verify"]},
                   "pr-pipeline.yml": {"types": ["labeled"]},
                   "ordinary.yml": {"types": ["labeled"]}}
        start, _, wanted = pr_router.route_candidates(ev, callees, None, decided=("full", "ready"))
        self.assertEqual(set(start), set(callees))
        self.assertEqual(wanted, {"ordinary.yml"})
        start, _ = pr_router.route(ev, callees, None, decided=("full", "ready"), same_head=set(callees))
        self.assertEqual(start, ["check.yml", "pr-pipeline.yml"])

    def test_decide_reads_the_previous_heads_runs_once(self) -> None:
        ev = {"action": "synchronize", "pull_request": {
            "draft": False, "base": {"ref": "feat-cmux-next", "repo": {"full_name": "manaflow-ai/cmux"}},
            "head": {"sha": "a" * 40, "repo": {"full_name": "manaflow-ai/cmux"}},
            "labels": [{"name": "ready-to-land"}]}}
        calls = []
        env = {**self.ENV, "CI_LAND_FULL_PER_PR": "1", "CI_LABELLED_BASE_MERGE_SKIP": "0",
               "CI_RED_BASE_MERGE_RERUN": "1"}
        facts = {"base_merge_only": True, "own_last": time.time(), "previous": "b" * 40}
        with unittest.mock.patch.dict(os.environ, env), \
                unittest.mock.patch.object(head_tier, "head_facts", lambda *a, **k: dict(facts)), \
                unittest.mock.patch.object(head_tier, "land_status_at",
                                           lambda *a: calls.append(("status", a[1])) or "success"), \
                unittest.mock.patch.object(head_tier, "same_patch_facts", lambda e: {}), \
                unittest.mock.patch.object(head_tier, "runs_at", lambda *a: calls.append(("runs", a[1])) or [
                    {"id": 1, "path": "ci.yml", "status": "completed", "conclusion": "success"}]):
            decided = head_tier.decide("pull_request", ev)
        self.assertEqual(calls.count(("runs", "b" * 40)), 1, calls)  # before: 2 (rerun rule, then carry rule)
        self.assertTrue(head_tier.carried(decided) or decided[0] in ("none", "full", "cheap"), decided)
