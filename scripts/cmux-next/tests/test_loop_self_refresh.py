#!/usr/bin/env python3
"""The keep-warm agent's loop.py follows feat-cmux-next by itself.

    python3 -m unittest scripts/cmux-next/tests/test_loop_self_refresh.py
"""
import importlib.util
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "loop.py"
spec = importlib.util.spec_from_file_location("cmux_loop", SCRIPT)
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)


def sh(cwd, *argv):
    subprocess.run(argv, cwd=cwd, check=True, capture_output=True)


class SelfRefresh(unittest.TestCase):
    def checkout(self, tmp: Path, body: bytes) -> Path:
        co = tmp / "slot-a"
        co.mkdir()
        sh(co, "git", "init", "-q")
        (co / "scripts/cmux-next").mkdir(parents=True)
        (co / loop.LOOP_REPO_PATH).write_bytes(body)
        sh(co, "git", "add", "-A")
        sh(co, "git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "x")
        sh(co, "git", "update-ref", f"refs/remotes/origin/{loop.BASE_BRANCH}", "HEAD")
        return co

    def test_a_stale_copy_takes_the_fetched_tip(self):
        with tempfile.TemporaryDirectory() as t:
            tmp = Path(t)
            co = self.checkout(tmp, b"print('tip')\n")
            stable = tmp / "loop.py"
            stable.write_bytes(b"print('setup day')\n")
            self.assertIn("refreshed", loop.refresh_stable_script([co], stable))
            self.assertEqual(stable.read_bytes(), b"print('tip')\n")
            self.assertIsNone(loop.refresh_stable_script([co], stable), "same bytes: nothing to do")

    def test_a_tip_that_does_not_compile_is_never_installed(self):
        with tempfile.TemporaryDirectory() as t:
            tmp = Path(t)
            co = self.checkout(tmp, b"def broken(:\n")
            stable = tmp / "loop.py"
            stable.write_bytes(b"print('works')\n")
            self.assertIsNone(loop.refresh_stable_script([co], stable))
            self.assertEqual(stable.read_bytes(), b"print('works')\n")


if __name__ == "__main__":
    unittest.main()
