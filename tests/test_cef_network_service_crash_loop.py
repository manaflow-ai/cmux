"""An isolated fresh/warm smoke must not pass a known CEF crash loop."""
import os
from pathlib import Path
import runpy
import tempfile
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
        # Fixture time is explicit: filesystem write timestamps can lag the wall clock.
        self.launch = 1_700_000_000_000_000_000
        self.boundary = None

    def write_log(self, data: bytes, *, fresh: bool = True) -> None:
        self.log.write_bytes(data)
        stamp = self.launch + (2_000_000_000 if fresh else -2_000_000_000)
        os.utime(self.log, ns=(stamp, stamp))

    def snapshot(self):
        self.boundary = SMOKE["cef_log_boundary"](self.home, BUNDLE)

    def verdict(self):
        count = SMOKE["cef_network_service_restarts"](self.home, BUNDLE, self.launch, self.boundary)
        return count, SMOKE["cef_crash_loop_failure"](count)

    def test_no_new_log_is_not_observed(self):
        self.assertEqual(self.verdict(), (None, None))
        self.write_log(LINE * 100, fresh=False)
        self.snapshot()
        self.assertEqual(self.verdict(), (None, None))
        self.log.rename(self.log.with_name("cef.previous.log"))
        self.assertEqual(self.verdict(), (None, None))

    def test_single_recovery_and_unrelated_messages_do_not_fail(self):
        self.write_log(LINE + LINE.replace(b"network_service_instance_impl.cc", b"other.cc") * 100)
        self.assertEqual(self.verdict(), (1, None))

    def test_known_crash_loop_is_a_failure(self):
        self.write_log(LINE * 8)
        count, failure = self.verdict()
        self.assertEqual(count, 8)
        self.assertIn("network service restarted repeatedly", failure)

    def test_large_logs_are_bounded(self):
        self.write_log(LINE * 10000)
        count, failure = self.verdict()
        self.assertGreater(count, 5)
        self.assertLess(count, 10000)
        self.assertIsNotNone(failure)


    def test_warm_append_does_not_count_old_exits(self):
        self.write_log(LINE * 4, fresh=False)
        self.snapshot()
        with self.log.open("ab") as stream:
            stream.write(LINE)
        self.assertEqual(self.verdict(), (1, None))

    def test_replaced_log_is_counted_from_zero(self):
        self.write_log(LINE * 4, fresh=False)
        self.snapshot()
        self.log.rename(self.log.with_name("cef.previous.log"))
        self.write_log(LINE * 6)
        self.assertEqual(self.verdict()[0], 6)
        self.assertIsNotNone(self.verdict()[1])

    def test_truncated_log_is_counted_from_zero(self):
        self.write_log(LINE * 8, fresh=False)
        self.snapshot()
        self.write_log(LINE * 2)
        self.assertEqual(self.verdict(), (2, None))

    def test_truncated_and_regrown_log_is_counted_from_zero(self):
        self.write_log(b"old records\n" * 20, fresh=False)
        self.snapshot()
        self.write_log(LINE * 6)
        self.assertEqual(self.verdict()[0], 6)

    def test_partial_old_line_is_not_a_new_exit(self):
        self.write_log(LINE[:-1], fresh=False)
        self.snapshot()
        with self.log.open("ab") as stream:
            stream.write(b"\n" + LINE)
        self.assertEqual(self.verdict(), (1, None))


if __name__ == "__main__":
    unittest.main()
