#!/usr/bin/env python3
"""Tab content lane of the large-session check: how long each kind of cmux tab takes to show its content, next to the
best app for that kind on the same Mac at the same moment.

Aziz, 2026-12-06: every kind of tab loads its content as fast as Google Chrome loads a tab under the same machine
pressure, even in a huge session; a shown tab is live content or an honest loading state, never a picture of it.
The sibling lane times an action up to the first frame of its chrome; this one times what comes after.

It runs inside an arm of large-session-bench.py (`run(arm)`), after the bursts, while the arm's session is up and its
mock chats take turns. Round by round, interleaved, so each round is a pair on the same seconds of the same Mac:

  browser   the same local page (tab_content_pages.py: light, heavy_js, large_dom, media, video) in a cmux Chromium tab,
            a cmux WebKit tab and Google Chrome. The page itself reports request, first contentful paint, load, content
            and shown, on the wall clock, the same way in each. Rows: a new tab; a switch to a tab in the background;
            a switch to a discarded tab (cmux: Hibernate Tab; Chrome: chrome.tabs.discard); a return to a workspace
            pushed out of the app's parked set (Chrome's background-tab switch is its target)
  terminal  a new terminal to its first prompt: cmux (`debug.new_terminal_trace`: the prompt drawn), Terminal.app and
            Ghostty (the shell's own marks: tab_content_targets.py); a switch to a terminal tab (`debug.tab_switch`)
  chat      a new agent chat tab to its page painted and its loading state gone (`debug.chat_open_trace`); its target
            is a display frame for the first paint and Chrome's light page for the rest
  pages     the New Tab page through the same trace; a markdown file, a diff, a source file and Settings to the first
            frame of their page (`debug.page`: `painted_uptime`); their target is Chrome's light page

The result: `pairs` (every round of every row: each side's marks in ms), `rows` (p50, p95 and the ratio to the target),
`content_ready` ([{kind, cmux_ms, competitor_ms}] of the p50s, the report's pass line: within 10% of the target),
`kept_alive` (what the tabs this lane left in the background cost in memory, by process), `not_measured` (what it
could not measure, with why) and `versions`. Numbers only; every process started here ends by its PID.
"""

from __future__ import annotations

import os, subprocess, sys, time, uuid

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

import tab_content_pages as pages_module  # noqa: E402
import tab_content_targets as targets  # noqa: E402

# The mark of a page that counts as "its content is there", and the others reported beside it.
CONTENT_MARK = "content"
PAGE_MARKS = ("request", "fcp", "load", "content", "shown")
NEW_KINDS = ("light", "heavy_js", "large_dom", "media", "video")
SWITCH_KINDS = ("light", "heavy_js", "media")
DISCARD_KINDS = ("light", "heavy_js")
ENGINES = ("chromium", "webkit")
WAIT_S = 15.0
# Workspaces shown in between so the bench workspace leaves the app's parked set (ParkedWorkspaceBudget is 8).
CROWD = 12


def number(value):
    return float(value) if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def pct(values, q):
    values = sorted(v for v in values if number(v) is not None)
    return round(values[min(len(values) - 1, int(round(q * (len(values) - 1))))], 1) if values else None


def spread(values) -> dict | None:
    """{p50, p95, min, max, n} of the numbers in `values`, None when there is none (pure)."""
    values = [v for v in values if number(v) is not None]
    return {"p50": pct(values, .5), "p95": pct(values, .95), "min": pct(values, 0), "max": pct(values, 1), "n": len(values)} if values else None


def summarize(pairs: list, sides: tuple, mark: str) -> dict:
    """One row from its rounds: each side's spread of `mark`, and cmux's p50 over each target's p50 (pure).
    `pairs` is [{side: {mark: ms}}]; a side missing from a round is not counted."""
    out: dict = {"mark": mark, "rounds": len(pairs)}
    for side in sides:
        out[side] = spread([(pair.get(side) or {}).get(mark) for pair in pairs])
        missed = sum(1 for pair in pairs if side in pair and number((pair.get(side) or {}).get(mark)) is None)
        if missed:
            out.setdefault("missed", {})[side] = missed
    return out


def ready_rows(rows: dict, targets_of: dict) -> list:
    """The report's pass rows: for each row and each cmux side it has, cmux's p50 against its target's p50 (pure).
    `targets_of` is {cmux side: target side}; a row without both numbers gives no line."""
    out = []
    for name, row in rows.items():
        for side, target in targets_of.items():
            mine, theirs = (row.get(side) or {}).get("p50"), (row.get(target) or {}).get("p50")
            if number(mine) is not None and number(theirs) is not None:
                out.append({"kind": f"{name}:{side}", "cmux_ms": mine, "competitor_ms": theirs, "competitor": target,
                            "ratio": round(mine / theirs, 2) if theirs else None, "within_10pct": mine <= theirs * 1.1})
    return out


def process_memory(root_pids: list) -> dict:
    """{pid: resident KB} of `root_pids` and every process under them (read only: `ps`)."""
    out = subprocess.run(["/bin/ps", "-axo", "pid=,ppid=,rss="], capture_output=True, text=True, check=False).stdout
    rows = [tuple(int(x) for x in line.split()) for line in out.splitlines() if len(line.split()) == 3]
    children: dict = {}
    for pid, ppid, _ in rows:
        children.setdefault(ppid, []).append(pid)
    rss = {pid: kb for pid, _, kb in rows}
    found, todo = {}, list(root_pids)
    while todo:
        pid = todo.pop()
        if pid in found or pid not in rss:
            continue
        found[pid] = rss[pid]
        todo.extend(children.get(pid, []))
    return found


class Lane:
    def __init__(self, arm):
        self.arm = arm
        self.rounds = max(2, int(getattr(arm.opts, "rounds", 5)))
        self.out = os.path.join(arm.out, "tab-content")
        os.makedirs(self.out, exist_ok=True)
        self.pages = pages_module.Pages()
        self.marks = self.pages.marks
        self.pairs: dict = {}
        self.not_measured: dict = {}
        self.result: dict = {"pairs": self.pairs, "not_measured": self.not_measured, "versions": {}}
        self.chrome = self.shell = None
        self.terminals: list = []
        self.chrome_targets: dict = {}

    # ----- helpers

    def say(self, text):
        self.arm.say(f"tab-content: {text}")

    def token(self) -> str:
        return uuid.uuid4().hex[:16]

    def page_marks(self, token: str, began: float, mark: str = CONTENT_MARK, timeout: float = WAIT_S) -> dict:
        """The marks of `token` since `began` once `mark` arrived (or the timeout passed), with a moment for `load`."""
        found = self.marks.wait(token, mark, after=began, timeout=timeout)
        if found is not None and mark == CONTENT_MARK:
            self.marks.wait(token, "load", after=began, timeout=1.0)
            self.marks.wait(token, "fcp", after=began, timeout=0.5)  # the paint entry is delivered after its frame
        return self.marks.since(token, began)

    def created_tab(self, reply: dict):
        return next((str(item) for item in (reply or {}).get("created") or [] if str(item).startswith("tab_")), None)

    def person_open(self, engine: str, kind: str):
        """A new cmux browser tab on a page as a person opens one (`debug.new_tab bench_create`: the action runs with a
        person's origin, so the tab shows in the action's own turn, as a key's does; `action.run` from a socket is a
        script's, whose tab waits for the daemon first). (token, the wall time just before the ask, the app's own
        times after the action: its main-thread time, its tab shown, its browser view, its page painted)."""
        token = self.token()
        began = time.time()
        reply = self.arm.call("debug.new_tab", {"action": "bench_create", "command": "new_browser", "run": f"openBrowser.{engine}",
                                                "url": self.pages.url(kind, token)}, timeout=60)
        app = {k: round(reply[k], 1) for k in ("key_ms", "visible_ms", "chrome_ms", "page_ms") if number(reply.get(k)) is not None}
        if reply.get("error"):
            app["error"] = str(reply["error"])[:160]
        return token, began, app

    def cmux_open(self, engine: str, kind: str):
        """A new cmux browser tab on a page: (tab, token, the wall time just before the action, the reply)."""
        token = self.token()
        began = time.time()
        reply = self.arm.act(f"openBrowser.{engine}", url=self.pages.url(kind, token))
        return self.created_tab(reply), token, began, reply

    def close(self, tab):
        if tab:
            self.arm.act("closeTab", target=tab, focus=False)

    def pair(self, row: str, entry: dict):
        self.pairs.setdefault(row, []).append(entry)

    def cef_report(self, label: str):
        """Chromium's own account at this point (`debug.cef`): its start steps by name (count and total ms), the
        pump's counters and the spare window and page's state. Where a page's time went before its first request."""
        report = self.arm.call("debug.cef", timeout=30)
        steps: dict = {}
        for step in report.get("start_steps") or []:
            if isinstance(step, dict) and number(step.get("ms")) is not None:
                entry = steps.setdefault(str(step.get("name")), {"n": 0, "ms": 0.0, "max_ms": 0.0})
                entry["n"] += 1
                entry["ms"] = round(entry["ms"] + step["ms"], 2)
                entry["max_ms"] = round(max(entry["max_ms"], step["ms"]), 2)
        keep = {k: v for k, v in report.items() if k.startswith("spare") or k in ("state", "in_tree", "pump", "engine_start_main_ms")}
        self.result.setdefault("cef", {})[label] = dict(keep, start_steps=steps)

    # ----- browser pages

    def start_chrome(self):
        self.chrome = targets.Chrome(self.out)
        if self.chrome.start():
            self.result["versions"]["chrome"] = self.chrome.version
            self.result["chrome_tabs_through"] = "extension" if self.chrome.helper_session() else "DevTools targets and chrome://discards"
            # The cmux window above Chrome's again, without activating either app.
            self.arm.call("debug.page_reveal", {"action": "front"}, timeout=20)
            self.arm.call("debug.page_reveal", {"action": "samples"}, timeout=20)
        else:
            self.not_measured["chrome"] = self.chrome.error
            self.say(f"NO CHROME: {self.chrome.error}")
            self.chrome = None

    def browser_new(self):
        for kind in NEW_KINDS:
            row = f"browser_new:{kind}"
            misses: dict = {}
            for index in range(self.rounds):
                entry: dict = {"round": index}
                order = list(ENGINES) + ["chrome"]
                for side in order[index % 3:] + order[:index % 3]:  # no side is always first
                    if misses.get(side, 0) >= 2:  # each miss waited its whole timeout
                        continue
                    if side == "chrome":
                        if not self.chrome:
                            continue
                        token = self.token()
                        began = time.time()
                        made = self.chrome.new_tab(self.pages.url(kind, token))
                        entry["chrome"] = self.page_marks(token, began)
                        if made.get("targetId"):
                            self.chrome.close_tab(made["targetId"])
                    else:
                        token, began, app = self.person_open(side, kind)
                        entry[side] = dict(self.page_marks(token, began), app=app)
                        if not app.get("error"):
                            self.arm.act("closeTab")  # the tab the action made is the one in front
                    if CONTENT_MARK not in (entry.get(side) or {}):
                        misses[side] = misses.get(side, 0) + 1
                    time.sleep(0.3)
                self.pair(row, entry)
            self.say(f"{row}: " + ", ".join(f"{side} {(spread([(p.get(side) or {}).get(CONTENT_MARK) for p in self.pairs[row]]) or {}).get('p50')} ms"
                                           for side in ("chromium", "webkit", "chrome")))

    def browser_new_script(self):
        """The same new tab asked for by a script (`action.run` from the socket, as `cmux browser open` and an agent
        ask): its tab is the daemon's before the app shows it. One page kind; the person's path is `browser_new`."""
        row = "browser_new_script:light"
        for index in range(self.rounds):
            entry: dict = {"round": index}
            for engine in ENGINES:
                tab, token, began, reply = self.cmux_open(engine, "light")
                entry[engine] = self.page_marks(token, began) if tab else {"error": str(reply.get("error") or reply)[:160]}
                self.close(tab)
                time.sleep(0.3)
            if self.chrome:
                token = self.token()
                began = time.time()
                made = self.chrome.new_tab(self.pages.url("light", token))
                entry["chrome"] = self.page_marks(token, began)
                if made.get("targetId"):
                    self.chrome.close_tab(made["targetId"])
            self.pair(row, entry)

    def browser_stages(self):
        """Where a new cmux browser tab's time goes before its page asks for its address: the app's own bench of the
        action (`debug.new_tab bench_create`: the action's main-thread time, the frame its tab showed, the daemon's
        confirm, its browser view, its page painted, and the main-thread spans by name), beside the page's marks."""
        for engine in ENGINES:
            row = f"browser_new_stages:light:{engine}"
            for index in range(self.rounds):
                token = self.token()
                began = time.time()
                reply = self.arm.call("debug.new_tab", {"action": "bench_create", "command": "new_browser", "run": f"openBrowser.{engine}",
                                                        "url": self.pages.url("light", token)}, timeout=60)
                entry = {k: round(v, 1) for k, v in reply.items() if number(v) is not None}
                entry["call_ms"] = round((time.time() - began) * 1000, 1)
                entry["page"] = self.page_marks(token, began, timeout=10)
                spans: dict = {}
                for span in reply.get("spans") or []:
                    if isinstance(span, dict) and number(span.get("ms")) is not None:
                        name = str(span.get("name"))
                        spans[name] = {"at": round(number(span.get("at")) or 0, 1), "ms": round(max(span["ms"], (spans.get(name) or {}).get("ms", 0)), 2)}
                entry["spans"] = dict(sorted(spans.items(), key=lambda item: item[1]["at"])[:40])
                if reply.get("error"):
                    entry["error"] = str(reply["error"])[:200]
                self.pair(row, {"round": index, "cmux": entry})
                if not reply.get("error"):
                    self.arm.act("closeTab")  # the tab the action made is the one in front
                time.sleep(0.8)
            ran = [p["cmux"] for p in self.pairs.get(row, [])]
            self.say(f"{row}: action {(spread([e.get('key_ms') for e in ran]) or {}).get('p50')} ms, tab shown {(spread([e.get('visible_ms') for e in ran]) or {}).get('p50')} ms, "
                     f"browser view {(spread([e.get('chrome_ms') for e in ran]) or {}).get('p50')} ms, page painted {(spread([e.get('page_ms') for e in ran]) or {}).get('p50')} ms, "
                     f"request (bench clock) {(spread([(e.get('page') or {}).get('request') for e in ran]) or {}).get('p50')} ms")

    def browser_switch(self):
        """A page left in a background tab, then shown: the page's own `shown` (visible and two frames ran)."""
        for kind in SWITCH_KINDS:
            row = f"browser_switch_warm:{kind}"
            held: dict = {}
            for engine in ENGINES:
                tab, token, began, _ = self.cmux_open(engine, kind)
                if tab:
                    self.page_marks(token, began)
                    held[engine] = (tab, token)
            front = self.created_tab(self.arm.act("newSurface"))  # the tab in front between rounds
            chrome_token = chrome_front = None
            if self.chrome:
                chrome_token = self.token()
                began = time.time()
                self.chrome_targets = {chrome_token: self.chrome.new_tab(self.pages.url(kind, chrome_token)).get("targetId")}
                self.page_marks(chrome_token, began)
                chrome_front = self.token()
                self.chrome_targets[chrome_front] = self.chrome.new_tab(self.pages.url("light", chrome_front)).get("targetId")
                self.page_marks(chrome_front, time.time() - 0.001)
            time.sleep(1.0)
            for index in range(self.rounds):
                entry: dict = {"round": index}
                for engine, (tab, token) in held.items():
                    began = time.time()
                    self.arm.act("tab.focus", target=tab)
                    entry[engine] = self.page_marks(token, began, mark="shown", timeout=10)
                    self.arm.act("tab.focus", target=front) if front else None
                    time.sleep(0.5)
                if chrome_token:
                    began = time.time()
                    self.chrome.activate(chrome_token, self.chrome_targets.get(chrome_token))
                    entry["chrome"] = self.page_marks(chrome_token, began, mark="shown", timeout=10)
                    self.chrome.activate(chrome_front, self.chrome_targets.get(chrome_front))
                    time.sleep(0.5)
                self.pair(row, entry)
            if kind in DISCARD_KINDS:
                self.browser_discarded(kind, held, front, chrome_token, chrome_front)
            if kind == "heavy_js":
                self.browser_parked(kind, held, chrome_token, chrome_front)
            for tab, _ in held.values():
                self.close(tab)
            self.close(front)
            for token in (chrome_token, chrome_front):
                if token:
                    self.chrome.close_token(token)

    def browser_discarded(self, kind, held, front, chrome_token, chrome_front):
        """The same tabs, discarded while in the background, then shown: the reload's marks since the switch."""
        row = f"browser_switch_discarded:{kind}"
        for index in range(max(2, self.rounds // 2)):
            entry: dict = {"round": index}
            for engine, (tab, token) in held.items():
                asleep = self.arm.act("hibernateTab", target=tab, focus=False)
                time.sleep(1.5)
                began = time.time()
                self.arm.act("tab.focus", target=tab)
                marks = self.page_marks(token, began, timeout=WAIT_S)
                marks["reloaded"] = "request" in marks
                if asleep.get("error"):
                    marks["discard_error"] = str(asleep["error"])[:160]
                entry[engine] = marks
                self.arm.act("tab.focus", target=front) if front else None
                time.sleep(0.5)
            if chrome_token:
                state = self.chrome.discard(chrome_token)
                time.sleep(1.5)
                began = time.time()
                self.chrome.activate(chrome_token)
                marks = self.page_marks(chrome_token, began, timeout=WAIT_S)
                marks["reloaded"], marks["discard"] = "request" in marks, state
                entry["chrome"] = marks
                self.chrome.activate(chrome_front)
                time.sleep(0.5)
            self.pair(row, entry)

    def browser_parked(self, kind, held, chrome_token, chrome_front):
        """The bench workspace left for more workspaces than the app keeps parked, then shown again with a browser tab
        in front: `shown` when the page was kept alive, the reload's marks when it was not."""
        arm = self.arm
        others = [ref for ref in getattr(arm, "created", []) if ref not in (arm.bench_ws, arm.far_ws)][:CROWD]
        if len(others) < CROWD:
            self.not_measured[f"browser_switch_parked:{kind}"] = f"only {len(others)} other workspaces to push the bench workspace out"
            return
        row = f"browser_switch_parked:{kind}"
        for index in range(max(2, self.rounds // 2)):
            entry: dict = {"round": index}
            for engine, (tab, token) in held.items():
                arm.act("tab.focus", target=tab)
                time.sleep(0.5)
                for ref in others:
                    arm.act("goToWorkspace", workspace=ref)
                time.sleep(1.0)
                began = time.time()
                arm.act("goToWorkspace", workspace=arm.bench_ws)
                marks = self.page_marks(token, began, mark="shown", timeout=10)
                if "shown" not in marks:  # not kept alive (or never told it was hidden): a reload shows as a request
                    marks = self.page_marks(token, began, timeout=8)
                marks["reloaded"] = "request" in marks
                entry[engine] = marks
                time.sleep(0.5)
            if chrome_token:
                began = time.time()
                self.chrome.activate(chrome_token, self.chrome_targets.get(chrome_token))
                entry["chrome"] = self.page_marks(chrome_token, began, mark="shown", timeout=10)
                self.chrome.activate(chrome_front, self.chrome_targets.get(chrome_front))
            self.pair(row, entry)

    def kept_alive(self):
        """What background tabs cost while kept alive: the app's processes' memory with N loaded pages in background
        tabs against none, per page. The data a parked-tab budget is argued from."""
        arm = self.arm
        root = getattr(getattr(arm.bench, "process", None), "pid", None)
        if not root:
            self.not_measured["kept_alive"] = "the bench app's PID is not known to the lane"
            return
        out: dict = {}
        for engine in ENGINES:
            before = process_memory([root])
            tabs = []
            for kind in ("light", "heavy_js", "media", "large_dom") * 2:
                tab, token, began, _ = self.cmux_open(engine, kind)
                if tab:
                    self.page_marks(token, began)
                    tabs.append(tab)
            front = self.created_tab(arm.act("newSurface"))
            time.sleep(35)  # past the 30 s after which a hidden page freezes
            after = process_memory([root])
            grown = sum(after.values()) - sum(before.values())
            out[engine] = {"tabs": len(tabs), "processes_before": len(before), "processes_after": len(after),
                           "resident_mb_added": round(grown / 1024, 1),
                           "resident_mb_per_tab": round(grown / 1024 / len(tabs), 1) if tabs else None}
            for tab in tabs:
                self.close(tab)
            self.close(front)
            time.sleep(2)
        self.result["kept_alive"] = out
        self.say(f"kept alive: {out}")

    # ----- terminals

    def start_terminals(self):
        self.shell = targets.BenchShell(self.out)
        for target in (targets.TerminalApp(self.out, self.shell), targets.Ghostty(self.out, self.shell)):
            if target.start():
                self.terminals.append(target)
                self.result["versions"][target.name] = targets.app_version(target.app)
            else:
                self.not_measured[target.name] = target.error
                self.say(f"NO {target.name}: {target.error}")
        self.result["open_overhead_ms"] = targets.open_overhead()
        for target in self.terminals:  # each app's first window of the run is not a round
            target.open("warm-" + target.name)
            self.shell.wait("warm-" + target.name, timeout=WAIT_S)
            time.sleep(1.0)

    def terminal_new(self):
        row = "terminal_new"
        for index in range(self.rounds):
            entry: dict = {"round": index}
            trace = self.arm.call("debug.new_terminal_trace", {"action": "run", "timeout_ms": 15000}, timeout=40)
            marks = trace.get("marks_ms") if isinstance(trace.get("marks_ms"), dict) else None
            if marks:
                entry["cmux"] = dict({k: (round(v, 1) if number(v) is not None else None) for k, v in marks.items()},
                                     prompt=round(marks["prompt_contents"], 1) if number(marks.get("prompt_contents")) is not None else None,
                                     timed_out=bool(trace.get("timed_out")))
            else:
                entry["cmux"] = {"error": str(trace.get("error") or trace)[:200]}
            time.sleep(0.5)
            for target in self.terminals:
                token = self.token()
                began = target.open(token)
                found = self.shell.wait(token, timeout=WAIT_S)
                entry[target.name] = {name: round((found[name] - began) * 1000, 1) for name in ("spawn", "prompt") if name in found}
                time.sleep(1.0)
            self.pair(row, entry)
        self.say(f"{row}: " + ", ".join(f"{side} {(spread([(p.get(side) or {}).get('prompt') for p in self.pairs[row]]) or {}).get('p50')} ms"
                                       for side in ["cmux"] + [t.name for t in self.terminals]))

    def terminal_switch(self):
        """Two terminal tabs, switched between: the app's own intent-to-commit time per switch."""
        arm = self.arm
        made = [self.created_tab(arm.act("newSurface")) for _ in range(2)]
        if not all(made):
            self.not_measured["terminal_switch_warm"] = "the terminal tabs were not made"
            return
        time.sleep(1.5)
        arm.call("debug.tab_switch", {"action": "start"})
        for index in range(self.rounds * 2):
            arm.act("tab.focus", target=made[index % 2])
            time.sleep(0.3)
        stopped = arm.call("debug.tab_switch", {"action": "stop"})
        samples = next((value for value in stopped.values() if isinstance(value, list) and value and isinstance(value[0], dict)), [])
        for index, sample in enumerate(samples):
            self.pair("terminal_switch_warm", {"round": index, "cmux": {k: v for k, v in sample.items() if number(v) is not None}})
        if not samples:
            self.not_measured["terminal_switch_warm"] = f"debug.tab_switch gave no samples: {str(stopped)[:160]}"
        for tab in made:
            self.close(tab)

    # ----- agent chat and the New Tab page

    def traced_open(self, row: str, action: str, rounds: int):
        """`action` under `debug.chat_open_trace`: the page's marks until its loading state left."""
        arm = self.arm
        for index in range(rounds):
            armed = arm.call("debug.chat_open_trace", {"action": "arm"})
            if armed.get("error"):
                arm.call("debug.chat_open_trace", {"action": "finish"})
                armed = arm.call("debug.chat_open_trace", {"action": "arm"})
            began = time.time()
            reply = arm.act(action)
            trace = arm.call("debug.chat_open_trace", {"action": "wait", "timeout_ms": 15000, "settle_ms": 300, "page_timing": True}, timeout=40)
            marks = trace.get("marks_ms") if isinstance(trace.get("marks_ms"), dict) else {}
            entry = {k: round(v, 1) for k, v in marks.items() if number(v) is not None}
            entry.update({"call_ms": round((time.time() - began) * 1000, 1), "timed_out": bool(trace.get("timed_out")),
                          "engine": trace.get("engine"), "first_content_ms": trace.get("first_content_ms"),
                          "longest_empty_ms": trace.get("longest_empty_ms"),
                          # The surfaces the pane showed, in order: `image` is a picture standing in for the page.
                          "surfaces": [frame[1] for frame in trace.get("frames") or [] if isinstance(frame, list) and len(frame) > 1][:12]})
            if reply.get("error") or armed.get("error"):
                entry["error"] = str(reply.get("error") or armed.get("error"))[:160]
            self.pair(row, {"round": index, "cmux": entry})
            made = self.created_tab(reply)
            if made:
                self.close(made)
            elif not reply.get("error") and not trace.get("timed_out"):
                arm.act("closeTab")  # the tab the action made is the one in front
            time.sleep(1.0)  # the spare page refills
        ran = [p["cmux"] for p in self.pairs.get(row, [])]
        self.say(f"{row}: first content p50 {(spread([e.get('first_content_ms') for e in ran]) or {}).get('p50')} ms, "
                 f"loading left p50 {(spread([e.get('loading_left') for e in ran]) or {}).get('p50')} ms")

    # ----- the other page kinds: markdown, diff, file, settings

    def page_fixture(self) -> dict:
        """A folder with a markdown file, a source file and a git repository with one uncommitted change."""
        folder = os.path.join(self.out, "pages-fixture")
        os.makedirs(folder, exist_ok=True)
        markdown = os.path.join(folder, "notes.md")
        with open(markdown, "w") as handle:
            handle.write("# Bench notes\n\n" + "\n".join(f"- item {i} with `code` and **bold**\n\n```swift\nlet value{i} = {i}\n```" for i in range(200)))
        source = os.path.join(folder, "main.swift")
        with open(source, "w") as handle:
            handle.write("\n".join(f"func value{i}() -> Int {{ {i} }}" for i in range(2000)) + "\n")
        git = ["/usr/bin/git", "-C", folder, "-c", "user.name=bench", "-c", "user.email=bench@localhost", "-c", "commit.gpgsign=false"]
        if not os.path.isdir(os.path.join(folder, ".git")):
            subprocess.run(git + ["init", "-q"], check=False, capture_output=True)
            subprocess.run(git + ["add", "-A"], check=False, capture_output=True)
            subprocess.run(git + ["commit", "-q", "-m", "bench"], check=False, capture_output=True)
        with open(source, "a") as handle:
            handle.write("\n".join(f"func added{i}() -> Int {{ {i} }}" for i in range(300)) + "\n")
        return {"folder": folder, "markdown": markdown, "source": source}

    def page_instances(self, page: str) -> dict:
        listed = self.arm.call("debug.page", {"page": page, "action": "list"}, timeout=20)
        return {int(entry["instance"]): entry for entry in listed.get("pages") or [] if isinstance(entry, dict) and number(entry.get("instance")) is not None}

    def page_kind(self, row: str, page: str, action: str, rounds: int, **args):
        """`action` opens a page of id `page`: the time from the action to the first frame of the page it shows
        (`debug.page`'s `painted_uptime`, the host's clock), and whether that page had painted before it was asked for."""
        arm = self.arm
        for index in range(rounds):
            before = self.page_instances(page)
            began = time.clock_gettime(time.CLOCK_UPTIME_RAW)
            reply = arm.act(action, **args)
            entry: dict = {"call_ms": round((time.clock_gettime(time.CLOCK_UPTIME_RAW) - began) * 1000, 1)}
            if reply.get("error"):
                entry["error"] = str(reply["error"])[:160]
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline and "error" not in entry:
                now = self.page_instances(page)
                fresh = [i for i, e in now.items() if i not in before and not e.get("parked")]
                shown = fresh or [i for i, e in now.items() if not e.get("parked") and e.get("window_number") is not None]
                state = arm.call("debug.page", {"page": page, "action": "state", "instance": max(shown)}, timeout=20) if shown else {}
                if number(state.get("painted_uptime")) is not None and state.get("in_window"):
                    ms = (state["painted_uptime"] - began) * 1000
                    entry.update({"painted": round(max(ms, 0.0), 1), "prepainted": ms < 0, "reused": not fresh,
                                  "claim": (state.get("claim") or {}).get("path") if isinstance(state.get("claim"), dict) else None})
                    break
                time.sleep(0.02)
            self.pair(row, {"round": index, "cmux": entry})
            made = self.created_tab(reply)
            if made:
                self.close(made)
            elif "painted" in entry and action != "openSettings":
                arm.act("closeTab")
            time.sleep(1.0)
        ran = [p["cmux"] for p in self.pairs.get(row, [])]
        self.say(f"{row}: painted p50 {(spread([e.get('painted') for e in ran]) or {}).get('p50')} ms, "
                 f"prepainted {sum(1 for e in ran if e.get('prepainted'))} of {len(ran)}")

    def page_kinds(self):
        fixture = self.page_fixture()
        self.page_kind("markdown_new", "cmux.markdown", "openMarkdownFile", self.rounds, path=fixture["markdown"])
        self.page_kind("diff_new", "cmux.diff", "openDiffViewer", self.rounds, path=fixture["folder"])
        self.page_kind("file_new", "cmux.editor", "file.open", self.rounds, path=fixture["source"])
        self.page_kind("settings_new", "cmux.settings", "openSettings", max(2, self.rounds // 2))
        self.arm.act("goToWorkspace", workspace=self.arm.bench_ws)

    # ----- the whole lane

    def step(self, name: str, body):
        """One part of the lane: its failure is its own (`errors`), the parts after it still run. TAB_CONTENT_STEPS
        (a comma list of part names) runs only those: a before/after of one fix needs only its own rows."""
        only = [part for part in os.environ.get("TAB_CONTENT_STEPS", "").split(",") if part]
        if only and name not in only:
            return
        began = time.monotonic()
        try:
            body()
        except Exception as error:  # noqa: BLE001
            self.result.setdefault("errors", {})[name] = f"{type(error).__name__}: {error}"
            self.say(f"ERROR in {name}: {type(error).__name__}: {error}")
        self.result.setdefault("step_seconds", {})[name] = round(time.monotonic() - began, 1)

    def measure(self):
        arm = self.arm
        arm.act("goToWorkspace", workspace=arm.bench_ws)
        time.sleep(1)
        driver, log = arm.start_turns(3600, "tab-content")  # the mock chats take turns for as long as the lane runs
        try:
            self.step("chrome", self.start_chrome)
            self.cef_report("before")
            self.step("browser_new", self.browser_new)
            self.cef_report("after_new")
            self.step("browser_new_script", self.browser_new_script)
            self.step("browser_stages", self.browser_stages)
            self.step("browser_switch", self.browser_switch)
            self.cef_report("after_switch")
            self.step("terminals", self.start_terminals)
            self.step("terminal_new", self.terminal_new)
            self.step("terminal_switch_warm", self.terminal_switch)
            if arm.report["agents"].get("chats"):
                self.step("chat_new", lambda: self.traced_open("chat_new", "new.agentChat.tab", self.rounds))
            else:
                self.not_measured["chat_new"] = "no mock agent in this arm"
            self.step("new_tab_page_new", lambda: self.traced_open("new_tab_page_new", "new.newTabPage.tab", self.rounds))
            # How the chat pages made so far got their page: the warm spare, or built cold and why (`agent.chat.perf`).
            self.step("chat_page_source", lambda: self.result.update(chat_page_source=self.arm.call("agent.chat.perf", {"page_source": True}, timeout=30)))
            self.step("page_kinds", self.page_kinds)
            self.step("kept_alive", self.kept_alive)
            self.step("prepare_restore", self.prepare_restore)
        finally:
            if driver is not None:
                if driver.poll() is None:
                    driver.terminate()
                self.result["turns"] = arm.end_turns(driver, log, wait=30)
        for name in ("markdown_new", "diff_new", "file_new", "settings_new"):
            ran = [p["cmux"] for p in self.pairs.get(name, [])]
            if not any("painted" in e for e in ran):
                self.not_measured[name] = next((e["error"] for e in ran if e.get("error")), "the page did not paint in 10 s")
        self.not_measured["restore_after_launch"] = "the bench did not call the lane after its relaunch (`after_relaunch`)"

    # ----- restore after launch

    def prepare_restore(self):
        """Leaves what the relaunch restores in the bench workspace: a Chromium tab and a WebKit tab on the heavy page
        in the background, and a Chromium tab on it in front; in Chrome the same page in a background tab and in the
        front tab (Chrome is quit by `end`, which saves its session)."""
        self.restore_background = {}
        for engine in ENGINES:
            tab, token, began, _ = self.cmux_open(engine, "heavy_js")
            if tab:
                self.page_marks(token, began)
                self.restore_background[engine] = (tab, token)
        tab, token, began, _ = self.cmux_open("chromium", "heavy_js")
        if tab:
            self.page_marks(token, began)
            self.restore_token = token
        if self.chrome:
            self.chrome_restore_background = self.token()
            self.chrome.new_tab(self.pages.url("heavy_js", self.chrome_restore_background))
            self.page_marks(self.chrome_restore_background, time.time() - 0.001)
            self.chrome_restore_token = self.token()
            self.chrome.new_tab(self.pages.url("heavy_js", self.chrome_restore_token))
            self.page_marks(self.chrome_restore_token, time.time() - 0.001)

    def restored(self, began_wall: float):
        """After the arm's relaunch. The tab restored in front: its marks since the launch began. Then each restored
        background tab, shown for the first time since the launch: its marks since the switch (a page the app had not
        loaded yet shows as a request). Chrome the same on its saved session: its front tab since its process started,
        then its restored background tab since the switch."""
        arm = self.arm
        entry: dict = {"round": 0}
        token = getattr(self, "restore_token", None)
        if token:
            marks = self.page_marks(token, began_wall, timeout=90)
            marks["reloaded"] = "request" in marks
            entry["chromium"] = marks
        timings = arm.call("debug.timings", timeout=30)
        launch = timings.get("launch") if isinstance(timings.get("launch"), dict) else timings
        entry["cmux_launch_marks_ms"] = {k: launch.get(k) for k in ("window.restore_wait_end", "daemon_snapshot_loaded", "first_terminal_surface_created",
                                                                   "first_terminal_content", "first_terminal_frame", "browser_pane.first_paint",
                                                                   "chat_page.painted") if number(launch.get(k)) is not None}
        switched: dict = {"round": 0}
        arm.act("goToWorkspace", workspace=arm.bench_ws)
        time.sleep(1.0)
        for engine, (tab, background) in (getattr(self, "restore_background", None) or {}).items():
            loaded_before = "request" in self.marks.since(background, began_wall)
            began = time.time()
            reply = arm.act("tab.focus", target=tab)
            marks = self.page_marks(background, began, mark="shown" if loaded_before else CONTENT_MARK, timeout=30)
            marks.update({"loaded_before_shown": loaded_before, "reloaded": "request" in marks})
            if reply.get("error"):
                marks["error"] = str(reply["error"])[:160]
            switched[engine] = marks
            time.sleep(0.5)
        chrome_token = getattr(self, "chrome_restore_token", None)
        if chrome_token:
            chrome = targets.Chrome(self.out)
            if chrome.start(restore=True):
                entry["chrome"] = self.page_marks(chrome_token, chrome.spawned_at, timeout=60)
                background = getattr(self, "chrome_restore_background", None)
                if background:
                    time.sleep(1.0)
                    loaded_before = "request" in self.marks.since(background, chrome.spawned_at)
                    began = time.time()
                    switched["chrome_activate"] = chrome.activate(background)
                    marks = self.page_marks(background, began, mark="shown" if loaded_before else CONTENT_MARK, timeout=30)
                    marks.update({"loaded_before_shown": loaded_before, "reloaded": "request" in marks})
                    switched["chrome"] = marks
                chrome.quit()
            else:
                entry["chrome"] = {"error": chrome.error}
        self.cef_report("after_relaunch")
        self.pair("browser_restore_after_launch:heavy_js", entry)
        self.pair("browser_restored_tab_first_show:heavy_js", switched)
        self.not_measured.pop("restore_after_launch", None)
        self.pages.close()
        self.finish()

    def rows(self) -> dict:
        rows: dict = {}
        for name, pairs in self.pairs.items():
            if name.startswith("browser_switch_warm") or name.startswith("browser_switch_parked"):
                rows[name] = summarize(pairs, ("chromium", "webkit", "chrome"), "shown")
            elif name.startswith("browser") and not name.startswith("browser_new_stages"):
                rows[name] = summarize(pairs, ("chromium", "webkit", "chrome"), CONTENT_MARK)
                for mark in ("request", "fcp", "load", "shown"):
                    rows[name][mark] = {side: (spread([(p.get(side) or {}).get(mark) for p in pairs]) or {}).get("p50")
                                        for side in ("chromium", "webkit", "chrome")}
                reloaded = {side: sum(1 for p in pairs if (p.get(side) or {}).get("reloaded")) for side in ("chromium", "webkit", "chrome")}
                if any(reloaded.values()):
                    rows[name]["reloaded"] = reloaded
            elif name.startswith("browser_new_stages"):
                rows[name] = {"rounds": len(pairs), "cmux": {k: spread([(p.get("cmux") or {}).get(k) for p in pairs])
                                                             for k in ("key_ms", "visible_ms", "confirmed_ms", "chrome_ms", "page_ms", "ready_ms", "call_ms")},
                              "page": {k: spread([((p.get("cmux") or {}).get("page") or {}).get(k) for p in pairs]) for k in ("request", "fcp", "content")}}
                names = sorted({n for p in pairs for n in ((p.get("cmux") or {}).get("spans") or {})})
                spans = {n: {"at": pct([(((p.get("cmux") or {}).get("spans") or {}).get(n) or {}).get("at") for p in pairs], .5),
                             "ms": pct([(((p.get("cmux") or {}).get("spans") or {}).get(n) or {}).get("ms") for p in pairs], .5)} for n in names}
                rows[name]["spans_p50"] = dict(sorted(spans.items(), key=lambda item: item[1]["at"] or 0))
            elif name == "terminal_new":
                rows[name] = summarize(pairs, ("cmux", "Terminal.app", "Ghostty"), "prompt")
                rows[name]["spawn"] = {side: (spread([(p.get(side) or {}).get("spawn") for p in pairs]) or {}).get("p50")
                                       for side in ("Terminal.app", "Ghostty")}
                rows[name]["cmux_marks"] = {mark: (spread([(p.get("cmux") or {}).get(mark) for p in pairs]) or {}).get("p50")
                                            for mark in ("request_sent", "reply", "tab_added", "surface_created", "attach_end",
                                                         "first_output_main", "first_contents", "prompt_parsed", "prompt_contents")}
            elif name in ("markdown_new", "diff_new", "file_new", "settings_new"):
                rows[name] = {"rounds": len(pairs), "cmux": {k: spread([(p.get("cmux") or {}).get(k) for p in pairs]) for k in ("painted", "call_ms")},
                              "prepainted": sum(1 for p in pairs if (p.get("cmux") or {}).get("prepainted")),
                              "reused": sum(1 for p in pairs if (p.get("cmux") or {}).get("reused"))}
            elif name == "terminal_switch_warm":
                keys = sorted({k for p in pairs for k in (p.get("cmux") or {})})
                rows[name] = {"rounds": len(pairs), "cmux": {k: spread([(p.get("cmux") or {}).get(k) for p in pairs]) for k in keys}}
            else:
                rows[name] = {"rounds": len(pairs), "cmux": {k: spread([(p.get("cmux") or {}).get(k) for p in pairs])
                                                             for k in ("pane_made", "navigation_start", "first_contentful_paint", "page_painted",
                                                                       "pane_painted", "loading_left", "first_content_ms", "longest_empty_ms", "call_ms")},
                              "timed_out": sum(1 for p in pairs if (p.get("cmux") or {}).get("timed_out")),
                              "stand_ins": sum(1 for p in pairs if "image" in ((p.get("cmux") or {}).get("surfaces") or []))}
        return rows

    def finish(self) -> dict:
        rows = self.result["rows"] = self.rows()
        ready = ready_rows({k: v for k, v in rows.items() if k.startswith("browser")}, {"chromium": "chrome", "webkit": "chrome"})
        ready += ready_rows({k: v for k, v in rows.items() if k == "terminal_new"}, {"cmux": "Terminal.app"})
        ghostty = ready_rows({k: v for k, v in rows.items() if k == "terminal_new"}, {"cmux": "Ghostty"})
        ready += [dict(row, kind=row["kind"] + ":vs-ghostty") for row in ghostty]
        # A chat page's content against Chrome's light page (the rest of its target, a first paint within a frame of
        # the chrome, is the chrome lane's to pair).
        light = ((rows.get("browser_new:light") or {}).get("chrome") or {}).get("p50")
        for name in ("chat_new", "new_tab_page_new", "markdown_new", "diff_new", "file_new", "settings_new"):
            mine = (((rows.get(name) or {}).get("cmux") or {}).get("loading_left" if name in ("chat_new", "new_tab_page_new") else "painted") or {}).get("p50")
            if number(mine) is not None and number(light) is not None:
                ready.append({"kind": name, "cmux_ms": mine, "competitor_ms": light, "competitor": "chrome light page",
                              "ratio": round(mine / light, 2) if light else None, "within_10pct": mine <= light * 1.1})
        self.result["content_ready"] = ready
        stand_ins = [name for name, row in rows.items() if row.get("stand_ins")]
        if stand_ins:
            self.result["stand_ins"] = stand_ins
        return self.result

    def end(self):
        for target in self.terminals:
            target.stop()
        if self.chrome:
            self.chrome.quit()
        if not getattr(self, "restore_token", None):
            self.pages.close()


def run(arm) -> dict:
    if not getattr(arm, "bench_ws", None):
        return {"error": "no bench workspace"}
    lane = Lane(arm)
    try:
        lane.measure()
    except Exception as error:  # noqa: BLE001  the rounds so far are still the lane's numbers
        lane.result["error"] = f"{type(error).__name__}: {error}"
    finally:
        try:
            lane.end()
        finally:
            lane.finish()
    arm.tab_content_lane = lane  # `after_relaunch` goes on with it
    return lane.result


def after_relaunch(arm, began: float):
    """Called by the bench after its relaunch on the saved session (`began`: time.monotonic() when the launch started):
    adds the restore row to this arm's lane result, in place, and returns its rounds."""
    lane = getattr(arm, "tab_content_lane", None)
    if lane is None:
        return {"error": "the lane did not run before the relaunch"}
    lane.arm = arm
    try:
        lane.restored(time.time() - (time.monotonic() - began))
    except Exception as error:  # noqa: BLE001
        lane.result["restore_error"] = f"{type(error).__name__}: {error}"
        return {"error": lane.result["restore_error"]}
    return {"pairs": {name: lane.pairs.get(name) for name in ("browser_restore_after_launch:heavy_js", "browser_restored_tab_first_show:heavy_js")}}
