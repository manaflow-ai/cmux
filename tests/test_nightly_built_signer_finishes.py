#!/usr/bin/env python3
"""A nightly-next signer that has a built app signs and publishes; newest-wins only applies before any compile.

With the signer split, nightly-next-one starts after nightly-next-build compiled the app and passed its digest.
Its "Leave the push slot to a newer nightly-next push" step left anyway whenever nightly-next had moved, so under a
steady flow of pushes every signer threw a finished build away (2026-12-11 07:35Z-10:36Z: twelve runs, one
publish). The leave now runs only when no built app is waiting.

Run: python3 tests/test_nightly_built_signer_finishes.py (under 1 s, no network).
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from nightly_workflow_text import nightly_text  # noqa: E402
from test_nightly_trusted_routing import evaluate, parse_expression  # noqa: E402  (the nightly if: evaluator)

import yaml  # noqa: E402

DOC = yaml.safe_load(nightly_text())
PUSH = {"github.ref": "refs/heads/nightly-next", "github.event_name": "push", "needs.decide.outputs.push_like": "true"}


def step(job: str, name: str) -> dict:
    return next(s for s in DOC["jobs"][job]["steps"] if isinstance(s, dict) and s.get("name") == name)


def runs(job: str, name: str, context: dict) -> bool:
    return bool(evaluate(parse_expression(step(job, name)["if"]), context))


class BuiltSignerFinishes(unittest.TestCase):
    LEAVE = "Leave the push slot to a newer nightly-next push"

    def test_a_signer_with_a_built_app_never_leaves(self) -> None:
        self.assertFalse(runs("nightly-next-one", self.LEAVE,
                              {**PUSH, "needs.nightly-next-build.outputs.app_sha256": "a" * 64}))

    def test_a_signer_with_no_built_app_still_leaves_to_a_newer_push(self) -> None:
        self.assertTrue(runs("nightly-next-one", self.LEAVE, {**PUSH, "needs.nightly-next-build.outputs.app_sha256": ""}))

    def test_the_signer_still_needs_the_build_job(self) -> None:
        self.assertIn("nightly-next-build", DOC["jobs"]["nightly-next-one"]["needs"])

    def test_a_newer_push_still_wins_before_any_compile(self) -> None:
        build_leave = "Leave the build slot to a newer nightly-next push"
        self.assertTrue(runs("resolve-nightly-cmux-tui-client", build_leave, PUSH))


if __name__ == "__main__":
    unittest.main()
