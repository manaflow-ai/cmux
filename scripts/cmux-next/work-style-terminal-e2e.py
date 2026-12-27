#!/usr/bin/env python3
"""Run against an isolated, inactive tagged build with Terminal selected.

    python3 scripts/cmux-next/work-style-terminal-e2e.py --socket PATH --pid PID

Leaves the test workspaces open for inspection. No settings or global events.
"""
import argparse
from pathlib import Path

from bench_launch import rpc_at
from state_wait import wait_until


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--socket", required=True)
    parser.add_argument("--pid", required=True, type=int)
    args = parser.parse_args()

    def call(method, **params):
        result = rpc_at(args.socket, method, params)
        if "error" in result:
            raise RuntimeError(f"{method}: {result['error']}")
        return result

    identity = call("system.identify")
    if (identity["pid"] != args.pid or identity.get("access_mode") != "automation"
            or not Path(identity["app_bundle_path"]).name.startswith("cmux DEV ")):
        raise SystemExit("Expected the specified tagged automation build")
    if call("settings.get", key="tabs.newTabTemplate").get("value") != "terminal":
        raise SystemExit("Select Terminal in the isolated profile first")

    def panes():
        return {w["window"]: p for w in call("debug.surfaces")["windows"]
                for p in w["panes"] if p["focused"] and p["content_visible"]}

    if any(w["key"] for w in call("debug.window_list")["windows"]):
        raise SystemExit("The test needs an inactive build")
    before = {w["window"] for w in call("debug.surfaces")["windows"]}
    if not before:
        raise SystemExit("Wait for the first window to open")
    result = call("debug.key", key="n", modifiers=["command", "shift"])
    assert result.get("action") == "newWindow", result
    first = wait_until(lambda: next((p for w, p in panes().items() if w not in before), None),
                       "New Window's first tab", timeout=45)
    assert first["kind"] == "terminal", f"New Window opened {first['kind']} instead of a terminal"
    print("PASS New Window opens a terminal")


if __name__ == "__main__":
    main()
