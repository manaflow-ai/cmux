#!/usr/bin/env python3
"""lipo -verify_arch is called with one arch at a time in every CI script and workflow.

On the cv2 VM images lipo is llvm-lipo, which reads a second -verify_arch arch as an input file: the
cmux Release job's `lipo ghostty-cli-helper/ghostty -verify_arch arm64 x86_64` failed a good
universal helper (cmux runs 48169577968, 48193442812); the cmux side loops one arch per call
(cmux tests/test_ci_dispatch_ref_and_lipo_archs.py). This detector refuses the multi-arch form,
literal (`-verify_arch arm64 x86_64`) or through an array expansion (`-verify_arch "${archs[@]}"`),
under scripts/ and .github/.
"""
from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ARCH = r"(?:arm64e?|x86_64|i386)"
MULTI = re.compile(
    rf"-verify_arch\s+(?:{ARCH}\s+{ARCH}\b"
    r'|"?\$\{[A-Za-z_][A-Za-z0-9_]*\[[@*]\]\}"?)'
)
SCANNED = ("scripts", ".github")
SUFFIXES = {".sh", ".yml", ".yaml", ".bash", ""}


def offenders(root: Path = ROOT) -> list[str]:
    found = []
    for top in SCANNED:
        base = root / top
        if not base.is_dir():
            continue
        for path in sorted(base.rglob("*")):
            if not path.is_file() or path.suffix not in SUFFIXES:
                continue
            try:
                text = path.read_text()
            except (UnicodeDecodeError, OSError):
                continue
            for number, line in enumerate(text.splitlines(), 1):
                if line.lstrip().startswith("#"):
                    continue
                if MULTI.search(line):
                    found.append(f"{path.relative_to(root)}:{number}: {line.strip()}")
    return found


class LipoVerifyArchOnePerCall(unittest.TestCase):
    def test_pattern(self):
        for bad in ['lipo out -verify_arch arm64 x86_64', 'lipo "$o" -verify_arch "${archs[@]}"',
                    'lipo "$o" -verify_arch ${archs[*]}']:
            self.assertTrue(MULTI.search(bad), bad)
        for good in ['lipo out -verify_arch arm64', 'lipo "$o" -verify_arch "$arch"',
                     'for arch in arm64 x86_64; do lipo out -verify_arch "$arch"; done',
                     'lipo out -verify_arch $arch;']:
            self.assertFalse(MULTI.search(good), good)

    def test_no_multi_arch_verify_in_ci(self):
        self.assertEqual(offenders(), [], "lipo -verify_arch takes one arch per call; loop over the archs")


if __name__ == "__main__":
    sys.exit(unittest.main())
