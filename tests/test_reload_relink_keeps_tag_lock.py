#!/usr/bin/env python3
"""reload.sh's live code relink re-execs reload.sh after the tag lock's owner variable was unset; the new run must be
told it already holds the lock, or it waits on its own supervisor's lock forever (a warm slot's DEV reload hung at
"==> Waiting for the active reload of tag warm-a..." after BUILD SUCCEEDED, 2026-12-08).

    python3 -m unittest tests/test_reload_relink_keeps_tag_lock.py
"""
import os
import re
import signal
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

RELOAD = Path(__file__).resolve().parent.parent / "scripts" / "reload.sh"
TAG_LOCK = RELOAD.parent / "lib" / "tagged-reload-lock.py"

# reload.sh's two halves of the hand-off, in a stand-in run with no build: the gate that takes the tag lock
# (scripts/reload.sh, "Serialize the complete reload") and the live code relink's self-exec after the owner
# variable was unset. RELINK_OWNER is what the relink passes: "$PPID" (reload.sh now) or "" (before #77939).
STAND_IN = r"""#!/bin/bash
if [[ "${CMUX_RELOAD_TAG_LOCK_OWNER:-}" != "$PPID" ]]; then
  exec python3 "$TAG_LOCK" "$TAG_SLUG" "$0" "$@"
fi
unset CMUX_RELOAD_TAG_LOCK_OWNER CMUX_RELOAD_TAG_LOCK_WATCHER
if [[ "${RELINKED:-0}" != 1 ]]; then
  if [[ "$PASS_OWNER" == 1 ]]; then exec env CMUX_RELOAD_TAG_LOCK_OWNER=$PPID RELINKED=1 "$0" "$@"; fi
  exec env RELINKED=1 "$0" "$@"
fi
echo "relinked run finished"
"""


class RelinkKeepsTagLock(unittest.TestCase):
    def test_every_self_exec_passes_the_lock_owner(self):
        text = RELOAD.read_text()
        execs = [m.group(0) for m in re.finditer(r'exec env (?:[^\n]*\\\n)*[^\n]*"\$SCRIPT_DIR/reload\.sh"', text)]
        self.assertTrue(execs, "reload.sh no longer re-execs itself; drop this test")
        for e in execs:
            self.assertIn("CMUX_RELOAD_TAG_LOCK_OWNER=$PPID", e, e)

    def _run_stand_in(self, pass_owner, timeout):
        with tempfile.TemporaryDirectory() as d:
            script = Path(d) / "reload-stand-in.sh"
            script.write_text(STAND_IN)
            script.chmod(0o755)
            # TMPDIR keeps the lock helper's cmux-reload-tags-<uid> directory inside this test's own directory.
            env = {**os.environ, "TMPDIR": d, "TAG_LOCK": str(TAG_LOCK), "PASS_OWNER": "1" if pass_owner else "0",
                   "TAG_SLUG": f"relink-lock-test-{os.getpid()}-{time.monotonic_ns()}"}
            env.pop("CMUX_RELOAD_TAG_LOCK_OWNER", None)
            run = subprocess.Popen([str(script)], env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                   text=True, start_new_session=True)
            try:
                out, _ = run.communicate(timeout=timeout)
                return run.returncode, out
            except subprocess.TimeoutExpired:
                os.killpg(run.pid, signal.SIGKILL)
                out, _ = run.communicate()
                return None, out

    def test_the_relink_finishes_under_the_real_tag_lock(self):
        code, out = self._run_stand_in(pass_owner=True, timeout=30)
        self.assertEqual(code, 0, out)
        self.assertIn("relinked run finished", out)
        self.assertNotIn("Waiting for the active reload", out)

    def test_without_the_owner_the_relink_waits_on_its_own_lock(self):
        # The hang this guards: the stand-in proves the lock really holds a relink that is not told it owns it.
        code, out = self._run_stand_in(pass_owner=False, timeout=5)
        self.assertIsNone(code, out)
        self.assertIn("Waiting for the active reload of tag relink-lock-test-", out)

    def test_the_lock_owner_check_reads_ppid(self):
        self.assertIn('"${CMUX_RELOAD_TAG_LOCK_OWNER:-}" != "$PPID"', RELOAD.read_text())


if __name__ == "__main__":
    unittest.main()
