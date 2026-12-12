"""The sidebar's restore after a relaunch, as a lane of the large-session stress check (it runs after the `sidebar`
lane): the app quits keeping its layout and launches again, and the sidebar is sampled from the control socket's first
answer until it is live and still (scripts/cmux-next/sidebar_conformance.py `relaunch`). `--lanes=sidebar_relaunch`."""

from __future__ import annotations

import os, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import sidebar_conformance  # noqa: E402


def run(arm) -> dict:
    return sidebar_conformance.relaunch(arm)
