"""A step before the warm checkout runs from the publication tooling, never the empty workspace.

nightly-next-one, 2026-12-10: #79079 turned the inline body of 'Adopt the Nightly build source reservation' into
`bash scripts/ci/nightly-steps/inline-25-...sh`. That step runs before the warm checkout fills the workspace, so on the
signing Mac the path did not exist (exit 127) and the lane went red seven runs in a row. Scripts a step needs before
the warm checkout come from .publish-tooling ($PUBLISH_TOOLING). RFD 0284 step 3 dropped .github/ci-infra.manifest, so
which nightly-steps scripts the cmux-infra overlay ships is cmux-infras to check, not this repos.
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
WORKFLOWS = ROOT / ".github/workflows"
WARM = "nightly-steps/warm-checkout.sh"
BARE = re.compile(r"(?<![\w./$}-])(?:\./)?scripts/ci/[\w./-]+")


def guarded(run: str, path: str) -> bool:
    """`[ -f scripts/ci/X ]` before using it: the step chooses another copy when the workspace has none."""
    return f"-f {path}" in run or f'-f "{path}"' in run


def fills_on_the_owned_mac(step: dict) -> bool:
    """A checkout into the workspace root that also runs on a self-hosted Mac (not one only GitHub-hosted runs)."""
    uses = str(step.get("uses") or "")
    return ("checkout" in uses and "path" not in (step.get("with") or {})
            and "runner.environment != 'self-hosted'" not in str(step.get("if") or ""))


class StepsBeforeTheWarmCheckout(unittest.TestCase):
    def test_no_step_before_the_warm_checkout_runs_a_workspace_script(self) -> None:
        bad = []
        for wf in sorted(WORKFLOWS.glob("*.yml")):
            jobs = (_safe_load_yaml(wf.read_text()) or {}).get("jobs") or {}
            for name, job in jobs.items():
                steps = job.get("steps") or []
                runs = [str(s.get("run") or "") for s in steps]
                warm = next((i for i, r in enumerate(runs) if WARM in r), None)
                if warm is None:
                    continue
                for i, (step, run) in enumerate(zip(steps[:warm], runs[:warm])):
                    if any(fills_on_the_owned_mac(s) for s in steps[:i]):
                        break
                    for path in BARE.findall(run):
                        if not guarded(run, path.removeprefix("./")):
                            bad.append(f"{wf.name} {name}: {step.get('name')}: {path}")
        self.assertEqual(bad, [], "run it from \"$PUBLISH_TOOLING/ci/...\" (.publish-tooling), the workspace is empty")


if __name__ == "__main__":
    unittest.main()
