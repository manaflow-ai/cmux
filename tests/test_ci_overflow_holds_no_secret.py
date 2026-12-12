#!/usr/bin/env python3
"""A job that can overflow off our runners holds no secret; a secret-free job on the pr-control or gate label can overflow.

Leo, 2026-12-06, with the owned Linux and pr-control pools full and jobs queued for hours: "If things are in the
queue/waiting, why is it not overflowing?" The overflow switch (repository variable CI_OVERFLOW_LINUX) was on, but jobs
naming a literal cmux-need-* label never read it.

The CI owner's call: "ephemeral-required: untrusted input" is met by the overflow label (a fresh VM per job), so a job
that holds no secret may overflow; a job that holds one stays on our runners until its owner decides.

Two rules, one class each:

1. NO_SECRET_ON_OVERFLOW: a job whose runs-on reads CI_OVERFLOW_LINUX holds no secret. Held means any of: a
   `secrets.X` read other than GITHUB_TOKEN, `secrets: inherit`, an App token mint (actions/create-github-app-token),
   or a write-scoped token (a `write` permission, `write-all`, `id-token: write`) on the job or, when the job sets
   none, on the workflow. The Namespace switch CI_GATE_LINUX counts as overflow too.
2. SECRET_FREE_JOBS_OVERFLOW: a job on cmux-need-gate-control, cmux-need-gate or cmux-lane-host-linux that holds no secret
   reads CI_OVERFLOW_LINUX or CI_GATE_LINUX (the lane-host attempt-routed re-run), so a full pool never strands it.
"""
from __future__ import annotations

import json
import re
import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
from owned_linux_spill import KEEP_ENVIRONMENT, KEEP_SECRET  # noqa: E402
WORKFLOWS = ROOT / ".github" / "workflows"
OVERFLOW_VAR = "vars.CI_OVERFLOW_LINUX"
GATE_VAR = "vars.CI_GATE_LINUX"  # the Namespace switch: hosted too


# A runs-on naming an overflow provider's label outright is overflow too, not only one reading a switch: cmux#78659 put
# backend.yml's credentialed deploy job on the literal 'nscloud-ubuntu-24.04-amd64-8x32' and no rule here saw it.
OVERFLOW_VARS = re.compile(r"vars\.CI_(?:OVERFLOW|GATE)_[A-Z0-9_]+")
OVERFLOW_LITERAL = re.compile(r"(?<![\w.-])(?:nscloud-[\w.-]+|namespace-profile-[\w.-]+|blacksmith-[\w.-]+)")


def _overflows(runs_on: str) -> bool:
    return bool(OVERFLOW_VAR in runs_on or GATE_VAR in runs_on or OVERFLOW_VARS.search(runs_on)
                or OVERFLOW_LITERAL.search(runs_on))


FROZEN_LABEL = re.compile(r"^\s*runs-on:\s*(?P<value>.*?)\s+#\s*frozen-label\b")


# The one overflow a frozen label keeps: base's attempt-routed re-run spill of a light secret job, first attempt on
# owned cmux-need-secret, a re-run on Namespace (cmux#80167, #80171; Leo, 2026-12-08: "I think it's fine to go to
# blacksmith or namespace at the least"). Any other switch or provider label on a frozen line is still refused.
RERUN_SPILL = re.compile(r"github\.run_attempt == 1 && 'cmux-need-secret' \|\| 'nscloud-[\w.-]+'")


def frozen_on_overflow(text: str) -> list[int]:
    """Line numbers of a `# frozen-label` runs-on that names an overflow switch or provider: frozen means owned."""
    return [n for n, line in enumerate(text.splitlines(), 1)
            if (m := FROZEN_LABEL.match(line)) and _overflows(RERUN_SPILL.sub("", m.group("value")))]
# cmux-lane-host-linux too: the owned control-job label, which had no fallback, so its jobs waited while every owned
# host was full (2026-12-09); it leaves on a re-run through CI_GATE_LINUX (attempt-routed, cmux#78052).
OVERFLOW_LABELS = ("cmux-need-gate-control", "cmux-need-gate", "cmux-lane-host-linux")
SECRET_READ = re.compile(r"secrets\.(?!GITHUB_TOKEN\b)[A-Za-z_][A-Za-z0-9_]*")
APP_TOKEN_MINT = "actions/create-github-app-token"
# Jobs that hold a secret on an overflow runs-on until their owner moves them. Empty: the CI owner decided
# (2026-12-07) that every secret holder runs owned-only. Only shrinks; nothing joins.
AWAITING_OWNER: frozenset = frozenset()

# Leo, 2026-12-08, on the gate jobs that hold CI test and gate secrets (the App key, the CI pool tokens, a statuses or
# id-token write): "I think it's fine to go to blacksmith or namespace at the least". So a CI secret may ride the
# overflow and gate switches, whose values are Blacksmith or Namespace labels, and every runner label its runs-on names
# is ours (cmux-*, glaeda-*, mac-*), Blacksmith's, Namespace's or GitHub-hosted: any other third-party runner is refused. Release,
# signing, deploy and production credentials (owned_linux_spill.KEEP_SECRET, KEEP_ENVIRONMENT) still never overflow.
ALLOWED_RUNNER = re.compile(r"(?:cmux|glaeda|mac)-[\w.-]+|blacksmith-\d+vcpu-(?:ubuntu|macos)-[\w.-]+"
                            r"|nscloud-[\w.-]+|namespace-profile-[\w.-]+|(?:ubuntu|macos|windows)-[\w.-]+")
RUNNER_LITERAL = re.compile(r"(?:&&|\|\||\$\{\{)\s*'([^']+)'")
# The per-job label map (cmux#79936): `fromJSON(vars.CI_LINUX_SPLIT || '{}')['workflow/job']`. A repository variable
# picks the label, so nothing in this tree bounds where it sends a job. A job that holds a secret does not read it
# (decided 2026-12-11 on cmux#80591: the split exists for queue relief of secret-free jobs; a secret holder keeps
# its own runs-on). Its `'{}'` default is no runner label.
LINUX_SPLIT = re.compile(r"fromJSON\(\s*vars\.CI_LINUX_SPLIT\s*\|\|\s*'\{\}'\s*\)\[[^\]]*\]")
# The per-job split read (cmux#79936), `fromJSON(vars.CI_LINUX_SPLIT || '{}')['wf/job']`: its `'{}'` is the JSON
# fromJSON parses when the variable is unset, never a runner label. Only that exact default is passed over; any
# other literal in the expression, a fromJSON label list among them, is still judged.
JSON_DEFAULT = re.compile(r"fromJSON\(\s*vars\.[A-Za-z_][A-Za-z0-9_]*\s*\|\|\s*'\{\}'\s*\)")


def _write_scoped(permissions) -> bool:
    if isinstance(permissions, str):
        return permissions == "write-all"
    if isinstance(permissions, dict):
        return any(value == "write" for value in permissions.values())
    return False


def secret_held(workflow: dict, job: dict) -> str | None:
    """Name what the job holds, or None when it holds no secret."""
    text = json.dumps(job)
    if found := SECRET_READ.search(text):
        return found.group(0)
    if job.get("secrets") == "inherit":
        return "secrets: inherit"
    if APP_TOKEN_MINT in text:
        return "an App token mint"
    permissions = job["permissions"] if "permissions" in job else workflow.get("permissions")
    if _write_scoped(permissions):
        return f"a write-scoped token ({permissions})"
    return None


def kept_secret(workflow: dict, job: dict) -> str | None:
    """A release, signing, deploy or production credential the job holds: it stays on our runners on every route."""
    text = json.dumps(job)
    if found := KEEP_SECRET.search(text):
        return found.group(0)
    environment = job.get("environment")
    name = environment.get("name") if isinstance(environment, dict) else environment
    if isinstance(name, str) and KEEP_ENVIRONMENT.search(name):
        return f"environment {name}"
    return None


def foreign_runners(runs_on: str) -> list[str]:
    """Runner labels in `runs-on` that are none of ours, Blacksmith's, Namespace's or GitHub-hosted."""
    runs_on = JSON_DEFAULT.sub("fromJSON(vars.X)", runs_on)
    return sorted({label for label in RUNNER_LITERAL.findall(runs_on) if not ALLOWED_RUNNER.fullmatch(label)})


# A pull_request_target job is never a secret-free gate job, whatever its steps read: the event gives it the base
# repository's secrets context and a write-capable token while an outsider's pull request starts it. So rule 2 never
# asks it to overflow. It stays pinned to its one-job label, as tests/test_ci_fork_runner_routing.py requires of a
# required gate (the coordinators' call, 2026-12-10, on backend-migrations.yml plan: "If plan's wait time hurts, the
# fix is more cmux-need-gate capacity, not spilling"). Rule 1 still applies to it unchanged.
PULL_REQUEST_TARGET = re.compile(r"(?<![\w-])pull_request_target(?![\w-])")


def outsider_target(workflow: dict) -> bool:
    """The workflow runs on pull_request_target: its jobs hold the base secrets context and a write-capable token."""
    on = workflow.get("on", workflow.get(True))
    return bool(PULL_REQUEST_TARGET.search(json.dumps(on)))


def jobs() -> list[tuple[str, str, str, str | None]]:
    """(workflow, job, runs-on, what it holds) for every job with a string runs-on."""
    found = []
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        workflow = yaml.safe_load(path.read_text(encoding="utf-8")) or {}
        for name, job in (workflow.get("jobs") or {}).items():
            runs_on = job.get("runs-on") if isinstance(job, dict) else None
            if isinstance(runs_on, str):
                found.append((path.name, name, runs_on, secret_held(workflow, job)))
    return found


def secret_free_gate_candidates() -> list[tuple[str, str, str]]:
    """(workflow, job, runs-on) for every job rule 2 asks to overflow: secret-free, not started by pull_request_target."""
    found = []
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        workflow = yaml.safe_load(path.read_text(encoding="utf-8")) or {}
        if outsider_target(workflow):
            continue
        for name, job in (workflow.get("jobs") or {}).items():
            runs_on = job.get("runs-on") if isinstance(job, dict) else None
            if isinstance(runs_on, str) and secret_held(workflow, job) is None:
                found.append((path.name, name, runs_on))
    return found


class OverflowHoldsNoSecretTests(unittest.TestCase):
    def test_scan_is_not_vacuous(self) -> None:
        overflowing = [job for job in jobs() if OVERFLOW_VAR in job[2]]
        self.assertGreater(len(overflowing), 10)
        self.assertTrue(any(held for *_, held in jobs()), "the secret detector finds nothing anywhere")

    def test_no_release_secret_on_an_overflow_runs_on(self) -> None:
        bad = []
        for path in sorted(WORKFLOWS.glob("*.y*ml")):
            workflow = yaml.safe_load(path.read_text(encoding="utf-8")) or {}
            for name, job in (workflow.get("jobs") or {}).items():
                runs_on = job.get("runs-on") if isinstance(job, dict) else None
                if isinstance(runs_on, str) and _overflows(runs_on) and (kept := kept_secret(workflow, job)):
                    bad.append(f"{path.name}: {name} holds {kept}")
        self.assertEqual(bad, [], "a job that can overflow off our runners holds a release, signing or deploy "
                                  "credential; keep it on its owned label (drop the switch)")

    def test_a_frozen_label_job_names_no_overflow(self) -> None:
        bad = [f"{path.name}:{n}" for path in sorted(WORKFLOWS.glob("*.y*ml"))
               for n in frozen_on_overflow(path.read_text(encoding="utf-8"))]
        self.assertEqual(bad, [], "a `# frozen-label` (credentialed) runs-on names an overflow switch or a Namespace or "
                                  "Blacksmith label; credentialed jobs stay on owned runners")

    def test_a_literal_overflow_label_counts_as_overflow(self) -> None:
        literal = ("${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'nscloud-ubuntu-24.04-amd64-8x32' }}"
                   " # frozen-label: credentialed job")
        owned = "${{ fromJSON('[\"cmux-linux\",\"cmux-has-netem\"]') }}"
        self.assertTrue(_overflows(literal.split(" #")[0]))
        self.assertTrue(_overflows("${{ 'blacksmith-4vcpu-ubuntu-2404' }}"))
        self.assertTrue(_overflows("${{ vars.CI_OVERFLOW_LINUX_L || 'cmux-linux' }}"))
        self.assertFalse(_overflows(owned))
        self.assertEqual(frozen_on_overflow("    runs-on: " + literal + "\n"), [1])
        self.assertEqual(frozen_on_overflow("    runs-on: " + owned + " # frozen-label: credentialed job\n"), [])
        spill = ("${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || (github.run_attempt == 1 && "
                 "'cmux-need-secret' || 'nscloud-ubuntu-24.04-amd64-4x16') }}")
        self.assertEqual(frozen_on_overflow("    runs-on: " + spill + " # frozen-label: holds a secret\n"), [])
        self.assertEqual(frozen_on_overflow("    runs-on: " + spill.replace(") }}", ") || vars.CI_OVERFLOW_LINUX }}")
                                            + " # frozen-label: holds a secret\n"), [1])

    def test_a_secret_holder_names_no_other_third_party_runner(self) -> None:
        bad = [f"{wf}: {job} holds {held} and names {foreign_runners(runs_on)}" for wf, job, runs_on, held in jobs()
               if held and foreign_runners(runs_on)]
        self.assertEqual(bad, [], "a job holding a secret may run on our runners, Blacksmith, Namespace or GitHub-hosted "
                                  "only (Leo, 2026-12-08: \"I think it's fine to go to blacksmith or namespace at the "
                                  "least\")")

    def test_a_secret_holder_reads_no_linux_split(self) -> None:
        bad = [f"{wf}: {job} holds {held}" for wf, job, runs_on, held in jobs() if held and LINUX_SPLIT.search(runs_on)]
        self.assertEqual(bad, [], "a job holding a secret reads CI_LINUX_SPLIT, a variable that can name any label; "
                                  "drop the fromJSON(vars.CI_LINUX_SPLIT ...) clause from its runs-on")

    def test_the_linux_split_reader_matches_the_form(self) -> None:
        line = ("${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
                "fromJSON(vars.CI_LINUX_SPLIT || '{}')['wf/job'] || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}")
        self.assertTrue(LINUX_SPLIT.search(line))
        self.assertEqual(foreign_runners(line), [])
        self.assertEqual(foreign_runners(line.replace("'cmux-linux'", "'depot-ubuntu-24.04'")), ["depot-ubuntu-24.04"])
        self.assertTrue(any(LINUX_SPLIT.search(r) for _, _, r, _ in jobs()), "no job reads CI_LINUX_SPLIT: update this test")

    def test_the_awaiting_set_only_shrinks(self) -> None:
        still = {(wf, job) for wf, job, runs_on, held in jobs() if _overflows(runs_on) and held}
        self.assertEqual(sorted(AWAITING_OWNER - still), [], "these no longer hold a secret on an overflow runs-on: "
                                                             "drop them from AWAITING_OWNER")

    def test_secret_free_pr_control_and_gate_jobs_overflow(self) -> None:
        bad = [f"{wf}: {job}" for wf, job, runs_on in secret_free_gate_candidates()
               if any(label in runs_on for label in OVERFLOW_LABELS) and not _overflows(runs_on)]
        self.assertEqual(bad, [], "a secret-free job on a pr-control or gate label cannot overflow while the pool is "
                                  "full; put `vars.CI_OVERFLOW_LINUX ||` (or the lane-host attempt-routed re-run) before its owned label")

    def test_a_pull_request_target_workflow_is_never_secret_free(self) -> None:
        for on in ({"pull_request_target": {"branches": ["main"]}}, ["push", "pull_request_target"],
                   "pull_request_target"):
            self.assertTrue(outsider_target({"on": on}), on)
            self.assertTrue(outsider_target({True: on}), on)  # PyYAML reads a bare `on:` key as True
        for on in ({"pull_request": {}}, ["push", "workflow_dispatch"], "pull_request_target_x", None):
            self.assertFalse(outsider_target({"on": on}), on)
        names = {(wf, job) for wf, job, _ in secret_free_gate_candidates()}
        self.assertNotIn(("backend-migrations.yml", "plan"), names)
        self.assertTrue(names, "rule 2 sees no job at all")

    def test_the_lane_host_rule_sees_a_bare_lane_host_job(self) -> None:
        bare = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-lane-host-linux' }}"
        self.assertTrue(any(label in bare for label in OVERFLOW_LABELS) and OVERFLOW_VAR not in bare)
        routed = bare.replace("|| 'cmux-lane-host-linux'", "|| github.run_attempt > 1 && (vars.CI_GATE_LINUX || "
                              "fromJSON(vars.RUNNER_POOLS).linux_4) || 'cmux-lane-host-linux'")
        self.assertTrue(_overflows(routed))

    def test_the_runner_allowlist_sees_each_kind(self) -> None:
        self.assertEqual(foreign_runners("${{ vars.CI_GATE_LINUX || vars.CI_OVERFLOW_LINUX || github.run_attempt == 1 "
                                         "&& 'cmux-need-gate' || 'nscloud-ubuntu-24.04-amd64-2x4' }}"), [])
        self.assertEqual(foreign_runners("${{ github.event_name == 'push' && 'blacksmith-4vcpu-ubuntu-2404' || "
                                         "'ubuntu-24.04' }}"), [])
        self.assertEqual(foreign_runners("${{ github.run_attempt == 1 && 'cmux-need-gate' || 'depot-ubuntu-24.04' }}"),
                         ["depot-ubuntu-24.04"])
        split = ("${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
                 "fromJSON(vars.CI_LINUX_SPLIT || '{}')['cmux-next-batch/debounce'] || vars.CI_OVERFLOW_LINUX || "
                 "'cmux-linux' }}")
        self.assertEqual(foreign_runners(split), [])
        self.assertEqual(foreign_runners(split.replace("'cmux-linux'", "'depot-ubuntu-24.04'")), ["depot-ubuntu-24.04"])
        self.assertEqual(foreign_runners("${{ fromJSON(vars.X || '[\"depot-ubuntu-24.04\"]')[0] || 'cmux-linux' }}"),
                         ['["depot-ubuntu-24.04"]'])
        self.assertEqual(kept_secret({}, {"env": {"K": "${{ secrets.APPLE_SIGNING_P12 }}"}}), "secrets.APPLE_SIGNING_P12")
        self.assertEqual(kept_secret({}, {"environment": "production"}), "environment production")
        self.assertIsNone(kept_secret({}, {"env": {"K": "${{ secrets.CMUX_BOT_APP_KEY }}"}}))

    def test_detector_sees_each_kind(self) -> None:
        self.assertEqual(secret_held({}, {"env": {"K": "${{ secrets.CMUX_BOT_APP_KEY }}"}}), "secrets.CMUX_BOT_APP_KEY")
        self.assertIsNone(secret_held({}, {"env": {"T": "${{ secrets.GITHUB_TOKEN }}"}, "permissions": {"contents": "read"}}))
        self.assertEqual(secret_held({}, {"uses": "./x.yml", "secrets": "inherit"}), "secrets: inherit")
        self.assertEqual(secret_held({}, {"steps": [{"uses": "actions/create-github-app-token@abc"}]}), "an App token mint")
        self.assertIsNotNone(secret_held({"permissions": {"statuses": "write"}}, {}))
        self.assertIsNone(secret_held({"permissions": {"statuses": "write"}}, {"permissions": {"contents": "read"}}))
        self.assertIsNotNone(secret_held({}, {"permissions": "write-all"}))


if __name__ == "__main__":
    unittest.main()
