#!/usr/bin/env python3
"""stepgraph.py's invariants on small jobs: each one fails the break it names and passes the fix."""
from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import stepgraph as g  # noqa: E402

BB = "python3 scripts/ci/background_build.py"


def job(*steps: tuple[str, str], env: dict | None = None) -> dict:
    return {"jobs": {"j": {"env": env or {}, "steps": [{"name": n, "run": r} for n, r in steps]}}}


def rules(wf: dict) -> list[str]:
    return sorted({f["rule"] for f in g.check(g.steps_of(wf, "j", HERE))[0]})


SYNC = [("Build", "make"), ("Notarize app ticket through final DMG", "bash scripts/ci/notarize-nightly-dmg.sh"),
        ("Publish the nightly-next download to R2", "python3 scripts/ci/upload-r2-object.py x")]
ASYNC_BAD = [("Build", "make"),
             ("Notarize app ticket through final DMG",
              f'{BB} start --state "$RUNNER_TEMP/n" notarize -- bash scripts/ci/notarize-nightly-dmg.sh'),
             ("Publish the nightly-next download to R2", "python3 scripts/ci/upload-r2-object.py x"),
             ("Wait for notarization", f'{BB} join --state "$RUNNER_TEMP/n" notarize || {BB} stop --state "$RUNNER_TEMP/n"')]
ASYNC_GOOD = ASYNC_BAD[:2] + [("Verify", "true"), ASYNC_BAD[3], ASYNC_BAD[2]]


class Invariants(unittest.TestCase):
    def test_sync_notarize_then_publish_is_clean(self) -> None:
        self.assertEqual(rules(job(*SYNC)), [])

    def test_async_notarize_publishing_before_its_join_fails(self) -> None:
        self.assertIn("publish-before-staple", rules(job(*ASYNC_BAD)))
        self.assertNotIn("publish-before-staple", rules(job(*ASYNC_GOOD)))

    def test_publish_with_no_staple_at_all_fails(self) -> None:
        self.assertIn("publish-before-staple", rules(job(SYNC[0], SYNC[2])))

    def test_background_never_joined_fails(self) -> None:
        wf = job(("a", f'{BB} start --state "$RUNNER_TEMP/s" x -- sleep 1'), ("b", "true"))
        self.assertIn("never-joined", rules(wf))
        wf = job(("a", f'{BB} start --state "$RUNNER_TEMP/s" x -- sleep 1'), ("b", f'{BB} stop --state "$RUNNER_TEMP/s"'))
        self.assertNotIn("never-joined", rules(wf))

    def test_two_cargo_builds_on_one_target_dir_fail(self) -> None:
        bg = f'{BB} start --state "$RUNNER_TEMP/s" tui -- env CARGO_TARGET_DIR=/v/target cargo build -p a'
        wf = job(("start", bg), ("compile", "cargo build -p b"), ("join", f'{BB} join --state "$RUNNER_TEMP/s" tui'),
                 env={"CARGO_TARGET_DIR": "/v/target"})
        self.assertIn("shared-resource", rules(wf))
        wf["jobs"]["j"]["steps"][1]["run"] = "CARGO_TARGET_DIR=/v/target-b cargo build -p b"
        wf["jobs"]["j"]["env"] = {}
        self.assertNotIn("shared-resource", rules(wf))

    def test_strict_join_is_resume_unsafe_a_guarded_one_is_not(self) -> None:
        start = ("a", f'{BB} start --state "$RUNNER_TEMP/s" x -- sleep 1')
        self.assertIn("resume-unsafe", rules(job(start, ("b", "true"), ("c", f'{BB} join --state "$RUNNER_TEMP/s" x'))))
        guarded = ("c", f'if [ -d "$RUNNER_TEMP/s" ] && {BB} join --state "$RUNNER_TEMP/s" x; then echo ok; fi')
        self.assertNotIn("resume-unsafe", rules(job(start, ("b", "true"), guarded)))


class OverlayBins(unittest.TestCase):
    def test_each_graph_uses_its_own_overlay_bin(self) -> None:
        with tempfile.TemporaryDirectory(prefix="stepgraph-bin-") as tmp:
            root = Path(tmp)
            head = root / "head"
            base = root / "base"
            head.mkdir()
            base.mkdir()
            (head / "policy.sh").write_text("echo head-policy\n")
            (base / "policy.sh").write_text("echo base-policy\n")
            wf = job(("Policy", "true"))
            overlay = {"step_overrides": {"Policy": "$BIN/policy.sh"}}

            head_step = g.steps_of(wf, "j", HERE, overlay, head)[0]
            base_step = g.steps_of(wf, "j", HERE, overlay, base)[0]

            self.assertIn("head-policy", head_step.text)
            self.assertNotIn("base-policy", head_step.text)
            self.assertIn("base-policy", base_step.text)
            self.assertNotIn("head-policy", base_step.text)


if __name__ == "__main__":
    unittest.main()
