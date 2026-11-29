"""sync_labels waits out a spent installation budget instead of failing the Labels sync run.

Run 46302705333 (Labels sync / apply on main) died on its first read: 403 "API rate limit exceeded for
installation", with the reset 9.5 minutes out. A permission 403 still fails at once.
"""
import importlib.util
import io
import sys
import unittest
import urllib.error
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("sync_labels_rl", ROOT / "scripts/ci/sync_labels.py")
SYNC = importlib.util.module_from_spec(spec)
sys.modules["sync_labels_rl"] = SYNC
spec.loader.exec_module(SYNC)


def http_error(code, headers):
    return urllib.error.HTTPError("https://api.github.com/x", code, "x", headers, io.BytesIO(b'{"message":"m"}'))


class Response(io.BytesIO):
    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False


class RateLimitTests(unittest.TestCase):
    def test_a_spent_primary_budget_waits_until_its_reset(self):
        self.assertEqual(SYNC.rate_limit_delay({"X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "1570"}, 0, now=1000), 571)

    def test_the_wait_is_capped_inside_the_job_timeout(self):
        self.assertEqual(SYNC.rate_limit_delay({"X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "99999"}, 0, now=0), SYNC.MAX_SLEEP)
        timeout = next(l for l in (ROOT / ".github/workflows/labels-sync.yml").read_text().splitlines()
                       if "timeout-minutes" in l and "MAX_SLEEP" in l)
        self.assertGreater(int(timeout.split(":")[1].split("#")[0]) * 60, SYNC.MAX_SLEEP + 120)

    def test_a_secondary_limit_trusts_retry_after(self):
        self.assertEqual(SYNC.rate_limit_delay({"Retry-After": "42"}, 0), 42)

    def test_a_permission_refusal_is_not_a_rate_limit(self):
        self.assertIsNone(SYNC.rate_limit_delay({"X-RateLimit-Remaining": "4000"}, 0))

    def test_request_retries_after_the_reset_and_returns_the_answer(self):
        calls = [http_error(403, {"X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "0"}), Response(b"[]")]

        def fake(*_a, **_k):
            r = calls.pop(0)
            if isinstance(r, Exception):
                raise r
            return r

        with mock.patch.object(SYNC.urllib.request, "urlopen", fake), mock.patch.object(SYNC.time, "sleep") as slept:
            self.assertEqual(SYNC.request("GET", "https://api.github.com/x", "t"), [])
        slept.assert_called_once()

    def test_a_permission_403_fails_without_waiting(self):
        with mock.patch.object(SYNC.urllib.request, "urlopen", side_effect=http_error(403, {"X-RateLimit-Remaining": "10"})), \
                mock.patch.object(SYNC.time, "sleep") as slept, self.assertRaises(SystemExit):
            SYNC.request("GET", "https://api.github.com/x", "t")
        slept.assert_not_called()


if __name__ == "__main__":
    unittest.main()
