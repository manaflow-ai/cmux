"""No workflow may route a job to a retired GCP runner label when the repository variables are unset.

Leo: "get rid of the old bad labels" and "GCP stays at 0". The GCP pools (cmux-gcp-* and
cmux-fleet-linux-x64) run at max_vms 0. A job whose runs-on, or a reusable workflow's runner input, falls back to
one of those labels waits on the few owned runners that still list it for compatibility, or on none at all:
2026-12-10 a nightly job sat 12 min on cmux-gcp-nightly-x64, and cmux-fleet-linux-x64 plus cmux-has-netem had no
carrier for 67 min. Owned Linux jobs name cmux-linux (with cmux-has-netem for the netem route, never Blacksmith),
and nightly-owned work names its reserved nightly label (RFD 0021 Option 4).

The check reads every non-comment workflow line and fails on any quoted retired label that is not only the
operand of a comparison (`fromJSON(vars.RUNNER_POOLS).linux_32 == 'cmux-fleet-linux-x64'` tests a variable's
value and routes nothing). A literal behind `vars.X ||` is exactly the unset-variable default this guards.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
RETIRED = re.compile(r"\bcmux-gcp-[A-Za-z0-9-]+|\bcmux-fleet-linux-x64(?:-light)?(?![A-Za-z0-9-])|\bcmux-freestyle-linux-x64\b")
QUOTED = re.compile(r"'[^']*'|\"[^\"]*\"")
COMPARISON = re.compile(r"(?:==|!=)\s*'[^']*'|'[^']*'\s*(?:==|!=)")
# Open pull requests that already move these lines; delete each entry when its PR merges.
PENDING = {
    ("backend.yml", '"cmux-fleet-linux-x64","cmux-has-netem"'): "cmux#78697",
}


def code_part(line: str) -> str:
    """The line without a trailing YAML comment (a ` #` outside quotes)."""
    out, quote = [], ""
    for i, ch in enumerate(line):
        if quote:
            quote = "" if ch == quote else quote
        elif ch in "'\"":
            quote = ch
        elif ch == "#" and (i == 0 or line[i - 1].isspace()):
            break
        out.append(ch)
    return "".join(out)


def retired_routes(name: str, text: str) -> list[str]:
    found = []
    for number, line in enumerate(text.splitlines(), 1):
        code = code_part(line)
        if not code.strip():
            continue
        if any(name == file and marker in code for (file, marker) in PENDING):
            continue
        routed = COMPARISON.sub("", code)
        for literal in QUOTED.findall(routed):
            if RETIRED.search(literal):
                found.append(f"{name}:{number}: {literal}")
    return found


class NoRetiredGcpLabelDefaults(unittest.TestCase):
    def test_no_workflow_falls_back_to_a_retired_gcp_label(self) -> None:
        found = [hit for path in sorted(WORKFLOWS.glob("*.y*ml"))
                 for hit in retired_routes(path.name, path.read_text(encoding="utf-8"))]
        self.assertEqual(found, [], "route these jobs to cmux-linux (owned) or the reserved nightly label, "
                                    "never a cmux-gcp-* or cmux-fleet-linux-x64 label")

    def test_detector_catches_each_form(self) -> None:
        bad = [
            "    runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-fleet-linux-x64' }}",
            "    runs-on: ${{ vars.CMUX_TUI_NIGHTLY_RUNNER || 'cmux-gcp-nightly-x64' }}",
            "    runs-on: ${{ fromJSON('[\"cmux-fleet-linux-x64\",\"cmux-has-netem\"]') }} # frozen-label: x",
            "      runner: 'cmux-gcp-lane-x64'",
            "    runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-fleet-linux-x64-light' }}",
        ]
        for line in bad:
            with self.subTest(line=line):
                self.assertTrue(retired_routes("x.yml", line))
        good = [
            "    runs-on: ${{ vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}",
            "      linux_fat_runner: ${{ fromJSON(vars.RUNNER_POOLS).linux_32 == 'cmux-fleet-linux-x64' && 'cmux-owned-build-x64' || '' }}",
            "    # cmux-gcp-nightly-x64 was retired",
        ]
        for line in good:
            with self.subTest(line=line):
                self.assertEqual(retired_routes("x.yml", line), [])

    def test_pending_entries_name_an_open_pr(self) -> None:
        for (file, _), pr in PENDING.items():
            self.assertRegex(pr, r"^cmux#\d+$")


if __name__ == "__main__":
    unittest.main()
