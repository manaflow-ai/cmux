"""The Windows cargo check installs nasm while the cmux-tui lockfile builds aws-lc-sys.

aws-lc-sys assembles its x86_64 Windows code with nasm; without it the build script panics with
`NASM command not found! Build cannot continue.` (feat-cmux-next post-merge batch run 49058508906,
cmux-tui-windows-check on a runner image without nasm). The install step's skip check and its apt list
both carry nasm, so a runner that lacks it installs it.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-tui-windows-check.yml"
LOCK = ROOT / "cmux-tui/Cargo.lock"


def install_lines(text: str) -> tuple[str, str]:
    dpkg = re.search(r"^\s*if dpkg -s ([^>\n]*gcc-mingw-w64-x86-64[^>\n]*)>/dev/null", text, re.M)
    apt = re.search(r"^\s*bash scripts/ci/apt-retry\.sh -y ([^\n]*gcc-mingw-w64-x86-64[^\n]*)$", text, re.M)
    if not dpkg or not apt:
        raise AssertionError("the MinGW install step (dpkg -s ... / apt-retry.sh -y ...) is gone")
    return dpkg.group(1), apt.group(1)


class WindowsCheckNasm(unittest.TestCase):
    def test_nasm_installed_when_aws_lc_sys_is_locked(self) -> None:
        if 'name = "aws-lc-sys"' not in LOCK.read_text(encoding="utf-8"):
            self.skipTest("cmux-tui no longer locks aws-lc-sys")
        dpkg, apt = install_lines(WORKFLOW.read_text(encoding="utf-8"))
        self.assertIn("nasm", dpkg.split(), "the skip check passes on a runner without nasm")
        self.assertIn("nasm", apt.split(), "apt does not install nasm, which aws-lc-sys needs for x86_64-pc-windows-gnu")


if __name__ == "__main__":
    unittest.main()
