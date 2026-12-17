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
finalize() {
  local rc=$?
  trap - EXIT
  exec 1>&3 2>&4
  echo "App path:"
  echo "  /built/${RELINK:-0}.app"
  if (( rc != 0 )); then echo "relink failed" >&2; fi
  exit "$rc"
}
trap finalize EXIT
echo "==> reload starting (log: $log)" >&3
echo "body output"
if [[ "${RELINK:-0}" != "1" ]]; then
  RESTORE
  exec env RELINK=1 "$0"
fi
if [[ "${FAIL_AFTER_RELINK:-0}" == "1" ]]; then exit 7; fi
'''


def run_scratch(restore: str, fail: bool = False) -> subprocess.CompletedProcess:
    with tempfile.TemporaryDirectory(prefix="reload-relink-") as tmp:
        script = Path(tmp) / "reload.sh"
        script.write_text(SCRATCH.replace("RESTORE", restore))
        script.chmod(0o755)
        return subprocess.run([str(script)], env={"PATH": "/usr/bin:/bin", "LOGDIR": tmp,
                                                  "FAIL_AFTER_RELINK": "1" if fail else "0"},
                              capture_output=True, text=True, timeout=30)


class RelinkKeepsOutput(unittest.TestCase):
    def test_log_watcher_releases_both_caller_pipes(self):
        source = RELOAD.read_text()
        watcher = source[source.index("exec 3>&1 4>&2"):source.index("reload_finalize() {")]
        # Probe from the first sleep. An inherited writer delays EOF even after
        # finalize kills the watcher shell. Avoid a wall-clock assertion.
        script = r'''
set -eu
RELOAD_LOG=reload.log
sleep() {
  { echo leaked >&3; } 2>/dev/null || true
  { echo leaked >&4; } 2>/dev/null || true
  exit 0
}
''' + watcher + r'''
wait "$RELOAD_LOG_WATCHER_PID"
echo summary >&3
echo diagnostic >&4
'''
        with tempfile.TemporaryDirectory() as tmp:
            result = subprocess.run(["bash", "-c", script], cwd=tmp, check=True,
                                    capture_output=True, text=True, timeout=10)
        self.assertEqual((result.stdout, result.stderr), ("summary\n", "diagnostic\n"))

    def test_every_self_exec_hands_the_callers_streams_back(self):
        lines = RELOAD.read_text().splitlines()
        execs = [i for i, line in enumerate(lines) if re.match(r"\s*exec env ", line)
                 and any('"$SCRIPT_DIR/reload.sh"' in l for l in lines[i:i + 3])]
        self.assertTrue(execs, "reload.sh no longer re-execs itself; drop this test")
        for i in execs:
            # A comment or quoted string is not a handoff. Require the last
            # non-comment statement before the self-exec to restore both streams;
            # an intervening redirect would send them back to the log.
            before = [line.strip() for line in lines[max(0, i - 3):i]
                      if line.strip() and not line.lstrip().startswith("#")]
            handoff = before[-1] if before else ""
            self.assertRegex(handoff, r"^exec[ \t]+1>&3[ \t]+2>&4(?:[ \t]+3>&-[ \t]+4>&-)?(?:[ \t]+#.*)?$",
                             f"reload.sh:{i + 1} re-execs without an immediately preceding caller-stream handoff")

    def test_the_relinked_runs_summary_reaches_the_caller(self):
        result = run_scratch("exec 1>&3 2>&4 3>&- 4>&-")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("/built/1.app", result.stdout)

    def test_without_the_hand_back_the_summary_is_lost(self):
        # The bug as it was: the caller sees exit 0 and no App path.
        result = run_scratch(":")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("App path:", result.stdout)

    def test_the_relinked_failure_report_reaches_the_caller(self):
        result = run_scratch("exec 1>&3 2>&4 3>&- 4>&-", fail=True)
        self.assertEqual(result.returncode, 7)
        self.assertIn("relink failed", result.stderr)

    def test_without_hand_back_the_failure_report_is_lost(self):
        result = run_scratch(":", fail=True)
        self.assertEqual(result.returncode, 7)
        self.assertNotIn("relink failed", result.stderr)


if __name__ == "__main__":
    unittest.main()
