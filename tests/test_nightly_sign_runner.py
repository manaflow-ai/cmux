#!/usr/bin/env python3
"""The nightly's sign, notarize and publish jobs take a Blacksmith macOS label whose queue moves.

On 2026-10-26 vars.MACOS_RUNNER_26 named blacksmith-12vcpu-macos-26, which started
no job from about 01:20Z, and every nightly's signing jobs waited on it: the feed
went eight hours stale. scripts/ci/nightly_sign_runner.py now picks the label
right before those jobs queue, and no signing job's runs-on can resolve to the
variable alone.
"""

from __future__ import annotations

import contextlib
import datetime as dt
import io
import os
import re
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import nightly_sign_runner as picker  # noqa: E402

sys.path.insert(0, str(ROOT / "tests"))
from runs_on_labels import holds_signing_material  # noqa: E402
import workflow_jobs  # noqa: E402
from workflow_jobs import holds_secret  # noqa: E402

NOW = dt.datetime(2026, 10, 26, 9, 30, tzinfo=dt.timezone.utc)
LARGE, SMALL = "blacksmith-12vcpu-macos-26", "blacksmith-6vcpu-macos-26"
LINUX4, LINUX16, LINUX32 = ("blacksmith-4vcpu-ubuntu-2404", "blacksmith-16vcpu-ubuntu-2404",
                             "blacksmith-32vcpu-ubuntu-2404")
WORKFLOW = workflow_jobs.document(ROOT / ".github/workflows/nightly.yml")

# The pickers that name a signing-phase Mac job's label, and the output each one would print for Blacksmith.
SIGN_PICKERS = {
    "find-nightly-next-recovery": "needs.find-nightly-next-recovery.outputs.sign_runner",
}
# #53861: the verify jobs dropped the PR-shared CI_SIDE_LANE_RUNNER fallback for the nightly's reserved label.
OWNED_FALLBACK = "|| vars.CI_NIGHTLY_NEXT_BUILD_RUNNER || 'mac-nightly' }}"
# The notarization recovery's own owned pick (find-nightly-next-recovery), then the nightly build pool.
RECOVERY_FALLBACK = "|| vars.CI_NIGHTLY_NEXT_BUILD_RUNNER || 'mac-nightly' }}"
# The secret-bearing jobs end on the signer's label alone (a trusted-only mini that runs no pull request job), never a
# label they share with nightly builds or PR side lanes.
SIGNING_FALLBACK = "|| 'glaeda-trusted-next-signing' }}"
SIGNING_FALLBACKS = ("|| 'glaeda-trusted-next-signing' }}", "|| 'mac-trusted-signing' }}")
# Parser anchors: a regression that empties the derived sets would empty the route checks with them.
SIGNING_ANCHORS = {"recover-nightly-next-notarization", "verify-recovered-nightly-next"}
SECRET_ANCHORS = {"recover-nightly-next-notarization"}


def is_mac(job: dict) -> bool:
    """A macOS label anywhere on the route, or an owned Xcode label (promote's route forks to Ubuntu), in any matrix
    cell (workflow_jobs.runs_on_cells). A runner nothing resolves (a fromJSON matrix) may be a Mac, so it counts."""
    cells = workflow_jobs.runs_on_cells(job)
    # RFD 0185 (#61222): the owned Mac labels are the unified mac-* labels now.
    return cells is None or any("macos" in cell or "xcode" in cell or re.search(r"'mac-[\w-]+'", cell) for cell in cells)


def runs_on_text(job: dict, name: str = "") -> str:
    """A job's runs-on as written, one line per matrix cell (workflow_jobs.runs_on_cells; "" when it has none). A
    matrix runner nothing resolves fails the caller: it is never read as the raw string."""
    cells = workflow_jobs.runs_on_cells(job)
    if cells is None:
        raise AssertionError(f"{name or job}: runs-on has a matrix value nothing resolves")
    return "\n".join(cells)


def signing_jobs(jobs: dict) -> dict[str, str]:
    """Every Mac job a sign picker places (it needs one), and the Blacksmith output it must never read.

    Derived from nightly.yml, not kept by hand: these sign, notarize, verify a signed build or publish it."""
    found = {}
    for name, job in jobs.items():
        needs = job.get("needs") or []
        needs = [needs] if isinstance(needs, str) else needs
        picker = next((p for p in SIGN_PICKERS if p in needs), None)
        if picker and is_mac(job):
            found[name] = SIGN_PICKERS[picker]
    return found


def secret_jobs(jobs: dict) -> set[str]:
    """The signing-phase Mac jobs that hold a secret: they end on the signer's label alone."""
    return {name for name in signing_jobs(jobs) if holds_secret(jobs[name])}


def recovery_jobs(jobs: dict) -> set[str]:
    return {name for name, picked in signing_jobs(jobs).items() if picked == SIGN_PICKERS["find-nightly-next-recovery"]}


def owned_fallback(name: str, jobs: dict | None = None) -> str:
    jobs = WORKFLOW["jobs"] if jobs is None else jobs
    return (SIGNING_FALLBACK if name in secret_jobs(jobs) else RECOVERY_FALLBACK if name in recovery_jobs(jobs)
            else OWNED_FALLBACK)


def owned_route_failures(jobs: dict) -> dict[str, str]:
    """Each signing-phase Mac job whose route can take Blacksmith or misses its owned ending, with the reason."""
    failures = {}
    for name, picked in sorted(signing_jobs(jobs).items()):
        # Every matrix cell's runs-on (workflow_jobs.runs_on_cells); a runner nothing resolves is a failure.
        cells = workflow_jobs.runs_on_cells(jobs[name])
        if not cells:
            failures[name] = "runs-on has a matrix value nothing resolves" if cells is None else "no runs-on"
            continue
        ending = owned_fallback(name, jobs)
        for runs_on in cells:
            for needle in (picked, ALTERNATES[picked], "blacksmith", "RUNNER_POOLS", "MACOS_RUNNER", "sign_runner",
                           "sign_alternate"):
                if needle in runs_on:
                    failures[name] = f"runs-on reads {needle}"
                    break
            else:
                accepted = SIGNING_FALLBACKS if ending == SIGNING_FALLBACK else (ending,)
                if not runs_on.endswith(accepted):
                    failures[name] = f"runs-on does not end {ending!r}" + (
                        " (it holds a secret: the signer's label alone)" if ending == SIGNING_FALLBACK else "")
            if name in failures:
                break
    return failures


# Each picker's re-run label, the other Blacksmith macOS 26 size.
ALTERNATES = {
    "needs.find-nightly-next-recovery.outputs.sign_runner": "needs.find-nightly-next-recovery.outputs.sign_alternate",
}
# Derived from nightly.yml (signing_jobs, secret_jobs), not kept by hand. OWNED_ONLY_JOBS is the same set: every
# job a sign picker places takes the owned chain, never Blacksmith (Lawrence, 2026-10-30).
SIGNING_JOBS = signing_jobs(WORKFLOW["jobs"])
OWNED_ONLY_JOBS = tuple(sorted(SIGNING_JOBS))
SECRET_JOBS = secret_jobs(WORKFLOW["jobs"])
RECOVERY_JOBS = recovery_jobs(WORKFLOW["jobs"])
# Mac jobs that hold signing material (runs_on_labels.holds_signing_material), that no sign picker places, and
# whose route does not end on the signer's label alone: the only exceptions, each with its reason. job -> why.
# A job on the signer's label (nightly-next-one, build-sign-notarize-nightly, generate-nightly-deltas,
# nightly-next-pkg, sign-live-code-variant) needs no entry: signer_route_failure reads its route.
SIGNING_MATERIAL_UNPICKED = {
    "promote-nightly-next": "a main dispatch the signer refuses; its own route ends on the nightly slot "
                            "(test_nightly_trusted_routing.test_no_signing_job_reads_an_owned_runner_variable)",
    "promote-nightly-next-acked": "retired (if: false) twin of promote-nightly-next, same route",
}
# What an unpicked signing job's route never reads: a Blacksmith label, a pool or a variable that can move it.
SIGNER_ROUTE_NEEDLES = ("blacksmith", "RUNNER_POOLS", "MACOS_RUNNER", "sign_runner", "sign_alternate", "vars.")


def signer_route_failure(job: dict) -> str | None:
    """Why a job's route does not end on the signer's label alone (None when it does), in every matrix cell."""
    cells = workflow_jobs.runs_on_cells(job)
    if not cells:
        return "runs-on has a matrix value nothing resolves" if cells is None else "no runs-on"
    for runs_on in cells:
        needle = next((needle for needle in SIGNER_ROUTE_NEEDLES if needle in runs_on), None)
        if needle:
            return f"runs-on reads {needle}"
        if not runs_on.endswith(SIGNING_FALLBACKS):
            return f"runs-on does not end {SIGNING_FALLBACK!r}"
    return None


_WORKFLOW_SIGNING_MATERIAL: dict[str, bool] = {}


def _holds_signing_material(name: str, job: dict) -> bool:
    if WORKFLOW["jobs"].get(name) is job:
        cached = _WORKFLOW_SIGNING_MATERIAL.get(name)
        if cached is None:
            cached = holds_signing_material(job)
            _WORKFLOW_SIGNING_MATERIAL[name] = cached
        return cached
    return holds_signing_material(job)


def unpicked_signing_mac_jobs(jobs: dict) -> set[str]:
    """Mac jobs holding signing material that no sign picker places, whose route does not end on the signer's label
    alone, and that SIGNING_MATERIAL_UNPICKED does not name."""
    picked = set(signing_jobs(jobs))
    return {name for name, job in jobs.items()
            if name not in picked and name not in SIGNING_MATERIAL_UNPICKED
            and is_mac(job) and signer_route_failure(job) is not None
            and _holds_signing_material(name, job)}


ROUTING_KEY = "GLAEDA_ROUTE_APP_KEY"


ROUTING_KEY_SECRET = "${{ secrets.GLAEDA_ROUTE_APP_KEY }}"
ROUTING_APP_ID = "${{ vars.GLAEDA_ROUTE_APP_ID }}"
APP_TOKEN_ACTION = "actions/create-github-app-token@"
# The org-permission fallback mint picks the bot App's key when its id is set, else the routing key: still one App
# token mint, so the scope, failure and time rules below hold for either key.
ROUTING_FALLBACK_KEYS = (ROUTING_KEY, "CMUX_BOT_APP_KEY")
ROUTING_FALLBACK_APP_ID = "${{ vars.CMUX_BOT_APP_ID || vars.GLAEDA_ROUTE_APP_ID }}"
# Parser anchors: jobs that read the key today, so a reader nothing finds fails instead of passing empty.
ROUTING_KEY_ANCHORS = {"pick-nightly-build-runner", "find-nightly-next-recovery", "resolve-nightly-cmux-tui-client"}


def routing_mint_failure(step: dict) -> str | None:
    """Why a step that reads the routing App key breaks the rule (None when it keeps it): the key goes only into an
    App token mint that asks read scopes alone, can never fail the job, and is bounded to a minute."""
    with_ = step.get("with") or {}
    scopes = {key: value for key, value in with_.items() if str(key).startswith("permission-")}
    rest = {**step, "with": {key: value for key, value in with_.items() if key != "private-key"}}
    if not str(step.get("uses", "")).startswith(APP_TOKEN_ACTION) or "run" in step:
        return "reads the key outside an App token mint"
    key = str(with_.get("private-key") or "").strip()
    if key != ROUTING_KEY_SECRET and set(re.findall(r"secrets\.(\w+)", key)) - set(ROUTING_FALLBACK_KEYS) \
            or workflow_jobs.reads_secret({"steps": [rest]}, ROUTING_KEY):
        return "reads the key outside the mint's private-key, or beside a secret that is not an App key"
    if with_.get("app-id") not in (ROUTING_APP_ID, ROUTING_FALLBACK_APP_ID):
        return f"mints with app-id {with_.get('app-id')!r}"
    if not scopes or any(value != "read" for value in scopes.values()):
        return f"asks {scopes or 'the App installation scope'}, not read scopes alone"
    if step.get("continue-on-error") is not True:
        return "a failed mint can fail the job"
    if not 0 < int(step.get("timeout-minutes") or 0) <= 1:
        return f"timeout-minutes {step.get('timeout-minutes')!r}, not one minute"
    return None


def routing_key_failures(jobs: dict) -> dict[str, str]:
    """Each job that reads the routing App key against the rule, with the reason; derived from every job, so a new
    reader is checked the day it is added and needs no list edit."""
    failures = {}
    for name, job in jobs.items():
        if not workflow_jobs.reads_secret(job, ROUTING_KEY):
            if any("snapshot-read-token" in text for text in workflow_jobs.strings(job)):
                failures[name] = "reads a snapshot-read-token it does not mint"
            continue
        steps = job.get("steps") or []
        readers = [step for step in steps if workflow_jobs.reads_secret({"steps": [step]}, ROUTING_KEY)]
        outside = workflow_jobs.copy_job(job, {"steps": [step for step in steps if step not in readers]})
        if workflow_jobs.reads_secret(outside, ROUTING_KEY):
            failures[name] = "reads the key outside its steps"
            continue
        for step in readers:
            problem = routing_mint_failure(step)
            if problem:
                failures[name] = f"{step.get('id') or step.get('name')}: {problem}"
                break
    return failures
# macOS jobs that still read vars.MACOS_RUNNER_26 directly: they build (no signing material)
# and have owned-pool routes of their own.
BUILD_JOBS = {"build-nightly-app", "prepare-nightly-variant-primary"}


def snapshot(waits: dict[str, int], age_minutes: int = 2) -> dict:
    generated = (NOW - dt.timedelta(minutes=age_minutes)).strftime("%Y-%m-%dT%H:%M:%SZ")
    return {"generated_at": generated,
            "pools": {label: {"queued": 1 if wait else 0, "oldest_queued_minutes": wait} for label, wait in waits.items()}}


def linux_snapshot(waits: dict[str, int], age_minutes: int = 2) -> dict:
    return snapshot({**{label: 0 for label in picker.LINUX_LABELS}, **waits}, age_minutes)



def job_limit(job: dict) -> int:
    """The job's timeout-minutes with one-mini mode off: the smaller limit, the one that must hold.

    One-mini mode adds room for glaeda's capacity wait on the signer Mac (tests/test_nightly_mini_gate_timeouts.py)."""
    value = job["timeout-minutes"]
    return min(int(n) for n in re.findall(r"\b\d+\b", value)) if isinstance(value, str) else int(value)

class Pick(unittest.TestCase):
    def test_the_variable_comes_first_while_it_moves(self) -> None:
        self.assertEqual(picker.pick(LARGE, snapshot({LARGE: 3}), NOW)[0], LARGE)
        self.assertEqual(picker.pick(SMALL, snapshot({}), NOW)[0], SMALL)

    def test_a_stalled_variable_falls_back_to_a_moving_label(self) -> None:
        label, why = picker.pick(LARGE, snapshot({LARGE: 90}), NOW)
        self.assertEqual(label, SMALL)
        self.assertIn(LARGE, why)
        self.assertEqual(picker.pick(SMALL, snapshot({SMALL: 40}), NOW)[0], LARGE)

    def test_a_wait_counts_the_snapshot_age(self) -> None:
        self.assertEqual(picker.pick(LARGE, snapshot({LARGE: 5}, age_minutes=6), NOW)[0], SMALL)
        self.assertEqual(picker.pick(LARGE, snapshot({LARGE: 5}, age_minutes=1), NOW)[0], LARGE)

    def test_no_fresh_snapshot_keeps_the_variable(self) -> None:
        self.assertEqual(picker.pick(LARGE, None, NOW)[0], LARGE)
        self.assertEqual(picker.pick(LARGE, snapshot({LARGE: 90}, age_minutes=60), NOW)[0], LARGE)

    def test_a_non_blacksmith_or_empty_variable_is_never_picked(self) -> None:
        for variable in ("", "glaeda-mini", "macos-26", "blacksmith-4vcpu-ubuntu-2404"):
            with self.subTest(variable=variable):
                self.assertEqual(picker.pick(variable, None, NOW)[0], SMALL)
                self.assertNotIn(variable, picker.candidates(variable)) if variable else None

    def test_every_label_stalled_still_names_one(self) -> None:
        self.assertEqual(picker.pick(LARGE, snapshot({LARGE: 90, SMALL: 90}), NOW)[0], SMALL)

    def test_the_alternate_is_the_other_size_and_prefers_a_moving_one(self) -> None:
        # Run 40489472569 (2026-10-27): both 26 sizes were stalled at the pick, so 6 vCPU won;
        # a re-run of its signing jobs must not queue on 6 vCPU again.
        for variable in ("", SMALL, LARGE, "glaeda-mini"):
            for waits in ({}, {SMALL: 90}, {LARGE: 90}, {SMALL: 90, LARGE: 90}):
                with self.subTest(variable=variable, waits=waits):
                    snap = snapshot(waits)
                    label = picker.pick(variable, snap, NOW)[0]
                    other = picker.alternate(variable, label, snap, NOW)
                    self.assertIn(other, (SMALL, LARGE))
                    stalled_others = {SMALL, LARGE} - {label} <= set(waits)
                    self.assertEqual(other == label, stalled_others)
        self.assertEqual(picker.alternate(LARGE, LARGE, None, NOW), SMALL)

    def test_a_stalled_alternate_is_never_offered(self) -> None:
        # Both sizes stalled at the pick: a re-run of failed jobs keeps the pick instead of
        # moving to a size the snapshot already saw stalled (12 vCPU, 2026-10-27 13:01Z on).
        snap = snapshot({SMALL: 90, LARGE: 90})
        self.assertEqual(picker.alternate("", SMALL, snap, NOW), SMALL)
        self.assertEqual(picker.alternate("", SMALL, snapshot({LARGE: 90}), NOW), SMALL)
        self.assertEqual(picker.alternate("", SMALL, snapshot({SMALL: 90}), NOW), LARGE)

    def test_a_failed_jobs_rerun_reads_attempt_ones_alternate(self) -> None:
        # Attempt 1's picker writes the other size; a re-run of failed jobs keeps that output.
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "out"
            env = {"CANDIDATE": "", "SNAPSHOT_TOKEN": "t", "GITHUB_REPOSITORY": "o/r",
                   "GITHUB_OUTPUT": str(output), "GITHUB_RUN_ATTEMPT": "1"}
            self.assertEqual(picker.main(env, read=lambda t, r: snapshot({SMALL: 3}), now=NOW), 0)
            self.assertEqual(output.read_text(), f"runner={SMALL}\nalternate={LARGE}\nplacement=verified\n")


    def test_a_pick_made_on_a_rerun_is_its_own_alternate(self) -> None:
        # A full re-run runs the picker again; its fresh pick must win over the other size.
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "out"
            env = {"CANDIDATE": "", "SNAPSHOT_TOKEN": "t", "GITHUB_REPOSITORY": "o/r",
                   "GITHUB_OUTPUT": str(output), "GITHUB_RUN_ATTEMPT": "2"}
            self.assertEqual(picker.main(env, read=lambda t, r: snapshot({LARGE: 90}), now=NOW), 0)
            self.assertEqual(output.read_text(), f"runner={SMALL}\nalternate={SMALL}\nplacement=verified\n")

    def test_main_writes_the_output_and_never_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "out"
            env = {"CANDIDATE": LARGE, "SNAPSHOT_TOKEN": "t", "GITHUB_REPOSITORY": "o/r", "GITHUB_OUTPUT": str(output)}

            def broken(token: str, repo: str) -> dict:
                raise OSError("rate limit")
            self.assertEqual(picker.main(env, read=broken, now=NOW, sleep=lambda s: None), 0)
            # Unreadable: unverified, so the size with the most slots, not the variable (HQ#5168).
            self.assertEqual(output.read_text(), f"runner={SMALL}\nalternate={LARGE}\nplacement=unverified\n")
            output.write_text("")
            self.assertEqual(picker.main(env, read=lambda t, r: snapshot({LARGE: 90}), now=NOW), 0)
            # 12 vCPU is stalled, so a re-run keeps 6 vCPU rather than moving onto it.
            self.assertEqual(output.read_text(), f"runner={SMALL}\nalternate={SMALL}\nplacement=verified\n")


class LinuxPick(unittest.TestCase):
    """Release-pool signer jobs stay on the trusted Blacksmith Linux set."""

    def test_linux_picker_rotates_a_stalled_size(self) -> None:
        snap = linux_snapshot({LINUX4: 4, LINUX16: 2}, age_minutes=0)
        self.assertEqual(picker.linux_place(LINUX4, snap, NOW, 1)[:2], (LINUX16, LINUX32))

    def test_linux_picker_counts_snapshot_age_toward_stall(self) -> None:
        # A queue that was two minutes old in a fourteen-minute-old snapshot
        # has long passed the three-minute overflow threshold.
        snap = linux_snapshot({LINUX4: 2}, age_minutes=14)
        self.assertEqual(picker.linux_place(LINUX4, snap, NOW, 1)[:2], (LINUX16, LINUX32))

    def test_linux_picker_does_not_claim_a_mac_only_snapshot_is_verified(self) -> None:
        label, alternate, _, verified = picker.linux_place(LINUX4, snapshot({}), NOW, 1)
        self.assertEqual((label, alternate, verified), (LINUX4, LINUX16, False))

    def test_linux_picker_never_uses_a_hosted_or_unlisted_label(self) -> None:
        for variable in ("", "ubuntu-24.04", "glaeda-side-std-xcode-26.6"):
            label, alternate, _, _ = picker.linux_place(variable, None, NOW, 1)
            self.assertIn(label, picker.LINUX_LABELS)
            self.assertIn(alternate, picker.LINUX_LABELS)

    def test_linux_mode_writes_bounded_outputs(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "out"
            env = {"PLATFORM": "linux", "CANDIDATE": LINUX32, "SNAPSHOT_TOKEN": "t",
                   "GITHUB_REPOSITORY": "o/r", "GITHUB_OUTPUT": str(output), "GITHUB_RUN_ATTEMPT": "1"}
            self.assertEqual(picker.main(env, read=lambda t, r: linux_snapshot({LINUX32: 90}), now=NOW), 0)
            values = dict(line.split("=", 1) for line in output.read_text().splitlines())
            self.assertIn(values["runner"], picker.LINUX_LABELS)
            self.assertIn(values["alternate"], picker.LINUX_LABELS)


class Unverified(unittest.TestCase):
    """Without a fresh pool snapshot the pick is unverified, and says so (HQ#5168).

    A missing, stale or unreadable snapshot used to hand the signing jobs vars.MACOS_RUNNER_26
    unchecked, the label that stranded every nightly for eight hours on 2026-10-26. Now the
    pick takes the size with the most slots (6 vCPU) and offers the other size to a re-run,
    marks the placement unverified in its outputs, a ::warning and the step summary, retries an
    unreadable read a bounded number of times, and still never fails the job.
    """

    def run_main(self, read, attempt: str = "1", candidate: str = LARGE, clock=None):
        with tempfile.TemporaryDirectory() as tmp:
            output, summary = Path(tmp) / "out", Path(tmp) / "summary"
            env = {"CANDIDATE": candidate, "SNAPSHOT_TOKEN": "t", "GITHUB_REPOSITORY": "o/r",
                   "GITHUB_OUTPUT": str(output), "GITHUB_STEP_SUMMARY": str(summary), "GITHUB_RUN_ATTEMPT": attempt}
            stdout = io.StringIO()
            with contextlib.redirect_stdout(stdout):
                kwargs = {"clock": clock} if clock else {}
                self.assertEqual(picker.main(env, read=read, now=NOW, sleep=lambda s: None, **kwargs), 0)
            values = dict(line.split("=", 1) for line in output.read_text().splitlines())
            return values, summary.read_text(), stdout.getvalue()

    def assert_unverified(self, values: dict, summary: str, stdout: str) -> None:
        self.assertEqual(values, {"runner": SMALL, "alternate": LARGE, "placement": "unverified"})
        self.assertIn("::warning title=nightly sign runner::", stdout)
        self.assertIn("unverified", stdout)
        self.assertIn("unverified", summary)

    def test_a_missing_snapshot_is_unverified_and_never_trusts_the_variable(self) -> None:
        self.assert_unverified(*self.run_main(lambda t, r: None))

    def test_a_stale_snapshot_is_unverified_and_never_trusts_the_variable(self) -> None:
        # 60 minutes old: past QUEUE_SNAPSHOT_MINUTES, so it says nothing about 12 vCPU now.
        values, summary, stdout = self.run_main(lambda t, r: snapshot({}, age_minutes=60))
        self.assert_unverified(values, summary, stdout)
        self.assertIn("stale", summary)

    def test_an_unreadable_snapshot_is_retried_a_bounded_number_of_times(self) -> None:
        calls = []

        def broken(token: str, repo: str) -> dict:
            calls.append(token)
            raise OSError("rate limit")
        values, summary, stdout = self.run_main(broken)
        self.assert_unverified(values, summary, stdout)
        self.assertEqual(len(calls), picker.SNAPSHOT_READS)
        self.assertIn("rate limit", summary)

    def test_the_retries_stop_at_the_deadline(self) -> None:
        # A read that takes the whole budget is not retried: the 2-minute step must still write its outputs.
        ticks = iter([0.0, picker.SNAPSHOT_READ_SECONDS + 1, picker.SNAPSHOT_READ_SECONDS + 1])
        calls = []

        def slow(token: str, repo: str) -> dict:
            calls.append(token)
            raise TimeoutError("timed out")
        values, *_ = self.run_main(slow, clock=lambda: next(ticks))
        self.assertEqual(len(calls), 1)
        self.assertEqual(values["placement"], "unverified")

    def test_a_read_that_recovers_is_verified(self) -> None:
        answers = [OSError("reset"), snapshot({SMALL: 90})]

        def flaky(token: str, repo: str) -> dict:
            answer = answers.pop(0)
            if isinstance(answer, Exception):
                raise answer
            return answer
        values, summary, _ = self.run_main(flaky)
        self.assertEqual(values, {"runner": LARGE, "alternate": LARGE, "placement": "verified"})
        self.assertNotIn("unverified", summary)

    def test_a_spent_read_token_falls_back_to_the_github_token(self) -> None:
        # Run 41335987427 (2026-11-01): the routing App's installation answered 403 with
        # X-RateLimit-Remaining=0 to every read, so the pick was blind. GITHUB_TOKEN has its own budget.
        calls = []

        def spent(token: str, repo: str) -> dict:
            calls.append(token)
            if token == "t":
                raise OSError("HTTP Error 403: Forbidden")
            return snapshot({SMALL: 90})
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "out"
            env = {"CANDIDATE": LARGE, "SNAPSHOT_TOKEN": "t", "SNAPSHOT_FALLBACK_TOKEN": "gh",
                   "GITHUB_REPOSITORY": "o/r", "GITHUB_OUTPUT": str(output)}
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(picker.main(env, read=spent, now=NOW, sleep=lambda s: None), 0)
            values = dict(line.split("=", 1) for line in output.read_text().splitlines())
        self.assertEqual(calls, ["t", "gh"])
        self.assertEqual(values, {"runner": LARGE, "alternate": LARGE, "placement": "verified"})

    def test_a_fallback_equal_to_the_read_token_adds_no_read(self) -> None:
        calls = []

        def broken(token: str, repo: str) -> dict:
            calls.append(token)
            raise OSError("rate limit")
        with tempfile.TemporaryDirectory() as tmp:
            env = {"CANDIDATE": LARGE, "SNAPSHOT_TOKEN": "t", "SNAPSHOT_FALLBACK_TOKEN": "t",
                   "GITHUB_REPOSITORY": "o/r", "GITHUB_OUTPUT": str(Path(tmp) / "out")}
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(picker.main(env, read=broken, now=NOW, sleep=lambda s: None), 0)
        self.assertEqual(calls, ["t"] * picker.SNAPSHOT_READS)


    def test_a_full_rerun_without_a_snapshot_tries_the_other_size(self) -> None:
        # Attempt 1 took 6 vCPU unverified; a full re-run picks again, still blind, and moves to 12 vCPU.
        values, *_ = self.run_main(lambda t, r: None, attempt="2")
        self.assertEqual(values, {"runner": LARGE, "alternate": LARGE, "placement": "unverified"})
        values, *_ = self.run_main(lambda t, r: None, attempt="3")
        self.assertEqual(values, {"runner": SMALL, "alternate": SMALL, "placement": "unverified"})

    def test_no_token_is_unverified_too(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "out"
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(picker.main({"CANDIDATE": LARGE, "GITHUB_OUTPUT": str(output)}, now=NOW), 0)
            self.assertEqual(output.read_text(), f"runner={SMALL}\nalternate={LARGE}\nplacement=unverified\n")


def observed(age_minutes: int = 2, **overrides: dict) -> dict:
    """The queue janitor's 2026-10-30 18:37Z snapshot, `age_minutes` old: both labels stalled by the queue rule,
    blacksmith-12vcpu-macos-26 with nothing running and no start (absent from label_started), 6 vCPU busy."""
    generated = NOW - dt.timedelta(minutes=age_minutes)
    pools = {LARGE: {"queued": 180, "running": 0, "oldest_queued_minutes": 1399},
             SMALL: {"queued": 77, "running": 5, "oldest_queued_minutes": 552}}
    for label, entry in overrides.items():
        pools[label] = {**pools[label], **entry}
    started = {SMALL: (generated - dt.timedelta(minutes=1)).strftime("%Y-%m-%dT%H:%M:%SZ")}
    return {"generated_at": generated.strftime("%Y-%m-%dT%H:%M:%SZ"), "pools": pools, "label_started": started}


class DeadLabel(unittest.TestCase):
    """A label that started nothing for an hour is dead, not busy (2026-10-30: run 41100841614's sign pick read a
    38-minute-old snapshot, took 6 vCPU unverified and offered the dead 12 vCPU label to every re-run)."""

    def test_an_unverified_pick_never_offers_a_label_a_stale_snapshot_shows_dead(self) -> None:
        for attempt in (1, 2, 3):
            with self.subTest(attempt=attempt):
                runner, other, _, verified = picker.place(LARGE, observed(age_minutes=38), NOW, attempt)
                self.assertEqual((runner, other, verified), (SMALL, SMALL, False))

    def test_a_dead_variable_label_is_skipped_even_with_its_queue_cleared(self) -> None:
        snap = observed(**{LARGE: {"queued": 0, "oldest_queued_minutes": 0}})
        self.assertEqual(picker.place(LARGE, snap, NOW, 1)[:2], (SMALL, SMALL))

    def test_with_every_label_stalled_the_pick_is_one_that_still_starts_jobs(self) -> None:
        snap = observed(**{SMALL: {"running": 0}, LARGE: {"running": 2}})
        snap["label_started"] = {LARGE: snap["label_started"][SMALL]}
        label, why = picker.pick(SMALL, snap, NOW)
        self.assertEqual(label, LARGE, why)
        self.assertEqual(picker.alternate(SMALL, LARGE, snap, NOW), LARGE)

    def test_a_truncated_snapshot_proves_no_label_dead(self) -> None:
        # Its listing missed in-flight runs, so it can miss a running job or a start on the label.
        snap = dict(observed(age_minutes=38), truncated=True)
        self.assertEqual(picker.dead(snap, NOW), set())
        self.assertEqual(picker.place(LARGE, snap, NOW, 1)[:2], (SMALL, LARGE))

    def test_an_unverified_pick_skips_a_dead_variable_label(self) -> None:
        """pick() is the overflow pick of nightly_build_runner.py:
        a snapshot too old for the stall rule still shows the label dead."""
        label, why = picker.pick(LARGE, observed(age_minutes=38), NOW)
        self.assertEqual(label, SMALL, why)
        self.assertIn("is dead", why)
        self.assertEqual(picker.pick(LARGE, None, NOW)[0], LARGE)
        self.assertEqual(picker.pick(LARGE, dict(observed(age_minutes=38), truncated=True), NOW)[0], LARGE)

    def test_no_label_showing_life_or_an_older_janitor_changes_nothing(self) -> None:
        both = observed(**{SMALL: {"running": 0}})
        both["label_started"] = {}
        self.assertEqual(picker.place(LARGE, both, NOW, 1)[:2], (SMALL, SMALL))  # every label stalled: DEFAULT
        # A stale snapshot showing both dead still offers no dead alternate (EveryLabelDead).
        self.assertEqual(picker.place(LARGE, dict(both, generated_at="2026-10-26T08:50:00Z"), NOW, 1)[:2],
                         (SMALL, SMALL))
        older = observed(age_minutes=38)
        del older["label_started"]
        self.assertEqual(picker.place(LARGE, older, NOW, 1)[:2], (SMALL, LARGE))
        # Past the evidence window a snapshot proves nothing.
        self.assertEqual(picker.place(LARGE, observed(age_minutes=7 * 60), NOW, 1)[:2], (SMALL, LARGE))



def stamp(moment: dt.datetime) -> str:
    return moment.strftime("%Y-%m-%dT%H:%M:%SZ")


def both_dead(age_minutes: int) -> dict:
    """2026-10-31 05:44Z: blacksmith-12vcpu-macos-26 88 queued, none running, the oldest 1403 min; 6 vCPU had
    started nothing for an hour either, so the snapshot shows both labels dead."""
    snap = observed(age_minutes, **{LARGE: {"queued": 88, "oldest_queued_minutes": 1403}, SMALL: {"running": 0}})
    snap["label_started"] = {SMALL: stamp(NOW - dt.timedelta(minutes=age_minutes + 70))}
    return snap


class EveryLabelDead(unittest.TestCase):
    """A re-run never takes a label the snapshot or RUNNER_POOLS' `_dead` marks show dead, even when every label
    shows dead: dead() drops evidence that names both, so a stale snapshot showing both dead still offered
    blacksmith-12vcpu-macos-26 as `alternate` (classic_nightly_build_runner.py had the same flaw, cmux#29018)."""

    def test_a_stale_snapshot_showing_both_dead_offers_no_dead_alternate(self) -> None:
        stale = both_dead(50)
        self.assertEqual(picker.dead(stale, NOW), set())
        self.assertEqual(picker.every_dead(stale, NOW), {LARGE, SMALL})
        for variable in (LARGE, SMALL, ""):
            with self.subTest(variable=variable):
                runner, other, _, verified = picker.place(variable, stale, NOW, 1)
                self.assertEqual((runner, other, verified), (SMALL, SMALL, False))
        # Fresh too: the alternate is never a dead label.
        runner, other, _, verified = picker.place(LARGE, both_dead(2), NOW, 1)
        self.assertTrue(verified)
        self.assertEqual(other, runner)

    def test_runner_pools_marks_count_as_dead(self) -> None:
        pools = {"macos_26": SMALL, "_dead": {LARGE: stamp(NOW - dt.timedelta(minutes=5))}}
        # No snapshot at all: the mark alone keeps the re-run and a 12 vCPU-first pick off 12 vCPU.
        self.assertEqual(picker.place(LARGE, None, NOW, 1, pools=pools)[:2], (SMALL, SMALL))
        self.assertEqual(picker.pick(LARGE, None, NOW, pools)[0], SMALL)
        self.assertEqual(picker.alternate(LARGE, SMALL, snapshot({}), NOW, pools), SMALL)
        # A mark older than runner_pools.DEAD_TTL, one in the future, or a malformed one proves nothing.
        for since in (stamp(NOW - dt.timedelta(minutes=45)), stamp(NOW + dt.timedelta(hours=1)), "soon", None):
            with self.subTest(since=since):
                old = {"macos_26": SMALL, "_dead": {LARGE: since}}
                self.assertEqual(picker.place(LARGE, None, NOW, 1, pools=old)[:2], (SMALL, LARGE))
        for raw in ("", "not json", "[1]", '{"_dead": []}'):
            with self.subTest(raw=raw):
                self.assertEqual(picker.marked_dead(picker.runner_pools(raw), NOW), set())

    def test_every_label_dead_takes_the_pools_live_member(self) -> None:
        pools = {"macos_26": LARGE, "_dead": {LARGE: stamp(NOW), SMALL: stamp(NOW)}}
        for attempt in (1, 2):
            with self.subTest(attempt=attempt):
                self.assertEqual(picker.place(SMALL, None, NOW, attempt, pools=pools)[:2], (LARGE, LARGE))
                self.assertEqual(picker.place(SMALL, both_dead(50), NOW, attempt, pools=pools)[:2], (LARGE, LARGE))
                self.assertEqual(picker.place(SMALL, both_dead(2), NOW, attempt, pools=pools)[:2], (LARGE, LARGE))
        # A member that is not a candidate is never printed, and the alternate is still never a dead label.
        odd = {**pools, "macos_26": "blacksmith-6vcpu-macos-15"}
        self.assertEqual(picker.place(LARGE, None, NOW, 1, pools=odd)[:2], (SMALL, SMALL))

    def test_main_reads_runner_pools(self) -> None:
        pools = '{"macos_26": "%s", "_dead": {"%s": "%s"}}' % (SMALL, LARGE, stamp(NOW))
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "out"
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(picker.main({"CANDIDATE": LARGE, "GITHUB_OUTPUT": str(output),
                                              "RUNNER_POOLS": pools}, now=NOW), 0)
            self.assertEqual(output.read_text(), f"runner={SMALL}\nalternate={SMALL}\nplacement=unverified\n")



class Workflow(unittest.TestCase):
    def test_signing_jobs_never_read_the_blacksmith_pick(self) -> None:
        # Nightlies never run on Blacksmith (Lawrence, 2026-10-30): no signing, verify or publication Mac job
        # reads the picker's Blacksmith label or its re-run alternate; each ends on the owned route.
        self.assertLessEqual(SIGNING_ANCHORS, set(SIGNING_JOBS))
        self.assertLessEqual(SECRET_ANCHORS, SECRET_JOBS)
        self.assertEqual(set(OWNED_ONLY_JOBS), set(SIGNING_JOBS))
        self.assertEqual(owned_route_failures(WORKFLOW["jobs"]), {})

    def test_owned_only_jobs_never_name_blacksmith(self) -> None:
        jobs = WORKFLOW["jobs"]
        for name in OWNED_ONLY_JOBS:
            with self.subTest(job=name):
                runs_on = runs_on_text(jobs[name], name)
                # A signer job may end on the plain mac-trusted-signing label (RFD 0185).
                ending = owned_fallback(name)
                self.assertTrue(runs_on.endswith(SIGNING_FALLBACKS if ending == SIGNING_FALLBACK else (ending,)),
                                runs_on)
                self.assertNotIn("blacksmith", runs_on)
                self.assertNotIn("RUNNER_POOLS", runs_on)
                self.assertNotIn("MACOS_RUNNER", runs_on)
                self.assertNotIn("sign_runner", runs_on)
                self.assertNotIn("sign_alternate", runs_on)

    def test_every_secret_mac_job_a_picker_places_ends_on_the_signer(self) -> None:
        # The hand lists named sign-nightly-identity-legacy, which nightly.yml no longer has, and missed nothing
        # today; derived, a new signing-phase Mac job is checked the day it is added.
        jobs = WORKFLOW["jobs"]
        for name in SECRET_JOBS:
            with self.subTest(job=name):
                self.assertTrue(runs_on_text(jobs[name], name).endswith(SIGNING_FALLBACKS))

    def test_every_mac_job_with_signing_material_is_placed_by_a_sign_picker_or_named(self) -> None:
        jobs = WORKFLOW["jobs"]
        self.assertEqual(unpicked_signing_mac_jobs(jobs), set(),
                         "a Mac job holds signing material but no sign picker places it: give it a sign picker's "
                         "owned route, or name it in SIGNING_MATERIAL_UNPICKED with the reason")
        for name in SIGNING_MATERIAL_UNPICKED:
            with self.subTest(job=name):
                self.assertTrue(is_mac(jobs[name]) and holds_signing_material(jobs[name]), "stale entry")
                self.assertNotIn(name, SIGNING_JOBS)
                self.assertIsNotNone(signer_route_failure(jobs[name]), "on the signer's label: it needs no entry")
        import copy
        fixture = copy.deepcopy(jobs)
        fixture["notarize-fixture-nightly"] = {
            "runs-on": "${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || 'glaeda-nightly-only-m4pro' }}",
            "needs": ["decide"], "steps": [{"run": "xcrun notarytool submit"}]}
        self.assertEqual(unpicked_signing_mac_jobs(fixture), {"notarize-fixture-nightly"})
        # Signing material read only by bracket, with no signing tool named in the job.
        bracket = copy.deepcopy(jobs)
        bracket["upload-bracket-fixture-nightly"] = {
            "runs-on": "${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || 'glaeda-nightly-only-m4pro' }}",
            "needs": ["decide"], "steps": [{"run": "./upload.sh", "env": {"K": "${{ secrets['APPLE_API_KEY'] }}"}}]}
        self.assertEqual(unpicked_signing_mac_jobs(bracket), {"upload-bracket-fixture-nightly"})

    def test_a_mac_job_whose_runner_comes_from_its_matrix_is_named(self) -> None:
        """Codex: `runs-on: ${{ matrix.runner }}` hid a Mac job calling notarytool from the raw-string read. Each
        matrix cell is a route; a runner nothing resolves counts as a Mac."""
        import copy
        for name, strategy in (
            ("matrix-notarize-fixture-nightly", {"matrix": {"runner": ["ubuntu-24.04", "glaeda-nightly-only-m4pro-macos"]}}),
            ("matrix-include-notarize-fixture-nightly", {"matrix": {"include": [{"runner": "macos-26"}]}}),
            ("matrix-json-notarize-fixture-nightly", {"matrix": "${{ fromJSON(needs.decide.outputs.matrix) }}"}),
        ):
            with self.subTest(job=name):
                jobs = {**WORKFLOW["jobs"]}
                jobs[name] = {"runs-on": "${{ matrix.runner }}", "strategy": strategy, "needs": ["decide"],
                              "steps": [{"run": "xcrun notarytool submit"}]}
                self.assertEqual(unpicked_signing_mac_jobs(jobs), {name})

    def test_a_named_matrix_mac_job_stays_green(self) -> None:
        from unittest import mock
        jobs = {**WORKFLOW["jobs"]}
        jobs["matrix-notarize-fixture-nightly"] = {
            "runs-on": "${{ matrix.runner }}", "strategy": {"matrix": {"runner": ["macos-26"]}}, "needs": ["decide"],
            "steps": [{"run": "xcrun notarytool submit"}]}
        with mock.patch.dict(SIGNING_MATERIAL_UNPICKED, {"matrix-notarize-fixture-nightly": "fixture"}):
            self.assertEqual(unpicked_signing_mac_jobs(jobs), set())

    def test_a_new_signing_job_is_checked_without_being_listed(self) -> None:
        """The class #36559 hit in backend.yml: a job split out with a secret that nobody lists."""
        import copy
        side_lane = ("${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || "
                     "needs.find-nightly-next-recovery.outputs.attempt == github.run_attempt && "
                     "needs.find-nightly-next-recovery.outputs.sign_owned " + RECOVERY_FALLBACK)
        blacksmith_pick = ("${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || "
                           "needs.find-nightly-next-recovery.outputs.sign_runner || 'glaeda-trusted-next-signing' }}")
        recovery = ("${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || "
                    "needs.find-nightly-next-recovery.outputs.sign_runner " + RECOVERY_FALLBACK)
        for name, runs_on, needs, steps, secret in (
            # A signing secret on the shared side-lane chain: it must end on the signer's label alone.
            ("staple-fixture-nightly", side_lane, ["find-nightly-next-recovery"],
             [{"run": "codesign", "env": {"P": "${{ secrets.APPLE_CERTIFICATE_PASSWORD }}"}}], True),
            # The same secret read by bracket, with no `secrets.` in the job at all (Codex, #40754 review).
            ("staple-bracket-fixture-nightly", side_lane, ["find-nightly-next-recovery"],
             [{"run": "xcrun stapler staple", "env": {"P": "${{ secrets['APPLE_CERTIFICATE_PASSWORD'] }}"}}], True),
            # A secret-free verify that reads the picker's Blacksmith label.
            ("verify-fixture-nightly", blacksmith_pick, ["decide", "find-nightly-next-recovery"],
             [{"run": "true"}], False),
            ("verify-recovery-fixture-nightly", recovery, "find-nightly-next-recovery", [{"run": "true"}], False),
        ):
            with self.subTest(job=name):
                jobs = {**WORKFLOW["jobs"]}
                jobs[name] = {"runs-on": runs_on, "needs": needs, "steps": steps}
                self.assertIn(name, signing_jobs(jobs))
                self.assertEqual(name in secret_jobs(jobs), secret)
                self.assertEqual(set(owned_route_failures(jobs)), {name})

    def test_a_new_signing_job_on_the_signer_route_stays_green(self) -> None:
        """The positive half: a bracket-secret job a sign picker places, ending on the signer's label alone."""
        jobs = {**WORKFLOW["jobs"]}
        jobs["staple-signer-fixture-nightly"] = {
            "runs-on": ("${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || "
                        "needs.find-nightly-next-recovery.outputs.sign_owned " + SIGNING_FALLBACK),
            "needs": ["find-nightly-next-recovery"],
            "steps": [{"run": "xcrun stapler staple", "env": {"P": "${{ secrets['APPLE_CERTIFICATE_PASSWORD'] }}"}}]}
        self.assertIn("staple-signer-fixture-nightly", secret_jobs(jobs))
        self.assertEqual(owned_route_failures(jobs), {})
        self.assertEqual(unpicked_signing_mac_jobs(jobs), set())

    def test_no_other_macos_job_resolves_to_the_variable_alone(self) -> None:
        reads = {name for name, job in WORKFLOW["jobs"].items() if "vars.MACOS_RUNNER_26" in runs_on_text(job, name)}
        self.assertEqual(reads - set(SIGNING_JOBS) - BUILD_JOBS, set(),
                         "a new macOS job reads vars.MACOS_RUNNER_26 for its route: give it a picked label "
                         "(scripts/ci/nightly_sign_runner.py) or add it to BUILD_JOBS if it signs nothing")
        for name in BUILD_JOBS & reads:
            with self.subTest(job=name):
                self.assertNotIn("environment", (workflow_jobs.resolve(WORKFLOW["jobs"][name]).environment or {}).get("name") or "")



class DerivedFromTheWorkflow(unittest.TestCase):
    """The workflow guards read their job lists from nightly.yml: a compliant new job needs no test edit, and a job
    that breaks the rule still fails."""

    @staticmethod
    def keyed_fixture(**changes) -> dict:
        import copy
        source = WORKFLOW["jobs"]["resolve-nightly-cmux-tui-client"]["steps"]
        mint = copy.deepcopy(next(step for step in source if step.get("id") == "choose-read-token-mint"))
        mint["id"] = "fixture-token-mint"
        for key, value in changes.items():
            if value is None:
                mint.pop(key, None)
            else:
                mint[key] = value
        return {"runs-on": "ubuntu-24.04", "permissions": {"contents": "read"},
                "steps": [mint, {"run": "./choose.sh", "env": {"T": "${{ steps.fixture-token-mint.outputs.token }}"}}]}

    @staticmethod
    def with_job(name: str, job: dict) -> dict:
        return {**WORKFLOW["jobs"], name: job}

    def test_a_new_read_only_routing_mint_needs_no_test_edit(self) -> None:
        self.assertEqual(routing_key_failures(self.with_job("choose-fixture-nightly", self.keyed_fixture())), {})

    def test_a_routing_key_read_that_breaks_the_rule_fails(self) -> None:
        import copy
        base = self.keyed_fixture()
        mint = base["steps"][0]
        unscoped = {k: v for k, v in mint["with"].items() if not k.startswith("permission-")}
        leaked = copy.deepcopy(base)
        leaked["steps"][1]["env"]["K"] = "${{ secrets.GLAEDA_ROUTE_APP_KEY }}"
        job_env = copy.deepcopy(base)
        job_env["env"] = {"K": "${{ secrets['GLAEDA_ROUTE_APP_KEY'] }}"}
        for label, job in (("write scope", self.keyed_fixture(**{"with": {**unscoped, "permission-contents": "write"}})),
                           ("the App's whole scope", self.keyed_fixture(**{"with": unscoped})),
                           ("a mint that can fail the job", self.keyed_fixture(**{"continue-on-error": None})),
                           ("an unbounded mint", self.keyed_fixture(**{"timeout-minutes": 30})),
                           ("the key in a run step", leaked),
                           ("the key in the job env", job_env)):
            with self.subTest(case=label):
                self.assertEqual(set(routing_key_failures(self.with_job("choose-fixture-nightly", job))),
                                 {"choose-fixture-nightly"})

    def test_a_new_signing_job_on_the_signer_label_needs_no_test_edit(self) -> None:
        job = {"runs-on": "${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || 'glaeda-trusted-next-signing' }}",
               "needs": ["decide"],
               "steps": [{"run": "codesign --sign x y", "env": {"P": "${{ secrets.APPLE_CERTIFICATE_PASSWORD }}"}}]}
        self.assertEqual(unpicked_signing_mac_jobs(self.with_job("sign-fixture-nightly", job)), set())

    def test_a_new_signing_job_off_the_signer_label_fails(self) -> None:
        steps = [{"run": "codesign --sign x y", "env": {"P": "${{ secrets.APPLE_CERTIFICATE_PASSWORD }}"}}]
        for label, runs_on in (
                ("the nightly slot", "${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || 'mac-nightly' }}"),
                ("a Blacksmith variable ending on the signer",
                 "${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || vars.MACOS_RUNNER_26 || "
                 "'glaeda-trusted-next-signing' }}"),
                ("a variable ending on the signer",
                 "${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || vars.CI_NIGHTLY_SIGN_RUNNER || "
                 "'glaeda-trusted-next-signing' }}")):
            with self.subTest(case=label):
                jobs = self.with_job("sign-fixture-nightly", {"runs-on": runs_on, "needs": ["decide"], "steps": steps})
                self.assertEqual(unpicked_signing_mac_jobs(jobs), {"sign-fixture-nightly"})


class SnapshotReadToken(unittest.TestCase):
    """The two nightly pickers read the pool snapshot with the routing App's own budget.

    Run 41051244674 (2026-10-30, pick-nightly-sign-runner): with SNAPSHOT_TOKEN set to GITHUB_TOKEN,
    every snapshot read got "HTTP 403 X-RateLimit-Remaining=0 ... API rate limit exceeded for
    installation", the repo-wide GITHUB_TOKEN budget. The sign pick fell to "placement unverified",
    signing_runner.py offered no owned Mac, and signing queued behind PR overflow on Blacksmith. The
    pickers already mint GLAEDA_ROUTE_APP_KEY in ci-routing-agent, so each also mints an actions: read
    token from it, as cmux-next.yml's macos-placement does, and falls back to GITHUB_TOKEN.
    """

    PICKERS = ("pick-nightly-build-runner",)
    READ = "${{ steps.snapshot-read-token.outputs.token || github.token }}"
    KEY = "GLAEDA_ROUTE_APP_KEY"
    # The jobs that read the routing App key are read from nightly.yml (routing_key_failures), not listed: today
    # decide, pick-nightly-build-runner, route-visual-gate-nightly, build-nightly-app, find-nightly-next-recovery,
    # pick-nightly-next-signer and resolve-nightly-cmux-tui-client (#78248). Each reads it only into a read-scoped,
    # continue-on-error, one-minute App token mint; a reader that asks more fails the day it is added.

    def test_each_snapshot_read_uses_the_read_token_with_the_github_token_fallback(self) -> None:
        for name in self.PICKERS:
            job = WORKFLOW["jobs"][name]
            steps = job["steps"]
            ids = [step.get("id") for step in steps]
            readers = [index for index, step in enumerate(steps) if "SNAPSHOT_TOKEN" in (step.get("env") or {})]
            with self.subTest(job=name):
                self.assertTrue(readers)
                mint_at = ids.index("snapshot-read-token")
                self.assertLess(mint_at, min(readers))
                for index in readers:
                    self.assertEqual(steps[index]["env"]["SNAPSHOT_TOKEN"], self.READ, steps[index].get("name"))

    def test_the_read_mint_asks_only_actions_read_of_the_routing_app(self) -> None:
        for name in self.PICKERS:
            job = WORKFLOW["jobs"][name]
            # A CI pool token goes first (#69728): the routing App mints only when the pool has none, and the
            # snapshot-read-token step hands on whichever came.
            steps = {step.get("id"): step for step in job["steps"]}
            pool, mint, read = (steps[f"snapshot-read-token{part}"] for part in ("-pool", "-mint", ""))
            route = steps["route-token"]
            with self.subTest(job=name):
                self.assertEqual(read["env"], {"POOL": "${{ steps.snapshot-read-token-pool.outputs.token }}",
                                               "MINT": "${{ steps.snapshot-read-token-mint.outputs.token }}"})
                self.assertEqual(pool["if"], route["if"])
                self.assertEqual(read["if"], route["if"])
                self.assertTrue(pool["continue-on-error"])
                self.assertEqual(mint["uses"], route["uses"])
                self.assertTrue(mint["uses"].startswith("actions/create-github-app-token@"))
                self.assertEqual(mint["with"]["app-id"], "${{ vars.GLAEDA_ROUTE_APP_ID }}")
                self.assertEqual(mint["with"]["private-key"], "${{ secrets.GLAEDA_ROUTE_APP_KEY }}")
                self.assertEqual({key: value for key, value in mint["with"].items() if key.startswith("permission-")},
                                 {"permission-actions": "read"})
                # A failed mint never blocks the pick: the reads fall back to GITHUB_TOKEN.
                self.assertTrue(mint["continue-on-error"])
                self.assertEqual(int(mint["timeout-minutes"]), 1)
                # Minted only where the routing token already is (nightly-next push and dispatch).
                self.assertEqual(mint["if"],
                                 f"${{{{ ({route['if']}) && steps.snapshot-read-token-pool.outputs.token == '' }}}}")
                # No widening: the job keeps actions: read and contents: read, in the routing environment.
                self.assertEqual(job["permissions"], {"actions": "read", "contents": "read"})
                self.assertEqual(workflow_jobs.resolve(job).environment, {"name": "ci-routing-agent", "deployment": False})
                budget = sum(int(step.get("timeout-minutes", 0)) for step in job["steps"])
                self.assertGreaterEqual(job_limit(job), budget)

    def test_the_build_commit_choice_mints_only_contents_read(self) -> None:
        job = WORKFLOW["jobs"]["resolve-nightly-cmux-tui-client"]
        steps = {step.get("id"): step for step in job["steps"]}
        mint = steps["choose-read-token-mint"]
        self.assertEqual(mint["with"]["private-key"], "${{ secrets.GLAEDA_ROUTE_APP_KEY }}")
        self.assertEqual({key: value for key, value in mint["with"].items() if key.startswith("permission-")},
                         {"permission-contents": "read"})
        # A failed mint never blocks the choice, and only the mint step reads the key.
        self.assertTrue(mint["continue-on-error"])
        self.assertEqual(int(mint["timeout-minutes"]), 1)
        self.assertEqual([step.get("id") for step in job["steps"] if workflow_jobs.reads_secret({"steps": [step]}, self.KEY)],
                         ["choose-read-token-mint"])
        self.assertEqual(job["permissions"], {"actions": "read", "contents": "read"})

    def test_no_job_reads_the_routing_app_key_past_a_read_only_mint(self) -> None:
        keyed = {name for name, job in WORKFLOW["jobs"].items() if workflow_jobs.reads_secret(job, self.KEY)}
        self.assertLessEqual(ROUTING_KEY_ANCHORS, keyed)
        self.assertEqual(routing_key_failures(WORKFLOW["jobs"]), {})


if __name__ == "__main__":
    unittest.main()
