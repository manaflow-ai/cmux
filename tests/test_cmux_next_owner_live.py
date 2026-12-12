#!/usr/bin/env python3
"""scripts/cmux-next/owner_live.py and guardrails.owner_route: an OWNERS.md owner resolves to a live session.

The regression: cmux#50549's push into cmux-tui/crates/acpmux/ printed "owner PL-acpmux (session cmux-4f; lead
decision 2026-10-23)" on 2026-11-22, a month after cmux-4f had ended; the warning reached no one. Now the owner cell
resolves at push time (an `owns=` holder, the named session, its successor, the Performance Lead, the coordinator)
and that live session is sent one notice per area and pushed head.
"""
import importlib.util
import json
import os
import re
import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parent.parent


def _load(name, rel):
    spec = importlib.util.spec_from_file_location(name, ROOT / rel)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


live = _load("cmux_next_owner_live", "scripts/cmux-next/owner_live.py")
CELL = "PL-acpmux (session cmux-4f; lead decision 2026-10-23)"


def hold(*args, **kw):
    return live.holder(*args, worked=ANY, **kw)


def route(guardrails, *args, **kw):
    return guardrails.owner_route(*args, worked=ANY, **kw)


def row(name, status="idle", sid=None, updated=1, createdAt=None, **tags):
    out = {"name": name, "status": status, "sessionId": sid or f"id-{name}", "updatedAt": updated, "tags": tags or None}
    if createdAt is not None:
        out["createdAt"] = createdAt
    return out


ANY = lambda r: (0, 1)  # noqa: E731  every lane committed in the area (the role tests' premise)
NONE = lambda r: None  # noqa: E731  commits read, nobody's in the area
ROLE = "committed in the area last (1970-01-01)"
GONE = "no live lane owns it (owns= tag)"


class Holder(unittest.TestCase):
    def test_the_cell_of_2026_11_22_names_a_workstream_and_a_session(self):
        self.assertEqual(live.cell_names(CELL), (["PL-acpmux"], ["cmux-4f"]))
        self.assertEqual(live.cell_names("a590 (sidebar-owner agent)"), ([], []))

    def test_an_owns_tag_wins_over_the_named_session(self):
        rows = [row("host-a/cmux-4f"), row("host-b/acpmux-keeper", owns="PL-daemon,PL-acpmux")]
        self.assertEqual(live.holder(CELL, rows, ""), ("host-b/acpmux-keeper", "holds owns=PL-acpmux"))

    def test_a_role_cell_names_lanes_by_glob_and_the_newest_live_one_holds_it(self):
        cell = "PL-instant (lanes tabs-refine,tab-strip-*; coordinator rule 2026-11-23)"
        self.assertEqual(live.cell_lanes(cell), ["tabs-refine", "tab-strip-*"])
        rows = [row("h1/tab-strip-old", "closed", updated=9), row("h2/tab-strip-pins", updated=3),
                row("h3/tabs-refine", "ready", updated=5), row("h4/sidebar-x", updated=99)]
        # a lane name filling the glob, with or without commits in the area, holds nothing: only an owns= tag does
        self.assertEqual(live.holder(cell, rows, "", worked=ANY)[0], None)
        self.assertEqual(live.holder(cell, rows, "")[0], None)
        self.assertEqual(live.holder(cell, rows, "", worked=NONE)[0], None)

    def test_a_pr_finisher_named_for_the_area_never_holds_the_role(self):
        # 2026-11-23: `lanes *sidebar*` sent every sidebar push to finish-cmux-52161-sidebar, a one-PR finisher.
        cell = "sidebar lanes: lanes *sidebar* (coordinator rule 2026-11-23)"
        rows = [row("g9/finish-cmux-52161-sidebar", "running", updated=99), row("g12/sidebar-running-tree", updated=3)]
        self.assertIsNone(live.holder(cell, rows, "", worked=ANY)[0])
        only = [row("g9/finish-cmux-52161-sidebar", "running"), row("c/coord", owns="coordinator")]
        self.assertEqual(live.holder(cell, only, "", worked=ANY)[0], "c/coord")
        self.assertFalse(live.FINISHER.match("sidebar-finish-pass"))
        self.assertTrue(live.FINISHER.match("finish-cmux-52161"))

    def test_a_lane_that_only_mentions_the_area_never_holds_the_role(self):
        # 2026-11-25: `lanes *sidebar*` sent ~12 "you hold it now" notices in two days to rex-sidebar-look, a lane on
        # one sidebar PR (cmux#54990). A glob is anchored at the name's start; with no lane of the area, the push
        # goes the unheld way.
        cell = "sidebar lanes: lanes *sidebar* (coordinator rule 2026-11-23)"
        rows = [row("g7/rex-sidebar-look", "running", updated=99), row("g9/finish-cmux-52161-sidebar", updated=98),
                row("g3/sidebar-owner", updated=2)]
        self.assertIsNone(live.holder(cell, rows, "", worked=ANY)[0])
        rows = rows[:2] + [row("c/coord", owns="coordinator")]
        who, how = live.holder(cell, rows, "", worked=NONE)
        self.assertEqual((who, how), ("c/coord", f"{GONE}; the coordinator"))
        self.assertTrue(live.is_fallback(how))
        tagged = rows + [row("g7/rex-sidebar-look-2", owns="PL-sidebar")]
        self.assertEqual(hold("PL-sidebar, else lanes *sidebar*", tagged, "")[0], "g7/rex-sidebar-look-2")
        for name, globs in [("ghostty-scroll", ["*-ghostty*"]), ("tdaemon-journal", ["*tdaemon*"]),
                            ("tab-strip-pins", ["tab-strip*"]), ("tabs-refine", ["tabs-refine"])]:
            self.assertTrue(live.fills_role(name, globs), name)
        for name, globs in [("rex-sidebar-look", ["*sidebar*"]), ("finish-cmux-52161-sidebar", ["*sidebar*"]),
                            ("chat-hover-card-pin", ["*hover-card*"]), ("cmux-tdaemon", ["*tdaemon*"]),
                            ("sidebar-owner", ["tabs-*"])]:
            self.assertFalse(live.fills_role(name, globs), name)

    # 2026-11-28: seven pushes into CmuxNextSidebar told sidebar-bench-chiefs-61230-2, a benchmark lane that had never
    # committed there, "you hold it now": its name starts with the word the anchored `*sidebar*` glob reads. In two
    # the pushing session itself was told. (head, pusher, branch) of each, as the notices named them.
    MISROUTES_1128 = [
        ("ab1d2f99adce", "hetzner-2/goal-ci-runner-100k-r4", "lane/ssf-port-sidebar-layout"),
        ("e54670f4e797", "gcp-codex-swarm-07/rfd-0140-status-icon-gallery", "lane/rfd0140-status-icon-swift"),
        ("3a4c51c69703", "gcp-codex-swarm-07/rfd-0140-status-icon-gallery", "lane/rfd0140-status-icon-swift"),
        ("8b4698939870", "gcp-codex-swarm-07/feed-design-feed-style-281116-bdb0", "HEAD"),
        ("c5b79e731ed2", "hetzner-2/goal-ci-runner-100k-r4", "lane/ssf-port-sidebar-layout"),
        ("0c2a2f26cd29", "gcp-codex-swarm-07/feed-design-feed-style-281116-bdb0", "lane/feed-sidebar-snap"),
        ("d0e77039331c", "gcp-codex-swarm-07/rfd-0140-status-icon-gallery", "HEAD"),
    ]
    SIDEBAR_CELL = "sidebar lanes: lanes *sidebar* (coordinator rule 2026-11-23: the live lane working in it; a590 ended)"
    BENCH = "fs-agent-lane-14/sidebar-bench-chiefs-61230-2"

    def _sidebar_listing(self):
        """The 11-28 listing's sidebar-named sessions (the bench lane newest), the three pushers and a coordinator;
        WORKED: who committed in CmuxNextSidebar, the pushers newest."""
        rows = [row(self.BENCH, "running", updated=99, createdAt=1_795_862_641_611),
                row("fs-agent-lane-33/finish-cmux-60227-sidebar-2", updated=5, createdAt=1_795_000_000_000),
                row("gcp-agent-lane-5/goal-sidebar-customization-shipped-8-of-12-shipp", updated=4,
                    createdAt=1_795_000_000_000),
                row("fs-agent-lane-22/dsa-macos-sidebar-settings", updated=3),
                row("hetzner-2/goal-ci-runner-100k-r4", "running", updated=50),
                row("gcp-codex-swarm-07/rfd-0140-status-icon-gallery", "running", updated=51),
                row("gcp-codex-swarm-07/feed-design-feed-style-281116-bdb0", "running", updated=52),
                row("c/coord", "running", owns="coordinator")]
        commits = {"fs-agent-lane-33/finish-cmux-60227-sidebar-2": (1_795_100_000, 1_795_800_000),
                   "gcp-agent-lane-5/goal-sidebar-customization-shipped-8-of-12-shipp": (1_795_100_000, 1_795_700_000),
                   "hetzner-2/goal-ci-runner-100k-r4": (1_795_850_000, 1_795_870_000),
                   "gcp-codex-swarm-07/rfd-0140-status-icon-gallery": (1_795_850_000, 1_795_871_000),
                   "gcp-codex-swarm-07/feed-design-feed-style-281116-bdb0": (1_795_850_000, 1_795_872_000)}
        return rows, lambda r: commits.get(r["name"])

    def test_the_1128_sidebar_pushes_go_to_the_coordinator_never_a_name_a_commit_or_the_pusher(self):
        rows, worked = self._sidebar_listing()
        # No row carries an owns= tag, so nobody holds the area: not the bench lane by its name, not a committer
        # (even with the commits read), not the pusher. The coordinator is the fallback.
        for head, pusher, branch in self.MISROUTES_1128:
            for read in (None, worked):
                who, how = live.holder(self.SIDEBAR_CELL, rows, "", "Sidebar", pusher, branch, read)
                self.assertEqual((who, how), ("c/coord", f"{GONE}; the coordinator"), head)

    def test_an_owns_tag_still_outranks_the_committers_and_a_young_session_never_holds_by_commits(self):
        rows, worked = self._sidebar_listing()
        tagged = rows + [row("g2/sidebar-keeper", owns="sidebar")]
        self.assertEqual(live.holder(self.SIDEBAR_CELL, tagged, "", "Sidebar", "hetzner-2/goal-ci-runner-100k-r4",
                                     "lane/ssf-port-sidebar-layout", worked), ("g2/sidebar-keeper", "holds owns=sidebar"))
        # a session started after its first commit in the area did not write it (a rotated or adopted name)
        young = [row("h/late", createdAt=1_795_900_000_000), row("c/coord", owns="coordinator")]
        self.assertEqual(live.holder(self.SIDEBAR_CELL, young, "", "Sidebar", None, None,
                                     lambda r: (1_795_850_000, 1_795_950_000) if r["name"] == "h/late" else None)[0],
                         "c/coord")

    def test_the_pusher_is_never_the_answer_of_a_later_step(self):
        cell = "PL-acpmux (session cmux-4f)"
        rows = [row("h1/cmux-4f", "running"), row("c/coord", owns="coordinator")]
        self.assertEqual(live.holder(cell, rows, "", None, "h1/cmux-4f")[0], "c/coord")
        self.assertEqual(live.holder(cell, rows[1:], "", None, "c/coord"), (None, f"{GONE}; no live lead or coordinator"))

    def test_an_agent_id_is_the_keyed_hash_acpmux_mints(self):
        # opaque_agent_id_tests.rs: Key(b"0123456789abcdef").id("Lane-Host", "claude", "s1") == aid-6ca1e7736f56c73fb9b8
        key = b"0123456789abcdef"
        r = {"name": "Lane-Host/x", "harness": "claude", "agentSessionId": "s1", "retiredAgentSessionIds": ["s0"]}
        self.assertIn("aid-6ca1e7736f56c73fb9b8", live.agent_ids(r, key, "other"))
        self.assertEqual(len(live.agent_ids(r, key, "other")), 2)
        bare = {"name": "x", "harness": "claude", "agentSessionId": "s1"}
        self.assertEqual(live.agent_ids(bare, key, "LANE-HOST"), {"aid-6ca1e7736f56c73fb9b8"})
        worked = live.worked_by({"aid-6ca1e7736f56c73fb9b8": (5, 9)}, key, "lane-host")
        self.assertEqual(worked(bare), (5, 9))
        self.assertIsNone(worked({"name": "y", "harness": "claude", "agentSessionId": "s2"}))
        self.assertIsNone(live.worked_by(None, key))
        self.assertIsNone(live.worked_by({}, None))

    def test_area_work_reads_agent_session_trailers_under_the_area_paths(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        repo = Path(tmp.name)
        env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
               "GIT_COMMITTER_EMAIL": "t@t"}

        def commit(path, aid, when):
            (repo / path).parent.mkdir(parents=True, exist_ok=True)
            (repo / path).write_text(f"{aid} {when}\n")
            subprocess.run(["git", "add", "-A"], cwd=repo, env=env, check=True)
            stamp = {"GIT_AUTHOR_DATE": f"@{when} +0000", "GIT_COMMITTER_DATE": f"@{when} +0000"}
            subprocess.run(["git", "commit", "-qm", f"c\n\nAgent-Session: https://cmux.com/deeplink/agent?id={aid}"],
                           cwd=repo, env={**env, **stamp}, check=True)

        subprocess.run(["git", "init", "-q"], cwd=repo, env=env, check=True)
        import time as _t
        now = int(_t.time())
        a, b = "aid-" + "a" * 20, "aid-" + "b" * 20
        commit("Sources/CmuxNextSidebar/Logic/Rules.swift", a, now - 3000)
        commit("Sources/CmuxNextSidebar/Views/Row.swift", a, now - 1000)
        commit("Sources/Other/Thing.swift", b, now - 500)
        work = live.area_work(repo, ["Sources/CmuxNextSidebar/"])
        self.assertEqual(work, {a: (now - 3000, now - 1000)})
        self.assertEqual(live.area_work(repo, ["Sources/*/Thing.swift"]), {b: (now - 500, now - 500)})
        self.assertIsNone(live.area_work(repo / "missing", ["Sources/"]))
        self.assertIsNone(live.area_work(repo, []))

    def test_a_squash_merge_keeps_the_agent_session_that_area_work_reads(self):
        # GitHub squashes a lane into feat-cmux-next and the lane branch is deleted: only the squash commit is left.
        # Its message (the shape of cmux#64561's) puts Agent-Session in its own paragraph above the Co-authored-by
        # block, so git's `%(trailers)` (last paragraph only) misses it; area_work reads it from the body.
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        repo = Path(tmp.name)
        env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
               "GIT_COMMITTER_EMAIL": "t@t"}

        def git(*args):  # no hooks: this host's commit-msg hook would add its own Agent-Session trailer
            return subprocess.run(["git", "-c", "core.hooksPath=/dev/null", *args], cwd=repo, env=env, check=True,
                                  capture_output=True, text=True).stdout.strip()

        aid, other = "aid-" + "c" * 20, "aid-" + "d" * 20
        git("init", "-q", "-b", "main")
        (repo / "README").write_text("x\n")
        git("add", "-A")
        git("commit", "-qm", "base")
        git("checkout", "-qb", "lane/sidebar-port")
        for i in (1, 2):
            path = repo / "Sources/CmuxNextSidebar" / f"F{i}.swift"
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(f"{i}\n")
            git("add", "-A")
            git("commit", "-qm", f"part {i}\n\nAgent-Session: https://cmux.com/deeplink/agent?id={aid}")
        git("checkout", "-q", "main")
        git("merge", "-q", "--squash", "lane/sidebar-port")
        git("commit", "-qm", f"sidebar: port rows (#1)\n\nBody, which names {other} in passing.\n\n\n"
            f"Agent-Session: https://cmux.com/deeplink/agent?id={aid}&model=claude-opus-5-5\n\n"
            "Co-authored-by: Someone <s@example.com>\nCo-authored-by: Claude Opus 5.5 <noreply@anthropic.com>")
        git("branch", "-qD", "lane/sidebar-port")
        self.assertEqual(git("log", "-1", "--format=%(trailers:key=Agent-Session,valueonly)"), "")
        work = live.area_work(repo, ["Sources/CmuxNextSidebar/"])
        self.assertEqual(set(work or {}), {aid})

    def test_a_tag_the_full_listing_dropped_is_read_from_the_filtered_one(self):
        rows = [{"name": "h2/acpmux-owner", "sessionId": "s1", "status": "ready", "tags": None, "updatedAt": 1}]
        merged = live.merge_tagged(rows, [{"name": "h2/acpmux-owner", "sessionId": "s1", "tags": {"owns": "PL-acpmux"}}])
        self.assertEqual(live.holder("PL-acpmux (session cmux-4f)", merged, ""), ("h2/acpmux-owner", "holds owns=PL-acpmux"))
        self.assertIs(live.merge_tagged(rows, []), rows)

    def test_an_owns_tag_still_wins_over_a_role(self):
        cell = "PL-instant (lanes tabs-refine)"
        rows = [row("h3/tabs-refine"), row("h5/keeper", owns="PL-instant")]
        self.assertEqual(live.holder(cell, rows, "")[0], "h5/keeper")

    def test_an_owns_tag_naming_the_area_holds_it(self):
        # 2026-11-27 01:20Z: gcp-agent-lane-13/goal-next-code-shrinks-a-2-2 was live and tagged owns=package-layering,
        # yet a push into the area still told the coordinator it "has no live holder (PL-arch, else lanes ...)": only
        # the PL- token was read. Chromium hosting and Guardrails were tagged by name the same night.
        area = "Package layering, signpost catalog (CmuxNextSignposts names; app moves out of CmuxNextApp)"
        cell = ("PL-arch, else lanes arch-*,*layering*,*signpost* (coordinator rule 2026-11-23: the live lane working "
                "in it; Performance Lead, 2026-10-23); new signpost names: PL-arch + PL-telemetry")
        coord = row("cosmic-gray/claude-sr2-coord", "running", owns="coordinator")
        holder_row = row("gcp-agent-lane-13/goal-next-code-shrinks-a-2-2", "ready", owns="package-layering")
        self.assertEqual(live.holder(cell, [coord, holder_row], "", area),
                         ("gcp-agent-lane-13/goal-next-code-shrinks-a-2-2", "holds owns=package-layering"))
        # the area's own words, any case, a comma list, or the whole name
        for tag in ("Package layering", "PACKAGE-LAYERING, other", area, "package layering, signpost catalog"):
            rows = [coord, row("h/keeper", owns=tag)]
            self.assertEqual(live.holder(cell, rows, "", area)[0], "h/keeper", tag)
        chromium = "Chromium hosting (page layer, host view, clip, shim)"
        rows = [coord, row("g17/feed-fix-chromium-pane", "running", owns="Chromium hosting")]
        self.assertEqual(live.holder("PL-cef-layer (clip memo: Leo, c22a10712b6)", rows, "", chromium)[0],
                         "g17/feed-fix-chromium-pane")
        guard = "Guardrails, pre-push gate, codebase health"
        rows = [coord, row("g11/lint-never-blocks-autofix", "running", owns="Guardrails, pre-push gate, codebase health")]
        self.assertEqual(live.holder("Performance Lead (PL-guardrails)", rows, "", guard)[0],
                         "g11/lint-never-blocks-autofix")
        # a word's start, another area, or a closed session holds nothing
        for tag in ("pack", "layering", "Chromium side of motion", "package-layeringx"):
            rows = [coord, row("h/other", owns=tag)]
            self.assertEqual(live.holder(cell, rows, "", area)[0], "cosmic-gray/claude-sr2-coord", tag)
        closed = [coord, row("h/gone", "closed", owns="package-layering")]
        self.assertEqual(live.holder(cell, closed, "", area)[0], "cosmic-gray/claude-sr2-coord")
        # the notices print a tag that works
        self.assertIn("owns=PL-arch", live.unheld_notice(area, cell, ["a"], "0" * 12, "b", "d"))
        self.assertIn("owns=motion-gate-and-animation-switches",
                      live.unheld_notice("Motion gate and animation switches", "Performance Lead", ["a"], "0" * 12,
                                         "b", "d"))
        self.assertEqual(live.tag_hint(area, "lead: cmux-ad"), "package-layering")

    def test_the_pushing_lane_that_fills_the_row_holds_it_over_a_stale_tag(self):
        # 2026-11-27: five pushes into Layout motion told ask-cbefa8bcf5-3, a web-pages/theme ask lane that had never
        # touched it, "you hold it now": it carried a stale owns=PL-motion-core tag, and the pushers were never asked,
        # though some pushed lane/layout-* branches. The pusher that fills the row holds it; another tag no longer
        # outranks it; with neither, the push goes the unheld way.
        area = "Layout motion (springs, panes, display link)"
        cell = "PL-motion-core, else lanes motion-*,layout-* (coordinator rule 2026-11-23: the live lane working in it)"
        stale = row("gcp-agent-lane-19/ask-cbefa8bcf5-3", "ready", updated=99, owns="PL-motion-core")
        coord = row("c/coord", "running", owns="coordinator")
        pushers = [
            ("fs-agent-lane-40/goal-instant-splits-cut-1-done-cmux", "lane/instant-splits-first-frame"),
            ("gcp-agent-lane-4/ask-782ddbfa89-4", "lane/sidebar-root-fix"),
            ("fs-agent-lane-28/newtab-polish", "lane/newtab-split-composer"),
            ("gcp-agent-lane-17/moved-goal-next-code-shrinks-a-2-2", "lane/layout-scroll-to-rust"),
        ]
        lane_rows = [row(p, "running", updated=5) for p, _ in pushers]
        # a branch or session name filling the role's globs holds nothing: the tag holder (stale or not) does
        p, b = pushers[3]
        self.assertEqual(hold(cell, [stale, coord, *lane_rows], "", area, p, b)[0], stale["name"])
        mine = "h/layout-scroll-to-rust"
        self.assertEqual(hold(cell, [stale, coord], "", area, mine, "lane/other")[0], stale["name"])
        self.assertEqual(hold(cell, [coord], "", area, mine, "lane/other")[0], "c/coord")
        # by its own tag
        tagged = row("h/keeper", "running", owns="PL-motion-core")
        self.assertEqual(hold(cell, [stale, tagged], "", area, "h/keeper", "lane/x"),
                         ("h/keeper", "the pushing lane, holds owns=PL-motion-core"))
        self.assertTrue(live.is_self(hold(cell, [tagged], "", area, "h/keeper")[1]))
        # a pusher outside the row: with the stale tag removed, the coordinator, unheld
        for p, b in pushers[:3]:
            who, how = live.holder(cell, [coord, *lane_rows], "", area, p, b)
            self.assertEqual((who, how), ("c/coord", f"{GONE}; the coordinator"), p)
            self.assertTrue(live.is_fallback(how))
        # a live lane of the role that committed in it still holds nothing
        motion = row("h9/motion-spring-tune", "running", updated=1)
        did = lambda r: (0, 1) if r["name"] == motion["name"] else None  # noqa: E731
        self.assertEqual(live.holder(cell, [coord, motion, *lane_rows], "", area, *pushers[2], did)[0], "c/coord")
        self.assertEqual(live.holder(cell, [coord, motion, *lane_rows], "", area, *pushers[2])[0], "c/coord")
        # a local bare-named row is the pusher's own row
        local = row("ask-x", "ready", owns="PL-motion-core")
        self.assertEqual(hold(cell, [local], "", area, "gcp-agent-lane-19/ask-x")[1],
                         "the pushing lane, holds owns=PL-motion-core")
        self.assertEqual(live.branch_lane("lane/layout-x"), "layout-x")
        self.assertEqual(live.branch_lane("HEAD"), "")
        self.assertIsNone(live.pusher_holds(cell, [], None, area, "lane/layout-x"))
        # a finisher branch never holds it
        self.assertIsNone(live.pusher_holds(cell, [], "h/finish-cmux-1-layout", area, "lane/finish-cmux-61000-x"))
        # the notice tells a tag holder how to drop a stale tag
        self.assertIn("--remove owns", live.notice(area, cell, ["a"], "0" * 12, "b", "d"))

    def test_a_role_with_no_live_lane_falls_to_the_coordinator(self):
        rows = [row("h1/tabs-refine", "closed"), row("c/coord", owns="coordinator")]
        found = live.holder("Aziz (human); lanes ios-*", rows, "")
        self.assertEqual(found, ("c/coord", f"{GONE}; the coordinator"))
        self.assertTrue(live.is_fallback(found[1]))

    def test_the_session_a_cell_names_holds_nothing_without_a_tag(self):
        self.assertIsNone(live.holder(CELL, [row("host-a/cmux-4f", "running")], "")[0])

    def test_a_successor_chain_holds_nothing_without_a_tag(self):
        rows = [row("host-a/cmux-4f", "closed", sid="A"),
                row("host-c/cmux-4f-2", "closed", sid="B", succeeds="A"),
                row("host-c/cmux-4f-3", "ready", sid="C", succeeds="B")]
        self.assertIsNone(live.holder(CELL, rows, "")[0])

    def test_a_successor_loop_ends(self):
        rows = [row("x/cmux-4f", "closed", sid="A", failover="x/b"), row("x/b", "closed", sid="B", failover="x/cmux-4f")]
        self.assertEqual(live.successor(rows, "cmux-4f"), None)

    def test_no_successor_goes_to_the_performance_lead_then_the_coordinator(self):
        gone = [row("host-a/cmux-4f", "closed")]
        self.assertEqual(live.holder(CELL, gone + [row("h/perf", owns="PL-lead")], "")[0], "h/perf")
        who, how = live.holder(CELL, gone + [row("host-a/coordinator", "running")], "host-a/coordinator")
        self.assertEqual(who, "host-a/coordinator")
        self.assertIn(f"{GONE}; the coordinator", how)
        self.assertEqual(live.holder(CELL, gone, "host-a/coordinator"),
                         (None, f"{GONE}; no live lead or coordinator"))

    def test_a_stale_row_is_not_live(self):
        self.assertFalse(live.is_live({"name": "a/b", "status": "idle", "stale": True}))
        self.assertTrue(live.is_live({"name": "a/b", "status": "idle", "stale": None}))

    def test_the_registry_coordinator_follows_retired_names(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "r.json"
            path.write_text(json.dumps({"coordinators": {"current": "c/old", "retired": {"c/old": "c/new"}}}))
            self.assertEqual(live.registry_coordinator(path), "c/new")
            path.write_text("{")
            self.assertIsNone(live.registry_coordinator(path))


class Notify(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.env = mock.patch.dict(os.environ, {"CMUX_OWNER_NOTICES": str(Path(self.tmp.name) / "n.json"),
                                                "ACPMUX_SESSION_ID": "id-pusher"})
        self.env.start()
        self.me = mock.patch.object(live, "sender_name", return_value="host-p/pusher")
        self.me.start()

    def tearDown(self):
        self.me.stop()
        self.env.stop()
        self.tmp.cleanup()

    def test_one_notice_per_holder_area_and_head(self):
        ok = types.SimpleNamespace(returncode=0, stdout="id", stderr="")
        with mock.patch.object(live.subprocess, "run", return_value=ok) as run:
            self.assertIsNone(live.notify("h/s", "acpmux", "a" * 40, "text"))
            self.assertIsNone(live.notify("h/s", "acpmux", "a" * 40, "text"))
            self.assertIsNone(live.notify("h/s", "acpmux", "b" * 40, "text"))
        self.assertEqual(run.call_count, 2)
        self.assertEqual(run.call_args.args[0], ["acpmux", "send", "--no-wait", "--class", "action", "h/s", "-"])

    def test_a_refused_send_is_named_and_retried_next_push(self):
        bad = types.SimpleNamespace(returncode=1, stdout="", stderr="no session h/s")
        with mock.patch.object(live.subprocess, "run", return_value=bad) as run:
            self.assertIn("no session h/s", live.notify("h/s", "acpmux", "a" * 40, "t"))
            live.notify("h/s", "acpmux", "a" * 40, "t")
        self.assertEqual(run.call_count, 2)

    def test_opt_out_sends_nothing(self):
        with mock.patch.dict(os.environ, {"CMUX_OWNER_NOTIFY": "0"}), mock.patch.object(live.subprocess, "run") as run:
            self.assertEqual(live.notify("h/s", "a", "h", "t"), "CMUX_OWNER_NOTIFY=0")
        run.assert_not_called()

    def test_no_sender_session_sends_nothing(self):
        # 2026-11-25: a push outside any acpmux session sent "you hold it now" from the bare host, with no Sent-by.
        env = {k: v for k, v in os.environ.items() if k not in live.SENDER_ENV}
        with mock.patch.dict(os.environ, env, clear=True), mock.patch.object(live.subprocess, "run") as run:
            self.assertEqual(live.notify("h/s", "a", "h", "t"), live.NO_SENDER)
        run.assert_not_called()

    def test_the_notice_names_the_pusher_as_host_slash_name(self):
        # 2026-11-26: notices arrived labelled "gcp-agent-lane-5" (a bare host) and inbox_reply could not answer them.
        ok = types.SimpleNamespace(returncode=0, stdout="id", stderr="")
        with mock.patch.object(live.subprocess, "run", return_value=ok) as run:
            self.assertIsNone(live.notify("h/s", "acpmux", "a" * 40, "you hold it now."))
        self.assertIn("From host-p/pusher; answer with `lane-gh send host-p/pusher -`", run.call_args.kwargs["input"])

    def test_a_session_acpmux_cannot_name_sends_nothing(self):
        with mock.patch.object(live, "sender_name", return_value=None), mock.patch.object(live.subprocess, "run") as run:
            self.assertEqual(live.notify("h/s", "a", "h", "t"), live.NO_SENDER_NAME)
        run.assert_not_called()

    def test_sender_name_is_host_slash_name_never_a_bare_host(self):
        self.me.stop()
        try:
            info = types.SimpleNamespace(returncode=0, stdout="machine\tgcp-agent-lane-5\nname\tfix-sidebar\n", stderr="")
            with mock.patch.object(live.subprocess, "run", return_value=info) as run:
                self.assertEqual(live.sender_name(), "gcp-agent-lane-5/fix-sidebar")
            self.assertEqual(run.call_args.args[0][:4], ["acpmux", "session", "info", "id-pusher"])
            host_only = types.SimpleNamespace(returncode=0, stdout="machine\tgcp-agent-lane-5\nname\t\n", stderr="")
            gone = types.SimpleNamespace(returncode=4, stdout="", stderr="no_session")
            for out in (host_only, gone):
                with mock.patch.object(live.subprocess, "run", return_value=out):
                    self.assertIsNone(live.sender_name())
            env = {k: v for k, v in os.environ.items() if k not in ("ACPMUX_SESSION_ID", "ACPMUX_SESSION_NAME")}
            with mock.patch.dict(os.environ, env, clear=True), mock.patch.object(live.subprocess, "run") as run:
                self.assertIsNone(live.sender_name())
            run.assert_not_called()
        finally:
            self.me.start()

    def test_ci_lists_nothing(self):
        with mock.patch.dict(os.environ, {"CI": "true"}):
            self.assertEqual(live.list_sessions(), (None, None))


class Route(unittest.TestCase):
    """guardrails.owner_route over a real commit: the push into the acpmux crate reaches the live holder."""

    def test_a_push_into_pl_acpmux_reaches_a_live_session(self):
        guardrails = _load("cmux_next_guardrails_owner_live_test", "scripts/cmux-next/guardrails.py")
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        repo = Path(tmp.name)
        env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
               "GIT_COMMITTER_EMAIL": "t@t"}

        def git(*args):
            return subprocess.run(["git", *args], cwd=repo, env=env, check=True, capture_output=True,
                                  text=True).stdout.strip()

        git("init", "-q", "-b", "main")
        owners = repo / "plans/cmux-next/OWNERS.md"
        owners.parent.mkdir(parents=True)
        owners.write_text("| Area | Paths | Owner | Read first |\n|---|---|---|---|\n"
                          f"| acpmux daemon | `cmux-tui/crates/acpmux/` | {CELL} | [acpmux-audit.md](acpmux-audit.md) |\n")
        git("add", "-A")
        git("commit", "-qm", "base")
        base = git("rev-parse", "HEAD")
        crate = repo / "cmux-tui/crates/acpmux/src/lib.rs"
        crate.parent.mkdir(parents=True)
        crate.write_text("// change\n")
        git("add", "-A")
        git("commit", "-qm", "change")
        head = git("rev-parse", "HEAD")
        own = types.SimpleNamespace(base=base, head=head)
        rows = [row("host-a/cmux-4f", "closed"), row("host-a/coordinator", "running")]
        sent = []
        with mock.patch.object(live, "notify", side_effect=lambda *a: sent.append(a)):
            lines = guardrails.owner_route(repo, [own], (rows, None), "host-a/coordinator")
        self.assertEqual(len(lines), 1, lines)
        self.assertIn("acpmux daemon has no live holder (no live lane owns it (owns= tag); the coordinator); you own this push, nobody told", lines[0])
        # No live holder: the coordinator standing in hears nothing, the pushing lane owns its push.
        self.assertEqual(sent, [])
        # A session tagged with the area's name holds it too (guardrails passes the area to holder()).
        sent.clear()
        with mock.patch.object(live, "notify", side_effect=lambda *a: sent.append(a)):
            lines = route(guardrails, repo, [own], (rows + [row("host-c/area-keeper", owns="acpmux-daemon")], None),
                                           "host-a/coordinator")
        self.assertIn("held by host-c/area-keeper (holds owns=acpmux-daemon)", lines[0])
        self.assertEqual(sent[0][0], "host-c/area-keeper")
        self.assertNotIn("has no live holder", sent[0][3])
        # A holder that took the workstream hears of each branch once a UTC day, not each pushed head.
        rows.append(row("host-b/acpmux-keeper", owns="PL-acpmux"))
        sent.clear()
        with mock.patch.object(live, "notify", side_effect=lambda *a: sent.append(a)):
            lines = route(guardrails, repo, [own], (rows, None), "host-a/coordinator")
        self.assertIn("held by host-b/acpmux-keeper (holds owns=PL-acpmux); told of this push", lines[0])
        branch = git("rev-parse", "--abbrev-ref", "HEAD")
        self.assertEqual(sent[0][:2], ("host-b/acpmux-keeper", "acpmux daemon"))
        self.assertRegex(sent[0][2], rf"^{re.escape(branch)} day \d{{4}}-\d\d-\d\d$")
        # A second head on the same branch the same day keys the same, so notify() sends it once.
        crate.write_text("// change again\n")
        git("commit", "-qam", "again")
        own2 = types.SimpleNamespace(base=base, head=git("rev-parse", "HEAD"))
        with mock.patch.object(live, "notify", side_effect=lambda *a: sent.append(a)):
            route(guardrails, repo, [own2], (rows, None), "host-a/coordinator")
        self.assertEqual(sent[1][2], sent[0][2])

    def test_a_holder_the_send_finds_gone_is_skipped_for_the_next_owner(self):
        # 2026-12-04: the acpmux row's named holder was listed live on another host's view after its machine shut
        # down; every push into the crate went to it and bounced ("no session matches HOST/ID") to the dead letters.
        guardrails = _load("cmux_next_guardrails_owner_live_gone", "scripts/cmux-next/guardrails.py")
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        repo = Path(tmp.name)
        env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
               "GIT_COMMITTER_EMAIL": "t@t"}

        def git(*args):
            return subprocess.run(["git", *args], cwd=repo, env=env, check=True, capture_output=True,
                                  text=True).stdout.strip()

        git("init", "-q", "-b", "main")
        owners = repo / "plans/cmux-next/OWNERS.md"
        owners.parent.mkdir(parents=True)
        owners.write_text("| Area | Paths | Owner | Read first |\n|---|---|---|---|\n"
                          "| acpmux daemon | `cmux-tui/crates/acpmux/` | PL-acpmux, else session acpmux-owner | [a.md](a.md) |\n")
        git("add", "-A")
        git("commit", "-qm", "base")
        base = git("rev-parse", "HEAD")
        crate = repo / "cmux-tui/crates/acpmux/src/lib.rs"
        crate.parent.mkdir(parents=True)
        crate.write_text("// change\n")
        git("add", "-A")
        git("commit", "-qm", "change")
        own = types.SimpleNamespace(base=base, head=git("rev-parse", "HEAD"))
        rows = [row("dead-vm/acpmux-owner", "ready", owns="PL-acpmux"), row("host-a/coordinator", "running")]
        sent = []

        def notify(to, area, key, text):
            sent.append(to)
            return "send failed (no session matches dead-vm/01a18a4b)" if to.startswith("dead-vm/") else None

        with mock.patch.object(live, "notify", side_effect=notify):
            lines = guardrails.owner_route(repo, [own], (rows, None), "host-a/coordinator", worked=NONE)
        # The next in the chain is the coordinator standing in: no live holder, so the pushing lane owns its push
        # and nobody else is told (the base's fallback rule).
        self.assertEqual(sent, ["dead-vm/acpmux-owner"])
        self.assertEqual(lines, ["owner: acpmux daemon has no live holder (no live lane owns it (owns= tag); the coordinator) "
                                 "(skipped gone: dead-vm/acpmux-owner); you own this push, nobody told"])
        # A send that fails for another reason (a timeout) is reported, never a reason to tell someone else.
        sent.clear()
        with mock.patch.object(live, "notify", side_effect=lambda *a: sent.append(a[0]) or "send failed (TimeoutExpired)"):
            lines = guardrails.owner_route(repo, [own], (rows, None), "host-a/coordinator", worked=NONE)
        self.assertEqual(sent, ["dead-vm/acpmux-owner"])
        self.assertIn("not told: send failed (TimeoutExpired)", lines[0])
        # Every holder gone: one line, bounded tries.
        sent.clear()
        with mock.patch.object(live, "notify", side_effect=lambda *a: sent.append(a[0]) or "send failed (no session x)"):
            lines = guardrails.owner_route(repo, [own], (rows, None), "host-a/coordinator", worked=NONE)
        self.assertEqual(sent, ["dead-vm/acpmux-owner"])
        self.assertIn("skipped gone: dead-vm/acpmux-owner", lines[0])
        self.assertTrue(live.is_gone("send failed (no session matches h/x)"))
        self.assertFalse(live.is_gone("send failed (TimeoutExpired)"))
        self.assertFalse(live.is_gone(live.NO_SENDER))

    def test_the_pushing_lane_that_holds_the_area_is_told_nothing(self):
        guardrails = _load("cmux_next_guardrails_owner_live_self", "scripts/cmux-next/guardrails.py")
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        repo = Path(tmp.name)
        env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
               "GIT_COMMITTER_EMAIL": "t@t"}

        def git(*args):
            return subprocess.run(["git", *args], cwd=repo, env=env, check=True, capture_output=True,
                                  text=True).stdout.strip()

        git("init", "-q", "-b", "lane/layout-scroll-to-rust")
        owners = repo / "plans/cmux-next/OWNERS.md"
        owners.parent.mkdir(parents=True)
        owners.write_text("| Area | Paths | Owner | Read first |\n|---|---|---|---|\n"
                          "| Layout motion (springs, panes, display link) | `Views/LayoutRootView*.swift` | PL-motion-core, "
                          "else lanes motion-*,layout-* (coordinator rule 2026-11-23) | [B.md](B.md) |\n")
        git("add", "-A")
        git("commit", "-qm", "base")
        base = git("rev-parse", "HEAD")
        (repo / "Views").mkdir()
        (repo / "Views/LayoutRootView+Scroll.swift").write_text("// change\n")
        git("add", "-A")
        git("commit", "-qm", "change")
        own = types.SimpleNamespace(base=base, head=git("rev-parse", "HEAD"))
        rows = [row("h19/ask-stale-tag", "ready", owns="PL-motion-core"), row("c/coord", "running"),
                row("g17/moved-goal-next-code-shrinks-a-2-2", "running", owns="PL-motion-core")]
        sent = []
        with mock.patch.object(live, "notify", side_effect=lambda *a: sent.append(a)):
            lines = route(guardrails, repo, [own], (rows, None), "c/coord", "g17/moved-goal-next-code-shrinks-a-2-2")
        self.assertEqual(sent, [])
        self.assertEqual(lines, ["owner: Layout motion (springs, panes, display link) is held by "
                                 "g17/moved-goal-next-code-shrinks-a-2-2 (the pushing lane, holds owns=PL-motion-core); "
                                 "you hold it, nobody told"])

    def test_the_2026_12_06_misroutes_reach_the_owns_holder_never_the_name_or_committer(self):
        """Notices 5a8a42654342 (server/requests/events.rs) and 739bae7165ed (consent_grant.rs) went to
        acpmux-hook-providers-p3, a lane whose owns= tag covers neither file, because it matched the acpmux-* lanes
        glob and had committed in the crate. With no tag on the area the coordinator stands in and no lane is told."""
        guardrails = _load("cmux_next_guardrails_owner_live_1206", "scripts/cmux-next/guardrails.py")
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        repo = Path(tmp.name)
        env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
               "GIT_COMMITTER_EMAIL": "t@t"}

        def git(*args):
            return subprocess.run(["git", *args], cwd=repo, env=env, check=True, capture_output=True,
                                  text=True).stdout.strip()

        git("init", "-q", "-b", "main")
        owners = repo / "plans/cmux-next/OWNERS.md"
        owners.parent.mkdir(parents=True)
        owners.write_text("| Area | Paths | Owner | Read first |\n|---|---|---|---|\n"
                          "| acpmux daemon | `cmux-tui/crates/acpmux/` | PL-acpmux, else lanes acpmux-* | [a.md](a.md) |\n")
        git("add", "-A")
        git("commit", "-qm", "base")
        base = git("rev-parse", "HEAD")
        p3 = row("h/acpmux-hook-providers-p3", "running", updated=99, owns="hook-providers")
        coord = row("c/coord", "running", owns="coordinator")
        for name in ("cmux-tui/crates/acpmux/src/server/requests/events.rs", "cmux-tui/crates/acpmux/src/consent_grant.rs"):
            path = repo / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("// change\n")
            git("add", "-A")
            git("commit", "-qm", name)
            own = types.SimpleNamespace(base=base, head=git("rev-parse", "HEAD"), before=())
            sent = []
            with mock.patch.object(live, "notify", side_effect=lambda *a: sent.append(a)):
                lines = route(guardrails, repo, [own], ([p3, coord], None), "c/coord", "h/other-lane")
            self.assertEqual(sent, [], name)
            self.assertNotIn("acpmux-hook-providers-p3", " ".join(lines), name)
            self.assertIn("has no live holder", lines[0], name)
            # a lane whose tag names the area does hold it
            keeper = row("h/acpmux-keeper", "running", owns="acpmux-daemon")
            with mock.patch.object(live, "notify", side_effect=lambda *a: sent.append(a)):
                route(guardrails, repo, [own], ([p3, coord, keeper], None), "c/coord", "h/other-lane")
            self.assertEqual([to for to, *_ in sent], ["h/acpmux-keeper"], name)

    def test_a_base_merge_carries_no_owned_files(self):
        """2026-11-25: lane/port-46285 (webviews only) merged feat-cmux-next, whose new commit touched
        Packages/iOS/CmuxTabsKit; the push's base was the old remote head, so the two-tree diff counted CmuxTabsKit
        and the live iOS lane was told it held it. Only the push's own commits count."""
        guardrails = _load("cmux_next_guardrails_owner_merge_test", "scripts/cmux-next/guardrails.py")
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        repo = Path(tmp.name)
        env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
               "GIT_COMMITTER_EMAIL": "t@t"}

        def git(*args, committer="t@t"):
            return subprocess.run(["git", *args], cwd=repo, env={**env, "GIT_COMMITTER_EMAIL": committer},
                                  check=True, capture_output=True, text=True).stdout.strip()

        def commit(path, text, message, committer="t@t"):
            (repo / path).parent.mkdir(parents=True, exist_ok=True)
            (repo / path).write_text(text)
            git("add", "-A")
            git("commit", "-qm", message, committer=committer)

        git("init", "-q", "-b", "main")
        commit("plans/cmux-next/OWNERS.md", "| Area | Paths | Owner | Read first |\n|---|---|---|---|\n"
               "| iOS tabs | `Packages/iOS/` | lanes ios-* | [AGENTS.md](AGENTS.md) |\n", "base")
        git("checkout", "-qb", "lane/port")
        commit("webviews/src/a.tsx", "a\n", "own change")
        old_remote = git("rev-parse", "HEAD")
        git("checkout", "-q", "main")
        # Upstream's squash merge: GitHub is its committer.
        commit("Packages/iOS/CmuxTabsKit/Tab.swift", "tab\n", "tabs (#1)", committer=guardrails.GITHUB_COMMITTER)
        git("checkout", "-q", "lane/port")
        git("merge", "-q", "--no-edit", "main")
        head = git("rev-parse", "HEAD")
        own = types.SimpleNamespace(base=old_remote, head=head, before=())
        rows = [row("host-a/ios-terminal-first-composer", "running", owns="ios-tabs")]
        sent = []
        with mock.patch.object(live, "notify", side_effect=lambda *a: sent.append(a)):
            lines = route(guardrails, repo, [own], (rows, None), "host-a/coordinator")
        self.assertEqual((lines, sent), ([], []))
        # The lane's own edit to the area after the merge still reaches the holder.
        commit("Packages/iOS/CmuxTabsKit/Tab.swift", "tab 2\n", "own tabs edit")
        own = types.SimpleNamespace(base=old_remote, head=git("rev-parse", "HEAD"), before=())
        with mock.patch.object(live, "notify", side_effect=lambda *a: sent.append(a)):
            lines = guardrails.owner_route(repo, [own], (rows, None), "host-a/coordinator", worked=ANY)
        self.assertEqual([(to, area) for to, area, *_ in sent], [("host-a/ios-terminal-first-composer", "iOS tabs")])


    def test_a_branch_cut_before_an_owners_change_routes_by_the_merged_row(self):
        """2026-11-27: cmux#60006 dropped `design-*motion*` from Layout motion upstream, yet lane/mobile-bandwidth-steps
        (cut before it) still sent its push to the transcript-motion lane: the hook read the row from the lane's own
        copy. The merged table answers who holds an area now."""
        guardrails = _load("cmux_next_guardrails_owner_upstream_test", "scripts/cmux-next/guardrails.py")
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        repo = Path(tmp.name)
        env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
               "GIT_COMMITTER_EMAIL": "t@t"}

        def git(*args):
            return subprocess.run(["git", *args], cwd=repo, env=env, check=True, capture_output=True,
                                  text=True).stdout.strip()

        def commit(path, text, message):
            (repo / path).parent.mkdir(parents=True, exist_ok=True)
            (repo / path).write_text(text)
            git("add", "-A")
            git("commit", "-qm", message)

        table = "| Area | Paths | Owner | Read first |\n|---|---|---|---|\n| Layout motion | `Layout/` | lanes {} | x |\n"
        git("init", "-q", "-b", "main")
        commit("plans/cmux-next/OWNERS.md", table.format("motion-*,design-*motion*"), "base")
        base = git("rev-parse", "HEAD")
        git("checkout", "-qb", "lane/mobile")
        commit("Layout/Pane.swift", "pane\n", "own change")
        head = git("rev-parse", "HEAD")
        git("checkout", "-q", "main")
        commit("plans/cmux-next/OWNERS.md", table.format("motion-*"), "owners fix (#60006)")
        git("update-ref", guardrails.UPSTREAM, "HEAD")
        git("checkout", "-q", "lane/mobile")
        own = types.SimpleNamespace(base=base, head=head, before=())
        rows = [row("host-a/design-transcript-motion", "running"), row("host-b/motion-springs", "running", owns="layout-motion")]
        sent = []
        with mock.patch.object(live, "notify", side_effect=lambda *a: sent.append(a)):
            guardrails.owner_route(repo, [own], (rows, None), "host-a/coordinator", worked=ANY)
        self.assertEqual([(to, area) for to, area, *_ in sent], [("host-b/motion-springs", "Layout motion")])
        # A push that itself rewrites the row means its own table.
        prev = git("rev-parse", "HEAD")
        commit("plans/cmux-next/OWNERS.md", table.format("mobile-*"), "claim the row")
        commit("Layout/Pane.swift", "pane 2\n", "own change 2")
        own = types.SimpleNamespace(base=prev, head=git("rev-parse", "HEAD"), before=())
        rows.append(row("host-c/mobile-bandwidth-steps", "running"))
        sent.clear()
        with mock.patch.object(live, "notify", side_effect=lambda *a: sent.append(a)):
            guardrails.owner_route(repo, [own], (rows, None), "host-a/coordinator", worked=ANY)
        # the row's `lanes` text no longer picks anyone: the tag holder still hears it
        self.assertEqual([to for to, *_ in sent], ["host-b/motion-springs"])

    def test_a_github_update_branch_merge_carries_no_owned_files(self):
        """2026-11-26: lane/updater-restore-adopt at a2b890f491d4 told the sidebar lane it changed
        CmuxNextSidebar/Views/WorkspaceRowView+TrailingCloud.swift. Its head's parent c60664bd4f1f was GitHub's
        "Merge branch 'feat-cmux-next' into ..." (update branch, committer GitHub), and the file came from that
        merge: `git diff $(git merge-base HEAD origin/feat-cmux-next) HEAD` of it was empty (lane/link-race-warm,
        cmux#53632, the same through base merge 0accd367). Neither the merge nor what it brought in is the push's,
        whether upstream's commit was GitHub's squash or a person's push this clone has under refs/remotes."""
        guardrails = _load("cmux_next_guardrails_owner_update_branch_test", "scripts/cmux-next/guardrails.py")
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        repo = Path(tmp.name)
        env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
               "GIT_COMMITTER_EMAIL": "t@t"}

        def git(*args, committer="t@t"):
            return subprocess.run(["git", *args], cwd=repo, env={**env, "GIT_COMMITTER_EMAIL": committer},
                                  check=True, capture_output=True, text=True).stdout.strip()

        def commit(path, text, message, committer="t@t"):
            (repo / path).parent.mkdir(parents=True, exist_ok=True)
            (repo / path).write_text(text)
            git("add", "-A")
            git("commit", "-qm", message, committer=committer)

        sidebar = "Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/Views/WorkspaceRowView+TrailingCloud.swift"
        git("init", "-q", "-b", "feat-cmux-next")
        commit("plans/cmux-next/OWNERS.md", "| Area | Paths | Owner | Read first |\n|---|---|---|---|\n"
               "| Sidebar | `Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/` | lanes *sidebar* | "
               "[AGENTS.md](AGENTS.md) |\n", "base")
        git("checkout", "-qb", "lane/updater-restore-adopt")
        commit("Packages/macOS/CmuxNext/Sources/CmuxNextUpdater/Restore.swift", "a\n", "own change")
        old_remote = git("rev-parse", "HEAD")
        git("checkout", "-q", "feat-cmux-next")
        commit(sidebar, "cloud\n", "sidebar trailing cloud (#2)", committer=guardrails.GITHUB_COMMITTER)
        # A person's direct push upstream: not GitHub's, but on a remote-tracking ref this clone fetched.
        commit(sidebar.replace("TrailingCloud", "Leading"), "lead\n", "sidebar leading", committer="p@p")
        git("update-ref", "refs/remotes/origin/feat-cmux-next", "HEAD")
        git("checkout", "-q", "lane/updater-restore-adopt")
        # GitHub's update-branch merge, then the lane's next commit on top of it.
        git("merge", "-q", "--no-ff", "--no-edit", "-m", "Merge branch 'feat-cmux-next' into "
            "lane/updater-restore-adopt", "feat-cmux-next", committer=guardrails.GITHUB_COMMITTER)
        commit("Packages/macOS/CmuxNext/Sources/CmuxNextUpdater/Restore.swift", "b\n", "own change 2")
        head = git("rev-parse", "HEAD")
        rows = [row("host-a/sidebar-owner", "running")]
        for base, before in ((old_remote, ()), (git("merge-base", "HEAD", "feat-cmux-next"), ())):
            own = types.SimpleNamespace(base=base, head=head, before=before)
            self.assertEqual(guardrails.owner_route_files(repo, own),
                             ["Packages/macOS/CmuxNext/Sources/CmuxNextUpdater/Restore.swift"])
            sent = []
            with mock.patch.object(live, "notify", side_effect=lambda *a: sent.append(a)):
                lines = route(guardrails, repo, [own], (rows, None), "host-a/coordinator")
            self.assertEqual((lines, sent), ([], []))


if __name__ == "__main__":
    unittest.main()
