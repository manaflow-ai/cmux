#!/usr/bin/env python3
"""Times Settings switches and Appearance choices in a running tagged cmux DEV build, over its socket.

    drive.py CLI SOCKET OUT.json [PANE ...]

CLI is the tagged app's own `cmux` (to open each pane with `ui goto settings/PANE`). For each
switch row and each Text size and Density choice it starts a `debug.page wait` for the new
state (the page's MutationObserver), clicks the control (`debug.page click`, a real click into
the page), and records `shown_ms`: the click sent to the wait answered. `floor_ms` is a wait that
matches at once (the socket's own cost; subtract it to compare builds). It then waits WATCH_MS
for the old state (`reverted`: flicker or rollback) and clicks again to put the row back.
`burst` clicks four Text size steps back to back and samples which one shows after.
It writes real settings and puts each back: only in an isolated tagged build.
"""

from __future__ import annotations

import json
import socket
import subprocess
import sys
import threading
import time

WATCH_MS = 1500
PANES = ["general", "appearance", "sidebar", "tabs", "terminal", "browser", "chat", "editor", "agents", "notifications", "keyboard", "extensions"]


def rpc(path: str, method: str, params: dict, timeout: float = 100) -> dict:
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
        client.settimeout(timeout)
        client.connect(path)
        client.sendall((json.dumps({"id": 1, "method": method, "params": params}) + "\n").encode())
        reply = bytearray()
        while not reply.endswith(b"\n"):
            chunk = client.recv(1 << 20)
            if not chunk:
                break
            reply.extend(chunk)
    response = json.loads(reply)
    return response.get("result", response)


class Page:
    def __init__(self, path: str) -> None:
        self.path = path

    def __call__(self, **params) -> dict:
        return rpc(self.path, "debug.page", {"page": "cmux.settings", **params})

    def query(self, selector: str) -> list[dict]:
        return self(action="query", selector=selector).get("elements", [])

    def timed(self, click: str, now: str, was: str) -> dict:
        got: dict = {}

        def wait() -> None:
            got["answer"] = self(action="wait", selector=now, timeout_ms=WATCH_MS * 2)
            got["at"] = time.perf_counter()

        waiter = threading.Thread(target=wait)
        waiter.start()
        time.sleep(0.06)  # measurement script: let the wait's observer go in first
        start = time.perf_counter()
        clicked = self(action="click", selector=click)
        waiter.join()
        shown = round((got["at"] - start) * 1000, 1) if got["answer"].get("matched") else None
        back = self(action="wait", selector=was, timeout_ms=WATCH_MS)
        return {"shown_ms": shown, "reverted": bool(back.get("matched")), "clicked": "clicked" in clicked}

    def floor(self) -> float:
        start = time.perf_counter()
        self(action="wait", selector="body", timeout_ms=1000)
        return round((time.perf_counter() - start) * 1000, 1)


def switches(page: Page, pane: str) -> list[dict]:
    out = []
    for row in page.query("[data-row-key]:has(button[role=switch]:not([disabled]))"):
        key = row["data"].get("rowKey")
        base = f'[data-row-key="{key}"] button[role=switch]'
        state = page.query(base)
        # A row with several switches (a list row) needs its own selector per switch; its
        # "old state" would match a sibling switch here.
        if len(state) != 1 or "disabled" in state[0]["data"]:
            continue
        on = "checked" in state[0]["data"]
        now, was = (f"{base}[data-unchecked]", f"{base}[data-checked]") if on else (f"{base}[data-checked]", f"{base}[data-unchecked]")
        page(action="scroll", selector=base, block="center")
        result = page.timed(base, now, was)
        out.append({"pane": pane, "key": key, "kind": "switch", "label": state[0].get("label"), **result})
        page.timed(base, was, now)  # put it back
    return out


def choices(page: Page, pane: str, attr: str, key: str) -> list[dict]:
    css = "data-" + "".join("-" + c.lower() if c.isupper() else c for c in attr)
    values = [e["data"][attr] for e in page.query(f"input[{css}]")]
    first = next((e["data"][attr] for e in page.query(f"label[data-on] input[{css}]")), None)
    out = []
    order = [v for v in values if v != first] + ([first] if first else [])
    for value in order:
        # The radio itself is drawn invisible: its label carries `data-on` (what a person sees).
        click = f"label:has(input[{css}=\"{value}\"])"
        now = f"label[data-on]:has(input[{css}=\"{value}\"])"
        was = f"label[data-on]:has(input[{css}]):not(:has(input[{css}=\"{value}\"]))"
        page(action="scroll", selector=f"input[{css}=\"{value}\"]", block="center")
        result = page.timed(click, now, was)
        out.append({"pane": pane, "key": key, "kind": f"choice:{value}", "label": value, **result})
    return out


def burst(page: Page) -> dict:
    steps = ["smaller", "large", "larger", "largest"]
    start = time.perf_counter()
    each = []
    for step in steps:
        at = time.perf_counter()
        page(action="click", selector=f"label:has(input[data-text-size=\"{step}\"])")
        each.append(round((time.perf_counter() - at) * 1000, 1))
    clicks_ms = round((time.perf_counter() - start) * 1000, 1)
    timeline: list[dict] = []
    while (time.perf_counter() - start) * 1000 < clicks_ms + WATCH_MS:
        on = next((e["data"]["textSize"] for e in page.query("label[data-on] input[data-text-size]")), None)
        if not timeline or timeline[-1]["on"] != on:
            timeline.append({"at_ms": round((time.perf_counter() - start) * 1000, 1), "on": on})
    settled = page(action="wait", selector="label[data-on]:has(input[data-text-size])", timeout_ms=15000)
    timeline.append({"at_ms": round((time.perf_counter() - start) * 1000, 1), "on": next((e["data"]["textSize"] for e in page.query("label[data-on] input[data-text-size]")), None), "settled": bool(settled.get("matched"))})
    page(action="click", selector="label:has(input[data-text-size=\"default\"])")
    page(action="wait", selector="label[data-on]:has(input[data-text-size=\"default\"])", timeout_ms=15000)
    return {"clicked": steps, "clicks_ms": clicks_ms, "click_each_ms": each, "timeline": timeline, "final": timeline[-1]["on"] if timeline else None}


def main(argv: list[str]) -> int:
    cli, path, out = argv[1], argv[2], argv[3]
    panes = argv[4:] or PANES
    page = Page(path)
    report: dict = {"socket": path, "rows": [], "floor_ms": [page.floor() for _ in range(5)]}
    for pane in panes:
        subprocess.run([cli, "ui", "goto", f"settings/{pane}"], check=False, capture_output=True)
        if not page(action="wait", selector="[data-row-key]", timeout_ms=10000).get("matched"):
            report.setdefault("skipped", []).append(pane)
            continue
        report["rows"] += switches(page, pane)
        if pane == "appearance":
            report["rows"] += choices(page, pane, "textSize", "appearance.metrics.chromeFontSize")
            report["rows"] += choices(page, pane, "densityChoice", "appearance.density")
            report["burst"] = burst(page)
        print(pane, len(report["rows"]), file=sys.stderr, flush=True)
    with open(out, "w") as handle:
        json.dump(report, handle, indent=1)
    shown = sorted(r["shown_ms"] for r in report["rows"] if r["shown_ms"] is not None)
    print(json.dumps({"rows": len(report["rows"]), "p50": shown[len(shown) // 2] if shown else None,
                      "max": shown[-1] if shown else None, "burst": report.get("burst", {}).get("final")}))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
