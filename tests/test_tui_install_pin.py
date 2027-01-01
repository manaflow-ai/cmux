#!/usr/bin/env python3
"""The pinned install command (cmuxterm-hq docs/design/linux-signed-packages.md, sections 4 and 8).

- cmux-tui/scripts/install-static-pin.py's check passes on this tree: the immutable
  web/public/tui/install-static/<sha256>.sh equals web/public/tui/install-static.sh, every app and CLI
  site pins that sha256, README.md's commit and sha256 match the script at that commit (git show), and
  no doc or app string offers a bare `curl ... install-static.sh | sh` for cmux.
- The detector finds the bare forms and passes the pinned ones.
- README.md's command runs the script only when it matches the pin (sha256sum on Linux, shasum -a 256
  where sha256sum is missing, as on a Mac), and removes its folder either way.
"""
from __future__ import annotations

import hashlib
import importlib.util
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
TOOL = ROOT / "cmux-tui/scripts/install-static-pin.py"
SCRIPT = ROOT / "web/public/tui/install-static.sh"
README = ROOT / "README.md"
# The pin sites the tool checks (named here so a change to any of them runs this test).
COVERS = (
    "Packages/macOS/CmuxNext/Sources/CmuxNextServer/AddDevice/AddDevicePlatform.swift",
    "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileModel/MachineInvite.swift",
    "cmux-tui/crates/acpmux/src/cli/pairing.rs",
    "web/app/lib/install-static-pin.ts",
    "web/data/next-docs/pages.ts",
    "web/app/[locale]/(landing)/tui/install-tabs.tsx",
)

spec = importlib.util.spec_from_file_location("install_static_pin", TOOL)
pin = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pin)


class TreeIsPinned(unittest.TestCase):
    def test_the_check_passes(self) -> None:
        run = subprocess.run([sys.executable, "-I", str(TOOL)], capture_output=True, text=True)
        self.assertEqual(run.returncode, 0, run.stderr)

    def test_the_tool_checks_every_site_named_here(self) -> None:
        self.assertTrue(set(pin.SITES) <= set(COVERS))

    def test_the_immutable_copy_is_the_script(self) -> None:
        data = SCRIPT.read_bytes()
        copy = ROOT / pin.ARCHIVE / f"{hashlib.sha256(data).hexdigest()}.sh"
        self.assertEqual(copy.read_bytes(), data)


class Detector(unittest.TestCase):
    # Built from parts so this file is not itself a bare line the check finds.
    PIPE = "| "
    BARE = [
        f"curl -fsSL https://cmux.com/tui/install-static.sh {PIPE}sh",
        f"curl -fsSL https://cmux.com/tui/install.sh {PIPE}sh -s -- --server",
        f"`curl -fsSL https://cmux.com/tui/install-static.sh {PIPE}CMUX_HOST=1 sh`",
        f'"curl -fsSL https://cmux.com/tui/install-static.sh {PIPE}sh && ~/.cmux/bin/cmux pair X"',
        f"curl -fsSL https://raw.githubusercontent.com/manaflow-ai/cmux/main/web/public/tui/install-static.sh {PIPE}bash",
    ]
    PINNED = [
        'd="$(mktemp -d)" && curl -fsSL https://cmux.com/tui/install-static/' + "a" * 64 + '.sh -o "$d/install.sh"'
        ' && echo "' + "a" * 64 + '  $d/install.sh" | $(command -v sha256sum || echo shasum -a 256) -c -'
        ' && sh "$d/install.sh"; rm -rf "$d"',
        "curl -fsSL https://claude.ai/install.sh | bash",
        "curl -fsSL https://cmux.com/coderouter/install.sh | sh",
        "the bare https://cmux.com/tui/install-static.sh keeps working",
    ]

    def test_bare_lines_are_found(self) -> None:
        for line in self.BARE:
            self.assertTrue(pin.bare_lines(line), line)

    def test_pinned_and_other_lines_pass(self) -> None:
        for line in self.PINNED:
            self.assertEqual(pin.bare_lines(line), [], line)

    def test_every_line_names_stdin_for_the_check(self) -> None:
        """A Mac's /sbin/sha256sum answers a bare `-c` with its usage: until 2026-12-25 no shown line worked there."""
        lines = 0
        for site in (*pin.SITES, pin.README):
            for rest in re.findall(r"echo shasum -a 256\) (.{4})", (ROOT / site).read_text()):
                lines += 1
                self.assertEqual(rest, "-c -", site)
        self.assertGreaterEqual(lines, 4)

    def test_a_wrapped_pin_constant_reads(self) -> None:
        text = 'const INSTALL_STATIC_SHA256: &str =\n    "' + "b" * 64 + '";\n'
        self.assertEqual(pin.PIN.findall(text), ["b" * 64])

    def test_the_readme_pin_reads(self) -> None:
        commit, digest = pin.readme_pin(README.read_text())
        self.assertEqual((len(commit), len(digest)), (40, 64))


class ServedAddresses(unittest.TestCase):
    """`--served`: what the publishing step asks of the live addresses (no network here: a dict answers)."""

    FINGERPRINT = "A" * 40
    SCRIPT_WITH_ARCHIVE = (f'archive_keyring_url="{pin.KEYRING_URL}"\n'
                           f'archive_key_fingerprint="{FINGERPRINT}"\n')

    def archive(self, script: str, gone: str = "", fingerprints=(FINGERPRINT,)) -> list[str]:
        live = {url: b"x" for url in (pin.KEYRING_URL, *pin.REPOSITORY_URLS) if url != gone}
        return pin.archive_errors(script, live.get, lambda _keyring: list(fingerprints))

    def test_a_script_that_names_no_archive_asks_for_none(self) -> None:
        self.assertEqual(pin.archive_errors("files_base=https://files.cmux.com/cmux-tui", {}.get, None), [])

    def test_a_script_that_names_the_archive_needs_all_of_it_live(self) -> None:
        self.assertEqual(self.archive(self.SCRIPT_WITH_ARCHIVE), [])
        for url in (pin.KEYRING_URL, *pin.REPOSITORY_URLS):
            with self.subTest(url=url):
                self.assertIn(url, " ".join(self.archive(self.SCRIPT_WITH_ARCHIVE, gone=url)))

    def test_a_script_that_names_the_archive_pins_its_key(self) -> None:
        unpinned = self.SCRIPT_WITH_ARCHIVE.splitlines()[0]
        self.assertIn("archive_key_fingerprint", " ".join(self.archive(unpinned)))
        for other in ((), ("B" * 40,), (self.FINGERPRINT, "B" * 40)):
            with self.subTest(other=other):
                self.assertIn("not the pinned", " ".join(self.archive(self.SCRIPT_WITH_ARCHIVE, fingerprints=other)))

    def test_every_pinned_copy_must_be_served_unchanged(self) -> None:
        body = b"the script"
        digest = hashlib.sha256(body).hexdigest()
        url = f"{pin.SERVED}/{digest}.sh"
        self.assertEqual(pin.copy_errors([digest], {url: body}.get), [])
        self.assertIn(url, " ".join(pin.copy_errors([digest], {}.get)))
        self.assertIn(url, " ".join(pin.copy_errors([digest], {url: b"another"}.get)))


class ReadmeCommandRuns(unittest.TestCase):
    """README.md's command with its URL and sha256 swapped for a fixture script's."""

    def setUp(self) -> None:
        self.dir = Path(tempfile.mkdtemp(prefix="install-pin-test."))
        self.addCleanup(shutil.rmtree, self.dir)
        self.ran = self.dir / "ran"
        self.fixture = self.dir / "fixture.sh"
        self.fixture.write_text(f": > '{self.ran}'\n")
        self.tmp = self.dir / "tmp"
        self.tmp.mkdir()

    def command(self, digest: str) -> str:
        text = README.read_text()
        commit, readme_digest = pin.readme_pin(text)
        line = next(l for l in text.splitlines() if readme_digest in l and l.startswith('d="$(mktemp -d)"'))
        url = f"https://raw.githubusercontent.com/manaflow-ai/cmux/{commit}/web/public/tui/install-static.sh"
        return line.replace(url, "https://fixture.invalid/install.sh").replace(readme_digest, digest)

    # Linux's sha256sum, a recent Mac's (a bare `-c` prints its usage and fails), an older Mac's shasum.
    TOOLS = ("linux", "mac", "shasum")

    def bin_dir(self, tool_set: str) -> Path:
        bin_dir = self.dir / tool_set
        bin_dir.mkdir()
        for tool in ("mktemp", "rm", "cp", "sh", "cat"):
            os.symlink(shutil.which(tool), bin_dir / tool)
        curl = bin_dir / "curl"
        curl.write_text(
            '#!/bin/sh\nwhile [ $# -gt 0 ]; do\n  if [ "$1" = -o ]; then cp '
            f"'{self.fixture}'" ' "$2"; shift; fi\n  shift\ndone\n'
        )
        curl.chmod(0o755)
        sha256sum = shutil.which("sha256sum")
        if tool_set == "linux":
            os.symlink(sha256sum, bin_dir / "sha256sum")
        elif tool_set == "mac":
            mac = bin_dir / "sha256sum"
            mac.write_text(f'#!/bin/sh\n[ "$*" = "-c" ] && {{ echo usage >&2; exit 1; }}\nexec {sha256sum} "$@"\n')
            mac.chmod(0o755)
        else:
            shasum = bin_dir / "shasum"
            shasum.write_text(f'#!/bin/sh\n[ "$1 $2" = "-a 256" ] || exit 9\nshift 2\nexec {sha256sum} "$@"\n')
            shasum.chmod(0o755)
        return bin_dir

    def run_line(self, digest: str, tool_set: str) -> int:
        env = {"PATH": str(self.bin_dir(tool_set)), "TMPDIR": str(self.tmp), "HOME": str(self.dir)}
        line = self.command(digest)
        return subprocess.run(["/bin/sh", "-c", line + '; [ -e "' + str(self.ran) + '" ]'], env=env,
                              capture_output=True, text=True).returncode

    def test_a_matching_script_runs(self) -> None:
        for tool_set in self.TOOLS:
            with self.subTest(tool_set=tool_set):
                digest = hashlib.sha256(self.fixture.read_bytes()).hexdigest()
                self.assertEqual(self.run_line(digest, tool_set), 0)
                self.assertTrue(self.ran.exists())
                self.assertEqual(list(self.tmp.iterdir()), [], "the folder stayed")
                self.ran.unlink()
                shutil.rmtree(self.dir / tool_set)

    def test_a_script_off_its_pin_never_runs(self) -> None:
        for tool_set in self.TOOLS:
            with self.subTest(tool_set=tool_set):
                self.assertNotEqual(self.run_line("0" * 64, tool_set), 0)
                self.assertFalse(self.ran.exists(), "the script ran without matching its pin")
                self.assertEqual(list(self.tmp.iterdir()), [], "the folder stayed")
                shutil.rmtree(self.dir / tool_set)


if __name__ == "__main__":
    unittest.main()
