#!/usr/bin/env python3
"""A CI job that builds the app with scripts/reload.sh sets up bun before it.

reload.sh builds the cmux-next web bundles (scripts/cmux-next/build-web-bundles.sh), which refuse a runner with no bun
at webviews/package.json's pin. A self-hosted Mac does not carry bun on the runner's PATH, so a job that leaves the
setup out fails after its Rust helpers built, ten minutes in. The live code seed (cmux-next-live-code-seed.yml,
`scripts/live-code/seed.sh build`, which runs reload.sh) had no bun step and failed on every Mac it reached on
2026-12-11 and 12-12 ("error: the cmux-next web bundles need bun 1.4.4 or newer", job 150504035209), while
reload-build.yml, which runs the same reload.sh, sets bun up.

Each job step that runs reload.sh, or seed.sh build, must come after an `oven-sh/setup-bun` step (or
scripts/ci/ensure-bun.sh) in the same job. tests/test_ci_bun_pin.py keeps the version at the pin.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"

# A run line that builds the app through reload.sh: reload.sh itself, or the live code seed's build.
BUILDS = re.compile(r"(?m)^(?!\s*#).*(?:scripts/reload\.sh(?:\s|$|\\)|scripts/live-code/seed\.sh\s+build\b)")


def sets_up_bun(step: dict) -> bool:
    return str(step.get("uses", "")).startswith("oven-sh/setup-bun@") or "scripts/ci/ensure-bun.sh" in str(step.get("run", ""))


def problems(doc: dict, name: str) -> list[str]:
    out = []
    for job_id, job in (doc.get("jobs") or {}).items():
        if not isinstance(job, dict):
            continue
        bun = False
        for step in job.get("steps") or []:
            if not isinstance(step, dict):
                continue
            if BUILDS.search(str(step.get("run", ""))):
                label = step.get("name") or "a run step"
                if not bun:
                    out.append(f"{name}: {job_id}: {label} builds the web bundles with no setup-bun step before it")
            bun = bun or sets_up_bun(step)
    return out


class WebBundleBuildersSetUpBunTest(unittest.TestCase):
    def test_every_reload_build_job_sets_up_bun_first(self) -> None:
        found = []
        scanned = 0
        for path in sorted(WORKFLOWS.glob("*.y*ml")):
            text = path.read_text(encoding="utf-8")
            if not BUILDS.search(text):
                continue
            scanned += 1
            found += problems(_safe_load_yaml(text) or {}, path.name)
        self.assertGreater(scanned, 1, "the scan found the workflows that run reload.sh")
        self.assertEqual(found, [])

    def test_a_missing_setup_is_named(self) -> None:
        doc = {"jobs": {
            "bare": {"steps": [{"name": "Build", "run": "bash scripts/live-code/seed.sh build HEAD"}]},
            "late": {"steps": [{"name": "Build", "run": "./scripts/reload.sh --tag x"},
                               {"uses": "oven-sh/setup-bun@abc"}]},
            "ready": {"steps": [{"uses": "oven-sh/setup-bun@abc"},
                                {"name": "Build", "run": "./scripts/reload.sh --tag x"}]},
            "ensured": {"steps": [{"run": "bash scripts/ci/ensure-bun.sh 1.4.4 \"$RUNNER_TEMP/bun\""},
                                  {"name": "Build", "run": "./scripts/reload.sh --tag x"}]},
            "commented": {"steps": [{"run": "# scripts/reload.sh is not run here\necho ok"}]},
        }}
        found = problems(doc, "w.yml")
        self.assertEqual(len(found), 2, found)
        self.assertTrue(all(": bare: " in f or ": late: " in f for f in found))


if __name__ == "__main__":
    unittest.main()
