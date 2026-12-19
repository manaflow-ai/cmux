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


# The shared pool label cmux-linux joined the class on 2026-12-10 (Leo: "overflow on namespace too"); 166 pull request
# jobs named it with no rung. Decided 2026-12-11 (Leo: "we can use their linux runners ... and we dont solely rely on
# them"): a job reaches Namespace by one of two routes, never neither.
# - The overflow switch: a runs-on that reads vars.CI_OVERFLOW_LINUX before 'cmux-linux' (130 jobs) already leaves the
#   pool when the switch names a Namespace size (cmux#80105: the switch fails Linux over to Namespace). A rung there
#   too broke four suites that pin those shapes (test_ci_linux_compile_runners, test_ci_linux_overflow_switch_read,
#   test_ci_linux_single_size, test_ci_macos_matrix_gate).
# - The re-run rung, for the rest (20 jobs), except these, which stay owned on every attempt: they publish, deploy,
#   touch staging or production, seal secrets or sign, so no vendor VM runs them.
STAYS_OWNED = {
    "cloud-chief-machine.yml:publish", "cloudflare-relay.yml:migration-approval", "cloudflare-relay.yml:journey-staging",
    "cloudflare-relay.yml:journey-production-baseline", "cloudflare-relay.yml:journey-production",
    "cmux-next-hot-verify.yml:publish", "cmux-next-ios-verify-auto.yml:resume", "cmux-next-ios-verify-auto.yml:requeue",
    "cmux-next-media.yml:hand-off", "cmux-next-media.yml:publish", "cmux-next.yml:release-compile-fast-admission",
    "cmux-next.yml:request-cmux-next-dev-publish", "cmux-vm.yml:journey-production", "cmux-vm-secrets-seal.yml:keys",
    "cmux-vm-secrets-seal.yml:collect", "signing-keychain-macos.yml:real-import-plan",
    # attempt 1 only already: a re-run takes cmux-need-build-l, its build VM (owned), by design
    "cmux-next.yml:macos-placement", "cmux-next.yml:app-compile-placement",
    "cmux-next.yml:dev-landing-place",
    # routed by RUNNER_POOLS.linux_4 and the LINUX_RUNNER outage switch (tests/test_ci_linux_compile_runners.py)
    "cmux-next.yml:web-bundles",
    # publishes or moves a tailnet node
    "cmux-browser-host-release.yml:publish",
    "tailnet-stable-node-move.yml:move",
}


# A job that holds a long-lived secret, or any job of a pull_request_target workflow (it runs with the base repository's
# secrets), keeps its owned label on every attempt: cmux#79871 took the vendor rung and overflow read off 37 such jobs
# (tests/test_secret_jobs_owned_only_overflow.py, same detector), and the CI coordinator ruled 2026-12-12 that
# "secret-holding and pull_request_target jobs never spill". Every other job still must spill, by rung or switch.
SECRET = re.compile(r"\bsecrets\.(?!GITHUB_TOKEN\b)[A-Za-z0-9_]+|\bsecrets:\s*inherit\b")


# Jobs on cmux-need-secret whose only credential is a write-scoped job token, kept owned on every attempt as their
# main twins are (tests/test_ci_owned_pool_sources.py twin rule: one workflow, one runner); this list only shrinks.
WRITE_TOKEN_OWNED = {
    "sync-reviewed-release-producers.yml:sync-allowlist-pr": "contents: write push to a main PR branch (cmux#85689)",
    "triage-radar.yml:refresh": "issues: write; main's twin names cmux-need-secret bare (cmux#82955)",
}


def holds_secret(job: dict, events: set) -> bool:
    return "pull_request_target" in events or bool(SECRET.search(yaml.safe_dump(job)))


def events_of(document: dict) -> set:
    on = document.get("on", document.get(True)) or {}
    return set(on) if isinstance(on, (dict, list)) else {on}


def routed_elsewhere(workflow: str, job_id: str, runs_on: str, label: str) -> bool:
    """LABEL in RUNS_ON is left another way than a rung: the overflow switch read first (cmux-linux only), or a job
    that stays owned (STAYS_OWNED)."""
    if f"{workflow}:{job_id}" in STAYS_OWNED:
        return True
    switch, literal = runs_on.find("vars.CI_OVERFLOW_LINUX"), runs_on.find(f"'{label}'")
    return label == "cmux-linux" and 0 <= switch < literal


def protected_environment(job: dict) -> bool:
    """A job behind a protected environment (`environment:` with a name) holds that environment's secrets: they stay on
    owned runners on every attempt (app-quota-reading.yml read, ci-bot; its runs-on says owned-only)."""
    environment = job.get("environment")
    name = environment.get("name") if isinstance(environment, dict) else environment
    return bool(str(name or "").strip()) and "${{" not in str(name)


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
        events = events_of(document)
        if not events & RESCUED_EVENTS:
            continue
        for job_id, job in (document.get("jobs") or {}).items():
            if isinstance(job, dict) and isinstance(job.get("runs-on"), str) and not frozen(path, job_id):
                yield path.name, job_id, job, events


class OwnedLinuxSpill(unittest.TestCase):
    def test_every_one_job_owned_linux_label_spills_on_a_re_run(self) -> None:
        offenders = [f"{name} {job_id}: {left}" for name, job_id, job, events in pull_request_jobs()
                     if (left := [label for label in spill.unguarded(job["runs-on"])
                                  if not routed_elsewhere(name, job_id, job["runs-on"], label)])
                     and not release(job) and not holds_secret(job, events)]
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
                if (isinstance(runs_on, str) and "cmux-need-secret" in spill.unguarded(runs_on) and not release(job)
                        and not protected_environment(job) and not holds_secret(job, events_of(document))
                        and f"{path.name}:{job_id}" not in WRITE_TOKEN_OWNED):
                    offenders.append(f"{path.name} {job_id}")
        self.assertEqual(offenders, [], "write cmux-need-secret as owned_linux_spill.rung('cmux-need-secret', SPILL)")

    def test_write_token_owned_names_real_jobs(self) -> None:
        for pair in WRITE_TOKEN_OWNED:
            name, job_id = pair.split(":")
            jobs = yaml.safe_load((WORKFLOWS / name).read_text()).get("jobs") or {}
            self.assertIn(job_id, jobs, f"{pair} is gone; drop it from WRITE_TOKEN_OWNED")
            self.assertIn("cmux-need-secret", jobs[job_id]["runs-on"], f"{pair} left cmux-need-secret; drop it")

    def test_release_jobs_keep_their_key_label(self) -> None:
        spilled = [f"{name} {job_id}" for name, job_id, job, _ in pull_request_jobs()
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
