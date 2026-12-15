"""build-xcframework.sh finds cargo when the runner's PATH has none (hermetic).

2026-12-14: a build on a Mac with Homebrew's rustup on PATH (its cargo proxy sits in the keg) and ~/.cargo/bin off
PATH died "build-xcframework.sh: line 93: cargo: command not found". The script now puts the
first directory holding a cargo proxy on PATH, and names what is missing when there is none.
"""
from pathlib import Path
import os
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "cmux-next-ios/rust/scripts/build-xcframework.sh"


def block():
    text = SCRIPT.read_text()
    start = text.index("# --- cargo on PATH")
    return text[start:text.index("# --- end cargo on PATH", start)]


class CargoPathTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="cmux-ffi-cargo-")
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.home = self.tmp / "home"
        self.home.mkdir()
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        # Only the tools the block calls, so a host's own /usr/bin/cargo (a Linux pool VM has one) stays out of sight.
        self.tools = self.tmp / "tools"
        self.tools.mkdir()
        for name in ("dirname", "readlink"):
            os.symlink(shutil.which(name), self.tools / name)

    def exe(self, path, body="exit 0"):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("#!/bin/bash\n" + body + "\n")
        path.chmod(0o755)
        return path

    def found(self, extra_env=None):
        script = "set -euo pipefail\n" + block() + 'command -v cargo\n'
        env = {"PATH": f"{self.bin}:{self.tools}", "HOME": str(self.home)}
        env.update(extra_env or {})
        return subprocess.run([shutil.which("bash"), "-c", script], env=env, capture_output=True, text=True)

    def test_cargo_already_on_path_is_kept(self):
        cargo = self.exe(self.bin / "cargo")
        self.exe(self.home / ".cargo/bin/cargo")
        out = self.found()
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertEqual(out.stdout.strip(), str(cargo))

    def test_home_cargo_bin_off_path_is_added(self):
        cargo = self.exe(self.home / ".cargo/bin/cargo")
        out = self.found()
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertEqual(out.stdout.strip(), str(cargo))

    def test_cargo_home_wins_over_home(self):
        self.exe(self.home / ".cargo/bin/cargo")
        cargo = self.exe(self.tmp / "cargo-home/bin/cargo")
        out = self.found({"CARGO_HOME": str(self.tmp / "cargo-home")})
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertEqual(out.stdout.strip(), str(cargo))

    def test_the_proxy_beside_a_linked_homebrew_rustup(self):
        keg = self.tmp / "Cellar/rustup/1.29.3/bin"
        rustup = self.exe(keg / "rustup")
        cargo = self.exe(keg / "cargo")
        os.symlink(rustup, self.bin / "rustup")
        out = self.found()
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertEqual(Path(out.stdout.strip()).resolve(), cargo.resolve())

    def test_no_cargo_anywhere_names_it_and_exits_127(self):
        out = self.found()
        self.assertEqual(out.returncode, 127)
        self.assertIn("no cargo on PATH", out.stderr)


if __name__ == "__main__":
    unittest.main()
