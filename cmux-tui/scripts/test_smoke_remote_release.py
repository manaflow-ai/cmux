#!/usr/bin/env python3
"""The release smoke waits for a slow daemon's Unix link instead of failing.

A loaded CI runner can take more than ten seconds to start the release daemon
(run 48410365530 failed with "release daemon did not publish its Unix link"
while the daemon was still alive). This test runs the smoke script against a
fake binary that publishes its link after 11 seconds.
"""
from __future__ import annotations

import os
import shutil
import stat
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "smoke-remote-release.sh"

FAKE = textwrap.dedent(
    """\
    #!/usr/bin/env bash
    set -euo pipefail
    if [[ "$1 $2" == "server start" ]]; then
      link=""
      while [[ $# -gt 0 ]]; do
        [[ "$1" == "--remote-link-socket" ]] && link="$2"
        shift
      done
      sleep "${FAKE_LINK_DELAY:-11}"
      exec python3 -c 'import socket, sys, time
    s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(1); time.sleep(600)' "$link"
    fi
    if [[ "$1 $2" == "remote rpc" ]]; then
      echo '{"type":"capabilities","capabilities":[]}'
      exit 0
    fi
    exit 3
    """
)


@unittest.skipUnless(shutil.which("timeout") and os.name == "posix", "needs GNU timeout")
class SlowDaemonLinkTest(unittest.TestCase):
    def test_a_daemon_that_publishes_after_eleven_seconds_passes(self) -> None:
        with tempfile.TemporaryDirectory(prefix="smk") as tmp:
            fake = Path(tmp) / "cmux-tui"
            fake.write_text(FAKE)
            fake.chmod(fake.stat().st_mode | stat.S_IXUSR)
            env = dict(os.environ, TMPDIR="/tmp")
            result = subprocess.run(
                ["bash", str(SCRIPT), str(fake)],
                capture_output=True,
                text=True,
                env=env,
                timeout=120,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn("did not publish its Unix link", result.stderr)


if __name__ == "__main__":
    unittest.main()
