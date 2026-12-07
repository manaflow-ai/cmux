"""The sidebar conformance lane of the large-session stress check (scripts/cmux-next/sidebar_conformance.py): every
sidebar capability exercised through the app's own paths and checked against a full rebuild of every row, a seeded
fuzz, a real drag, scroll anchoring, and the sidebar's counted work per change. `--lanes=sidebar` selects it."""

from __future__ import annotations

import os, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import sidebar_conformance  # noqa: E402


def run(arm) -> dict:
    return sidebar_conformance.run(arm)
