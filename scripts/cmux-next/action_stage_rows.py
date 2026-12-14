#!/usr/bin/env python3
"""More stage rows: the shortcut paths the large-session check had no timing for (added 2026-12-07).

Each row is timed by the app's own `debug.action_stages`, as the rows of action_stages.py are, and reports the same
stages (its own turn, the frames to its chrome, its content). TABLE names every row: its group, the action it runs, how
the action is sent and the `expect` kind that says its result showed. They run after the older rows, in the same bench
workspace, quiet and again while the mock chats stream.

No threshold was ever set for these rows. They carry the same target check as every row, but the lane keeps them out of
its `chrome_next_frame` verdict and its `misses` and reports them apart, under `new_rows`.

Every row undoes what it did and checks what it starts from against the app's own state (`debug.action_stages
{read: true}`): the window, the sidebar row or the group it acts on. A row whose setup failed runs no round and carries
`error` with the app's own words; a row that could not put the session back carries `error` too. A build from before
these rows has no `read`: there none of them is attempted and none is a row, and the lane says so in `new_rows.not_run`.

  sidebar      Cmd-B, an even number of rounds
  panes        a split made for the rows: focus left and right, Equalize Splits after a divider move; New Column and
               New Row, each closed again
  tabs         a terminal tab moved left and right in the strip; Close Other Tabs on two New Tab pages opened beside the
               bench tab; a browser tab opened, closed with Cmd-W and reopened
  workspace    a workspace made for the rows, never shown: moved up and down, pinned and unpinned, archived and restored
  fold         a group made for the rows from one new workspace and up to FOLD_ROWS - 1 of the session's own ungrouped
               workspaces, folded and unfolded with the fold shortcut's action, then ungrouped (the rows say how many
               rows the group held, and whether the workspaces were back where they were)
  palette      Shift-Cmd-P to the palette's first frame; Cmd-P (Go to Workspace) to its first frame, then one key of a
               filter to the rows ranked for it

Slow rows, only with `--stage-rows all`: full screen (enter and exit, each to the end of its transition) and a new
window with its close (New Window makes a space of its own; the row deletes it after).
"""

from __future__ import annotations

import time

import action_stages as stages

# How many rows the fold row's group holds when the session has that many ungrouped workspaces.
FOLD_ROWS = 200
# The slow rows' rounds, their own number: a full screen transition and a new window each take about a second.
SLOW_ROUNDS = 3
# Between an action and the one that undoes it: the daemon confirmed the first (an archive decides from confirmed state).
SETTLE = 0.6

# (row, group, the action, how it is sent, the `expect` kind)
TABLE = (
    ("toggle_sidebar", "sidebar", "toggleSidebar", "key Cmd-B", "sidebar"),
    ("focus_pane", "panes", "focusLeft, focusRight", "run", "pane_focus"),
    ("equalize_splits", "panes", "equalizeSplits", "run", "resized"),
    ("new_column", "panes", "newColumn", "run", "pane_added"),
    ("new_row", "panes", "newRow", "run", "pane_added"),
    ("reorder_tab", "tabs", "moveSurfaceLeft, moveSurfaceRight", "run", "tab_order"),
    ("close_other_tabs", "tabs", "closeOtherTabsInPane", "run on the bench tab", "tabs_closed"),
    ("reopen_closed_tab", "tabs", "reopenClosedBrowserPanel", "run", "tab_added"),
    ("move_workspace_up", "workspace", "moveWorkspaceUp", "run on the row's workspace", "row"),
    ("move_workspace_down", "workspace", "moveWorkspaceDown", "run on the row's workspace", "row"),
    ("pin_workspace", "workspace", "palette.toggleWorkspacePin pinned=true", "run on the row's workspace", "row"),
    ("unpin_workspace", "workspace", "palette.toggleWorkspacePin pinned=false", "run on the row's workspace", "row"),
    ("archive_workspace", "workspace", "workspace.toggleArchive", "run on the row's workspace", "row"),
    ("unarchive_workspace", "workspace", "workspace.toggleArchive", "run on the row's workspace", "row"),
    ("fold_group", "fold", "toggleFocusedWorkspaceGroupCollapsed", "run on the row's group", "group_fold"),
    ("unfold_group", "fold", "toggleFocusedWorkspaceGroupCollapsed", "run on the row's group", "group_fold"),
    ("command_palette_open", "palette", "commandPalette", "key Shift-Cmd-P", "palette"),
    ("go_to_workspace_open", "palette", "goToWorkspace", "key Cmd-P", "palette"),
    ("go_to_workspace_filter", "palette", "one key typed into the palette", "key b to the palette", "palette_query"),
    ("full_screen_enter", "full_screen", "toggleFullScreen", "run in the window", "full_screen"),
    ("full_screen_exit", "full_screen", "toggleFullScreen", "run in the window", "full_screen"),
    ("new_window", "windows", "newWindow", "run", "window_added"),
    ("close_window", "windows", "closeWindow", "run in the new window", "window_removed"),
)
SLOW_GROUPS = ("full_screen", "windows")
GROUPS = tuple(dict.fromkeys(group for _row, group, *_rest in TABLE))
NEW_ROWS = tuple(row for row, group, *_rest in TABLE if group not in SLOW_GROUPS)
SLOW_ROWS = tuple(row for row, group, *_rest in TABLE if group in SLOW_GROUPS)
WHICH = ("core", "default", "all")


def rows_of(group: str) -> tuple:
    """The rows of one group, in the order they run (pure)."""
    return tuple(row for row, its, *_rest in TABLE if its == group)


def wanted(which: str) -> tuple:
    """The groups `--stage-rows` asks for: none (`core`), all but the slow ones (`default`), every one (`all`) (pure)."""
    if which == "core":
        return ()
    return GROUPS if which == "all" else tuple(group for group in GROUPS if group not in SLOW_GROUPS)


def eligible(state: dict) -> bool:
    """Whether a workspace may join the fold row's group and leave it again as it was: the window lists its row, it is
    not archived and it is in no group (pure). `state` is the app's `read` of it."""
    return (isinstance(state, dict) and stages.number(state.get("row_position")) is not None
            and not state.get("row_archived") and not state.get("row_group"))


def new_window(before: list, now: list):
    """(index, window) of the one window in `now` that `before` did not hold, once it shows a space none of them did
    (New Window's own); None until then (pure). The index is the stage verb's `window`."""
    ids, spaces = {w.get("id") for w in before}, {w.get("space") for w in before}
    extra = [(index, w) for index, w in enumerate(now) if w.get("id") not in ids]
    if len(extra) == 1 and extra[0][1].get("space") and extra[0][1].get("space") not in spaces:
        return extra[0]
    return None


class Rows:
    """The groups on one arm, through its stage `Driver` (its `stage`, `row`, `row_once` and `rows`)."""

    def __init__(self, driver):
        self.d, self.arm, self.rounds = driver, driver.arm, driver.rounds

    def run(self, which: str = "default") -> str:
        """Every wanted group, in order. The answer is why none of them ran, when the app can not say what a row starts
        from (a build from before these rows, whose `debug.action_stages` has no `read`): nothing was attempted, so
        there is no row and no `error`, as for a lane the build has no verb for. "" otherwise."""
        groups = wanted(which)
        if not groups:
            return ""
        state = self.read()
        if state.get("read") is not True:
            why = f"this build's debug.action_stages has no `read`: {stages.said(state) or str(state)[:160]}"
            self.arm.say(f"stages {', '.join(groups)} rows: not run: {why}")
            return why
        for group in groups:
            began = time.monotonic()
            try:
                getattr(self, group)()
            except Exception as error:  # noqa: BLE001  the other groups still run; this one says what stopped it
                self.flag(rows_of(group), f"{type(error).__name__}: {error}")
            self.d.close_rows()
            seconds = round(time.monotonic() - began, 1)
            for row in rows_of(group):
                if row not in self.d.rows:  # the row before it never applied, so there was nothing for it to act on
                    self.d.rows[row] = stages.no_rounds("no round ran: the row it follows never applied")
                self.d.rows[row].update(group=group, group_s=seconds)
            self.arm.say(f"stages {group} rows: {seconds} s")
            self.arm.act("goToWorkspace", workspace=self.arm.bench_ws)
            time.sleep(0.5)
        return ""

    # ----- what every group uses

    def read(self, target: str | None = None) -> dict:
        """The app's own state, nothing run: the sidebar, the windows, the palette, the focused pane's tabs, and the
        row of `target` (a workspace or a group)."""
        params = {"read": True}
        if target:
            params["target"] = target
        return self.arm.call("debug.action_stages", params, timeout=30)

    def skip(self, names, error: str):
        """No round of `names` runs: each row says why."""
        for name in names:
            self.d.rows[name] = stages.no_rounds(error)
        self.arm.say(f"stages {', '.join(names)}: no round ran: {error}")

    def flag(self, names, error: str):
        """The rows `names` did not leave the session as found, or were cut short: each carries `error` (its first)."""
        self.d.close_rows()
        for name in names:
            row = self.d.rows.get(name)
            if row is None:
                self.d.rows[name] = stages.no_rounds(error)
            elif not row.get("error"):
                row["error"] = str(error)[:240]
        self.arm.say(f"stages {', '.join(names)}: ERROR {error}")

    def pair(self, forth: str, back: str, rounds: int, go, come, settle: float = 0.0):
        """`go()` and then, only when it applied, `come()`, `rounds` times: a row and the row of the action that undoes
        it. Why the way back failed (the session is then not as found), else None."""
        misses = 0
        for _ in range(rounds):
            went = self.d.row_once(forth, go)
            if not stages.applied(went):
                misses += 1
                if misses >= stages.MAX_MISSES:
                    break
                continue
            time.sleep(settle)
            came = self.d.row_once(back, come)
            if not stages.applied(came):
                return f"{back}: {stages.said(came) or 'did not apply'}"
            time.sleep(settle)
        return None

    def close_tabs(self, keep) -> list:
        """Closes each tab of the focused pane that `keep` does not hold, by its id. The refusals, in the app's words."""
        refused = []
        for tab in self.read().get("tabs") or []:
            if tab not in keep:
                reply = self.arm.act("closeTab", target=f"tab:{tab}", focus=False)
                if stages.said(reply):
                    refused.append(f"closeTab tab:{tab}: {stages.said(reply)}")
        return refused

    def scratch(self):
        """A workspace of the row's own, at the bottom of the sidebar and never shown: (ref, target, None) once the
        window's sidebar lists it, else (None, None, why)."""
        made = self.arm.act("workspace.newAtBottom", focus=False)
        ref = next((str(item) for item in made.get("created") or [] if str(item).startswith("ws_")), None)
        if not ref:
            return None, None, f"workspace.newAtBottom: {stages.said(made) or 'named no workspace: ' + str(made)[:120]}"
        target = f"workspace:{ref}"
        for _ in range(20):
            if stages.number(self.read(target).get("row_position")) is not None:
                return ref, target, None
            time.sleep(0.25)
        self.arm.act("closeWorkspace", target=target, focus=False, confirm=True)
        return None, None, f"the window's sidebar never listed the workspace this row made ({ref})"

    def drop(self, ref: str, names):
        closed = self.arm.act("closeWorkspace", target=f"workspace:{ref}", focus=False, confirm=True)
        if stages.said(closed):
            self.flag(names, f"the workspace this row made was not closed ({ref}): {stages.said(closed)}")

    # ----- the groups

    def sidebar(self):
        d = self.d
        shown = lambda state: (state.get("sidebar_hidden"), state.get("rail_open"))  # noqa: E731
        before = shown(self.read())
        d.row("toggle_sidebar", lambda: d.stage("toggle_sidebar", "sidebar", key=("b", "command"), content="none", focus=False),
              rounds=self.rounds + self.rounds % 2)
        if shown(self.read()) != before:  # a row cut short left it toggled
            self.arm.act("toggleSidebar")
            time.sleep(0.5)
            if shown(self.read()) != before:
                self.flag(("toggle_sidebar",), "the sidebar was not left as it was found")

    def panes(self):
        d, arm, act = self.d, self.arm, self.arm.act
        before, home = d.panes(), (arm.topo().get("focus") or {}).get("pane")
        made = act("splitRight")
        time.sleep(1)
        now = d.panes()
        if stages.said(made) or before is None or now is None or len(now) != len(before) + 1 or not home:
            held = f"the bench workspace held {before} before it and {now} after, the focused pane was {home}"
            self.skip(("focus_pane", "equalize_splits"), f"splitRight: {stages.said(made) or held}")
        else:
            # From the pane the keyboard is in: the first move is toward the other one.
            first = "focusRight" if (arm.topo().get("focus") or {}).get("pane") == home else "focusLeft"
            second = "focusLeft" if first == "focusRight" else "focusRight"
            turn = iter([first, second] * self.rounds)
            d.row("focus_pane", lambda: d.stage("focus_pane", "pane_focus", run=next(turn)), rounds=self.rounds * 2)
            act("pane.focus", target=f"pane:{home}")  # the left pane: its divider moves right, then Equalize puts it back
            time.sleep(0.3)
            d.row("equalize_splits", lambda: d.stage("equalize_splits", "resized", run="equalizeSplits", content="none", focus=False),
                  before=lambda: act("resizePaneRight"), at_frame=True)
        left = d.close_panes_since(before)
        if left:
            self.flag(("focus_pane", "equalize_splits"), f"the split these rows made was not closed: {left[0]}")
        for name, action in (("new_column", "newColumn"), ("new_row", "newRow")):
            d.row(name, lambda name=name, action=action: d.stage(name, "pane_added", run=action),
                  after=lambda: d.close_panes_since(before))
            left = d.close_panes_since(before)
            if left:
                self.flag((name,), f"the pane this row made was not closed: {left[0]}")

    def tabs(self):
        d, arm, act = self.d, self.arm, self.arm.act
        start = self.read()
        home, kept = start.get("tab"), list(start.get("tabs") or [])
        if not home or home not in kept:
            return self.skip(rows_of("tabs"), f"the focused pane shows no tab of its strip (tab {home}, {len(kept)} tabs)")

        def beside(made, action):
            """The one tab `action` just made, when the pane shows it; else why not."""
            state = self.read()
            new, shown = [tab for tab in state.get("tabs") or [] if tab not in kept], state.get("tab")
            if stages.said(made) or len(new) != 1 or shown != new[0]:
                return None, f"{action}: {stages.said(made) or f'the pane then held {len(new)} new tabs and showed {shown}'}"
            return new[0], None

        # A terminal tab at the end of the strip, moved left and right.
        made = act("newSurface")
        time.sleep(1)
        _tab, error = beside(made, "newSurface")
        if error:
            self.skip(("reorder_tab",), error)
        else:
            turn = iter(["moveSurfaceLeft", "moveSurfaceRight"] * self.rounds)
            d.row("reorder_tab", lambda: d.stage("reorder_tab", "tab_order", run=next(turn), content="none", focus=False),
                  rounds=self.rounds * 2)
        left = self.close_tabs(kept)
        if left:
            self.flag(("reorder_tab",), f"the tab this row made was not closed: {left[0]}")
        time.sleep(0.5)

        # Close Other Tabs: only when the bench tab is alone, else it would close tabs the session had.
        if kept != [home]:
            self.skip(("close_other_tabs",), f"the bench pane holds {len(kept)} tabs of its own: Close Other Tabs would close them")
        else:
            def crowd():
                for _ in range(2):
                    d.stage("close_other_tabs_setup", "tab", key=("t", "command"), focus=False)
                    time.sleep(0.3)
                act("tab.focus", target=f"tab:{home}")

            def close():
                state = self.read()
                if state.get("tab") != home or len(state.get("tabs") or []) < 2:
                    return {"error": f"the pane shows {state.get('tab')} among {len(state.get('tabs') or [])} tabs, not the bench tab beside others"}
                return d.stage("close_other_tabs", "tabs_closed", run="closeOtherTabsInPane", target=f"tab:{home}", content="none", focus=False)
            d.row("close_other_tabs", close, before=crowd, after=lambda: self.close_tabs(kept))
            left = self.close_tabs(kept)
            if left:
                self.flag(("close_other_tabs",), f"the tabs this row opened were not all closed: {left[0]}")

        # Reopen Closed Tab: a browser tab closed as a person closes it (Cmd-W), so the app has one to reopen.
        misses, error = 0, None
        for _ in range(self.rounds):
            opened = act("openBrowser", url=arm.pages.url())
            time.sleep(1)
            _tab, error = beside(opened, "openBrowser")
            if error:
                break
            closed = d.stage("reopen_closed_tab_setup", "tab_removed", key=("w", "command"), focus=False)
            if not stages.applied(closed):
                error = f"Cmd-W on the browser tab: {stages.said(closed) or 'did not apply'}"
                break
            time.sleep(SETTLE)
            reply = d.row_once("reopen_closed_tab", lambda: d.stage("reopen_closed_tab", "tab_added", run="reopenClosedBrowserPanel"))
            time.sleep(0.5)
            self.close_tabs(kept)
            if not stages.applied(reply):
                misses += 1
                if misses >= stages.MAX_MISSES:
                    break
        left = self.close_tabs(kept)
        if error or left:
            self.flag(("reopen_closed_tab",), error or f"the tab this row reopened was not closed: {left[0]}")

    def workspace(self):
        d, names = self.d, rows_of("workspace")
        ref, target, error = self.scratch()
        if error:
            return self.skip(names, error)
        run = lambda row, action, **args: (lambda: d.stage(row, "row", run=action, target=target, content="none", focus=False, **args))  # noqa: E731
        pairs = (("move_workspace_up", "move_workspace_down", "moveWorkspaceUp", "moveWorkspaceDown", {}, {}),
                 ("pin_workspace", "unpin_workspace", "palette.toggleWorkspacePin", "palette.toggleWorkspacePin", {"pinned": True}, {"pinned": False}),
                 ("archive_workspace", "unarchive_workspace", "workspace.toggleArchive", "workspace.toggleArchive", {}, {}))
        lost = None
        try:
            for forth, back, go, come, with_go, with_come in pairs:
                if lost:
                    self.skip((forth, back), f"not run: {lost}")
                    continue
                lost = self.pair(forth, back, self.rounds, run(forth, go, **with_go), run(back, come, **with_come), settle=SETTLE)
                if lost:
                    self.flag((forth, back), lost)
        finally:
            self.drop(ref, names)

    def fold(self):
        d, arm, act, names = self.d, self.arm, self.arm.act, rows_of("fold")
        ref, target, error = self.scratch()
        if error:
            return self.skip(names, error)
        listed = lambda: {str(group.get("id")) for group in arm.topo().get("workspace_groups") or []}  # noqa: E731
        group, taken = None, []
        try:
            known = listed()
            made = act("newWorkspaceGroup", target=target, focus=False, name="bench fold")
            time.sleep(0.5)
            new = sorted(listed() - known)
            if stages.said(made) or len(new) != 1:
                return self.skip(names, f"newWorkspaceGroup: {stages.said(made) or f'the app then listed {len(new)} new groups'}")
            group = new[0]
            aim = f"workspace-group:{group}"
            taken = self.fill(group, ref)
            time.sleep(1)
            state = self.read(aim)
            rows = stages.number(state.get("group_rows"))
            if state.get("group_folded") is not False or not rows or rows < 2:
                return self.skip(names, f"the window's sidebar shows the group with {state.get('group_rows')} rows, folded {state.get('group_folded')}: "
                                        f"{len(taken)} workspaces were moved into it")
            toggle = lambda row: (lambda: d.stage(row, "group_fold", run="toggleFocusedWorkspaceGroupCollapsed", target=aim, content="none", focus=False))  # noqa: E731
            lost = self.pair("fold_group", "unfold_group", self.rounds, toggle("fold_group"), toggle("unfold_group"), settle=SETTLE)
            d.close_rows()
            used = (f"a group made for these rows: one new workspace and {len(taken)} of the session's own ungrouped workspaces "
                    f"({FOLD_ROWS} rows asked for); ungrouped after")
            for name in names:
                if isinstance(d.rows.get(name), dict):
                    d.rows[name].update(group_rows=int(rows), made_from=used)
            if lost:
                self.flag(names, lost)
        finally:
            if group:
                gone = act("workspaceGroup.ungroup", target=f"workspace-group:{group}", focus=False)
                time.sleep(0.5)
                if stages.said(gone) or group in listed():
                    self.flag(names, f"the group these rows made was not ungrouped ({group}): {stages.said(gone) or 'the app still lists it'}")
                back = all(self.read(f"workspace:{member}").get("row_position") == at for member, at in (taken[:1] + taken[-1:]))
                for name in names:
                    if isinstance(d.rows.get(name), dict):
                        d.rows[name]["rows_back_in_place"] = back
            self.drop(ref, names)

    def fill(self, group: str, ref: str) -> list:
        """Moves up to FOLD_ROWS - 1 of the session's own workspaces into `group`, the last it made first looked at:
        only one the window lists, not archived and in no group, so the ungroup after leaves each as it was.
        [(workspace, its row position before)] of those moved, in the order the session made them."""
        arm = self.arm
        own = [item for item in getattr(arm, "created", []) if item not in (arm.bench_ws, arm.far_ws, ref)]
        found = []
        for member in reversed(own[-3 * FOLD_ROWS:]):
            if len(found) >= FOLD_ROWS - 1:
                break
            state = self.read(f"workspace:{member}")
            if eligible(state):
                found.append((member, state.get("row_position")))
        taken, refused = [], 0
        for member, at in reversed(found):
            moved = arm.act("moveWorkspaceToGroup", target=f"workspace:{member}", focus=False, group=group)
            if stages.said(moved):
                refused += 1
                if refused >= 5:
                    break
                continue
            taken.append((member, at))
        return taken

    def shut(self) -> bool:
        """Escape to the palette until it is closed (a filter may take one Escape of its own). Whether it is closed."""
        for _ in range(4):
            if not self.read().get("palette_open"):
                return True
            self.arm.call("debug.key", {"key": "escape", "target": "palette"}, timeout=20)
            time.sleep(0.3)
        return not self.read().get("palette_open")

    def palette(self):
        d, names = self.d, rows_of("palette")
        if not self.shut():
            return self.skip(names, "the palette was open before the rows and Escape did not close it")
        opens = (("command_palette_open", ("p", "command", "shift"), False), ("go_to_workspace_open", ("p", "command"), True))
        for name, key, typed in opens:
            misses = 0
            for _ in range(self.rounds):
                opened = d.row_once(name, lambda name=name, key=key: d.stage(name, "palette", key=key, content="none", focus=False))
                if stages.applied(opened) and typed:
                    d.row_once("go_to_workspace_filter", lambda: d.stage("go_to_workspace_filter", "palette_query", key=("b",),
                                                                         key_target="palette", content="palette", focus=False))
                if not self.shut():
                    return self.flag(names, f"after {name} the palette stayed open: Escape did not close it")
                if not stages.applied(opened):
                    misses += 1
                    if misses >= stages.MAX_MISSES:
                        break

    def full_screen(self):
        d, names = self.d, rows_of("full_screen")
        state = self.read()
        if state.get("full_screen") or state.get("in_transition"):
            return self.skip(names, "the window is in full screen, or on its way there, before the rows")
        toggle = lambda row: (lambda: d.stage(row, "full_screen", run="toggleFullScreen", in_window=0, content="transition", focus=False))  # noqa: E731
        lost = self.pair("full_screen_enter", "full_screen_exit", SLOW_ROUNDS, toggle("full_screen_enter"), toggle("full_screen_exit"), settle=1.0)
        time.sleep(1.0)
        if self.read().get("full_screen"):  # an exit that did not apply: once more, not as a row
            d.stage("full_screen_restore", "full_screen", run="toggleFullScreen", in_window=0, content="transition", focus=False)
            time.sleep(1.0)
            if self.read().get("full_screen"):
                lost = lost or "the window was left in full screen"
        if lost:
            self.flag(names, lost)

    def windows(self):
        d, names = self.d, rows_of("windows")
        before = self.read().get("windows") or []
        if len(before) != 1:
            return self.skip(names, f"{len(before)} main windows are open before the rows, not one")
        misses, lost = 0, None
        for _ in range(SLOW_ROUNDS):
            opened = d.row_once("new_window", lambda: d.stage("new_window", "window_added", run="newWindow", content="none", focus=False))
            found, now = None, before
            for _ in range(24):  # the window enters its own space once the daemon made it
                now = self.read().get("windows") or []
                found = new_window(before, now)
                if found or (not stages.applied(opened) and len(now) == len(before)):
                    break
                time.sleep(0.25)
            if not found:
                if len(now) != len(before):
                    lost = f"after New Window the app lists {len(now)} windows and none new in a space of its own"
                    break
                misses += 1
                if misses >= stages.MAX_MISSES:
                    break
                continue
            index, window = found
            time.sleep(1.0)  # its first workspace is made
            closed = d.row_once("close_window", lambda: d.stage("close_window", "window_removed", run="closeWindow", in_window=index,
                                                                 content="none", focus=False))
            if not stages.applied(closed):
                lost = f"close_window: {stages.said(closed) or 'did not apply'} (the window {window.get('id')} and its space are left)"
                break
            time.sleep(0.5)
            gone = self.arm.act("space.delete", target=f"room:{window.get('space')}", focus=False, confirm=True)
            if stages.said(gone):
                lost = f"space.delete room:{window.get('space')}: {stages.said(gone)}"
                break
            time.sleep(0.5)
        if lost:
            self.flag(names, lost)
