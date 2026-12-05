#!/usr/bin/env python3
"""Read renderer placement in a scratch, stock Nightly, not CPU or memory.

Run through cmux-ci on a Mac with Nightly installed. It opens two synthetic
chats, then the composer and four peer tabs, with no renderer setting overrides.
Prints one JSON receipt, exits nonzero unless both phases prove isolation, and
never writes a performance sensor value.
"""

import importlib.util
import json
import os
from pathlib import Path
import plistlib
import socket
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
ROLES = {"long": 100_000, "short": 50, "composer": 51, **{f"peer{n}": 51 + n for n in range(1, 5)}}


def rpc(path, method, params, timeout=20):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
        conn.settimeout(timeout)
        conn.connect(str(path))
        request = {"id": 1, "method": method, "params": params}
        conn.sendall(json.dumps(request).encode() + b"\n")
        with conn.makefile("rb") as replies:
            reply = json.loads(replies.readline(1 << 20))
    if reply.get("error") is not None or not isinstance(reply.get("result"), dict):
        raise RuntimeError(f"{method}: {reply.get('error') or 'no result'}")
    return reply["result"]


def placement(report, tabs):
    """Join page → client → helper, counting every other page, even without an owner."""
    helpers = report["helpers"]
    pages = report["pages"]
    by_client = {}
    for helper in helpers:
        client, pid = helper.get("client"), helper.get("pid")
        if type(client) is int and client > 0:
            by_client.setdefault(client, []).append(pid)

    def attributed_pid(client):
        matches = by_client.get(client, ())
        if len(matches) == 1 and type(matches[0]) is int and matches[0] > 0:
            return matches[0]
        return None

    page_pids = [(page, {attributed_pid(client) for client in page["renderer_clients"]} or {None})
                 for page in pages]
    unknown_browsers = [page["browser"] for page, pids in page_pids if None in pids]

    rows = {}
    for role, tab in tabs.items():
        owned = [page for page in pages if (page.get("owner") or {}).get("tab") == tab]
        if not owned:
            rows[role] = {"state": "unloaded"}
            continue
        if len(owned) != 1:
            rows[role] = {"state": "ambiguous-page", "browsers": [page["browser"] for page in owned]}
            continue
        page = owned[0]
        clients = page["renderer_clients"]
        pid = attributed_pid(clients[0]) if len(clients) == 1 else None
        if pid is None:
            rows[role] = {"state": "unattributed", "browser": page["browser"], "clients": clients}
            continue
        others = [other["browser"] for other, pids in page_pids if other is not page and pid in pids]
        state = "cohosted" if others else ("unproven" if unknown_browsers else "exclusive")
        rows[role] = {"state": state, "browser": page["browser"],
                      "pid": pid, "other_browsers": others}

    return {"pair_exclusive": all(rows[role]["state"] == "exclusive" for role in ("long", "short")),
            "unattributed_browsers": unknown_browsers, "tabs": rows}


def run(fleet, receipt):
    app = next((path for path in (Path("/Applications/cmux NIGHTLY.app"), Path.home() / "Applications/cmux NIGHTLY.app")
                if (path / "Contents/Info.plist").is_file()), None)
    if app is None:
        raise RuntimeError("Nightly is not installed on this worker")
    with (app / "Contents/Info.plist").open("rb") as handle:
        info = plistlib.load(handle)
    stamp = (info.get("CMUXCommit"), info.get("CFBundleVersion"))
    if not all(stamp):
        raise RuntimeError("Nightly is missing its commit or version stamp")
    acpmux = next((app / path for path in ("Contents/Resources/bin/acpmux", "Contents/MacOS/acpmux", "Contents/Helpers/acpmux")
                   if (app / path).is_file()), None)
    if acpmux is None:
        raise RuntimeError("Nightly does not bundle acpmux")
    base = fleet.load("chat_disk_growth", HERE / "chat-disk-growth.py")
    smoke = fleet.load("fresh_home_launch_smoke", ROOT / "scripts/ci/fresh_home_launch_smoke.py")
    if os.environ.get(smoke.ARM_ENV_VARIABLE):
        raise RuntimeError("refusing to read placement with launch overrides")
    if smoke.live_copies(info["CFBundleIdentifier"]):
        raise RuntimeError("refusing to launch beside a running Nightly")

    with tempfile.TemporaryDirectory(prefix="chat-place-") as scratch:
        daemon = fleet.Daemon(acpmux, scratch)
        try:
            daemon.start()
            chats = dict(zip(ROLES, fleet.fill_chats(base, daemon, ROLES.values())))

            def prepare(env):
                env.update(ACPMUX_HOME=daemon.home, ACPMUX_SOCKET=daemon.sock)

            def read_placement(_process, path, _env, app_copy, _out, _report):
                with (app_copy / "Contents/Info.plist").open("rb") as handle:
                    copied = plistlib.load(handle)
                if (copied.get("CMUXCommit"), copied.get("CFBundleVersion")) != stamp:
                    raise RuntimeError("installed Nightly moved before the copy was launched")
                receipt.update(app_commit=stamp[0], app_version=stamp[1])
                tabs = {}
                for role, chat in chats.items():
                    open_result = rpc(path, "action.run", {"action": "agent.openSessionTab", "origin": "script",
                                                            "args": {"session": chat["session"]}, "focus": True}, timeout=120)
                    tab = fleet.find_tab(open_result)
                    if not tab or tab in tabs.values():
                        raise RuntimeError(f"could not open a distinct tab for {role}")
                    tabs[role] = tab
                    rpc(path, "renderers.list", {"interval_ms": 1500})
                    if role in ("short", "peer4"):
                        key = "pair" if role == "short" else "all_tabs"
                        receipt[key] = placement(rpc(path, "renderers.list", {"interval_ms": 0}), tabs)
                return []

            smoke.PREPARE_HOME = prepare
            smoke.AFTER_RENDER = read_placement
            receipt["launch_exit"] = smoke.main(["--app", str(app), "--seconds", "5", "--startup-timeout", "120"])
        finally:
            daemon.stop()
    if receipt["launch_exit"] != 0 or "all_tabs" not in receipt:
        raise RuntimeError("scratch Nightly did not complete the placement read")


def main():
    spec = importlib.util.spec_from_file_location("chats_felt_fleet", HERE / "chats-felt-fleet.py")
    fleet = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(fleet)
    receipt = {"schema": "chat-renderer-placement/v1", "kind": "placement-only"}
    try:
        refusal = fleet.fleet_refusal() if sys.platform == "darwin" else "requires a macOS fleet worker"
        if refusal:
            raise RuntimeError(refusal)
        run(fleet, receipt)
        failed = [phase for phase in ("pair", "all_tabs")
                  if receipt.get(phase, {}).get("pair_exclusive") is not True]
        if failed:
            raise RuntimeError("renderer isolation not proven in: " + ", ".join(failed))
    except (OSError, RuntimeError, ValueError, KeyError) as exc:
        receipt["error"] = str(exc)
    print(json.dumps(receipt), flush=True)
    return 1 if "error" in receipt else 0


if __name__ == "__main__":
    sys.exit(main())
