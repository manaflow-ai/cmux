#!/usr/bin/env python3
"""One line with a NIGHTLY side copy's device hub readiness, for screen-share-vs-pair.sh app=nightly (side_hub).

    ssvp-side-hub.py VS_PY APP [--store CREDENTIALS_JSON] [--wait-s 30]

Polls the copy's `mac_screen.state` up to --wait-s for its hub to run with this device registered. The presented
leg needs that on both copies, and the account sign-in the copy was handed does not prove it: the hub starts only
once the app has an account and its device identity loads. A hub that is not up reads, beside its own row, why:
the app's `auth.status` (signed in, restoring, its error) and whether the copy traded the staged refresh token for
an access token (the token store file's keys, never a value), and the copy's own device-hub lines from the unified
log (`hub_log`): DeviceHubService says there which of its three gates kept the hub off ("device hub not started:
address ..., signed in ..., left hub ..."), or that it started and a removal (close 4001) stopped it. Those lines
are the app's public words (codes and states, never a token). Typed fields only: no device list, no account name.
Information, never a failure of the half.
"""
import argparse
import json
import subprocess
import sys
import time

HUB_KEYS = ("configured", "running", "startup_error", "restoring", "connecting", "status", "connection",
            "connection_detail", "registered", "last_error")
AUTH_KEYS = ("signed_in", "restoring", "cloud_unavailable", "error")


def rpc(vs: str, app: str, method: str, params: dict) -> dict:
    try:
        out = subprocess.run([sys.executable, "-I", vs, "app", "rpc", method, json.dumps(params), "--app", app],
                             capture_output=True, text=True, timeout=20).stdout.strip().splitlines()
        return json.loads(out[-1]) if out else {}
    except Exception as e:  # noqa: BLE001 - reported in the row, the poll goes on
        return {"error": type(e).__name__}


def clip(value):
    return value[:200] if isinstance(value, str) else value


def error_row(reply: dict):
    err = reply.get("error")
    if not err:
        return None
    return (err.get("code") if isinstance(err, dict) else None) or str(err)[:200]


def hub_row(reply: dict) -> dict:
    err = error_row(reply)
    if err:
        return {"rpc_error": err}
    return {k: clip(v) for k, v in (reply.get("hub") or {}).items() if k in HUB_KEYS}


def auth_row(reply: dict) -> dict:
    """`auth.status` as `auth_*` fields; the account's email and team never leave the copy."""
    err = error_row(reply) if not isinstance(reply.get("signed_in"), bool) else None
    if err:
        return {"auth_rpc_error": err}
    return {f"auth_{k}": clip(reply.get(k)) for k in AUTH_KEYS if reply.get(k) is not None}


def store_row(path) -> dict:
    """Whether the token store the session was staged in still exists and holds an access token (keys only)."""
    if not path:
        return {}
    try:
        with open(path) as handle:
            data = json.load(handle)
    except FileNotFoundError:
        return {"store": "missing"}
    except (OSError, ValueError) as e:
        return {"store": f"unreadable {type(e).__name__}"}
    if not isinstance(data, dict):
        return {"store": "not an object"}
    if data.get("accessToken"):
        return {"store": "refreshed"}
    # The SDK deletes the refresh token only when Stack definitively rejects it: "no tokens" is a rejected
    # session, "refresh token only" one the copy never traded (its launch restore failed or never ran).
    return {"store": "refresh token only" if data.get("refreshToken") else "no tokens"}


LOG_CATEGORIES = ("device-hub", "share-host-device")
# The auth runtime's own lines (CmuxAuthRuntime: launch restore, validation, sign-out reasons), in their own field
# (`auth_log`) so they never crowd out the hub's. Their account and error text is logged private and reads <private>.
AUTH_SUBSYSTEM, AUTH_CATEGORY = "ai.manaflow.cmux", "auth"


def app_log(app: str, minutes: float) -> dict:
    """The copy's last device-hub and share-host-device log lines (`log show`, info level, its own pids only)."""
    try:
        found = subprocess.run(["pgrep", "-f", app.rstrip("/") + "/Contents/MacOS/"], capture_output=True, text=True,
                               timeout=10).stdout.split()
    except Exception as e:  # noqa: BLE001 - reported in the row
        return {"hub_log": f"pgrep {type(e).__name__}"}
    pids = [p for p in found if p.isdigit()]
    if not pids:
        return {"hub_log": "the copy is not running"}
    categories = ", ".join(json.dumps(c) for c in LOG_CATEGORIES)
    predicate = (f'((subsystem == "com.cmuxterm.app.next" AND category IN {{{categories}}}) '
                 f'OR (subsystem == "{AUTH_SUBSYSTEM}" AND category == "{AUTH_CATEGORY}")) '
                 f'AND processIdentifier IN {{{", ".join(pids)}}}')
    try:
        out = subprocess.run(["log", "show", "--info", "--style", "ndjson", "--last", f"{int(minutes)}m",
                              "--predicate", predicate], capture_output=True, text=True, timeout=90).stdout
    except Exception as e:  # noqa: BLE001 - reported in the row
        return {"hub_log": f"log show {type(e).__name__}"}
    lines, auth, last_list = [], [], None
    for raw in out.splitlines():
        try:
            event = json.loads(raw)
        except ValueError:
            continue
        if isinstance(event, dict) and isinstance(event.get("eventMessage"), str):
            text = f"{event.get('category', '')}: {event['eventMessage']}"[:240]
            # The device list is read every few seconds: only its latest read, so it never crowds out why the hub stopped.
            if event.get("subsystem") == AUTH_SUBSYSTEM:
                auth.append(text)
            elif "device hub list read" in text:
                last_list = text
            else:
                lines.append(text)
    lines = lines[-8:] + ([last_list] if last_list else [])
    return {"hub_log": lines or "no device-hub lines (info lines may have left the log's memory)",
            "auth_log": auth[-6:] or "no auth lines"}


def ready(row: dict) -> bool:
    return bool(row.get("running") and row.get("registered"))


def line(row: dict) -> str:
    return ("ready " if ready(row) else "NOT READY ") + " ".join(f"{k}={json.dumps(v)}" for k, v in row.items())


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("vs")
    ap.add_argument("app")
    ap.add_argument("--store", default="")
    ap.add_argument("--wait-s", type=float, default=30)
    ap.add_argument("--log-minutes", type=float, default=10)
    a = ap.parse_args(argv)
    deadline, row = time.time() + a.wait_s, {}
    while True:
        row = hub_row(rpc(a.vs, a.app, "mac_screen.state", {}))
        if ready(row) or time.time() >= deadline:
            break
        time.sleep(2)  # bounded by --wait-s
    if not ready(row):
        row.update(auth_row(rpc(a.vs, a.app, "auth.status", {})))
        row.update(store_row(a.store))
        row.update(app_log(a.app, a.log_minutes))
    print(line(row))
    return 0


if __name__ == "__main__":
    sys.exit(main())
