#!/usr/bin/env python3
"""The channel heal's alarm for a tick that the GITHUB_TOKEN floor held, read with no GitHub API call.

    cd <feat-cmux-next checkout> && held_channel_alarm.py

cmux-tui-channel-heal.yml reads job_token_floor.py first, and under the floor (1500 of 5000) both heal steps were
skipped. Their lag alarms live inside those steps, so a held tick ended green and said nothing: on 2026-12-09 the
GITHUB_TOKEN pool sat at 0 from about 17:27Z and the Cloud machine channel stalled about 2 h behind a green heal.

This runs only on a held tick. It reads each channel file from files.cmux.com (Cloudflare, not the GitHub API) and
measures its lag in the local feat-cmux-next history (git, no API), the same measure as cmux_tui_channel_heal.py:
the age of the oldest first-parent commit on origin/BRANCH the channel lacks (touching PATHS, when given). Past a
channel's alarm bound it prints an ::error and the run exits 1, so a stall under a dry pool turns the run red as it
would with budget left. Under the bound it prints one ::warning naming the hold, so the skip is never silent.

Env: BRANCH (feat-cmux-next), HEAL_ALARM_MIN (180), MAC_LIVE_ALARM_MIN (180), CLOUD_ALARM_MIN (120); 0 turns one off.
"""

from __future__ import annotations

import base64
import json
import os
import subprocess
import sys
import time
import urllib.request
from collections.abc import Callable, Mapping
from typing import NamedTuple

CHANNELS_URL = "https://files.cmux.com/cmux-tui/channels"


class Channel(NamedTuple):
    name: str
    url: str
    paths: tuple[str, ...]
    bound_env: str
    bound_default: float


def channels(branch: str) -> list[Channel]:
    return [
        Channel("acpmux channel", f"{CHANNELS_URL}/{branch}.json", (), "HEAL_ALARM_MIN", 180),
        Channel("Mac live channel", f"{CHANNELS_URL}/mac-live.json", (), "MAC_LIVE_ALARM_MIN", 180),
        # The Cloud channel's lag counts cmux-tui/ changes only, as cmux_tui_channel_heal.py --cloud-machine.
        Channel("Cloud machine channel", f"{CHANNELS_URL}/cloud-machine.json", ("cmux-tui/",), "CLOUD_ALARM_MIN", 120),
    ]


def channel_commit(url: str) -> str:
    # files.cmux.com answers urllib's default User-Agent with 403 (Cloudflare 1010).
    req = urllib.request.Request(f"{url}?held={int(time.time())}", headers={"User-Agent": "cmux-ci/held-channel-alarm"})
    with urllib.request.urlopen(req, timeout=20) as resp:
        doc = json.load(resp)
    if isinstance(doc.get("payload"), str) and "commit" not in doc:  # signed: base64 payload names the commit
        doc = json.loads(base64.b64decode(doc["payload"]))
    return str(doc.get("commit") or "")


def lag_minutes(commit: str, branch: str, now: float, paths: tuple[str, ...] = ()) -> float | None:
    if not commit or subprocess.run(["git", "cat-file", "-e", f"{commit}^{{commit}}"], capture_output=True).returncode:
        return None
    out = subprocess.run(["git", "log", "--first-parent", "--format=%ct", f"{commit}..origin/{branch}",
                          *(["--", *paths] if paths else [])], text=True, capture_output=True, check=True).stdout.split()
    return (now - int(out[-1])) / 60 if out else 0.0


def check(env: Mapping[str, str], *, read: Callable[[str], str] = channel_commit,
          lag: Callable[..., float | None] = lag_minutes, now: Callable[[], float] = time.time,
          out: Callable[[str], None] = print) -> int:
    branch = env.get("BRANCH") or "feat-cmux-next"
    stamp = now()
    red, seen = [], []
    for ch in channels(branch):
        bound = float(env.get(ch.bound_env) or ch.bound_default)
        try:
            commit = read(ch.url)
        except Exception as err:  # noqa: BLE001 - one unread file must not hide the others
            out(f"::warning title={ch.name} unread::{err}")
            continue
        minutes = lag(commit, branch, stamp, ch.paths)
        if minutes is None:
            out(f"::warning title={ch.name} lag unknown::{commit[:12] or '?'} is not in the fetched {branch} history")
            continue
        seen.append(f"{ch.name} {commit[:12]} {minutes:.0f} min")
        if bound > 0 and minutes >= bound:
            red.append(ch.name)
            out(f"::error title={ch.name} stalled under the GITHUB_TOKEN floor::{ch.name} lacks {branch} commits up to "
                f"{minutes / 60:.1f} h old (alarm at {bound / 60:.1f} h) and this tick's heal was held by the floor, "
                f"so nothing reran or dispatched it. Find the drain (now q gh-quota) or heal it by hand.")
    out(f"::warning title=channel heal held by the GITHUB_TOKEN floor::no rerun or dispatch this tick; "
        f"{'; '.join(seen) or 'no channel read'}")
    return 1 if red else 0


if __name__ == "__main__":
    sys.exit(check(os.environ))
