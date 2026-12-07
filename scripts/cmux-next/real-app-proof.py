#!/usr/bin/env python3
"""Real-app before/after proof: one scenario, run in each built app and theme, as window shots.

  scripts/cmux-next/real-app-proof.py --scenario NAME|FILE.json --app LABEL=APP [--app LABEL=APP ...] --out DIR
                                      [--themes dark,light] [--only SUBSTRING]
  scripts/cmux-next/real-app-proof.py --scenario NAME --check      (parse and validate only; any machine)

GUI host only (a Mac's console session, never a laptop's own screen). Typical use: the base app as LABEL "before"
and the PR's dev build as "after". Per app and theme it launches the app on a scratch HOME (no activation,
automation socket, direct launch) with the scenario's cmux.json `config` and window frame, on its own acpmux home.
With `chat`, it adds acpmux's test agent (cmux-tui/crates/acpmux/tests/fake_agent.py) as a harness, makes one
chat, sends `chat.prompt` (a fake_agent.py prompt: "surfaces-tour" is a plan, a shell call, an edit and a reply
with code and a table), opens the chat as a workspace, and waits until a shown chat page has `chat.selector`
(whose text has `chat.text`, when given). Then it runs the steps in order:

  {"action": ID, ...args}                  action.run with focus (splitRight, focusLeft, workspace.selectLast, ...)
  {"page": VERB, "selector": S, ...}       debug.page on the chat page: scroll, hover, click, wait, query
  {"key": NAME}                            debug.key into the focused page (escape, return, tab, ...)
  {"shot": NAME}                           the window once it holds still: DIR/LABEL-THEME-NAME.png
  {"record": KEY, "count": S}              how many elements match S, kept in results.json as KEY
  {"record": KEY, "count": S, "until": N, "timeout": SECONDS}   wait for exactly N matches: true or false
  {"record": KEY, "text": S}               the first match's text

Scenarios by NAME live in scripts/cmux-next/real-app-proof/NAME.json (table-cover: #76597). Every step's answer
goes to DIR/results.json; a run is ok when every shot was written. Exit 1 when a run failed.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
SCENARIOS = os.path.join(HERE, "real-app-proof")
AGENT = os.path.join(ROOT, "cmux-tui/crates/acpmux/tests/fake_agent.py")
THEMES = {
    "dark": "background = #1d1f21\nforeground = #e6e6e6\n",
    "light": "background = #fafafa\nforeground = #1d1d1f\n",
}
PAGE_VERBS = {"scroll", "hover", "click", "wait", "query"}
STEP_KINDS = ("action", "page", "key", "shot", "record")


def say(*parts):
    print(*parts, flush=True)


def load_scenario(spec: str) -> dict:
    """The scenario at a path, or by NAME from scripts/cmux-next/real-app-proof/; ValueError names what is wrong."""
    path = spec if spec.endswith(".json") or os.sep in spec else os.path.join(SCENARIOS, spec + ".json")
    with open(path) as handle:
        scenario = json.load(handle)
    return validate(scenario, path)


def validate(scenario: dict, where: str = "scenario") -> dict:
    if not isinstance(scenario, dict):
        raise ValueError(f"{where}: not a JSON object")
    unknown = set(scenario) - {"about", "config", "window", "chat", "steps", "page"}
    if unknown:
        raise ValueError(f"{where}: unknown keys {sorted(unknown)}")
    if not isinstance(scenario.get("config", {}), dict):
        raise ValueError(f"{where}: config is a cmux.json object")
    window = scenario.get("window", "40,40,1180,820")
    parts = window.split(",") if isinstance(window, str) else []
    if len(parts) != 4 or not all(part.strip().lstrip("-").isdigit() for part in parts):
        raise ValueError(f"{where}: window is X,Y,WIDTH,HEIGHT, not {window!r}")
    chat = scenario.get("chat")
    if chat is not None and not (isinstance(chat, dict) and chat.get("prompt") and chat.get("selector")):
        raise ValueError(f"{where}: chat needs a prompt and the selector its page shows")
    steps = scenario.get("steps")
    if not isinstance(steps, list) or not steps:
        raise ValueError(f"{where}: steps is a non-empty list")
    shots = set()
    for index, step in enumerate(steps):
        at = f"{where}: step {index + 1}"
        kinds = [kind for kind in STEP_KINDS if isinstance(step, dict) and kind in step]
        if len(kinds) != 1:
            raise ValueError(f"{at}: one of {', '.join(STEP_KINDS)} per step, not {step!r}")
        kind = kinds[0]
        if kind == "page":
            if step["page"] not in PAGE_VERBS:
                raise ValueError(f"{at}: page verb is one of {sorted(PAGE_VERBS)}")
            if not step.get("selector"):
                raise ValueError(f"{at}: a page step needs a selector")
        if kind == "shot":
            if not str(step["shot"]).replace("-", "").replace("_", "").isalnum():
                raise ValueError(f"{at}: a shot name is letters, digits, - and _")
            if step["shot"] in shots:
                raise ValueError(f"{at}: shot {step['shot']!r} twice")
            shots.add(step["shot"])
        if kind == "record":
            if ("count" in step) == ("text" in step):
                raise ValueError(f"{at}: record takes count or text")
            if "until" in step and "count" not in step:
                raise ValueError(f"{at}: until waits on a count")
    if not shots:
        raise ValueError(f"{where}: no shot step: the proof is the shots")
    if any("page" in step or "record" in step for step in steps) and chat is None and "page" not in scenario:
        raise ValueError(f"{where}: page and record steps need a chat (or a top-level page id)")
    return scenario


class Run:
    """One app and theme: launch, the chat, the steps, the end of the app."""

    def __init__(self, bm, scenario: dict, out: str, label: str, bundle: str, theme: str):
        self.bm, self.scenario, self.out = bm, scenario, out
        self.name = f"{label}-{theme}"
        self.row = {"run": self.name, "app": bundle, "steps": []}
        self.bundle, self.theme = bundle, theme
        self.scratch = os.path.join(out, ".scratch", self.name)
        self.page_id = scenario.get("page", "cmux.agent")
        self.instance = None

    def go(self) -> dict:
        from state_wait import wait_until

        bm, row = self.bm, self.row
        os.makedirs(self.scratch, exist_ok=True)
        ghostty = os.path.join(self.scratch, "ghostty")
        with open(ghostty, "w") as handle:
            handle.write(THEMES[self.theme])
        # Its own acpmux home: the test agent and its chat go to this app's daemon, never another acpmux's.
        acpmux_home = os.path.join(self.scratch, "acpmux")
        os.makedirs(acpmux_home, exist_ok=True)
        env = {"ACPMUX_HOME": acpmux_home, "CMUX_NEXT_GHOSTTY_CONFIG": ghostty,
               "CMUX_NEXT_TEST_WINDOW_FRAME": self.scenario.get("window", "40,40,1180,820"),
               "CMUX_NEXT_TEST_WINDOW_SCREEN": "last"}
        _, sock, _ = bm.launch(self.bundle, self.scenario.get("config", {}), extra_env=env, direct=True)
        try:
            self.app = bm.App(self.bundle, sock)
            if not wait_until(self.app.ping, "the app's socket", timeout=60, interval=0.5, raise_on_timeout=False):
                raise RuntimeError("the app did not answer its socket in 60 s")
            if self.scenario.get("chat"):
                self.make_chat(acpmux_home)
            for step in self.scenario["steps"]:
                row["steps"].append({"step": step, "answer": self.step(step)})
            shots = [entry["answer"] for entry in row["steps"] if "shot" in entry["step"]]
            row["ok"] = all(shot.get("ok") for shot in shots)
        except Exception as error:  # one run's failure is reported; the rest go on
            row["ok"] = False
            row["error"] = f"{type(error).__name__}: {error}"[:600]
        finally:
            bm.end_bundle(self.bundle)
            if not wait_until(lambda: not bm.bundle_pids(self.bundle), "the bundle's processes to end", timeout=15,
                              interval=0.1, raise_on_timeout=False):
                say(f"{self.name}: processes of {self.bundle} still run 15 s after the end")
        say(json.dumps(row, default=str)[:4000])
        return row

    def make_chat(self, acpmux_home: str):
        from state_wait import wait_until

        bm, app, chat, row = self.bm, self.app, self.scenario["chat"], self.row
        project = os.path.join(self.scratch, "project")
        os.makedirs(project, exist_ok=True)
        chats = bm.FakeChats(app, self.bundle, AGENT, home=acpmux_home)
        made = subprocess.run([app.cli_path, "acp", "new", "--json", "-d", "-m", bm.FAKE_AGENT_ID, "--cwd", project,
                               "--name", chat["prompt"]], capture_output=True, text=True, timeout=120, env=chats.env)
        row["acp_new"] = {"exit": made.returncode, "out": (made.stdout + made.stderr)[-600:]}
        session = json.loads(made.stdout)["sessionId"]
        row["open_workspace"] = app.action("agent.openSessionWorkspace", focus=True, session=session)

        def send():
            # The chat's first prompt; a Trust question first gets "Trust folder", as a person answers it.
            sent = subprocess.run([app.cli_path, "acp", "send", "--json", session, chat["prompt"]],
                                  capture_output=True, text=True, timeout=120, env=chats.env)
            row.setdefault("acp_send", []).append({"exit": sent.returncode, "out": (sent.stdout + sent.stderr)[-300:]})
            if sent.returncode != 0:
                app.call("debug.agent_pane", {"action": "click", "text": "Trust folder"}, timeout=40)
            return sent.returncode == 0

        if not wait_until(send, "the chat's prompt", timeout=60, interval=1.0, raise_on_timeout=False):
            raise RuntimeError("acp send did not take the prompt")
        # The window lists the new workspace a moment after the open.
        wait_until(lambda: not app.action("workspace.selectLast", focus=True).get("error"), "the chat's workspace",
                   timeout=10, interval=0.5, raise_on_timeout=False)
        self.instance = wait_until(self.chat_page, "the chat page", timeout=45, interval=0.25, raise_on_timeout=False)
        if self.instance is None:
            raise RuntimeError(f"no shown chat page drew {chat['selector']} in 45 s")

    def chat_page(self):
        """The shown page (not parked) whose `chat.selector` has `chat.text`; never another chat's (Home's Chief)."""
        chat = self.scenario.get("chat") or {}
        listed = self.app.call("debug.page", {"page": self.page_id, "action": "list"}).get("pages", [])
        for entry in listed:
            if entry.get("parked"):
                continue
            if not chat:
                return entry.get("instance")
            found = self.page_answer("query", instance=entry.get("instance"), selector=chat["selector"])
            if any(chat.get("text", "") in (element.get("text") or "") for element in found.get("elements") or []):
                return entry.get("instance")
        return None

    def page_answer(self, verb: str, instance=None, **params) -> dict:
        return self.app.call("debug.page", {"page": self.page_id, "instance": instance or self.instance,
                                            "action": verb, **params}, timeout=30)

    def count(self, selector: str) -> int:
        return len(self.page_answer("query", selector=selector).get("elements") or [])

    def step(self, step: dict):
        from state_wait import wait_until

        if "action" in step:
            args = {key: value for key, value in step.items() if key != "action"}
            answer = self.app.action(step["action"], focus=True, **args)
            if self.scenario.get("chat") or "page" in self.scenario:  # a split or a focus move can rehost the page
                self.instance = wait_until(self.chat_page, "the page after the action", timeout=20, interval=0.25,
                                           raise_on_timeout=False) or self.instance
            return answer
        if "page" in step:
            if self.instance is None:
                self.instance = wait_until(self.chat_page, "the page", timeout=20, interval=0.25,
                                           raise_on_timeout=False)
            params = {key: value for key, value in step.items() if key != "page"}
            return self.page_answer(step["page"], **params)
        if "key" in step:
            return self.app.call("debug.key", {"key": step["key"]})
        if "shot" in step:
            return self.shot(step["shot"])
        if "text" in step:
            elements = self.page_answer("query", selector=step["text"]).get("elements") or []
            value = (elements[0].get("text") or "").strip() if elements else None
        elif "until" in step:
            value = bool(wait_until(lambda: self.count(step["count"]) == step["until"], step["record"],
                                    timeout=step.get("timeout", 5), interval=0.1, raise_on_timeout=False))
        else:
            value = self.count(step["count"])
        self.row[step["record"]] = value
        return value

    def window_hash(self) -> str:
        path = os.path.join(self.scratch, "settle.png")
        snap = self.app.call("debug.window_snapshot", {"kind": "main", "path": path}, timeout=60)
        if snap.get("error"):
            raise RuntimeError(snap["error"])
        with open(path, "rb") as handle:
            return hashlib.sha256(handle.read()).hexdigest()

    def shot(self, name: str) -> dict:
        from state_wait import wait_stable

        # Panels slide and pages repaint: the window holds still for three reads before the shot.
        wait_stable(self.window_hash, name, timeout=15, interval=0.2, reads=3, raise_on_timeout=False)
        path = os.path.join(self.out, f"{self.name}-{name}.png")
        snap = self.app.call("debug.window_snapshot", {"kind": "main", "path": path}, timeout=60)
        return {"path": path, "ok": os.path.exists(path) and not snap.get("error"), "snapshot": snap}


def parse_apps(entries: list) -> list:
    apps = []
    for entry in entries:
        label, sep, bundle = entry.partition("=")
        if not sep or not label or not bundle:
            raise ValueError(f"--app is LABEL=PATH, not {entry!r}")
        if not label.replace("-", "").replace("_", "").isalnum():
            raise ValueError(f"--app label {label!r}: letters, digits, - and _")
        apps.append((label, bundle))
    if len({label for label, _ in apps}) != len(apps):
        raise ValueError("--app labels repeat: the shots would overwrite each other")
    return apps


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--scenario", required=True, help="NAME in scripts/cmux-next/real-app-proof/, or a .json path")
    parser.add_argument("--app", action="append", default=[], help="LABEL=PATH of a built app (repeat)")
    parser.add_argument("--out", help="folder for the shots and results.json")
    parser.add_argument("--themes", default=",".join(THEMES), help="comma-separated: " + ", ".join(THEMES))
    parser.add_argument("--only", default="", help="run only LABEL-THEME names that contain this")
    parser.add_argument("--check", action="store_true", help="validate the scenario and arguments; launch nothing")
    opts = parser.parse_args(argv)
    try:
        scenario = load_scenario(opts.scenario)
        themes = [theme for theme in opts.themes.split(",") if theme]
        if not themes or set(themes) - set(THEMES):
            raise ValueError(f"--themes takes {', '.join(THEMES)}")
        apps = parse_apps(opts.app)
        if not opts.check and (not apps or not opts.out):
            raise ValueError("--app and --out are needed to run (or pass --check)")
    except (OSError, ValueError) as error:
        say(f"real-app-proof: {error}")
        return 2
    if opts.check:
        say(f"real-app-proof: {opts.scenario} ok ({len(scenario['steps'])} steps)")
        return 0
    sys.path.insert(0, HERE)
    import bench_memory as bm  # the launch, the control socket and the test-agent harness

    os.makedirs(opts.out, exist_ok=True)
    rows = [Run(bm, scenario, opts.out, label, bundle, theme).go()
            for label, bundle in apps for theme in themes
            if not opts.only or opts.only in f"{label}-{theme}"]
    with open(os.path.join(opts.out, "results.json"), "w") as handle:
        json.dump({"scenario": opts.scenario, "about": scenario.get("about"), "runs": rows}, handle, indent=2,
                  default=str)
    bad = [row["run"] for row in rows if not row.get("ok")]
    say(f"real-app-proof: {len(rows) - len(bad)} of {len(rows)} runs ok" + (f"; failed: {', '.join(bad)}" if bad else ""))
    return 1 if bad or not rows else 0


if __name__ == "__main__":
    sys.exit(main())
