#!/usr/bin/env python3
"""Regression & parity guards for scripts/cmux-next syscall/fork+exec wave 1."""

from __future__ import annotations

import os
import plistlib
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


class ScriptsSyscallForkWave1Tests(unittest.TestCase):
    def test_scripts_pass_bash_syntax_check(self) -> None:
        scripts = (
            "scripts/cmux-next/bundle-ghostty-resources.sh",
            "scripts/cmux-next/bundle-server-helper.sh",
            "scripts/cmux-next/bundle-remote-layer-sample.sh",
            "scripts/cmux-next/bundle-cli-resources.sh",
            "scripts/cmux-next/check-bundled-browser-host.sh",
        )
        for rel in scripts:
            with self.subTest(script=rel):
                res = subprocess.run(["bash", "-n", str(ROOT / rel)], capture_output=True, text=True)
                self.assertEqual(res.returncode, 0, res.stderr)

    def test_bundle_server_helper_stamp_matches_golden_plist_and_preserves_mtime(self) -> None:
        golden = (
            ROOT / "cmux-tui/crates/cmux-server-core/tests/fixtures/app-service-agent.plist"
        ).read_bytes()
        with tempfile.TemporaryDirectory(prefix="bsh-wave1-") as tmp:
            app = Path(tmp) / "app.app"
            contents = app / "Contents"
            (contents / "Resources/libexec").mkdir(parents=True)
            (contents / "Resources/bin").mkdir(parents=True)
            for rel in (
                "Resources/libexec/cmux-server-helper",
                "Resources/bin/cmux",
                "Resources/bin/cmux-launch-preread",
                "Resources/bin/cmux-mobile-host",
            ):
                p = contents / rel
                p.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
                p.chmod(0o755)
            info = contents / "Info.plist"
            info.write_bytes(
                plistlib.dumps(
                    {"CFBundleIdentifier": "com.cmuxterm.app.debug.testtag"},
                    fmt=plistlib.FMT_XML,
                    sort_keys=True,
                )
            )
            script = ROOT / "scripts/cmux-next/bundle-server-helper.sh"
            res = subprocess.run(
                ["bash", str(script), "--stamp", str(app)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            agent_plist = contents / "Library/LaunchAgents/com.cmux.server.plist"
            self.assertEqual(agent_plist.read_bytes(), golden)

            # Set a fixed historical mtime; re-stamping unchanged inputs must not rewrite.
            os.utime(agent_plist, (1_700_000_000, 1_700_000_000))
            res2 = subprocess.run(
                ["bash", str(script), "--stamp", str(app)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(res2.returncode, 0, res2.stderr)
            self.assertEqual(int(agent_plist.stat().st_mtime), 1_700_000_000)

    def test_no_plutil_or_per_file_shasum_loops_regress(self) -> None:
        server_helper = (ROOT / "scripts/cmux-next/bundle-server-helper.sh").read_text(encoding="utf-8")
        self.assertNotIn("plutil -insert", server_helper)

        browser_host = (ROOT / "scripts/cmux-next/check-bundled-browser-host.sh").read_text(encoding="utf-8")
        self.assertEqual(len(re.findall(r"/usr/bin/codesign --verify", browser_host)), 1)
        self.assertEqual(len(re.findall(r"/usr/bin/codesign -d --verbose=2", browser_host)), 2)

        remote_sample = (ROOT / "scripts/cmux-next/bundle-remote-layer-sample.sh").read_text(encoding="utf-8")
        self.assertNotIn("while IFS= read -r rel", remote_sample)


if __name__ == "__main__":
    unittest.main()
