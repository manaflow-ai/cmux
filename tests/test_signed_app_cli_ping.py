"""Exercise the signed-app ping timeout without launching an app or sampling a host process."""
from pathlib import Path
import subprocess
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "scripts/smoke-signed-app-cli.sh"


class SignedAppCliPingTests(unittest.TestCase):
    def run_ping(self, cli_status, alive_status, sample_status):
        text = SCRIPT.read_text()
        start = text.index('STEP="cmux app ping"')
        end = text.index('echo "ok: cmux app ping"', start) + len('echo "ok: cmux app ping"')
        # Execute the actual loop with deterministic, local shell doubles.
        # A slash-named Bash function intercepts the absolute sample command.
        # Keep the doubles independent of the commands' arguments.
        setup = r'''
set -euo pipefail
APP_PID=123
SOCKET_PATH=/tmp/fixture.sock
SOCKET_TIMEOUT_SECONDS=45
deadline=0
cli() { return "$CLI_STATUS"; }
kill() { return "$ALIVE_STATUS"; }
function /usr/bin/sample { echo "fixture sample: $*"; return "$SAMPLE_STATUS"; }
fail() { echo "FAIL: $*" >&2; exit 1; }
'''
        env = {"CLI_STATUS": str(cli_status), "ALIVE_STATUS": str(alive_status),
               "SAMPLE_STATUS": str(sample_status), "PATH": "/usr/bin:/bin"}
        return subprocess.run(["bash", "-c", setup + "\n" + text[start:end]],
                              env=env, capture_output=True, text=True, timeout=5)

    def test_live_unresponsive_app_is_sampled_before_failure(self):
        for sample_status in (0, 1):
            with self.subTest(sample_status=sample_status):
                result = self.run_ping(1, 0, sample_status)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn("fixture sample: 123 3 -mayDie", result.stderr)
                self.assertLess(result.stderr.index("fixture sample:"), result.stderr.index("FAIL:"))
                self.assertIn("cmux app ping did not answer within 45s", result.stderr)

    def test_success_and_dead_process_do_not_sample(self):
        good = self.run_ping(0, 0, 0)
        self.assertEqual(good.returncode, 0, good.stderr)
        self.assertIn("ok: cmux app ping", good.stdout)
        self.assertNotIn("fixture sample:", good.stderr)
        dead = self.run_ping(1, 1, 0)
        self.assertEqual(dead.returncode, 1, dead.stderr)
        self.assertIn("app exited while waiting for app ping", dead.stderr)
        self.assertNotIn("fixture sample:", dead.stderr)


if __name__ == "__main__":
    unittest.main()
