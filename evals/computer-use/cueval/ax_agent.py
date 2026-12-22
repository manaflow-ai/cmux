# SPDX-License-Identifier: MIT
"""The agent tier for helper panes: Claude Code, on a machine that may call models, does the task through a computer-use
server on the test Mac, over ssh. The app, its reset and its state file stay on the test Mac (`cueval ax --serve`), which
calls no model. Rows go to ax-agent.jsonl; the state file decides, as in the tool tier."""

from __future__ import annotations

import json
import os
import shlex
import subprocess
import time

from . import runner

TASKS = [
    ("create", 'Add a new reminder called "call Alex about lunch".',
     lambda s: s["counts"].get("add") == 1 and s["values"]["first"] == "call Alex about lunch" and not s["values"]["done"]),
    ("complete", 'Mark the reminder "book dentist 4" as done.', lambda s: s["values"]["done"] == [4]),
    ("search", 'Use the Search field to search for "passport", then mark "renew passport 45" as done.',
     lambda s: s["values"]["search"] == "passport" and s["values"]["done"] == [45]),
    ("scroll", 'Without using the Search field, find "write to Sam 59" further down the list and mark it as done.',
     lambda s: s["values"]["done"] == [59] and not s["counts"].get("search")),
    ("edit", 'Rename the reminder "call the bank 2" to "call the bank on Monday": press its Edit button, change the Title on the right, and press Save.',
     lambda s: s["values"]["selected"] == 2 and s["values"]["saved"] == "call the bank on Monday" and s["counts"].get("save") == 1),
    ("details", 'For the reminder shown on the right, set the Priority slider to 8 and choose Work in the List pop-up.',
     lambda s: abs(s["values"]["priority"] - 8) < 0.1 and s["values"]["list"] == "Work"),
]
# What each task may touch; anything else that acted is a wrong target.
MAY = {"create": {"draft", "add"}, "complete": {"done-4"}, "search": {"search", "done-45"}, "scroll": {"done-59"},
       "edit": {"edit-2", "title", "save"}, "details": {"priority", "list"}}


class Remote:
    def __init__(self, command: str):
        self.p = subprocess.Popen(shlex.split(command), stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, bufsize=1)

    def read(self) -> dict:
        for line in self.p.stdout:
            if line.startswith("{"):
                return json.loads(line)
        raise RuntimeError("the test Mac's side ended")

    def ask(self, op: str) -> dict:
        self.p.stdin.write(json.dumps({"op": op}) + "\n")
        self.p.stdin.flush()
        return self.read()

    def close(self):
        self.p.stdin.close()
        self.p.wait(40)


def run(condition: str, serve: str, driver: str, model: str, trials: list[int], out: str) -> None:
    os.makedirs(os.path.join(out, "agent-logs"), exist_ok=True)
    remote = Remote(serve)
    arm = {"adapter": "cua-driver", "mcp": {"server_name": "computer", "command": shlex.split(driver), "env": {}}}
    try:
        about = remote.read()
        if "ready" not in about:
            raise SystemExit(f"{condition}: {about}")
        with open(os.path.join(out, "ax-agent.jsonl"), "a") as f:
            for trial in trials:
                for name, ask, check in TASKS:
                    row = {"tier": "ax-agent", "condition": condition, "task": name, "trial": trial, "model": model, "at": time.time()}
                    start = remote.ask("reset")
                    if start.get("invalid"):
                        row.update(ok=False, invalid=start["invalid"])
                    else:
                        text = (f'A small reminders app is open on this computer, in the window "{about["title"]}" of the app '
                                f'"{about["app"]}" (process {about["pid"]}). {ask}')
                        log = os.path.join(out, "agent-logs", f"{name}-{condition}-t{trial}.jsonl")
                        t = time.monotonic()
                        tr = runner.run_claude(arm, {}, text, model, 40, 300, log)
                        wall = time.monotonic() - t
                        s = remote.ask("state")
                        wrong = {k: v for k, v in s["counts"].items() if k not in MAY[name]}
                        row.update(ok=bool(check(s)) and not wrong and not s["leaked"], wrong=wrong, leaked=s["leaked"], counts=s["counts"],
                                   steps=len(tr.tool_calls), turns=tr.turns, wall_s=round(wall, 1), cost_usd=tr.cost_usd, input_tokens=tr.input_tokens,
                                   output_tokens=tr.output_tokens, error=tr.error, final=(tr.final_text or "")[-300:], tools=tr.meta.get("mcp_tools_offered"),
                                   model_ids=tr.meta.get("model_ids"), tool_errors=sum(bool(c["is_error"]) for c in tr.tool_calls))
                        if tr.error and not tr.tool_calls:
                            row["invalid"] = f"the agent never acted: {tr.error}"
                    f.write(json.dumps(row) + "\n")
                    f.flush()
                    print({k: row.get(k) for k in ("condition", "task", "trial", "ok", "steps", "wall_s", "wrong", "leaked", "error", "invalid", "final")}, flush=True)
    finally:
        remote.close()
