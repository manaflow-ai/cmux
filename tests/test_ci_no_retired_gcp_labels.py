"""No workflow may route a job to a retired GCP runner label when the repository variables are unset.

Leo: "get rid of the old bad labels" and "GCP stays at 0". The GCP pools (cmux-gcp-* and
cmux-fleet-linux-x64) run at max_vms 0. A job whose runs-on, or a reusable workflow's runner input, falls back to
one of those labels waits on the few owned runners that still list it for compatibility, or on none at all:
2026-12-10 a nightly job sat 12 min on cmux-gcp-nightly-x64, and cmux-fleet-linux-x64 plus cmux-has-netem had no
carrier for 67 min. Owned Linux jobs name cmux-linux (with cmux-has-netem for the netem route, never Blacksmith),
and nightly-owned work names its reserved nightly label (RFD 0021 Option 4).

Scan unquoted YAML values too, including matrix entries, runner inputs and label arrays.
A comparison against the legacy pool value routes nothing. The package matrix still consumes
a single build label through linux_fat_runner, never a direct runs-on.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
RETIRED = re.compile(
    r"(?<![\w.-])cmux-(?:(?:gcp|owned|fleet-linux)-[\w.-]+|freestyle-linux-x64|linux-\d+vcpu|"
    r"need-(?:gate-queue|build-highmem|throwaway-m|\d+c))(?![\w.-])", re.I)
COMPARISON = re.compile(r"(?:==|!=)\s*'[^']*'|'[^']*'\s*(?:==|!=)")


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
        routed = COMPARISON.sub("", code)
        for match in RETIRED.finditer(routed):
            label = match.group()
            if label == "cmux-owned-build-x64" and (
                (name == "cmux-tui-artifacts.yml" and code.lstrip().startswith("linux_fat_runner:"))
                or (name == "cmux-tui-build-package.yml" and code.lstrip().startswith("LINUX_FAT_RUNNER:"))
            ):
                continue
            found.append(f"{name}:{number}: {label}")
    return found


class NoRetiredGcpLabelDefaults(unittest.TestCase):
    def test_no_workflow_falls_back_to_a_retired_gcp_label(self) -> None:
        found = [hit for path in sorted(WORKFLOWS.glob("*.y*ml"))
                 for hit in retired_routes(path.name, path.read_text(encoding="utf-8"))]
        for hit in found:
            with self.subTest(route=hit):
                self.fail(f"{hit}: use cmux-linux with the measured size and required traits")

    def test_lint_allowlists_do_not_restore_retired_labels(self) -> None:
        import yaml

        github = WORKFLOWS.parent
        labels = yaml.safe_load((github / "actionlint.yaml").read_text())["self-hosted-runner"]["labels"]
        live = (github / "live-runner-labels.txt").read_text().splitlines()
        for label in labels + live:
            label = code_part(label).strip()
            # The package matrix still needs this live label, never a literal actionlint exemption.
            if label == "cmux-owned-build-x64" and label not in labels:
                continue
            with self.subTest(label=label):
                self.assertNotRegex(label, RETIRED)
                self.assertNotRegex(label, r"(?i)^(blacksmith-.*-ubuntu-|warp-ubuntu-)")

    def test_detector_catches_each_form(self) -> None:
        bad = [
            "    runs-on: cmux-fleet-linux-x64",
            "    runs-on: [cmux-linux-16vcpu, cmux-has-netem]",
            "        - CMUX-GCP-lane-x64",
            "    runs-on: cmux-owned-build-x64",
            "      linux_fat_runner: cmux-owned-build-x64-64vcpu",
            "      runner: cmux-need-gate-queue",
            "    runs-on: ${{ vars.X == 'cmux-fleet-linux-x64' && 'cmux-linux' || 'cmux-owned-ci-x64' }}",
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
            "    runs-on: [cmux-linux, cmux-m]",
            "    runs-on: cmux-need-secret-nightly # was cmux-gcp-nightly-x64",
            "    runs-on: ${{ vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}",
            "      runner: ${{ fromJSON(vars.RUNNER_POOLS).linux_32 == 'cmux-fleet-linux-x64' && 'cmux-linux' || '' }}",
            "    # cmux-gcp-nightly-x64 was retired",
        ]
        for line in good:
            with self.subTest(line=line):
                self.assertEqual(retired_routes("x.yml", line), [])

if __name__ == "__main__":
    unittest.main()
