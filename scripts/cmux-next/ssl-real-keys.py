#!/usr/bin/env python3
"""Measurement-only (side branches, never landed): per key typed into the real app's Settings search
field, the page's own main-thread work (keyProbe.ts, <html data-key-probe>). Runs inside an
nx-remote --app-from-fleet job: launches $NX_APP, opens Settings, Cmd-F, types each query through
the app's key path (debug.key), waits for the probe's sample, clears with Cmd-A + Delete.
Prints one JSON line `ssl-real {...}` and writes $NX_ARTIFACTS/keys.json."""
import json
import os
import statistics
import subprocess
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__))))
from bench_cli_storm import Client  # noqa: E402

QUERIES = os.environ.get("SSL_QUERIES", "font theme cursor notification shortcut scroll").split()
ROUNDS = int(os.environ.get("SSL_ROUNDS", "3"))
PAGE = "cmux.settings"


def connect():
    deadline = time.monotonic() + 90
    while time.monotonic() < deadline:
        try:
            client = Client(os.environ["NX_APP_SOCKET"], timeout=30)
            if client.call("debug.timings").get("ok", True):
                return client
        except (OSError, ConnectionError, ValueError):
            pass
        time.sleep(0.2)  # waiting for the launched app's socket, not app code
    raise SystemExit("socket never answered")


def result(client, method, params=None):
    reply = client.call(method, params or {})
    return reply.get("result", reply)


def html(client):
    found = result(client, "debug.page", {"page": PAGE, "action": "query", "selector": "html"})
    elements = (found or {}).get("elements") or []
    return elements[0] if elements else {}


def data(element, name):
    for key in (f"data-{name}", name):
        for bag in (element, element.get("data") or {}, element.get("dataset") or {}, element.get("attributes") or {}):
            if isinstance(bag, dict) and key in bag:
                return bag[key]
    return None


def count(client):
    value = data(html(client), "key-probe-count")
    return int(value) if value not in (None, "") else -1


def until(predicate, seconds, what):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        value = predicate()
        if value:
            return value
        time.sleep(0.02)  # bench poll over the socket, not app code
    raise SystemExit(f"timed out: {what}")


def pct(values, p):
    ordered = sorted(values)
    return round(ordered[min(len(ordered) - 1, max(0, int(round(p / 100 * len(ordered) + 0.5)) - 1))], 2)


def main():
    subprocess.run(["open", "-n", os.environ["NX_APP"]], check=True)
    client = connect()
    until(lambda: "first_window_frame_committed" in (result(client, "debug.timings").get("launch_ms_since_process_start") or {}),
          60, "first window frame")
    result(client, "action.run", {"action": "openSettings", "focus": True})
    until(lambda: (lambda p: isinstance(p, dict) and p.get("controls", 0) > 0)(result(client, "debug.page", {"page": PAGE})),
          60, "Settings shown")
    until(lambda: count(client) >= 0, 30, "key probe installed")
    print("probe", json.dumps({k: v for k, v in html(client).items() if "probe" in str(k).lower() or k in ("data", "dataset")})[:400], flush=True)
    time.sleep(2)  # let the first open's deferred work end before the first key (bench, not app code)
    client.call("debug.key", {"key": "f", "modifiers": ["cmd"]})
    until(lambda: ((result(client, "debug.page", {"page": PAGE}) or {}).get("active") or {}).get("tag") in ("input", "textarea"),
          10, "search field focused")
    samples = []
    for round_index in range(ROUNDS):
        for query in QUERIES:
            for index, character in enumerate(query):
                before = count(client)
                client.call("debug.key", {"key": character})
                until(lambda: count(client) > before, 30, f"sample for {query[: index + 1]!r}")
                sample = json.loads(data(html(client), "key-probe"))[-1]
                samples.append({"round": round_index, "query": query, "typed": query[: index + 1], **sample})
            for key, modifiers in (("a", ["cmd"]), ("delete", [])):
                before = count(client)
                client.call("debug.key", {"key": key, "modifiers": modifiers})
                if key == "delete":
                    until(lambda: count(client) > before, 30, "sample for clear")
                    sample = json.loads(data(html(client), "key-probe"))[-1]
                    samples.append({"round": round_index, "query": query, "typed": "", "clear": True, **sample})
                else:
                    time.sleep(0.3)  # Cmd-A selects; its probe sample (if any) is not a search key
    typed = [s for s in samples if not s.get("clear")]
    report = {"tag": os.environ.get("NX_APP_TAG"), "quantum": data(html(client), "key-probe-quantum"), "keys": len(typed)}
    for name in ("busy_ms", "block_ms", "results_ms"):
        values = [s[name] for s in typed]
        report[name] = {"p50": pct(values, 50), "p95": pct(values, 95), "max": max(values)}
    clears = [s["busy_ms"] for s in samples if s.get("clear")]
    report["clear_busy_ms"] = {"p50": pct(clears, 50), "max": max(clears)} if clears else None
    report["slowest"] = [f"{s['typed']!r}: {s['busy_ms']}" for s in sorted(typed, key=lambda s: -s["busy_ms"])[:6]]
    print("ssl-real " + json.dumps(report), flush=True)
    out = os.environ.get("NX_ARTIFACTS") or "/tmp"
    with open(os.path.join(out, f"keys-{report['tag']}.json"), "w") as handle:
        json.dump({"report": report, "samples": samples}, handle, indent=1)


if __name__ == "__main__":
    try:
        main()
    finally:
        subprocess.run([os.environ["NX_APP_STOP"]], timeout=120)
