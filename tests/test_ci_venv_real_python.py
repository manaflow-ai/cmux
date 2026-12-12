"""A CI venv is made from python3's real file, its links resolved.

A venv records the directory of the interpreter that made it (pyvenv.cfg `home`) and looks for the standard library
from there. On 2026-12-06 a fleet Mac's python3 was a link, ~/.local/bin/python3 -> ../python-3.14.0/bin/python3: the
land-gates setup's venv (scripts/ci/venv-with-packages.sh into $CI_TOOLS, a ci-tools-* directory) recorded
`home = ~/.local/bin`, its python died with "No module named 'encodings'", its ensurepip failed, and the job went red.

The detector for the class: every `-m venv` in CI shell, workflows and scripts resolves its interpreter with
os.path.realpath first, and no line runs a bare `python3 -m venv`.
"""
from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / "scripts" / "ci" / "venv-with-packages.sh"

# Where a CI or tooling venv is made from shell: the workflows, CI scripts, the TUI's scripts and the benches.
SCANNED = (".github/workflows", "scripts", "cmux-tui/scripts", "tests/automation-bench", "ci")
SHELL_LIKE = {".sh", ".bash", ".yml", ".yaml", ".toml", ""}
VENV = re.compile(r"-m venv\b")
BARE = re.compile(r"(?:^|[\s;&|(`])python3?(?:\.\d+)? -m venv\b")


def venv_sites() -> list[tuple[Path, int, str, str]]:
    """(file, line number, line, whole text) of every code line that makes a venv with `-m venv`."""
    sites = []
    for top in SCANNED:
        base = ROOT / top
        if not base.is_dir():
            continue
        for path in sorted(base.rglob("*")):
            if not path.is_file() or path.suffix not in SHELL_LIKE or "fixtures" in path.parts:
                continue
            try:
                text = path.read_text(encoding="utf-8")
            except (UnicodeDecodeError, OSError):
                continue
            if "-m venv" not in text:
                continue
            for number, line in enumerate(text.splitlines(), 1):
                code = line.strip()
                if not VENV.search(code) or code.startswith("#") or code.startswith("echo "):
                    continue
                sites.append((path, number, line, text))
    return sites


class EveryVenvComesFromTheRealInterpreter(unittest.TestCase):
    def test_the_scan_finds_the_known_sites(self):
        found = {str(p.relative_to(ROOT)) for p, *_ in venv_sites()}
        self.assertIn("scripts/ci/venv-with-packages.sh", found)
        self.assertIn("scripts/ci/cmux-next-steps/checks-prepare-python.sh", found)

    def test_no_venv_is_made_through_a_bare_python3(self):
        bad = []
        for path, number, line, text in venv_sites():
            if BARE.search(line) or "os.path.realpath" not in text:
                bad.append(f"{path.relative_to(ROOT)}:{number}: {line.strip()}")
        self.assertEqual(bad, [], "make the venv from os.path.realpath of the interpreter, as "
                                  "scripts/ci/venv-with-packages.sh does:\n" + "\n".join(bad))

    def test_the_detector_flags_a_bare_python3(self):
        self.assertTrue(BARE.search('  python3 -m venv "$dir"'))
        self.assertTrue(BARE.search('if ! python3 -m venv x; then'))
        self.assertFalse(BARE.search('"$python" -m venv "$dir"'))


class TheHelperResolvesALinkedPython3(unittest.TestCase):
    def test_a_linked_python3_gives_a_venv_homed_at_the_real_interpreter(self):
        real = Path(os.path.realpath(sys.executable))
        if subprocess.run([str(real), "-c", "import ensurepip, venv"], capture_output=True).returncode != 0:
            self.skipTest("this Python has no ensurepip or venv")
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp, True)
        # The fleet Mac's layout: a bin of links beside the real tree, no lib/pythonX.Y next to the link.
        link_bin = tmp / ".local" / "bin"
        link_bin.mkdir(parents=True)
        (link_bin / "python3").symlink_to(real)
        venv = tmp / "ci-tools-x"
        env = {k: v for k, v in os.environ.items() if k not in {"VIRTUAL_ENV", "PYTHONHOME", "PYTHONPATH"}}
        env["PATH"] = f"{link_bin}{os.pathsep}/usr/bin{os.pathsep}/bin"
        # `--no-index pip`: pip is already in the venv, so the install is a no-op that needs no network.
        done = subprocess.run(["bash", str(HELPER), str(venv), "--no-index", "pip"], env=env,
                              capture_output=True, text=True, timeout=300)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        cfg = dict(line.split(" = ", 1) for line in (venv / "pyvenv.cfg").read_text().splitlines() if " = " in line)
        self.assertNotEqual(os.path.realpath(cfg["home"]), os.path.realpath(link_bin), cfg)
        ran = subprocess.run([str(venv / "bin" / "python"), "-c", "import encodings"],
                             env=env, capture_output=True, text=True, timeout=60)
        self.assertEqual(ran.returncode, 0, ran.stderr)


if __name__ == "__main__":
    unittest.main()
