#!/usr/bin/env python3
"""Regression guards for Step-Results Wave 22 false-hit input closures."""

from __future__ import annotations

import re
import tomllib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
STEPS_TOML = ROOT / "ci/steps.toml"


def _is_covered(rel: str, inputs: list[str]) -> bool:
    for inp in inputs:
        if inp == rel:
            return True
        if inp.endswith("/**"):
            prefix = inp[:-3]
            if rel == prefix or rel.startswith(prefix + "/"):
                return True
    return False


class StepResultsWave22Tests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.steps = tomllib.loads(STEPS_TOML.read_text(encoding="utf-8"))["step"]

    def test_ios_matrix_protocol_covers_all_transitive_cargo_path_deps(self) -> None:
        """Every external Cargo path dependency of cmux-next-ios/rust must be in ios-matrix-protocol inputs."""
        inputs = self.steps["ios-matrix-protocol"]["inputs"]
        visited: set[Path] = set()
        queue = list((ROOT / "cmux-next-ios/rust").rglob("Cargo.toml"))
        missing: list[str] = []
        while queue:
            cargo = queue.pop().resolve()
            if cargo in visited or not cargo.is_file():
                continue
            visited.add(cargo)
            txt = cargo.read_text(encoding="utf-8")
            for m in re.finditer(r'path\s*=\s*"([^"]+)"', txt):
                target = (cargo.parent / m.group(1)).resolve()
                if not target.exists():
                    continue
                try:
                    rel = target.relative_to(ROOT.resolve()).as_posix()
                except ValueError:
                    continue
                if not rel.startswith("cmux-next-ios/rust") and not _is_covered(rel, inputs):
                    missing.append(rel)
                sub_cargo = target / "Cargo.toml"
                if sub_cargo.is_file() and sub_cargo.resolve() not in visited:
                    queue.append(sub_cargo)
        self.assertEqual(
            sorted(set(missing)),
            [],
            "cmux-next-ios/rust Cargo path deps missing from [step.ios-matrix-protocol].inputs",
        )

    def test_r2_upload_covers_transitive_channel_and_deadline_scripts(self) -> None:
        inputs = set(self.steps["r2-upload"]["inputs"])
        required = {
            "scripts/ci/cmux-machine-channel.py",
            "scripts/ci/nightly_version.py",
            "scripts/ci/screen_sharing_helper_release.py",
            "scripts/ci/cmux_tui_queued_leg_watch.py",
            "scripts/ci/job_deadline.sh",
            "scripts/cmux-next/git_batch.py",
        }
        self.assertEqual(sorted(required - inputs), [])


if __name__ == "__main__":
    unittest.main()
