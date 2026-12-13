"""A job that runs the ci-infra lay action (`uses: ./.github/actions/ci-infra-lay`, RFD 0284) checks the action out
first, in every sparse checkout before it: the host-mirror one (`./.github/actions/mirror-checkout` with `sparse`)
as well as the actions/checkout fallback (`sparse-checkout`). Only the fallback listed it after cmux#82176, so on a
host whose mirror served the checkout the lay step failed "Can't find 'action.yml' ... under
.github/actions/ci-infra-lay" (feat-cmux-next cmux-tui artifacts run 49098525601: tree-owner-wait,
adopt-commit-manifest, verify-cdn-publication)."""

from __future__ import annotations

import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
LAY = ".github/actions/ci-infra-lay"


def _covers(spec: str) -> bool:
    for line in spec.splitlines():
        p = line.strip().lstrip("/").rstrip("/")
        if not p or p.startswith("!"):
            continue
        if p in ("*", "**") or p == LAY or LAY.startswith(p + "/"):
            return True
    return False


def missing_lay_paths(workflows: dict[str, dict]) -> list[str]:
    bad = []
    for wf, doc in sorted(workflows.items()):
        for name, job in ((doc or {}).get("jobs") or {}).items():
            steps = [s for s in (job or {}).get("steps") or [] if isinstance(s, dict)]
            if not any(s.get("uses") == "./" + LAY for s in steps):
                continue
            for i, step in enumerate(steps):
                uses, given = step.get("uses", ""), step.get("with") or {}
                if uses == "./" + LAY:
                    break
                spec = None
                if uses == "./.github/actions/mirror-checkout":
                    spec = given.get("sparse")
                elif uses.startswith("actions/checkout@"):
                    spec = given.get("sparse-checkout")
                if spec and not _covers(spec):
                    bad.append(f"{wf}: {name}: step {step.get('name') or step.get('id') or i} ({uses.split('@')[0]})")
    return bad


class CiInfraLayCheckoutSparse(unittest.TestCase):
    def test_every_sparse_checkout_before_the_lay_carries_the_action(self) -> None:
        workflows = {p.name: yaml.load(p.read_text(), Loader=yaml.BaseLoader)
                     for p in sorted((ROOT / ".github/workflows").glob("*.yml"))}
        self.assertEqual(missing_lay_paths(workflows), [])

    def test_a_mirror_sparse_set_without_the_action_is_caught(self) -> None:
        job = {"steps": [
            {"uses": "./.github/actions/mirror-checkout", "with": {"sparse": "scripts/ci/x.py\n"}},
            {"uses": "actions/checkout@abc", "with": {"sparse-checkout": "scripts/ci/x.py\n" + LAY + "\n"}},
            {"uses": "./" + LAY},
        ]}
        self.assertEqual(len(missing_lay_paths({"w.yml": {"jobs": {"j": job}}})), 1)
        job["steps"][0]["with"]["sparse"] += LAY + "\n"
        self.assertEqual(missing_lay_paths({"w.yml": {"jobs": {"j": job}}}), [])
        job["steps"][0]["with"]["sparse"] = ".github/actions/\n"
        self.assertEqual(missing_lay_paths({"w.yml": {"jobs": {"j": job}}}), [])


if __name__ == "__main__":
    unittest.main()
