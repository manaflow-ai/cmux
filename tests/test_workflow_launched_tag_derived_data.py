#!/usr/bin/env python3
"""A workflow that launches a tagged app keeps its build where the tag's tools look.

`scripts/reload.sh --launch` starts a tagged app that later steps drive through
`scripts/cmux-debug-cli.sh` (ios-e2e-run.sh's preflight `identify`, for one). That
helper finds the tag's CLI under CMUX_DERIVED_DATA, else the default
~/Library/Developer/Xcode/DerivedData/cmux-<tag>. A `--derived-data DIR` flag moves
the build for reload.sh alone: the app launches, its socket answers, and every
later step reports "Tagged cmux CLI not found" (iOS E2E run 49066222404,
feat-cmux-next, red since #78008). The job sets CMUX_DERIVED_DATA instead, which
reload.sh and the tag tools both read.
"""

from __future__ import annotations

import re
from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github/workflows"
RELOAD_CALL = re.compile(r"(?:^|[\s/])scripts/reload\.sh\b")


def reload_invocations(text: str) -> list[str]:
    """Each `scripts/reload.sh` call with its backslash-continued lines joined."""
    lines = text.splitlines()
    calls: list[str] = []
    index = 0
    while index < len(lines):
        line = lines[index]
        if RELOAD_CALL.search(line) and not line.lstrip().startswith("#") and "ios/scripts/reload.sh" not in line:
            joined = [line]
            while joined[-1].rstrip().endswith("\\") and index + 1 < len(lines):
                index += 1
                joined.append(lines[index])
            calls.append(" ".join(part.strip().rstrip("\\") for part in joined))
        index += 1
    return calls


class LaunchedTagDerivedDataTests(unittest.TestCase):
    def test_a_launched_tag_never_moves_its_build_with_the_flag(self) -> None:
        offenders: list[str] = []
        for workflow in sorted(WORKFLOWS.glob("*.yml")):
            for call in reload_invocations(workflow.read_text(encoding="utf-8")):
                if "--launch" in call.split() and "--derived-data" in call.split():
                    offenders.append(f"{workflow.relative_to(ROOT)}: {call}")
        self.assertEqual(
            offenders,
            [],
            "a reload.sh --launch with --derived-data builds where cmux-debug-cli.sh never looks; "
            "set CMUX_DERIVED_DATA in the job env instead",
        )

    def test_ios_e2e_mac_job_exports_its_derived_data(self) -> None:
        text = (WORKFLOWS / "ios-e2e.yml").read_text(encoding="utf-8")
        job = text.split("\n  mac-ios-e2e:\n", 1)[1]
        job_env = job.split("\n    steps:\n", 1)[0]
        self.assertRegex(job_env, r"(?m)^      CMUX_DERIVED_DATA: \$\{\{ github\.workspace \}\}/\.ci-reload-derived-data$")


if __name__ == "__main__":
    unittest.main()
