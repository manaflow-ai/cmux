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
"""
from __future__ import annotations

import time
from typing import Any, Callable

# A cold launch on a busy fleet Mac connected its daemon within 30 s in look-keys-readback's runs; twice that
# covers a slow first launch and still ends a look that can never write settings within a minute.
READY_SECONDS = 60.0
RETRY_SECONDS = 1.0


def unavailable(error: Any) -> bool:
    """Whether a `settings.set` error is the writer not connected yet (the one a retry fixes)."""
    return isinstance(error, dict) and error.get("code") == "unavailable"


def settings_set(call: Callable[[str, dict], dict], path: Any, value: Any, *, extra: dict | None = None,
                 seconds: float = READY_SECONDS, sleep: Callable[[float], None] = time.sleep,
                 clock: Callable[[], float] = time.monotonic) -> dict:
    """Send `settings.set` PATH = VALUE through CALL(method, params) -> reply (a dict with "error" when it fails),
    again every RETRY_SECONDS while it answers "unavailable", for at most SECONDS. Returns the last reply, with
    "attempts" and "waited_s" added, so a caller that fails on "error" names how long the writer stayed away."""
    params = {"path": path, "value": value, **(extra or {})}
    start = clock()
    attempts = 0
    while True:
        attempts += 1
        reply = call("settings.set", params)
        reply = reply if isinstance(reply, dict) else {"error": f"not a reply: {reply!r}"}
        waited = clock() - start
        if not unavailable(reply.get("error")) or waited >= seconds:
            return {**reply, "attempts": attempts, "waited_s": round(waited, 1)}
        sleep(RETRY_SECONDS)
