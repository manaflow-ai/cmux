#!/usr/bin/env python3
"""The live code seed job bounds what it writes on a shared pool Mac.

cmux-next-live-code-seed.yml builds ~14 GiB of DerivedData in the runner's temp dir and archives it, up to ~15 GiB
more. On 2026-12-14 a seed on a pool Mac that 18 other runners share filled the disk. r2-cache.sh skipped the archive
("3493 MiB free for its archive, 15002 MiB needed"). The step's `not saved to R2` check missed that line and went on
to a readback, and the runner worker died (exit 134). The `rm -rf` at the step's end never ran, so 18 GiB stayed
behind at 0 GiB free.

The seed step must:
- remove its seed directories on every exit (an EXIT trap, not only a last line),
- check the free space before it builds,
- treat r2-cache's `not saved:` skip as a seed not in R2.
"""
from __future__ import annotations

import re
import subprocess
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "cmux-next-live-code-seed.yml"

# The line r2-cache.sh printed on 2026-12-14 (scripts/ci/r2-cache.sh room_for_archive).
R2_SKIP = ("::warning::r2-cache: live-code-derived-data-v1-live-code-debug-Darwin-arm64-40ebae7b0a5d1f4b-j12-"
           "64da96053d8b53648e465894343d05709c4556aa not saved: 3493 MiB free for its archive, 15002 MiB needed "
           "(scripts/ci/r2-cache.sh room_for_archive)")


def seed_run() -> str:
    doc = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
    for step in doc["jobs"]["seed"]["steps"]:
        run = str(step.get("run", ""))
        if re.search(r"scripts/live-code/seed\.sh build", run):
            return run
    raise AssertionError("no seed.sh build step in the seed job")


class LiveCodeSeedBoundsItsDiskTest(unittest.TestCase):
    def test_cleanup_runs_on_every_exit(self) -> None:
        run = seed_run()
        trap = re.search(r"(?m)^\s*trap\s+(\S+)\s+EXIT\b", run)
        self.assertIsNotNone(trap, "the seed step sets an EXIT trap")
        body = re.search(r"(?ms)^\s*%s\(\)\s*\{(.*?)^\s*\}" % re.escape(trap.group(1)), run)
        self.assertIsNotNone(body, "the trap names a function defined in the step")
        for var in ("CMUX_LIVE_CODE_SEED_DERIVED_DATA", "CMUX_LIVE_CODE_SEED_OUT", "live-seed-readback"):
            self.assertIn(var, body.group(1), f"the trap removes {var}")
        self.assertLess(run.index(trap.group(0).strip()), run.index("seed.sh build"), "the trap is set before the build")

    def test_room_is_checked_before_the_build(self) -> None:
        run = seed_run()
        df = re.search(r"\bdf\b[^\n]*RUNNER_TEMP_DIR", run)
        self.assertIsNotNone(df, "the seed step reads the free space of the runner temp dir")
        self.assertLess(df.start(), run.index("seed.sh build"), "the room check comes before the build")

    def test_an_r2_cache_skip_fails_the_seed(self) -> None:
        run = seed_run()
        check = re.search(r"if grep -qE? (\"[^\"]*\"|'[^']*') \"\$RUNNER_TEMP_DIR/seed\.log\"", run)
        self.assertIsNotNone(check, "the step greps seed.log for a seed not saved")
        flags = "-qE" if "-qE" in check.group(0) else "-q"
        pattern = check.group(1)[1:-1]
        for line, want in ((R2_SKIP, 0), ("live-code seed: not saved to R2 (no credentials)", 0),
                           ('live-code seed: {"bytes": "14340952275", "save": "true"}', 1)):
            got = subprocess.run(["grep", flags, pattern], input=line, text=True).returncode
            self.assertEqual(got, want, f"grep {flags} {pattern!r} on {line!r}")


if __name__ == "__main__":
    unittest.main()
