#!/usr/bin/env python3
"""playwright-install.sh passes --with-deps only as root or where `sudo -n true` succeeds.

On self-hosted runners without passwordless sudo, `playwright install --with-deps` failed every time with
"sudo: I'm sorry runner. I'm afraid I can't do that" before any test ran.
"""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "playwright-install.sh"


class PlaywrightInstall(unittest.TestCase):
    def run_with_sudo(self, sudo_exit: int) -> subprocess.CompletedProcess[str]:
        tmp = Path(tempfile.mkdtemp())
        bin_dir = tmp / "bin"
        cli = tmp / "work" / "node_modules" / ".bin"
        bin_dir.mkdir()
        cli.mkdir(parents=True)
        (cli / "playwright").write_text('#!/bin/sh\necho "playwright $*"\n')
        (cli / "playwright").chmod(0o755)
        (bin_dir / "sudo").write_text(f"#!/bin/sh\nexit {sudo_exit}\n")
        (bin_dir / "sudo").chmod(0o755)
        env = {**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}"}
        return subprocess.run(["bash", str(SCRIPT), "chromium", "webkit"], cwd=tmp / "work", env=env,
                              capture_output=True, text=True, check=True)

    @unittest.skipIf(os.geteuid() == 0, "root always gets --with-deps")
    def test_without_sudo_skips_os_deps_and_says_so(self) -> None:
        out = self.run_with_sudo(1).stdout.splitlines()
        self.assertEqual(out[-1], "playwright install chromium webkit")
        self.assertEqual(sum("skipping OS dependencies" in line for line in out), 1)

    def test_with_passwordless_sudo_installs_os_deps(self) -> None:
        out = self.run_with_sudo(0).stdout.splitlines()
        self.assertEqual(out, ["playwright install --with-deps chromium webkit"])


if __name__ == "__main__":
    unittest.main()
