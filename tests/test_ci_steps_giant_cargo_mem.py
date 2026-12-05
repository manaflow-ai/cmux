#!/usr/bin/env python3
"""A ci/run step that compiles a giant crate (acpmux, cmux-tui, cmux-tui-core) caps cargo at the slot's memory first.

tests/test_ci_cargo_mem_env_sourced.py guards workflow steps; a ci/steps.toml (or ci/steps.d/) step's `run` is not a
workflow step, so agent-pane-real-acpmux built acpmux at the runner's default jobs=2 inside an 8 GiB slot and the kernel
SIGKILLed the acpmux lib rustc twice (PR 74056, web-browser job 144921549666, 2026-12-04). Such a step sources
scripts/ci/cargo-mem-env.sh (one job per 6 GiB, the giant rustc one at a time) before its first cargo compile, and
lists the script and the two it runs among its inputs, so a change to them reruns the step.

    python3 tests/test_ci_steps_giant_cargo_mem.py
"""
from __future__ import annotations

import re
import tomllib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
GIANT = re.compile(r"(?m)^[^#\n]*\bcargo\s+(?:\+\S+\s+)?(?:build|test|run|check|clippy)\b[^\n]*-p\s+(acpmux|cmux-tui|cmux-tui-core|cmux-tui-lib)(?![\w-])")
SOURCED = re.compile(r"(?m)^\s*(?:source|\.)\s[^#\n]*scripts/ci/cargo-mem-env\.sh\b")
HELPERS = ("scripts/ci/cargo-mem-env.sh", "scripts/ci/cargo-mem-jobs.sh", "scripts/ci/cargo-giant-lock.sh")


def steps() -> dict[str, dict]:
    out = dict(tomllib.loads((ROOT / "ci/steps.toml").read_text()).get("step", {}))
    for path in sorted((ROOT / "ci/steps.d").glob("*.toml")):
        out.update(tomllib.loads(path.read_text()).get("step", {}))
    return out


def problems(all_steps: dict[str, dict]) -> list[str]:
    out = []
    for name, step in sorted(all_steps.items()):
        run = str(step.get("run", ""))
        giant = GIANT.search(run)
        if not giant:
            continue
        sourced = SOURCED.search(run)
        if not sourced or sourced.start() > giant.start():
            out.append(f"{name}: compiles {giant.group(1)} without sourcing scripts/ci/cargo-mem-env.sh first")
        missing = [h for h in HELPERS if h not in step.get("inputs", [])]
        if missing:
            out.append(f"{name}: inputs lack {', '.join(missing)}")
    return out


class GiantCargoMemTest(unittest.TestCase):
    def test_every_giant_compile_step_caps_cargo_first(self) -> None:
        self.assertEqual(problems(steps()), [])

    def test_the_guard_names_an_uncapped_step(self) -> None:
        bad = {"x": {"run": "cd cmux-tui\nCARGO_INCREMENTAL=0 cargo build --locked -p acpmux --bin acpmux\n", "inputs": []}}
        self.assertEqual(len(problems(bad)), 2, problems(bad))


if __name__ == "__main__":
    unittest.main()
