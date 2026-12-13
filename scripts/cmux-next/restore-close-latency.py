"""RJ_DRIVER for restore-journey-slot.sh: Cmd-W while a Chromium wake is waiting on HTTP."""

import http.server
import importlib.util
from pathlib import Path
import threading
import time


def require(condition, reason):
    if not condition:
        raise RuntimeError(reason)


def placeholder(status):
    events = status.get("events", "").split(" | ")
    starts = [event for event in events if event.startswith("loadStart(")]
    return (len(events) < 16 and starts == ["loadStart(about:blank)"]
            and not any(event.startswith("loadError(") for event in events)
            and status.get("error") == ""
            and all(status.get(flag) == "0" for flag in ("gone", "certificate", "unresponsive", "enginePage")))


def tab_ids(snapshot):
    require(snapshot and snapshot.get("loaded") and snapshot.get("daemon_state") == "connected",
            "missing live topology")
    return {tab["id"] for workspace in snapshot["workspaces"] for screen in workspace["screens"]
            for pane in screen["panes"] for tab in pane["tabs"]}


def removed(snapshot, before, target):
    current = tab_ids(snapshot)
    require(target in before and current in (before, before - {target}), "unexpected tab change")
    return target not in current and not snapshot.get("settling")


def fixture():
    hold, requested, release, expired = (threading.Event() for _ in range(4))

    class Page(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path != "/restore":
                self.send_error(404)
                return
            if hold.is_set():
                requested.set()
                if not release.wait(45):
                    expired.set()
                return
            body = b"<title>Restore target</title>Ready"
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Page)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server, hold, requested, release, expired


def sample(journey, pane, anchor, row):
    server, hold, requested, release, expired = fixture()
    try:
        url = f"http://127.0.0.1:{server.server_port}/restore"
        opened = journey.action("openBrowser.chromium", args={"url": url}, target=f"tab:{anchor}", focus=True, origin="script")
        target, = (item for item in opened["created"] if item.startswith("tab_"))
        tab = {"kind": "tab", "id": target}
        row.update(target=target, url=url)

        def status():
            return journey.rpc("debug.browser.page_status", {"tab": target}, timeout=5)

        require(journey.wait(lambda: status().get("title") == "Restore target", 15, 0.1), "initial load failed")
        journey.action("tab.focus", target={"kind": "tab", "id": anchor}, focus=True, origin="script")
        require(journey.wait(lambda: journey.topology()["focus"]["tab"] == anchor, 5), "missing anchor")
        journey.action("hibernateTab", target=tab, focus=False, origin="script")
        require(journey.wait(lambda: target in journey.rpc("debug.surfaces")["hibernation"]["hibernated"], 10, 0.1),
                "tab did not hibernate")
        hold.set()
        journey.action("wakeTab", target=tab, focus=False, origin="script")
        journey.action("tab.focus", target=tab, focus=True, origin="script")
        require(requested.wait(15), "no pending restore request")
        require(journey.wait(lambda: placeholder(status()), 3, 0.05), "no initial blank document on wake")
        require(journey.long_chat_shown() is True, "long chat no longer visible")
        row["router_before"] = journey.rpc("debug.key", {"last": True}, timeout=5)
        snapshot = journey.topology()
        before = tab_ids(snapshot)
        row.update(focus=snapshot["focus"], status=status())
        require(not snapshot.get("settling") and {anchor, target} <= before
                and row["focus"]["tab"] == target and row["focus"]["pane"] == pane,
                "wrong Cmd-W target")
        require(placeholder(row["status"]) and not expired.is_set(), "no unambiguous initial blank document")
        steps = [{"key_code": 55, "down": True}, {"key_code": 13, "down": True, "after_ms": 10},
                 {"key_code": 13, "down": False, "after_ms": 8}, {"key_code": 55, "down": False, "after_ms": 5}]
        start = time.monotonic()
        sent = journey.rpc("debug.key", {"sequence": steps, "key_window": "page", "pane": pane}, timeout=5)
        row["key"] = sent
        require(sent.get("delivery") == "key_window" and sent.get("scheduled") == 4 and sent.get("key_window") == "page",
                "Cmd-W was not scheduled for the page")
        closed = journey.wait(lambda: removed(journey.topology(), before, target), 8, 0.005)
        elapsed = time.monotonic() - start
        router = journey.rpc("debug.key", {"last": True}, timeout=5)
        row["router_after"] = router
        require(router.get("count") == row["router_before"]["count"] + 1
                and router.get("ran") is True and router.get("action") == "closeTab", "unverified Cmd-W interception")
        require(closed and elapsed < 8 and not expired.is_set(),
                "no verified user close with response still held")
        require(removed(journey.topology(), before, target), "close did not persist")
        row["dispatch_to_observed_removal_ms"] = round(elapsed * 1000, 2)
    finally:
        release.set()
        server.shutdown()
        server.server_close()


def main():
    spec = importlib.util.spec_from_file_location("journey", Path(__file__).with_name("restore-journey.py"))
    journey = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(journey)
    require(not journey.opts.allow_non_slot and journey.opts.max_seconds > 0, "bounded capture slots only")
    journey.APP = journey.App()
    commit = Path(journey.opts.src).with_name("capture-commit").read_text().strip()
    require(commit in ("ef7fa5659f8e320dd17e23aa94e039a36a80ce25", "861aee39f38c8c1b62e4e71e4524a35fa3895c4d"),
            "wrong build")
    require(not journey.workspace_named("rj-chats"), "requires an empty slot")
    workspace = journey.new_workspace("rj-chats")
    journey.cli("workspace", workspace["workspace_id"], "focus")
    journey.opts.record_launch = 1
    journey.seed_long_chat()
    client = journey.acpmux_client()
    turns = 64
    for turn in range(turns):
        reply = client.request("session/prompt", {"sessionId": journey.LONG_CHAT["session"],
                               "prompt": [{"type": "text", "text": f"turn {turn}\n" + "restore test line\n" * 32}],
                               "_meta": {"acpmux": {"promptId": f"close-{journey.RUN}-{turn}"}}}, timeout=15)
        require("result" in reply and not reply.get("error"), f"seed failed at turn {turn}")
    require(journey.focus_long_chat(), "chat was not drawn")
    right = journey.split(workspace["pane_id"], "right")
    pane = right["pane_id"]
    journey.cli("pane", pane, "focus")

    def adjacent_tab():
        focus = journey.topology()["focus"]
        return focus["tab"] if focus["pane"] == pane else None

    anchor = journey.wait(adjacent_tab, 5)
    require(anchor, "no adjacent tab")
    report = {"commit": commit, "tag": journey.APP.tag, "fake_chat_turns": turns, "samples": [], "valid": False}
    try:
        for index in range(5):
            row = {"round": index + 1}
            report["samples"].append(row)
            sample(journey, pane, anchor, row)
            journey.say(row)
        report["valid"] = True
    finally:
        journey.dump("restore-close.json", report)


if __name__ == "__main__":
    main()
