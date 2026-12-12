#!/usr/bin/env python3
"""Read renderer placement in a scratch, signed Nightly, not CPU or memory.

Run through cmux-ci on a Mac with Nightly installed. To read an exact signed
candidate already in the fleet artifact store, use the reviewed probe ref:

    cmux-ci run --class light --measurement --display \
      --script scripts/measure/chat-renderer-placement.sh --ref SHA \
      --arg=--dmg=sha256:HEX --arg=--expected-app-commit=APP_SHA \
      --arg=--reserve-measured --timeout 2400

Omit --reserve-measured for the stock control. Stage the measured chats
unfocused, then focus the composer and start four synthetic peer streams, as
the sampler does. The peers stream through both placement reads.
By default makes no renderer overrides. The explicit reservation canary asks
the scratch app to reload the two synthetic chats through its gated fixture.
Exits nonzero unless both phases prove isolation under streaming load; never
writes a performance sample.
"""

import argparse
from contextlib import contextmanager, nullcontext
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import socket
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
PEERS = {f"peer{n}": 51 + n for n in range(1, 5)}
ROLES = {"long": 100_000, "short": 50, "composer": 51, **PEERS}
NIGHTLY_ID = "com.cmuxterm.app.nightly"
NIGHTLY_TEAM = "7WLXT3NR37"
RESERVATION_METHOD = "perf.drive.chat_renderer"
NIGHTLY_REQUIREMENT = (
    f'anchor apple generic and identifier "{NIGHTLY_ID}" '
    'and certificate 1[field.1.2.840.113635.100.6.2.6] exists '
    'and certificate leaf[field.1.2.840.113635.100.6.1.13] exists '
    f'and certificate leaf[subject.OU] = "{NIGHTLY_TEAM}"'
)


def signed_nightly(app):
    """Verify the sealed bundle and read the code identity of this architecture."""
    def codesign(*args):
        try:
            return subprocess.run(["/usr/bin/codesign", *args, str(app)], check=True,
                                  capture_output=True, text=True, timeout=120).stderr
        except subprocess.CalledProcessError as exc:
            raise RuntimeError(f"Nightly signature verification failed: {(exc.stderr or '').strip()}") from exc
        except subprocess.TimeoutExpired as exc:
            raise RuntimeError("Nightly signature verification timed out") from exc

    codesign("--verify", "--deep", "--strict")
    codesign("--verify", "-R=" + NIGHTLY_REQUIREMENT)
    fields = dict(line.split("=", 1) for line in codesign("--display", "--verbose=4").splitlines() if "=" in line)
    cdhash = fields.get("CDHash", "")
    if (fields.get("Identifier") != NIGHTLY_ID or fields.get("TeamIdentifier") != NIGHTLY_TEAM
            or not re.fullmatch("[0-9a-f]{40}", cdhash)):
        raise RuntimeError("Nightly signature has no matching bundle ID, team and code hash")
    return {"bundle_id": NIGHTLY_ID, "team_id": NIGHTLY_TEAM, "cdhash": cdhash}


def verify_copy(copy_app, source, root, signature):
    app = copy_app(source, root)
    if signed_nightly(app) != signature:
        raise RuntimeError("scratch Nightly code signature does not match the source build")
    return app


@contextmanager
def mounted_nightly(digest, smoke):
    if not re.fullmatch(r"sha256:[0-9a-f]{64}", digest):
        raise ValueError("--dmg takes sha256:<64 lowercase hex>")
    with tempfile.TemporaryDirectory(prefix="chat-placement-dmg-") as scratch:
        image, mount = Path(scratch) / "candidate.dmg", Path(scratch) / "mount"
        mount.mkdir()
        subprocess.run(["/bin/bash", "-c", 'source "$1"; store_fetch "$2" "$3"',
                        "chat-placement-fetch", str(HERE / "launch-premain.sh"), digest.removeprefix("sha256:"), str(image)],
                       check=True, timeout=1500)
        try:
            subprocess.run(["/usr/bin/hdiutil", "attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", str(mount),
                            str(image)], check=True, timeout=120, stdout=subprocess.DEVNULL)
            yield mount / "cmux NIGHTLY.app"
        finally:
            smoke.forget_apps(mount)
            smoke.detach(mount)


class RPCError(RuntimeError):
    def __init__(self, method, error):
        super().__init__(f"{method}: {error or 'no result'}")
        self.code = error.get("code") if isinstance(error, dict) else None


def rpc(path, method, params, timeout=20):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
        conn.settimeout(timeout)
        conn.connect(str(path))
        request = {"id": 1, "method": method, "params": params}
        conn.sendall(json.dumps(request).encode() + b"\n")
        with conn.makefile("rb") as replies:
            reply = json.loads(replies.readline(1 << 20))
    if reply.get("error") is not None or not isinstance(reply.get("result"), dict):
        raise RPCError(method, reply.get("error"))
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
        # A page can hold several renderer clients (WebKit reconnects one, a frame gets its own); it is
        # attributed when every client resolves, to one pid, or reported as split across several.
        client_pids = {attributed_pid(client) for client in clients}
        if not clients or None in client_pids:
            rows[role] = {"state": "unattributed", "browser": page["browser"], "clients": clients}
            continue
        if len(client_pids) > 1:
            rows[role] = {"state": "split", "browser": page["browser"], "clients": clients,
                          "pids": sorted(client_pids)}
            continue
        pid = next(iter(client_pids))
        others = [other["browser"] for other, pids in page_pids if other is not page and pid in pids]
        state = "cohosted" if others else ("unproven" if unknown_browsers else "exclusive")
        rows[role] = {"state": state, "browser": page["browser"],
                      "pid": pid, "other_browsers": others}

    return {"pair_exclusive": all(rows[role]["state"] == "exclusive" for role in ("long", "short")),
            "unattributed_browsers": unknown_browsers, "tabs": rows}


def peer_snapshot(acp, peers):
    """Read the exact local session IDs, rejecting missing or ambiguous rows."""
    rows = acp.call("_acpmux/info", {"sessionIds": list(peers.values()), "row": True})["rows"]
    states = {}
    for role, sid in peers.items():
        matches = [row for row in rows if row.get("sessionId") == sid]
        states[role] = ({"status": matches[0].get("status"), "seq": matches[0].get("lastSeq")}
                        if len(matches) == 1 else {"status": "missing" if not matches else "ambiguous", "seq": None})
    return states


def streams_advanced(before, after):
    if set(before) != set(PEERS) or set(after) != set(PEERS):
        return False
    for role in PEERS:
        previous, current = before[role], after[role]
        if (previous["status"] != "running" or current["status"] != "running"
                or type(previous["seq"]) is not int or type(current["seq"]) is not int
                or current["seq"] <= previous["seq"]):
            return False
    return True


def start_peers(daemon, acp, peers, seconds, evidence):
    for role, sid in peers.items():
        try:
            subprocess.run([daemon.acpmux, "send", "--no-wait", sid, f"stream: {seconds}"],
                           cwd=daemon.root, env=daemon.env(), capture_output=True, text=True, check=True, timeout=15)
        except subprocess.SubprocessError as exc:
            raise RuntimeError(f"could not start {role}: {getattr(exc, 'stderr', None) or exc}") from exc
    deadline = time.monotonic() + 20
    previous = peer_snapshot(acp, peers)
    while time.monotonic() < deadline:
        time.sleep(0.25)
        current = peer_snapshot(acp, peers)
        evidence["startup"] = {"before": previous, "after": current}
        if streams_advanced(previous, current):
            return
        previous = current
    raise RuntimeError("four peer streams did not start before opening tabs")


def wait_for_renderer(path, role, tab, timeout=20):
    """Wait for the selected tab to own a page with a live renderer, not for exclusivity."""
    deadline = time.monotonic() + timeout
    delay = 0.15
    last_report = "no renderer report"
    while (left := deadline - time.monotonic()) > 0:
        report = rpc(path, "renderers.list", {"interval_ms": 0}, timeout=min(left, 5))
        live_clients = {helper["client"] for helper in report["helpers"]
                        if type(helper.get("client")) is int and helper["client"] > 0
                        and type(helper.get("pid")) is int and helper["pid"] > 0}
        owned = [page for page in report["pages"] if (page.get("owner") or {}).get("tab") == tab]
        if len(owned) == 1 and live_clients.intersection(owned[0]["renderer_clients"]):
            return owned[0]["browser"]
        owned_clients = {client for page in owned for client in page["renderer_clients"]}
        last_report = (f"owned browsers={[page['browser'] for page in owned]}; "
                       f"unowned pages={sum(not (page.get('owner') or {}).get('tab') for page in report['pages'])}; "
                       f"owned clients={sorted(owned_clients)}; live owned clients={sorted(live_clients & owned_clients)}")
        time.sleep(max(0, min(delay, deadline - time.monotonic())))
        delay = min(delay * 2, 1.5)
    raise RuntimeError(f"{role} tab never reported a live renderer after focus ({last_report})")


def wait_for_document(path, role, params, browser, previous=None, timeout=20):
    """A reload acknowledgement is not a new loaded document."""
    deadline = time.monotonic() + timeout
    while (left := deadline - time.monotonic()) > 0:
        try:
            state = rpc(path, RESERVATION_METHOD, {**params, "action": "state"}, timeout=min(5, left))
        except RPCError as exc:
            if exc.code != "unavailable":
                raise
        else:
            if type(state.get("browser")) is not int or state["browser"] != browser:
                raise RuntimeError(f"{role} browser changed during reservation")
            document = state.get("document")
            if type(document) is not int or document <= 0 or (previous is not None and document < previous):
                raise RuntimeError(f"{role} reported an invalid document during reservation")
            if previous is None or document > previous:
                return document
        time.sleep(max(0, min(0.25, deadline - time.monotonic())))
    raise RuntimeError(f"{role} did not report a {'new ' if previous is not None else ''}loaded document")


def reserve_renderer(path, role, tab, session, browser, evidence):
    params = {"tab": tab, "session": session}
    document = wait_for_document(path, role, params, browser)
    evidence.update(browser=browser, before_document=document)
    accepted = rpc(path, RESERVATION_METHOD, {**params, "action": "isolate", "browser": browser, "document": document})
    if accepted.get("accepted") is not True or accepted.get("browser") != browser or accepted.get("document") != document:
        raise RuntimeError(f"{role} isolated reload was not accepted for the loaded document")
    evidence["after_document"] = wait_for_document(path, role, params, browser, previous=document)
    if wait_for_renderer(path, role, tab) != browser:
        raise RuntimeError(f"{role} renderer changed browsers after reservation")


def read_tabs(path, fleet, chats, receipt, start_load, read_peers):
    tabs = {}
    focused = receipt.setdefault("focused_browsers", {})
    reserved = receipt.setdefault("reservations", {}) if receipt.get("policy") == "reserve-measured" else None

    def open_role(role, *, focus=False):
        open_result = rpc(path, "action.run", {"action": "agent.openSessionTab", "origin": "script", "focus": focus,
                                             "args": {"session": chats[role]["session"]}}, timeout=120)
        tab = fleet.find_tab(open_result)
        if role in tabs:
            if tab != tabs[role]:
                raise RuntimeError(f"could not focus the staged {role} tab")
            return
        if not tab or tab in tabs.values():
            raise RuntimeError(f"could not open a distinct tab for {role}")
        tabs[role] = tab

    def hydrate(role):
        open_role(role, focus=True)
        focused[role] = wait_for_renderer(path, role, tabs[role])

    def snapshot(key):
        before = read_peers()
        rpc(path, "renderers.list", {"interval_ms": 1500})
        phase = placement(rpc(path, "renderers.list", {"interval_ms": 0}), tabs)
        after = read_peers()
        phase.update(peers_before=before, peers_after=after, streams_advanced=streams_advanced(before, after))
        receipt[key] = phase
        if reserved is not None:
            for role, evidence in reserved.items():
                if phase["tabs"].get(role, {}).get("browser") != evidence["browser"]:
                    raise RuntimeError(f"{role} is no longer in the reserved browser at {key}")

    pair_roles = ("long", "short", "composer")
    for role in pair_roles:
        open_role(role)
    for role in pair_roles:
        hydrate(role)
    start_load()
    if reserved is not None:
        try:
            enabled = rpc(path, "perf.probes.enable", {"on": True, "ttl_s": 180})
            if enabled.get("enabled") is not True:
                raise RuntimeError("scratch Nightly did not enable the reservation fixture")
            for role in ("long", "short"):
                hydrate(role)
                reserve_renderer(path, role, tabs[role], chats[role]["session"], focused[role], reserved.setdefault(role, {}))
        finally:
            active_error = sys.exc_info()[0] is not None
            try:
                disabled = rpc(path, "perf.probes.enable", {"on": False})
                if disabled.get("enabled") is not False:
                    raise RuntimeError("scratch Nightly did not disable the reservation fixture")
            except (OSError, RuntimeError, ValueError) as exc:
                receipt["fixture_cleanup_error"] = str(exc)
                if not active_error:
                    raise
        hydrate("composer")
    snapshot("pair")
    for role in PEERS:
        open_role(role)
    for role in PEERS:
        hydrate(role)
    hydrate("composer")
    snapshot("all_tabs")


def nightly_app(app=None):
    if app is not None:
        if not (app / "Contents/Info.plist").is_file():
            raise RuntimeError("the explicit Nightly candidate has no readable Info.plist")
        return app
    for installed in (Path("/Applications/cmux NIGHTLY.app"), Path.home() / "Applications/cmux NIGHTLY.app"):
        if (installed / "Contents/Info.plist").is_file():
            return installed
    raise RuntimeError("Nightly is not installed on this worker")


def run(fleet, smoke, receipt, app=None, *, expected_commit=None):
    app = nightly_app(app)
    signature = signed_nightly(app)
    with (app / "Contents/Info.plist").open("rb") as handle:
        info = plistlib.load(handle)
    stamp = (info.get("CMUXCommit"), info.get("CFBundleVersion"))
    if expected_commit is not None:
        actual_commit = stamp[0]
        if (not isinstance(actual_commit, str) or not re.fullmatch(r"[0-9a-f]{7,40}", actual_commit)
                or not expected_commit.startswith(actual_commit)):
            raise RuntimeError(f"signed Nightly has CMUXCommit {actual_commit!r}, expected {expected_commit}")
    if not all(stamp):
        raise RuntimeError("Nightly is missing its commit or version stamp")
    acpmux = next((app / path for path in ("Contents/Resources/bin/acpmux", "Contents/MacOS/acpmux", "Contents/Helpers/acpmux")
                   if (app / path).is_file()), None)
    if acpmux is None:
        raise RuntimeError("Nightly does not bundle acpmux")
    base = fleet.load("chat_disk_growth", HERE / "chat-disk-growth.py")
    if os.environ.get(smoke.ARM_ENV_VARIABLE):
        raise RuntimeError("refusing to read placement with launch overrides")
    if smoke.live_copies(info["CFBundleIdentifier"]):
        raise RuntimeError("refusing to launch beside a running Nightly")
    copy_app = smoke.copy_app

    with tempfile.TemporaryDirectory(prefix="chat-place-") as scratch:
        daemon = fleet.Daemon(acpmux, scratch)
        try:
            daemon.start()
            chats = dict(zip(ROLES, fleet.fill_chats(base, daemon, ROLES.values())))

            def prepare(env):
                env.update(ACPMUX_HOME=daemon.home, ACPMUX_SOCKET=daemon.sock)

            def read_placement(process, path, _env, app_copy, _out, _report):
                with (app_copy / "Contents/Info.plist").open("rb") as handle:
                    copied = plistlib.load(handle)
                if (copied.get("CMUXCommit"), copied.get("CFBundleVersion")) != stamp:
                    raise RuntimeError("source Nightly changed before the copy was launched")
                receipt.update(app_commit=stamp[0], app_version=stamp[1], app_signature=signature, app_pid=process.pid)
                peers = {role: chats[role]["session"] for role in PEERS}
                acp = base.Acp(daemon.sock, timeout=5)
                try:
                    read_tabs(path, fleet, chats, receipt,
                              lambda: start_peers(daemon, acp, peers, fleet.MAX_STREAM_SECONDS, receipt),
                              lambda: peer_snapshot(acp, peers))
                finally:
                    acp.close()
                if process.poll() is not None:
                    raise RuntimeError("signed scratch Nightly exited during the placement read")
                return []

            smoke.PREPARE_HOME = prepare
            smoke.AFTER_RENDER = read_placement
            smoke.copy_app = lambda source, root: verify_copy(copy_app, source, root, signature)
            receipt["launch_exit"] = smoke.main(["--app", str(app), "--seconds", "5", "--startup-timeout", "120"])
        finally:
            daemon.stop()
    if receipt["launch_exit"] != 0 or "all_tabs" not in receipt:
        raise RuntimeError("scratch Nightly did not complete the placement read")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group()
    source.add_argument("--app", type=Path, help="read one explicit signed Nightly bundle instead of the installed Nightly")
    source.add_argument("--dmg", help="read a signed Nightly from an exact sha256:<digest> fleet artifact")
    parser.add_argument("--expected-app-commit", help="full source commit from the candidate's build receipt (required with --dmg)")
    parser.add_argument("--reserve-measured", action="store_true", help="try the reservation fixture only on the scratch copy")
    args = parser.parse_args(argv)
    if args.dmg is not None and args.expected_app_commit is None:
        parser.error("--dmg requires --expected-app-commit")
    if args.expected_app_commit is not None and not re.fullmatch(r"[0-9a-f]{40}", args.expected_app_commit):
        parser.error("--expected-app-commit takes a full 40-character lowercase Git SHA")
    spec = importlib.util.spec_from_file_location("chats_felt_fleet", HERE / "chats-felt-fleet.py")
    fleet = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(fleet)
    receipt = {"schema": "chat-renderer-placement/v3", "kind": "placement-only",
               "policy": "reserve-measured" if args.reserve_measured else "stock"}
    try:
        refusal = fleet.fleet_refusal() if sys.platform == "darwin" else "requires a macOS fleet worker"
        if refusal:
            raise RuntimeError(refusal)
        smoke = fleet.load("fresh_home_launch_smoke", ROOT / "scripts/ci/fresh_home_launch_smoke.py")
        if args.dmg is not None:
            receipt["dmg_digest"] = args.dmg
        if args.expected_app_commit is not None:
            receipt["expected_app_commit"] = args.expected_app_commit
        with mounted_nightly(args.dmg, smoke) if args.dmg is not None else nullcontext(args.app) as app:
            run(fleet, smoke, receipt, app, expected_commit=args.expected_app_commit)
        no_load = [phase for phase in ("pair", "all_tabs")
                   if receipt.get(phase, {}).get("streams_advanced") is not True]
        if no_load:
            raise RuntimeError("four live peer streams not proven in: " + ", ".join(no_load))
        failed = [phase for phase in ("pair", "all_tabs")
                  if receipt.get(phase, {}).get("pair_exclusive") is not True]
        if failed:
            raise RuntimeError("renderer isolation not proven in: " + ", ".join(failed))
        tabs = receipt["all_tabs"]["tabs"]
        unloaded = [role for role in ("composer", *PEERS)
                    if tabs.get(role, {}).get("state") not in ("exclusive", "cohosted")]
        if unloaded:
            raise RuntimeError("expected chat pages not attributed: " + ", ".join(unloaded))
    except (OSError, RuntimeError, ValueError, KeyError, subprocess.SubprocessError) as exc:
        receipt["error"] = str(exc)
    print(json.dumps(receipt), flush=True)
    return 1 if "error" in receipt else 0


if __name__ == "__main__":
    sys.exit(main())
