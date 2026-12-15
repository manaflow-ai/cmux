"""A hung webviews check is terminated before it can consume the nightly job's deadline."""
from __future__ import annotations

import os
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
import fast_gate_webviews_checks as checks  # noqa: E402


class WebviewsCheckTimeout(unittest.TestCase):
    def test_hung_check_is_terminated_with_a_diagnostic(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            webviews = root / "webviews"
            webviews.mkdir()
            fake_bin = root / "bin"
            fake_bin.mkdir()
            fake_bun = fake_bin / "bun"
            fake_bun.write_text("#!/bin/sh\nsleep 30\n")
            fake_bun.chmod(0o755)
            started = time.monotonic()
            with mock.patch.dict(os.environ, {"PATH": f"{fake_bin}:{os.environ['PATH']}",
                                               "WEBVIEWS_CHECK_TIMEOUT_SECONDS": "1"}):
                code, output = checks.run_check_now(webviews, "check:fixed-waits")
            elapsed = time.monotonic() - started

        self.assertEqual(code, 124)
        self.assertIn("webviews check:fixed-waits timed out after 1s; terminated its process group", output)
        self.assertLess(elapsed, 5)


if __name__ == "__main__":
    unittest.main()
