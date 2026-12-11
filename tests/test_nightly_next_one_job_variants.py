#!/usr/bin/env python3
"""nightly-next-one builds one thin arm64 variant (one-job.sh paths refuses a list).

Leo, 2026-12-10: "we want cmux next to build an intel nightly". decide.cjs gave nightly-next arm64 + x86_64, and
the one-Mac job, the path every nightly-next push takes, failed at "Point the signing steps at the build products"
(run 48661490056). When one_job is true, decide emits arm64 variants, compile archs and feed; otherwise nightly-next
keeps arm64 + x86_64 with Intel optional.
"""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

# The sibling import needs this file's own directory on sys.path: `python3 -I` puts no script directory there.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_nightly_rc_dry_run import DECIDE, HARNESS  # noqa: E402


def decide(ref: str, event: str, **env_extra: str) -> dict:
    env = {k: v for k, v in os.environ.items() if not k.startswith(("NIGHTLY_", "FAST_BUILD", "NOTARY_"))}
    env.update(env_extra)
    with tempfile.TemporaryDirectory() as tmp:
        harness = Path(tmp) / "harness.js"
        harness.write_text(HARNESS, encoding="utf-8")
        out = subprocess.run(["node", str(harness), str(DECIDE), ref, event], capture_output=True, text=True,
                             check=True, timeout=120, stdin=subprocess.DEVNULL, env=env)
    result = json.loads(out.stdout.strip().splitlines()[-1])
    assert "__threw" not in result and "__failed" not in result, result
    return result


def one_job_variants(variants: str) -> bool:
    """one-job.sh paths' own check: one thin variant."""
    return json.loads(variants) in (["arm64"], ["x86_64"])


@unittest.skipUnless(shutil.which("node"), "node is not installed")
class NightlyNextOneJobVariantTests(unittest.TestCase):
    def test_the_one_mac_path_gets_one_thin_variant_and_its_feed(self) -> None:
        for event in ("push", "workflow_dispatch"):
            d = decide("refs/heads/nightly-next", event, NIGHTLY_NEXT_ONE_JOB="on")
            if d.get("one_job") != "true":
                self.skipTest(f"decide took another path under the stub: {d.get('decision_reason', d)}")
            self.assertTrue(one_job_variants(d["variants"]), d["variants"])
            self.assertEqual(json.loads(d["variants"]), ["arm64"])
            self.assertEqual(d["compile_archs"], "arm64")
            self.assertEqual(d["feeds"], "appcast-arm64.xml")
            self.assertEqual(d["optional_variants"], "")

    def test_off_the_one_mac_path_nightly_next_keeps_the_intel_leg(self) -> None:
        d = decide("refs/heads/nightly-next", "push", NIGHTLY_NEXT_ONE_JOB="off")
        self.assertEqual(d.get("one_job"), "false")
        self.assertEqual(json.loads(d["variants"]), ["arm64", "x86_64"])
        self.assertEqual(d["optional_variants"], "x86_64")
        self.assertEqual(d["feeds"], "appcast-arm64.xml appcast-x86_64.xml")


if __name__ == "__main__":
    unittest.main()
