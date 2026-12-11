#!/usr/bin/env python3
"""A verified installed tree does not wait for a per-commit marker alias."""
from __future__ import annotations

import json
import os
from pathlib import Path
import selectors
import shutil
import signal
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
STEP = "scripts/ci/nightly-steps/await-tree-marker.sh"
MARKER = "scripts/cmux-next/tree-commit-marker.sh"
KEY = "a" * 40
OTHER_KEY = "b" * 40
BUILD = "c" * 40
PUBLISHER = "d" * 40


class InstalledTreeTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        for relative in (STEP, MARKER):
            target = self.root / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / relative, target)
        pin = self.root / "scripts/cmux-next/pin-cmux-tui.sh"
        pin.write_text('''#!/usr/bin/env bash
printf '%s\\n' "$*" >> "$CALLS"
[[ "$1" == verify-key && "$2" == "$INSTALLED_KEY" ]] || exit 9
if [[ "${BLOCK_VERIFY:-}" == true ]]; then
  echo ready > "$READY_PIPE"
  exec python3 -c 'import signal; signal.pause()'
fi
[[ "$VERIFY_STATUS" == 0 ]] || exit "$VERIFY_STATUS"
echo "commit=$VERIFIED_PUBLISHER"
''')
        binary = self.root / "bin"
        binary.mkdir()
        curl = binary / "curl"
        curl.write_text('''#!/usr/bin/env bash
echo curl >> "$CALLS"
output=""
while (( $# )); do
  if [[ "$1" == -o ]]; then output="$2"; shift; fi
  shift
done
if [[ -n "$output" ]]; then
  printf '%s' "$MARKER_BODY" > "$output"
  echo "$MARKER_STATUS"
else
  printf '%s' "$MARKER_BODY"
fi
''')
        curl.chmod(0o755)
        sleeper = binary / "sleep"
        sleeper.write_text('#!/usr/bin/env bash\necho sleep >> "$CALLS"\nexit 99\n')
        sleeper.chmod(0o755)
        self.calls = self.root / "calls"
        self.calls.touch()
        self.env = dict(os.environ, PATH=str(binary) + os.pathsep + os.environ["PATH"],
                        BUILD_SHA=BUILD, KEY=KEY, INSTALLED=PUBLISHER, INSTALLED_KEY=KEY,
                        VERIFY_STATUS="0", VERIFIED_PUBLISHER=PUBLISHER,
                        CALLS=str(self.calls), CMUX_TREE_MARKER_WAIT_SECONDS="0",  # short knob: 0: await-tree-marker looks once; the fixture's marker is already there or the cutoff is the test
                        CMUX_TUI_PIN_BASE="https://example.invalid/tree-fixture",
                        MARKER_STATUS="404", MARKER_BODY="")

    def invoke(self, **changes):
        return subprocess.run(["bash", str(self.root / STEP)],
                              env={**self.env, **changes}, capture_output=True, text=True, timeout=10)

    def test_same_key_verified_tree_never_reads_commit_alias_or_sleeps(self):
        result = self.invoke()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.calls.read_text().splitlines(), ["verify-key " + KEY])

    def test_changed_key_fallback_keeps_its_verified_publisher_proof(self):
        result = self.invoke(INSTALLED_KEY=OTHER_KEY)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("fallback tree", result.stdout)
        self.assertEqual(self.calls.read_text().splitlines(), ["verify-key " + OTHER_KEY])

    def test_incomplete_or_unverifiable_tree_cannot_pass(self):
        for status in ("1", "3", "143"):
            for key in (KEY, OTHER_KEY):
                with self.subTest(status=status, key=key):
                    result = self.invoke(VERIFY_STATUS=status, INSTALLED_KEY=key)
                    self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("curl", self.calls.read_text())

    def test_wrong_or_missing_publisher_cannot_pass(self):
        for publisher in ("", BUILD):
            for key in (KEY, OTHER_KEY):
                with self.subTest(publisher=publisher, key=key):
                    result = self.invoke(VERIFIED_PUBLISHER=publisher, INSTALLED_KEY=key)
                    self.assertNotEqual(result.returncode, 0)

    def test_invalid_installed_identity_is_rejected_before_lookup(self):
        result = self.invoke(INSTALLED_KEY="invalid")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.calls.read_text(), "")

    def test_without_installed_key_the_commit_marker_remains_required(self):
        result = self.invoke(INSTALLED_KEY="")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.calls.read_text().splitlines(), ["curl"])

    def test_legacy_marker_checks_key_and_installed_publisher(self):
        for key, publisher, expected in ((KEY, PUBLISHER, 0), (OTHER_KEY, PUBLISHER, 1),
                                         (KEY, BUILD, 1)):
            with self.subTest(key=key, publisher=publisher):
                body = json.dumps(dict(commit=BUILD, key=key, publishedBy=publisher, markedBy="fixture"))
                result = self.invoke(INSTALLED_KEY="", MARKER_STATUS="200", MARKER_BODY=body)
                self.assertEqual(result.returncode, expected, result.stdout + result.stderr)

    def test_cancellation_during_verification_does_not_become_success(self):
        fifo = self.root / "ready"
        os.mkfifo(fifo)
        descriptor = os.open(fifo, os.O_RDWR | os.O_NONBLOCK)
        process = subprocess.Popen(["bash", str(self.root / STEP)],
                                   env={**self.env, "BLOCK_VERIFY": "true", "READY_PIPE": str(fifo)},
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                   start_new_session=True, stdin=subprocess.DEVNULL)
        try:
            with selectors.DefaultSelector() as ready:
                ready.register(descriptor, selectors.EVENT_READ)
                self.assertTrue(ready.select(timeout=5), "verifier did not start")
                self.assertEqual(os.read(descriptor, 64).strip(), b"ready")
            os.killpg(process.pid, signal.SIGTERM)
            process.communicate(timeout=5)
            self.assertNotEqual(process.returncode, 0)
        finally:
            os.close(descriptor)
            if process.poll() is None:
                os.killpg(process.pid, signal.SIGKILL)
            process.communicate(timeout=5)


if __name__ == "__main__":
    unittest.main()
