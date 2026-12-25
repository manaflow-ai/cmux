"""No step runs `git clean` after its job laid the ci-stable overlay (RFD 0284).

The overlay is an untracked copy over scripts/ci (and tests): a later `git clean -f...` deletes every file it added
while the tracked files it rewrote stay rewritten, so a laid script then imports a sibling that is gone. The
feat-cmux-next post-merge batch's mac job (run 49058508906, job 150905237811) cleaned after the lay and failed with
`FileNotFoundError: scripts/ci/result_key.py`. Clean before the lay, never after it.
"""

from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

try:
    import yaml
except ImportError:
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts/ci/_vendor"))
    import yaml  # noqa: E402  (scripts/ci/_vendor/yaml)

ROOT = Path(__file__).resolve().parents[1]
_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)

WORKFLOWS = ROOT / ".github" / "workflows"
# `git clean` (or `git -C DIR clean`) with a force flag, at a command position; a comment line is skipped.
CLEAN = re.compile(r"(?:^|[;&|(!]|\bthen\b|\bdo\b)\s*git(?:\s+-C\s+\S+)?\s+clean\b[^\n;&|]*\s-[A-Za-z]*f")


def lays_overlay(step: dict) -> bool:
    return str(step.get("uses") or "").split("@")[0].endswith(".github/actions/ci-infra-lay")


def cleans(step: dict) -> bool:
    run = step.get("run")
    if not isinstance(run, str):
        return False
    return any(CLEAN.search(line) for line in run.splitlines() if not line.lstrip().startswith("#"))


def offenders(workflow: dict, name: str) -> list[str]:
    bad = []
    for job_name, job in (workflow.get("jobs") or {}).items():
        laid = None
        for index, step in enumerate((job or {}).get("steps") or []):
            if not isinstance(step, dict):
                continue
            if lays_overlay(step):
                laid = laid or step.get("name") or f"step {index}"
            elif laid and cleans(step):
                bad.append(f"{name}:{job_name}: step '{step.get('name') or index}' runs git clean after '{laid}'")
    return bad


class OverlayNotCleaned(unittest.TestCase):
    def test_the_detector_sees_a_clean_after_the_lay(self) -> None:
        wf = {"jobs": {"j": {"steps": [
            {"uses": "./.github/actions/ci-infra-lay", "with": {"path": "scripts/ci"}},
            {"run": "scripts/ci/reset-stale-submodules.sh\ngit clean -ffd"},
        ]}}}
        self.assertEqual(len(offenders(wf, "w.yml")), 1)
        wf["jobs"]["j"]["steps"].reverse()
        self.assertEqual(offenders(wf, "w.yml"), [])
        self.assertEqual(offenders({"jobs": {"j": {"steps": [
            {"uses": "./.github/actions/ci-infra-lay", "with": {"path": "tests", "what": "tests"}},
            {"run": "# git clean -ffd would drop the overlay\necho ok"},
        ]}}}, "w.yml"), [])

    def test_no_workflow_cleans_after_the_overlay_lay(self) -> None:
        bad: list[str] = []
        for wf in sorted(WORKFLOWS.glob("*.yml")):
            text = wf.read_text(encoding="utf-8")
            if "ci-infra-" not in text or "clean" not in text:
                continue
            bad += offenders(_safe_load_yaml(text) or {}, wf.name)
        self.assertEqual(bad, [], "a git clean after the lay deletes the overlay's added files; clean before it:\n"
                         + "\n".join(bad))


if __name__ == "__main__":
    unittest.main()
