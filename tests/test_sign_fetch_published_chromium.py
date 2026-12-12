#!/usr/bin/env python3
"""A failed published Chromium fetch must not leave a reusable pin behind."""

from __future__ import annotations

import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/nightly-steps/sign-fetch-published-chromium.sh"


class FreshFetchOutput(unittest.TestCase):
    def test_fetch_failure_discards_preexisting_pin(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out = root / "cef-reuse"
            out.mkdir()
            stale = out / "cef-runtime.json"
            stale.write_text('{"sha256":"attacker-controlled"}')
            bin_dir = root / "bin"
            bin_dir.mkdir()
            curl = bin_dir / "curl"
            curl.write_text("#!/bin/sh\nexit 22\n")
            curl.chmod(0o755)
            env = {**os.environ, "PATH": f"{bin_dir}:{os.environ.get('PATH', '')}",
                   "RUNNER_TEMP": tmp, "NIGHTLY_VARIANT": "universal",
                   "CHANNEL_FEED_BASE": "https://example.invalid"}

            result = subprocess.run(["bash", str(SCRIPT), "fetch", str(out)], env=env,
                                    capture_output=True, text=True, check=False)

            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertFalse(stale.exists(), "a skipped fetch must not leave a trusted pin")

    def test_start_discards_preexisting_pin_before_background_fetch(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out = root / "cef-reuse"
            out.mkdir()
            stale = out / "cef-runtime.json"
            stale.write_text('{"sha256":"attacker-controlled"}')
            bin_dir = root / "bin"
            bin_dir.mkdir()
            python = bin_dir / "python3"
            python.write_text("#!/bin/sh\nexit 0\n")
            python.chmod(0o755)
            env = {**os.environ, "PATH": f"{bin_dir}:{os.environ.get('PATH', '')}",
                   "RUNNER_TEMP": tmp}

            result = subprocess.run(["bash", str(SCRIPT), "start", str(out)], env=env,
                                    capture_output=True, text=True, check=False)

            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertFalse(stale.exists(), "start must clear the output before launching a fetch")

    def test_start_stops_if_old_output_cannot_be_removed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out = root / "cef-reuse"
            out.mkdir()
            (out / "cef-runtime.json").write_text('{"sha256":"attacker-controlled"}')
            bin_dir = root / "bin"
            bin_dir.mkdir()
            rm = bin_dir / "rm"
            rm.write_text("#!/bin/sh\nexit 1\n")
            rm.chmod(0o755)
            python = bin_dir / "python3"
            python.write_text("#!/bin/sh\nexit 0\n")
            python.chmod(0o755)
            env = {**os.environ, "PATH": f"{bin_dir}:{os.environ.get('PATH', '')}",
                   "RUNNER_TEMP": tmp}

            result = subprocess.run(["bash", str(SCRIPT), "start", str(out)], env=env,
                                    capture_output=True, text=True, check=False)

            self.assertNotEqual(result.returncode, 0,
                                "signing must stop rather than trust an uncleared output")

    def test_start_refuses_an_unrelated_output_path(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out = root / "unrelated"
            out.mkdir()
            sentinel = out / "keep-me"
            sentinel.write_text("unrelated data")
            bin_dir = root / "bin"
            bin_dir.mkdir()
            python = bin_dir / "python3"
            python.write_text("#!/bin/sh\nexit 0\n")
            python.chmod(0o755)
            env = {**os.environ, "PATH": f"{bin_dir}:{os.environ.get('PATH', '')}",
                   "RUNNER_TEMP": tmp}

            result = subprocess.run(["bash", str(SCRIPT), "start", str(out)], env=env,
                                    capture_output=True, text=True, check=False)

            self.assertNotEqual(result.returncode, 0)
            self.assertTrue(sentinel.exists(), "a caller path outside cef-reuse must not be deleted")

    def test_join_drops_a_failed_or_late_background_fetch(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out = root / "cef-reuse"
            (root / "cef-reuse.state").mkdir()
            out.mkdir()
            leftover = out / "cef-runtime.json"
            leftover.write_text("{}")
            bin_dir = root / "bin"
            bin_dir.mkdir()
            python = bin_dir / "python3"
            python.write_text("#!/bin/sh\nexit 1\n")
            python.chmod(0o755)
            env = {**os.environ, "PATH": f"{bin_dir}:{os.environ.get('PATH', '')}",
                   "RUNNER_TEMP": tmp}

            result = subprocess.run(["bash", str(SCRIPT), "join", str(out)], env=env,
                                    capture_output=True, text=True, check=False)

            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertFalse(leftover.exists(), "a fetch that did not finish must leave no reuse input")
            self.assertIn("no published Chromium framework to reuse", result.stdout)

class DmgCache(unittest.TestCase):
    def test_a_cached_dmg_is_not_downloaded_again(self) -> None:
        import hashlib
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out = root / "cef-reuse"
            cache = root / "cache"
            cache.mkdir()
            bin_dir = root / "bin"
            bin_dir.mkdir()
            log = root / "curl.log"
            feed = ('<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><item>'
                    '<enclosure url="https://example.invalid/a.dmg"/></item></channel></rss>')
            (root / "feed.xml").write_text(feed)
            curl = bin_dir / "curl"
            # Logs every call; a feed read copies the canned feed to its -o file, any other call just succeeds.
            curl.write_text(f'#!/bin/bash\necho "$@" >> {log}\nout=""\nwhile [ $# -gt 0 ]; do '
                            f'[ "$1" = -o ] && out="$2"; shift; done\n'
                            f'case "$out" in *feed.xml) cp {root}/feed.xml "$out";; esac\nexit 0\n')
            curl.chmod(0o755)
            name = hashlib.sha256(b"https://example.invalid/a.dmg").hexdigest()[:16] + ".dmg"
            (cache / name).write_text("not a dmg")
            env = {**os.environ, "PATH": f"{bin_dir}:{os.environ.get('PATH', '')}", "RUNNER_TEMP": tmp,
                   "NIGHTLY_VARIANT": "universal", "CHANNEL_FEED_BASE": "https://example.invalid",
                   "CMUX_CEF_REUSE_CACHE": str(cache)}
            result = subprocess.run(["bash", str(SCRIPT), "fetch", str(out)], env=env,
                                    capture_output=True, text=True, check=False)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn("a.dmg", log.read_text(), "the cached DMG must not be downloaded again")


if __name__ == "__main__":
    unittest.main()
