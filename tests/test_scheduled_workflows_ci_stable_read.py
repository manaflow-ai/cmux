#!/usr/bin/env python3
"""Scheduled workflows run the checked-in ``scripts/ci`` tree.

The old RFD 0284 overlay made every scheduled workflow start a separate job,
fetch a remote scripts tree, upload it, and download it again into the caller.
The checked-in tree is the source of truth for the workflow commit, so this
guard keeps that remote overlay path from returning.
"""
from __future__ import annotations

import re
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
STALE_MARKERS = (
    "ci-infra-overlay.yml",
    "ci-infra-overlay-*",
    "Lay ci-stable scripts/ci (RFD 0284)",
)
ON_KEY = re.compile(r"^(?:on|\"on\"|'on'|true):\s*$")
SCHEDULE_KEY = re.compile(r"^[ \t]+schedule:")


def scheduled(text: str) -> bool:
    """Return whether the workflow declares an ``on: schedule`` trigger."""
    in_on = False
    for line in text.splitlines():
        if ON_KEY.match(line):
            in_on = True
        elif in_on and line.strip() and not line[0].isspace() and not line.startswith("#"):
            in_on = False
        elif in_on and SCHEDULE_KEY.match(line):
            return True
    return False


def findings(wf_dir: Path) -> list[str]:
    out: list[str] = []
    for path in sorted(wf_dir.glob("*.y*ml")):
        text = path.read_text()
        if not scheduled(text):
            continue
        for marker in STALE_MARKERS:
            if marker in text:
                out.append(f"{path.name}: scheduled workflow still contains {marker}")
    return out


SCHEDULED_WF = """name: scheduled
on:
  schedule:
    - cron: \"1 1 * * *\"
jobs:
  check:
    steps:
      - uses: actions/checkout@x
      - run: python3 scripts/ci/check.py
"""
DISPATCH_WF = SCHEDULED_WF.replace("  schedule:\n    - cron: \"1 1 * * *\"\n", "  workflow_dispatch:\n")


def self_test() -> None:
    with tempfile.TemporaryDirectory() as directory:
        wf_dir = Path(directory)
        (wf_dir / "clean.yml").write_text(SCHEDULED_WF)
        (wf_dir / "dispatch.yml").write_text(DISPATCH_WF)
        assert findings(wf_dir) == []
        (wf_dir / "stale.yml").write_text(SCHEDULED_WF.replace(
            "      - run: python3 scripts/ci/check.py\n",
            "      - name: Lay ci-stable scripts/ci (RFD 0284)\n"
            "        uses: actions/download-artifact@x\n"
            "          pattern: ci-infra-overlay-*\n",
        ))
        assert findings(wf_dir) == [
            "stale.yml: scheduled workflow still contains ci-infra-overlay-*",
            "stale.yml: scheduled workflow still contains Lay ci-stable scripts/ci (RFD 0284)",
        ]


def main() -> int:
    self_test()
    findings_list = findings(ROOT / ".github" / "workflows")
    if findings_list:
        print("\n".join(findings_list))
        return 1
    n = sum(1 for path in (ROOT / ".github" / "workflows").glob("*.y*ml") if scheduled(path.read_text()))
    print(f"ok: {n} scheduled workflows use their checked-in scripts/ci tree")
    return 0


if __name__ == "__main__":
    sys.exit(main())
