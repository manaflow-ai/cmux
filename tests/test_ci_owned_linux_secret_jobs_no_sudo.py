#!/usr/bin/env python3
"""A job that can land on an owned Linux secret runner (cmux-need-secret*) calls no new sudo.

The owned elastic runners that serve cmux-need-secret* (leo-workspace tools/owned_elastic_runners.py) run each job
as a runner user with no sudo, by design: an owned host is shared, and a job that holds secrets must not get root
on it. Their work dir is a per-slot volume sized for the small secret jobs. machine-vault-e2e.yml's machine_join
(about 60 sudo calls: useradd, systemctl, loginctl, nsenter) named cmux-need-secret and went red three ways on
feat-cmux-next: run 47957250763 at "sudo: a password is required", 47894668022 at
"nsenter: cannot open /proc/1/ns/mnt", 48006446762 at "No space left on device" in its acpmux build. A job that
needs root takes a one-job VM thrown away after it (a literal Blacksmith or GitHub-hosted label, its runs-on marked
`# ephemeral-required: why`), never sudo widened on an owned host.

Same two ratchets as tests/test_ci_owned_mac_jobs_no_sudo.py (its counting is reused): ALLOWED for `sudo` in such a
job's own `run` text, SCRIPTS for `sudo` in a repository file a step runs by path. Each fails on an entry missing,
a count above its entry (a new call) and a count below it (lower the entry, so the lists only shrink).
"""

from __future__ import annotations

import json
import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
import workflow_jobs  # noqa: E402
from test_ci_owned_mac_jobs_no_sudo import job_script_sudo, job_sudo_count, ratchet  # noqa: E402

WORKFLOWS = ROOT / ".github" / "workflows"
# The owned secret labels: cmux-need-secret, -nightly, -repair, -deploy and the rest of the family.
OWNED_SECRET_ROUTE = re.compile(r"'cmux-need-secret[\w-]*'")

ALLOWED: dict[tuple[str, str], tuple[int, str]] = {
    ("cmux-next-base-autofix.yml", "autofix"): (
        2, "debt: `sudo apt-get install clang libclang-dev` fails on an owned secret runner unless the packages are baked"),
    ("cmux-next-iphone-clips.yml", "publish"): (
        2, "debt: `sudo apt-get install webp ffmpeg` fails on an owned secret runner unless the packages are baked"),
    ("cmux-next-media.yml", "publish"): (
        2, "debt: `sudo apt-get install ffmpeg`, reached only when ffmpeg is missing"),
    ("cmux-next-media.yml", "whats-new-clips"): (
        2, "debt: `sudo apt-get install webp ffmpeg` fails on an owned secret runner unless the packages are baked"),
    ("fast-checks.yml", "checks"): (
        4, "debt: two `sudo apt-get` for clang; `sudo fuser`/`sudo lsof` are diagnostics under `|| true`"),
}

SCRIPTS: dict[str, tuple[int, str]] = {
    "scripts/ci/apt-ensure.sh": (4, "safe: installs only missing packages, with `sudo -n` only after `sudo -n true` passes, else fails naming them"),
    "scripts/ci/apt-retry.sh": (3, "safe: `sudo -n`, never prompts; skips the install when `sudo -n true` fails"),
    "scripts/ci/nightly-steps/prepare-verify-binary-architectures.sh": (1, "safe: apt-get only when RUNNER_OS is Linux and the tool is missing"),
    "scripts/ci/nightly-steps/put-llvm-lipo-on-path.sh": (2, "debt: `sudo apt-get install llvm` when llvm-lipo is missing"),
    "scripts/install-zig-ci.sh": (16, "safe: sudo only inside install_zig_with_sudo, reached after `sudo -n true`; otherwise installs job-locally"),
    "tests/test_ci_apt_skips_baked_packages.py": (11, "safe: sudo in test data, runs none"),
}


def reaches_owned_secret_runner(job: dict) -> bool:
    runs_on = job.get("runs-on")
    return bool(OWNED_SECRET_ROUTE.search(runs_on if isinstance(runs_on, str) else json.dumps(runs_on)))


def owned_secret_sudo() -> tuple[dict[tuple[str, str], int], dict[str, tuple[int, tuple[str, str]]]]:
    inline: dict[tuple[str, str], int] = {}
    scripts: dict[str, tuple[int, tuple[str, str]]] = {}
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        document = workflow_jobs.document(path)
        for job_id, job in workflow_jobs.jobs(document).items():
            if not isinstance(job, dict) or not reaches_owned_secret_runner(job):
                continue
            count = job_sudo_count(job)
            if count:
                inline[(path.name, job_id)] = count
            for script, script_count in job_script_sudo(job).items():
                scripts.setdefault(script, (script_count, (path.name, job_id)))
    return inline, scripts


class OwnedLinuxSecretJobsNoSudo(unittest.TestCase):
    def test_no_new_sudo_on_a_job_that_can_reach_an_owned_secret_runner(self) -> None:
        inline, scripts = owned_secret_sudo()
        fix = ("a job that needs root names a one-job VM label with `# ephemeral-required: why`"
               " (never widen sudo on an owned host), or falls back when `sudo -n` fails")
        errors = ratchet(inline, ALLOWED, lambda key: f"{key[0]} {key[1]}", fix)
        errors += ratchet({script: count for script, (count, _) in scripts.items()}, SCRIPTS,
                          lambda script: f"{script} (run by {' '.join(scripts.get(script, (0, ('-', '-')))[1])})", fix)
        self.assertEqual(errors, [], "\n".join(errors))

    def test_sandbox_jobs_probe_user_namespaces_without_changing_host_policy(self) -> None:
        for workflow_name, job_name in (
            ("cmux-tui-sdks.yml", "code-mode"),
            ("cmux-tui-spec.yml", "acpmux-tests"),
        ):
            with self.subTest(workflow=workflow_name, job=job_name):
                workflow = workflow_jobs.document(WORKFLOWS / workflow_name)
                job = workflow_jobs.jobs(workflow)[job_name]
                commands = "\n".join(step.get("run", "") for step in job["steps"])
                self.assertIn("bwrap --unshare-all --ro-bind / / true", commands)
                self.assertNotIn("apparmor_restrict_unprivileged_userns", commands)

    def test_machine_join_is_counted_when_it_names_the_owned_label(self) -> None:
        # The job that went red: back on cmux-need-secret it must fail this test.
        document = workflow_jobs.document(WORKFLOWS / "machine-vault-e2e.yml")
        job = dict(workflow_jobs.jobs(document)["machine_join"])
        self.assertFalse(reaches_owned_secret_runner(job), "machine_join must name a one-job VM label")
        job["runs-on"] = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-need-secret' }}"
        self.assertTrue(reaches_owned_secret_runner(job))
        self.assertGreater(job_sudo_count(job) + sum(job_script_sudo(job).values()), 0)

    def test_route_patterns(self) -> None:
        for runs_on in ("${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-need-secret' }}",
                        "${{ github.run_attempt == 1 && 'cmux-need-secret-nightly' || 'cmux-need-secret' }}"):
            self.assertTrue(reaches_owned_secret_runner({"runs-on": runs_on}), runs_on)
        for runs_on in ("${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'blacksmith-16vcpu-ubuntu-2404' }}",
                        "${{ vars.CI_OVERFLOW_LINUX || 'cmux-need-gate-control' }}"):
            self.assertFalse(reaches_owned_secret_runner({"runs-on": runs_on}), runs_on)


if __name__ == "__main__":
    unittest.main()
