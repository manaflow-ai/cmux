#!/usr/bin/env python3
"""A failed published Chromium fetch must not leave a reusable pin behind."""

from __future__ import annotations

import os
from pathlib import Path
import select
import subprocess
import sys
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
                                    capture_output=True, text=True, check=False, stdin=subprocess.DEVNULL, timeout=300)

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
                                    capture_output=True, text=True, check=False, stdin=subprocess.DEVNULL, timeout=300)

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
                                    capture_output=True, text=True, check=False, stdin=subprocess.DEVNULL, timeout=300)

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
                                    capture_output=True, text=True, check=False, stdin=subprocess.DEVNULL, timeout=300)

            self.assertNotEqual(result.returncode, 0)
            self.assertTrue(sentinel.exists(), "a caller path outside cef-reuse must not be deleted")

    def test_join_drops_a_failed_background_fetch(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out = root / "cef-reuse"
            state = root / "cef-reuse.state"
            out.mkdir()
            leftover = out / "cef-runtime.json"
            leftover.write_text("{}")
            env = {**os.environ, "RUNNER_TEMP": tmp}
            helper = SCRIPT.parent.parent / "background_build.py"
            subprocess.run([sys.executable, str(helper), "start", "--state", str(state),
                            "published-chromium", "--", "false"], env=env, check=True, timeout=10)

            result = subprocess.run(["bash", str(SCRIPT), "join", str(out)], env=env,
                                    capture_output=True, text=True, check=False, timeout=15)

            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertFalse(leftover.exists(), "a failed fetch must leave no reuse input")
            self.assertIn("no published Chromium framework to reuse", result.stdout)

    def test_join_cancels_timed_out_fetch_and_discards_its_output(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out = root / "cef-reuse"
            state = root / "cef-reuse.state"
            ready = root / "ready"
            os.mkfifo(ready)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            # Exercise the real background helper without waiting five minutes.
            python = bin_dir / "python3"
            python.write_text(
                f"#!{sys.executable}\n"
                "import os, sys\n"
                "args = sys.argv[1:]\n"
                "if '--timeout' in args:\n"
                "    args[args.index('--timeout') + 1] = '1'\n"
                "os.execv(sys.executable, [sys.executable, '-I', *args])\n"
            )
            python.chmod(0o755)
            env = {**os.environ, "PATH": f"{bin_dir}:{os.environ.get('PATH', '')}",
                   "RUNNER_TEMP": tmp}
            helper = SCRIPT.parent.parent / "background_build.py"
            fetch = (
                "from pathlib import Path\n"
                "import signal, sys\n"
                "out = Path(sys.argv[1])\n"
                "def write_on_stop(*_):\n"
                "    out.mkdir(exist_ok=True)\n"
                "    (out / 'cef-runtime.json').write_text('late reuse output')\n"
                "    out.with_suffix('.stopped').touch()\n"
                "signal.signal(signal.SIGTERM, write_on_stop)\n"
                "Path(sys.argv[2]).write_text('ready')\n"
                "while True:\n"
                "    signal.pause()\n"
            )
            background = [sys.executable, str(helper)]
            ready_fd = os.open(ready, os.O_RDWR | os.O_NONBLOCK)
            try:
                subprocess.run([*background, "start", "--state", str(state), "published-chromium",
                                "--", sys.executable, "-c", fetch, str(out), str(ready)],
                               env=env, check=True, timeout=10)
                self.assertTrue(select.select([ready_fd], [], [], 5)[0], "the fetch started")
                for _ in range(2):
                    result = subprocess.run(["bash", str(SCRIPT), "join", str(out)], env=env,
                                            capture_output=True, text=True, check=False, timeout=15)
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertTrue(out.with_suffix(".stopped").exists(), "the fetch received SIGTERM")
                    self.assertFalse(out.exists(), "even output written during shutdown must be discarded")
            finally:
                os.close(ready_fd)
                subprocess.run([*background, "stop", "--state", str(state), "published-chromium"],
                               env=env, check=True, timeout=10)

    def test_join_fails_without_clearing_output_if_cancellation_is_unverified(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out = root / "cef-reuse"
            out.mkdir()
            (root / "cef-reuse.state").mkdir()
            bin_dir = root / "bin"
            bin_dir.mkdir()
            python = bin_dir / "python3"
            python.write_text("#!/bin/sh\nexit 125\n")
            python.chmod(0o755)
            env = {**os.environ, "PATH": f"{bin_dir}:{os.environ.get('PATH', '')}",
                   "RUNNER_TEMP": tmp}

            result = subprocess.run(["bash", str(SCRIPT), "join", str(out)], env=env,
                                    capture_output=True, text=True, check=False, timeout=10)

            self.assertNotEqual(result.returncode, 0)
            self.assertTrue(out.exists(), "do not remove output while the writer could still be running")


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
                                    capture_output=True, text=True, check=False, stdin=subprocess.DEVNULL, timeout=300)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn("a.dmg", log.read_text(), "the cached DMG must not be downloaded again")


if __name__ == "__main__":
    unittest.main()
