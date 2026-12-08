#!/usr/bin/env python3
"""A job queued on a one-job owned Linux label spills to Namespace on its re-run (scripts/ci/owned_linux_spill.py).

Leo, 2026-12-08: "ok and why aren't they just falling back to namespace/blacksmith?"

The detector for the class: every one-job owned Linux label (cmux-gcp-*-jit-x64, cmux-need-*, by pattern, so the next
such label is covered) in a runs-on of a pull request workflow names it on attempt 1 only, release-secret jobs aside;
and the
backlog pass (hosted_light_rescue.py) moves a job queued there OWNED_LINUX_STALL with its run cancelled and re-run.
"""

from __future__ import annotations

import datetime as dt
import re
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / "scripts" / "ci"), str(ROOT / "tests")]
import hosted_light_rescue as rescue  # noqa: E402
import owned_linux_spill as spill  # noqa: E402
import test_ci_secret_jobs_secret_jit as secret_jit  # noqa: E402

WORKFLOWS = ROOT / ".github" / "workflows"
FORK = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
NOW = dt.datetime(2026, 12, 8, 3, 30, tzinfo=dt.timezone.utc)


def iso(moment: dt.datetime) -> str:
    return moment.strftime("%Y-%m-%dT%H:%M:%SZ")


def job(name: str, label: str, waited_min: float, *, status: str = "queued") -> dict:
    return {"name": name, "status": status, "labels": [label], "runner_id": 0, "runner_name": "",
            "created_at": iso(NOW - dt.timedelta(minutes=waited_min))}


class LabelClass(unittest.TestCase):
    def test_the_one_job_class_is_a_pattern(self) -> None:
        for label in ("cmux-gcp-secret-jit-x64", "cmux-gcp-gate-jit-x64", "cmux-gcp-pr-control-jit-x64",
                      "cmux-gcp-nightly-jit-x64", "cmux-need-gate", "cmux-need-secret", "cmux-need-gate-queue",
                      "cmux-need-secret-nightly", "cmux-gcp-brand-new-role-jit-x64", "cmux-need-brand-new-role"):
            self.assertTrue(spill.one_job(label), label)

    def test_sized_and_other_labels_are_not_in_it(self) -> None:
        for label in ("cmux-gcp-highmem-jit-x64", "cmux-need-xl", "cmux-need-l", "cmux-need-build-l",
                      "cmux-need-build-highmem", "cmux-need-quiet-m", "cmux-fleet-linux-x64", "cmux-linux",
                      "cmux-linux-4vcpu", "cmux-gcp-nightly-x64", "blacksmith-4vcpu-ubuntu-2404", "ubuntu-24.04",
                      "nscloud-ubuntu-24.04-amd64-4x16", "glaeda-linux-arm64", ""):
            self.assertFalse(spill.one_job(label), label)

    def test_deploy_and_release_credentials_keep_the_owned_label(self) -> None:
        self.assertTrue(spill.keeps_owned({"environment": "cmux-next-production"}))
        self.assertTrue(spill.keeps_owned({"steps": [{"env": {"U": "${{ secrets.CMUX_NEXT_PG_MIGRATOR_URL }}"}}]}))
        self.assertTrue(spill.keeps_owned({"steps": [{"env": {"K": "${{ secrets.CMUX_RELEASE_APP_KEY }}"}}]}))
        self.assertFalse(spill.keeps_owned({"environment": "ci-routing-agent",
                                            "steps": [{"env": {"K": "${{ secrets.CMUX_BOT_APP_KEY }}"}}]}))

    def test_the_spill_is_a_namespace_label_no_owned_runner_registers(self) -> None:
        # cmuxterm-hq runner_pool.py POOL_LABELS registers every blacksmith-*vcpu-ubuntu-2404 label on reused VMs;
        # no owned runner registers an nscloud-* label, so a secret job's re-run there gets a fresh VM.
        self.assertRegex(spill.SPILL, spill.NAMESPACE_LABEL)
        self.assertNotIn("blacksmith", spill.SPILL)


class Rung(unittest.TestCase):
    def test_a_tail_label_is_written_bare_so_it_still_leads_with_its_jit_label(self) -> None:
        before = FORK + "'cmux-gcp-secret-jit-x64' }}"
        after = spill.rewrite_runs_on(before)
        self.assertEqual(after, FORK + "github.run_attempt == 1 && 'cmux-gcp-secret-jit-x64' || "
                                       "'nscloud-ubuntu-24.04-amd64-4x16' }}")
        self.assertTrue(secret_jit.leads_with_jit(after))
        self.assertTrue(spill.spills_on_rerun(after, "cmux-gcp-secret-jit-x64"))
        self.assertEqual(spill.rewrite_runs_on(after), after, "the rewrite is idempotent")

    def test_an_inner_label_is_parenthesized(self) -> None:
        before = FORK + "github.event_name == 'workflow_dispatch' && 'cmux-need-gate' || 'cmux-linux' }}"
        after = spill.rewrite_runs_on(before)
        self.assertIn("&& (github.run_attempt == 1 && cmux-need-gate' || 'nscloud-ubuntu-24.04-amd64-4x16') ||".replace("&& cmux", "&& 'cmux"),
                      after)
        self.assertTrue(spill.spills_on_rerun(after, "cmux-need-gate"))

    def test_a_label_named_twice_spills_only_when_both_are_guarded(self) -> None:
        half = FORK + "github.ref == 'refs/heads/main' && 'cmux-gcp-gate-jit-x64' || " \
                      "github.run_attempt == 1 && 'cmux-gcp-gate-jit-x64' || 'nscloud-ubuntu-24.04-amd64-4x16' }}"
        self.assertFalse(spill.spills_on_rerun(half, "cmux-gcp-gate-jit-x64"))
        self.assertEqual(spill.unguarded(half), ["cmux-gcp-gate-jit-x64"])
        self.assertTrue(spill.spills_on_rerun(spill.rewrite_runs_on(half), "cmux-gcp-gate-jit-x64"))

    def test_a_blacksmith_spill_is_not_a_spill(self) -> None:
        runs_on = FORK + "github.run_attempt == 1 && 'cmux-need-gate' || 'blacksmith-4vcpu-ubuntu-2404' }}"
        self.assertFalse(spill.spills_on_rerun(runs_on, "cmux-need-gate"))


# The backlog pass re-runs pull request runs only (hosted_light_rescue.BACKLOG_EVENTS), so the rung is required where
# that re-run happens; a schedule or dispatch run is never re-run by it.
RESCUED_EVENTS = frozenset(rescue.BACKLOG_EVENTS)


def runs_on_lines():
    """(file, job id, runs-on) for every single-line runs-on expression of a workflow the backlog pass re-runs."""
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        document = yaml.safe_load(path.read_text())
        if not isinstance(document, dict):
            continue
        on = document.get("on", document.get(True)) or {}
        events = set(on) if isinstance(on, (dict, list)) else {on}
        if not events & RESCUED_EVENTS:
            continue
        for job_id, body in (document.get("jobs") or {}).items():
            runs_on = body.get("runs-on") if isinstance(body, dict) else None
            if isinstance(runs_on, str):
                yield path.name, job_id, runs_on


def kept_owned() -> set[tuple[str, str]]:
    """Release and signing jobs (test_ci_secret_jobs_secret_jit), and every job owned_linux_spill.keeps_owned()."""
    kept = {(name, job_id) for name, job_id, _ in secret_jit.release_linux_jobs()}
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        document = yaml.safe_load(path.read_text())
        for job_id, body in ((document or {}).get("jobs") or {}).items() if isinstance(document, dict) else ():
            if isinstance(body, dict) and spill.keeps_owned(body):
                kept.add((path.name, job_id))
    return kept


# Workflows that keep their one-job label on every attempt, each with its reason. The test fails when one is no longer
# needed.
EXCEPTIONS = {
    "cla.yml": "scripts/ci/validate-cla-policy.rb pins cla.yml's SHA-256 and its CLAAssistant runs-on; a change is a "
               "reviewed pin of its own",
    "cla-policy-guard.yml": "parses attacker-controlled YAML with a trusted token; validate-cla-policy.rb and "
                            "test_ci_self_hosted_guard.sh check_cla_guard_runner hold its exact runner allowlist",
    "web-complexity-trusted.yml": "a trusted policy file: the complexity gate refuses a pull request that changes it; "
                                  "its rung lands as a separate reviewed update",
}


class Detector(unittest.TestCase):
    def test_every_one_job_owned_linux_label_spills_on_a_re_run(self) -> None:
        release = kept_owned()
        offenders = [f"{name} {job_id}: {spill.unguarded(runs_on)}" for name, job_id, runs_on in runs_on_lines()
                     if spill.unguarded(runs_on) and (name, job_id) not in release and name not in EXCEPTIONS]
        self.assertEqual(offenders, [], "write each one-job owned Linux label as owned_linux_spill.rung(LABEL) "
                                        "(python3 -c 'import owned_linux_spill as s; print(s.rewrite_runs_on(...))')")

    def test_the_exceptions_are_still_needed(self) -> None:
        unguarded = {name for name, _, runs_on in runs_on_lines() if spill.unguarded(runs_on)}
        self.assertEqual(sorted(set(EXCEPTIONS) - unguarded), [])

    def test_release_and_deploy_jobs_keep_their_owned_label_on_every_attempt(self) -> None:
        release = kept_owned()
        spilled = [f"{name} {job_id}" for name, job_id, runs_on in runs_on_lines()
                   if (name, job_id) in release and spill.NAMESPACE_LABEL.search(runs_on)]
        self.assertEqual(spilled, [])


SIZE_CLASSES = ROOT / ".github" / "job-size-classes.json"


class SizeClass(unittest.TestCase):
    def test_the_spill_is_the_namespace_shape_of_the_class(self) -> None:
        self.assertEqual(spill.spill_for("s"), "nscloud-ubuntu-24.04-amd64-2x4")
        self.assertEqual(spill.spill_for("m"), spill.SPILL)
        self.assertEqual(spill.spill_for(None), spill.SPILL)
        self.assertEqual(spill.spill_for("xl"), spill.SPILL)
        for label in spill.NAMESPACE_SHAPE.values():
            self.assertRegex(label, spill.NAMESPACE_LABEL)

    def test_each_rung_spills_to_its_jobs_measured_class(self) -> None:
        if not SIZE_CLASSES.exists():
            self.skipTest("job-size-classes.json lands with cmux#77053")
        import json
        measured = json.loads(SIZE_CLASSES.read_text())["jobs"]
        wrong = []
        for path in sorted(WORKFLOWS.glob("*.y*ml")):
            for job_id, body in ((yaml.safe_load(path.read_text()) or {}).get("jobs") or {}).items():
                runs_on = str(body.get("runs-on", ""))
                shapes = set(re.findall(r"run_attempt == 1 && '(?:" + spill.ONE_JOB_LABEL.pattern + r")' \|\| '("
                                        + spill.NAMESPACE_LABEL.pattern + r")'", runs_on))
                row = (measured.get(f".github/workflows/{path.name}|{body.get('name', job_id)}")
                       or measured.get(f".github/workflows/{path.name}|{job_id}"))
                want = spill.spill_for(row and row.get("class"))
                if shapes and shapes != {want}:
                    wrong.append(f"{path.name} {job_id}: {sorted(shapes)} != {want}")
        self.assertEqual(wrong, [])


class BacklogPass(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        (self.dir / "gate.yml").write_text(
            "jobs:\n  gate:\n    name: gate\n    runs-on: " + FORK
            + "github.run_attempt == 1 && 'cmux-gcp-gate-jit-x64' || 'nscloud-ubuntu-24.04-amd64-4x16' }}\n"
            "  old:\n    name: old\n    runs-on: " + FORK + "'cmux-gcp-gate-jit-x64' }}\n")
        self.changed = NOW - dt.timedelta(hours=1)
        self.routes = rescue.RerunRoutes({"main": self.dir}, None, spill_since=lambda base, wf: self.changed)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def run_of(self, created: dt.datetime) -> dict:
        return {"id": 1, "event": "pull_request_target", "run_attempt": 1, "status": "in_progress",
                "created_at": iso(created), "path": ".github/workflows/gate.yml",
                "pull_requests": [{"number": 7, "base": {"ref": "main"}}]}

    def test_ten_minutes_alone_on_the_label_is_stalled(self) -> None:
        self.assertTrue(rescue.backlog_stalled(job("gate", "cmux-gcp-gate-jit-x64", 10), NOW))
        self.assertFalse(rescue.backlog_stalled(job("gate", "cmux-gcp-gate-jit-x64", 9), NOW))
        self.assertTrue(rescue.backlog_stalled(job("gate", "cmux-need-gate", 12), NOW))
        self.assertFalse(rescue.backlog_stalled(job("gate", "cmux-need-gate", 40, status="in_progress"), NOW))
        self.assertFalse(rescue.backlog_stalled(job("big", "cmux-need-xl", 40), NOW))

    def test_a_run_created_after_the_rung_moves(self) -> None:
        spills = self.routes.spills_for_run(self.run_of(NOW - dt.timedelta(minutes=20)))
        stuck = [job("gate", "cmux-gcp-gate-jit-x64", 15)]
        self.assertTrue(spills(stuck[0]))
        self.assertEqual(rescue.backlog_rerun_moves(stuck, "gate.yml", spills), "")

    def test_a_run_created_before_the_rung_stays_its_re_run_reuses_its_commit(self) -> None:
        spills = self.routes.spills_for_run(self.run_of(self.changed - dt.timedelta(minutes=1)))
        stuck = [job("gate", "cmux-gcp-gate-jit-x64", 90)]
        self.assertEqual(rescue.backlog_rerun_moves(stuck, "gate.yml", spills), "cmux-gcp-gate-jit-x64")

    def test_a_job_without_the_rung_stays(self) -> None:
        spills = self.routes.spills_for_run(self.run_of(NOW - dt.timedelta(minutes=20)))
        stuck = [job("old", "cmux-gcp-gate-jit-x64", 15)]
        self.assertFalse(spills(stuck[0]))
        self.assertEqual(rescue.backlog_rerun_moves(stuck, "gate.yml", spills), "cmux-gcp-gate-jit-x64")

    def test_an_unread_change_date_never_moves(self) -> None:
        routes = rescue.RerunRoutes({"main": self.dir}, None, spill_since=lambda base, wf: None)
        spills = routes.spills_for_run(self.run_of(NOW - dt.timedelta(minutes=20)))
        self.assertFalse(spills(job("gate", "cmux-gcp-gate-jit-x64", 15)))

    def test_the_legacy_moved_label_keeps_its_workflow_exception(self) -> None:
        stuck = [job("hop", "cmux-gcp-pr-control-jit-x64", 40)]
        self.assertEqual(rescue.backlog_rerun_moves(stuck, "cmux-next.yml"), "")
        self.assertEqual(rescue.backlog_rerun_moves(stuck, "other.yml"), "cmux-gcp-pr-control-jit-x64")

    def test_last_change_reader_reads_once_per_file(self) -> None:
        calls = []

        class Client:
            def request(self, method, path):
                calls.append(path)
                return [{"commit": {"committer": {"date": "2026-12-08T02:00:00Z"}}}]
        since = rescue.last_change_reader(Client())
        self.assertEqual(since("main", "gate.yml"), dt.datetime(2026, 12, 8, 2, tzinfo=dt.timezone.utc))
        since("main", "gate.yml")
        self.assertEqual(len(calls), 1)
        self.assertIn("path=.github%2Fworkflows%2Fgate.yml", calls[0])


if __name__ == "__main__":
    unittest.main()
