#!/usr/bin/env python3
"""reload.sh's live code relink re-execs reload.sh while fd 1 and 2 point at the reload log. The new run starts with
`exec 3>&1 4>&2`, so unless the old run hands the caller's stdout and stderr back first, the new run's summary
("App path:") and its failure report go into the log and the caller sees a silent exit 0. Every reload-build.yml DEV
build failed "could not locate built app" this way (run 48240821215, 2026-12-09).

    python3 -m unittest tests/test_reload_relink_keeps_output.py
"""
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

RELOAD = Path(__file__).resolve().parent.parent / "scripts" / "reload.sh"

# The shape of reload.sh's output handling: fd 3/4 keep the caller's streams, the body goes to the log, the summary
# goes back to the caller, and a relink re-execs the script once.
SCRATCH = r'''#!/usr/bin/env bash
set -euo pipefail
log="$LOGDIR/run-${RELINK:-0}.log"
exec 3>&1 4>&2
exec >>"$log" 2>&1
finalize() { local rc=$?; trap - EXIT; exec 1>&3 2>&4; echo "App path:"; echo "  /built/${RELINK:-0}.app"; exit "$rc"; }
trap finalize EXIT
echo "==> reload starting (log: $log)" >&3
echo "body output"
if [[ "${RELINK:-0}" != "1" ]]; then
  RESTORE
  exec env RELINK=1 "$0"
fi
'''


def run_scratch(restore: str) -> subprocess.CompletedProcess:
    tmp = Path(tempfile.mkdtemp())
    script = tmp / "reload.sh"
    script.write_text(SCRATCH.replace("RESTORE", restore))
    script.chmod(0o755)
    return subprocess.run([str(script)], env={"PATH": "/usr/bin:/bin", "LOGDIR": str(tmp)},
                          capture_output=True, text=True, timeout=30)


class RelinkKeepsOutput(unittest.TestCase):
    def test_every_self_exec_hands_the_callers_streams_back(self):
        lines = RELOAD.read_text().splitlines()
        execs = [i for i, line in enumerate(lines) if re.match(r"\s*exec env ", line)
                 and any('"$SCRIPT_DIR/reload.sh"' in l for l in lines[i:i + 3])]
        self.assertTrue(execs, "reload.sh no longer re-execs itself; drop this test")
        for i in execs:
            before = "\n".join(lines[max(0, i - 3):i])
            self.assertIn("exec 1>&3 2>&4", before, f"reload.sh:{i + 1} re-execs with fd 1/2 still on the log")

    def test_the_relinked_runs_summary_reaches_the_caller(self):
        result = run_scratch("exec 1>&3 2>&4 3>&- 4>&-")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("/built/1.app", result.stdout)

    def test_without_the_hand_back_the_summary_is_lost(self):
        # The bug as it was: the caller sees exit 0 and no App path.
        result = run_scratch(":")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("App path:", result.stdout)


if __name__ == "__main__":
    unittest.main()
