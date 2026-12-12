#!/usr/bin/env python3
"""Sidebar conformance and performance: an independent A/B check of how the Mac app's sidebar rows are kept up to date.

One question, asked after every change a person or an agent can make: does the sidebar on screen equal a sidebar built
again from nothing? The app answers it itself (`debug.sidebar_conformance`, DEBUG and bench builds): it maps every row of
the window again through its own structural pass into a row feed made for the check and thrown away, then compares five
levels (see CmuxNextApp/Control/DebugSidebarConformance.swift and CmuxNextSidebar/Views/SidebarView+DebugConformance.swift):

  rows       each row the sidebar's model holds against the row mapped now, field by field
  structure  sections, groups (name, color, fold, pin, archive) and the order of rows and groups
  cache      the list's row and group caches (what a row view and a group header draw from) against the model
  layout     the shown layout (order, y, height, folds, counts, each row's content) against a full layout of the model
  view       each realized row view against itself configured again: spoken label and value, drawn label text, frame

The check does not know how rows are updated (an observation per row, a keyed change set, a window bound): the same
file runs on the base and on a redesign, so a difference between two runs is the redesign's. Run it in the bench
configuration: a Debug build of a keyed feed also observes what its rows read (its audit), so a write no writer names
still reaches its row there; only a build without DEBUG shows it stale.

It runs as a lane of the large-session stress check (scripts/cmux-next/large-session-bench.py, `--suite=large-session`;
`large_session_lane_sidebar.py` and `large_session_lane_sidebar_relaunch.py` call `run` and `relaunch` here), inside
each arm while its session and its mock agents are up: 30, 1,500 and (with `--arms small,large,huge`) 15,000 workspaces.

  cmux-ci run --class exclusive --measurement --display --build-first --script scripts/measure/split-spring.sh \\
    --repo manaflow-ai/cmux --ab BASE,HEAD --runs 3 --arg=--config=bench --arg=--suite=large-session \\
    --arg=--lanes=sidebar,sidebar_relaunch --artifact artifacts/split-spring/report.json

The result is `arms.<arm>.competitors.sidebar` of the report: `scenarios` (one per capability exercise: the diffs that
stayed after the change settled, what the rows should have shown, the sidebar's counted work), `fuzz` (a seeded random
walk of the cheap changes, checked after every step), `drag`, `anchoring`, `perf` and `summary`.
`python3 scripts/cmux-next/sidebar_conformance.py compare BASE.json HEAD.json` prints the pass lines of an A/B:
zero conformance diffs on HEAD, rows mapped per change equal to the workspaces changed, no count worse than BASE, counted
work flat from the small arm to the largest. `--table` prints the capability table.

Every change goes through the app's own paths: catalog actions (`action.run`), `settings.set`, the daemon's own ops, and
debug verbs that call the store's or the list's own methods. No system-wide input event is posted, the app is never
fronted, and only processes the harness started are ended (by PID).
"""

from __future__ import annotations

import json, random, sys, time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import control_settings  # noqa: E402  (settings.set with the wait for the settings writer)

# (id, capability, how it is exercised, how it is checked). "0 diffs" is the oracle above; "expect" names a shown value.
# `auto`: A the app lane (this file), P the package tests (SidebarConformanceTests), - not automated (NOT_AUTOMATED says why).
CAPABILITIES = [
    ("title", "Row title and rename", "renameWorkspace on the shown workspace and on one far off screen", "0 diffs; expect title", "A P"),
    ("auto_name", "Auto-name of an unnamed workspace from its face tab", "new tab, tab title event, cwd change in an unnamed workspace", "0 diffs; expect title", "A P"),
    ("tabs", "Tab titles and tab count", "newSurface, newTab.page, closeTab, tab select", "0 diffs; expect tabs", "A P"),
    ("agent_status", "Agent status: working, needs-you, done, failed, idle", "debug.scale_fixture ticks; mock Codex turns (stress-mock run); lane and turn-state writes", "0 diffs; expect activity/agentWorking", "A P"),
    ("agent_chip", "Agent chip, Done pill, Now line", "lane states with sidebar.rowStatus/nowLine tunables; priority marks", "0 diffs", "A P"),
    ("unread", "Unread dot and count, attention setting, muted mark", "palette.markWorkspaceUnread, toggleUnread, notifications.toggleWorkspaceMute, notifications.attention.showOnSidebar", "0 diffs; expect unread/muted", "A P"),
    ("notification_text", "Notification text and last message on the second line", "a notification with text; a chat message", "0 diffs; expect detail", "P"),
    ("progress", "Progress bar, error progress, status block", "tab progress and program status through the store's event apply", "0 diffs; expect progress, height", "P"),
    ("icons", "Favicon and icons (page favicon, user icon, harness icons, icon assets)", "workspace.setIcon/clearIcon; newTab.page on a local page; icon book and favicon store writes", "0 diffs; expect icon", "A P"),
    ("color", "Workspace colour and the colour settings", "palette.workspaceColor, palette.resetWorkspaceColor, sidebar.showColors, workspaceColors.indicatorStyle", "0 diffs; expect color", "A"),
    ("git", "Branch, directory, process, ports on the second line", "tab cwd and git branch through the store's event apply", "0 diffs; expect branch/directory", "P"),
    ("pull_request", "Pull-request badge and CI state", "the pull request store's answers", "0 diffs; expect pullRequests", "P"),
    ("times", "Relative times and timestamps settings", "sidebar.showTimestamps, sidebar.relativeTimestamps; activity", "0 diffs; expect time", "A"),
    ("seen", "Seen state and since-you-looked: a done turns seen when looked at", "goToWorkspace on a workspace with an unseen done; the seen stores", "0 diffs; expect activity", "A P"),
    ("presence", "Presence dots and the drive indicator", "tab presence through the store's event apply", "0 diffs; expect presence", "P"),
    ("hover_cards", "Hover cards", "WorkspaceHoverCardContent over a changed row", "content fields", "P"),
    ("session_tree", "Session tree: nesting, fold, roll-up, keycaps", "sidebar.sessionTree, sidebar.showAgentSessions; lineage", "0 diffs; expect treeDepth", "A"),
    ("subagents", "Subagents: failed chip, titles", "debug.chief.subagent_fixture; subagent tab titles", "0 diffs", "A P"),
    ("group_create", "Groups: create, from selection, move to new group", "newWorkspaceGroup, workspace.moveToNewGroup, moveWorkspaceToGroup", "0 diffs; expect group row and members", "A"),
    ("group_edit", "Groups: rename, colour, icon", "workspaceGroup.rename, workspaceGroup.color.*, workspaceGroup.clearColor", "0 diffs; expect name/color", "A"),
    ("group_fold", "Groups: fold, unfold, collapse all, expand all", "workspaceGroup.collapse/expand/collapseAll/expandAll", "0 diffs; expect collapsed, rows hidden", "A"),
    ("group_ops", "Groups: pin, archive, move, sort, ungroup", "workspaceGroup.togglePin/toggleArchive/moveDown/moveUp/sortByName/ungroup", "0 diffs; expect order, isPinned, isArchived", "A"),
    ("group_header", "Group header roll-up status and unread total with every GroupHeaderDetails option", "a member's status and unread change while the group is open, collapsed and off screen; sidebar.groupHeader.memberCount/unreadCount/background, sidebar.detailedStatusIcons", "0 diffs (cache, view); expect status_roll_up, unread_total", "A"),
    ("recents", "Recents and the needs-you rule", "sidebar.groupBy=recents with activity and a needs-you lane", "0 diffs; expect listHeader rows", "A"),
    ("group_by", "Group by folder and by status", "sidebar.groupBy.folder/none; status changes", "0 diffs; expect folder/status rows", "A"),
    ("priority", "Priority panel and attention count", "sidebar.priorityView.toggle; sidebar.priority.* marks", "0 diffs", "A P"),
    ("folds", "Settled and Archived folds, Show more", "sidebar.settleFinished; the fold row's own toggle", "0 diffs; expect doneFold/showMore rows", "A"),
    ("archive", "Archive and restore", "workspace.toggleArchive twice", "0 diffs; expect isArchived", "A"),
    ("auto_archive", "Auto-archive: idle pass, restore", "debug.autoArchive.age, workspace.archiveIdle, workspace.restoreArchived", "0 diffs", "A"),
    ("spaces", "Spaces and space switching", "space.new, workspace.moveToSpace, space.next/previous", "0 diffs; expect listed rows", "A P"),
    ("hidden_space", "Changes while a space is hidden (parked rows)", "rename, ticks, tabs, settings in a hidden space's workspaces, then switch back", "0 diffs at the first check after the switch", "A P"),
    ("machines", "Machines and remote sections", "fixture SSH machines (DaemonChurnFixture): add, link flip, rename, tabs; sidebar.groupByComputer", "0 diffs; expect machine rows", "A P"),
    ("reorder", "Reorder (a drag's result without a pointer)", "moveWorkspaceUp/Down, workspace.moveToBottom, palette.moveWorkspaceToTop, palette.toggleWorkspacePin, removeWorkspaceFromGroup", "0 diffs; expect order", "A"),
    ("drag", "A real row drag and group drag", "the list's own beginDrag/updateDrag/finishDrag/cancelDrag: lift, move across rows and groups, into and out of a group, drop, cancel, with rows changing underneath", "final order; no lifted or hidden row left; frames converge; rows mapped during the drag", "A"),
    ("tab_drops", "Tab drops (a tab or a pane moved to another workspace)", "pane.moveToNewWorkspace, tab.moveToWorkspace", "0 diffs; both rows' tabs", "A"),
    ("selection", "Selection, multi-selection, keyboard walk", "goToWorkspace, nextSidebarTab/prevSidebarTab, the model's Cmd-click and Shift-click", "0 diffs; expect selected", "A"),
    ("filter", "Filter (the sidebar has no type-to-find)", "debug.sidebar_filter set and cleared while rows change", "0 diffs", "A"),
    ("reveal", "Reveal in sidebar", "sidebar.revealWorkspace on a far row in a collapsed group", "0 diffs; row realized", "A"),
    ("clock", "Clock-driven content", "the relative-times tick with a moved clock", "0 diffs after the tick", "P"),
    ("sticky", "Sticky project header", "scrolling through a long group", "0 diffs while scrolled; stuck_header_updates", "A"),
    ("density", "Density, text size and row heights", "sidebar.density.compact/comfortable/expanded, sidebar.textSize", "0 diffs; every height and y", "A"),
    ("menus", "Context menus", "debug.sidebar_rows {menu_x, menu_y}: the menu built, not opened", "titles present", "A"),
    ("modes", "Float, rail, minimal and hidden sidebar", "toggleSidebar with changes while hidden; sidebar.style=rail; palette.enableMinimalMode", "0 diffs when shown again", "A"),
    ("accessibility", "Accessibility labels and values", "every scenario", "view level", "A P"),
    ("off_screen", "Rows off screen, then scrolled in", "a change to a far row, a check, a scroll to it, a check", "0 diffs before and after", "A P"),
    ("anchoring", "Scroll anchoring: nothing off screen moves what is shown", "rows inserted, removed and resized above a scrolled viewport", "the shown rows' screen positions before and after", "A"),
    ("shared_terminal", "A terminal shown in two workspaces", "one surface in two workspaces of a snapshot", "both rows", "P"),
    ("shared_inputs", "Every shared row input (settings, design settings, tunables, favicons, seen state, fronts, cloud-start titles, priority marks, PR store, machine lists, icon books, turn-store hosts, selection memory)", "each input's own writer with the row off screen", "0 diffs; rows mapped", "A P"),
    ("structure", "New, closed and duplicated workspaces", "workspace.newAtBottom/newAtTop, closeWorkspace", "0 diffs; expect order, counts", "A"),
    ("relaunch", "Restore after relaunch", "quit keeping the layout, launch again, sample the sidebar from the first answer on", "no sampled row differs from its settled row; 0 diffs once live", "A"),
    ("fuzz", "Seeded random mutation fuzz", "a random walk of the cheap changes, checked after every step", "0 diffs at every step", "A P"),
]

NOT_AUTOMATED = [
    ("type-to-find", "the sidebar has none; the debug filter and the palette's search are the nearest"),
    ("drag feel and pixels", "the drag's path and result are driven and checked; springs are checked to converge, not how they look"),
    ("hover-card and row pixels, glow, pill and spinner animation, favicon images", "the check reads values, labels and frames, never pixels"),
    ("VoiceOver itself", "labels, values and roles are read in process, not through the accessibility server"),
    ("day-change relabel", "no observer relabels ages at midnight; they relabel on the next layout"),
    ("the Done fold", "`foldsDone` has no writer outside tests and the playground; Settled, Archived and Show more are covered"),
    ("Cloud fronted chats, cloud-start titles, live Cloud machines in the bench app", "the bench app is signed out of Cloud; covered in package tests where a store write stands in"),
]

# The sidebar's counted work (never time): read per change.
COUNTERS = ("row_maps", "rows_made", "row_invalidations", "row_flushes", "row_maps_unchanged", "row_batch_runs", "row_patches",
            "row_configures", "rebuilds", "section_sets", "list_reloads", "layout_rows", "row_cache_rows", "rows_walked", "row_frames")
WORSE_FACTOR, WORSE_SLACK = 1.25, 4.0  # "worse than base": over base x 1.25 + 4 (counts jitter by a frame's rows)
FLAT_FACTOR, FLAT_SLACK = 2.0, 16.0    # "flat across sizes": the large-session check's own bound


def number(value):
    return float(value) if isinstance(value, (int, float)) and not isinstance(value, bool) else None


class Sidebar:
    """One arm's sidebar: the changes, the checks and the counts."""

    def __init__(self, arm, seed=1):
        self.arm, self.rng = arm, random.Random(seed)
        self.seed = seed
        self.scenarios: dict = {}
        self.blind: list = []
        self.groups: list = []
        self.ids: dict = {}
        self.made: list = []

    # ----- the app

    def call(self, method, params=None, timeout=180):
        return self.arm.call(method, params or {}, timeout=timeout)

    def act(self, action, target=None, focus=False, **args):
        """A catalog action. `target`: a workspace id (sent as `workspace:<id>`) or a full target (`workspace-group:<id>`)."""
        if target and ":" not in target:
            target = f"workspace:{target}"
        return self.arm.act(action, target=target, focus=focus, **args)

    def setting(self, path, value):
        # A new app answers before its settings writer connects ("unavailable"): control_settings retries that.
        return control_settings.settings_set(lambda method, params: self.call(method, params), path, value)

    def id(self, ref):
        """The id a workspace's row has (the daemon's workspace id) for its public id (`ws_…`, what an action answers
        and takes); anything else (a group id, a row key) as it is."""
        ref = str(ref)
        if not ref.startswith("ws_"):
            return ref
        if ref not in self.ids:
            self.ids.update((self.call("debug.sidebar_conformance", {"resolve": [ref]}).get("resolved")) or {})
        return self.ids.get(ref, ref)

    def conformance(self, **params):
        for key in ("scroll_to",):
            if key in params:
                params[key] = self.id(params[key])
        for key in ("select", "drag"):
            if isinstance(params.get(key), dict):
                params[key] = {k: (self.id(v) if k in ("workspace", "key") and v else v) for k, v in params[key].items()}
        reply = self.call("debug.sidebar_conformance", params, timeout=600)
        windows = reply.get("windows") or []
        return reply, (windows[0] if windows else {})

    def rows(self, keys=None, limit=400):
        params = {"rows": True, "check": False, "row_limit": limit}
        if keys is not None:
            params["keys"] = [self.id(k) for k in keys]
        return self.conformance(**params)[1].get("shown") or []

    def row(self, key):
        found = self.rows([key], limit=4)
        return found[0] if found else {}

    def check(self, settle=6.0):
        """The diffs that stay: polls until the sidebar equals its rebuild or `settle` seconds passed (a change's row
        patch lands on the next display frame; a held or animating list says `busy`)."""
        began, deadline, last, same = time.monotonic(), time.monotonic() + settle, {}, 0
        while True:
            reply, window = self.conformance(limit=12)
            if reply.get("error"):
                return {"error": str(reply["error"])[:200]}
            same = same + 1 if window.get("diff_count") == last.get("diff_count") else 0
            last = window
            if not window.get("diff_count") and not window.get("busy") and not window.get("launching"):
                break
            # The same diffs three checks in a row, past the first 1.5 s: they are not on their way out.
            if time.monotonic() >= deadline or (same >= 2 and time.monotonic() - began >= 1.5 and not window.get("busy")):
                break
            time.sleep(0.3)
        out = {"diffs": int(last.get("diff_count") or 0), "levels": last.get("levels") or {}, "rows": last.get("rows"),
               "model_rows": last.get("model_rows"), "views": last.get("views")}
        if last.get("busy"):
            out["busy"] = True  # the layout level was not compared: a drag, a settle or the pointer over the rows
        if out["diffs"]:
            out["first"] = (last.get("diffs") or [])[:6]
        return out

    def app_rss_mb(self):
        """The bench app's resident memory now, MiB (`ps` of the PID the harness started); None when it cannot be read."""
        import subprocess
        pid = getattr(getattr(self.arm.bench, "process", None), "pid", None)
        if not pid:
            return None
        try:
            out = subprocess.run(["/bin/ps", "-o", "rss=", "-p", str(int(pid))], capture_output=True, text=True, check=False).stdout.strip()
            return round(int(out) / 1024, 1) if out.isdigit() else None
        except (OSError, ValueError):
            return None

    def counters(self, reset=False):
        reply = self.call("debug.sidebar_perf", {"reset": reset})
        return {k: v for k, v in reply.items() if "@" not in k and number(v) is not None}

    # ----- one scenario

    def scenario(self, capability, name, body, expect=None, changed=None, settle=6.0):
        """Runs `body` (the change, through the app's own path), reads the sidebar's counted work of it, then checks.
        `expect(self) -> [failure text]` reads named values; `changed` is how many workspaces' rows the change concerns
        (for "rows mapped per change equals workspaces changed")."""
        began = time.monotonic()
        entry: dict = {"capability": capability}
        self.call("debug.sidebar_perf", {"reset": True})
        self.call("debug.hangs", {"clear": True, "limit": 0})
        try:
            info = body() or {}
        except Exception as error:  # noqa: BLE001  one scenario's failure must not lose the others
            info = {"error": f"{type(error).__name__}: {error}"}
        if isinstance(info, dict) and info.get("error"):
            # The app refused the change (no such action in this build, no target): nothing was exercised.
            entry["not_exercised"] = str(info["error"])[:240]
            self.blind.append(f"{capability}/{name}: {entry['not_exercised'][:120]}")
        time.sleep(0.6)  # the change's follow-up work (its frame's flush, the pass's task) lands in its own window
        counts = self.counters()
        hangs = self.call("debug.hangs", {"limit": 0}, timeout=60)
        entry["counts"] = {k: counts.get(k) for k in COUNTERS if k in counts}
        entry["keyed"] = {k: v for k, v in counts.items() if k not in COUNTERS and k.split("_")[0] in ("named", "keyed", "sources", "changed", "audit", "key")}
        entry["main_ms"] = round((number(counts.get("main_ns")) or 0) / 1e6, 3)
        entry["max_gap_ms"] = max(number(hangs.get("max_gap_ms")) or 0, number(hangs.get("max_ms")) or 0)
        entry["stalls"] = hangs.get("count")
        if changed is None and isinstance(info, dict):
            changed = info.get("changed")
        if changed is not None:
            entry["changed"] = changed
        entry["check"] = self.check(settle)
        entry["app_rss_mb"] = self.app_rss_mb()  # after the check: a run of scenarios that grows it names where
        if expect and not entry.get("not_exercised"):
            try:
                failures = [f for f in (expect() or []) if f]
            except Exception as error:  # noqa: BLE001
                failures = [f"expect raised {type(error).__name__}: {error}"]
            if failures:
                entry["expect_failed"] = failures[:6]
        entry["seconds"] = round(time.monotonic() - began, 2)
        self.scenarios[f"{capability}/{name}"] = entry
        bad = entry["check"].get("diffs") or entry.get("expect_failed")
        self.arm.say(f"sidebar: {capability}/{name}: diffs {entry['check'].get('diffs')}"
                     f"{' EXPECT ' + str(entry.get('expect_failed'))[:160] if entry.get('expect_failed') else ''}"
                     f"{' (not exercised: ' + entry['not_exercised'][:80] + ')' if entry.get('not_exercised') else ''}"
                     f", row_maps {entry['counts'].get('row_maps')}, main {entry['main_ms']} ms, app {entry.get('app_rss_mb')} MiB"
                     + (f" FIRST {json.dumps(entry['check'].get('first'))[:400]}" if bad and entry['check'].get('first') else ""))
        return entry

    # ----- helpers the scenarios share

    def field(self, key, name, part="workspace"):
        return ((self.row(key).get(part) or {}).get(name))

    def want(self, key, name, value, part="workspace"):
        def expect():
            got = self.field(key, name, part)
            return [None if (value(got) if callable(value) else got == value) else f"{key} {part}.{name} is {got!r}"]
        return expect

    def go(self, ref):
        return self.arm.act("goToWorkspace", workspace=ref)

    def new_workspace(self, action="workspace.newAtBottom"):
        reply = self.act(action, focus=True)
        ref = next((str(r) for r in reply.get("created") or [] if str(r).startswith("ws_")), None)
        if ref:
            self.made.append(ref)
        return ref, reply

    def group_ids(self):
        return [r["id"] for r in self.rows(limit=4000) if r.get("kind") == "group"]

    def order(self, limit=4000):
        return [r["key"] for r in self.rows(limit=limit)]

    # ----- the capability scenarios

    def run_capabilities(self):
        arm, S = self.arm, self.scenario
        bench, far = arm.bench_ws, arm.far_ws
        self.go(bench)
        time.sleep(1)
        base = self.check(10)
        self.scenarios["baseline/at_rest"] = {"capability": "baseline", "check": base}
        arm.say(f"sidebar: at rest: {json.dumps(base)[:300]}")

        # title, off screen, scrolled in
        S("title", "rename_shown", lambda: self.act("renameWorkspace", focus=True, name="conf shown"), self.want(bench, "title", "conf shown"), changed=1)
        S("title", "rename_far", lambda: self.act("renameWorkspace", target=far, name="conf far"), self.want(far, "title", "conf far"), changed=1)
        S("off_screen", "scroll_to_far", lambda: self.conformance(scroll_to=far)[0])
        S("off_screen", "rename_far_again", lambda: self.act("renameWorkspace", target=far, name="conf far 2"), self.want(far, "title", "conf far 2"), changed=1)
        S("off_screen", "scroll_top", lambda: self.conformance(scroll=0)[0])
        S("sticky", "scroll_middle", lambda: self.conformance(scroll=0.5)[0])
        S("sticky", "scroll_bottom", lambda: self.conformance(scroll=1)[0])
        S("off_screen", "scroll_top_again", lambda: self.conformance(scroll=0)[0])

        # tabs, auto-name
        S("tabs", "new_tab", lambda: self.act("newSurface", focus=True), changed=1)
        S("tabs", "new_page_tab", lambda: self.act("newTab.page", focus=True), changed=1)
        S("tabs", "close_tab", lambda: self.act("closeTab", focus=True), changed=1)
        S("tabs", "close_tab_2", lambda: self.act("closeTab", focus=True), changed=1)
        fresh, _ = self.new_workspace()
        if fresh:
            S("auto_name", "unnamed_new_tab", lambda: self.act("newSurface", focus=True), changed=1)
            S("auto_name", "unnamed_split", lambda: self.act("splitRight", focus=True), changed=1)
            S("auto_name", "unnamed_close_pane", lambda: self.act("closePane", focus=True), changed=1)
        self.go(bench)

        # agent status
        for n in (1, 5, 20):
            S("agent_status", f"lane_ticks_{n}", lambda n=n: self.call("debug.scale_fixture", {"tick": n}), changed=n)
        driver, log = arm.start_turns(12, "sidebar-status")
        if driver:
            time.sleep(8)
            S("agent_status", "mock_turns_running", lambda: {})
            self.scenarios["agent_status/mock_turns_running"]["turns"] = arm.end_turns(driver, log, wait=30)
            S("agent_status", "mock_turns_ended", lambda: {}, settle=12)
        S("subagents", "chief_fixture", lambda: self.call("debug.chief.subagent_fixture", {"chiefs": []}))

        # unread, mute, color, icon, archive
        S("unread", "mark_unread_far", lambda: self.act("palette.markWorkspaceUnread", target=far), changed=1)
        S("unread", "toggle_unread_shown", lambda: self.act("toggleUnread", focus=True), changed=1)
        S("unread", "toggle_unread_shown_back", lambda: self.act("toggleUnread", focus=True), changed=1)
        S("unread", "attention_off", lambda: self.setting("notifications.attention.showOnSidebar", False))
        S("unread", "attention_on", lambda: self.setting("notifications.attention.showOnSidebar", True))
        S("unread", "mute", lambda: self.act("notifications.toggleWorkspaceMute", target=far), self.want(far, "muted", "true"), changed=1)
        S("unread", "unmute", lambda: self.act("notifications.toggleWorkspaceMute", target=far), self.want(far, "muted", "false"), changed=1)
        S("color", "set_blue", lambda: self.act("palette.workspaceColor", target=far, color="blue"), self.want(far, "color", "blue"), changed=1)
        S("color", "show_colors_off", lambda: self.setting("sidebar.showColors", False))
        S("color", "show_colors_on", lambda: self.setting("sidebar.showColors", True))
        S("color", "reset", lambda: self.act("palette.resetWorkspaceColor", target=far), self.want(far, "color", "nil"), changed=1)
        S("icons", "set_icon", lambda: self.act("workspace.setIcon", target=far, icon="star"), changed=1)
        S("icons", "clear_icon", lambda: self.act("workspace.clearIcon", target=far), changed=1)
        S("archive", "archive_far", lambda: self.act("workspace.toggleArchive", target=far), changed=1)
        S("archive", "restore_far", lambda: self.act("workspace.toggleArchive", target=far), self.want(far, "isArchived", "false"), changed=1)
        S("seen", "look_at_far", lambda: self.go(far))
        S("seen", "back_to_bench", lambda: self.go(bench))

        self.run_groups()
        self.run_settings()
        self.run_structure()
        self.run_spaces()
        self.run_machines()
        self.run_selection()

    def run_groups(self):
        arm, S = self.arm, self.scenario
        bench, far = arm.bench_ws, arm.far_ws
        before = set(self.group_ids())
        S("group_create", "move_to_new_group", lambda: self.act("workspace.moveToNewGroup", target=far, name="conf group"))
        mine = [g for g in self.group_ids() if g not in before]
        if not mine:
            S("group_create", "new_group", lambda: self.act("newWorkspaceGroup", focus=True, name="conf group"))
            mine = [g for g in self.group_ids() if g not in before]
        if not mine:
            self.blind.append("groups: no group could be made; the group scenarios did not run")
            return
        group = mine[0]
        self.groups.append(group)
        members = [w for w in (arm.created[:3] if getattr(arm, "created", None) else []) if w not in (bench, far)]
        for index, ref in enumerate(members):
            S("group_create", f"move_into_group_{index}", lambda ref=ref: self.act("moveWorkspaceToGroup", target=ref, group=group))
        S("group_edit", "rename", lambda: self.act("workspaceGroup.rename", target=f"workspace-group:{group}", name="conf renamed"),
          self.want(group, "name", "conf renamed", part="group_fields"))
        S("group_edit", "color_red", lambda: self.act("workspaceGroup.color.red", target=f"workspace-group:{group}"))
        S("group_edit", "clear_color", lambda: self.act("workspaceGroup.clearColor", target=f"workspace-group:{group}"))
        S("group_header", "member_ticks_open", lambda: self.call("debug.scale_fixture", {"tick": 30}))
        S("group_header", "member_unread_open", lambda: self.act("palette.markWorkspaceUnread", target=far))
        S("group_fold", "collapse", lambda: self.act("workspaceGroup.collapse", target=f"workspace-group:{group}"), lambda: [None if self.row(group).get("collapsed") else "the group's header row is not collapsed"])
        S("group_header", "member_ticks_collapsed", lambda: self.call("debug.scale_fixture", {"tick": 30}))
        S("group_header", "member_rename_collapsed", lambda: self.act("renameWorkspace", target=far, name="conf in folded group"))
        for key, values in (("sidebar.groupHeader.memberCount", (False, True)), ("sidebar.groupHeader.unreadCount", (False, True)),
                            ("sidebar.detailedStatusIcons", (True, False))):
            for value in values:
                S("group_header", f"{key.split('.')[-1]}_{value}", lambda key=key, value=value: self.setting(key, value))
        S("reveal", "reveal_far_in_folded_group", lambda: self.act("sidebar.revealWorkspace", target=far),
          lambda: [None if self.row(far).get("view") else "the revealed row has no view"])
        S("group_fold", "collapse_again", lambda: self.act("workspaceGroup.collapse", target=f"workspace-group:{group}"))
        S("group_fold", "expand", lambda: self.act("workspaceGroup.expand", target=f"workspace-group:{group}"), lambda: [None if not self.row(group).get("collapsed") else "the group's header row is still collapsed"])
        S("group_fold", "collapse_all", lambda: self.act("workspaceGroup.collapseAll", focus=True))
        S("group_fold", "expand_all", lambda: self.act("workspaceGroup.expandAll", focus=True))
        S("group_ops", "pin", lambda: self.act("workspaceGroup.togglePin", target=f"workspace-group:{group}"))
        S("group_ops", "unpin", lambda: self.act("workspaceGroup.togglePin", target=f"workspace-group:{group}"))
        S("group_ops", "archive", lambda: self.act("workspaceGroup.toggleArchive", target=f"workspace-group:{group}"))
        S("group_ops", "unarchive", lambda: self.act("workspaceGroup.toggleArchive", target=f"workspace-group:{group}"))
        S("group_ops", "move_down", lambda: self.act("workspaceGroup.moveDown", target=f"workspace-group:{group}"))
        S("group_ops", "move_to_top", lambda: self.act("workspaceGroup.moveToTop", target=f"workspace-group:{group}"))
        S("group_ops", "sort_by_name", lambda: self.act("workspaceGroup.sortByName", target=f"workspace-group:{group}"))
        if members:
            S("reorder", "remove_from_group", lambda: self.act("removeWorkspaceFromGroup", target=members[0]))
        self.run_drag(group)
        S("group_ops", "ungroup", lambda: self.act("workspaceGroup.ungroup", target=f"workspace-group:{group}"))

    def run_settings(self):
        S, bench = self.scenario, self.arm.bench_ws
        for key, values in (("sidebar.showTimestamps", (True, False)), ("sidebar.relativeTimestamps", (False, True)),
                            ("sidebar.settleFinished", (True, False)), ("sidebar.sessionTree", (True, False)),
                            ("sidebar.showAgentSessions", (True, False)), ("sidebar.groupBy", ("recents", "folder", "none")),
                            ("workspaceColors.indicatorStyle", ("dot", "leftRail", "fill", "glass")),
                            ("sidebar.priorityView.enabled", (True, False))):
            capability = {"sidebar.showTimestamps": "times", "sidebar.relativeTimestamps": "times", "sidebar.settleFinished": "folds",
                          "sidebar.sessionTree": "session_tree", "sidebar.showAgentSessions": "session_tree", "sidebar.groupBy": "group_by",
                          "workspaceColors.indicatorStyle": "color", "sidebar.priorityView.enabled": "priority"}[key]
            for value in values:
                def body(key=key, value=value):
                    reply = self.setting(key, value)
                    if not reply.get("error"):
                        self.call("debug.scale_fixture", {"tick": 10})  # rows change under the setting too
                    return reply
                S("recents" if (key, value) == ("sidebar.groupBy", "recents") else capability, f"{key.split('.')[-1]}_{value}", body)
                if key == "sidebar.settleFinished" and value is True:
                    for row in [r for r in self.rows(limit=4000) if r.get("kind") in ("doneFold", "showMore")][:2]:
                        S("folds", f"toggle_{row['kind']}", lambda row=row: self.conformance(fold=row["key"])[0])
                        S("folds", f"toggle_{row['kind']}_back", lambda row=row: self.conformance(fold=row["key"])[0])
        S("priority", "toggle_view", lambda: self.act("sidebar.priorityView.toggle", focus=True))
        S("priority", "toggle_view_back", lambda: self.act("sidebar.priorityView.toggle", focus=True))
        S("filter", "set", lambda: self.call("debug.sidebar_filter", {"text": "conf"}))
        S("filter", "ticks_while_filtered", lambda: self.call("debug.scale_fixture", {"tick": 20}))
        S("filter", "clear", lambda: self.call("debug.sidebar_filter", {"text": ""}))
        S("modes", "hide", lambda: self.act("toggleSidebar", focus=True))
        S("modes", "changes_while_hidden", lambda: (self.call("debug.scale_fixture", {"tick": 20}), self.act("renameWorkspace", target=self.arm.far_ws, name="conf hidden"))[1])
        S("modes", "show", lambda: self.act("toggleSidebar", focus=True), self.want(self.arm.far_ws, "title", "conf hidden"))
        S("modes", "rail", lambda: self.setting("sidebar.style", "rail"))
        S("modes", "standard", lambda: self.setting("sidebar.style", "standard"))
        S("modes", "minimal_on", lambda: self.act("palette.enableMinimalMode", focus=True))
        S("modes", "minimal_off", lambda: self.act("palette.disableMinimalMode", focus=True))
        S("auto_archive", "age_30_days", lambda: self.act("debug.autoArchive.age", focus=True, days=30))
        S("auto_archive", "age_back", lambda: self.act("debug.autoArchive.age", focus=True, days=0))

        def menu():
            bench = self.id(self.arm.bench_ws)
            row = self.row(bench)
            frame = (row.get("view") or {}).get("frame")
            if not frame:
                return {"error": "the shown workspace's row has no view"}
            listing = self.call("debug.sidebar_rows", {}, timeout=300)
            rows = ((listing.get("windows") or [{}])[0].get("rows")) or []
            mine = next((r for r in rows if bench in str(r.get("key"))), None)
            if not mine:
                return {"error": "debug.sidebar_rows lists no row of the shown workspace"}
            box = mine["window_frame"]
            reply = self.call("debug.sidebar_rows", {"menu_x": box["x"] + box["width"] / 2, "menu_y": box["y"] + box["height"] / 2})
            self.scenarios.setdefault("menus/_titles", {})["row"] = (reply.get("menu") or [])[:40]
            return {} if reply.get("menu") else {"error": f"no menu: {str(reply)[:120]}"}
        if (self.arm.workspaces or 0) <= 2000:  # debug.sidebar_rows answers with every row
            S("menus", "row_menu", menu)

    def run_look(self):
        """The look settings, last: group header background, density, text size. On 2026-12-07 each of these grew the
        bench app's memory geometrically (1.2 GB to 9.3 GB over seven writes at 30 workspaces) until an allocation trap
        in `ObservationRegistrar.registerTracking`; they run after everything else so the rest has its result, and
        each scenario's `app_rss_mb` is the regression check (`look_growth_mb` sums it)."""
        S = self.scenario
        before = self.app_rss_mb()
        for value in ("folder", "glass", "solid", "sections", "chip", "tree", "card", "auto"):
            S("group_header", f"background_{value}", lambda value=value: self.setting("sidebar.groupHeader.background", value))
        for value in ("compact", "expanded", "comfortable"):
            S("density", value, lambda value=value: self.act(f"sidebar.density.{value}", focus=True))
        for value in ("large", "larger", "default"):
            S("density", f"text_{value}", lambda value=value: self.setting("sidebar.textSize", value))
        after = self.app_rss_mb()
        return {"app_rss_mb_before": before, "app_rss_mb_after": after,
                "look_growth_mb": round(after - before, 1) if before and after else None, "writes": 14}

    def run_structure(self):
        S, bench = self.scenario, self.arm.bench_ws
        made: list = []

        def new(action):
            ref, reply = self.new_workspace(action)
            if ref:
                made.append(ref)
            return reply
        S("structure", "new_at_bottom", lambda: new("workspace.newAtBottom"), changed=1)
        S("structure", "new_at_top", lambda: new("workspace.newAtTop"), changed=1)
        for index, ref in enumerate(made):
            S("reorder", f"move_to_bottom_{index}", lambda ref=ref: self.act("workspace.moveToBottom", target=ref))
            S("reorder", f"move_up_{index}", lambda ref=ref: (self.go(ref), self.act("moveWorkspaceUp", focus=True))[1])
            S("reorder", f"move_down_{index}", lambda: self.act("moveWorkspaceDown", focus=True))
            S("reorder", f"pin_{index}", lambda ref=ref: self.act("palette.toggleWorkspacePin", target=ref))
            S("reorder", f"unpin_{index}", lambda ref=ref: self.act("palette.toggleWorkspacePin", target=ref))
        if made:
            self.go(made[0])
            S("tab_drops", "pane_to_new_workspace", lambda: (self.act("splitRight", focus=True), self.act("pane.moveToNewWorkspace", focus=True))[1])
        for index, ref in enumerate(made):
            S("structure", f"close_{index}", lambda ref=ref: (self.go(ref), self.act("closeWorkspace", focus=True, confirm=True))[1], changed=1)
        self.go(bench)

    def run_spaces(self):
        arm, S = self.arm, self.scenario
        bench, far = arm.bench_ws, arm.far_ws
        S("spaces", "new_space", lambda: self.act("space.new", focus=True, name="conf space"))
        S("spaces", "previous", lambda: self.act("space.previous", focus=True))
        self.go(bench)
        S("spaces", "move_far_to_next_space", lambda: self.act("workspace.moveToSpace", target=far, index=1))
        # Now the far workspace is (when the move took) in a space this window does not show: change everything it shows.
        S("hidden_space", "rename_hidden", lambda: self.act("renameWorkspace", target=far, name="conf parked"), changed=1)
        S("hidden_space", "ticks_hidden", lambda: self.call("debug.scale_fixture", {"tick": 40}))
        S("hidden_space", "unread_hidden", lambda: self.act("palette.markWorkspaceUnread", target=far))
        S("hidden_space", "color_hidden", lambda: self.act("palette.workspaceColor", target=far, color="green"))
        S("hidden_space", "setting_while_hidden", lambda: self.setting("sidebar.showTimestamps", True))
        S("hidden_space", "switch_to_it", lambda: self.act("space.next", focus=True), settle=4)
        S("hidden_space", "setting_back", lambda: self.setting("sidebar.showTimestamps", False))
        S("hidden_space", "ticks_other_space_hidden", lambda: self.call("debug.scale_fixture", {"tick": 40}))
        S("hidden_space", "switch_back", lambda: self.act("space.previous", focus=True), settle=4)
        S("spaces", "move_far_back", lambda: self.act("workspace.moveToSpace", target=far, index=0))
        self.go(bench)

    def run_machines(self):
        S = self.scenario

        def machine(**params):
            return self.conformance(machine=params)[0]
        S("machines", "add_two", lambda: machine(add=2))
        S("machines", "group_by_computer_on", lambda: self.setting("sidebar.groupByComputer", True))
        S("machines", "rename_remote", lambda: machine(rename=0, name="conf remote", tabs=1), changed=1)
        S("machines", "tabs_remote", lambda: machine(rename=0, name="conf remote", tabs=3), changed=1)
        S("machines", "link_down", lambda: machine(flip=1))
        S("machines", "rename_while_down", lambda: machine(rename=1, name="conf down", tabs=2), changed=1)
        S("machines", "link_up", lambda: machine(flip=1))
        S("machines", "add_one_more", lambda: machine(add=1))
        S("machines", "group_by_computer_off", lambda: self.setting("sidebar.groupByComputer", False))

    def run_selection(self):
        arm, S = self.arm, self.scenario
        bench, far = arm.bench_ws, arm.far_ws
        S("selection", "go_far", lambda: self.go(far), lambda: [None if (self.row(far).get("view") or {}).get("selected") else "the far row does not draw the selection"])
        S("selection", "next", lambda: self.act("nextSidebarTab", focus=True))
        S("selection", "previous", lambda: self.act("prevSidebarTab", focus=True))
        S("selection", "cmd_click", lambda: self.conformance(select={"how": "toggle", "workspace": bench})[0])
        S("selection", "shift_click", lambda: self.conformance(select={"how": "extend", "workspace": far})[0])
        S("selection", "ticks_with_selection", lambda: self.call("debug.scale_fixture", {"tick": 20}))
        S("selection", "click", lambda: self.conformance(select={"how": "click", "workspace": bench})[0])
        S("selection", "go_bench", lambda: self.go(bench))

    # ----- the real drag

    def drag(self, **params):
        return self.conformance(drag=params)[0]

    def run_drag(self, group):
        """Row and group drags through the list's own drag methods: the order after a drop, nothing left lifted or
        hidden, the list equal to its rebuild once the springs settle, and the rows mapped while the drag was held."""
        arm, S = self.arm, self.scenario
        out: dict = {}
        self.conformance(scroll=0)

        def layout():
            rows = self.rows(limit=60)
            return [r for r in rows if r.get("kind") == "workspace"], rows

        def one(name, key, to_y, end="drop", during=None, want_moved=None):
            def body():
                before = self.order(limit=200)
                self.call("debug.sidebar_perf", {"reset": True})
                lift = self.drag(step="lift", key=key)
                if lift.get("error") or not lift.get("held"):
                    return {"error": f"the lift did not start a drag: {str(lift)[:160]}"}
                state = lift
                card = (lift.get("card") or [0, 0])[0]
                steps = 8
                for index in range(1, steps + 1):
                    state = self.drag(step="move", y=card + (to_y - card) * index / steps)
                    if during and index == steps // 2:
                        during()
                    time.sleep(0.03)
                held = self.counters()
                ended = self.drag(step=end)
                time.sleep(1.2)
                after = self.order(limit=200)
                rest = self.call("debug.sidebar_conformance", {"drag_state": True})
                entry = {"target": state.get("target"), "refusal": state.get("refusal"), "moved": before != after,
                         "row_maps_while_held": held.get("row_maps"), "rows_made_while_held": held.get("rows_made"),
                         "left_held": bool(rest.get("held") or rest.get("settling") or rest.get("landing")),
                         "left_suppressed": rest.get("suppressed") or [], "left_hidden_views": rest.get("hidden_views") or [],
                         "ended": {k: ended.get(k) for k in ("held", "settling", "landing")}}
                out[name] = entry
                return {}

            def expect():
                entry, failures = out.get(name) or {}, []
                if entry.get("left_held"):
                    failures.append("a drag, a settle or a landing is still held 1.2 s after the drag ended")
                if entry.get("left_suppressed"):
                    failures.append(f"rows still suppressed after the drag: {entry['left_suppressed'][:4]}")
                if entry.get("left_hidden_views"):
                    failures.append(f"row views left at alpha 0 after the drag: {entry['left_hidden_views'][:4]}")
                if want_moved is not None and entry.get("moved") != want_moved and not (want_moved and not entry.get("target")):
                    failures.append(f"the order {'did not change' if want_moved else 'changed'} ({end}; target {entry.get('target')})")
                return failures
            S("drag", name, body, expect, settle=8)

        workspaces, rows = layout()
        loose = [r for r in workspaces if not r.get("group")]
        if len(loose) >= 4:
            first, fourth = loose[0], loose[3]
            one("row_down_three", first["id"], fourth["y"] + fourth["height"] * 0.8, want_moved=True)
            one("row_cancel", loose[1]["id"], fourth["y"] + fourth["height"] * 0.8, end="cancel", want_moved=False)
            one("row_while_agents_tick", loose[2]["id"], loose[0]["y"] + 2,
                during=lambda: self.call("debug.scale_fixture", {"tick": 30}), want_moved=True)

            def insert_and_close():
                ref, _ = self.new_workspace()
                if ref:
                    self.act("closeWorkspace", target=ref, confirm=True)
            one("row_while_a_row_is_inserted_and_removed", loose[1]["id"], fourth["y"] + fourth["height"] * 0.8, during=insert_and_close)
        else:
            self.blind.append("drag: fewer than four loose rows at the top of the list")
        workspaces, rows = layout()
        header = next((r for r in rows if r.get("kind") == "group" and r.get("id") == group), None)
        loose = [r for r in workspaces if not r.get("group")]
        member = next((r for r in workspaces if r.get("group") == group), None)
        if header and loose:
            one("row_into_group", loose[0]["id"], header["y"] + header["height"] / 2, want_moved=True)
            workspaces, rows = layout()
            member = next((r for r in workspaces if r.get("group") == group), member)
        if member and loose:
            last = loose[-1]
            one("row_out_of_group", member["id"], last["y"] + last["height"] * 0.9, want_moved=True)
        if header:
            workspaces, rows = layout()
            tail = rows[-1] if rows else None
            if tail:
                one("group_down", group, tail["y"] + tail["height"], want_moved=None)
                one("group_cancel", group, 4, end="cancel", want_moved=False)
        self.report_drag = out

    # ----- scroll anchoring

    def run_anchoring(self):
        """Rows inserted, removed and resized above a scrolled viewport: the rows on screen keep their screen positions."""
        arm, S = self.arm, self.scenario
        out: dict = {}
        self.go(arm.bench_ws)
        self.conformance(scroll=0.5)
        time.sleep(0.5)
        first = self.call("debug.sidebar_conformance", {"viewport": True})
        if (number(first.get("y")) or 0) < 200:
            self.blind.append("anchoring: the list does not scroll far enough at this size")
            self.conformance(scroll=0)
            return out

        def moved(name, body):
            def run():
                before = self.call("debug.sidebar_conformance", {"viewport": True})
                reply = body() or {}
                time.sleep(1.5)
                after = self.call("debug.sidebar_conformance", {"viewport": True})
                was = {r["key"]: r["screen_y"] for r in before.get("rows") or []}
                now = {r["key"]: r["screen_y"] for r in after.get("rows") or []}
                shared = [k for k in was if k in now]
                shifts = sorted(((abs(now[k] - was[k]), k) for k in shared), reverse=True)
                out[name] = {"rows_on_screen": len(was), "kept": len(shared), "max_shift_pt": round(shifts[0][0], 2) if shifts else None,
                             "worst": shifts[0][1] if shifts else None, "clip_y": [before.get("y"), after.get("y")]}
                return reply if isinstance(reply, dict) else {}

            def expect():
                entry = out.get(name) or {}
                if entry.get("rows_on_screen") and entry.get("kept", 0) < entry["rows_on_screen"] / 2:
                    return [f"only {entry.get('kept')} of {entry.get('rows_on_screen')} rows on screen stayed on screen"]
                return [f"a row on screen moved {entry['max_shift_pt']} pt ({entry.get('worst')})"] if (entry.get("max_shift_pt") or 0) > 1.0 else []
            S("anchoring", name, run, expect)

        made: list = []

        def insert_top():
            reply = self.act("workspace.newAtTop", focus=False)
            made.extend(str(r) for r in reply.get("created") or [] if str(r).startswith("ws_"))
            return reply
        moved("insert_above", insert_top)
        moved("insert_above_again", insert_top)
        moved("remove_above", lambda: self.act("closeWorkspace", target=made[0], confirm=True) if made else {"error": "no row was inserted"})
        moved("ticks_above", lambda: self.call("debug.scale_fixture", {"tick": 60}))
        moved("timestamps_on", lambda: self.setting("sidebar.showTimestamps", True))
        moved("timestamps_off", lambda: self.setting("sidebar.showTimestamps", False))
        for ref in made[1:]:
            self.act("closeWorkspace", target=ref, confirm=True)
        self.conformance(scroll=0)
        return out

    # ----- the fuzz

    def run_fuzz(self, steps):
        """A seeded random walk of the cheap changes; the sidebar equals its rebuild after every step."""
        arm = self.arm
        pool = [w for w in (getattr(arm, "created", None) or []) if w not in (arm.bench_ws,)] or [arm.far_ws]
        rng, log, failures = self.rng, [], []
        colors = ["blue", "red", "green", "yellow", "purple", "pink", "cyan", "orange", "grey"]
        fuzz_made: list = []

        def pick():
            return rng.choice(pool)

        def new_ws():
            ref, reply = self.new_workspace(rng.choice(["workspace.newAtBottom", "workspace.newAtTop"]))
            if ref:
                fuzz_made.append(ref)
            return reply

        def close_ws():
            if not fuzz_made:
                return {}
            return self.act("closeWorkspace", target=fuzz_made.pop(rng.randrange(len(fuzz_made))), confirm=True)
        moves = [
            ("rename", lambda: self.act("renameWorkspace", target=pick(), name=f"fz {rng.randrange(10**6)}")),
            ("tick", lambda: self.call("debug.scale_fixture", {"tick": rng.choice([1, 3, 10, 40])})),
            ("unread", lambda: self.act("palette.markWorkspaceUnread", target=pick())),
            ("mute", lambda: self.act("notifications.toggleWorkspaceMute", target=pick())),
            ("color", lambda: self.act("palette.workspaceColor", target=pick(), color=rng.choice(colors))),
            ("color_reset", lambda: self.act("palette.resetWorkspaceColor", target=pick())),
            ("archive", lambda: self.act("workspace.toggleArchive", target=pick())),
            ("go", lambda: self.go(pick())),
            ("new_tab", lambda: self.act("newSurface", focus=True)),
            ("close_tab", lambda: self.act("closeTab", focus=True)),
            ("new_workspace", new_ws),
            ("close_workspace", close_ws),
            ("move_bottom", lambda: self.act("workspace.moveToBottom", target=pick())),
            ("move_top", lambda: self.act("palette.moveWorkspaceToTop", target=pick())),
            ("pin", lambda: self.act("palette.toggleWorkspacePin", target=pick())),
            ("scroll", lambda: self.conformance(scroll=rng.random())[0]),
            ("timestamps", lambda: self.setting("sidebar.showTimestamps", rng.random() < 0.5)),
            ("detailed_status", lambda: self.setting("sidebar.detailedStatusIcons", rng.random() < 0.5)),
            ("group_by", lambda: self.setting("sidebar.groupBy", rng.choice(["none", "none", "folder", "recents"]))),
            ("collapse_all", lambda: self.act("workspaceGroup.collapseAll", focus=True)),
            ("expand_all", lambda: self.act("workspaceGroup.expandAll", focus=True)),
            ("space", lambda: self.act(rng.choice(["space.next", "space.previous"]), focus=True)),
            ("machine_rename", lambda: self.conformance(machine={"rename": 0, "name": f"fz remote {rng.randrange(1000)}", "tabs": rng.choice([1, 2, 3])})[0]),
            ("machine_flip", lambda: self.conformance(machine={"flip": rng.choice([0, 1])})[0]),
            ("sidebar_toggle", lambda: self.act("toggleSidebar", focus=True)),
        ]
        began, refused, busy = time.monotonic(), 0, 0
        for step in range(steps):
            name, body = rng.choice(moves)
            try:
                reply = body() or {}
            except Exception as error:  # noqa: BLE001
                reply = {"error": f"{type(error).__name__}: {error}"}
            if isinstance(reply, dict) and reply.get("error"):
                refused += 1
            result = self.check(5.0)
            busy += 1 if result.get("busy") else 0
            log.append(name)
            if result.get("diffs") or result.get("error"):
                failures.append({"step": step, "move": name, "trail": log[-6:], "diffs": result.get("diffs"),
                                 "levels": result.get("levels"), "first": (result.get("first") or [])[:3], "error": result.get("error")})
                arm.say(f"sidebar: fuzz step {step} ({name}): {json.dumps(failures[-1])[:500]}")
            if step % 20 == 19:
                arm.say(f"sidebar: fuzz {step + 1} of {steps} steps, {len(failures)} with diffs, {refused} refused")
        # Leave the session as the next phase expects it: default settings, the sidebar shown, the first space.
        for key, value in (("sidebar.groupBy", "none"), ("sidebar.showTimestamps", False), ("sidebar.detailedStatusIcons", False)):
            self.setting(key, value)
        for ref in fuzz_made:
            self.act("closeWorkspace", target=ref, confirm=True)
        self.go(arm.bench_ws)
        return {"seed": self.seed, "steps": steps, "failed_steps": len(failures), "failures": failures[:20], "refused": refused,
                "busy_checks": busy, "seconds": round(time.monotonic() - began, 1), "moves": len(moves)}

    # ----- performance

    def run_perf(self, rounds=5):
        """The sidebar's counted work and main-thread time per change, and the frames of a scroll and a fling with
        agents streaming. Each change is measured alone (`arm.one_action`: counters, main-task runs, longest gap)."""
        arm, out = self.arm, {}
        far, bench = arm.far_ws, arm.bench_ws
        self.go(bench)
        self.conformance(scroll=0)
        changes = [
            ("rename_far", 1, lambda i: self.act("renameWorkspace", target=far, name=f"perf {i}")),
            ("rename_shown", 1, lambda i: self.act("renameWorkspace", focus=True, name=f"perf shown {i}")),
            ("lane_tick_1", 1, lambda i: self.call("debug.scale_fixture", {"tick": 1})),
            ("lane_tick_20", 20, lambda i: self.call("debug.scale_fixture", {"tick": 20})),
            ("unread_far", 1, lambda i: self.act("palette.markWorkspaceUnread", target=far)),
            ("color_far", 1, lambda i: self.act("palette.workspaceColor", target=far, color=["blue", "red"][i % 2])),
            ("new_tab", 1, lambda i: self.act("newSurface", focus=True)),
            ("close_tab", 1, lambda i: self.act("closeTab", focus=True)),
            ("setting_every_row_reads", None, lambda i: self.setting("sidebar.detailedStatusIcons", i % 2 == 0)),
            ("setting_no_row_reads", 0, lambda i: self.setting("sidebar.steppingWraps", i % 2 == 0)),
            ("select_far_then_back", 2, lambda i: self.go(far if i % 2 == 0 else bench)),
        ]
        for name, changed, body in changes:
            row = arm.one_action(f"sidebar.{name}", body, rounds)
            counts = row.get("counts") or {}
            entry = {"changed": changed, "counts": {k: counts.get(k) for k in COUNTERS if k in counts}, "main_task_runs": row.get("main_task_runs"),
                     "watched_owner_runs": row.get("watched_owner_runs"), "call_ms_p50": row.get("call_ms_p50"), "call_ms_p95": row.get("call_ms_p95"),
                     "max_gap_ms": row.get("max_gap_ms"), "stall_ms": row.get("stall_ms"), "stalls": row.get("stalls")}
            if row.get("error"):
                entry["error"] = row["error"]
            raw = self.counters()
            entry["main_ms_per_change"] = round((number(raw.get("main_ns")) or 0) / 1e6 / max(1, rounds), 3)
            entry["keyed"] = {k: v for k, v in raw.items() if k not in COUNTERS and k.split("_")[0] in ("named", "keyed", "sources", "changed", "audit", "key")}
            out[name] = entry
        self.setting("sidebar.detailedStatusIcons", False)
        self.go(bench)
        self.check(8)

        # Frames: a wheel scroll down and back, then a fling (one trackpad gesture with momentum), agents streaming.
        driver, log = arm.start_turns(40, "sidebar-scroll")
        time.sleep(3 if driver else 0)

        def frames(name, body):
            self.call("debug.sidebar_perf", {"reset": True})
            self.call("debug.hangs", {"clear": True, "limit": 0})
            self.call("debug.frames", {"action": "start"})
            body()
            time.sleep(0.5)
            measured = self.call("debug.frames", {"action": "stop"})
            hangs = self.call("debug.hangs", {"limit": 0}, timeout=60)
            counts = self.counters()
            out[name] = {"frames": {k: measured.get(k) for k in ("frames", "refresh_ms", "p50_ms", "p95_ms", "p99_ms", "max_ms", "missed", "main_p95_ms", "main_total_ms") if k in measured},
                         "counts": {k: counts.get(k) for k in COUNTERS if k in counts}, "stalls": hangs.get("count"),
                         "max_gap_ms": max(number(hangs.get("max_gap_ms")) or 0, number(hangs.get("max_ms")) or 0),
                         "streaming": bool(driver)}

        def wheel():
            for dy in (-40, 40):
                for _ in range(30):
                    self.call("debug.sidebar_wheel", {"x": 120, "y": 400, "dy": dy, "count": 3})
                    self.call("debug.scale_fixture", {"tick": 5})
                    time.sleep(0.03)

        def fling():
            for dy in (-90, 90, -90, 90):
                self.call("debug.sidebar_wheel", {"x": 120, "y": 400, "dy": dy, "count": 40, "trackpad": True, "interval_ms": 8})
                self.call("debug.scale_fixture", {"tick": 20})
                time.sleep(0.8)
        frames("scroll_wheel_streaming", wheel)
        frames("fling_streaming", fling)
        out["turns"] = arm.end_turns(driver, log, wait=45)
        self.conformance(scroll=0)
        out["after_scroll_check"] = self.check(10)
        return out


def summary(result: dict) -> dict:
    """The lane's own lines: scenarios with diffs, expectations that failed, what was not exercised, the fuzz (pure)."""
    scenarios = result.get("scenarios") or {}
    with_diffs = {name: s["check"].get("diffs") for name, s in scenarios.items() if (s.get("check") or {}).get("diffs")}
    expect = {name: s["expect_failed"] for name, s in scenarios.items() if s.get("expect_failed")}
    skipped = sorted(name for name, s in scenarios.items() if s.get("not_exercised"))
    exercised = sorted({s.get("capability") for s in scenarios.values() if not s.get("not_exercised")} - {None, "baseline"})
    never = sorted({c[0] for c in CAPABILITIES if "A" in c[4]} - set(exercised) - {"fuzz", "relaunch", "accessibility", "shared_inputs"})
    over = []
    for name, s in scenarios.items():
        changed, maps = s.get("changed"), (s.get("counts") or {}).get("row_maps")
        if isinstance(changed, int) and number(maps) is not None and not s.get("not_exercised") and maps > changed + 2:
            over.append({"scenario": name, "changed": changed, "row_maps": maps})
    fuzz = result.get("fuzz") or {}
    diff_total = sum(with_diffs.values()) + sum(int(f.get("diffs") or 0) for f in fuzz.get("failures") or [])
    return {"scenarios": len(scenarios), "scenarios_with_diffs": with_diffs, "expect_failed": expect, "not_exercised": skipped,
            "capabilities_exercised": exercised, "capabilities_never_exercised": never, "rows_mapped_over_changed": over[:40],
            "fuzz_failed_steps": fuzz.get("failed_steps"), "fuzz_steps": fuzz.get("steps"), "diff_total": diff_total,
            "conformant": diff_total == 0 and not expect and not fuzz.get("failed_steps")}


def run(arm) -> dict:
    """The lane (`large_session_lane_sidebar.run`): capabilities, drag, anchoring, fuzz, performance, in one arm."""
    probe = arm.call("debug.sidebar_conformance", {"limit": 1}, timeout=600)
    if probe.get("error") or "windows" not in probe:
        return {"error": f"this build has no debug.sidebar_conformance: {str(probe)[:200]}"}
    if not getattr(arm, "bench_ws", None):
        return {"error": "the arm has no bench workspace (its actions phase did not run)"}
    seed = int(getattr(arm.opts, "seed", 1) or 1)
    sidebar = Sidebar(arm, seed=seed)
    result: dict = {"seed": seed, "workspaces": arm.workspaces}
    steps = 120 if arm.workspaces <= 200 else 70 if arm.workspaces <= 3000 else 30
    try:
        sidebar.run_capabilities()
        result["anchoring"] = sidebar.run_anchoring()
        result["drag"] = getattr(sidebar, "report_drag", {})
        result["fuzz"] = sidebar.run_fuzz(steps)
        result["perf"] = sidebar.run_perf(max(3, int(getattr(arm.opts, "rounds", 5) or 5)))
        result["look"] = sidebar.run_look()
    except Exception as error:  # noqa: BLE001  what ran so far is still the result
        result["error"] = f"{type(error).__name__}: {error}"
    result["scenarios"] = sidebar.scenarios
    result["blind"] = sidebar.blind
    result["summary"] = summary(result)
    arm.say(f"sidebar: summary {json.dumps(result['summary'])[:1200]}")
    return result


def relaunch(arm) -> dict:
    """The relaunch lane: quit keeping the layout, launch on the saved session, and sample the sidebar from the first
    answer of the control socket until it is live and still. A sampled row whose title, status or unread differs from
    the row once settled is a wrong row shown on the way (a flash); the settled sidebar must equal its rebuild."""
    import bench_launch  # noqa: F401  (the arm's launch needs it importable)
    probe = arm.call("debug.sidebar_conformance", {"limit": 1}, timeout=600)
    if probe.get("error") or "windows" not in probe:
        return {"error": f"this build has no debug.sidebar_conformance: {str(probe)[:200]}"}
    keys = ("title", "activity", "unread", "agentWorking", "isArchived", "muted", "color", "rowState")

    def sample():
        reply = arm.call("debug.sidebar_conformance", {"rows": True, "limit": 0, "row_limit": 60}, timeout=60)
        window = (reply.get("windows") or [{}])[0]
        rows = {}
        for row in window.get("shown") or []:
            if row.get("kind") == "workspace":
                rows[row["id"]] = dict({k: (row.get("workspace") or {}).get(k) for k in keys}, y=row.get("y"), height=row.get("height"))
        return {"t": round(time.monotonic(), 3), "launching": window.get("launching"), "diffs": window.get("diff_count"), "rows": rows,
                "error": reply.get("error")}
    before = sample()
    arm.bench.stop(quit_timeout=120)
    arm.bench = None
    began = time.monotonic()
    arm.launch(fresh=False)
    samples = []
    deadline = time.monotonic() + (90 if arm.workspaces <= 3000 else 300)
    still = 0
    while time.monotonic() < deadline:
        one = sample()
        samples.append(one)
        if not one.get("error") and one["rows"] and not one.get("launching") and one.get("diffs") == 0:
            still += 1
            if still >= 8:
                break
        else:
            still = 0
        time.sleep(0.05)
    final = samples[-1] if samples else {}
    settled = final.get("rows") or {}
    flashes, moved = [], []
    for index, one in enumerate(samples[:-1]):
        for ident, row in (one.get("rows") or {}).items():
            last = settled.get(ident)
            if not last:
                continue
            for key in keys:
                if key == "rowState":
                    continue
                if row.get(key) != last.get(key):
                    flashes.append({"sample": index, "at_s": round(one["t"] - samples[0]["t"], 2), "workspace": ident, "field": key,
                                    "shown": row.get(key), "settled": last.get(key), "row_state": row.get("rowState")})
            if row.get("y") != last.get("y") and index > 0:
                moved.append({"sample": index, "workspace": ident, "y": row.get("y"), "settled_y": last.get("y")})
    out = {"samples": len(samples), "first_sample_s": round(samples[0]["t"] - began, 2) if samples else None,
           "settled_s": round(final.get("t", began) - began, 2) if samples else None, "settled": still >= 8,
           "rows_before_quit": len(before.get("rows") or {}), "rows_settled": len(settled), "settled_diffs": final.get("diffs"),
           "wrong_values_shown": len(flashes), "flashes": flashes[:30], "rows_that_moved_after_first_sample": len({m["workspace"] for m in moved}),
           "moves": moved[:10], "samples_with_diffs_while_live": sum(1 for s in samples if not s.get("launching") and s.get("diffs")),
           }
    # Rows that should come back are compared; the bench's own fixture lanes are not among them: their sessions exist
    # only in the running app (`debug.scale_fixture`: the arm's lane chats and the lanes' `churn-N`), so a relaunch
    # has no session to show for them. They are counted apart and never reported as lost.
    fixture = {str(x) for x in getattr(arm, "sessions", None) or []}
    gone = set(before.get("rows") or {}) - set(settled)
    not_persisted = sorted(i for i in gone if str(i) in fixture or str(i).startswith("churn-"))
    lost = sorted(gone - set(not_persisted))
    out.update({"rows_expected_back": len(before.get("rows") or {}) - len(not_persisted), "fixture_rows_not_persisted": len(not_persisted),
                "lost_rows": lost[:20], "lost": len(lost)})
    arm.say(f"sidebar: relaunch {json.dumps({k: v for k, v in out.items() if k not in ('flashes', 'moves')})}")
    return out


def after_relaunch(arm, began) -> dict:
    """The restored sidebar against its rebuild, on the session the benchmark relaunched (pure read: one settle)."""
    probe = arm.call("debug.sidebar_conformance", {"limit": 1}, timeout=600)
    if probe.get("error") or "windows" not in probe:
        return {"error": f"this build has no debug.sidebar_conformance: {str(probe)[:200]}"}
    result = Sidebar(arm).check(20)
    result["seconds_after_relaunch_began"] = round(time.monotonic() - began, 1)
    return result


# ---------------------------------------------------------------- the A/B

def lane(report: dict, arm: str, name="sidebar") -> dict:
    return (((report.get("arms") or {}).get(arm) or {}).get("competitors") or {}).get(name) or {}


def compare(base: dict, head: dict) -> dict:
    """The pass lines of an A/B of two large-session reports (pure): [{name, pass (True, False, or None for not
    measured), detail}], and the rows behind them."""
    lines, rows = [], []
    arms = [a for a in ("small", "large", "huge") if lane(head, a) or lane(base, a)]

    def line(name, ok, detail):
        lines.append({"name": name, "pass": ok, "detail": detail})
    # 1. zero conformance diffs on head (and what base showed, for "a failure on base is a product bug")
    for side, report in (("head", head), ("base", base)):
        total, detail, measured = 0, [], False
        for arm in arms:
            data = lane(report, arm)
            s = data.get("summary") or {}
            if not s:
                continue
            measured = True
            total += int(s.get("diff_total") or 0) + len(s.get("expect_failed") or {})
            if s.get("scenarios_with_diffs") or s.get("expect_failed") or s.get("fuzz_failed_steps"):
                detail.append(f"{arm}: {len(s.get('scenarios_with_diffs') or {})} scenarios with diffs, {len(s.get('expect_failed') or {})} "
                              f"expectations failed, {s.get('fuzz_failed_steps')} of {s.get('fuzz_steps')} fuzz steps")
            again = lane(report, arm, "sidebar_relaunch")
            if again and not again.get("error"):
                total += int(again.get("wrong_values_shown") or 0) + int(again.get("settled_diffs") or 0)
                if again.get("wrong_values_shown") or again.get("settled_diffs"):
                    detail.append(f"{arm}: relaunch showed {again.get('wrong_values_shown')} wrong values, {again.get('settled_diffs')} settled diffs")
        line(f"zero conformance diffs on {side}", None if not measured else total == 0, "; ".join(detail) or ("no diff" if measured else "not measured"))
    # 2. rows mapped per change equals workspaces changed (head)
    over, counted = [], 0
    for arm in arms:
        for name, entry in (lane(head, arm).get("perf") or {}).items():
            if not isinstance(entry, dict) or not isinstance(entry.get("changed"), int):
                continue
            maps = number((entry.get("counts") or {}).get("row_maps"))
            if maps is None:
                continue
            counted += 1
            rows.append({"arm": arm, "change": name, "changed": entry["changed"], "row_maps": maps, "ok": maps <= entry["changed"] + 0.5})
            if maps > entry["changed"] + 0.5:
                over.append(f"{arm}/{name}: {maps:g} rows mapped for {entry['changed']} changed")
    line("rows mapped per change equals workspaces changed", None if not counted else not over, "; ".join(over[:8]) or f"{counted} changes")
    # 3. no metric worse than base
    worse, measured = [], 0
    for arm in arms:
        a, b = lane(base, arm).get("perf") or {}, lane(head, arm).get("perf") or {}
        for name in sorted(set(a) & set(b)):
            if not isinstance(a[name], dict) or not isinstance(b[name], dict):
                continue
            pairs = [(k, (a[name].get("counts") or {}).get(k), (b[name].get("counts") or {}).get(k)) for k in COUNTERS]
            pairs += [(k, a[name].get(k), b[name].get(k)) for k in ("main_task_runs", "main_ms_per_change", "max_gap_ms", "stalls")]
            pairs += [("frames." + k, (a[name].get("frames") or {}).get(k), (b[name].get("frames") or {}).get(k)) for k in ("p95_ms", "missed", "main_p95_ms")]
            for key, low, high in pairs:
                low, high = number(low), number(high)
                if low is None or high is None:
                    continue
                measured += 1
                timed = key in ("main_ms_per_change", "max_gap_ms", "frames.p95_ms", "frames.main_p95_ms")
                ok = high <= low * WORSE_FACTOR + (WORSE_SLACK if not timed else max(WORSE_SLACK, 2.0))
                rows.append({"arm": arm, "change": name, "metric": key, "base": low, "head": high, "ok": ok})
                if not ok:
                    worse.append(f"{arm}/{name} {key}: {high:g} vs {low:g}")
    line("no metric worse than base", None if not measured else not worse, "; ".join(worse[:10]) or f"{measured} metrics")
    # 4. counted work flat from the smallest arm to the largest (head)
    flat, measured = [], 0
    if len(arms) >= 2:
        small = lane(head, arms[0]).get("perf") or {}
        for arm in arms[1:]:
            large = lane(head, arm).get("perf") or {}
            for name in sorted(set(small) & set(large)):
                if not isinstance(small[name], dict) or not isinstance(large[name], dict) or small[name].get("changed") is None:
                    continue
                for key in COUNTERS:
                    low, high = number((small[name].get("counts") or {}).get(key)), number((large[name].get("counts") or {}).get(key))
                    if low is None or high is None:
                        continue
                    measured += 1
                    if high > low * FLAT_FACTOR + FLAT_SLACK:
                        flat.append(f"{name} {key}: {high:g} at {arm} vs {low:g} at {arms[0]}")
    line(f"counted work flat from {arms[0] if arms else '?'} to {arms[-1] if arms else '?'}", None if not measured else not flat,
         "; ".join(flat[:10]) or f"{measured} counts")
    return {"lines": lines, "rows": rows, "arms": arms}


def table() -> str:
    out = ["| capability | exercised by | checked by | run |", "|---|---|---|---|"]
    out += [f"| {c[1]} | {c[2]} | {c[3]} | {c[4]} |" for c in CAPABILITIES]
    out += ["", "Not automated:"] + [f"- {name}: {why}" for name, why in NOT_AUTOMATED]
    return "\n".join(out)


def main(argv=None) -> int:
    argv = list(sys.argv[1:] if argv is None else argv)
    if argv[:1] == ["--table"]:
        print(table())
        return 0
    if argv[:1] == ["compare"] and len(argv) == 3:
        with open(argv[1]) as a, open(argv[2]) as b:
            result = compare(json.load(a), json.load(b))
        for item in result["lines"]:
            print(f"{'PASS' if item['pass'] else 'not measured' if item['pass'] is None else 'FAIL'}  {item['name']}: {item['detail']}")
        return 0 if all(item["pass"] is not False for item in result["lines"]) else 1
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main())
