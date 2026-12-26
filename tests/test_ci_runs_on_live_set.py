#!/usr/bin/env python3
"""No workflow job's `runs-on` names a label outside .github/live-runner-labels.txt or any retired label.

2026-11-29, Leo: "generally don't keep teh nonsense labels around anymore anywhere esp for jobs like we have our own
borgified stuff so just keep moving onto that we have our own schedulers and stuff". A job sat 236 min on
blacksmith-2vcpu-ubuntu-2404+cmux-row10-probe, a label no runner carries. blacksmith-*, retired labels and one-off
probe labels are never live; a new label goes in the checked-in set only with a live runner or controller grant
behind it.
"""
from __future__ import annotations

import re
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_ci_label_has_provider as providers  # noqa: E402
import workflow_jobs  # noqa: E402

GUARD = "[deterministic guard]"

# One baseline entry, removed by its follow-up PR: language-boundaries.yml needs Leo's leo-approved-port label to edit,
# so its blacksmith literal moves in its own PR. Nothing else may be added here.
BASELINE = {("blacksmith-4vcpu-ubuntu-2404", "language-boundaries.yml language-boundaries runs-on"),
            ("blacksmith-2vcpu-ubuntu-2404", "language-boundaries.yml language-boundaries runs-on")}

# Permanently retired / zero-carrier Linux labels: refused even if someone re-adds one to live-runner-labels.txt.
RETIRED_LABELS: frozenset[str] = frozenset({
    "cmux-fleet-linux-arm64",  # off by design: LINUX_ON_MACS = False
    "cmux-linux-simsdk-x64",  # retired (cmuxterm-hq#55025)
    "cmux-gcp-build-jit-x64",
    "cmux-gcp-nightly-jit-x64",
    "cmux-gcp-gate-jit-x64",
    "cmux-gcp-secret-jit-x64",
    "cmux-gcp-pr-control-jit-x64",
    "cmux-gcp-lane-x64",
    "cmux-gcp-lane-build-x64",
    "cmux-gcp-nightly-x64",
    # The rest of GCP's runner pool labels (2026-12-14, GCP retired, ask-e173f033a8): no runner serves them.
    "cmux-gcp-repair-jit-x64",
    "cmux-gcp-deploy-jit-x64",
    "cmux-gcp-autoland-jit-x64",
    "cmux-gcp-queue-jit-x64",
    "cmux-gcp-perf-jit-x64",
    "cmux-gcp-highmem-jit-x64",
    "cmux-gcp-overflow-jit-x64",
    "cmux-gcp-linux-arm64",
    "cmux-lane-host-linux",  # the agent hosts' old alias; cmux-agent-host-linux (cmux#82883)
    "cmux-lane-host-rollup",  # never carried by a runner
})

# A job that needs root on a VM thrown away after it, which no owned label gives (owned elastic runners run each job
# as a user with no sudo, by design): its one-job VM label, held to its `# ephemeral-required` mark and its sudo
# calls, so the entry fails once either goes. Nothing else goes here without both.
ROOT_VM: dict[tuple[str, str], str] = {}  # empty since cmux#81086 moved machine_join onto a live Namespace VM
# Size words of the CI v2 Mac grant (cmuxterm-hq build-fleet/internal/sched grant.go sizeCoresRE, sizeMemRE, sizeSimRE,
# sizeDiskRE): the controller grants any N and the one-job runner carries the words the job asks, so no runner lists
# them before the grant. cmux#79794 dropped cmux-sim-1 from the iOS stress job because this lint read it dead, which
# also dropped the job's simulator request. A size word is live by its form; any other label still needs the live set.
GRANT_SIZE_RE = re.compile(r"^cmux-(?:size-[0-9]{1,3}c|mem-[0-9]{1,4}g|sim-[0-9]{1,2}|disk-[0-9]{1,5}g)$")
# One job, one label that no other job may take: (label, source) -> why. main's copy of each workflow runs the job on
# this label (scripts/ci/workflow_twins.py), and the label stays out of live-runner-labels.txt.
ONE_JOB: dict[tuple[str, str], str] = {
    ("blacksmith-32vcpu-ubuntu-2404", "cmux-tui-testbox-warmup.yml cmux-tui-rust runs-on"):
        "it warms a Blacksmith Testbox, which exists only there; its environment holds no secret and only main may use it",
    ("cmux-need-build-highmem", "rfd0135-gates.yml gates runs-on"):
        "one rustc outgrows a shared slot; the runner is ours and is made per job, so no idle one is ever listed; main's "
        "nightly gates ran on it every night from 2026-12-19 to 2026-12-25",
}
WORKFLOWS = Path(__file__).resolve().parents[1] / ".github" / "workflows"
LIVE = Path(__file__).resolve().parents[1] / ".github" / "live-runner-labels.txt"


def root_vm_holds(label: str, source: str) -> bool:
    """Whether `source`'s job still names `label` on an `# ephemeral-required` runs-on line and calls sudo."""
    workflow, job_id, _ = source.split(" ", 2)
    path = WORKFLOWS / workflow
    text = path.read_text(encoding="utf-8")
    job = (workflow_jobs.document(path).get("jobs") or {}).get(job_id) or {}
    marked = any(label in line and "runs-on:" in line and "# ephemeral-required" in line for line in text.splitlines())
    return marked and any("sudo " in str(step.get("run") or "") for step in job.get("steps") or [])


def live_set() -> set[str]:
    return {l.strip() for l in LIVE.read_text(encoding="utf-8").splitlines() if l.strip() and not l.startswith("#")}


def runs_on_labels_in(directory: Path = WORKFLOWS) -> dict[str, set[str]]:
    docs = {p.name: workflow_jobs.document(p) for p in sorted(directory.glob("*.y*ml"))}
    tree = workflow_jobs.Workflows(docs)
    out: dict[str, set[str]] = {}
    for name, doc in docs.items():
        for job_id, job in ((doc or {}).get("jobs") or {}).items():
            if not isinstance(job, dict):
                continue
            labels, _unresolved = workflow_jobs.runs_on_values(job, name, tree)
            for label in labels:
                if label and "${{" not in label:
                    out.setdefault(label, set()).add(f"{name} {job_id} runs-on")
    return out


def dead_labels(labels: dict[str, set[str]], live: set[str]) -> dict[str, list[str]]:
    out = {}
    for l, srcs in labels.items():
        if (l not in live and not GRANT_SIZE_RE.match(l)) or l in RETIRED_LABELS or l.startswith("blacksmith-") or "probe" in l:
            left = sorted(x for x in srcs if (l, x) not in BASELINE and (l, x) not in ONE_JOB and not ((l, x) in ROOT_VM and root_vm_holds(l, x)))
            if left:
                out[l] = left
    return out


class RunsOnLiveSet(unittest.TestCase):
    def test_every_runs_on_label_is_live(self):
        found = dead_labels(providers._runs_on_labels(), live_set())
        # One subTest per (label, source) so a base red on one entry never masks a new dead label in new_red_only.sh.
        for label, sources in sorted(found.items()):
            for source in sources:
                with self.subTest(label=label, source=source):
                    self.fail(f"{GUARD} {source} targets dead or retired runner label {label!r}; "
                              "use a live label from .github/live-runner-labels.txt")

    def test_no_retired_label_in_live_set(self):
        live = live_set()
        bad = sorted(l for l in live if l in RETIRED_LABELS or l.startswith("blacksmith-") or "probe" in l)
        self.assertEqual(bad, [], f"{GUARD} retired/blacksmith/probe labels must never appear in "
                                  ".github/live-runner-labels.txt")

    def test_a_dead_label_fails(self):
        for dead in ("blacksmith-4vcpu-ubuntu-2404", "blacksmith-2vcpu-ubuntu-2404+cmux-row10-probe",
                     "cmux-unknown", "cmux-fleet-linux-arm64", "cmux-gcp-build-jit-x64"):
            self.assertIn(dead, dead_labels({dead: {"x.yml j runs-on"}}, live_set() | RETIRED_LABELS
                                            | {"blacksmith-4vcpu-ubuntu-2404"}))
        self.assertEqual(dead_labels({"cmux-linux": {"x"}}, live_set()), {})

    def test_grant_size_words_are_live_by_form_and_lookalikes_are_not(self):
        for word in ("cmux-sim-1", "cmux-sim-2", "cmux-size-8c", "cmux-mem-32g", "cmux-disk-200g"):
            self.assertEqual(dead_labels({word: {"x.yml j runs-on"}}, set()), {}, word)
        for word in ("cmux-sim", "cmux-size-8", "cmux-mem-32", "cmux-sim-1-probe", "cmux-size-8c-x"):
            self.assertIn(word, dead_labels({word: {"x.yml j runs-on"}}, set()), word)

    def test_dead_and_retired_labels_caught_across_yaml_forms(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "reusable.yml").write_text(
                "on:\n  workflow_call:\n    inputs:\n      runner:\n        type: string\n        required: true\n"
                "jobs:\n  callee:\n    runs-on: ${{ inputs.runner }}\n    steps:\n      - run: echo ok\n",
                encoding="utf-8",
            )
            (root / "caller.yml").write_text(
                "on: pull_request\n"
                "jobs:\n"
                "  direct:\n"
                "    runs-on: cmux-fleet-linux-arm64\n"
                "    steps:\n      - run: echo ok\n"
                "  ternary:\n"
                "    runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-gcp-build-jit-x64' }}\n"
                "    steps:\n      - run: echo ok\n"
                "  matrix_job:\n"
                "    strategy:\n      matrix:\n        runner: [cmux-linux, cmux-phantom-linux]\n"
                "    runs-on: ${{ matrix.runner }}\n"
                "    steps:\n      - run: echo ok\n"
                "  json_array:\n"
                "    runs-on: ${{ fromJSON('[\"cmux-linux\",\"cmux-dead-trait\"]') }}\n"
                "    steps:\n      - run: echo ok\n"
                "  call_retired:\n"
                "    uses: ./.github/workflows/reusable.yml\n"
                "    with:\n      runner: cmux-linux-simsdk-x64\n",
                encoding="utf-8",
            )
            found = dead_labels(runs_on_labels_in(root), live_set() | RETIRED_LABELS)
        for expected in ("cmux-fleet-linux-arm64", "cmux-gcp-build-jit-x64", "cmux-phantom-linux",
                         "cmux-dead-trait", "cmux-linux-simsdk-x64"):
            self.assertIn(expected, found, f"missed {expected} in {found}")
        self.assertNotIn("cmux-linux", found)

    def test_a_one_job_label_is_that_jobs_alone(self):
        live = live_set()
        for (label, source), why in ONE_JOB.items():
            with self.subTest(label=label):
                self.assertTrue(why)
                self.assertNotIn(label, live)
                other = f"{source.split(' ', 1)[0]} other runs-on"
                self.assertEqual(dead_labels({label: {source, other}}, live), {label: [other]})

    def test_the_root_vm_entry_is_held_to_its_reason(self):
        for (label, source) in ROOT_VM:
            self.assertTrue(root_vm_holds(label, source), f"{source}: drop its ROOT_VM entry")
        # Another job on the same label is still dead.
        self.assertIn("blacksmith-16vcpu-ubuntu-2404",
                      dead_labels({"blacksmith-16vcpu-ubuntu-2404": {"machine-vault-e2e.yml other runs-on"}}, live_set()))


if __name__ == "__main__":
    unittest.main()
