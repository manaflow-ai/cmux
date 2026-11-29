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


# The pre-2026-11-29 version, forking /usr/bin/find, kept as the oracle.
OLD_PATH_NODE = r"""
_cmux_old_path_node() {
    builtin emulate -L zsh
    local current="$1"
    local owner=""
    if [[ -d "$current" && ! -L "$current" ]]; then
        owner="$(find -P "$current" -prune \( -uid "$EUID" -o -uid 0 \) -print 2>/dev/null)"
        [[ "$owner" == "$current" ]] || return 1
        if [[ "$(find -P "$current" -prune -type d ! -perm -020 ! -perm -002 -print 2>/dev/null)" == "$current" ]]; then
            return 0
        fi
        [[ "$(find -P "$current" -prune -type d -perm -1000 -print 2>/dev/null)" == "$current" ]] || return 1
        return 0
    fi
    if [[ -L "$current" ]]; then
        owner="$(find -P "$current" -prune \( -uid "$EUID" -o -uid 0 \) -print 2>/dev/null)"
        [[ "$owner" == "$current" ]]
        return $?
    fi
    return 1
}
"""


class PrivatePathChainNoFork(unittest.TestCase):
    def test_source_does_not_fork_resolve_path(self) -> None:
        text = SCRIPT.read_text()
        self.assertNotIn('$(_cmux_resolve_path', text)
        self.assertIn('canonical="${start:A}"', text)

    def test_path_node_does_not_fork_find(self) -> None:
        text = SCRIPT.read_text()
        start = text.index("_cmux_private_path_node() {")
        end = text.index("_cmux_resolve_path() {")
        self.assertNotIn("$(", text[start:end])

    @unittest.skipIf(shutil.which("zsh") is None, "zsh not installed")
    def test_path_node_matches_old_find_version(self) -> None:
        text = SCRIPT.read_text()
        start = text.index("_cmux_private_path_node() {")
        end = text.index("_cmux_resolve_path() {")
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(os.path.realpath(tmp))
            cases = {}
            for name, mode in [
                ("private", 0o700), ("groupw", 0o770), ("otherw", 0o707),
                ("sticky", 0o1777), ("readable", 0o755),
            ]:
                d = base / name
                d.mkdir()
                d.chmod(mode)
                cases[name] = d
            (base / "file").write_text("x")
            cases["file"] = base / "file"
            cases["link"] = base / "link"
            cases["link"].symlink_to(cases["private"])
            cases["dangling"] = base / "dangling"
            cases["dangling"].symlink_to(base / "nowhere")
            cases["missing"] = base / "missing"
            paths = [str(p) for p in cases.values()] + ["/tmp", "/usr", str(base)]
            script = OLD_PATH_NODE + "\n" + text[start:end] + "".join(
                f"\n_cmux_old_path_node {p!r}; o=$?; _cmux_private_path_node {p!r}; n=$?; print -r -- \"$o $n {p}\""
                for p in paths
            )
            out = subprocess.run(
                ["zsh", "-f", "-c", script], capture_output=True, text=True, timeout=20
            ).stdout.splitlines()
        self.assertEqual(len(out), len(paths), out)
        for line in out:
            old, new, path = line.split(" ", 2)
            self.assertEqual(old, new, f"{path}: old find={old} new glob={new}")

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
