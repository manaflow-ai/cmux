#!/usr/bin/env python3
"""accounts-signin-seeded-walk.py: the hosted-page origin check and the wrapper's shape (lifecycle p2)."""
from __future__ import annotations

import importlib.util
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/measure/accounts-signin-seeded-walk.py"
WRAPPER = ROOT / "scripts/measure/accounts-signin-seeded-walk.sh"


def load():
    spec = importlib.util.spec_from_file_location("asw", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class SeededWalkTests(unittest.TestCase):
    def test_hosted_page_origin_is_cmux_https_only(self):
        asw = load()
        for good in ("https://cmux.com/handler/sign-in", "https://auth.cmux.com/x?y=1", "https://cmux.com:443/a"):
            self.assertTrue(asw.cmux_https(good), good)
        for bad in ("http://cmux.com/", "https://cmux.com.evil.io/", "https://evilcmux.com/",
                    "https://user@cmux.com/", "https://cmux.com:8443/", "cmux.com/handler"):
            self.assertFalse(asw.cmux_https(bad), bad)

    def test_wrapper_never_takes_credentials_and_runs_three_passes(self):
        text = WRAPPER.read_text()
        self.assertNotIn("PASSWORD", text)
        self.assertIn("for pass in seeded relaunch signed-out", text)
        self.assertIn("CMUX_CI_SIGNIN_FILE", text)
        subprocess.run(["bash", "-n", str(WRAPPER)], check=True)


if __name__ == "__main__":
    unittest.main()
