#!/usr/bin/env python3
"""Every CI bun is the repository's bun: webviews/package.json devEngines.packageManager.

210 `oven-sh/setup-bun` steps in .github/ install bun. Without `bun-version` the action installs the newest bun, so a
bun release can turn a job red with no change in the repository, and only on the jobs that float (on 2026-12-04
cloud-selftest.yml was the one). A literal pin that differs from devEngines is a bump that missed a file: the job builds
with another bun than the one the webviews and the nightly's web bundles were checked with. A pin read at run time
(`${{ steps.bun-pin.outputs.version }}`, the shared reader scripts/webviews_bun_version.py) passes.
"""
from __future__ import annotations

import json
import unittest
from pathlib import Path

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)

ROOT = Path(__file__).resolve().parents[1]


def repository_bun() -> str:
    engines = json.loads((ROOT / "webviews/package.json").read_text(encoding="utf-8"))["devEngines"]
    assert engines["packageManager"]["name"] == "bun"
    return engines["packageManager"]["version"]


def setup_bun_steps() -> list[tuple[str, str, str]]:
    """(file, step name, bun-version) of every setup-bun step in the workflows and the composite actions."""
    files = sorted((ROOT / ".github/workflows").glob("*.y*ml")) + sorted((ROOT / ".github/actions").rglob("action.y*ml"))
    found = []
    for path in files:
        doc = _safe_load_yaml(path.read_text(encoding="utf-8")) or {}
        lists = [job.get("steps") or [] for job in (doc.get("jobs") or {}).values() if isinstance(job, dict)]
        if isinstance(doc.get("runs"), dict):
            lists.append(doc["runs"].get("steps") or [])
        for steps in lists:
            for step in steps:
                if isinstance(step, dict) and str(step.get("uses", "")).startswith("oven-sh/setup-bun@"):
                    version = str((step.get("with") or {}).get("bun-version") or "")
                    found.append((str(path.relative_to(ROOT)), str(step.get("name") or step["uses"]), version))
    return found


def problems(steps: list[tuple[str, str, str]], pin: str) -> list[str]:
    out = []
    for path, name, version in steps:
        if not version:
            out.append(f"{path}: {name}: no bun-version, so it installs the newest bun; pin \"{pin}\"")
        elif not version.startswith("${{") and version != pin:
            out.append(f"{path}: {name}: bun {version}, but webviews/package.json devEngines says {pin}")
    return out


class BunPinTest(unittest.TestCase):
    def test_every_setup_bun_installs_the_repository_bun(self) -> None:
        steps = setup_bun_steps()
        self.assertGreater(len(steps), 100, "the scan found the setup-bun steps")
        self.assertEqual(problems(steps, repository_bun()), [])

    def test_a_floating_or_stale_pin_is_named(self) -> None:
        found = problems([("a.yml", "s", ""), ("b.yml", "s", "1.3.14"), ("c.yml", "s", "${{ steps.p.outputs.v }}"),
                          ("d.yml", "s", "1.4.4")], "1.4.4")
        self.assertEqual(len(found), 2)
        self.assertIn("installs the newest bun", found[0])
        self.assertIn("1.3.14", found[1])


if __name__ == "__main__":
    unittest.main()
