#!/usr/bin/env python3
"""A slot a push left on a branch without scripts/cmux-next goes back to the tip on refresh.

A push of `main` left a warm slot's checkout without pin-cmux-tui.sh; resolve_target ran the checkout's copy, raised
FileNotFoundError, and every keep-warm and refresh of that slot failed, so it read unhealthy for 19 h (2026-12-14).
Run: python3 scripts/cmux-next/test_loop_off_branch_refresh.py
"""
import importlib.util
import subprocess
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("cmux_next_loop", HERE / "loop.py")
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)


def sh(cwd, *argv):
    return subprocess.run(argv, cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


class OffBranchRefresh(unittest.TestCase):
    def test_checkout_without_the_resolver_targets_the_tip(self):
        with tempfile.TemporaryDirectory() as d:
            checkout, cache = Path(d) / "slot-a", Path(d) / "cache"
            checkout.mkdir()
            cache.mkdir()
            sh(checkout, "git", "init", "--quiet")
            (checkout / "README").write_text("classic main: no scripts/cmux-next\n")
            sh(checkout, "git", "add", "README")
            sh(checkout, "git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "--quiet", "-m", "main")
            tip = sh(checkout, "git", "rev-parse", "HEAD")
            sh(checkout, "git", "update-ref", f"refs/remotes/origin/{loop.BASE_BRANCH}", tip)
            p = {"checkout": checkout, "cache": cache}
            out = loop.resolve_target(p, exact_tip=False)
            self.assertEqual(out["sha"], tip)
            self.assertEqual(out["how"], "tip")
            self.assertIn("pin-cmux-tui.sh", out.get("why", ""))


if __name__ == "__main__":
    unittest.main()
