#!/usr/bin/env python3
"""The zsh private-dir check resolves paths in-process (no $(...) fork).

2026-11-29: orphaned `-/bin/zsh` login shells (PPID 1, revoked tty, 11 h to
6 d old) spun at ~100% CPU on both fleet ultras. `sample` put every one in
run_init_scripts -> cmux-zsh-integration.zsh -> _cmux_private_dirs ->
_cmux_private_path_chain -> getoutput ($(...)) -> _cmux_resolve_path ->
hasprocs, with /usr/bin/realpath a zombie child. The fix resolves with zsh's
:A modifier, so the startup path no longer forks a subshell that must wait.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "Resources" / "shell-integration" / "cmux-zsh-integration.zsh"


class PrivatePathChainNoFork(unittest.TestCase):
    def test_source_does_not_fork_resolve_path(self) -> None:
        text = SCRIPT.read_text()
        self.assertNotIn('$(_cmux_resolve_path', text)
        self.assertIn('canonical="${start:A}"', text)

    @unittest.skipIf(shutil.which("zsh") is None, "zsh not installed")
    def test_symlinked_private_dir_still_checked(self) -> None:
        text = SCRIPT.read_text()
        start = text.index("_cmux_private_dirs() {")
        end = text.index("_cmux_resolve_path() {")
        funcs = text[start:end]
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(os.path.realpath(tmp))
            private = base / "private"
            private.mkdir(mode=0o700)
            link = base / "link"
            link.symlink_to(private)
            open_dir = base / "open"
            open_dir.mkdir()
            open_dir.chmod(0o777)
            open_link = base / "openlink"
            open_link.symlink_to(open_dir)
            script = funcs + (
                f'\n_cmux_private_path_chain {private} && print ok-private'
                f'\n_cmux_private_path_chain {link} && print ok-link'
                f'\n_cmux_private_path_chain {open_link} || print rejected-open'
            )
            out = subprocess.run(
                ["zsh", "-f", "-c", script], capture_output=True, text=True, timeout=20
            ).stdout.split()
        # The tmp ancestry may itself fail the chain on some hosts; only the
        # open-dir rejection and private/link agreement are invariant.
        self.assertIn("rejected-open", out)
        self.assertEqual("ok-private" in out, "ok-link" in out)


if __name__ == "__main__":
    unittest.main()
