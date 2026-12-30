#!/usr/bin/env python3
"""Does a non-tip re-run of a feat-cmux-next push still run the daemon tests?

cmux-tui-artifacts.yml's daemon-policy step skips the cmux_next_ daemon tests
on a re-run (attempt > 1) of a feat-cmux-next commit that is no longer the tip
(REQUESTED-RERUN-TREE-ONLY): "the tip's window run tests the daemon". That
holds only while tip runs finish. On 2026-12-08/09 the tip runs were coalesced
or cancelled, every tree's publisher was a re-run (a same-key hand-off re-runs
the deferring run, and attempt 2 of run 48373238450 then owned tree d2abf541
and published it untested), and nothing wrote tree/<key>/daemon-tests.json.
The feat-cmux-next (acpmux) channel stayed on 50f2741973ba from 2026-12-08
11:03Z, 656 commits behind.

So the skip holds only while the channel is fresh. This prints `test` when the
channel's commit is older than --behind-minutes (the channel is stalling and
this tree may be the only one that can move it), or when the channel cannot be
read (an unreadable tip tests too, as in the step). It prints `skip` otherwise.
The reason goes to stderr. --behind-minutes 0 turns the check off (`skip`, the
old behaviour). Detector of a stall that gets past it: the 3 h lag alarm in
scripts/ci/held_channel_alarm.py / cmux-tui-channel-heal.yml (cmux#78707).

Usage: cmux_tui_rerun_daemon_policy.py [--channel-url URL] [--behind-minutes 120]
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import sys
import urllib.request
from typing import Callable

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import deadline_http  # noqa: E402

_ORIG_DEADLINE_REQUEST = deadline_http.request
_HTTP_POOL = deadline_http.ConnectionPool(max_per_host=4)

CHANNEL_URL = "https://files.cmux.com/cmux-tui/channels/feat-cmux-next.json"
DEFAULT_BEHIND_MINUTES = 120


def read_channel(url: str) -> dict:
    request = urllib.request.Request(url, headers={"User-Agent": "cmux-ci-rerun-daemon-policy/1", "Cache-Control": "no-cache"})
    if deadline_http.request is _ORIG_DEADLINE_REQUEST:
        status, body, _ = _HTTP_POOL.request(request, 15, raise_errors=True)
    else:
        status, body, _ = deadline_http.request(request, 15, raise_errors=True)
    return json.loads(body)


def parse_time(value: object) -> dt.datetime | None:
    if isinstance(value, (int, float)):
        return dt.datetime.fromtimestamp(value, dt.timezone.utc)
    if isinstance(value, str) and value:
        try:
            parsed = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
        except ValueError:
            return None
        return parsed if parsed.tzinfo else parsed.replace(tzinfo=dt.timezone.utc)
    return None


def decide(behind_minutes: int, *, read: Callable[[], dict], now: dt.datetime) -> tuple[str, str]:
    if behind_minutes <= 0:
        return "skip", "the behind check is off (--behind-minutes 0)"
    try:
        channel = read()
    except Exception as error:  # noqa: BLE001 (any read failure tests)
        return "test", f"the feat-cmux-next channel could not be read ({error}); this re-run tests"
    commit = str(channel.get("commit") or "")[:12] or "?"
    when = parse_time(channel.get("committed_at"))
    if when is None:
        return "test", f"the feat-cmux-next channel ({commit}) has no readable committed_at; this re-run tests"
    age = (now - when).total_seconds() / 60
    if age > behind_minutes:
        return "test", (
            f"the feat-cmux-next channel is on {commit}, committed {age:.0f} min ago (over {behind_minutes}); "
            "tip runs are not moving it, so this re-run tests its tree"
        )
    return "skip", f"the feat-cmux-next channel is on {commit}, committed {age:.0f} min ago (within {behind_minutes})"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--channel-url", default=CHANNEL_URL)
    raw = os.environ.get("CMUX_TUI_RERUN_TEST_BEHIND_MIN", "").strip()
    parser.add_argument("--behind-minutes", type=int, default=int(raw) if raw.lstrip("-").isdigit() else DEFAULT_BEHIND_MINUTES)
    args = parser.parse_args(argv)
    verdict, reason = decide(args.behind_minutes, read=lambda: read_channel(args.channel_url), now=dt.datetime.now(dt.timezone.utc))
    print(reason, file=sys.stderr)
    print(verdict)
    return 0


if __name__ == "__main__":
    sys.exit(main())
