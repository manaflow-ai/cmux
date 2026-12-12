#!/usr/bin/env python3
"""run-swift-testing-suites.sh keeps its evidence folder out of the shared temp dirs.

A fleet step built CmuxNext for 63 minutes, then failed at once with
"filters.txt: No such file or directory" and ran no tests: a host disk cleaner
had removed the evidence folder (tmp.XXXXXXXXXX, made by a bare `mktemp -d`,
which on macOS always lands in the account's per-user temp dir whatever TMPDIR
says) while the build ran, because nothing had written to it for an hour.

The fake build here does to the folder its test list is written in what that
cleaner did: it removes it when it is a mktemp folder directly in a shared temp
root (TMPDIR, /tmp, macOS's DARWIN_USER_TEMP_DIR). The run must still pass.
"""
from __future__ import annotations

import os
import pathlib
import subprocess
import tempfile
import unittest

RUNNER = pathlib.Path(__file__).resolve().parents[1] / "run-swift-testing-suites.sh"
DEADLINE_SECONDS = 180

# `swift --version` and `swift package resolve` answer the binary-module guard the
# runner calls before its build; `test list` acts out the sweep, then lists one
# test; every other call (the suite run) passes.
FAKE_SWIFT = r'''#!/usr/bin/env python3
import fcntl, os, re, shutil, subprocess, sys
args = sys.argv[1:]
if args[:1] == ["--version"]:
    print("Swift version 6.2 (cmux test fake)")
    raise SystemExit(0)
if args[:2] == ["package", "resolve"]:
    raise SystemExit(0)
if "test" in args and "list" in args:
    if hasattr(fcntl, "F_GETPATH"):
        out = fcntl.fcntl(1, fcntl.F_GETPATH, bytes(1024)).split(b"\0")[0].decode()
    else:
        out = os.readlink("/proc/self/fd/1")
    roots = [os.environ.get("TMPDIR", ""), "/tmp"]
    if sys.platform == "darwin":
        roots.append(subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], capture_output=True, text=True).stdout.strip())
    roots = {os.path.realpath(r) for r in roots if r}
    folder = os.path.dirname(os.path.realpath(out))
    if os.path.dirname(folder) in roots and re.match(r"tmp\.[A-Za-z0-9]+$", os.path.basename(folder)):
        shutil.rmtree(folder)
        with open(os.environ["SWEPT_RECORD"], "w") as record:
            record.write(folder + "\n")
    print("ExampleTests.FirstSuite/testOne()")
    raise SystemExit(0)
print("Test run with 1 test passed after 0.001 seconds.")
'''


class EvidenceFolderTests(unittest.TestCase):
    def test_a_temp_dir_swept_during_the_build_keeps_the_evidence(self) -> None:
        with tempfile.TemporaryDirectory() as temp_dir:
            temp = pathlib.Path(temp_dir)
            swept = temp / "swept.txt"
            bin_dir = temp / "bin"
            bin_dir.mkdir()
            swift = bin_dir / "swift"
            swift.write_text(FAKE_SWIFT, encoding="utf-8")
            swift.chmod(0o755)
            package = temp / "ExampleTests"
            package.mkdir()
            env = {k: v for k, v in os.environ.items() if not k.startswith(("CMUX_", "CI_"))}
            env.update(PATH=f"{bin_dir}:{env.get('PATH', '/usr/bin:/bin')}", SWEPT_RECORD=str(swept),
                       CMUX_SWIFT_TEST_DIRECT="0")

            completed = subprocess.run([str(RUNNER), str(package)], cwd=temp, env=env, text=True,
                                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=DEADLINE_SECONDS)

            self.assertFalse(swept.exists(), "the evidence folder sat in a shared temp root: "
                             + (swept.read_text() if swept.exists() else ""))
            self.assertEqual(completed.returncode, 0, completed.stdout)
            self.assertIn("FirstSuite", completed.stdout)
            # The EXIT trap removes the folder it made in the package.
            self.assertEqual(sorted(p.name for p in package.glob("tmp-swift-suites.*")), [])


if __name__ == "__main__":
    unittest.main()
