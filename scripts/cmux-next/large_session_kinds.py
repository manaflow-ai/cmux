#!/usr/bin/env python3
"""The large-session check's other kinds of tab, page and structure, and the seed's mix of them.

large-session-bench.py makes a row per `new.<kind>.tab` the app lists. This file drives what has no such action, each
through the app's own control socket (`action.run`, `snapshot.get`, `debug.sidebar_rows`), never system input:

  pages       Settings, a Markdown file, a diff of a small git repository, a file in the file viewer, the Files page
  tabs        a pinned tab, a tab group
  panes       a zoomed pane, a docked column, a second screen
  windows     a second window
  sidebar     a workspace group (made, a workspace moved in and out, ungrouped), a pinned workspace, an archived one
  extension   a pane extension made here with `cmux ext new` (no network), loaded once
  not run     kinds that need an account (cloud and remote machine tabs, a Chief group chat), each with its reason

`run(arm, ids, out, rounds)` adds a create, a switch (where the kind has one) and a close or undo row per kind to
`out["rows"]`, each measured by `arm.one_action`, and checks the session is as it was (`arm.shape()`, and the bench
workspace's own detail: screens, panes, tabs, pinned tabs, tab groups, zoom, docks). A kind that could not be made goes
to `out["not_created"]` with the app's own refusal. Nothing here trusts an action id or an argument name: both are read
from `action.list` at run time, and an action that no longer lists a needed argument is a "not created" row.

`combos(arm)` gives the bursts the kinds that are cheap and safe to repeat; each leaves the session as it found it.

`seed_mix(arm)` gives a spread of the seeded workspaces a second tab or pane of another kind, pins and archives a few
and puts some in sidebar groups, all aimed by target so nothing has to be on screen, and reads back what it made.

The files the pages open are written into the run's --out folder (the git repository too: `git init` there).
`python3 large_session_kinds.py --self-test` checks the pure parts with no app.
"""

from __future__ import annotations

import glob, json, math, os, subprocess, sys, threading, time

# The seed's mix: shares of the seeded workspaces, and their caps.
MIX_BROWSER_SHARE, MIX_BROWSER_MAX = 0.02, 40
MIX_DOC_SHARE, MIX_DOC_MAX = 0.02, 40
MIX_SPLIT_SHARE, MIX_SPLIT_MAX = 0.01, 12  # each split starts a terminal: a small number, whatever the session's size
MIX_FEW_MAX = 5  # pinned workspaces, and archived ones
MIX_GROUPS_MAX, MIX_GROUPED_SHARE, MIX_GROUPED_MAX = 6, 0.08, 120
MIX_SECONDS = 90.0  # the mix's calls stop here; what was not sent is reported
MIX_THREADS = 6
# A host allows `kern.tty.ptmx_max` terminals (511 by default): the mix starts none when fewer than this many are free.
PTY_RESERVE = 150
MIX_ORDER = ("browser", "markdown", "diff", "split", "pinned", "archived", "grouped")
ON_SCREEN = ("markdown", "diff", "split")  # sent one at a time: the app may want their workspace shown first

NOT_RUN = {
    "cloud and remote machine tabs": "need a signed-in account and a machine to reach: this run has neither",
    "home.createGroup (a Chief group chat)": "its members are the account's Chief agents, which answer through a model: "
                                             "no account in this run",
}


# ---------------------------------------------------------------- pure parts

def fold(name) -> str:
    """A kind or argument name with case, `-` and `_` dropped, as the app compares them (pure)."""
    return "".join(ch for ch in str(name).lower() if ch not in "-_")


def why(reply) -> str:
    """The app's own refusal text of a reply, "" when it has none (pure)."""
    error = reply.get("error") if isinstance(reply, dict) else None
    if not error:
        return ""
    if isinstance(error, dict):
        code, message = error.get("code"), error.get("message") or json.dumps(error)[:200]
        return (f"{code}: {message}" if code else str(message))[:300]
    return str(error)[:300]


def catalog(entries) -> dict:
    """{action id: {"args": [names], "required": [names], "targets": [kinds]}} of `action.list`'s entries (pure)."""
    out: dict = {}
    for entry in entries or []:
        if not isinstance(entry, dict) or not entry.get("id"):
            continue
        arguments = [a for a in entry.get("arguments") or [] if isinstance(a, dict) and a.get("name")]
        out[str(entry["id"])] = {"args": [str(a["name"]) for a in arguments],
                                 "required": [str(a["name"]) for a in arguments if a.get("required")],
                                 "targets": [str(t) for t in entry.get("targets") or []],
                                 "title": str(entry.get("title") or "")}
    return out


def fit(cat: dict, action: str, args: dict, ids: dict, need=()) -> dict:
    """How to send `action`: {"args", "target"} with only the arguments it lists and a target of the first kind it takes
    that `ids` has, or {"error"} when it is not listed or no longer lists an argument in `need` (pure)."""
    info = cat.get(action)
    if info is None:
        return {"error": f"{action} is not in action.list"}
    missing = [name for name in need if name not in info["args"]]
    if missing:
        return {"error": f"{action} lists no argument {', '.join(missing)} (it lists: {', '.join(info['args']) or 'none'})"}
    target = None
    for kind in info["targets"]:
        value = next((v for k, v in (ids or {}).items() if fold(k) == fold(kind) and v), None)
        if value:
            target = f"{kind}:{value}"
            break
    return {"args": {k: v for k, v in args.items() if k in info["args"]}, "target": target,
            "dropped": sorted(k for k in args if k not in info["args"])}


def panes_of(workspace: dict) -> list:
    return [p for screen in workspace.get("screens") or [] for p in screen.get("panes") or []]


def workspace_view(topology: dict, ref: str) -> dict:
    """One workspace of `snapshot.get`'s topology, flat: its screens, panes and tabs ({} when it is not there) (pure)."""
    ws = next((w for w in topology.get("workspaces") or [] if w.get("id") == ref), None)
    if ws is None:
        return {}
    screens = ws.get("screens") or []
    return {"id": ws.get("id"), "key": ws.get("key"), "handle": ws.get("handle"), "group": ws.get("group"),
            "screens": [s.get("id") for s in screens], "zoomed": [s.get("zoomed_pane") for s in screens if s.get("zoomed_pane")],
            "panes": [{"id": p.get("id"), "selected_tab": p.get("selected_tab"), "dock": p.get("dock"),
                       "tab_groups": [g.get("id") for g in p.get("tab_groups") or []],
                       "tabs": [dict(t, pane=p.get("id")) for t in p.get("tabs") or []]} for p in panes_of(ws)]}


def tabs_of(view: dict) -> list:
    return [t for p in view.get("panes") or [] for t in p["tabs"]]


def detail(topology: dict, ref: str) -> dict:
    """What a kind must leave as it found it, beyond `Arm.shape()`: the windows, the sidebar groups and the bench
    workspace's screens, panes, tabs, pinned tabs, tab groups, zoom and docks (pure)."""
    view = workspace_view(topology, ref)
    tabs = tabs_of(view)
    return {"workspaces": len(topology.get("workspaces") or []), "windows": len(topology.get("windows") or []),
            "groups": len(topology.get("workspace_groups") or []), "group": view.get("group"),
            "screens": len(view.get("screens") or []), "panes": len(view.get("panes") or []), "tabs": len(tabs),
            "pinned_tabs": sum(1 for t in tabs if t.get("pinned")), "tab_groups": sum(len(p["tab_groups"]) for p in view.get("panes") or []),
            "zoomed": len(view.get("zoomed") or []), "docked": sum(1 for p in view.get("panes") or [] if p.get("dock"))}


def sig(tab: dict) -> dict:
    """What kind of tab this is, as the topology says it (pure)."""
    return {"kind": tab.get("kind"), "page": tab.get("page"), "title": str(tab.get("title") or "")[:60],
            "url": str(tab.get("url") or "")[:100] or None}


def census(topology: dict) -> dict:
    """The session's mix, counted: tabs by kind and page, and the workspaces with more than one tab or pane (pure)."""
    kinds: dict = {}
    many_tabs = many_panes = grouped = pinned_tabs = 0
    for ws in topology.get("workspaces") or []:
        panes = panes_of(ws)
        tabs = [t for p in panes for t in p.get("tabs") or []]
        many_tabs += len(tabs) > 1
        many_panes += len(panes) > 1
        grouped += bool(ws.get("group"))
        for tab in tabs:
            name = str(tab.get("kind")) + (":" + str(tab.get("page")) if tab.get("page") else "")
            kinds[name] = kinds.get(name, 0) + 1
            pinned_tabs += bool(tab.get("pinned"))
    return {"workspaces": len(topology.get("workspaces") or []), "tabs_by_kind": dict(sorted(kinds.items())),
            "workspaces_with_more_tabs": many_tabs, "workspaces_with_more_panes": many_panes,
            "workspaces_in_a_group": grouped, "sidebar_groups": len(topology.get("workspace_groups") or []),
            "pinned_tabs": pinned_tabs, "windows": len(topology.get("windows") or [])}


def names_of(workspace: dict) -> list:
    """Every id a workspace answers to in the topology: the sidebar's row key holds one of them (pure)."""
    return [str(workspace[k]) for k in ("key", "id", "handle") if len(str(workspace.get(k) or "")) >= 8]


def row_of(rows: list, names: list):
    """The sidebar row (`debug.sidebar_rows`) of the workspace with `names`: its key is the list's own description of
    the row, which holds the workspace's key, so a name inside the key is the match (pure)."""
    for fits in (lambda key, name: key == name, lambda key, name: key.endswith((name, name + ")", name + '")')),
                 lambda key, name: name in key):
        for name in names:
            found = [r for r in rows if fits(str(r.get("key") or ""), name)]
            if len(found) == 1:
                return found[0]
    return None


def clamp(value, low, high):
    return max(low, min(high, value))


def mix_plan(workspaces: int, pty_room: int | None) -> dict:
    """How many workspaces of a session of `workspaces` get each part of the mix (pure). `pty_room`: the terminals the
    host can still start (None: unknown, taken as enough)."""
    n = max(0, int(workspaces))
    if n < 4:
        return {name: 0 for name in MIX_ORDER + ("groups",)}
    docs = clamp(round(n * MIX_DOC_SHARE), 1, MIX_DOC_MAX)
    groups = clamp(n // 10, 1, MIX_GROUPS_MAX)
    room = MIX_SPLIT_MAX if pty_room is None else max(0, pty_room - PTY_RESERVE)
    return {"browser": clamp(round(n * MIX_BROWSER_SHARE), 1, MIX_BROWSER_MAX), "markdown": (docs + 1) // 2, "diff": docs // 2,
            "split": min(clamp(round(n * MIX_SPLIT_SHARE), 1, MIX_SPLIT_MAX), room),
            "pinned": clamp(n // 300, 1, MIX_FEW_MAX), "archived": clamp(n // 300, 1, MIX_FEW_MAX),
            "grouped": clamp(round(n * MIX_GROUPED_SHARE), 2 * groups, MIX_GROUPED_MAX) // groups * groups, "groups": groups}


def spread(count: int, wanted: dict, avoid=()) -> dict:
    """{name: [indexes]}: `wanted[name]` distinct indexes of range(count) per name, every name spread over the whole
    range and none in `avoid`; the last names get fewer when there are not enough (pure)."""
    free = [i for i in range(count) if i not in set(avoid)]
    marks = sorted(((k + 0.5) / wanted[name], order, name) for order, name in enumerate(wanted) for k in range(max(0, wanted[name])))
    while len(marks) > len(free):  # too few workspaces: the last names lose theirs first
        last = max(range(len(marks)), key=lambda i: (marks[i][1], marks[i][0]))
        marks.pop(last)
    out: dict = {name: [] for name in wanted}
    for slot, (_, _, name) in enumerate(marks):
        out[name].append(free[int(slot * len(free) / len(marks))])
    return out


def interleave(lists: list) -> list:
    """The lists' items in turn, one of each, so a time limit cuts every list equally (pure)."""
    out = []
    for row in range(max((len(items) for items in lists), default=0)):
        out.extend(items[row] for items in lists if row < len(items))
    return out


# ---------------------------------------------------------------- the app

def pty_room():
    """(free, limit, in use) of the host's terminals, from `kern.tty.ptmx_max` and /dev/ttys*; (None, None, None)
    when the host does not say."""
    try:
        limit = int(subprocess.run(["/usr/sbin/sysctl", "-n", "kern.tty.ptmx_max"], capture_output=True, text=True,
                                   timeout=10, check=False).stdout.strip())
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return None, None, None
    used = len(glob.glob("/dev/ttys[0-9]*"))
    return max(0, limit - used), limit, used


class Session:
    """The arm's app, with the catalog it listed: every call here is one of the app's own verbs."""

    def __init__(self, arm, entries=None):
        self.arm = arm
        if entries is None:
            listed = arm.call("action.list", timeout=60)
            entries = listed.get("actions") or listed.get("result") or []
        self.cat = catalog(entries)
        self.learned: dict = {}
        self._files = None

    def topo(self) -> dict:
        snap = self.arm.call("snapshot.get", timeout=180)
        topology = snap.get("topology") or snap
        return topology if isinstance(topology, dict) else {}

    def bench(self):
        topology = self.topo()
        return workspace_view(topology, self.arm.bench_ws), topology

    def run(self, action, ids=None, focus=True, need=(), **args) -> dict:
        """`action` with the arguments it lists and a target among `ids`; a refusal is {"error": the app's text}."""
        how = fit(self.cat, action, args, ids or {}, need)
        if how.get("error"):
            return how
        reply = self.arm.act(action, target=how["target"], focus=focus, **how["args"])
        return {"error": why(reply)} if why(reply) else reply

    def first(self, *actions):
        return next((a for a in actions if a in self.cat), None)

    def files(self) -> dict:
        """The small files the pages open, in the run's --out: a Markdown file, a source file, and a git repository
        with one commit and one change after it. {"markdown", "source", "repo", "repo_error"}."""
        if self._files is not None:
            return self._files
        root = os.path.join(os.path.abspath(self.arm.out), "kinds-files")
        repo = os.path.join(root, "repo")
        os.makedirs(repo, exist_ok=True)
        out = {"markdown": os.path.join(root, "notes.md"), "source": os.path.join(root, "sample.py"), "folder": root}
        with open(out["markdown"], "w") as handle:
            handle.write("# Bench notes\n\nA small file for the Markdown page.\n\n" + "".join(f"- item {i}\n" for i in range(40))
                         + "\n| a | b |\n| --- | --- |\n| 1 | 2 |\n\n```sh\necho bench\n```\n")
        with open(out["source"], "w") as handle:
            handle.write('"""A small file for the file viewer."""\n\n' + "".join(f"def f{i}():\n    return {i}\n\n\n" for i in range(30)))
        env = dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1", GIT_TERMINAL_PROMPT="0")
        git = ["git", "-C", repo, "-c", "user.name=bench", "-c", "user.email=bench@localhost", "-c", "commit.gpgsign=false"]
        try:
            if not os.path.isdir(os.path.join(repo, ".git")):
                with open(os.path.join(repo, "a.txt"), "w") as handle:
                    handle.write("".join(f"line {i}\n" for i in range(60)))
                for step in (["init", "-q"], ["add", "-A"], ["commit", "-q", "-m", "first"]):
                    done = subprocess.run(git + step, capture_output=True, text=True, timeout=60, env=env, check=False)
                    if done.returncode != 0:
                        raise OSError(f"git {step[0]}: {(done.stderr or done.stdout).strip()[:200]}")
            with open(os.path.join(repo, "a.txt"), "w") as handle:
                handle.write("".join(f"line {i}{' changed' if i % 7 == 0 else ''}\n" for i in range(64)))
            with open(os.path.join(repo, "b.txt"), "w") as handle:
                handle.write("a new file\n")
            out["repo"] = repo
        except (OSError, subprocess.TimeoutExpired) as error:
            out["repo"], out["repo_error"] = None, f"no git repository could be made in --out: {str(error)[:200]}"
        self._files = out
        return out

    def close_tab(self, tab: str):
        """Closes one tab: by target, else (a tab the target resolver does not list) selected and closed as the focused
        tab. (reply, "target" | "focused" | "gone" | "none")."""
        first = self.run("closeTab", ids={"tab": tab}, focus=False)
        if not first.get("error"):
            return first, "target"
        for _ in range(12):
            view, topology = self.bench()
            pane = next((p for p in view.get("panes") or [] if any(t.get("id") == tab for t in p["tabs"])), None)
            if pane is None:
                return {}, "gone"
            here = next(t for t in pane["tabs"] if t.get("id") == tab)
            focused = len(view["panes"]) == 1 or (topology.get("focus") or {}).get("pane") == pane["id"]
            if focused and (pane.get("selected_tab") == tab or here.get("selected") is True):
                reply = self.arm.act("closeTab")
                return ({"error": why(reply)} if why(reply) else reply), "focused"
            self.arm.act("nextSurface")
        return {"error": f"closeTab took no tab:{tab} ({first['error']}) and the tab could not be selected"}, "none"

    def sidebar(self):
        """(rows, layout items, error) of the sidebar's own report (`debug.sidebar_rows`), every window's."""
        report = self.arm.call("debug.sidebar_rows", timeout=120)
        windows = [w for w in report.get("windows") or [] if isinstance(w, dict)]
        rows = [r for w in windows for r in w.get("rows") or [] if isinstance(r, dict)]
        items = [i for w in windows for i in w.get("items") or [] if isinstance(i, dict)]
        return rows, items, why(report) or None

    def sidebar_row(self, names: list):
        """The sidebar's own row of a workspace, and the layout items that name it."""
        rows, items, error = self.sidebar()
        row = row_of(rows, names)
        item = (row or {}).get("item")
        named = [i for i in items if any(n in str(i.get("ref") or "") for n in names) or (item and item in (i.get("id"), i.get("ref")))]
        return row, named, {"rows": len(rows), "items": len(items), "error": error}

    def names(self, ref: str) -> list:
        return names_of(next((w for w in self.topo().get("workspaces") or [] if w.get("id") == ref), {})) or [ref]

    def group_of(self, ref: str):
        """The sidebar group a workspace sits in: the topology's when it says one, else its sidebar row's."""
        ws = next((w for w in self.topo().get("workspaces") or [] if w.get("id") == ref), {})
        if ws.get("group"):
            return ws["group"]
        row = row_of(self.sidebar()[0], names_of(ws) or [ref])
        return (row or {}).get("group")


# ---------------------------------------------------------------- the kinds

def settle(seconds=0.6):
    time.sleep(seconds)


def checked(session: Session, row: dict, shape0, detail0):
    """The row's verdict: the session's shape and the bench workspace's detail are as before the kind."""
    settle(1.0)
    shape1, detail1 = session.arm.shape(), detail(session.topo(), session.arm.bench_ws)
    row["correct"] = shape1 == shape0 and detail1 == detail0
    if not row["correct"]:
        row["shape"] = {"before": shape0, "after": shape1}
        row["detail"] = {"before": detail0, "after": detail1}
    return row


def page_kind(session: Session, out: dict, kind: str, tries: list, rounds: int):
    """A page that opens as a tab: opened `rounds` times, switched to, closed. `tries`: (action, args, needed argument
    names, focus), the first that makes a tab is the row."""
    arm, last = session.arm, None
    for action, args, need, focus in tries:
        if action not in session.cat:
            last = last or f"{action} is not in action.list"
            continue
        shape0 = arm.shape()
        view0, topology0 = session.bench()
        detail0 = detail(topology0, arm.bench_ws)
        known, known_panes = {t.get("id") for t in tabs_of(view0)}, {p["id"] for p in view0.get("panes") or []}
        replies: list = []

        def create(_i, action=action, args=args, need=need, focus=focus):
            reply = session.run(action, focus=focus, need=need, **args)
            replies.append(reply)
            return reply
        row = {"action": action, "focus": focus, "create": arm.one_action(f"kind {kind} create", create, rounds)}
        view1, topology1 = session.bench()
        new = [t for t in tabs_of(view1) if t.get("id") not in known]
        if not new:
            windows = len(topology1.get("windows") or []) - len(topology0.get("windows") or [])
            last = row["create"].get("error") or (f"{action} ran {rounds} times and no new tab showed in the bench workspace"
                                                  + (f" ({windows} more windows)" if windows else ""))
            continue
        pane_of = {p["id"]: p for p in view1["panes"]}
        row["tabs_made"], row["made"] = len(new), [sig(t) for t in new[:2]]
        row["reply_created"] = [str(c) for c in (replies[0].get("created") or [])][:4] if replies else []
        row["opens_selected"] = pane_of[new[-1]["pane"]].get("selected_tab") == new[-1]["id"] or new[-1].get("selected") is True
        row["opens_in_new_pane"] = new[-1]["pane"] not in known_panes
        row["switch"] = arm.one_action(f"kind {kind} switch", lambda _i: arm.act("nextSurface"), rounds * 2)
        paths: list = []
        order = list(reversed(new))  # the newest first: it is the selected one

        def close(i):
            reply, path = session.close_tab(order[i]["id"])
            paths.append(path)
            return reply
        row["close"] = arm.one_action(f"kind {kind} close", close, len(order))
        row["close_path"] = sorted(set(paths))
        settle()
        view2, _ = session.bench()
        left = [t for t in tabs_of(view2) if t.get("id") not in known]
        for tab in left:  # a close that did not take: once more, outside the measured rows
            session.close_tab(tab["id"])
        for pane in [p for p in view2.get("panes") or [] if p["id"] not in known_panes and not left]:
            session.run("closePane", ids={"pane": pane["id"]}, focus=False)
        if left:
            row["left_after_close"] = len(left)
        out["rows"][kind] = checked(session, row, shape0, detail0)
        session.learned[kind] = {"action": action, "args": args, "need": need, "focus": focus, "selected": row["opens_selected"],
                                 "close_path": row["close_path"], "correct": row["correct"]}
        return row
    out["not_created"][kind] = last or "no action for it is in action.list"
    return None


def toggle_kind(session: Session, out: dict, kind: str, on, off, read, rounds: int, shape0=None, detail0=None, extra=None, sure=True):
    """A state that is put on and taken off: once each with the state read back, then `rounds` times each in turn.
    `sure` False: the read is a view of the sidebar that may not show the state, so an unchanged read is reported
    (`read_back_ok` None), not taken as a refusal."""
    arm = session.arm
    shape0 = shape0 or arm.shape()
    detail0 = detail0 or detail(session.topo(), arm.bench_ws)
    before = read()
    row = dict(extra or {}, create=arm.one_action(f"kind {kind} create", lambda _i: on(), 1))
    settle()
    made = read()
    if row["create"].get("error") or (sure and made is not None and made == before):
        out["not_created"][kind] = row["create"].get("error") or f"the action ran and the state read back unchanged ({made!r})"
        if made != before:
            off()
        return None
    row["close"] = arm.one_action(f"kind {kind} undo", lambda _i: off(), 1)
    settle()
    undone = read()
    row["toggle"] = arm.one_action(f"kind {kind} on and off", lambda i: on() if i % 2 == 0 else off(), rounds * 2)
    settle()
    row["read_back"] = {"before": before, "made": made, "undone": undone, "after": read()}
    row["read_back_ok"] = None if made is None or made == before else (undone == before and row["read_back"]["after"] == before)
    out["rows"][kind] = row
    session.learned[kind] = {"read_back_ok": row["read_back_ok"]}
    return row


def new_ids(reply: dict, prefix: str) -> list:
    return [str(c) for c in (reply.get("created") or []) if str(c).startswith(prefix)]


def tab_kinds(session: Session, out: dict, rounds: int):
    """A pinned tab and a tab group, on a terminal tab made for them."""
    arm = session.arm
    shape0 = arm.shape()
    view0, topology0 = session.bench()
    detail0 = detail(topology0, arm.bench_ws)
    known = {t.get("id") for t in tabs_of(view0)}
    made = arm.act("newSurface")
    settle(1.0)
    view1, _ = session.bench()
    tab = next((t["id"] for t in tabs_of(view1) if t.get("id") not in known), None)
    if not tab:
        for name in ("pinned tab", "tab group"):
            out["not_created"][name] = f"no terminal tab to act on: {why(made) or 'newSurface made no tab'}"
        return

    def tab_now():
        return next((t for t in tabs_of(session.bench()[0]) if t.get("id") == tab), {})
    pin = lambda: session.run("palette.toggleTabPin", ids={"tab": tab}, focus=False)  # noqa: E731
    toggle_kind(session, out, "pinned tab", pin, pin, lambda: bool(tab_now().get("pinned")), rounds, extra={"action": "palette.toggleTabPin"})

    def ungroup():
        group = tab_now().get("tab_group")
        return session.run("tabGroup.ungroup", ids={"tab-group": group}, focus=False) if group else {"error": "the tab is in no group"}
    group = lambda: session.run("tabGroup.create", ids={"tab": tab}, focus=False, name="bench group")  # noqa: E731
    toggle_kind(session, out, "tab group", group, ungroup, lambda: bool(tab_now().get("tab_group")), rounds,
                extra={"action": "tabGroup.create", "undo": "tabGroup.ungroup"})
    session.close_tab(tab)
    for name in ("pinned tab", "tab group"):
        if name in out["rows"]:
            checked(session, out["rows"][name], shape0, detail0)


def pane_kind(session: Session, out: dict, kind: str, make: tuple, on, off, read, rounds: int, extra: dict):
    """A pane state (zoom, dock) on a pane made for it with one of `make` and closed after."""
    arm = session.arm
    shape0 = arm.shape()
    view0, topology0 = session.bench()
    detail0 = detail(topology0, arm.bench_ws)
    known = {p["id"] for p in view0.get("panes") or []}
    maker = session.first(*make)
    made = session.run(maker, focus=True) if maker else {"error": f"none of {', '.join(make)} is in action.list"}
    settle(1.0)
    pane = next((p["id"] for p in session.bench()[0].get("panes") or [] if p["id"] not in known), None)
    if not pane:
        out["not_created"][kind] = f"no second pane to act on: {why(made) or str(maker) + ' made no pane'}"
        return
    toggle_kind(session, out, kind, lambda: on(pane), lambda: off(pane), lambda: read(pane), rounds, extra=dict(extra, pane_from=maker))
    left = [p["id"] for p in session.bench()[0].get("panes") or [] if p["id"] not in known]
    for other in left:
        session.run("closePane", ids={"pane": other}, focus=False)
    if kind in out["rows"]:
        checked(session, out["rows"][kind], shape0, detail0)


def screen_kind(session: Session, out: dict, rounds: int):
    """A second screen in the bench workspace: made, switched between, closed."""
    arm, kind = session.arm, "second screen"
    if "screen.new" not in session.cat:
        out["not_created"][kind] = "screen.new is not in action.list"
        return
    shape0 = arm.shape()
    view0, topology0 = session.bench()
    detail0 = detail(topology0, arm.bench_ws)
    row = {"action": "screen.new", "create": arm.one_action(f"kind {kind} create", lambda _i: session.run("screen.new"), rounds)}
    settle(1.0)
    new = [s for s in session.bench()[0].get("screens") or [] if s not in (view0.get("screens") or [])]
    if not new:
        out["not_created"][kind] = row["create"].get("error") or "screen.new ran and the bench workspace has no more screens"
        return
    row["screens_made"] = len(new)
    if "screen.next" in session.cat:
        row["switch"] = arm.one_action(f"kind {kind} switch", lambda _i: session.run("screen.next"), rounds * 2)
    row["close"] = arm.one_action(f"kind {kind} close", lambda i: session.run("screen.close", ids={"screen": new[i]}, focus=False), len(new))
    settle(1.0)
    arm.act("goToWorkspace", workspace=arm.bench_ws)
    out["rows"][kind] = checked(session, row, shape0, detail0)


def window_kind(session: Session, out: dict):
    """A second window (`newWindow`), closed again while it is the app's active window, and the workspace it brought."""
    arm, kind = session.arm, "second window"
    if "newWindow" not in session.cat or "closeWindow" not in session.cat:
        out["not_created"][kind] = "newWindow or closeWindow is not in action.list"
        return
    shape0 = arm.shape()
    topology0 = session.topo()
    detail0 = detail(topology0, arm.bench_ws)
    windows0 = {w.get("id") for w in topology0.get("windows") or []}
    spaces0 = {w.get("id") for w in topology0.get("workspaces") or []}
    row = {"action": "newWindow", "create": arm.one_action(f"kind {kind} create", lambda _i: session.run("newWindow"), 1)}
    settle(1.0)
    new = [w.get("id") for w in session.topo().get("windows") or [] if w.get("id") not in windows0]
    if not new:
        out["not_created"][kind] = row["create"].get("error") or "newWindow ran and the app lists no more windows"
        return
    focused = (session.topo().get("focus") or {}).get("window")
    if focused not in new:
        # Close Window takes no target: it is only sent while the app's focused window is the new one.
        row["window_closed"] = False
        row["close_refused"] = f"the new window ({new[0]}) is not the app's focused one ({focused}): Close Window was not sent"
        out["rows"][kind] = checked(session, row, shape0, detail0)
        return
    row["close"] = arm.one_action(f"kind {kind} close", lambda _i: session.run("closeWindow"), 1)
    settle(1.0)
    topology2 = session.topo()
    row["window_closed"] = not any(w.get("id") in new for w in topology2.get("windows") or [])
    for ref in [w.get("id") for w in topology2.get("workspaces") or [] if w.get("id") not in spaces0]:
        session.run("closeWorkspace", ids={"workspace": ref}, focus=False, confirm=True)
    arm.act("goToWorkspace", workspace=arm.bench_ws)
    out["rows"][kind] = checked(session, row, shape0, detail0)


def sidebar_kinds(session: Session, out: dict, rounds: int):
    """A sidebar group, a pinned workspace and an archived one, on two workspaces made for them and closed after."""
    arm = session.arm
    names = ("sidebar group", "sidebar group from the selection", "pinned workspace", "archived workspace")
    shape0 = arm.shape()
    topology0 = session.topo()
    detail0 = detail(topology0, arm.bench_ws)
    spaces0 = {w.get("id") for w in topology0.get("workspaces") or []}
    scratch: list = []
    for _ in range(2):
        scratch += new_ids(arm.act("workspace.newAtBottom", focus=False), "ws_")[:1]
    arm.act("goToWorkspace", workspace=arm.bench_ws)
    settle(1.0)
    if len(scratch) < 2:
        for name in names:
            out["not_created"][name] = "the two workspaces to act on were not made (workspace.newAtBottom)"
    else:
        one, two = scratch
        group_rows(session, out, one, two, rounds)
        one_names = session.names(one)
        pin = lambda flag: session.run("palette.toggleWorkspacePin", ids={"workspace": one}, focus=False, pinned=flag)  # noqa: E731

        def pinned():
            row, items, seen = session.sidebar_row(one_names)
            if seen["error"] or not seen["rows"]:
                return None
            row = row or {}
            return {"layout_items": len(items), "row_kind": row.get("kind"), "row_group": row.get("group"), "row_item": row.get("item"),
                    "row_y": (row.get("frame") or {}).get("y"), "listed": bool(row)}
        toggle_kind(session, out, "pinned workspace", lambda: pin(True), lambda: pin(False), pinned, rounds,
                    extra={"action": "palette.toggleWorkspacePin"}, sure=False)
        archive_rows(session, out, two, session.names(two), rounds)
    topology1 = session.topo()
    for ref in [w.get("id") for w in topology1.get("workspaces") or [] if w.get("id") not in spaces0]:
        session.run("closeWorkspace", ids={"workspace": ref}, focus=False, confirm=True)
    arm.act("goToWorkspace", workspace=arm.bench_ws)
    for name in names:
        if name in out["rows"]:
            checked(session, out["rows"][name], shape0, detail0)


def group_rows(session: Session, out: dict, one: str, two: str, rounds: int):
    arm, kind = session.arm, "sidebar group"
    groups_now = lambda: {g.get("id"): g for g in session.topo().get("workspace_groups") or []}  # noqa: E731
    before = groups_now()
    made: list = []
    was = {ref: session.group_of(ref) for ref in (one, two)}

    def create(_i):
        reply = session.run("newWorkspaceGroup", ids={"workspace": one}, focus=False, name="bench kinds")
        return reply
    row = {"action": "newWorkspaceGroup", "create": arm.one_action(f"kind {kind} create", create, 1)}
    settle(1.0)
    made += [g for g in groups_now() if g not in before]
    if not made:
        out["not_created"][kind] = row["create"].get("error") or "newWorkspaceGroup ran and the app lists no more groups"
    else:
        group = made[0]
        member = session.group_of
        # The sidebar names a group its own way, so membership is "the row's group is the first member's".
        home = member(one)
        row["group"] = {"topology": group, "sidebar_row_of_first_member": home, "rows_before": was}
        row["member_read_back"] = bool(home) and home != was[one]
        move = lambda: session.run("moveWorkspaceToGroup", ids={"workspace": two}, focus=False, need=("group",), group=group)  # noqa: E731
        leave = lambda: session.run("removeWorkspaceFromGroup", ids={"workspace": two}, focus=False)  # noqa: E731
        row["move_in"] = arm.one_action(f"kind {kind} move in", lambda _i: move(), 1)
        settle()
        row["moved_read_back"] = bool(home) and home != was[two] and member(two) == home
        row["move_out"] = arm.one_action(f"kind {kind} move out", lambda _i: leave(), 1)
        settle()
        row["removed_read_back"] = member(two) != home
        row["switch"] = arm.one_action(f"kind {kind} in and out", lambda i: move() if i % 2 == 0 else leave(), rounds * 2)
        row["close"] = arm.one_action(f"kind {kind} ungroup", lambda _i: session.run("workspaceGroup.ungroup", ids={"workspace-group": group},
                                                                                      focus=False), 1)
        settle(1.0)
        row["ungrouped_read_back"] = group not in groups_now()
        out["rows"][kind] = row
    # The same from the sidebar's selection: with one row and no selection the app may refuse it, and says so.
    kind = "sidebar group from the selection"
    before = groups_now()
    reply = session.run("groupSelectedWorkspaces", ids={"workspace": two}, focus=False)
    settle(1.0)
    new = [g for g in groups_now() if g not in before]
    for group in new:
        session.run("workspaceGroup.ungroup", ids={"workspace-group": group}, focus=False)
    out["not_created"][kind] = (why(reply) or "groupSelectedWorkspaces ran on one workspace and made no group: it groups the "
                                "sidebar's selection, which only a person's clicks make") if not new else \
        "made a group of one workspace by target (ungrouped again); a selection of several needs a person's clicks"


def daemon_archive_marks(session: Session) -> dict:
    """How many archived marks the daemon's own sidebar document holds now (`sidebar.get`, read through the bundle's
    cmux-tui, not through the app's rows): {"archived_marks", "bytes"} or {"error"}."""
    arm = session.arm
    tui = os.path.join(os.path.dirname(arm.bench.cli), "cmux-tui")
    try:
        done = subprocess.run([tui, "--app-socket", arm.bench.socket, "--json", "raw", "operation", "sidebar.get",
                               "--params-json", '{"machine":"current","session":"current"}'],
                              capture_output=True, text=True, timeout=60, env=arm.cli_env(), check=False)
    except (OSError, subprocess.TimeoutExpired) as error:
        return {"error": str(error)[:200]}
    if done.returncode != 0:
        return {"error": (done.stdout + done.stderr).strip()[-300:]}
    text = done.stdout
    import re
    return {"archived_marks": len(re.findall(r'"archived"\s*:\s*true', text)) + len(re.findall(r'"(?:kind|section|state)"\s*:\s*"archived?"', text)),
            "mentions_archive": text.count("archiv"), "bytes": len(text)}


def archive_rows(session: Session, out: dict, ref: str, names: list, rounds: int):
    kind = "archived workspace"
    toggle = lambda: session.run("workspace.toggleArchive", ids={"workspace": ref}, focus=False)  # noqa: E731

    def archived():
        row, _items, seen = session.sidebar_row(names)
        if seen["error"] or not seen["rows"]:
            return None
        return "not listed" if row is None else bool(row.get("archived"))
    item = (session.sidebar_row(names)[0] or {}).get("item")  # read now: an archived row may leave the list
    # One toggle read at both ends, before the measured rows: the app's own row (`debug.sidebar_rows`) and the
    # daemon's sidebar document (`sidebar.get` through the bundle's cmux-tui), so a report can tell an archive that
    # did not happen from one that happened and is not shown.
    doc0, row0 = daemon_archive_marks(session), archived()
    refused = why(toggle())
    settle(1.0)
    doc1, row1 = daemon_archive_marks(session), archived()
    out["archive_probe"] = {"refusal": refused or None, "row_archived": {"before": row0, "after": row1},
                            "daemon_document": {"before": doc0, "after": doc1},
                            "reading": ("refused" if refused else "archived in the daemon and shown" if row1 is True
                                        else "archived in the daemon, not shown by the app's row" if (doc1.get("archived_marks") or 0) > (doc0.get("archived_marks") or 0)
                                        else "not archived in the daemon either")}
    if not refused and (row1 is True or (doc1.get("archived_marks") or 0) > (doc0.get("archived_marks") or 0)):
        toggle()  # back as it was
        settle(1.0)
    row = toggle_kind(session, out, kind, toggle, toggle, archived, rounds, extra={"action": "workspace.toggleArchive", "item_before": item})
    if row is None:
        return
    # Restore Archived Workspace, by the archived row's own item id (never "all": the seed's archived ones stay).
    if archived() is False and not why(toggle()):
        settle()
        item = (session.sidebar_row(names)[0] or {}).get("item") or row.get("item_before")
        reply = session.run("workspace.restoreArchived", focus=False, need=("item",), item=item) if item else {"error": "the archived row names no item"}
        settle()
        row["restore"] = {"action": "workspace.restoreArchived", "item": item, "refusal": why(reply) or None, "restored": archived() is False}
        if archived():
            toggle()
            settle()


def extension_kind(session: Session, out: dict, rounds: int):
    """A pane extension made here (`cmux ext new --kind pane`: its built script and the SDK come with the app, no
    network) and loaded once (`cmux ext dev --once`). Its pane is a tab only after a person's Install on the consent
    card, so unless the app then lists an action that opens it, it is reported as not created, with what did run."""
    arm, kind = session.arm, "extension pane"
    name = "bench-pane"
    folder = os.path.join(os.path.abspath(arm.out), "kinds-files", name)
    flags = ["--app-socket", arm.bench.socket]
    mux = getattr(arm, "mux_socket", None) or arm.daemon_socket()
    if mux:
        flags += ["--socket", mux]
    made = arm.cli(*flags, "ext", "new", name, "--kind", "pane", "--dir", folder, timeout=120)
    if not os.path.isfile(os.path.join(folder, "cmux-app.json")):
        out["not_created"][kind] = f"cmux ext new made no extension folder: {why(made) or str(made)[:200]}"
        return
    loaded = arm.cli(*flags, "ext", "dev", folder, "--once", "--no-install", "--remove-on-exit", "--json", timeout=240)
    note = {k: loaded.get(k) for k in ("exitCode", "installed", "probe", "phase", "next", "buildMs") if k in loaded}
    if why(loaded):
        note["error"] = why(loaded)
    out["extension"] = note
    listed = arm.call("action.list", timeout=60)
    after = catalog(listed.get("actions") or listed.get("result") or [])
    opener = next((a for a, info in after.items() if a not in session.cat and (name in a or "bench-pane" in info["title"].lower())), None)
    if not opener:
        out["not_created"][kind] = ("the extension was made and loaded once as a preview (" + json.dumps(note)[:300] + "); its pane "
                                    "opens as a tab only after a person's Install on the consent card, and the app lists no "
                                    "action that opens it")
        return
    session.cat[opener] = after[opener]
    page_kind(session, out, kind, [(opener, {}, (), True)], rounds)


def run(arm, entries, out: dict, rounds: int):
    """Every kind of this file, in the bench workspace: rows in `out["rows"]`, the rest in `out["not_created"]`."""
    session = Session(arm, entries)
    arm.kinds_session = session
    if not workspace_view(session.topo(), arm.bench_ws):
        for name in KINDS:
            out["not_created"][name] = f"the bench workspace {arm.bench_ws} is no longer in the session: nothing to make it in"
        out["not_created"].update(NOT_RUN)
        arm.say(f"kinds: NOT RUN: the bench workspace {arm.bench_ws} is no longer in the session")
        return
    files = session.files()
    steps = [
        ("settings page", lambda: page_kind(session, out, "settings page", [("openSettings", {}, (), True), ("openSettings", {}, (), False)], rounds)),
        ("markdown page", lambda: page_kind(session, out, "markdown page", [
            ("openMarkdownFile", {"path": files["markdown"]}, ("path",), True),
            ("file.open", {"path": files["markdown"], "where": "tab"}, ("path",), True)], rounds)),
        ("diff page", lambda: page_kind(session, out, "diff page", [("openDiffViewer", {"path": files["repo"]}, ("path",), True)], rounds)
            if files.get("repo") else out["not_created"].__setitem__("diff page", files.get("repo_error"))),
        ("file viewer page", lambda: page_kind(session, out, "file viewer page", [
            ("file.open", {"path": files["source"], "where": "tab"}, ("path",), True)], rounds)),
        ("files page", lambda: page_kind(session, out, "files page", [
            ("files.open", {}, (), True), ("palette.openFilesPane", {"path": files["folder"]}, ("path",), True)], rounds)),
        ("pinned tab, tab group", lambda: tab_kinds(session, out, rounds)),
        ("zoomed pane", lambda: pane_kind(
            session, out, "zoomed pane", ("splitRight", "new.terminal.right"),
            lambda pane: session.run("toggleSplitZoom", ids={"pane": pane}, focus=True),
            lambda pane: session.run("toggleSplitZoom", ids={"pane": pane}, focus=True),
            lambda pane: bool(session.bench()[0].get("zoomed")), rounds, {"action": "toggleSplitZoom"})),
        ("docked column", lambda: pane_kind(
            session, out, "docked column", ("newColumn", "new.terminal.columnRight"),
            lambda pane: session.run("column.dock", ids={"pane": pane}, focus=False),
            lambda pane: session.run("column.undock", ids={"pane": pane}, focus=False),
            lambda pane: next((p.get("dock") for p in session.bench()[0].get("panes") or [] if p.get("dock")), False),
            rounds, {"action": "column.dock", "undo": "column.undock"})),
        ("second screen", lambda: screen_kind(session, out, rounds)),
        ("second window", lambda: window_kind(session, out)),
        ("sidebar group, pinned workspace, archived workspace", lambda: sidebar_kinds(session, out, rounds)),
        ("extension pane", lambda: extension_kind(session, out, rounds)),
    ]
    for name, step in steps:
        if not workspace_view(session.topo(), arm.bench_ws):
            out["not_created"][name] = f"the bench workspace {arm.bench_ws} is no longer in the session (an earlier kind took it)"
            continue
        try:
            step()
        except Exception as error:  # noqa: BLE001  one kind's failure must not lose the others' rows
            out["not_created"][name] = f"the harness failed on it: {type(error).__name__}: {str(error)[:200]}"
            arm.say(f"kind {name}: ERROR {type(error).__name__}: {error}")
        try:
            arm.act("goToWorkspace", workspace=arm.bench_ws)
        except Exception:  # noqa: BLE001
            pass
    out["not_created"].update(NOT_RUN)
    out["kinds_wrong_after"] = sorted(k for k, row in out["rows"].items() if isinstance(row, dict) and row.get("correct") is False)
    made = sorted(k for k in out["rows"] if k in KINDS)
    arm.say(f"kinds: made {len(made)} of this file's ({', '.join(made)}); not created: "
            + "; ".join(f"{k}: {str(v)[:120]}" for k, v in out["not_created"].items())
            + (f"; NOT AS BEFORE after: {', '.join(out['kinds_wrong_after'])}" if out["kinds_wrong_after"] else ""))


KINDS = ("settings page", "markdown page", "diff page", "file viewer page", "files page", "pinned tab", "tab group", "zoomed pane",
         "docked column", "second screen", "second window", "sidebar group", "pinned workspace", "archived workspace", "extension pane")


# ---------------------------------------------------------------- the bursts' combos

def combos(arm) -> dict:
    """The kinds that are cheap and safe to repeat, as burst combos: each a list of (step, call) that leaves the
    session as it found it. A page is here only when `run` made it in this arm and it came back as it was. What is
    in and what is left out, with why, goes to the report's `kinds.combos`."""
    session = getattr(arm, "kinds_session", None) or Session(arm)
    out: dict = {}
    skipped: dict = {}
    if "palette.toggleTabPin" in session.cat and (session.learned.get("pinned tab") or {}).get("read_back_ok") is not False:
        pin = lambda: session.run("palette.toggleTabPin", focus=True)  # noqa: E731  the focused tab, on and off
        out["kind_pin_tab"] = [("pin_tab", pin), ("unpin_tab", pin)]
    else:
        skipped["kind_pin_tab"] = "palette.toggleTabPin is not in action.list, or the kinds phase could not unpin a tab again"

    def pane_combo(name, make, steps):
        """A pane made for the combo, the steps aimed at it, then closed: by its id, never the focused pane's."""
        maker = session.first(*make)
        if not maker or any(action not in session.cat for _, action in steps):
            skipped[name] = "an action of it is not in action.list"
            return
        made: list = []

        def create():
            reply = session.run(maker, focus=True)
            made[:] = new_ids(reply, "pane")[:1]
            if not made and not reply.get("error"):
                made[:] = [None]  # made, its id not in the reply: the focused pane is the new one
            return reply

        def aimed(action):
            def call():
                if not made:
                    return {"error": "no pane was made"}
                return session.run(action, ids={"pane": made[0]}, focus=made[0] is None)
            return call

        def close():
            if not made:
                return {"error": "no pane was made"}
            pane = made.pop()
            return session.run("closePane", ids={"pane": pane}, focus=pane is None)
        out[name] = [("kind_new_pane", create)] + [(step, aimed(action)) for step, action in steps] + [("kind_close_pane", close)]
    for name, kind, make, steps in (
            ("kind_zoom", "zoomed pane", ("splitRight", "new.terminal.right"), [("zoom", "toggleSplitZoom"), ("unzoom", "toggleSplitZoom")]),
            ("kind_dock", "docked column", ("newColumn", "new.terminal.columnRight"), [("dock", "column.dock"), ("undock", "column.undock")])):
        if (session.learned.get(kind) or {}).get("read_back_ok") is True:
            pane_combo(name, make, steps)
        else:
            skipped[name] = "this arm's kinds phase did not put it on and take it off again, read back, so a burst is not sent it"

    for kind, name in (("settings page", "settings"), ("markdown page", "markdown"), ("diff page", "diff")):
        how = session.learned.get(kind)
        if not how:
            skipped[f"kind_{name}"] = "this arm's kinds phase did not make it"
            continue
        if not how.get("correct") or not (how.get("selected") or how.get("close_path") == ["target"]):
            skipped[f"kind_{name}"] = "it did not close cleanly in the kinds phase, so a burst would leave tabs behind"
            continue
        opened: list = []

        def open_page(how=how, opened=opened):
            reply = session.run(how["action"], focus=how["focus"], need=how["need"], **how["args"])
            opened[:] = [] if reply.get("error") else [new_ids(reply, "tab")[:1] or [None]]
            return reply

        def close_page(how=how, opened=opened):
            if not opened:
                return {"error": "nothing was opened"}
            tab = opened.pop()[0]
            if tab and how.get("close_path") == ["target"]:
                reply = session.run("closeTab", ids={"tab": tab}, focus=False)
                if not reply.get("error"):
                    return reply
            if not how.get("selected"):
                return {"error": "the page did not open selected and its tab id is not known: left open"}
            return session.run("closeTab", focus=True)
        out[f"kind_{name}"] = [(f"open_{name}", open_page), (f"close_{name}", close_page)]
    kinds = arm.report.setdefault("kinds", {})
    kinds["combos"] = {"in_bursts": sorted(out), "left_out": skipped}
    return out


# ---------------------------------------------------------------- the seed's mix

def seed_mix(arm) -> dict:
    """The mix, never an exception: a failure is the report's `error`."""
    began = time.monotonic()
    try:
        out = mix(arm, began)
    except Exception as error:  # noqa: BLE001  the seed's own numbers are still the report
        out = {"error": f"{type(error).__name__}: {str(error)[:300]}"}
    out["seconds"] = round(time.monotonic() - began, 1)
    arm.say(f"seed mix: {json.dumps({k: out.get(k) for k in ('asked', 'sent', 'ok', 'read_back', 'not_sent', 'seconds', 'error')})}")
    return out


def mix(arm, began: float) -> dict:
    deadline = began + MIX_SECONDS
    refs = [str(r) for r in getattr(arm, "created", None) or []]
    session = Session(arm)
    free, limit, used = pty_room()
    out: dict = {"budget_s": MIX_SECONDS, "workspaces": len(refs), "pty": {"limit": limit, "in_use": used, "free": free}}
    if not session.cat:
        out["error"] = "action.list named no action"
        return out
    plan = mix_plan(len(refs), free)
    if free is not None and plan["split"] == 0 and len(refs) >= 4:
        out["pty"]["note"] = f"no split was started: fewer than {PTY_RESERVE} terminals are free on this host"
    topology = session.topo()
    before = {w.get("id"): w for w in topology.get("workspaces") or []}
    out["census_before"] = census(topology)
    # The workspace the actions phase switches to (the middle one) stays as the seed made it.
    picks = spread(len(refs), {name: plan[name] for name in MIX_ORDER}, avoid={len(refs) // 2})
    files = session.files()

    def ids(ref):
        ws = before.get(ref) or {}
        panes = panes_of(ws)
        tabs = [t for p in panes for t in p.get("tabs") or [] if t.get("surface")]
        return {"workspace": ref, "pane": panes[0].get("id") if panes else None, "tab": tabs[0].get("id") if tabs else None}

    def page(action_names, need, **args):
        action = session.first(*action_names)
        return lambda ref: session.run(action, ids=ids(ref), focus=False, need=need, **args) if action else {"error": f"none of {action_names} is listed"}

    browsers = [a for a in ("openBrowser.chromium", "openBrowser.webkit") if a in session.cat] or ["openBrowser"]
    senders = {
        "markdown": page(("openMarkdownFile",), ("path",), path=files["markdown"]),
        "diff": page(("openDiffViewer",), ("path",), path=files.get("repo") or ""),
        "split": page(("new.terminal.right", "splitRight"), ()),
        "pinned": page(("palette.toggleWorkspacePin",), (), pinned=True),
        "archived": page(("workspace.toggleArchive",), ()),
    }
    lock = threading.Lock()
    counts = {name: {"asked": len(picks[name]), "sent": 0, "ok": 0, "errors": []} for name in MIX_ORDER}
    out["actions"] = {"browser": browsers, "markdown": "openMarkdownFile", "diff": "openDiffViewer",
                      "split": session.first("new.terminal.right", "splitRight"), "pinned": "palette.toggleWorkspacePin",
                      "archived": "workspace.toggleArchive", "grouped": "newWorkspaceGroup, moveWorkspaceToGroup"}

    def note(name, reply):
        with lock:
            counts[name]["sent"] += 1
            if reply.get("error"):
                if len(counts[name]["errors"]) < 3:
                    counts[name]["errors"].append(str(reply["error"])[:240])
            else:
                counts[name]["ok"] += 1

    # The sidebar groups first, one workspace each (the group's first member), then the rest join in the pool.
    members = [refs[i] for i in picks["grouped"]]
    groups: list = []
    per = max(1, len(members) // max(1, plan["groups"])) if members else 0
    tasks: dict = {name: [] for name in MIX_ORDER}
    for g in range(plan["groups"] if members else 0):
        chunk = members[g * per:(g + 1) * per]
        if not chunk or time.monotonic() > deadline:
            break
        known = {x.get("id") for x in session.topo().get("workspace_groups") or []}
        reply = session.run("newWorkspaceGroup", ids={"workspace": chunk[0]}, focus=False, name=f"mix {g + 1}")
        note("grouped", reply)
        group = None
        for _ in range(8):  # the group shows in the topology a moment after the action answers
            group = next((x.get("id") for x in session.topo().get("workspace_groups") or [] if x.get("id") not in known), None)
            if group or reply.get("error"):
                break
            time.sleep(0.3)
        if not group:
            continue
        groups.append({"id": group, "leader": chunk[0], "asked": len(chunk)})
        for ref in chunk[1:]:
            tasks["grouped"].append(lambda ref=ref, group=group: session.run(
                "moveWorkspaceToGroup", ids={"workspace": ref}, focus=False, need=("group",), group=group))
    for slot, index in enumerate(picks["browser"]):
        action = browsers[slot % len(browsers)]
        tasks["browser"].append(lambda ref=refs[index], action=action: session.run(
            action, ids=ids(ref), focus=False, need=("url",), url=arm.pages.url()))
    for name, send in senders.items():
        if name == "diff" and not files.get("repo"):
            counts[name]["errors"].append(files.get("repo_error") or "no repository")
            continue
        if name in ON_SCREEN:
            continue
        tasks[name] += [lambda ref=refs[index], send=send: send(ref) for index in picks[name]]
    queue = iter(interleave([[(name, task) for task in tasks[name]] for name in MIX_ORDER]))

    def worker():
        while time.monotonic() < deadline:
            with lock:
                item = next(queue, None)
            if item is None:
                return
            name, task = item
            try:
                reply = task() or {}
            except Exception as error:  # noqa: BLE001
                reply = {"error": f"{type(error).__name__}: {error}"}
            note(name, reply)

    pool = [threading.Thread(target=worker, daemon=True) for _ in range(MIX_THREADS)]
    for thread in pool:
        thread.start()
    for thread in pool:
        thread.join(MIX_SECONDS + 150)
    # A file page or a split is refused for a pane no window shows ("is not shown in any window"): for those the
    # workspace is shown first, one at a time, and the workspace that was in front is shown again after.
    front = (session.topo().get("focus") or {}).get("workspace")
    shown: dict = {}
    for name, ref in interleave([[(name, refs[i]) for i in picks[name]] for name in ON_SCREEN]):
        if time.monotonic() > deadline or (name == "diff" and not files.get("repo")):
            continue
        reply = senders[name](ref)
        if "not shown" in str(reply.get("error") or ""):
            shown[name] = shown.get(name, 0) + 1
            arm.act("goToWorkspace", workspace=ref)
            for _ in range(3):
                reply = senders[name](ref)
                if "not shown" not in str(reply.get("error") or ""):
                    break
                time.sleep(0.3)
        note(name, reply)
    if shown and front:
        arm.act("goToWorkspace", workspace=front)
    out["shown_first"] = shown
    out["calls_seconds"] = round(time.monotonic() - began, 1)
    time.sleep(8)  # the last opens land before the read

    # What the app says is there now.
    topology = session.topo()
    after = {w.get("id"): w for w in topology.get("workspaces") or []}
    rows, items, sidebar_error = session.sidebar()
    row = lambda ref: row_of(rows, names_of(after.get(ref) or before.get(ref) or {}) or [ref])  # noqa: E731

    def grew(ref, what):
        a, b = before.get(ref) or {}, after.get(ref) or {}
        if what == "panes":
            return len(panes_of(b)) > len(panes_of(a))
        return sum(len(p.get("tabs") or []) for p in panes_of(b)) > sum(len(p.get("tabs") or []) for p in panes_of(a))

    def local_page(ref):
        return any(str(t.get("url") or "").startswith("http://127.0.0.1") for p in panes_of(after.get(ref) or {}) for t in p.get("tabs") or [])

    def in_group(ref, g):
        """In the group by the topology, or by the sidebar: the row lists in the same group as the group's first member."""
        home = (row(g["leader"]) or {}).get("group")
        return (after.get(ref) or {}).get("group") == g["id"] or bool(home) and (row(ref) or {}).get("group") == home
    for g in groups:
        g["sidebar_group"] = (row(g["leader"]) or {}).get("group")
        g["members"] = sum(1 for ref in members if in_group(ref, g))
    read: dict = {
        "browser": sum(1 for i in picks["browser"] if local_page(refs[i])),
        "markdown": sum(1 for i in picks["markdown"] if grew(refs[i], "tabs")),
        "diff": sum(1 for i in picks["diff"] if grew(refs[i], "tabs")),
        "split": sum(1 for i in picks["split"] if grew(refs[i], "panes")),
        "grouped": sum(g["members"] for g in groups),
    }
    if rows:
        item_refs = " ".join(str(i.get("ref") or "") + " " + str(i.get("id") or "") for i in items)
        named = lambda ref: any(n in item_refs for n in names_of(after.get(ref) or {}) or [ref]) or bool(  # noqa: E731
            (row(ref) or {}).get("item") and str((row(ref) or {}).get("item")) in item_refs)
        read["archived"] = sum(1 for i in picks["archived"] if (row(refs[i]) or {}).get("archived") is True)
        read["archived_rows_not_listed"] = sum(1 for i in picks["archived"] if row(refs[i]) is None)
        read["pinned"] = sum(1 for i in picks["pinned"] if named(refs[i]))
        read["sidebar_rows_listed"], read["sidebar_layout_items"] = len(rows), len(items)
        read["sidebar_rows_archived"] = sum(1 for r in rows if r.get("archived") is True)
    else:
        read["archived"] = read["pinned"] = None
        read["sidebar_note"] = f"debug.sidebar_rows listed no row: {sidebar_error or 'an empty report'}"
    # What the sidebar's report looks like, so a read that found nothing can be told from a state that is not there.
    keep = ("key", "title", "group", "item", "kind", "archived", "in_list", "row_state")
    sample = [refs[i] for name in ("pinned", "archived", "grouped") for i in picks[name][:1]]
    out["sidebar_sample"] = {"rows": [{k: r.get(k) for k in keep} for r in rows[:2]],
                             "asked": {ref: {"names": names_of(after.get(ref) or before.get(ref) or {}),
                                             "row": {k: (row(ref) or {}).get(k) for k in keep} if row(ref) else None} for ref in sample},
                             "items": [{k: i.get(k) for k in ("id", "ref_kind", "ref", "region", "section")} for i in items[:6]]}
    gained: dict = {}
    for name in ("browser", "markdown", "diff", "split"):
        for index in picks[name]:
            old = {t.get("id") for p in panes_of(before.get(refs[index]) or {}) for t in p.get("tabs") or []}
            for tab in [t for p in panes_of(after.get(refs[index]) or {}) for t in p.get("tabs") or [] if t.get("id") not in old]:
                label = f"{name}: {tab.get('kind')}" + (f":{tab.get('page')}" if tab.get("page") else "")
                gained[label] = gained.get(label, 0) + 1
    out.update({"asked": {name: counts[name]["asked"] for name in MIX_ORDER}, "groups_asked": plan["groups"],
                "sent": {name: counts[name]["sent"] for name in MIX_ORDER}, "ok": {name: counts[name]["ok"] for name in MIX_ORDER},
                "not_sent": {name: counts[name]["asked"] - counts[name]["sent"] for name in MIX_ORDER
                             if counts[name]["asked"] > counts[name]["sent"]},
                "refusals": {name: counts[name]["errors"] for name in MIX_ORDER if counts[name]["errors"]},
                "read_back": read, "groups": groups,
                "tabs_gained_by_kind": dict(sorted(gained.items())), "census_after": census(topology),
                "pty_after": dict(zip(("free", "limit", "in_use"), pty_room()))})
    time.sleep(7)  # the mix's own writes land before the idle window
    return out


# ---------------------------------------------------------------- self-test

def self_test() -> int:
    entries = [{"id": "openMarkdownFile", "arguments": [{"name": "path", "required": False}], "targets": ["pane"]},
               {"id": "column.dock", "arguments": [{"name": "edge"}, {"name": "mode"}], "targets": ["column", "pane"]},
               {"id": "tabGroup.ungroup", "targets": ["tab-group"]}, {"id": "newWindow"}, "junk", {"title": "no id"}]
    cat = catalog(entries)
    assert sorted(cat) == ["column.dock", "newWindow", "openMarkdownFile", "tabGroup.ungroup"], cat
    assert fit(cat, "nope", {}, {})["error"] == "nope is not in action.list"
    assert "lists no argument url" in fit(cat, "openMarkdownFile", {"url": "x"}, {}, need=("url",))["error"]
    how = fit(cat, "openMarkdownFile", {"path": "/a.md", "extra": 1}, {"workspace": "ws_1", "pane": "pane_1"}, need=("path",))
    assert how == {"args": {"path": "/a.md"}, "target": "pane:pane_1", "dropped": ["extra"]}, how
    assert fit(cat, "column.dock", {}, {"pane": "pane_2"})["target"] == "pane:pane_2"
    assert fit(cat, "column.dock", {}, {"pane": "pane_2", "column": "c1"})["target"] == "column:c1"
    assert fit(cat, "tabGroup.ungroup", {}, {"tab-group": "tgrp_1"})["target"] == "tab-group:tgrp_1"
    assert fit(cat, "tabGroup.ungroup", {}, {"tab_group": "tgrp_1"})["target"] == "tab-group:tgrp_1"
    assert fit(cat, "newWindow", {"x": 1}, {"pane": "p"}) == {"args": {}, "target": None, "dropped": ["x"]}
    assert why({"error": {"code": "unavailable", "message": "no"}}) == "unavailable: no" and why({"ran": True}) == "" and why({"error": "x"}) == "x"

    topology = {"windows": [{"id": "win_1"}], "workspace_groups": [{"id": "grp_1"}], "focus": {"pane": "pane_1"}, "workspaces": [
        {"id": "ws_1", "key": "k1", "group": "grp_1", "screens": [{"id": "screen_1", "zoomed_pane": "pane_1", "panes": [
            {"id": "pane_1", "selected_tab": "tab_1", "dock": None, "tab_groups": [{"id": "tgrp_1"}], "tabs": [
                {"id": "tab_1", "surface": "s1", "kind": "terminal", "pinned": True, "tab_group": "tgrp_1"},
                {"id": "tab_2", "kind": "page", "page": "cmux.settings", "selected": False}]},
            {"id": "pane_2", "dock": "right", "tabs": [{"id": "tab_3", "surface": "s3", "kind": "browser", "url": "http://127.0.0.1:1/page/1"}]}]}]},
        {"id": "ws_2", "key": "k2", "screens": [{"id": "screen_2", "panes": [{"id": "pane_3", "tabs": [{"id": "tab_4", "kind": "agent"}]}]}]}]}
    view = workspace_view(topology, "ws_1")
    assert [t["id"] for t in tabs_of(view)] == ["tab_1", "tab_2", "tab_3"] and tabs_of(view)[2]["pane"] == "pane_2"
    assert view["zoomed"] == ["pane_1"] and view["screens"] == ["screen_1"] and workspace_view(topology, "ws_9") == {}
    assert detail(topology, "ws_1") == {"workspaces": 2, "windows": 1, "groups": 1, "group": "grp_1", "screens": 1, "panes": 2, "tabs": 3,
                                        "pinned_tabs": 1, "tab_groups": 1, "zoomed": 1, "docked": 1}, detail(topology, "ws_1")
    assert detail(topology, "ws_9")["tabs"] == 0
    count = census(topology)
    assert count["tabs_by_kind"] == {"agent": 1, "browser": 1, "page:cmux.settings": 1, "terminal": 1}, count
    assert (count["workspaces_with_more_tabs"], count["workspaces_with_more_panes"], count["workspaces_in_a_group"]) == (1, 1, 1)
    assert sig({"kind": "page", "page": "p", "title": "t" * 90})["title"] == "t" * 60
    rows = [{"key": "workspace(k1)", "group": "g"}, {"key": "workspace(k2)"}, {"key": "group(g)"}, {"key": "tab(k1/t9)"}]
    assert names_of({"key": "0123456789", "id": "ws_1", "handle": "7"}) == ["0123456789"] and names_of({}) == []
    assert row_of(rows, ["k1", "ws_1"]) is rows[0]  # the row that ends with the key, not the tab row that holds it
    assert row_of(rows, ["ws_2", "k2"]) is rows[1] and row_of(rows, ["k9"]) is None and row_of(rows, ["k"]) is None  # several rows hold "k"

    big = mix_plan(1500, 400)
    assert big == {"browser": 30, "markdown": 15, "diff": 15, "split": 12, "pinned": 5, "archived": 5, "grouped": 120, "groups": 6}, big
    assert mix_plan(15000, None)["browser"] == 40 and mix_plan(15000, None)["split"] == 12
    assert mix_plan(1500, PTY_RESERVE + 3)["split"] == 3 and mix_plan(1500, 20)["split"] == 0
    small = mix_plan(25, None)
    assert small == {"browser": 1, "markdown": 1, "diff": 0, "split": 1, "pinned": 1, "archived": 1, "grouped": 4, "groups": 2}, small
    assert not any(mix_plan(3, None).values())
    for n, plan in ((1500, big), (25, small), (7, mix_plan(7, None))):
        wanted = {name: plan[name] for name in MIX_ORDER}
        picks = spread(n, wanted, avoid={n // 2})
        flat = [i for name in MIX_ORDER for i in picks[name]]
        assert len(flat) == len(set(flat)) and n // 2 not in flat and all(0 <= i < n for i in flat), (n, picks)
        assert n < 20 or all(len(picks[name]) == wanted[name] for name in MIX_ORDER), (n, picks)
    wide = spread(1500, {name: big[name] for name in MIX_ORDER}, avoid={750})
    assert min(wide["browser"]) < 100 and max(wide["browser"]) > 1400, wide["browser"]  # over the whole session, not its start
    assert max(wide["pinned"]) - min(wide["pinned"]) > 900
    tight = spread(4, {"a": 3, "b": 3}, avoid={2})
    assert len(tight["a"]) == 3 and tight["b"] == [] and sorted(tight["a"]) == [0, 1, 3], tight
    assert spread(0, {"a": 2}) == {"a": []}
    assert interleave([[1, 2, 3], ["a"], []]) == [1, "a", 2, 3]
    assert new_ids({"created": ["ws_1", "pane_2", "tab_3"]}, "pane") == ["pane_2"] and new_ids({}, "ws_") == []
    assert math.isclose(MIX_BROWSER_SHARE, 0.02) and set(MIX_ORDER) <= set(big)
    print("large_session_kinds: self-test ok")
    return 0


if __name__ == "__main__":
    if "--self-test" in sys.argv[1:]:
        sys.exit(self_test())
    print(__doc__)
    sys.exit(0)
