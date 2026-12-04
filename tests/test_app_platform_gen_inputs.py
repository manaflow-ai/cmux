"""gen-cmux-global.ts's catalog inputs reach every run that checks or repairs its output.

ci/steps.toml's app-platform step, app-platform.yml's push run (the detector on the base) and
cmux-next-base-autofix.yml's push run (the repair) each list the paths that start them. When a catalog the
generator reads (loadCatalog) was missing from the push lists, a change to it left generated/ and
schema/merged/ stale on feat-cmux-next with no run to catch or repair it (hosted#732, 11-27 and 11-30).
"""
from __future__ import annotations

import re
import tomllib
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
GEN = ROOT / "cmux-tui/crates/cmux-app-host/tools/gen-cmux-global.ts"


def push_paths(workflow: str) -> list[str]:
    doc = yaml.safe_load((ROOT / ".github/workflows" / workflow).read_text())
    on = doc.get("on", doc.get(True))
    return on["push"]["paths"]


def catalog_inputs() -> list[str]:
    body = GEN.read_text().split("export function loadCatalog", 1)[1].split("\n}\n", 1)[0]
    return re.findall(r'readJSON\("([^"]+)"\)', body)


class GenInputsReachEveryRun(unittest.TestCase):
    def test_the_generator_reads_catalogs(self) -> None:
        self.assertGreaterEqual(len(catalog_inputs()), 3)

    def test_each_catalog_starts_the_step_the_detector_and_the_repair(self) -> None:
        steps = tomllib.loads((ROOT / "ci/steps.toml").read_text())["step"]["app-platform"]["inputs"]
        lists = {
            "ci/steps.toml app-platform": steps,
            "app-platform.yml push": push_paths("app-platform.yml"),
            "cmux-next-base-autofix.yml push": push_paths("cmux-next-base-autofix.yml"),
        }
        for path in catalog_inputs():
            for name, paths in lists.items():
                with self.subTest(path=path, list=name):
                    self.assertTrue(
                        any(Path(path).match(p) or path == p or (p.endswith("/**") and path.startswith(p[:-2])) for p in paths),
                        f"{path} (read by gen-cmux-global.ts loadCatalog) is missing from {name}",
                    )


if __name__ == "__main__":
    unittest.main()
