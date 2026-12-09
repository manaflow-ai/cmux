"""The sidebar conformance lane of the large-session stress check (scripts/cmux-next/sidebar_conformance.py): every
sidebar capability exercised through the app's own paths and checked against a full rebuild of every row, a seeded
fuzz, a real drag, scroll anchoring, and the sidebar's counted work per change. `--lanes=sidebar` selects it."""

from __future__ import annotations

import os, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import sidebar_conformance  # noqa: E402


def run(arm) -> dict:
    return sidebar_conformance.run(arm)


def after_relaunch(arm, began) -> dict:
    """On the session the benchmark relaunched: the restored sidebar equals its rebuild (the frames on the way are the
    `sidebar_relaunch` lane's, which samples from the control socket's first answer)."""
    return sidebar_conformance.after_relaunch(arm, began)
