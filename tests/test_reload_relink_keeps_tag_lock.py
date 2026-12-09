#!/usr/bin/env python3
"""reload.sh's live code relink re-execs reload.sh after the tag lock's owner variable was unset; the new run must be
told it already holds the lock, or it waits on its own supervisor's lock forever (a warm slot's DEV reload hung at
"==> Waiting for the active reload of tag warm-a..." after BUILD SUCCEEDED, 2026-12-08).

    python3 -m unittest tests/test_reload_relink_keeps_tag_lock.py
"""
import re
import unittest
from pathlib import Path

RELOAD = Path(__file__).resolve().parent.parent / "scripts" / "reload.sh"


class RelinkKeepsTagLock(unittest.TestCase):
    def test_every_self_exec_passes_the_lock_owner(self):
        text = RELOAD.read_text()
        execs = [m.group(0) for m in re.finditer(r'exec env (?:[^\n]*\\\n)*[^\n]*"\$SCRIPT_DIR/reload\.sh"', text)]
        self.assertTrue(execs, "reload.sh no longer re-execs itself; drop this test")
        for e in execs:
            self.assertIn("CMUX_RELOAD_TAG_LOCK_OWNER=$PPID", e, e)

    def test_the_lock_owner_check_reads_ppid(self):
        self.assertIn('"${CMUX_RELOAD_TAG_LOCK_OWNER:-}" != "$PPID"', RELOAD.read_text())


if __name__ == "__main__":
    unittest.main()
