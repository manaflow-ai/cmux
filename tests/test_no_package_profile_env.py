"""No script or workflow sets a CARGO_PROFILE_<NAME>_PACKAGE_<PKG>_<KEY> environment variable.

cargo reads no environment variable for a `[profile.NAME.package.PKG]` entry: such a variable is ignored
without a warning (rustc 1.95 / cargo 1.95, checked 2026-12-08 on a two-crate workspace: neither
CARGO_PROFILE_DEV_PACKAGE_FOO_CODEGEN_UNITS nor ..._foo_... changed foo's `-C codegen-units`; a
`--config profile.dev.package.foo.codegen-units=16` argument did). scripts/ci/cmux-next-daemon-tests.sh
exported CARGO_PROFILE_DEV_PACKAGE_ACPMUX_DEBUG and ..._CODEGEN_UNITS as its memory fix, and neither ever
reached acpmux. Pass a per-package setting as a `--config` argument (cmuxterm-hq
docs/handbook/release-build-is-one-thread.md, "Rule"). Reading such a variable as a caller's knob is fine.
"""
from __future__ import annotations

import re
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# An assignment: `export X=`, `X=` at a word start, a YAML `X:` env key, a Python env["X"] = / setdefault("X".
NAME = r"CARGO_PROFILE_[A-Z0-9_]+_PACKAGE_[A-Za-z0-9_]+"
ASSIGN = re.compile(
    rf"(?:^|[\s;(])(?:export\s+)?{NAME}=|^\s*{NAME}\s*:|\[\s*[\"']{NAME}[\"']\s*\]\s*=|setdefault\(\s*[\"']{NAME}[\"']"
)


def tracked(*pathspecs: str) -> list[Path]:
    out = subprocess.run(["git", "-C", str(ROOT), "ls-files", "-z", "--", *pathspecs],
                         capture_output=True, text=True, check=True).stdout
    return [ROOT / p for p in out.split("\0") if p]


class NoPackageProfileEnvTest(unittest.TestCase):
    def test_no_script_sets_a_package_profile_variable(self):
        offenders = []
        for path in tracked("scripts", ".github", "tools", "cmux-tui/scripts"):
            if path.suffix not in {".sh", ".yml", ".yaml", ".py", ""} or path.name == Path(__file__).name:
                continue
            try:
                text = path.read_text(encoding="utf-8")
            except (UnicodeDecodeError, OSError):
                continue
            for number, line in enumerate(text.splitlines(), 1):
                if line.lstrip().startswith("#"):
                    continue
                if ASSIGN.search(line):
                    offenders.append(f"{path.relative_to(ROOT)}:{number}: {line.strip()}")
        self.assertEqual(offenders, [], "cargo ignores these; pass --config profile.NAME.package.PKG.KEY=V instead")

    def test_the_pattern_finds_an_export(self):
        self.assertTrue(ASSIGN.search('export CARGO_PROFILE_DEV_PACKAGE_ACPMUX_DEBUG="0"'))
        self.assertTrue(ASSIGN.search("          CARGO_PROFILE_RELEASE_PACKAGE_acpmux_CODEGEN_UNITS: 16"))
        self.assertTrue(ASSIGN.search('env["CARGO_PROFILE_RELEASE_PACKAGE_FOO_LTO"] = "off"'))
        self.assertFalse(ASSIGN.search('--config "x=${CARGO_PROFILE_DEV_PACKAGE_ACPMUX_DEBUG:-0}"'))
        self.assertFalse(ASSIGN.search("export CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16"))


if __name__ == "__main__":
    unittest.main()
