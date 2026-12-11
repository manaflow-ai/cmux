#!/usr/bin/env python3
"""A job queued on a one-job owned Linux label spills to Namespace on its re-run (scripts/ci/owned_linux_spill.py).

Leo, 2026-12-08: "ok and why aren't they just falling back to namespace/blacksmith?"

main's hosted_light_rescue.py backlog pass (ci-hosted-backlog-rescue.yml, which reads this branch's workflow copies)
cancels and re-runs a pull request run whose job waited 10 min alone on such a label, but only when the job's runs-on
names the label on attempt 1 alone. This is the detector: every one-job owned Linux label (cmux-need-*,
cmux-gcp-*-jit-x64, by pattern) in a runs-on of a pull request workflow carries owned_linux_spill.rung(), release and
signing jobs aside (they keep their key label on every attempt).
"""

from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import owned_linux_spill as spill  # noqa: E402
import runner_vocabulary as vocabulary  # noqa: E402

WORKFLOWS = ROOT / ".github" / "workflows"
RESCUED_EVENTS = frozenset({"pull_request", "pull_request_target"})  # hosted_light_rescue.BACKLOG_EVENTS
# A release or signing secret or environment (main's tests/test_ci_secret_jobs_secret_jit.py RELEASE_*).
RELEASE_SECRET = re.compile(
    r"secrets\.(?:CMUX_RELEASE_APP\w*|\w*(?:SIGN|NOTAR|APPLE|_P12|PRIVATE_KEY|SPARKLE|ASC_|RELEASE)\w*)")
RELEASE_ENVIRONMENT = re.compile(r"release|sign|promote|notar")
FORK = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "


def release(job: dict) -> bool:
    environment = job.get("environment")
    environment = str((environment.get("name") if isinstance(environment, dict) else environment) or "")
    return bool(RELEASE_SECRET.search(yaml.safe_dump(job)) or RELEASE_ENVIRONMENT.search(environment)
                or spill.keeps_owned(job))


def frozen(path, job_id: str) -> bool:
    """The job's runs-on line says `# frozen-label`: a credentialed job, kept on its owned label on every attempt.

    tests/test_ci_overflow_holds_no_secret.py refuses a Namespace label on such a line (cmux#80591, 2026-12-11: secrets
    stay off overflow), so the cmux-linux rung (cmux-infra#4866) skips it, as it skips a release job.
    """
    lines = path.read_text().splitlines()
    head = next((i for i, line in enumerate(lines) if re.match(rf"^  {re.escape(job_id)}:\s*(?:#.*)?$", line)), None)
    if head is None:
        return False
    for line in lines[head + 1:]:
        if re.match(r"^  \S", line):
            return False
        if re.match(r"^    runs-on:", line):
            return "# frozen-label" in line
    return False


def pull_request_jobs():
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        document = yaml.safe_load(path.read_text())
        if not isinstance(document, dict):
            continue
        on = document.get("on", document.get(True)) or {}
        events = set(on) if isinstance(on, (dict, list)) else {on}
        if not events & RESCUED_EVENTS:
            continue
        for job_id, job in (document.get("jobs") or {}).items():
            if isinstance(job, dict) and isinstance(job.get("runs-on"), str):
                if not frozen(path, job_id):
                    yield path.name, job_id, job


class OwnedLinuxSpill(unittest.TestCase):
    def test_every_one_job_owned_linux_label_spills_on_a_re_run(self) -> None:
        offenders = [f"{name} {job_id}: {spill.unguarded(job['runs-on'])}" for name, job_id, job in pull_request_jobs()
                     if spill.unguarded(job["runs-on"]) and not release(job)]
        self.assertEqual(offenders, [], "write each one-job owned Linux label as owned_linux_spill.rung(LABEL)")

    def test_secret_label_spills_on_a_re_run_on_every_event(self) -> None:
        # 2026-12-11 04:47Z: 88 jobs queued on cmux-need-secret, oldest 15 min, while the push, dispatch and schedule
        # control jobs (run cleanup, catch-up, attribution) named the label bare: the rung above covered only
        # pull_request workflows, so a re-run of those went back to the same full queue. Leo, 2026-12-11 03:01Z: "we can
        # use their linux runners". Every non-release job on the label now names it on attempt 1 only.
        offenders = []
        for path in sorted(WORKFLOWS.glob("*.y*ml")):
            document = yaml.safe_load(path.read_text())
            if not isinstance(document, dict):
                continue
            for job_id, job in (document.get("jobs") or {}).items():
                runs_on = job.get("runs-on") if isinstance(job, dict) else None
                if isinstance(runs_on, str) and "cmux-need-secret" in spill.unguarded(runs_on) and not release(job):
                    offenders.append(f"{path.name} {job_id}")
        self.assertEqual(offenders, [], "write cmux-need-secret as owned_linux_spill.rung('cmux-need-secret', SPILL)")

    def test_release_jobs_keep_their_key_label(self) -> None:
        spilled = [f"{name} {job_id}" for name, job_id, job in pull_request_jobs()
                   if release(job) and spill.NAMESPACE_LABEL.search(job["runs-on"])]
        self.assertEqual(spilled, [])

    def test_the_class_and_the_rung(self) -> None:
        # cmux-linux joined the class on cmux-infra#4866 (Leo, 2026-12-10: "overflow on namespace too").
        for label in ("cmux-need-gate", "cmux-need-secret", "cmux-need-gate-control", "cmux-need-new-role",
                      "cmux-gcp-secret-jit-x64", "cmux-linux"):
            self.assertTrue(spill.one_job(label), label)
        for label in ("cmux-need-xl", "cmux-need-l", "cmux-need-build-l", "cmux-need-build-highmem",
                      "cmux-need-quiet-m", "cmux-linux-4vcpu", "blacksmith-4vcpu-ubuntu-2404",
                      # nightly, deploy, release and signing labels keep their jobs owned on every attempt
                      "cmux-need-secret-nightly", "cmux-need-secret-deploy", "cmux-gcp-nightly-jit-x64"):
            self.assertFalse(spill.one_job(label), label)
        after = spill.rewrite_runs_on(FORK + "'cmux-need-gate' }}", "nscloud-ubuntu-24.04-amd64-4x16")
        self.assertEqual(after, FORK + "github.run_attempt == 1 && 'cmux-need-gate' || "
                                       "'nscloud-ubuntu-24.04-amd64-4x16' }}")
        self.assertTrue(spill.spills_on_rerun(after, "cmux-need-gate"))
        self.assertEqual(spill.unrung(after), FORK + "'cmux-need-gate' }}")
        self.assertFalse(spill.spills_on_rerun(
            FORK + "github.run_attempt == 1 && 'cmux-need-gate' || 'blacksmith-4vcpu-ubuntu-2404' }}", "cmux-need-gate"))


class SizeClass(unittest.TestCase):
    """Leo, 2026-12-08: "but namespace has many more sizes/configuraitons"; "just use it responsibly ofc"."""

    def test_the_spill_is_the_smallest_namespace_shape_of_the_class(self) -> None:
        vocab = vocabulary.load()
        for size in vocabulary.sizes(vocab):
            classes = {"jobs": {".github/workflows/x.yml|j": {"class": size["key"]}}}
            label = spill.spill_for("x.yml", "j", vocab=vocab, classes=classes)
            self.assertEqual(label, vocabulary.shape_for(vocab, "namespace", size["key"], {"cmux-secret"}))
            if label is not None:
                self.assertRegex(label, spill.NAMESPACE_LABEL)
        self.assertEqual(spill.spill_for("x.yml", "j", vocab=vocab, classes={"jobs": {}}),
                         vocabulary.shape_for(vocab, "namespace", spill.LABEL_SIZE))

    def test_each_rung_spills_to_its_jobs_measured_class(self) -> None:
        stale = [path.name for path in sorted(WORKFLOWS.glob("*.y*ml"))
                 if spill.respill(path.read_text(encoding="utf-8"), path.name) != path.read_text(encoding="utf-8")]
        self.assertEqual(stale, [], "run python3 scripts/ci/owned_linux_spill.py --write")


if __name__ == "__main__":
    unittest.main()
