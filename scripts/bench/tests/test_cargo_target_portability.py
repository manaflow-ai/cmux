"""Check that the recorded rows preserve the probe's five build cases."""
from __future__ import annotations

from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from benchlib.bench import Context  # noqa: E402
from benchlib.registry import load_all  # noqa: E402

FIXTURE = Path(__file__).parent / "fixtures" / "cargo_target_portability" / "probe.txt"


class CargoTargetPortabilityTest(unittest.TestCase):
    def test_dependency_counts_and_build_time(self) -> None:
        bench = load_all()["cargo-target-portability"]
        ctx = Context(
            bench=bench,
            build={"channel": "local"},
            host_role="fleet",
            host={"name": "linux", "role": "fleet", "os": "Linux", "chip": "x86_64"},
        )
        bench.ingest(ctx, FIXTURE)
        results = {(row["labels"]["case"], row["metric"]): row["value"] for row in ctx.rows}
        self.assertEqual(len(results), 15)
        self.assertEqual(results["moved-checkout", "build"], 0.515)
        self.assertEqual(results["moved-checkout", "fresh_dependency_units"], 8)
        self.assertEqual(results["moved-cargo-home", "compiled_dependency_units"], 8)
