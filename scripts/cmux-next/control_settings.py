"""`settings.set` on a freshly launched cmux NEXT, retried while its settings writer is not connected yet.

The app's control socket answers before the home daemon that writes cmux-next.json is connected. Until it is,
`settings.set` fails with code "unavailable" ("settings are not available", ControlError.settingsDisconnected) and
writes nothing; the same request once the daemon connects completes. A script that sets a setting right after
launch and gives up on the first "unavailable" fails before it looks at anything: the #64610 UI proof failed with
0 screens on `settings.set appearance.theme` (step 9e60f851, 2026-11-30). look-keys-readback.py had this retry as
a private helper, and the scripts that never copied it kept failing.

Every script that sends `settings.set` uses `settings_set` here; tests/test_control_settings.py
(RawSettingsSetIsRetried) fails on a script that sends it raw.

    settings_set(lambda method, params: rpc(sock, method, params, timeout=30), "appearance.theme", "Dark")

A write still refused at the bound is a daemon that never connected, not a slow one: the #64610 look then failed
three times as "settings are not available (after 55 tries, 60.1 s)", which names no cause. So the give-up reply
carries the app's own account of its daemon (`debug.daemon`: startup, connection and why, the last start's
failure), and `failure` writes it into the one line a look logs.
"""
from __future__ import annotations

import time
from typing import Any, Callable

# A cold launch on a busy fleet Mac connected its daemon within 30 s in look-keys-readback's runs; twice that
# covers a slow first launch and still ends a look that can never write settings within a minute.
READY_SECONDS = 60.0
METHOD = "settings.set"
RETRY_SECONDS = 1.0


def unavailable(error: Any) -> bool:
    """Whether a `settings.set` error is the writer not connected yet (the one a retry fixes)."""
    return isinstance(error, dict) and error.get("code") == "unavailable"


def timed_out(error: Any) -> bool:
    """Whether a `settings.set` error is a control-socket or RPC timeout (transient on a freshly launched copy)."""
    if isinstance(error, dict):
        code = str(error.get("code") or "").lower()
        message = str(error.get("message") or "").lower()
        return code in ("timeout", "timed_out") or "timed out" in message
    return isinstance(error, str) and "timed out" in error.lower()


def retryable(error: Any) -> bool:
    """Whether a `settings.set` error is transient while a freshly launched copy settles."""
    return unavailable(error) or timed_out(error)


def settings_set(call: Callable[[str, dict], dict], path: Any, value: Any, *, extra: dict | None = None,
                 seconds: float = READY_SECONDS, sleep: Callable[[float], None] = time.sleep,
                 clock: Callable[[], float] = time.monotonic) -> dict:
    """Send `settings.set` PATH = VALUE through CALL(method, params) -> reply (a dict with "error" when it fails),
    again every RETRY_SECONDS while it answers "unavailable" or times out, for at most SECONDS. Returns the last reply,
    with "attempts" and "waited_s" added, so a caller that fails on "error" names how long the writer stayed away."""
    params = {"path": path, "value": value, **(extra or {})}
    start = clock()
    attempts = 0
    while True:
        attempts += 1
        reply = call(METHOD, params)
        reply = reply if isinstance(reply, dict) else {"error": f"not a reply: {reply!r}"}
        waited = clock() - start
        if not retryable(reply.get("error")):
            return {**reply, "attempts": attempts, "waited_s": round(waited, 1)}
        if waited >= seconds:
            return {**reply, "attempts": attempts, "waited_s": round(waited, 1), "daemon": daemon_report(call)}
        sleep(RETRY_SECONDS)


def send(call: Callable[[str, dict], dict], method: str, params: dict, **bounds: Any) -> dict:
    """CALL(METHOD, PARAMS), for a step list whose method is data: a `settings.set` goes through `settings_set`, so a
    recorded step is retried like a script's own call; every other method is sent once."""
    if method != METHOD:
        return call(method, params)
    extra = {key: value for key, value in params.items() if key not in ("path", "value")}
    return settings_set(call, params.get("path"), params.get("value"), extra=extra, **bounds)


# The `debug.daemon` fields that say why a daemon is not connected (DaemonService+DebugControl.swift).
WHY_FIELDS = ("startup", "startup_error", "connection", "connection_reason", "pid", "answering")
WHY_RECOVERY = ("start_failure", "start_failure_detail", "restart_failure")


def daemon_report(call: Callable[[str, dict], dict]) -> str:
    """The app's own account of its daemon, one line: `debug.daemon`'s startup, connection and their reasons and
    the last start's failure, or why it could not say (a build without the debug hooks answers an error)."""
    try:
        reply = call("debug.daemon", {})
    except Exception as error:  # noqa: BLE001 - a diagnostic: any failure becomes its own text
        return f"debug.daemon failed: {type(error).__name__}: {error}"
    if not isinstance(reply, dict):
        return f"debug.daemon answered {reply!r}"
    if "error" in reply:
        error = reply["error"]
        if isinstance(error, dict) and error.get("code") == "method_not_found":
            # A release build (every published NIGHTLY) serves no debug.* method, and its reply's text ("this cmux
            # CLI is older than this app") blamed the copy's own bundled CLI (cmux#78225's look, 2026-12-10). The
            # public snapshot says whether the daemon connected and why not.
            return "a release build (no debug.daemon); " + topology_report(call)
        return f"debug.daemon: {error}"
    report = reply.get("result", reply)
    if not isinstance(report, dict):
        return f"debug.daemon answered {report!r}"
    parts = [f"{key}={report[key]}" for key in WHY_FIELDS if key in report]
    recovery = report.get("recovery") if isinstance(report.get("recovery"), dict) else {}
    parts += [f"{key}={recovery[key]}" for key in WHY_RECOVERY if key in recovery]
    return ", ".join(parts) or f"debug.daemon answered {report!r}"


def topology_report(call: Callable[[str, dict], dict]) -> str:
    """`snapshot.get`'s daemon_state and daemon_failure (ControlTopology+JSON.swift), served by every build."""
    try:
        reply = call("snapshot.get", {})
    except Exception as error:  # noqa: BLE001 - a diagnostic: any failure becomes its own text
        return f"snapshot.get failed: {type(error).__name__}: {error}"
    if not isinstance(reply, dict) or "error" in reply:
        return f"snapshot.get: {reply.get('error') if isinstance(reply, dict) else reply!r}"
    topology = reply.get("result", reply)
    topology = topology.get("topology", topology) if isinstance(topology, dict) else {}
    if not isinstance(topology, dict) or "daemon_state" not in topology:
        return "snapshot.get names no daemon_state"
    failed = topology.get("daemon_failure")
    return f"daemon_state={topology['daemon_state']}" + (f", daemon_failure={failed}" if failed else "")


def failure(what: str, answer: dict) -> str:
    """The one line a caller logs for a `settings_set` reply with "error": the error, how long it tried and, when
    the writer never connected, what the app says of its daemon."""
    line = f"{what}: {answer['error']} (after {answer.get('attempts')} tries, {answer.get('waited_s')} s)"
    return f"{line}; daemon: {answer['daemon']}" if answer.get("daemon") else line
