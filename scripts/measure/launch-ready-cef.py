#!/usr/bin/env python3
"""launch-ready-cef.py: one launch-ready LR-RUN row (JSON on stdin) with Chromium's start added to its marks, from the
app's own unified log line `CEF ready trigger=... load=... map=... initialize=...` (CEFRuntime.finishStart), printed
as the same row (JSON) on stdout. launch-ready.sh engines= and keychain=real run it after launch.

Marks added, in ms from the app's process start (the clock of every other mark): cef.ready (the log line, as
CefInitialize returned) and cef.initialize_start (cef.ready less CefInitialize's duration); and durations, in ms:
cef.initialize_dur (CefInitialize on the main thread), cef.load_dur (the shim and framework load) and cef.map_dur (the
framework map). cef_started is true when the launch logged the line, false when Chromium never started before the
quit, and the line's trigger is cef_trigger. A release build serves no `debug.cef`, so the log is the one source.

The row's pid and start_epoch_ms pick the launch; `log show` reads the store, so this runs after the app quit.
The setup and verify subcommands run in the app's Aqua session and scope security to its disposable home.
"""
import datetime
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys

DURATION = re.compile(r"\b(load|map|initialize)=([0-9.eE+-]+) seconds")
TRIGGER = re.compile(r"trigger=(\S+)")


def main() -> int:
    if len(sys.argv) > 1:
        return bench_keychain(*sys.argv[1:])
    row = json.loads(sys.stdin.read())
    pid, start = row.get("pid"), row.get("start_epoch_ms")
    if not pid or not start:
        print(json.dumps(row))
        return 0
    since = datetime.datetime.fromtimestamp(start / 1000 - 1).strftime("%Y-%m-%d %H:%M:%S")
    predicate = f'processID == {int(pid)} AND subsystem == "com.cmuxterm.app.next" AND category == "cef"'
    try:
        shown = subprocess.run(["/usr/bin/log", "show", "--style", "ndjson", "--info", "--start", since,
                                "--predicate", predicate], capture_output=True, text=True, timeout=120)
    except (OSError, subprocess.TimeoutExpired) as error:
        row["cef_log_error"] = str(error)
        print(json.dumps(row))
        return 0
    if shown.returncode != 0:  # unread is not "never started"
        row["cef_log_error"] = f"log show exited {shown.returncode}: {shown.stderr.strip()[:300]}"
        print(json.dumps(row))
        return 0
    print(json.dumps(add_marks(row, shown.stdout)))
    return 0


def bench_keychain(action: str, home: str, bundle: str = "") -> int:
    home = Path(home).resolve()
    keychain = home / "Library" / "Keychains" / "login.keychain-db"
    env = {"HOME": str(home), "CFFIXED_USER_HOME": str(home), "USER": os.environ.get("USER", ""),
           "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"}
    # launch-ready.sh copies the smoke helper beside this script before checking out the two arms.
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    import fresh_home_launch_smoke as smoke

    def security(*args: str) -> str:
        return subprocess.run(["/usr/bin/security", *args], env=env, capture_output=True, text=True,
                              check=True, timeout=30, start_new_session=True).stdout

    try:
        if action == "setup":
            smoke.login_keychain(env)
        for command in ("default-keychain", "list-keychains"):
            paths = shlex.split(security(command, "-d", "user"))
            if [Path(path).resolve() for path in paths] != [keychain]:
                raise smoke.CannotRun(f"{command} did not resolve solely to the disposable login keychain")
        if action == "verify":
            # With no -g or -w, this asks only whether the item exists. The explicit path rules out a match
            # from the account's keychain and leaves the secret unread.
            security("find-generic-password", "-s", "cmux Safe Storage", "-a", bundle, str(keychain))
    except (smoke.CannotRun, OSError, subprocess.SubprocessError) as error:
        print(f"LR-FAIL keychain {action}: {error}", file=sys.stderr)
        return 1
    print(f"LR-KEYCHAIN {action} {bundle or str(keychain)}")
    return 0


def add_marks(row: dict, ndjson: str) -> dict:
    """ROW with Chromium's start from `log show --style ndjson` output NDJSON (the launch's first `CEF ready` line)."""
    start = row["start_epoch_ms"]
    ready = None
    for line in ndjson.splitlines():
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            event = json.loads(line)
        except ValueError:
            continue
        message = event.get("eventMessage") or ""
        if message.startswith("keychain item: "):
            row["cef_keychain_outcome"] = message.removeprefix("keychain item: ")
        if message.startswith("CEF ready"):
            ready = event
            break
    row["cef_started"] = ready is not None
    if ready is not None:
        message = ready["eventMessage"]
        stamp = datetime.datetime.strptime(ready["timestamp"], "%Y-%m-%d %H:%M:%S.%f%z").timestamp() * 1000
        marks = row.setdefault("marks", {})
        marks.setdefault("cef.ready", round(stamp - start, 1))
        durations = {name: float(value) * 1000 for name, value in DURATION.findall(message)}
        for name, ms in durations.items():
            marks.setdefault(f"cef.{name}_dur", round(ms, 1))
        if "initialize" in durations:
            marks.setdefault("cef.initialize_start", round(stamp - start - durations["initialize"], 1))
        trigger = TRIGGER.search(message)
        row["cef_trigger"] = trigger.group(1) if trigger else None
    return row


if __name__ == "__main__":
    sys.exit(main())
