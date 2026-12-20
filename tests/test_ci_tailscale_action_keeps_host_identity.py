#!/usr/bin/env python3
"""No tailscale/github-action step may run on a runner that is already a tailnet node.

A self-hosted cmux-linux runner can sit on a fleet host that is itself on the tailnet. There the
action's join reaches the HOST's tailscaled: it re-registers the host's node (renamed github-HOST) and its post-step
`tailscale logout` drops the host off the tailnet. A fleet runner host, 2026-11-29: `tailscale status` read
`Logged out.`, and the node came back as github-HOST after an agent rejoined it; the unguarded join was chief-evals.yml's "Join tailnet (model route)" on cmux-linux.

So every tailscale action step must be guarded in its own job, one of two ways:
- preceded by a step running scripts/e2e/require-fresh-tailnet-host.sh (the job refuses a host with Tailscale), or
- gated with `if:` on `steps.ID.outputs.existing`, where ID is an earlier step of the same job that reads the
  host's Tailscale first (cmux-rd-windows.yml, chief-evals.yml: the job then uses the host's own node).

Run with workflow files as arguments to check only those files.
"""

from __future__ import annotations

import re
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github/workflows"
GUARD_SCRIPT = "require-fresh-tailnet-host.sh"
EXISTING = re.compile(r"steps\.([A-Za-z0-9_-]+)\.outputs\.existing")


_YAML_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def problems(path: Path) -> list[str]:
    raw = path.read_text(encoding="utf-8")
    if "\\" not in raw and "tailscale/github-action@" not in raw:
        return []
    document = yaml.load(raw, Loader=_YAML_LOADER) or {}
    found = []
    for name, job in (document.get("jobs") or {}).items():
        if not isinstance(job, dict):
            continue
        earlier_ids: set[str] = set()
        refused = False
        for step in job.get("steps") or []:
            if not isinstance(step, dict):
                continue
            if str(step.get("uses", "")).startswith("tailscale/github-action@"):
                gates = set(EXISTING.findall(str(step.get("if", ""))))
                if not refused and not (gates & earlier_ids):
                    found.append(
                        f"{path.name}: job {name} step {step.get('name') or step.get('id') or '(unnamed)'} joins the "
                        "tailnet with no check for a runner that already is a tailnet node: on a fleet host the join "
                        "renames the host's node and its post-step logout drops the host (a fleet runner host, 2026-11-29). Run "
                        f"scripts/e2e/{GUARD_SCRIPT} before it, or gate it on an earlier step's outputs.existing."
                    )
            if GUARD_SCRIPT in str(step.get("run", "")) and "existing" not in str(step.get("run", "")):
                refused = True
            if step.get("id"):
                earlier_ids.add(str(step["id"]))
    return found


class KeepsHostIdentity(unittest.TestCase):
    def test_workflows(self) -> None:
        paths = [Path(arg) for arg in sys.argv[1:]] or sorted(WORKFLOWS.glob("*.y*ml"))
        found = [line for path in paths for line in problems(path)]
        self.assertEqual(found, [], "\n".join(found))

    def test_detector_shapes(self) -> None:
        unguarded = """
jobs:
  evals:
    steps:
      - name: Join tailnet (model route)
        id: tailnet
        uses: tailscale/github-action@abc
"""
        refused = """
jobs:
  e2e:
    steps:
      - run: ./scripts/e2e/require-fresh-tailnet-host.sh
      - uses: tailscale/github-action@abc
"""
        gated = """
jobs:
  evals:
    steps:
      - id: host
        run: echo existing=none >> "$GITHUB_OUTPUT"
      - if: steps.host.outputs.existing == 'none'
        uses: tailscale/github-action@abc
"""
        gated_on_a_later_step = """
jobs:
  evals:
    steps:
      - if: steps.host.outputs.existing == 'none'
        uses: tailscale/github-action@abc
      - id: host
        run: true
"""
        with tempfile.TemporaryDirectory() as tmp:
            for name, text, expected in (
                ("unguarded.yml", unguarded, 1),
                ("refused.yml", refused, 0),
                ("gated.yml", gated, 0),
                ("late.yml", gated_on_a_later_step, 1),
            ):
                path = Path(tmp) / name
                path.write_text(text)
                self.assertEqual(len(problems(path)), expected, name)


if __name__ == "__main__":
    unittest.main(argv=sys.argv[:1])
