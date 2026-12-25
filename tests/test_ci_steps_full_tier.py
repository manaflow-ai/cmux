#!/usr/bin/env python3
"""ci_steps.py: a `tier = "full"` step runs only where `--tier full` asks for every step (a pull request with full-ci).

The base legs and the post-merge batch ask for `--tier push`: every step but those. Before, "full" was the only word for
"more than a pull request's own run", so a step kept for full-ci ran on every base leg too.
"""
from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))

import ci_steps  # noqa: E402

TABLE = '''
[jobs]
linux = "one machine"
[setup]
linux = "true"
[tools]
'''


def step(name: str, extra: str) -> str:
    return f'''
[step.{name}]
job = "linux"
title = "{name}"
about = "{name}"
timeout = 60
inputs = ["src/**"]
{extra}
run = "true"
'''


def load(*steps: str) -> ci_steps.Table:
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "steps.toml"
        path.write_text(TABLE + "".join(steps), encoding="utf-8")
        return ci_steps.load(path)


class FullTier(unittest.TestCase):
    def test_only_the_full_tier_runs_a_full_step(self) -> None:
        table = load(step("own", ""), step("after", 'tier = "push"'), step("repeat", 'tier = "full"'))
        for tier, want in (("pr", ["own"]), ("push", ["own", "after"]), ("full", ["own", "after", "repeat"])):
            with self.subTest(tier=tier):
                self.assertEqual(ci_steps.route(table, ["src/a"], tier=tier).get("linux"), want)
                # An unknown diff routes every step of the tier, and no other.
                self.assertEqual(ci_steps.route(table, None, tier=tier).get("linux"), want)

    def test_a_full_step_is_never_the_landings_or_the_nightlys_check(self) -> None:
        for extra in ("land_gate = true", 'nightly = ["nightly.yml:build:Test"]'):
            with self.subTest(extra=extra), self.assertRaisesRegex(ci_steps.TableError, "full step cannot"):
                load(step("repeat", 'tier = "full"\n' + extra))


if __name__ == "__main__":
    unittest.main()
