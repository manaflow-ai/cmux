#!/usr/bin/env python3
"""No workflow job's `runs-on` names a label outside .github/live-runner-labels.txt.

2026-11-29, Leo: "generally don't keep teh nonsense labels around anymore anywhere esp for jobs like we have our own
borgified stuff so just keep moving onto that we have our own schedulers and stuff". A job sat 236 min on
blacksmith-2vcpu-ubuntu-2404+cmux-row10-probe, a label no runner carries. blacksmith-* and one-off probe labels are
never live; a new label goes in the checked-in set only with a live runner or controller grant behind it.
"""
from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_ci_label_has_provider as providers  # noqa: E402

# One baseline entry, removed by its follow-up PR: language-boundaries.yml needs Leo's leo-approved-port label to edit,
# so its blacksmith literal moves in its own PR. Nothing else may be added here.
BASELINE = {("blacksmith-4vcpu-ubuntu-2404", "language-boundaries.yml language-boundaries runs-on"),
            ("blacksmith-2vcpu-ubuntu-2404", "language-boundaries.yml language-boundaries runs-on"),
            # classic-frozen (all): its label moves only with Leo's leo-approved change.
            ("cmux-gcp-pr-control-jit-x64", "classic-frozen-guard.yml classic-frozen runs-on")}

LIVE = Path(__file__).resolve().parents[1] / ".github" / "live-runner-labels.txt"


def live_set() -> set[str]:
    return {l.strip() for l in LIVE.read_text(encoding="utf-8").splitlines() if l.strip() and not l.startswith("#")}


def dead_labels(labels: dict[str, set[str]], live: set[str]) -> dict[str, list[str]]:
    out = {}
    for l, srcs in labels.items():
        if l not in live or l.startswith("blacksmith-") or "probe" in l:
            left = sorted(x for x in srcs if (l, x) not in BASELINE)
            if left:
                out[l] = left
    return out


class RunsOnLiveSet(unittest.TestCase):
    def test_every_runs_on_label_is_live(self):
        self.assertEqual(dead_labels(providers._runs_on_labels(), live_set()), {})

    def test_a_dead_label_fails(self):
        for dead in ("blacksmith-4vcpu-ubuntu-2404", "blacksmith-2vcpu-ubuntu-2404+cmux-row10-probe", "cmux-unknown"):
            self.assertIn(dead, dead_labels({dead: {"x.yml j runs-on"}}, live_set() | {"blacksmith-4vcpu-ubuntu-2404"}
                                            if dead.startswith("blacksmith-4") else live_set()))
        self.assertEqual(dead_labels({"cmux-linux": {"x"}}, live_set()), {})


ROOT = Path(__file__).resolve().parents[1]
GCP_LABEL = re.compile(r"(?<![\w*-])cmux-gcp-[a-z0-9-]+")
COMMENT = re.compile(r"(^\s*#|\s#(\s|$))")
# Files no PR may touch without Leo's word (.github/classic-frozen.txt, scope `all`). Each still names a GCP label;
# delete its line when the file moves to an owned label.
FROZEN_GCP = {".github/workflows/classic-frozen-guard.yml": "classic-frozen (all): moves with Leo's leo-approved label"}
# Heavy one-job labels that keep their old names: the jobs on them need a fresh workspace (frozen-label: no stale-submodule
# reset) or a whole VM (owned-pool-unfit), and since GCP went to zero (2026-12-04) owned elastic one-job runners
# (<box>-el-*) serve them under these names. A persistent owned label would break the one-job rule, so they move
# only to an owned one-job label of their own. Any other cmux-gcp-* name in code fails.
OWNED_ONE_JOB_GCP_NAMES = {
    "cmux-gcp-nightly-jit-x64": "nightly one-job VM",
    "cmux-gcp-highmem-jit-x64": "high-memory one-job VM",
    "cmux-gcp-build-jit-x64": "build one-job VM (fresh workspace)",
    "cmux-gcp-perf-jit-x64": "benchmark one-job VM",
}


def code_of(line: str) -> str:
    """LINE without its YAML comment (a `#` at the start or after a space)."""
    m = COMMENT.search(line)
    return line[:m.start()] if m else line


def gcp_or_hosted_defaults(root: Path = ROOT) -> list[str]:
    """`path:line: why` for each workflow or runner-config line whose code (not its comment) names a cmux-gcp-* label,
    or ubuntu-latest without a `github-hosted-required:` reason on the line."""
    out = []
    files = sorted((root / ".github" / "workflows").glob("*.yml")) + [root / ".github" / "runners.json",
                                                                       root / ".github" / "actionlint.yaml"]
    for path in files:
        if not path.exists():
            continue
        rel = path.relative_to(root).as_posix()
        for n, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            code = code_of(line) if path.suffix in (".yml", ".yaml") else line
            for label in GCP_LABEL.findall(code):
                if rel not in FROZEN_GCP and label not in OWNED_ONE_JOB_GCP_NAMES:
                    out.append(f"{rel}:{n}: names {label}")
            if path.suffix == ".yml" and "ubuntu-latest" in code and "github-hosted-required:" not in line:
                out.append(f"{rel}:{n}: names ubuntu-latest with no `# github-hosted-required: why`")
    return out


class NoGcpOrHostedDefault(unittest.TestCase):
    """2026-12-03: GCP CI goes to zero (Leo: "we can just use our own servers"), and the org's GitHub-hosted runners
    refuse every job ("recent account payments have failed", cmuxterm-hq run 47289836811). A job whose default is a
    cmux-gcp-* label waits for a runner that never comes (the machine channel's x86_64 build sat on
    cmux-gcp-highmem-jit-x64 from 07:08Z). Every default and fallback names an owned label: cmux-linux,
    cmux-owned-ci-x64 (one fresh container per job) or cmux-owned-build-x64 (24G+ slots)."""

    def test_no_workflow_defaults_to_gcp_or_hosted(self):
        self.assertEqual(gcp_or_hosted_defaults(), [])

    def test_the_live_set_has_no_gcp_label(self):
        self.assertEqual(sorted(l for l in live_set() if l.startswith("cmux-gcp-") and l not in OWNED_ONE_JOB_GCP_NAMES), [])

    def test_the_frozen_exemptions_are_still_needed(self):
        for rel in FROZEN_GCP:
            self.assertRegex((ROOT / rel).read_text(encoding="utf-8"), GCP_LABEL, f"{rel} moved off GCP: drop it")

    def test_the_lint_catches_a_gcp_default_and_a_bare_hosted_label(self):
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            wf = Path(tmp, ".github", "workflows")
            wf.mkdir(parents=True)
            (wf / "a.yml").write_text(
                "jobs:\n  a:\n    runs-on: ${{ vars.X || 'cmux-gcp-lane-build-x64' }}\n"
                "  b:\n    runs-on: ubuntu-latest\n"
                "  c:\n    runs-on: ubuntu-latest # github-hosted-required: npm provenance\n"
                "  d:\n    runs-on: cmux-linux # was cmux-gcp-lane-x64 until 2026-12-03\n", encoding="utf-8")
            self.assertEqual(gcp_or_hosted_defaults(Path(tmp)),
                             [".github/workflows/a.yml:3: names cmux-gcp-lane-build-x64",
                              ".github/workflows/a.yml:5: names ubuntu-latest with no `# github-hosted-required: why`"])


class RunsOnServed(unittest.TestCase):
    """scripts/ci/check_runs_on_served.py: a label no registered runner advertises fails (2026-12-04: nightly trees
    unpublished from 06:48Z on cmux-owned-build-x64-64vcpu, which no runner carried)."""

    def test_an_unserved_label_fails_and_vendor_labels_pass(self):
        sys.path.insert(0, str(ROOT / "scripts" / "ci"))
        import check_runs_on_served as served
        used = {"cmux-owned-build-x64-64vcpu": {"cmux-tui-artifacts.yml build runs-on"},
                "cmux-linux": {"x.yml a runs-on"}, "ubuntu-24.04": {"x.yml fork runs-on"},
                "blacksmith-8vcpu-ubuntu-2404": {"x.yml b runs-on"}}
        regs = served.runner_label_sets({"runners": [{"labels": [{"name": "self-hosted"}, {"name": "cmux-linux"}]}]})
        self.assertEqual(served.unserved(used, set().union(*regs)),
                         {"cmux-owned-build-x64-64vcpu": ["cmux-tui-artifacts.yml build runs-on"]})
        self.assertEqual(served.unserved(used, {"cmux-linux", "cmux-owned-build-x64-64vcpu"}), {})


if __name__ == "__main__":
    unittest.main()
