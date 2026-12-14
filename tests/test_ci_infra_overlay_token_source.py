"""Detector: NIGHTLY's cmux-infra overlay step must never send the job token to the network.

Nightly runs 48299850338..48313146431 (2026-12-09): on the self-hosted Macs a step before the overlay exports
GIT_CONFIG_KEY_n=http.https://github.com/.extraheader (empty, then the job's GITHUB_TOKEN) through GITHUB_ENV.
git reads those after -c, so the overlay sent the job token and cmux-infra answered "repository not found".

#79728 ("nightly use checked-in ci scripts") replaced the networked `&ci-infra-scripts` step with
`&ci-infra-scripts-local`, which reads only the host's tool cache, host install or local git mirror. The token can
reach the network only through a networked git call, so this fails if (a) the overlay step makes any git call that
is not a read of a local `--git-dir`, or any other network call (curl, wget, a URL); or (b) a networked overlay
comes back and does not export GIT_CONFIG_COUNT=0 before its first git call, or a network git call keeps a header.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

WF = Path(__file__).resolve().parents[1] / ".github/workflows/nightly.yml"
ANCHOR = re.compile(r"^      - &(ci-infra-scripts(?:-local)?)\n(.*?)(?=^      - )", re.S | re.M)
# git subcommands that only read a local repository: they never open a remote, so no header can leave the host.
LOCAL_GIT = re.compile(r"\bgit --git-dir=\"\$\w+\" (?:cat-file|archive|show|rev-parse|log|ls-tree)\b")
NETWORK = re.compile(r"\b(?:ls-remote|fetch|clone|pull|push|remote add|curl|wget)\b|https?://|ssh://")


def overlay_steps() -> dict[str, str]:
    text = WF.read_text(encoding="utf-8")
    steps = {m.group(1): m.group(2) for m in ANCHOR.finditer(text)}
    assert steps, "nightly.yml has no &ci-infra-scripts or &ci-infra-scripts-local overlay step"
    if "ci-infra-scripts-local" in steps:
        script = "scripts/ci-infra-local-overlay"
        assert script in steps["ci-infra-scripts-local"]
        steps["ci-infra-scripts-local"] += (WF.parents[2] / script).read_text(encoding="utf-8")
    if "ci-infra-scripts" in steps:
        script = ".github/scripts/nightly/ci-infra-overlay.sh"
        assert script in steps["ci-infra-scripts"]
        steps["ci-infra-scripts"] += (WF.parents[2] / script).read_text(encoding="utf-8")
    return steps


def code_lines(step: str) -> list[str]:
    return [l for l in step.splitlines() if not l.lstrip().startswith("#")]


def git_calls(step: str) -> list[str]:
    return [l for l in code_lines(step) if re.search(r"(?:^|[\s;(&|$])git\s", l) or "g() {" in l]


class OverlayTokenSource(unittest.TestCase):
    def test_a_job_token_step_precedes_so_the_reset_is_needed(self) -> None:
        self.assertIn("GIT_CONFIG_COUNT=$((n+2))", WF.read_text(encoding="utf-8"))

    def test_the_local_overlay_makes_no_network_call(self) -> None:
        steps = overlay_steps()
        local = steps.get("ci-infra-scripts-local")
        if local is None:
            self.skipTest("no local overlay step; the networked step's checks below apply")
        calls = git_calls(local)
        self.assertTrue(calls, "the local overlay reads no local git mirror: this detector no longer sees its source")
        for line in calls:
            self.assertRegex(line, LOCAL_GIT, f"a git call that is not a local --git-dir read: {line.strip()}")
        for line in code_lines(local):
            self.assertIsNone(NETWORK.search(line), f"a network call in the local overlay: {line.strip()}")

    def test_git_config_env_is_cleared_before_the_first_network_git_call(self) -> None:
        for name, step in overlay_steps().items():
            firsts = [i for i in (step.find(" ls-remote "), step.find("git init"), step.find("g() {"),
                                  step.find(" fetch ")) if i >= 0]
            if name == "ci-infra-scripts-local" and not firsts:
                continue  # no network git call (test_the_local_overlay_makes_no_network_call)
            reset = re.search(r"export [^\n]*GIT_CONFIG_COUNT=0", step)
            self.assertIsNotNone(reset, f"&{name} makes a network git call with no GIT_CONFIG_COUNT=0 export")
            self.assertTrue(firsts)
            self.assertLess(reset.start(), min(firsts), name)

    def test_overlay_network_calls_send_no_header(self) -> None:
        for name, step in overlay_steps().items():
            calls = [l for l in code_lines(step)
                     if "g() {" in l or re.search(r"\bgit\s+-C\b.*\bfetch\b", l) or re.search(r"\bls-remote\b", l)]
            if name == "ci-infra-scripts-local" and not calls:
                continue  # no network git call (test_the_local_overlay_makes_no_network_call)
            self.assertTrue(calls, name)
            for line in calls:
                self.assertIn("-c http.extraheader= ", line, name)
            self.assertNotIn("$auth", step, name)


if __name__ == "__main__":
    unittest.main()
