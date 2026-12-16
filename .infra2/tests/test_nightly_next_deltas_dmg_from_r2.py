#!/usr/bin/env python3
"""nightly-next-deltas reads the published DMG from R2 by its tested digest (RFD 0265 GitHub Zero, cut (b)).

The GitHub artifact download stays as the fallback and runs only when the R2 read did not succeed.
"""
from __future__ import annotations

import hashlib
import os
import re
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import unittest

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
from nightly_workflow_text import step_body  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/nightly-steps/deltas-dmg-from-r2.sh"
WORKFLOW = ROOT / ".github/workflows/nightly.yml"
DMG = "cmux-nightly-next-macos-arm64-4700000000101.dmg"


class DeltasDmgFromR2(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.input = root / "input"
        self.input.mkdir()
        self.payload = b"dmg bytes"
        self.calls = root / "calls"
        fake = root / "fake-r2"
        fake.write_text(
            "#!/bin/sh\n"
            f'echo "$@" >> {self.calls}\n'
            'while [ $# -gt 0 ]; do [ "$1" = --download-to ] && out="$2"; shift; done\n'
            f'printf "%s" "$FAKE_BYTES" > "$out"\n')
        fake.chmod(0o755)
        self.env = {**os.environ, "R2_DOWNLOAD": str(fake), "R2_ENDPOINT": "https://r2.invalid",
                    "NIGHTLY_NEXT_R2_BUCKET": "cmux-nightly-next", "NIGHTLY_NEXT_R2_PREFIX": "nightly-next/",
                    "CHANNEL_DMG_PREFIX": "cmux-nightly-next-macos", "NIGHTLY_BUILD": "4700000000101",
                    "NIGHTLY_DMG_IMMUTABLE": DMG, "DELTA_INPUT": str(self.input),
                    "DMG_SHA256": hashlib.sha256(self.payload).hexdigest(), "FAKE_BYTES": self.payload.decode(),
                    "PUBLISH_TOOLING": str(ROOT / "scripts")}

    def run_script(self, **env: str) -> subprocess.CompletedProcess:
        return subprocess.run(["bash", str(SCRIPT)], env={**self.env, **env}, capture_output=True, text=True, stdin=subprocess.DEVNULL)

    def test_the_tested_dmg_is_read_from_r2(self) -> None:
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.input / DMG).read_bytes(), self.payload)
        self.assertIn(f"--key nightly-next/{DMG}", self.calls.read_text())

    def test_a_different_dmg_is_refused_and_removed(self) -> None:
        result = self.run_script(FAKE_BYTES="other bytes")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.input / DMG).exists())

    def test_a_stalled_download_leaves_the_artifact_fallback_a_clean_directory(self) -> None:
        root = self.input.parent
        stalled = root / "stalled-r2"
        stalled.write_text(
            "#!/usr/bin/env python3\n"
            "import os, signal, sys, time\n"
            "from pathlib import Path\n"
            "out = Path(sys.argv[sys.argv.index('--download-to') + 1])\n"
            "out.with_suffix('.dmg.partial').write_bytes(b'incomplete')\n"
            "signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
            "child = os.fork()\n"
            "if child == 0:\n"
            "    Path(os.environ['FAKE_CHILD_STARTED']).touch()\n"
            "    time.sleep(3)\n"
            "    Path(os.environ['FAKE_CHILD_FINISHED']).touch()\n"
            "else:\n"
            "    os.waitpid(child, 0)\n"
        )
        stalled.chmod(0o755)
        tooling = root / "tooling"
        timeout = tooling / "ci/timeout.sh"
        timeout.parent.mkdir(parents=True)
        actual_timeout = shlex.quote(str(ROOT / "scripts/ci/timeout.sh"))
        timeout.write_text(
            "#!/bin/sh\n"
            'printf "%s\\n" "$1" "$2" > "$FAKE_TIMEOUT_ARGS"\n'
            "shift 2\n"
            f'exec bash {actual_timeout} --kill-after=0.5s 1s "$@"\n'
        )
        timeout.chmod(0o755)
        child_started = root / "child-started"
        child_finished = root / "child-finished"
        timeout_args = root / "timeout-args"

        result = self.run_script(
            R2_DOWNLOAD=str(stalled), PUBLISH_TOOLING=str(tooling),
            FAKE_CHILD_STARTED=str(child_started), FAKE_CHILD_FINISHED=str(child_finished),
            FAKE_TIMEOUT_ARGS=str(timeout_args),  # short knob: a file path the fake timeout writes its argv to, not a duration
        )

        self.assertEqual(result.returncode, 137, result.stderr)
        self.assertEqual(timeout_args.read_text().splitlines(), ["--kill-after=5s", "9m"])
        self.assertTrue(child_started.exists())
        self.assertFalse(child_finished.exists())
        self.assertEqual(list(self.input.iterdir()), [])

    def test_no_tested_digest_reads_nothing(self) -> None:
        result = self.run_script(DMG_SHA256="")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.calls.exists())

    def test_a_name_other_than_the_published_one_reads_nothing(self) -> None:
        result = self.run_script(NIGHTLY_DMG_IMMUTABLE="../x.dmg")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.calls.exists())


class DeltasJobWiring(unittest.TestCase):
    def test_r2_first_and_the_artifact_only_as_fallback(self) -> None:
        jobs = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        self.assertIn("deltas_dmg_sha256", jobs["nightly-next-one"]["outputs"])
        inputs = next(s for s in jobs["nightly-next-one"]["steps"] if s.get("id") == "deltas-inputs")
        # The step's body moved to scripts/ci/nightly-steps/ to keep nightly.yml under GitHub's size limit; read it there.
        call = re.fullmatch(r"bash (?:-e )?(scripts/ci/nightly-steps/[A-Za-z0-9_.-]+\.sh)", inputs["run"].strip())
        self.assertIn("dmg_sha256=", step_body(call.group(1)) if call else inputs["run"])
        steps = jobs["nightly-next-deltas"]["steps"]
        names = [s.get("name") for s in steps]
        r2 = names.index("Read the build's DMG from R2")
        fallback = names.index("Download the build's DMG")
        self.assertLess(r2, fallback)
        self.assertTrue(steps[r2]["continue-on-error"])
        self.assertGreaterEqual(steps[r2]["timeout-minutes"], 10)
        self.assertIn("deltas-dmg-from-r2.sh", steps[r2]["run"])
        self.assertEqual(steps[fallback]["if"], "steps.r2-dmg.outcome != 'success'")


if __name__ == "__main__":
    unittest.main(verbosity=2)
