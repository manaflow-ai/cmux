"""A hung webviews check is terminated before it can consume the nightly job's deadline."""
from __future__ import annotations

import os
import importlib.util
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]


def load_head_checks():
    """Load the implementation from this checkout's HEAD, below ci-stable's overlay."""
    source = subprocess.run(
        ["git", "show", "HEAD:scripts/ci/fast_gate_webviews_checks.py"],
        cwd=ROOT,
        check=True,
        capture_output=True,
        text=True,
    ).stdout
    with tempfile.NamedTemporaryFile(
        "w", encoding="utf-8", suffix=".py", dir=ROOT / "scripts/ci", delete=False
    ) as source_file:
        source_file.write(source)
        source_path = Path(source_file.name)
    try:
        spec = importlib.util.spec_from_file_location("fast_gate_webviews_checks_head", source_path)
        if spec is None or spec.loader is None:
            raise AssertionError(f"could not load {source_path}")
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
        return module
    finally:
        source_path.unlink(missing_ok=True)


checks = load_head_checks()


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
