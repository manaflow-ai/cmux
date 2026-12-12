"""An isolated fresh/warm smoke must not pass a known CEF crash loop."""
import os
from pathlib import Path
import runpy
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
SMOKE = runpy.run_path(str(ROOT / "scripts/ci/fresh_home_launch_smoke.py"))
BUNDLE = "com.cmuxterm.app.nightly"
LINE = (b"[123:456:ERROR:content/browser/network_service_instance_impl.cc:656] "
        b"Network service crashed or was terminated, restarting service.\n")


class CEFNetworkServiceCrashLoopTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.log = self.home / "Library" / "Application Support" / BUNDLE / "Chromium" / "cef.log"
        self.log.parent.mkdir(parents=True)
        self.launch = time.time_ns()

    def verdict(self):
        count = SMOKE["cef_network_service_restarts"](self.home, BUNDLE, self.launch)
        return count, SMOKE["cef_crash_loop_failure"](count)

    def test_no_new_log_is_not_observed(self):
        self.assertEqual(self.verdict(), (None, None))
        self.log.write_bytes(LINE * 100)
        os.utime(self.log, ns=(self.launch - 10_000_000, self.launch - 10_000_000))
        self.assertEqual(self.verdict(), (None, None))
        self.log.rename(self.log.with_name("cef.previous.log"))
        self.assertEqual(self.verdict(), (None, None))

    def test_single_recovery_and_unrelated_messages_do_not_fail(self):
        self.log.write_bytes(LINE + LINE.replace(b"network_service_instance_impl.cc", b"other.cc") * 100)
        self.assertEqual(self.verdict(), (1, None))

    def test_known_crash_loop_is_a_failure(self):
        self.log.write_bytes(LINE * 8)
        count, failure = self.verdict()
        self.assertEqual(count, 8)
        self.assertIn("network service restarted repeatedly", failure)

    def test_large_logs_are_bounded(self):
        self.log.write_bytes(LINE * 10000)
        count, failure = self.verdict()
        self.assertGreater(count, 5)
        self.assertLess(count, 10000)
        self.assertIsNotNone(failure)


if __name__ == "__main__":
    unittest.main()
