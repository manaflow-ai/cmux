"""scripts/ci/build_result.py pack takes its paths after the options on every python3 the runners have.

The workflow runs `build_result.py pack --dir D --key K dist [x.dSYM]`. On Python before 3.12 plain parse_args refused
"dist" as unrecognized (exit 2), so every Linux leg's pack failed and no Linux leg stored a result (cmux job
148474318217, 2026-12-09). Each python3.N on PATH runs it.
"""
from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/build_result.py"
COMMIT = "a" * 40


def pythons() -> list[str]:
    found = [sys.executable]
    for minor in range(8, 16):
        path = shutil.which(f"python3.{minor}")
        if path and path not in found:
            found.append(path)
    return found


class PackPathsAfterOptions(unittest.TestCase):
    def test_pack_then_unpack_on_every_python(self):
        for python in pythons():
            with self.subTest(python=python), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                (root / "dist").mkdir()
                (root / "dist/cmux").write_text("bin", encoding="utf-8")
                (root / "x.dSYM").mkdir()
                (root / "x.dSYM/info").write_text("sym", encoding="utf-8")
                env = {**os.environ, "BUILD_RESULT_COMMIT": COMMIT, "GITHUB_OUTPUT": str(root / "out")}
                run = lambda *a: subprocess.run([python, "-I", str(SCRIPT), *a], cwd=root, env=env,  # noqa: E731
                                                capture_output=True, text=True)
                packed = run("pack", "--dir", str(root / "store"), "--key", "k", "dist", "x.dSYM")
                self.assertEqual(packed.returncode, 0, packed.stderr)
                self.assertIn("stored 2 files", packed.stdout)
                shutil.rmtree(root / "dist")
                unpacked = run("unpack", "--dir", str(root / "store"), "--key", "k", "--root", str(root))
                self.assertEqual(unpacked.returncode, 0, unpacked.stderr)
                self.assertIn("hit=true", (root / "out").read_text(encoding="utf-8"))
                self.assertEqual((root / "dist/cmux").read_text(encoding="utf-8"), "bin")

    def test_main_parses_intermixed(self):
        self.assertIn("parse_intermixed_args(argv)", SCRIPT.read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
