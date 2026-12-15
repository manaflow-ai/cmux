#!/usr/bin/env python3
"""The CI paths that have stalled must resolve through the live Linux pool.

The broker can move a fast-check run only when its workflow accepts the
declared overflow set.  These jobs therefore must read RUNNER_POOLS for their
normal route and may not fall back to one Blacksmith label.
"""

from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import workflow_jobs  # noqa: E402
sys.path.insert(0, str(Path(__file__).resolve().parent)); import fork_pool; fork_pool.install()  # noqa: E402,E702  (RFD 0272: reads the fork pool pick as its GitHub-hosted label)
from owned_linux_spill import spills_on_rerun, unrung  # noqa: E402
import owned_linux_spill as spill  # noqa: E402


ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
# The one Linux label (scripts/ci/one_linux_label.py) replaced the RUNNER_POOLS linux sizes.
POOL = "'cmux-linux'"
# A guest requested for Docker services must not accept general Linux jobs.
POOL_NETEM = "'cmux-has-netem'"
# A Docker-only job asks for a one-job VM by cmux-has-docker instead (no netem needed).
POOL_DOCKER = """fromJSON('["cmux-linux","cmux-has-docker"]')"""
# Credentialed jobs the generator leaves on the ephemeral pool ("admits only an ephemeral vendor runner").
EPHEMERAL_POOL_JOBS = {("fast-checks.yml", "checks")}
# Secret-free guard jobs #78308 moved to the owned ctl-linux slots (Leo: "IDLE CAPACITY IS WASTED CAPACITY"). Those
# slots take only container jobs, so each must carry a job container. The label is named, not read from a variable
# (goal linux-pickers-gone, tests/test_ci_linux_runs_on_no_variable.py).
CTL_TAIL = "|| 'cmux-ctl-linux-x64' }}"
CTL_POOL_JOBS = {("web-validation.yml", "changes")}
TARGETS = {
    "app-platform.yml": {"check"},
    "cmux-next-terminal.yml": {"rust-terminal-linux", "swift-terminal-linux"},
    "fast-checks.yml": {"checks"},
    # 2026-10-31T23:57Z queue alarms: each sat 44-46 min on one Blacksmith size that started nothing
    # (gallery health on a fixed 16 vCPU label, web validation and PR checks' base-only on 32, the cloud
    # backend check on the capability map's fixed 4 vCPU label). Gallery health now reads the 16 vCPU pool,
    # which moves to 32 vCPU on a stall (POOL_16 below). PR checks' jobs are now one advisory job holding a
    # write token (CI v2 step 6), on a one-job Blacksmith VM: test_pr_checks_advisory_takes_a_one_job_vm.
    "web-validation.yml": {"changes", "build", "tests", "database", "web-validation"},
    "pr-body-checks.yml": {"body"},
}


def runs_on_text(job: dict, where: str) -> str:
    """The job's runs-on as its one cell; a matrix nothing resolves, or more than one cell, fails."""
    cells = workflow_jobs.runs_on_cells(job)
    if cells is None or len(cells) != 1:
        raise AssertionError(f"{where}: runs-on does not resolve to one value: {cells!r}")
    return cells[0]


# The owned labels a light secret-holding router may name as a literal: the persistent pool, or its light slice
# (cmux#78407, the slice every pool runner carries). Both stay ours; neither is read from a variable.
OWNED_LIGHT_TAILS = ("|| 'cmux-linux' }}", "|| 'cmux-fleet-linux-x64-light' }}")
# A secret other than GITHUB_TOKEN (the same detector as tests/test_secret_jobs_owned_only_overflow.py).
SECRET = re.compile(r"\bsecrets\.(?!GITHUB_TOKEN\b)[A-Za-z0-9_]+|\bsecrets:\s*inherit\b")


def raw_runs_on_line(path: Path, job_id: str) -> str:
    """The job's `runs-on:` line as written, with its trailing comment (yaml drops the `# frozen-label` marker)."""
    lines = path.read_text().splitlines()
    head = next((i for i, line in enumerate(lines) if re.match(rf"^  {re.escape(job_id)}:\s*(?:#.*)?$", line)), None)
    if head is None:
        raise AssertionError(f"{path.name}: no job {job_id}")
    for line in lines[head + 1:]:
        if re.match(r"^  \S", line):
            break
        if line.startswith("    runs-on:"):
            return line
    raise AssertionError(f"{path.name}#{job_id}: no runs-on line")


class RunnerSetTests(unittest.TestCase):
    def test_changes_router_takes_the_persistent_linux_pool(self) -> None:
        # Its App-token body (GitHub API reads, no signing or release secret) takes the persistent
        # cmux-linux pool on every attempt, with no placement job before it; forks keep Blacksmith.
        # GitHub-hosted Ubuntu left it queued for hours on 2026-11-18 (cmux#45735).
        jobs = yaml.safe_load((WORKFLOWS / "ci.yml").read_text())["jobs"]
        job = jobs["changes"]
        runs_on = runs_on_text(job, "ci.yml#changes")
        # A same-repo pull request's re-run spills off its one-job cmux-need-secret label to Namespace (2026-12-10,
        # Leo: "overflow on namespace too"; cmux#80361, cmux#80171).
        self.assertTrue(spill.spills_on_rerun(runs_on, "cmux-need-secret"), runs_on)
        # The push route keeps the owned cmux-linux label on every attempt: the job holds the router's App key and its
        # runs-on line says `# frozen-label`, so no Namespace rung and no overflow read go on it (cmux#79871,
        # tests/test_secret_jobs_owned_only_overflow.py; tests/test_ci_overflow_holds_no_secret.py allows a frozen line
        # only the cmux-need-secret re-run spill). If the job stops holding a secret, this has to be revisited.
        # Before: "A re-run spills off cmux-linux to Namespace (2026-12-10, Leo: "overflow on namespace too";
        # cmux#80361); the route below is attempt 1's." cmux#80765 asserted that spill for this job. Why it changed:
        # the job holds a secret and its runs-on line is `# frozen-label`, and secret jobs stay on owned labels
        # (cmux#79871), so the push route never had the rung and the assertion was red on feat-cmux-next.
        # Now: it holds a long-lived secret (the router's App key) and its runs-on line says `# frozen-label`, so its push
        # route keeps the owned cmux-linux label on every attempt: no Namespace rung and no overflow read on it
        # (cmux#79871, tests/test_secret_jobs_owned_only_overflow.py; tests/test_ci_owned_linux_spill.py skips frozen
        # jobs the same way). Only the same-repo pull request's cmux-need-secret rung re-runs on Namespace (cmux#80171,
        # that test's BASE_ROUTED); the route below is attempt 1's.
        self.assertRegex(yaml.safe_dump(job), SECRET, "ci.yml#changes holds no secret: it may spill like any job")
        self.assertIn("# frozen-label", raw_runs_on_line(WORKFLOWS / "ci.yml", "changes"))
        self.assertFalse(spill.spills_on_rerun(runs_on, "cmux-linux"), runs_on)
        self.assertNotIn("CI_OVERFLOW", runs_on)
        # The route below is attempt 1's.
        runs_on = unrung(runs_on)
        self.assertNotIn("needs.", runs_on)
        self.assertNotIn("github.run_attempt == 1 && 'ubuntu-24.04'", runs_on)
        self.assertIn("github.event.pull_request.head.repo.full_name != github.repository && 'ubuntu-24.04'", runs_on)
        # cmux#78407 moves it to the owned pool's light slice, a literal label (no variable: it holds a secret).
        self.assertTrue(runs_on.rstrip().endswith(OWNED_LIGHT_TAILS), runs_on)
        # Its one allowed need is the ci-infra-overlay job (RFD 0284, cmux#78543): that fetch runs beside it on its
        # own one-job secret label and places nothing, so no placement job comes before the router.
        needs = job.get("needs") or []
        needs = [needs] if isinstance(needs, str) else list(needs)
        self.assertEqual([n for n in needs if n != "ci-infra-overlay"], [], needs)
        self.assertNotIn("portable-placement", jobs)

    def test_light_report_jobs_run_on_blacksmith_every_attempt(self) -> None:
        # A few seconds of report or routing work each. They took hosted Ubuntu on attempt 1 until
        # 2026-11-18, when GitHub-hosted runners left them queued for hours (cmux#45735); Blacksmith
        # is the rule for all CI, so every attempt reads the declared pool.
        import json

        declared = json.loads((ROOT / ".github" / "runners.json").read_text())["hosted_light_jobs"]
        hosted = "github.run_attempt == 1 && 'ubuntu-24.04'"
        # The job that holds a pull-requests write token, or runs the checked-out revision's
        # scripts, retries only on ephemeral Blacksmith; the rest may take the reconciled pool.
        ephemeral = "|| vars.CI_CLOUD_OVERFLOW_SAVED && fromJSON(vars.RUNNER_POOLS).linux_16 || fromJSON(vars.RUNNER_POOLS).linux_8 }}"
        cases = {
            ("cmux-next.yml", "path_route"): OWNED_LIGHT_TAILS,
            # #70563 moved this Python-only rollup to the owned lane-host pool (a pool runner takes the label
            # once it has queued a while): docs/ci/cmux-next-workflow-notes/2026-11-30-owned-first-light-jobs.md.
            # cmux#82883 names that pool by its current label, cmux-agent-host-linux.
            ("ci-guards.yml", "guard-status"): "|| 'cmux-agent-host-linux' }}",
        }
        for (workflow, name), tail in cases.items():
            with self.subTest(job=f"{workflow}#{name}"):
                self.assertNotIn(f"{workflow}#{name}", declared)
                runs_on = runs_on_text(yaml.safe_load((WORKFLOWS / workflow).read_text())["jobs"][name], f"{workflow}#{name}")
                # A cmux-linux route spills to Namespace on a re-run (cmux#80361); the tail below is attempt 1's.
                runs_on = unrung(runs_on)
                # A fork's run keeps the label it had; every other run reads the pool.
                runs_on = re.sub(r"\(github\.event_name == 'pull_request' && github\.event\.pull_request\.head\.repo\.full_name"
                                 r" != github\.repository && 'blacksmith-\d+vcpu-ubuntu-2404' \|\| (fromJSON\(vars\.RUNNER_POOLS\)\.[a-z0-9_]+)\)", r"\1", runs_on)
                self.assertNotIn(hosted, runs_on)
                self.assertTrue(runs_on.rstrip().endswith(tail), runs_on)
                # The plain fleet label is not this route; its owned light slice (cmux-fleet-linux-x64-light) is.
                self.assertNotIn("'cmux-fleet-linux-x64'", runs_on)

    def test_no_light_job_takes_hosted_ubuntu_on_attempt_one(self) -> None:
        # On 2026-11-18 jobs that finished on GitHub-hosted had waited a median 10,768 s, so every pull request's
        # `changes` router sat there and its required checks never started. #45861 first added a release valve
        # (hosted_saturated in RUNNER_POOLS); the hosted attempt-1 branch is now gone from every non-nightly
        # workflow (Blacksmith for all CI, cmux#45898) and the valve is gone. Nightlies keep their own routes.
        hosted = re.compile(r"github\.run_attempt == 1 && [^|]*'ubuntu-24\.04'")
        for path in sorted(WORKFLOWS.glob("*.y*ml")):
            if path.name == "nightly.yml":  # nightlies never run on Blacksmith; their hosted routes stay
                continue
            for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
                with self.subTest(site=f"{path.name}:{number}"):
                    self.assertIsNone(hosted.search(line), line)
                    self.assertNotIn("hosted_saturated", line)

    def test_guest_install_keeps_the_shared_vm_route(self) -> None:
        # This workflow has a twin on main. The owned fallback must move
        # together on both branches and still provide Docker for services.
        workflow = "cloud-vm-guest-install.yml"
        jobs = yaml.safe_load((WORKFLOWS / workflow).read_text(encoding="utf-8"))["jobs"]
        runs_on = runs_on_text(jobs["guest-install"], f"{workflow}#guest-install")
        shared = """fromJSON('["cmux-linux","cmux-has-netem"]')"""
        self.assertTrue(runs_on.endswith(f"|| {shared} }}}}"), runs_on)

    def test_netem_guests_exclude_general_linux_jobs(self) -> None:
        # A runner with both labels can take a job asking only for cmux-linux
        # before the job that requested the VM gets a chance to start.
        for workflow, name in (
            ("backend.yml", "test"),
            ("billing.yml", "billing"),
            ("ci-web.yml", "web-db-migrations"),
            ("cmux-projection-publish.yml", "build"),
            ("release-rails.yml", "rails"),
            ("web-validation.yml", "database"),
        ):
            with self.subTest(workflow=workflow, job=name):
                jobs = yaml.safe_load((WORKFLOWS / workflow).read_text(encoding="utf-8"))["jobs"]
                runs_on = runs_on_text(jobs[name], f"{workflow}#{name}")
                self.assertTrue(runs_on.endswith("|| 'cmux-has-netem' }}"), runs_on)

    def test_stalled_paths_use_the_live_linux_pool(self) -> None:
        for workflow, names in TARGETS.items():
            document = yaml.safe_load((WORKFLOWS / workflow).read_text(encoding="utf-8")) or {}
            jobs = document.get("jobs") or {}
            for name in names:
                with self.subTest(workflow=workflow, job=name):
                    runs_on = runs_on_text(jobs[name], f"{workflow}#{name}")
                    direct = workflow == "web-validation.yml" and name == "web-validation"
                    if direct:
                        self.assertTrue(runs_on.endswith("|| 'cmux-linux' }}"), runs_on)
                        self.assertIn("github.event.pull_request.head.repo.full_name != github.repository", runs_on)
                        self.assertNotIn("needs.", runs_on)
                    elif (workflow, name) in CTL_POOL_JOBS:
                        self.assertTrue(runs_on.endswith(CTL_TAIL), runs_on)
                        self.assertIn("github.event.pull_request.head.repo.full_name != github.repository && 'ubuntu-24.04'", runs_on)
                        self.assertNotIn("needs.", runs_on)
                        container = str(jobs[name].get("container") or "")
                        self.assertIn("vars.CI_CTL_LINUX_IMAGE", container, f"{workflow}#{name}: ctl-linux slots take only container jobs")
                    elif (workflow, name) in EPHEMERAL_POOL_JOBS:
                        # one_linux_label.py keeps a credentialed job on the ephemeral vendor pool.
                        # Frozen to its ephemeral literal (cmux#54437): no variable moves it.
                        # #68244 retired the Blacksmith re-run fallback for the fleet pool; #79679 (Leo: "get rid of the old
                        # bad labels") moved the retired cmux-fleet-linux-x64 fallback to the owned cmux-linux label.
                        self.assertTrue(runs_on.endswith("github.run_attempt == 1 && 'cmux-need-secret-nightly' || 'cmux-linux' }}"), runs_on)
                        self.assertNotIn("vars.", runs_on)
                    else:
                        self.assertTrue(POOL in runs_on or runs_on.endswith((f"|| {POOL_NETEM} }}}}", f"|| {POOL_DOCKER} }}}}")), runs_on)
                    self.assertNotIn("vars.LINUX_RUNNER || 'blacksmith-", runs_on)
                    self.assertNotIn("CI_CLOUD_OVERFLOW_SAVED && 'blacksmith-", runs_on)
                    self.assertNotIn("outputs.map", runs_on)
                    # Past the fork branches, no Blacksmith size is written down, except an ephemeral
                    # job's run_attempt > 1 fallback.
                    if (workflow, name) not in EPHEMERAL_POOL_JOBS:
                        self.assertNotIn("'blacksmith-", runs_on.split("github.repository && ")[-1].split("|| ", 1)[-1])
                    self.assertNotRegex(runs_on, r"RUNNER_POOLS\)\.linux_\d")

    def test_pr_checks_advisory_takes_a_one_job_vm(self) -> None:
        # pr-checks.yml's six jobs became one (CI v2 step 6) that writes the status comment lines, so it never
        # reads RUNNER_POOLS (whose x64 pools lead with persistent machines) and never a shared persistent label:
        # a fork takes ubuntu-24.04 (#68244), any other run CI_TRUSTED_RUNNER; not the PR control JIT label, which backed up.
        job = yaml.safe_load((WORKFLOWS / "pr-checks.yml").read_text(encoding="utf-8"))["jobs"]["advisory"]
        runs_on = runs_on_text(job, "pr-checks.yml#advisory")
        self.assertNotIn("cmux-need-gate-control", runs_on)
        # A re-run spills off the one-job owned label to Namespace (#77009, tests/test_ci_owned_linux_spill.py);
        # attempt 1 still takes CI_TRUSTED_RUNNER's frozen label (cmux-need-secret since #68244).
        self.assertTrue(spills_on_rerun(runs_on, "cmux-need-secret"), runs_on)
        runs_on = unrung(runs_on)
        self.assertTrue(runs_on.endswith("'cmux-need-secret' }}"), runs_on)
        self.assertNotIn("vars.", runs_on)
        for persistent in ("RUNNER_POOLS", "cmux-linux", "cmux-fleet-linux-x64"):
            self.assertNotIn(persistent, runs_on)
        self.assertEqual(job["permissions"]["pull-requests"], "write")

    def test_red_checks_comment_takes_the_trusted_one_job_runner(self) -> None:
        # The red checks comment runs after a head's real checks, so a queue on it is the head's verdict wait:
        # cmux-linux held it 326 s and 421 s on 2026-11-25/26 for 25 s of work (pr-red-checks-comment.yml).
        job = yaml.safe_load((WORKFLOWS / "pr-red-checks-comment.yml").read_text(encoding="utf-8"))["jobs"]["comment"]
        runs_on = runs_on_text(job, "pr-red-checks-comment.yml#comment")
        # CI_TRUSTED_RUNNER's picker is frozen to the label it resolved to. A re-run spills off the one-job owned label
        # to Namespace (#80167, tests/test_ci_owned_linux_spill.py), as the advisory job above does.
        self.assertTrue(spills_on_rerun(runs_on, "cmux-need-secret"), runs_on)
        runs_on = unrung(runs_on)
        self.assertTrue(runs_on.endswith("'cmux-need-secret' }}"), runs_on)
        self.assertNotIn("vars.", runs_on)
        for persistent in ("RUNNER_POOLS", "cmux-linux", "cmux-fleet-linux-x64"):
            self.assertNotIn(persistent, runs_on)

    def test_gallery_health_reads_the_live_16_vcpu_pool(self) -> None:
        # A CPU-bound render (ask-378f0fa70e: 4 vCPU 30.5 s, 16 vCPU 13.4 s for the same cases): the 16 vCPU
        # pool, never a fixed size, so a stalled 16 vCPU moves it to 32 like any pool.
        job = yaml.safe_load((WORKFLOWS / "gallery-health.yml").read_text(encoding="utf-8"))["jobs"]["health"]
        runs_on = runs_on_text(job, "gallery-health.yml#health")
        # One Linux label since scripts/ci/one_linux_label.py (Leo, 2026-11-20: "Just send it somewhere").
        self.assertTrue(runs_on.rstrip().endswith("|| 'cmux-linux' }}"), runs_on)
        self.assertNotIn("vars.LINUX_RUNNER", runs_on)
        self.assertNotIn("'blacksmith-", runs_on.split("github.repository && ")[-1].split("|| ", 1)[-1])

    def test_cmux_next_pr_quiet_period_comes_before_every_mac_job(self) -> None:
        # A PR run sleeps until about 5 minutes after the PR's last push, so a newer push cancels a
        # run that has spent only the sleep. Leo, 2026-11-05: "i meant can you do all of htem".
        # Since 2026-11-21 the sleep is macos-placement's first step, not a job of its own (cmuxterm-hq#16094:
        # the pr-quiet-period job was 1.64% of pull request runner-minutes and never red).
        jobs = yaml.safe_load((WORKFLOWS / "cmux-next.yml").read_text())["jobs"]
        self.assertNotIn("pr-quiet-period", jobs)
        placement = jobs["macos-placement"]
        gate = placement["steps"][0]
        self.assertEqual(gate["name"], "Wait until the pull request has had no push for the quiet period")
        self.assertIn("github.event_name == 'pull_request'", gate["if"])
        self.assertIn("github.run_attempt == 1", gate["if"])
        # landing.md: a leo-named-fix PR lands with no wait. The label comes from path_route's live read of the
        # PR's labels (",a,b,"), so a label added after the push counts too, not the event's snapshot.
        self.assertIn("!contains(needs.path_route.outputs.labels, ',leo-named-fix,')", gate["if"])
        self.assertIn("path_route", placement.get("needs") or [])
        self.assertIn("vars.CI_PR_QUIET_PERIOD_SECONDS", gate["if"])
        self.assertTrue(gate.get("continue-on-error"))
        self.assertIn('sleep "$wait"', gate["run"])
        # The job's limit holds its own work and the whole wait (at most 10 minutes, a step limit of 11).
        self.assertGreaterEqual(placement["timeout-minutes"], 8 + gate["timeout-minutes"])
        # Only the Mac jobs wait for it (Leo, 2026-11-08, choosing "the Linux checks start at once and only
        # the Mac jobs wait": "yeah"). macos-placement places them from a reading taken after the wait.
        self.assertTrue(placement["if"].startswith("${{ !cancelled() && "), placement["if"])

        def needs(name: str) -> list[str]:
            value = jobs[name].get("needs") or []
            return [value] if isinstance(value, str) else list(value)

        def ancestors(name: str) -> set[str]:
            seen: set[str] = set()
            stack = needs(name)
            while stack:
                need = stack.pop()
                if need not in seen:
                    seen.add(need)
                    stack.extend(needs(need))
            return seen

        # Every Mac job (a runs-on that can name a macOS label, or a build-fleet client on the gateway runner
        # that a Mac job's placement judged) follows macos-placement. app-compile-fleet's runner only hands the
        # head to the build fleet's Linux compile, on a gateway runner judged at once (app-compile-placement), and
        # a push-only DEV landing compile never runs on a pull request.
        starts_at_once = {"app-compile-fleet", "dev-landing-compile"}
        # Each matrix cell is read as its values; a matrix value nothing resolves may name a Mac, so it waits too.
        def can_take_a_mac(job: dict) -> bool:
            cells = workflow_jobs.runs_on_cells(job)
            return cells is None or any("macos" in runs_on or "gateway_runner" in runs_on for runs_on in cells)

        mac = {name for name, job in jobs.items() if can_take_a_mac(job) and name not in starts_at_once}
        # swift-canary-fleet is a Linux build-fleet client now (note-canary-linux-read), so it takes no Mac.
        self.assertTrue({"fast-tier", "swift-canary", "swift-test", "daemon-test", "generated-files", "release-compile",
                         "cmux-scheme-compile"} <= mac, sorted(mac))
        for name in sorted(mac):
            with self.subTest(job=name):
                self.assertIn("macos-placement", ancestors(name), f"{name} takes a Mac before the quiet period ends")
        # The DEV landing compile is push only, in its own file (cmux-next-dev-landing.yml, split out of cmux-next.yml).
        landing = yaml.safe_load((WORKFLOWS / "cmux-next-dev-landing.yml").read_text())["jobs"]
        self.assertTrue(landing["dev-landing-place"]["if"].startswith("${{ github.event_name == 'push'"))
        self.assertEqual(landing["dev-landing-compile"]["needs"], "dev-landing-place")
        # The Linux work starts at once: none of it waits for the sleep.
        for name in ("push-head-preflight", "path_route", "checks", "fast-tier-cargo",
                     "web-bundles", "app-compile-placement", "app-compile-fleet"):
            with self.subTest(job=name):
                self.assertNotIn("macos-placement", ancestors(name), f"{name} waits for the quiet period")
        # The run's group still cancels the whole run, the early Linux jobs included, on a newer push.
        document = yaml.safe_load((WORKFLOWS / "cmux-next.yml").read_text())
        self.assertIn("github.event_name == 'pull_request' ||", document["concurrency"]["cancel-in-progress"])
        # The implicit success() reads every ancestor, a skipped macos-placement included (a fork, an unowned
        # pool, a person's re-run), so each job after it says how it treats a skipped or failed need (#35871).
        for name, job in jobs.items():
            if "macos-placement" not in ancestors(name):
                continue
            with self.subTest(job=name):
                self.assertRegex(str(job.get("if", "")), r"always\(\)|cancelled\(\)|failure\(\)",
                                 f"{name} would skip whenever macos-placement skips")

    def test_fast_checks_keeps_the_broker_overflow_set(self) -> None:
        runs_on = runs_on_text((yaml.safe_load((WORKFLOWS / "fast-checks.yml").read_text()) or {})["jobs"]["checks"],
                               "fast-checks.yml#checks")
        self.assertIn("inputs.runner", runs_on)
        # #68244 retired the Blacksmith sizes: the broker's overflow set is the one Linux label.
        self.assertIn("contains(fromJSON('[\"cmux-linux\"", runs_on)
        self.assertNotIn("'blacksmith-", runs_on)


if __name__ == "__main__":
    unittest.main()
