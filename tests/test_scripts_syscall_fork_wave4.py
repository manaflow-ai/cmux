#!/usr/bin/env python3
"""Regression, bash-3.2 syntax, and functional parity guards for Perf Wave 4."""

from __future__ import annotations

import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

WAVE4_SCRIPTS = (
    "scripts/cmux-next/cef-runtime-pack.sh",
    "scripts/sign-cmux-bundle.sh",
    "scripts/cmux-next/lib/rbh-source.sh",
    "scripts/cmux-next/swap-binary.sh",
    "scripts/cmux-next/side-instance.sh",
)


class ScriptsSyscallForkWave4Tests(unittest.TestCase):
    def test_wave4_scripts_pass_bash_syntax_and_have_no_here_strings(self) -> None:
        for rel in WAVE4_SCRIPTS:
            with self.subTest(script=rel):
                path = ROOT / rel
                res = subprocess.run(["bash", "-n", str(path)], capture_output=True, text=True)
                self.assertEqual(res.returncode, 0, res.stderr)
                text = path.read_text(encoding="utf-8")
                self.assertNotIn("<<<", text, f"{rel} introduced a bash here-string")

    def test_wave4_scripts_eliminate_redundant_fork_loops(self) -> None:
        cef = (ROOT / "scripts/cmux-next/cef-runtime-pack.sh").read_text(encoding="utf-8")
        self.assertNotIn("xargs -0 shasum", cef)
        self.assertNotIn("wc -c <", cef)

        sign = (ROOT / "scripts/sign-cmux-bundle.sh").read_text(encoding="utf-8")
        self.assertEqual(sign.count('/usr/bin/codesign -d --entitlements :- "$APP_PATH"'), 1)
        self.assertNotIn("/usr/bin/file -b", sign)

        rbh = (ROOT / "scripts/cmux-next/lib/rbh-source.sh").read_text(encoding="utf-8")
        self.assertGreaterEqual(rbh.count("cat-file --batch-check="), 4)

        swap = (ROOT / "scripts/cmux-next/swap-binary.sh").read_text(encoding="utf-8")
        self.assertNotIn("xargs -0 shasum -a 256", swap)

        side = (ROOT / "scripts/cmux-next/side-instance.sh").read_text(encoding="utf-8")
        self.assertIn('root_hash="$(printf %s "$root" | shasum | cut -c1-6)"', side)
        self.assertNotIn('printf %s "$sock" | wc -c', side)

    def test_rbh_source_batched_oid_helpers_parity(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td) / "repo"
            repo.mkdir()
            subprocess.run(["git", "init", "-q", str(repo)], check=True)
            subprocess.run(["git", "-C", str(repo), "config", "user.email", "t@t"], check=True)
            subprocess.run(["git", "-C", str(repo), "config", "user.name", "t"], check=True)
            (repo / "cmux-tui" / "crates" / "demo").mkdir(parents=True)
            (repo / "cmux-tui" / "Cargo.toml").write_text("[workspace]\n", encoding="utf-8")
            (repo / "cmux-tui" / "crates" / "demo" / "lib.rs").write_text("pub fn x() {}\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(repo), "add", "-A"], check=True)
            subprocess.run(["git", "-C", str(repo), "commit", "-q", "-m", "init"], check=True)
            head = subprocess.run(
                ["git", "-C", str(repo), "rev-parse", "HEAD"], check=True, capture_output=True, text=True
            ).stdout.strip()
            (repo / ".git" / "FETCH_HEAD").write_text(f"{head}\n", encoding="utf-8")

            script = f"""
set -euo pipefail
source "{ROOT / 'scripts/cmux-next/lib/rbh-source.sh'}"
rbh_has_local_paths "{repo}" "{head}"
! rbh_has_local_paths "{repo}" "0000000000000000000000000000000000000000"
c_ids="$(rbh_commit_ids "{repo}" cmux-tui/Cargo.toml cmux-tui/crates)"
t_ids="$(rbh_tree_ids "{repo}" cmux-tui/Cargo.toml cmux-tui/crates)"
[[ "$c_ids" == "$t_ids" ]]
printf '%s\n' "$c_ids"
"""
            res = subprocess.run(["bash", "-c", script], capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, res.stderr)
            lines = res.stdout.strip().splitlines()
            self.assertEqual(len(lines), 2)
            self.assertTrue(lines[0].startswith("cmux-tui/Cargo.toml "))
            self.assertTrue(lines[1].startswith("cmux-tui/crates "))


if __name__ == "__main__":
    unittest.main()
