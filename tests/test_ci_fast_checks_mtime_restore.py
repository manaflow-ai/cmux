#!/usr/bin/env python3
"""Fast checks give each unchanged tracked file back the mtime it had at the end of the last
finished run, so cargo rebuilds only what changed (#66967).

The record held only blobs and mtimes, not the target dir it was written beside. When something
built into the target without writing a record (a command that runs cargo without naming it, so both
steps were skipped), the next run gave a file its old mtime even though the target now held a build of
different source made after that mtime. Cargo kept that build: run 46273103785 compiled acpmux against
a cmux-journal without `seal_compacted`, which the tested commit has.

This runs both steps' own scripts against a repository and a fake target dir, and checks two things:
a target that changed since the record restores no mtime, and an unchanged one still restores.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import tempfile
import textwrap
import time
import unittest
from pathlib import Path

WORKFLOW = Path(__file__).resolve().parents[1] / ".github" / "workflows" / "fast-checks.yml"


def step(name: str) -> str:
    text = WORKFLOW.read_text(encoding="utf-8")
    match = re.search(
        rf"^      - name: {re.escape(name)}\n.*?^        run: \|\n(.*?)(?=^      - |^      # |\Z)",
        text,
        re.S | re.M,
    )
    if not match:
        raise AssertionError(f"no {name} step")
    return textwrap.dedent(match.group(1))


def step_if(name: str) -> str:
    text = WORKFLOW.read_text(encoding="utf-8")
    match = re.search(rf"^      - name: {re.escape(name)}\n        if: (.*)$", text, re.M)
    if not match:
        raise AssertionError(f"no if: on {name}")
    return match.group(1)


def git(cwd: Path, *args: str) -> str:
    return subprocess.run(
        ["git", "-c", "user.name=t", "-c", "user.email=t@t", *args], cwd=cwd, check=True, capture_output=True, text=True
    ).stdout.strip()


class MtimeRestoreTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        root = Path(self.tmp.name)
        self.repo = root / "checkout"
        self.repo.mkdir()
        self.temp = root / "runner-temp"
        self.target = self.temp / "fast-checks-cache" / "target"
        self.fingerprint = self.target / "debug" / ".fingerprint" / "cmux-journal-0123"
        self.fingerprint.mkdir(parents=True)
        self.record = self.temp / "fast-checks-cache" / "source-mtimes.json"
        git(self.repo, "init", "-q")
        self.source = self.repo / "journal.rs"
        self.source.write_text("pub fn seal_compacted() {}\n")
        git(self.repo, "add", "journal.rs")
        git(self.repo, "commit", "-q", "-m", "v2")
        self.env = dict(
            os.environ,
            MTIME_RECORD=str(self.record),
            RUNNER_TEMP=str(self.temp),
            CARGO_TARGET_DIR=str(self.target),
        )

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def run_step(self, name: str) -> str:
        out = subprocess.run(
            ["bash", "-c", step(name)], cwd=self.repo, env=self.env, check=True, capture_output=True, text=True
        )
        return out.stdout

    def build(self, contents: str) -> None:
        """A cargo build: it rewrites the crate's fingerprint files after its sources' mtimes."""
        (self.fingerprint / "lib-cmux_journal").write_text(contents)

    def finished_run(self) -> int:
        """A run at this head that built, then recorded. Returns the source's mtime it recorded."""
        old = time.time_ns() - 3_600 * 10**9
        os.utime(self.source, ns=(old, old))
        self.build("v2")
        self.run_step("Record source mtimes for cargo")
        return old

    def fresh_checkout(self) -> int:
        """actions/checkout writes the file fresh at the next run."""
        now = time.time_ns()
        os.utime(self.source, ns=(now, now))
        return now

    def test_unchanged_target_restores_the_recorded_mtime(self) -> None:
        recorded = self.finished_run()
        self.fresh_checkout()
        out = self.run_step("Restore source mtimes for cargo")
        self.assertIn("restored the last finished run's mtime on 1 of 1", out)
        self.assertEqual(self.source.stat().st_mtime_ns, recorded)

    def test_target_built_since_the_record_restores_nothing(self) -> None:
        recorded = self.finished_run()
        # A later run built other source (an older base, without seal_compacted) into the same target and
        # wrote no record, then the cache disk was committed.
        time.sleep(0.01)
        self.build("v1 without seal_compacted")
        fresh = self.fresh_checkout()
        out = self.run_step("Restore source mtimes for cargo")
        # Before: the record's mtime came back, older than the v1 build, and cargo kept v1.
        self.assertNotEqual(self.source.stat().st_mtime_ns, recorded, out)
        self.assertEqual(self.source.stat().st_mtime_ns, fresh)
        self.assertIn("target dir changed since the last record", out)
        self.assertFalse(self.record.exists(), "a used record is dropped before the command runs")

    def test_record_of_the_old_shape_restores_nothing(self) -> None:
        self.record.parent.mkdir(parents=True, exist_ok=True)
        blob = git(self.repo, "rev-parse", "HEAD:journal.rs")
        self.record.write_text(json.dumps({"journal.rs": [blob, 1]}))
        fresh = self.fresh_checkout()
        self.run_step("Restore source mtimes for cargo")
        self.assertEqual(self.source.stat().st_mtime_ns, fresh)

    def test_both_steps_run_for_every_command(self) -> None:
        # A script can run cargo without the command naming it; skipping the record then left a stale one.
        for name in ("Restore source mtimes for cargo", "Record source mtimes for cargo"):
            self.assertNotIn("inputs.command", step_if(name), name)


if __name__ == "__main__":
    unittest.main()
