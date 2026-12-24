#!/usr/bin/env python3
"""A signing job runs on an owned Mac only with the whole Mac to itself and its keychain gone at the end.

Leo, 2026-10-28, on letting the release signing jobs run on our own Macs while
Blacksmith is starved: "ok. idk what the "risk" was before but like.. we can
just read the code and stuff." The order is Linux, then owned Macs, then
Blacksmith macOS last. On an owned Mac a signing job must:

1. reach it only through scripts/ci/signing_runner.py, the picker that offers a
   drained mini (no busy runner) and only while vars.CI_SIGN_OWNED is 1, and
   only on the attempt that ran the pick (`github.run_attempt == 1 && <owned
   pick> && fromJSON(...)`, or `needs.<picker>.outputs.attempt ==
   github.run_attempt && ...` with the picker's `attempt` output its own
   github.run_attempt), so a re-run of failed jobs, which keeps an older pick,
   leaves the fleet; a re-run that picks again may take an owned Mac
   (nightly.yml's legacy sign, 2026-10-30). Every picker output a signing job's runs-on
   reads comes from that script or from nightly_sign_runner.py, which prints
   Blacksmith labels only; any other source fails here;
2. claim the whole Mac before any credential is in reach: its first step is
   CLAIM_GATE, inline and unconditional, before the checkout (which holds the
   job token) and every other step. glaeda's hook gives the job's (workflow,
   job) the exclusive class (glaeda SIGNING_JOBS, the same list as
   SIGNING_JOBS here) and writes GLAEDA_JOB_CLAIM=exclusive; the gate fails on
   an owned Mac without the claim, whichever glaeda hook version wrote it (a
   hook sha allowlist failed every nightly signing job after each glaeda
   release; Leo, 2026-11-12: "this kind of [nonsense] should never have been
   ... put in the first place"); it sets the job's `claim`
   output to owned when it passes there. A step that runs
   scripts/ci/signing-runner-claim.sh (the same check, and it removes a
   signing keychain a killed job left) comes before every step that names a
   secret, and neither the job's nor the workflow's env names a secret;
3. have a Blacksmith twin, <job>-blacksmith, with the same steps, env,
   outputs and permissions, that signs in the same run when the owned attempt
   never passed its claim gate (glaeda refused the job) or, for a job in FALLBACK_ON_FAILURE, failed after it, and
   that every job reading the signing job's result or
   outputs also needs and reads, so no run fails or goes stale on a refused
   owned Mac;
4. make its keychain with scripts/ci/signing-keychain.sh create (the
   certificate is decoded to a private temporary file that create itself
   removes, and delete removes again) and delete it in an `if: always()` step.

A job that holds a Sparkle private key (SPARKLE_KEY) is a signing job too: the key signs every update a feed
serves, so on a shared mini any other job could read it from the environment. It makes no keychain, so only rule 4
does not apply to it. A signing job whose runs-on has no ephemeral route (owned_only: no blacksmith-* or ubuntu-*
label and no EPHEMERAL_RUNNER_VARIABLES variable, which nightlies never use) runs on an owned Mac however it reaches
it, so rules 1 to 4 apply to it even when it reads no owned pick. nightly.yml's generate-nightly-deltas held the
nightly-next Sparkle key on an owned mini beside other jobs (run 41180899369, 2026-10-31) with no claim gate.

The claim script and the drained-mini pick are tested here too.
"""

from __future__ import annotations

import copy
import datetime as dt
import io
import json
import multiprocessing
import os
import pickle
import re
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from functools import lru_cache
from pathlib import Path
from typing import Any

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github/workflows"
sys.path.insert(0, str(ROOT / "scripts/ci"))
sys.path.insert(0, str(Path(__file__).resolve().parent))

import signing_runner  # noqa: E402
import workflow_jobs  # noqa: E402
import test_ci_signing_keychain_is_deleted_before_bundle_code as keychain_guard  # noqa: E402
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

# The jobs glaeda's job-started hook admits as the exclusive class (glaeda scripts/glaeda-cmux-runner-hook
# SIGNING_JOBS). A signing job routed to owned Macs must be one of them, so a new one is added there too.
# signing_runner.SIGNING_JOBS is the one copy (its cap counts these jobs by display name); this is it as
# (workflow, job id). OwnedPickClassificationTests fails on a job that reads the owned pick and is not in it.


# A signing_runner.SIGNING_JOBS entry the cmux tree does not have yet, named with the cmux PR that adds it. cmux-infra
# lists a new signer job before cmux adds it (cmux's own guard reads this list, so the job cannot land unlisted); while
# it is absent it cannot run anywhere, so naming no job is accepted for these entries only. Once the job is in the
# tree it is checked like every other entry: exactly one job, the claim gate first, the credential after the claim
# (GlaedaExclusiveClassTests). Any other entry that names no job stays a failure, so a typo is still caught.
PENDING_IN_CMUX = {
    ("auto-resume-nightly-notarization.yml", "sign-recovery-feeds"): "cmux#79057",
}


def picker_signing_jobs(pending: dict | None = None) -> tuple[set[tuple[str, str]], list[str], list[tuple[str, str]]]:
    """signing_runner.SIGNING_JOBS as (workflow, job id), and each display name that names no job or more than one.

    A display name is the job's `name:` or its id, before any matrix suffix (" (...)"), as owned_signing_jobs()
    compares it with a live job's name. A PENDING_IN_CMUX entry that names no job is skipped (not yet in the tree);
    one that names more than one is still unresolved. The third value lists the skipped pending entries."""
    pending = PENDING_IN_CMUX if pending is None else pending
    found, unresolved, absent = set(), [], []
    for workflow, names in signing_runner.SIGNING_JOBS.items():
        path = WORKFLOWS / workflow
        jobs = workflow_jobs.jobs(path) if path.is_file() else {}
        for name in names:
            ids = [job_id for job_id, job in jobs.items() if isinstance(job, dict)
                   and str(job.get("name") or job_id).split(" (", 1)[0] == name]
            if len(ids) == 1:
                found.add((workflow, ids[0]))
            elif not ids and (workflow, name) in pending:
                absent.append((workflow, name))
            else:
                unresolved.append(f"{workflow} {name!r}: names {len(ids)} jobs, not 1")
    return found, unresolved, absent


SIGNING_JOBS, UNRESOLVED_SIGNING_JOBS, ABSENT_PENDING_JOBS = picker_signing_jobs()
# glaeda's exclusive class, word for word (glaeda scripts/glaeda-cmux-runner-hook SIGNING_JOBS): the jobs above
# and nightly.yml's promote-nightly-next, which holds the release App key, makes no keychain and so is not a
# signing job here (signing_job()), yet takes a whole owned Mac under its promotion lease
# (glaeda scripts/glaeda-promotion-admit, PROMOTION_LEASE) and starts with the same claim gate.
# GlaedaExclusiveClassTests holds the gate, the claim script and the secret order for the extra entry, and the
# keychain guard's rule 7a reads this list: a job glaeda holds the whole mini for may fall back to an owned route.
# promote-nightly-next-acked (retired, if: false) takes promote-nightly-next's route and claim the same way.
# nightly-next-hedge (glaeda NIGHTLY_NEXT_HEDGE) left signing_runner.SIGNING_JOBS on 2026-12-09 (it signs nothing and
# holds no secret), but nightly.yml still routes it to glaeda-trusted-next-signing behind the claim gate and the
# publication-tooling claim, and glaeda still gives it the whole mini; GlaedaExclusiveClassTests holds it to that.
GLAEDA_EXCLUSIVE_JOBS = SIGNING_JOBS | {("nightly.yml", "promote-nightly-next"), ("nightly.yml", "promote-nightly-next-acked"),
                                        ("nightly.yml", "nightly-next-hedge")}
OWNED_PICKER = "scripts/ci/signing_runner.py"
BLACKSMITH_PICKER = "scripts/ci/nightly_sign_runner.py"
# nightly-next-one's signer pick (docs/ci/nightly-workflow-notes.md#note-33): a pin of the signer label plus one signer
# runner's label, or the signer label alone; read like OWNED_PICKER's owned output (test_the_signer_pick_never_widens).
SIGNER_PICKER = "scripts/ci/nightly_next_signer_pick.py"
CLAIM = "scripts/ci/signing-runner-claim.sh"
CLAIM_GATE_NAME = "Hold the signing slot before any credential"
CLAIM_GATE_ID = "claim-gate"
# The claim script's refusal and hold lines. cmux-infra's ci-stable copy (what CI runs, RFD 0284) says "its signing
# slot" where this tree's copy says "the whole mini"; both name the refusal and the exclusive claim, nothing weaker.
CLAIM_REFUSED = r"did not give the job (?:the whole mini|its signing slot)\b"
CLAIM_HELD = r"holds the (?:whole mini|signing slot) \(GLAEDA_JOB_CLAIM=exclusive\)"
# The first step of an owned-routed signing job, word for word: it needs no checkout.
CLAIM_GATE = f"""owned=""
case "${{RUNNER_NAME:-}}" in *-glaeda|*-glaeda-*) owned=1 ;; esac
if [ "${{RUNNER_OS:-}}" = macOS ] && [ -d /Users/Shared/cmux-build-fleet ]; then owned=1; fi
if [ -n "$owned" ]; then
  if [ "${{GLAEDA_JOB_CLAIM:-}}" != exclusive ]; then
    echo "::error title=Signing runner::This owned Mac did not give the job its signing slot; this run's Blacksmith job signs instead."
    exit 1
  fi
  echo "claim=owned" >> "$GITHUB_OUTPUT"
fi
"""
# A nightly signing job has no Blacksmith twin (NIGHTLY_WORKFLOW, test_ci_nightly_off_blacksmith): its gate says a
# refusal fails the job instead. Only the refusal message differs from CLAIM_GATE.
NIGHTLY_CLAIM_GATE = (CLAIM_GATE
                      .replace("its signing slot; this run's Blacksmith job signs instead.",
                               "its signing slot, so this job fails; nightly signing runs only on a trusted signing runner, never on Blacksmith.")
                      # nightly-next-one holds the reserved class (its units, no compile guest's): glaeda#3258.
                      .replace('!= exclusive ]; then', '!= exclusive ] && [ "${GLAEDA_JOB_CLAIM:-}" != reserved ]; then'))
TWIN_SUFFIX = "-blacksmith"
# A picker output that is its own attempt number, which a signing job compares with github.run_attempt.
ATTEMPT_OUTPUT = "${{ github.run_attempt }}"
# Signing jobs whose twin also signs when the owned attempt passed its claim and then failed, with the condition that
# says it failed. sign-nightly-identity-legacy runs with continue-on-error, so its result reads success after a failed
# step; signed_ok (true only when every step passed) says, unless the old feed already had the build (skip) or Apple
# already holds its submission (pending: a second signer would submit it again). On
# 2026-10-29 it failed codesign on a mini after its claim (errSecInternalComponent) and, its twin skipped, the run
# published nothing to the old feed. The other twins sign only after a refused claim: release publishes
# from inside the signing job, so a second signer after a failed one could publish twice.
FALLBACK_ON_FAILURE: dict[tuple[str, str], str] = {}
# Nightly workflows have no Blacksmith twin at all (twin_failures).
NIGHTLY_WORKFLOW = re.compile(r"nightly|notarization")


def claim_gate_for(workflow: str) -> str:
    """The claim gate a signing job of `workflow` starts with, word for word."""
    return NIGHTLY_CLAIM_GATE if NIGHTLY_WORKFLOW.search(workflow) else CLAIM_GATE


def claim_gates_for(workflow: str) -> frozenset[str]:
    """Accepted claim-gate scripts for `workflow`: both the pre-RFD-0284 ("the whole mini") and RFD-0284
    ("its signing slot") wordings."""
    base = claim_gate_for(workflow).strip()
    return frozenset({
        base,
        base.replace("its signing slot", "the whole mini").replace("holds the signing slot", "holds the whole mini"),
        base.replace("the whole mini", "its signing slot").replace("holds the whole mini", "holds the signing slot"),
    })
NEEDS_OUTPUT = re.compile(r"needs\.([\w-]+)\.outputs\.([\w-]+)")
STEP_OUTPUT = re.compile(r"steps\.([\w-]+)\.outputs\.")
KEYCHAIN_DELETE = re.compile(r"signing-keychain\.sh\s+delete\b")
# needs['a'].outputs['b'] and secrets['X'] are the same references as needs.a.outputs.b and secrets.X; the guard
# reads them in dot form (dotted()), and a reference left with an index that is not a literal (secrets[format(...)],
# needs[x]) fails an owned-routed job, since the guard cannot tell what it reads.
LITERAL_INDEX = re.compile(r"\[\s*'([A-Za-z0-9_-]+)'\s*\]|\[\s*\"([A-Za-z0-9_-]+)\"\s*\]")
DYNAMIC_INDEX = re.compile(r"\b(?:secrets|needs|outputs)\s*\[")
# Status functions that let a step run after an earlier step failed.
# A picker that offers an owned Mac runs its own checked-out code with the routing token, from an environment with no
# branch policy: each of its steps that names a secret runs only on a named ref (github.ref or github.ref_name in its
# if), or only after such a step failed (steps.<that step>.outcome == 'failure').
REF_CONDITION = re.compile(r"\bgithub\.ref(?:_name)?\b")
AFTER_STEP = re.compile(r"^\s*steps\.([\w-]+)\.outcome\s*==\s*'failure'\s*$")
RUNS_AFTER_FAILURE = keychain_guard.runs_after_failure
# `== 'success'` is the stricter form of `!= 'skipped'`: step X ran and passed (nightly-next-one's release of the source
# reservation runs only after its adoption, which runs only after the publication-tooling claim).
AFTER_STEP_RAN = re.compile(r"always\(\)\s*&&\s*steps\.([\w-]+)\.outcome\s*(?:!=\s*'skipped'|==\s*'success')")
# A Sparkle EdDSA private key (SPARKLE_PRIVATE_KEY, NIGHTLY_SPARKLE_PRIVATE_KEY, SPARKLE_NEXT_PRIVATE_KEY, ...),
# as a secret name tests/workflow_jobs.py reads in any form.
SPARKLE_KEY = re.compile(r"\w*SPARKLE\w*PRIVATE_KEY")


def reads_any_secret(value: Any) -> bool:
    """value names a secret in any form (tests/workflow_jobs.py: secrets.X, secrets['X'], any case, toJSON(secrets))."""
    # The live-ref overlay's read-only token on cmux-infra's scripts/ci (cmux/live_ref_steps.py, #78289) is no credential.
    return bool(workflow_jobs.secret_names(value) - {"CI_INFRA_READ_TOKEN", "CI_INFRA_DEPLOY_KEY"})


def reads_sparkle_key(value: Any) -> bool:
    names = workflow_jobs.secret_names(value)
    return workflow_jobs.ALL_SECRETS in names or any(SPARKLE_KEY.fullmatch(name) for name in names)
# A fork's own runner (`github.repository_owner != 'manaflow-ai' && 'macos-26' ||`): never this repository's.
FORK_ROUTE = re.compile(r"github\.repository_owner\s*!=\s*'manaflow-ai'\s*&&\s*'[^']*'\s*\|\|")
LABEL_LITERAL = re.compile(r"'([^']*)'")


def dotted(value: Any) -> Any:
    """value with every literal index (['x'] or [\"x\"]) in its expressions written as .x."""
    if isinstance(value, str):
        return LITERAL_INDEX.sub(lambda m: "." + (m.group(1) or m.group(2)), value) if "[" in value else value
    if isinstance(value, workflow_jobs.Job):
        return workflow_jobs.Job({dotted(key): dotted(item) for key, item in value.items()}, dotted(value.inherited_env),
                                 value.document)
    if isinstance(value, dict):
        return {dotted(key): dotted(item) for key, item in value.items()}
    if isinstance(value, list):
        return [dotted(item) for item in value]
    return value


def runs_on_text(job: dict) -> str | None:
    """The job's runs-on as written, one line per matrix cell (workflow_jobs.runs_on_cells; "" when it has none), with
    literal indexes in dot form. None when a matrix value nothing resolves names the runner: the caller fails on it."""
    cells = workflow_jobs.runs_on_cells(job)
    return None if cells is None else dotted("\n".join(cells))


@lru_cache(maxsize=512)
def _parsed_workflow(text: str) -> dict:
    return workflow_jobs.document(text)


@lru_cache(maxsize=512)
def _workflow_clone_source(text: str) -> tuple[bytes | None, dict | None]:
    doc = _parsed_workflow(text)
    try:
        return pickle.dumps(doc, protocol=pickle.HIGHEST_PROTOCOL), None
    except Exception:
        return None, doc


def _clone_workflow(text: str) -> dict:
    blob, doc = _workflow_clone_source(text)
    if blob is not None:
        return pickle.loads(blob)
    return copy.deepcopy(doc)


def _workflow(name: str) -> dict:
    return _clone_workflow((WORKFLOWS / name).read_text(encoding="utf-8"))


def workflows() -> dict[str, dict]:
    # The signing fixtures mutate documents and jobs (including inherited env).
    # Reuse the exact-text parse, but return an independent graph every time.
    # Reading the bytes on each call also detects edits with unchanged metadata.
    out = {}
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        out[path.name] = _clone_workflow(path.read_text(encoding="utf-8"))
    return out


def keychain_job(job: dict) -> bool:
    """A job that holds the Developer ID certificate or makes a signing keychain."""
    text = json.dumps(keychain_guard.inline_step_scripts(job))
    return "APPLE_CERTIFICATE_BASE64" in text or bool(keychain_guard.CREATE.search(text)) or any(
        script in text for script in keychain_guard.KEYCHAIN_MAKING_SCRIPTS)


def signing_job(job: dict) -> bool:
    """A keychain job, or a job that holds a Sparkle private key."""
    return keychain_job(job) or reads_sparkle_key(keychain_guard.inline_step_scripts(job))


def owned_only(runs_on: str) -> bool:
    """runs-on gives this repository no ephemeral runner, so the job runs on an owned Mac: past the fork route, no
    blacksmith-*, ubuntu-* or GitHub-hosted macos-* label and no EPHEMERAL_RUNNER_VARIABLES variable, and an owned
    label or a variable to take one from."""
    text = FORK_ROUTE.sub("", runs_on)
    # The nightly release-pool Linux picker validates RUNNER_POOLS.linux against
    # the three trusted Blacksmith Linux labels before exposing its output. It
    # is an ephemeral route even though it is not one of the scalar signing
    # variables below.
    # A declared pool member is ephemeral just like its former literal label;
    # it is not an owned-Mac route that needs a signing twin.
    if "fromJSON(vars.RUNNER_POOLS)." in text:
        return False
    if any(keychain_guard.EPHEMERAL_LABEL.match(label) or label.startswith("macos-")
           for label in LABEL_LITERAL.findall(text)):
        return False
    if any(re.search(rf"\bvars\.{name}\b", text, re.IGNORECASE)
           for name in keychain_guard.EPHEMERAL_RUNNER_VARIABLES):
        return False
    return "glaeda-" in text or "vars." in text


def picker_ref_failures(name: str, job: dict) -> list[str]:
    """Why picker `name` could hold a secret on any ref; [] when each secret step is held to a named ref."""
    failures, pinned = [], set()
    for index, step in enumerate(job.get("steps") or []):
        if not isinstance(step, dict):
            continue
        condition = str(step.get("if", ""))
        after = AFTER_STEP.match(condition)
        if REF_CONDITION.search(condition) or (after and after.group(1) in pinned):
            pinned.add(str(step.get("id")))
        elif reads_any_secret(step):
            failures.append(f"picker {name} step {index} names a secret on any ref; its if must name the trusted ref "
                            "(github.ref or github.ref_name)")
    return failures


def picker_scripts(jobs: dict, needed: str, output: str) -> list[str]:
    """The picker scripts behind needs.<needed>.outputs.<output>: the run of every step its value reads."""
    job = jobs.get(needed) or {}
    value = str((job.get("outputs") or {}).get(output, ""))
    steps = {str(step.get("id")): str(step.get("run", "")) for step in job.get("steps") or [] if isinstance(step, dict)}
    found = []
    for step_id in dict.fromkeys(STEP_OUTPUT.findall(value)):
        run = steps.get(step_id, "")
        if SIGNER_PICKER in run:
            found.append(SIGNER_PICKER if re.search(rf"steps\.{re.escape(step_id)}\.outputs\.pin\b", value)
                         else f"steps.{step_id} ({run.strip()[:60]})")
        elif OWNED_PICKER in run:  # its `owned` output names a mini; `runner` and `alternate` are nightly_sign_runner's
            owned = re.search(rf"steps\.{re.escape(step_id)}\.outputs\.owned(?:_pool)?\b", value) is not None
            found.append(OWNED_PICKER if owned else BLACKSMITH_PICKER)
        else:
            found.append(BLACKSMITH_PICKER if BLACKSMITH_PICKER in run
                         else f"steps.{step_id} ({run.strip()[:60] or 'no run'})")
    return found or [f"needs.{needed}.outputs.{output} (no step output)"]


def attempt_clauses(jobs: dict, read: str) -> list[str]:
    """The conditions that hold an owned pick `read` (needs.<picker>.outputs.<x>) to the attempt that made it.

    `github.run_attempt == 1`, or the picker's own attempt when its `attempt` output is exactly its run_attempt: a
    re-run of failed jobs keeps the older pick, and the clause is then false, so the job takes Blacksmith."""
    picker = read.split(".")[1]
    clauses = ["github.run_attempt == 1"]
    attempt = str(((jobs.get(picker) or {}).get("outputs") or {}).get("attempt", "")).strip()
    if attempt == ATTEMPT_OUTPUT:
        clauses.append(f"needs.{picker}.outputs.attempt == github.run_attempt")
    return clauses


def twin_failures(jobs: dict, name: str, owned_reads: list[str], workflow: str = "") -> list[str]:
    """Why the owned-routed signing job `name` lacks a same-run Blacksmith twin that every reader of it also reads.

    A twin in FALLBACK_ON_FAILURE also signs after a failed owned attempt, so each reader takes the twin's outputs
    whenever the twin ran, (needs.<twin>.result == 'skipped' && needs.<job>.outputs.X || needs.<twin>.outputs.X): the
    failed attempt's outputs never mix into the twin's."""
    twin_name = name + TWIN_SUFFIX
    if NIGHTLY_WORKFLOW.search(workflow):
        # Nightlies never use Blacksmith (Lawrence, 2026-10-30): no Blacksmith twin; a refused or failed owned
        # attempt is retried by a later nightly run (or the owned-pool rescue's re-run), on owned Macs only.
        return [f"{twin_name}: nightly workflows never take Blacksmith, so no Blacksmith twin"] if twin_name in jobs else []
    failed = FALLBACK_ON_FAILURE.get((workflow, name), "").format(name=name)
    job, twin = jobs[name], jobs.get(twin_name)
    if str((job.get("outputs") or {}).get("claim", "")).strip() != f"${{{{ steps.{CLAIM_GATE_ID}.outputs.claim }}}}":
        return [f"its outputs must carry claim: ${{{{ steps.{CLAIM_GATE_ID}.outputs.claim }}}}, which its twin reads"]
    if not isinstance(twin, dict):
        return [f"no Blacksmith twin {twin_name}, so a refused owned attempt would leave the run unsigned"]
    failures = []
    for key in ("steps", "env", "outputs", "permissions", "environment", "concurrency", "continue-on-error"):
        if twin.get(key) != job.get(key):
            failures.append(f"{twin_name} must have the same {key} as {name} (a YAML alias of it)")
    runs_on = runs_on_text(twin)
    if runs_on is None:
        failures.append(f"{twin_name} runs-on has a matrix value nothing resolves; it must take Blacksmith only")
        runs_on = ""
    if any(read.split(".outputs.")[0] + ".outputs." + read.split(".outputs.")[1] in runs_on for read in owned_reads):
        failures.append(f"{twin_name} runs-on reads the owned pick; it must take Blacksmith only")
    needs = twin.get("needs") or []
    needs = [needs] if isinstance(needs, str) else list(needs)
    own = needs[:-1] if needs and needs[-1] == name else None
    first = job.get("needs") or []
    if own != ([first] if isinstance(first, str) else list(first)):
        failures.append(f"{twin_name} needs must be {name}'s needs, then {name}")
    condition = re.sub(r"\s+", " ", str(twin.get("if", "")))
    runs_on_job = runs_on_text(job) or ""  # check() fails a job whose matrix runner nothing resolves before this
    for read in owned_reads:
        refused = f"needs.{name}.outputs.claim != 'owned'"
        # The twin's attempt clause is the one the signing job's runs-on uses (the first form, if it uses none).
        clauses = attempt_clauses(jobs, read)
        attempt = next((clause for clause in reversed(clauses) if f"{clause} && {read}" in runs_on_job), clauses[0])
        want = (f"!cancelled() && {attempt} && {read} != '' && needs.{name}.result != 'skipped' && "
                f"needs.{name}.result != 'cancelled' && " + (f"({refused} || {failed})" if failed else refused))
        if condition != want:
            failures.append(f"{twin_name} if must be exactly: {want}")
    for other, reader in jobs.items():
        if other in (name, twin_name) or not isinstance(reader, dict):
            continue
        text = json.dumps(reader)
        reader_needs = reader.get("needs") or []
        reader_needs = [reader_needs] if isinstance(reader_needs, str) else list(reader_needs)
        if name not in reader_needs and f"needs.{name}." not in text:
            continue
        if twin_name not in reader_needs:
            failures.append(f"{other} needs {name} but not {twin_name}, so it never sees the twin's sign")
        for ref in re.findall(rf"needs\.{re.escape(name)}\.(outputs\.[\w-]+|result)", text):
            if not ref.startswith("outputs."):
                pair = f"(needs.{twin_name}.result == 'skipped' && needs.{name}.result || needs.{twin_name}.result)"
            elif failed:
                pair = f"(needs.{twin_name}.result == 'skipped' && needs.{name}.{ref} || needs.{twin_name}.{ref})"
            else:
                pair = f"(needs.{twin_name}.{ref} || needs.{name}.{ref})"
            if text.count(f"needs.{name}.{ref}") != text.count(pair):
                failures.append(f"{other} reads needs.{name}.{ref} without the twin first: write it as {pair}")
        condition = str(reader.get("if", ""))
        if not re.search(r"\b(always|cancelled|failure|success)\s*\(", condition):
            failures.append(f"{other} if has no status check, so the twin it needs, skipped, skips it too")
    return failures


def check(documents: dict[str, dict]) -> tuple[list[str], int]:
    failures: list[str] = []
    owned_jobs = 0
    for workflow, document in documents.items():
        document = dotted(document)
        jobs = document.get("jobs") or {}
        for name, job in jobs.items():
            if not isinstance(job, dict) or not signing_job(job):
                continue
            label = f"{workflow} {name}"
            runs_on = runs_on_text(job)
            if runs_on is None:
                if workflow_jobs.audited_matrix(workflow, name) is None:
                    failures.append(f"{label}: runs-on has a matrix value nothing resolves")
                continue
            owned_reads = []
            for needed, output in dict.fromkeys(NEEDS_OUTPUT.findall(runs_on)):
                if str(((jobs.get(needed) or {}).get("outputs") or {}).get(output, "")).strip() == ATTEMPT_OUTPUT:
                    continue  # the picker's own attempt number (attempt_clauses()), not a runner label
                scripts = picker_scripts(jobs, needed, output)
                for script in scripts:
                    if script in (OWNED_PICKER, SIGNER_PICKER):
                        owned_reads.append(f"needs.{needed}.outputs.{output}")
                    elif script != BLACKSMITH_PICKER:
                        failures.append(f"{label}: runs-on reads needs.{needed}.outputs.{output}, from {script}; a "
                                        f"signing job's runner comes from {OWNED_PICKER} or {BLACKSMITH_PICKER} only")
            if not owned_reads and DYNAMIC_INDEX.search(runs_on):
                failures.append(f"{label}: runs-on indexes needs or outputs with an expression the guard cannot read")
            # A job with no ephemeral route is on an owned Mac whether or not it reads the owned pick.
            if not owned_reads and not owned_only(runs_on):
                continue
            if DYNAMIC_INDEX.search(json.dumps(job)) or DYNAMIC_INDEX.search(json.dumps(document.get("env") or {})):
                failures.append(f"{label}: indexes secrets, needs or outputs with an expression the guard cannot read")
            owned_jobs += 1
            for needed in dict.fromkeys(read.split(".")[1] for read in owned_reads):
                failures.extend(f"{label}: {why}" for why in picker_ref_failures(needed, jobs.get(needed) or {}))
            if (workflow, name) not in SIGNING_JOBS:
                failures.append(f"{label}: routed to owned Macs but not in SIGNING_JOBS (add it here and to glaeda's "
                                "SIGNING_JOBS, which gives it the whole mini)")
            for read in owned_reads:
                clauses = attempt_clauses(jobs, read)
                if read.endswith(".owned_pool") or read.endswith("_owned_pool"):
                    route_ok = any(re.search(re.escape(clause).replace(r"\ ", r"\s*") + r"\s*&&\s*" +
                                             re.escape(read), runs_on) for clause in clauses)
                    route_shape = f"{' or '.join(clauses)} && {read}"
                else:
                    guard_expression = read
                    guard_pattern = re.escape(read)
                    if read == "needs.pick-nightly-next-signer.outputs.pin":
                        prefixes = [f"""'["{lbl}",'""" for lbl in signing_runner.SIGNER_LABELS]
                        guard_expression = " or ".join(f"startsWith({read}, {p})" for p in prefixes)
                        prefix_re = "|".join(re.escape(p) for p in prefixes)
                        guard_pattern = rf"startsWith\(\s*{re.escape(read)}\s*,\s*(?:{prefix_re})\s*\)"
                        clauses = [clause for clause in clauses if clause != "github.run_attempt == 1"]
                    route_ok = any(re.search(re.escape(clause).replace(r"\ ", r"\s*") + r"\s*&&\s*" + guard_pattern
                                             + r"\s*&&\s*fromJSON\(\s*" + re.escape(read) + r"\s*\)", runs_on)
                                   for clause in clauses)
                    route_shape = f"{' or '.join(clauses)} && {guard_expression} && fromJSON({read})"
                if not route_ok:
                    failures.append(f"{label}: reads {read} other than as `{route_shape}`, so a re-run could stay on the fleet")
            steps = [step for step in keychain_guard.inline_step_scripts(job).get("steps") or []
                     if isinstance(step, dict)]
            gate_index = next((index for index, step in enumerate(steps)
                               if str(step.get("id", "")) == CLAIM_GATE_ID), None)
            gate = steps[gate_index] if gate_index is not None else {}
            gate_ok = (str(gate.get("run", "")).strip() in claim_gates_for(workflow)
                       and not (set(gate) - {"name", "run", "shell", "id"})
                       and str(gate.get("shell", "bash")) == "bash"
                       and gate.get("id") == CLAIM_GATE_ID)
            if not gate_ok:
                failures.append(f"{label}: the first step must be the claim gate ({CLAIM_GATE_NAME}); CLAIM_GATE "
                                f"word for word, id {CLAIM_GATE_ID}, with no if, uses, env or continue-on-error")
            elif gate_index != 0:
                failures.append(f"{label}: the first step must be the claim gate ({CLAIM_GATE_NAME}) before the checkout's token")
            failures.extend(f"{label}: {why}" for why in twin_failures(jobs, name, owned_reads, workflow))
            # The script has to be run, not only named: keychain_guard.CLAIM_COMMANDS, the same verbatim
            # command set rule 7a uses, so no comment, echo, conditional or chained form stands in for it.
            claim = next((index for index, step in enumerate(steps)
                          if keychain_guard.runs_the_claim_script(step, job)), None)
            first_secret = next((index for index, step in enumerate(steps) if reads_any_secret(step)), None)
            if claim is None:
                failures.append(f"{label}: routed to owned Macs without a step that runs {CLAIM}")
            elif first_secret is not None and first_secret <= claim:  # the claim step's own env is set before it runs
                failures.append(f"{label}: step {first_secret} names a secret before the claim step ({claim}) or in it")
            else:
                # Its `if` may skip it with the job's own work (cmux-next-dev-daily's sign skips everything without a
                # source artifact); the unconditional first-step gate is what fails the job without the claim.
                if str(steps[claim].get("continue-on-error", "false")) != "false":
                    failures.append(f"{label}: the claim step must fail the job (no continue-on-error)")
                # `always() && steps.X.outcome != 'skipped'` runs only when step X ran: an X after the claim whose own
                # `if` cannot run after a failure (nightly-next-one's publish lease) never ran after a failed claim.
                ran_after_claim = {str(step.get("id")) for step in steps[claim + 1:]
                                   if step.get("id") and not RUNS_AFTER_FAILURE(step.get("if"))}
                for index, step in enumerate(steps, 0):
                    after = AFTER_STEP_RAN.fullmatch(str(step.get("if", "")).strip())
                    if after and after.group(1) in ran_after_claim:
                        continue
                    if reads_any_secret(step) and RUNS_AFTER_FAILURE(step.get("if")):
                        failures.append(f"{label}: step {index} names a secret and runs after a failed claim "
                                        f"(if: {step.get('if')})")
            # The job's own env layer (effective_env with no workflow layer); the workflow's is the next check.
            if reads_any_secret(workflow_jobs.effective_env({}, job)):
                failures.append(f"{label}: job-level env names a secret, which every step (the claim's too) holds")
            if reads_any_secret(document.get("env") or {}):
                failures.append(f"{label}: workflow-level env names a secret, which every step (the claim's too) holds")
            text = json.dumps(steps)
            if "security import" in text:
                failures.append(f"{label}: imports a certificate inline; use scripts/ci/signing-keychain.sh create")
            # Rule 4 is the keychain's; a job that only holds a Sparkle key makes none.
            if keychain_job(job) and not any("always()" in str(step.get("if", "")) and KEYCHAIN_DELETE.search(str(step.get("run", "")))
                       for step in steps):
                failures.append(f"{label}: routed to owned Macs without an `if: always()` step that runs "
                                "scripts/ci/signing-keychain.sh delete")
    return failures, owned_jobs



# Jobs with an exclusive-class trait (exclusive_trait()) that glaeda's exclusive class rightly leaves out, each with
# why. Everything else with the trait is in GLAEDA_EXCLUSIVE_JOBS, so a job split out or added with the claim gate,
# the claim script or a signing secret on an owned route is classified when it lands, not after it signs.
EXCLUSIVE_EXEMPT: dict[tuple[str, str], str] = {
    ("cmux-next-dev-daily.yml", "sign-blacksmith"):
        "sign's Blacksmith twin (rule 3): the same steps, so the same gate, on Blacksmith labels only",
    ("cmux-tui-team-signed.yml", "sign"):
        "signs the Team-signed tree on a literal Blacksmith label only (keychain rule 7); no route reaches an owned Mac",
    ("cmux-tui-team-signed.yml", "sign-helper"):
        "signs the Screen Sharing helper on sign's literal Blacksmith label only (cmux#47936); no route reaches an owned Mac",
    ("release.yml", "build-sign-notarize-blacksmith"):
        "build-sign-notarize's Blacksmith twin (rule 3): the same steps, so the same gate, on Blacksmith labels only",
    # The one entry that may keep an owned route: the keychain guard's rule 7b proves it (GATED_SECRET_JOBS).
    ("stable-next.yml", "sign"):
        "rule 7b (keychain guard GATED_SECRET_JOBS): it reads its signing secrets only when SIGN is developer-id, "
        "and that condition picks the ephemeral Blacksmith macOS pool (fromJSON(vars.RUNNER_POOLS).macos_26); its owned "
        "route runs the ad-hoc dry run with no key",
}
# Jobs that read signing_runner.py's owned pick and are not counted by its cap (signing_runner.SIGNING_JOBS), each
# with why. None: every owned pick a job takes is a mini held whole, which MAX_OWNED_SIGNING must count.
# verify-recovered-nightly-next was the one entry (found here 2026-11-10, reported, not fixed): it read the recovery
# signer's pin, and glaeda admits only signing jobs on a signing mini, so it was refused and no recovered build ever
# published (ask-2f54cdc7fc, run 43224144950). A secret-free job reads the verify pick, never a signer's pin.
OWNED_PICK_EXEMPT: dict[tuple[str, str], str] = {}
# Steps that name the claim script but are not the claim, word for word (cmux#79019): nightly-next-one's early claim
# runs before any checkout, so on an owned Mac the script is not on disk and it only echoes; the claim gate (step 1)
# already holds the Mac and the publication-tooling claim (a CLAIM_COMMANDS line) runs the script before any secret.
# It never satisfies rule 7a (runs_the_claim_script stays false).
NOT_A_CLAIM: dict[tuple[str, str], str] = {
    ("nightly.yml", "nightly-next-one"):
        'if [ -f scripts/ci/signing-runner-claim.sh ]; then bash scripts/ci/signing-runner-claim.sh\n'
        'else echo "Signing runner: no checkout yet; the claim gate holds the Mac, the publication-tooling claim runs '
        'the script"; fi',
}
def owned_pick_reads(jobs: dict, runs_on: str) -> list[str]:
    """Each needs.<picker>.outputs.<x> in runs_on that is OWNED_PICKER's owned output (an owned mini's pin)."""
    reads = []
    for needed, output in dict.fromkeys(NEEDS_OUTPUT.findall(runs_on)):
        if str(((jobs.get(needed) or {}).get("outputs") or {}).get(output, "")).strip() == ATTEMPT_OUTPUT:
            continue
        if {OWNED_PICKER, SIGNER_PICKER} & set(picker_scripts(jobs, needed, output)):
            reads.append(f"needs.{needed}.outputs.{output}")
    return reads


def owned_route(jobs: dict, job: dict) -> bool:
    """runs-on can put the job on an owned Mac: an owned pick, an owned pool variable that gives the label
    (keychain_guard.OWNED_ROUTE_VARIABLES), a literal glaeda-* label, or no ephemeral route at all (owned_only())."""
    runs_on = runs_on_text(job)
    if runs_on is None:  # a matrix runner nothing resolves may be an owned Mac
        return True
    if owned_pick_reads(jobs, runs_on) or owned_only(runs_on):
        return True
    text = keychain_guard.strip_literal_selectors(FORK_ROUTE.sub("", runs_on))
    # RFD 0185 (#61222): the owned minis also carry the unified mac-* labels (mac-gui, mac-nightly, ...).
    if any(label.startswith(("glaeda-", "mac-")) for label in LABEL_LITERAL.findall(text)):
        return True
    return any(keychain_guard.owned_label(text, match) for match in keychain_guard.RUNNER_VARIABLE.finditer(text))


def exclusive_trait(jobs: dict, job: dict) -> str:
    """Why glaeda must give this job the whole mini, or "": it carries the claim gate, runs the claim script, or
    holds a signing secret (a keychain, a Sparkle key or any keychain_guard.signing_secret()) on a route to an owned Mac."""
    steps = [step for step in keychain_guard.inline_step_scripts(job).get("steps") or [] if isinstance(step, dict)]
    if any(str(step.get("id", "")) == CLAIM_GATE_ID for step in steps):
        return f"carries the claim gate ({CLAIM_GATE_ID})"
    if any(str(step.get("run", "")).strip() in keychain_guard.CLAIM_COMMANDS for step in steps):
        return f"runs {CLAIM}"
    if ((signing_job(job) or keychain_guard.signing_secret(job))
            and owned_route(jobs, job)):
        return "holds a signing secret on a route to an owned Mac"
    return ""


def workflow_needs(job: dict) -> list[str]:
    needs = job.get("needs") or []
    return [needs] if isinstance(needs, str) else list(needs)


def classification_failures(documents: dict[str, dict]) -> tuple[list[str], int, int]:
    """Every job with exclusive_trait() is in GLAEDA_EXCLUSIVE_JOBS or EXCLUSIVE_EXEMPT, and every job that reads
    the owned pick is in SIGNING_JOBS (signing_runner's cap) or OWNED_PICK_EXEMPT; each exempt entry is a job that
    has the trait and, for EXCLUSIVE_EXEMPT, no route to an owned Mac. Returns the failures and how many jobs have
    each trait, so an empty scan cannot pass."""
    failures: list[str] = []
    exclusive = picked = 0
    seen: set[tuple[str, str]] = set()
    for workflow, document in documents.items():
        jobs = dotted(document.get("jobs") or {})
        for name, job in jobs.items():
            if not isinstance(job, dict):
                continue
            key, label = (workflow, name), f"{workflow} {name}"
            runs_on = runs_on_text(job)
            if runs_on is None:
                if workflow_jobs.audited_matrix(workflow, name) is not None:
                    continue
                # A runner nothing resolves may be an owned Mac (owned_route() counts it so, so a trait job must be
                # listed) and may be an owned pick: a job that needs an owned picker is named.
                if any(OWNED_PICKER in str(step.get("run", "")) for needed in workflow_needs(job)
                       for step in (jobs.get(needed) or {}).get("steps") or [] if isinstance(step, dict)):
                    failures.append(f"{label}: runs-on has a matrix value nothing resolves, and it needs "
                                    f"{OWNED_PICKER}'s job, so it may read the owned pick")
            trait = exclusive_trait(jobs, job)
            reads = owned_pick_reads(jobs, runs_on or "")
            exclusive += bool(trait)
            picked += bool(reads)
            if key in EXCLUSIVE_EXEMPT:
                seen.add(key)
                if key in GLAEDA_EXCLUSIVE_JOBS:
                    failures.append(f"{label}: both in GLAEDA_EXCLUSIVE_JOBS and EXCLUSIVE_EXEMPT")
                elif owned_route(jobs, job) and key not in keychain_guard.GATED_SECRET_JOBS:
                    failures.append(f"{label}: in EXCLUSIVE_EXEMPT ({EXCLUSIVE_EXEMPT[key]}) but its runs-on can "
                                    "reach an owned Mac, where glaeda would not give it the whole mini, and rule 7b "
                                    "(GATED_SECRET_JOBS) does not prove it")
                elif not trait:
                    failures.append(f"{label}: in EXCLUSIVE_EXEMPT but has no exclusive-class trait; drop the entry")
            elif trait and key not in GLAEDA_EXCLUSIVE_JOBS:
                failures.append(f"{label}: {trait} but is not in GLAEDA_EXCLUSIVE_JOBS (add it there and to glaeda's "
                                "SIGNING_JOBS) or EXCLUSIVE_EXEMPT with a reason")
            if key in OWNED_PICK_EXEMPT:
                seen.add(key)
                if not reads:
                    failures.append(f"{label}: in OWNED_PICK_EXEMPT but reads no owned pick; drop the entry")
            elif reads and key not in SIGNING_JOBS:
                failures.append(f"{label}: reads {OWNED_PICKER}'s owned pick ({', '.join(reads)}) but is not in "
                                "signing_runner.SIGNING_JOBS, so MAX_OWNED_SIGNING never counts the mini it holds; "
                                "add it there or to OWNED_PICK_EXEMPT with a reason")
    for key in sorted((set(EXCLUSIVE_EXEMPT) | set(OWNED_PICK_EXEMPT)) - seen):
        failures.append(f"{key[0]} {key[1]}: exempt, but no such job")
    return failures, exclusive, picked

def paired(picker: dict, name: str, job: dict) -> dict:
    """The jobs of a workflow with picker `pick`, the owned-routed signing job `name` and its Blacksmith twin."""
    twin = workflow_jobs.copy_job(job, {
        "runs-on": "blacksmith-6vcpu-macos-26", "needs": [*job.get("needs", []), name],
        "if": f"!cancelled() && github.run_attempt == 1 && needs.pick.outputs.owned != '' && needs.{name}.result != "
              f"'skipped' && needs.{name}.result != 'cancelled' && needs.{name}.outputs.claim != 'owned'"})
    return {"pick": picker, name: job, name + TWIN_SUFFIX: twin}


def runner(name: str, labels: list[str], busy: bool = False, status: str = "online") -> dict:
    return {"name": name, "status": status, "busy": busy, "labels": [{"name": label} for label in labels]}


SIDE = "glaeda-side-std-xcode-26.6"
NOW = dt.datetime(2026, 10, 30, 12, 0, tzinfo=dt.timezone.utc)
# warm_distance's job_seconds cell: a 300 s job (p50), 800 s at its p90.
MODEL = {"job_seconds": {"shell-regressions": {"p50": 300, "p90": 800}}}


def started(job: str, seconds_ago: float) -> dict:
    """A pool snapshot `running` entry: the job a runner runs and since when."""
    return {"job": job, "started_at": (NOW - dt.timedelta(seconds=seconds_ago)).strftime("%Y-%m-%dT%H:%M:%SZ")}


class WorkflowParseCacheTests(unittest.TestCase):
    def test_repeated_workflow_reads_reuse_parses_but_keep_jobs_independent(self) -> None:
        from unittest import mock

        text = ("env: &shared\n  TOKEN: ${{ secrets.REGRESSION_CACHE }}\n"
                "jobs:\n  example:\n    env: *shared\n    steps: [{run: echo one}]\n")
        with tempfile.TemporaryDirectory() as raw:
            path = Path(raw) / "test.yml"
            path.write_text(text, encoding="utf-8")
            with mock.patch(f"{__name__}.WORKFLOWS", path.parent), \
                    mock.patch.object(workflow_jobs, "document", wraps=workflow_jobs.document) as parse:
                first = workflows()["test.yml"]
                job = first["jobs"]["example"]
                self.assertIs(job.document, first)
                self.assertIs(job.inherited_env, first["env"])
                self.assertIs(job["env"], first["env"])
                job["steps"][0]["run"] = "changed by a fixture"
                first["env"]["TOKEN"] = "changed by a fixture"
                second = workflows()["test.yml"]
                self.assertEqual(second["jobs"]["example"]["steps"][0]["run"], "echo one")
                self.assertEqual(second["env"]["TOKEN"], "${{ secrets.REGRESSION_CACHE }}")
                self.assertIs(second["jobs"]["example"].document, second)
                self.assertIs(second["jobs"]["example"].inherited_env, second["env"])
                self.assertIs(second["jobs"]["example"]["env"], second["env"])
                self.assertEqual(parse.call_count, 1)

    def test_workflow_changes_are_detected_even_with_the_same_size_and_mtime(self) -> None:
        from unittest import mock

        with tempfile.TemporaryDirectory() as raw:
            path = Path(raw) / "test.yml"
            path.write_text("jobs: {before: {runs-on: macos}}\n", encoding="utf-8")
            stamp = path.stat()
            with mock.patch(f"{__name__}.WORKFLOWS", path.parent):
                self.assertEqual(list(workflows()["test.yml"]["jobs"]), ["before"])
                path.write_text("jobs: {after_: {runs-on: macos}}\n", encoding="utf-8")
                os.utime(path, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
                self.assertEqual(path.stat().st_size, stamp.st_size)
                self.assertEqual(list(workflows()["test.yml"]["jobs"]), ["after_"])
                path.write_text("jobs: {bad: {}, bad: {}}\n", encoding="utf-8")
                with self.assertRaisesRegex(ValueError, "repeated key"):
                    workflows()
                path.unlink()
                self.assertEqual(workflows(), {})


class SigningOwnedMacTests(unittest.TestCase):
    def test_owned_pool_label_drops_the_runner_pin(self) -> None:
        self.assertEqual(signing_runner.owned_pool_label('["glaeda-nightly-std-xcode-26.6", "glaeda-runner-host72-glaeda-nightly"]'),
                         "glaeda-nightly-std-xcode-26.6")
        self.assertEqual(signing_runner.owned_pool_label(""), "")
        self.assertEqual(signing_runner.owned_pool_label("not-json"), "")

    def test_publication_pool_output_fails_closed_without_controller_evidence(self) -> None:
        runners = [runner("host72-glaeda", [SIDE])]
        env = {"ENABLED": "1", "GITHUB_RUN_ATTEMPT": "1", "ROUTE_TOKEN": "t", "SNAPSHOT_TOKEN": "t",
               "GITHUB_REPOSITORY": "manaflow-ai/cmux", "OWNED_LABELS": SIDE}
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "out"
            signing_runner.main({**env, "GITHUB_OUTPUT": os.fspath(output)}, ["owned"],
                                lambda token, repo: runners, lambda path: {"jobs": []},
                                lambda token, repo: {}, NOW)
            values = dict(line.split("=", 1) for line in output.read_text().splitlines())
            self.assertEqual(values["owned_pool"], "")

    def test_the_signer_pick_never_widens(self) -> None:
        """nightly-next-one reads SIGNER_PICKER's pin like an owned pick: whatever the census and holders say, the pin
        starts with the signer label and adds at most one runner label of a runner carrying it."""
        import random
        import nightly_next_signer_pick as picker  # scripts/ci, on sys.path above
        rng = random.Random(17011)
        names = ["host75-glaeda", "host75-glaeda-1", "cloud-mac-1-glaeda", "cloud-mac-1-glaeda-1", "cloud-mac-2-glaeda",
                 "host67s-mac-mini-glaeda", "host75-glaeda-nightly-only-4"]
        for _ in range(500):
            runners = []
            for index, name in enumerate(names):
                labels = [{"name": f"glaeda-runner-{name}"}]
                if rng.random() < 0.7:
                    labels.append({"name": signing_runner.SIGNER_LABEL})
                runners.append({"id": index + 1, "name": name, "status": rng.choice(("online", "offline")),
                                "busy": rng.random() < 0.5, "labels": labels})
            holders = [{"name": "nightly-next-one", "status": rng.choice(("queued", "pending", "in_progress")),
                        "runner_name": rng.choice(["", *names]),
                        "labels": [signing_runner.SIGNER_LABEL, f"glaeda-runner-{rng.choice(names)}"]}
                       for _ in range(rng.randint(0, 3))]
            host, pin, _ = picker.pick(runners, holders)
            labels = json.loads(pin)
            # Any host whose runner carries the signer label (the census decides, not a host list), or the fallback.
            signer_hosts = {signing_runner.member(r["name"]) for r in runners
                            if signing_runner.SIGNER_LABEL in {label["name"] for label in r["labels"]}}
            self.assertIn(host, signer_hosts | {picker.FALLBACK_HOST})
            self.assertEqual(labels[0], signing_runner.SIGNER_LABEL)
            self.assertLessEqual(len(labels), 2)
            if len(labels) == 2:
                carrier = next(r for r in runners if f"glaeda-runner-{r['name']}" == labels[1])
                self.assertIn(signing_runner.SIGNER_LABEL, {label["name"] for label in carrier["labels"]})
                self.assertEqual(carrier["status"], "online")
                self.assertTrue(carrier["name"].startswith(host + "-glaeda"))

    def test_workflows(self) -> None:
        failures, owned_jobs = check(workflows())
        self.assertEqual(failures, [])
        self.assertGreaterEqual(owned_jobs, 1, "no signing job reads the owned pick: is this the right tree?")

    def test_the_guard_catches_a_missing_claim_and_cleanup(self) -> None:
        picker = {"outputs": {"owned": "${{ steps.pick.outputs.owned }}"},
                  "steps": [{"id": "pick", "run": f"python3 {OWNED_PICKER} owned"}]}
        good = {"runs-on": "${{ github.run_attempt == 1 && needs.pick.outputs.owned && "
                           "fromJSON(needs.pick.outputs.owned) || 'blacksmith-6vcpu-macos-26' }}",
                "needs": ["pick"], "outputs": {"claim": "${{ steps.claim-gate.outputs.claim }}"},
                "steps": [{"name": CLAIM_GATE_NAME, "id": CLAIM_GATE_ID, "run": CLAIM_GATE}, {"run": CLAIM},
                          {"env": {"APPLE_CERTIFICATE_BASE64": "${{ secrets.APPLE_CERTIFICATE_BASE64 }}"},
                           "run": "scripts/ci/signing-keychain.sh create"},
                          {"if": "always()", "run": "scripts/ci/signing-keychain.sh delete"}]}
        self.assertEqual(check({"release.yml": {"jobs": paired(picker, "build-sign-notarize", good)}}), ([], 1))
        cases = {
            "not in SIGNING_JOBS": ("other.yml", "sign", good),
            "without a step that runs": ("release.yml", "build-sign-notarize",
                                         {**good, "steps": [good["steps"][0], *good["steps"][2:]]}),
            "names a secret before the claim": ("release.yml", "build-sign-notarize",
                                                {**good, "steps": [good["steps"][0], good["steps"][2], good["steps"][1],
                                                                   good["steps"][3]]}),
            "without an `if: always()` step": ("release.yml", "build-sign-notarize",
                                               {**good, "steps": good["steps"][:3]}),
            "must fail the job": ("release.yml", "build-sign-notarize",
                                         {**good, "steps": [good["steps"][0], {"run": CLAIM, "continue-on-error": True},
                                                            *good["steps"][2:]]}),
            "runs after a failed claim": ("release.yml", "build-sign-notarize",
                                          {**good, "steps": [*good["steps"][:2], {**good["steps"][2], "if": "always()"},
                                                             good["steps"][3]]}),
            "the first step must be the claim gate": ("release.yml", "build-sign-notarize",
                                                      {**good, "steps": [{"uses": "actions/checkout@v6"},
                                                                         *good["steps"]]}),
            "the first step must be the claim gate (Hold": ("release.yml", "build-sign-notarize",
                                      {**good, "steps": [{**good["steps"][0], "if": "success()"}, *good["steps"][1:]]}),
            "a re-run could stay": ("release.yml", "build-sign-notarize",
                                    {**good, "runs-on": "${{ needs.pick.outputs.owned || 'blacksmith-6vcpu-macos-26' }}"}),
        }
        for needle, (workflow, name, job) in cases.items():
            with self.subTest(needle):
                failures, _ = check({workflow: {"jobs": paired(picker, name, job)}})
                self.assertTrue(any(needle in failure for failure in failures), failures)
        twin_name = "build-sign-notarize" + TWIN_SUFFIX
        both = paired(picker, "build-sign-notarize", good)
        reader = {"needs": ["build-sign-notarize", twin_name],
                  "if": "!cancelled() && (needs.build-sign-notarize-blacksmith.outputs.claim || "
                        "needs.build-sign-notarize.outputs.claim) != ''"}
        self.assertEqual(check({"release.yml": {"jobs": {**both, "publish": reader}}}), ([], 1))
        twin_cases = {
            "no Blacksmith twin": {k: v for k, v in both.items() if k != twin_name},
            "must carry claim": {**both, "build-sign-notarize": {**good, "outputs": {}}},
            "must have the same steps": {**both, twin_name: {**both[twin_name], "steps": good["steps"][1:]}},
            "must take Blacksmith only": {**both, twin_name: {**both[twin_name], "runs-on": workflow_jobs.single_runs_on(good)}},
            "if must be exactly": {**both, twin_name: {**both[twin_name], "if": "always()"}},
            "needs must be": {**both, twin_name: {**both[twin_name], "needs": ["pick"]}},
            "but not build-sign-notarize-blacksmith": {**both, "publish": workflow_jobs.copy_job(reader, {"needs": ["build-sign-notarize"]})},
            "without the twin first": {**both, "publish": workflow_jobs.copy_job(reader, {"if": "!cancelled() && "
                                                           "needs.build-sign-notarize.outputs.claim != ''"})},
            "has no status check": {**both, "publish": workflow_jobs.copy_job(reader, {"if": "(needs.build-sign-notarize-blacksmith.outputs."
                                                        "claim || needs.build-sign-notarize.outputs.claim) != ''"})},
        }
        for needle, jobs in twin_cases.items():
            with self.subTest(needle):
                failures, _ = check({"release.yml": {"jobs": jobs}})
                self.assertTrue(any(needle in failure for failure in failures), failures)
        failures, _ = check({"release.yml": {"env": {"K": "${{ secrets.K }}"},
                                             "jobs": paired(picker, "build-sign-notarize", good)}})
        self.assertTrue(any("workflow-level env names a secret" in failure for failure in failures), failures)
        brackets = {**good, "runs-on": "${{ github.run_attempt == 1 && needs['pick'].outputs['owned'] && "
                                       "fromJSON(needs[\"pick\"].outputs.owned) || 'blacksmith-6vcpu-macos-26' }}",
                    "steps": [good["steps"][0], {"env": {"K": "${{ secrets['APPLE_CERTIFICATE_BASE64'] }}"},
                                                 "run": "true"}, *good["steps"][1:]]}
        failures, owned = check({"release.yml": {"jobs": paired(picker, "build-sign-notarize", brackets)}})
        self.assertEqual(owned, 1, "bracket notation still reads as the owned pick")
        self.assertTrue(any("names a secret before the claim" in failure for failure in failures), failures)
        dynamic = {**good, "steps": [*good["steps"][:2], {"env": {"K": "${{ secrets[format('A{0}', 'X')] }}"},
                                                           "run": "true"}, *good["steps"][2:]]}
        failures, _ = check({"release.yml": {"jobs": paired(picker, "build-sign-notarize", dynamic)}})
        self.assertTrue(any("cannot read" in failure for failure in failures), failures)
        failures, _ = check({"release.yml": {"jobs": paired(picker, "build-sign-notarize", {
            **good, "runs-on": "${{ fromJSON(needs[format('pi{0}', 'ck')].outputs.owned) }}"})}})
        self.assertTrue(any("cannot read" in failure for failure in failures), failures)
        open_picker = {**picker, "steps": [{"id": "mint", "if": "vars.X == '1'", "with": {"k": "${{ secrets.K }}"}},
                                           *picker["steps"]]}
        failures, _ = check({"release.yml": {"jobs": paired(open_picker, "build-sign-notarize", good)}})
        self.assertTrue(any("names a secret on any ref" in failure for failure in failures), failures)
        pinned = {**picker, "steps": [{"id": "mint", "if": "vars.X == '1' && github.ref == 'refs/heads/main'",
                                       "with": {"k": "${{ secrets.K }}"}},
                                      {"id": "again", "if": "steps.mint.outcome == 'failure'",
                                       "with": {"k": "${{ secrets.K }}"}}, *picker["steps"]]}
        self.assertEqual(check({"release.yml": {"jobs": paired(pinned, "build-sign-notarize", good)}}), ([], 1))
        other = {"outputs": {"owned": "${{ steps.pick.outputs.owned }}"},
                 "steps": [{"id": "pick", "run": "python3 scripts/ci/nightly_build_runner.py verify"}]}
        failures, _ = check({"release.yml": {"jobs": paired(other, "build-sign-notarize", good)}})
        self.assertTrue(any("signing job's runner comes from" in failure for failure in failures), failures)

    def test_an_owned_only_job_with_a_sparkle_key_holds_the_whole_mac(self) -> None:
        """nightly.yml's generate-nightly-deltas (2026-10-31): the Sparkle key on an owned mini with no claim."""
        key = {"env": {"NEXT_SPARKLE_PRIVATE_KEY": "${{ secrets.SPARKLE_NEXT_PRIVATE_KEY }}"},
               "run": "./scripts/ci/generate-nightly-deltas.sh"}
        owned = "${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || vars.CI_SIDE_LANE_RUNNER || " \
                "'glaeda-std-xcode-26.6' }}"
        bare = {"runs-on": owned, "steps": [{"uses": "actions/checkout@v6"}, key]}
        # A job SIGNING_JOBS does not name, so every finding shows.
        failures, owned_jobs = check({"other-nightly.yml": {"jobs": {"deltas": bare}}})
        self.assertEqual(owned_jobs, 1, failures)
        for needle in ("not in SIGNING_JOBS", "the first step must be the claim gate", "without a step that runs"):
            with self.subTest(needle):
                self.assertTrue(any(needle in failure for failure in failures), failures)
        in_job_env = {"runs-on": owned, "env": key["env"], "steps": [{"run": "true"}]}
        failures, _ = check({"other-nightly.yml": {"jobs": {"deltas": in_job_env}}})
        self.assertTrue(any("job-level env names a secret" in failure for failure in failures), failures)
        # Held whole: the claim gate first, the claim before the key, and no keychain to delete (rule 4 is the keychain's).
        held = {"runs-on": owned, "steps": [{"name": CLAIM_GATE_NAME, "id": CLAIM_GATE_ID, "run": NIGHTLY_CLAIM_GATE},
                                            {"uses": "actions/checkout@v6"}, {"run": CLAIM}, key]}
        self.assertEqual(check({"nightly.yml": {"jobs": {"build-sign-notarize-nightly": held}}}), ([], 1))
        # A Sparkle job with an ephemeral route is rule 7's (test_ci_signing_keychain_is_deleted_before_bundle_code).
        for runs_on in ("${{ vars.LINUX_RUNNER || 'blacksmith-2vcpu-ubuntu-2404' }}", "blacksmith-6vcpu-macos-26",
                        "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || vars.MACOS_RUNNER_26 }}"):
            with self.subTest(runs_on=runs_on):
                self.assertEqual(check({"nightly.yml": {"jobs": {"publish": {**bare, "runs-on": runs_on}}}}), ([], 0))

    def test_drained_runner_takes_only_a_mini_running_nothing(self) -> None:
        runners = [
            runner("host72-glaeda", [SIDE, "glaeda-runner-host72-glaeda"]),
            runner("host72-glaeda-2", ["glaeda-gui-std-xcode-26.6"], busy=True),  # a busy gui runner: not drained
            runner("host73-glaeda-3", [SIDE, "glaeda-runner-host73-glaeda-3"]),
            runner("host73-glaeda-nightly-next", ["glaeda-trusted-next-nightly"]),
            runner("host74-glaeda", [SIDE]),  # no runner label of its own: cannot be pinned
            runner("host75-glaeda", [SIDE, "glaeda-runner-host75-glaeda"], status="offline"),
        ]
        labels, why = signing_runner.drained_runner(runners, [SIDE])
        self.assertEqual(json.loads(labels), [SIDE, "glaeda-runner-host73-glaeda-3"], why)
        # glaeda parks most of a mini's runners offline; an offline runner GitHub calls idle runs nothing.
        runners.append(runner("host73-glaeda-5", ["glaeda-gui-std-xcode-26.6"], status="offline"))
        labels, why = signing_runner.drained_runner(runners, [SIDE])
        self.assertEqual(json.loads(labels), [SIDE, "glaeda-runner-host73-glaeda-3"],
                         f"a parked offline slot must not keep its mini: {why}")
        runners[-1]["busy"] = True
        self.assertEqual(signing_runner.drained_runner(runners, [SIDE])[0], "",
                         "an offline runner GitHub still calls busy may run a job: its mini is not offered")
        runners.pop()
        runners[3]["busy"] = True  # the mini's dedicated builder is building: that mini is not drained either
        self.assertEqual(signing_runner.drained_runner(runners, [SIDE]), (
            "", f"no mini with an idle `{SIDE}` runner is drained now"))
        self.assertEqual(signing_runner.drained_runner(runners, ["blacksmith-6vcpu-macos-26"])[0], "")
        slot = "glaeda-nightly-std-xcode-26.6"  # glaeda's nightly slot, which CI_NIGHTLY_NEXT_BUILD_RUNNER may name
        labels, why = signing_runner.drained_runner(
            [runner("host80-glaeda-nightly", [slot, "glaeda-runner-host80-glaeda-nightly"])], [slot])
        self.assertEqual(json.loads(labels), [slot, "glaeda-runner-host80-glaeda-nightly"], why)
        self.assertEqual(signing_runner.member("host73-glaeda-nightly-next"), "host73")

    def test_with_no_drained_mini_a_nightly_slot_is_offered_to_drain(self) -> None:
        """Under steady PR load no mini is ever drained (run 40859232446: "no mini with an idle ... runner is drained
        now"), so legacy signing always went to Blacksmith. Then an idle nightly slot on the mini whose busy runners
        finish soonest is offered (DRAIN_BY_REMAINING_TIME): glaeda holds every new job off that mini while the signing
        job waits there (SIGNING_DRAIN). A side label alone (the DEV daily's) is never drained for."""
        slot = "glaeda-nightly-std-xcode-26.6"
        runners = [
            runner("host72-glaeda", [SIDE], busy=True),
            runner("host72-glaeda-2", [SIDE], busy=True),
            runner("host72-glaeda-nightly", [slot, "glaeda-runner-host72-glaeda-nightly"]),
            runner("host73-glaeda", [SIDE], busy=True),
            runner("host73-glaeda-3", [SIDE, "glaeda-runner-host73-glaeda-3"]),  # idle side runner, busy mini
            runner("host73-glaeda-nightly", [slot, "glaeda-runner-host73-glaeda-nightly"]),
            runner("host74-glaeda-nightly", [slot, "glaeda-runner-host74-glaeda-nightly"], busy=True),
            runner("host74-glaeda", [SIDE]),
            runner("host75-glaeda", [SIDE], busy=True),
            runner("host75-glaeda-nightly", [slot, "glaeda-runner-host75-glaeda-nightly"], status="offline"),
        ]
        # remaining_seconds is at least 60 s, so a fleet host's one runner (50 s, read as 60) ends before a fleet host's two.
        running = {"host72-glaeda": started("macOS / Shell regressions (1)", 200),  # 100 s left
                   "host72-glaeda-2": started("macOS / Shell regressions (2)", 210),  # 90 s left
                   "host73-glaeda": started("macOS / Shell regressions (3)", 250)}  # 50 s left
        labels, why = signing_runner.drained_runner(runners, [slot, SIDE], running=running, model=MODEL, now=NOW)
        self.assertEqual(json.loads(labels), [slot, "glaeda-runner-host73-glaeda-nightly"],
                         f"the mini whose busy runners finish first, and only through the nightly slot: {why}")
        self.assertIn("to drain", why)
        self.assertIn("1 busy runner(s)", why)
        self.assertEqual(signing_runner.drained_runner(runners, [SIDE], running=running, model=MODEL, now=NOW), (
            "", f"no mini with an idle `{SIDE}` runner is drained now"), "the DEV daily's side label never drains")
        running["host73-glaeda"] = started("macOS / Shell regressions (3)", 190)  # 110 s left: host72 is sooner
        labels, why = signing_runner.drained_runner(runners, [slot, SIDE], running=running, model=MODEL, now=NOW)
        self.assertEqual(json.loads(labels), [slot, "glaeda-runner-host72-glaeda-nightly"],
                         f"two busy runners that end sooner beat one that ends later: {why}")
        self.assertIn("2 busy runner(s)", why)
        runners[3]["busy"] = runners[4]["busy"] = True
        runners[0]["busy"] = runners[1]["busy"] = False
        labels, why = signing_runner.drained_runner(runners, [slot, SIDE], running=running, model=MODEL, now=NOW)
        self.assertEqual(json.loads(labels), [slot, "glaeda-runner-host72-glaeda-nightly"], why)
        self.assertNotIn("to drain", why, "a drained mini still comes first")
        tie = [runner("host81-glaeda", [SIDE], busy=True),
               runner("host81-glaeda-nightly", [slot, "glaeda-runner-host81-glaeda-nightly"]),
               runner("host80-glaeda", [SIDE], busy=True),
               runner("host80-glaeda-nightly", [slot, "glaeda-runner-host80-glaeda-nightly"])]
        both = {"host81-glaeda": started("macOS / Shell regressions", 250),
                "host80-glaeda": started("macOS / Shell regressions", 250)}
        self.assertEqual(json.loads(signing_runner.drained_runner(tie, [slot], running=both, model=MODEL,
                                                                  now=NOW)[0])[1],
                         "glaeda-runner-host80-glaeda-nightly", "a tie goes by name, so two pickers agree")
        self.assertEqual(signing_runner.member("blacksmith-runner"), "")

    def test_a_busy_runner_whose_remaining_time_is_unknown_keeps_its_mini_busy(self) -> None:
        """DRAIN_BY_REMAINING_TIME: the 2026-10-30 refusals. host72s had one busy runner (swift-test, which the model
        has no length for) and the fewest-busy pick drained it for 600 s eleven times. A busy runner with no estimate
        (no snapshot entry, an unmodelled job, one past its p90, no fresh snapshot) never lets its mini be drained."""
        slot = "glaeda-nightly-std-xcode-26.6"
        runners = [runner("host72-glaeda-2", [SIDE], busy=True),
                   runner("host72-glaeda-nightly", [slot, "glaeda-runner-host72-glaeda-nightly"]),
                   runner("host73-glaeda", [SIDE], busy=True),
                   runner("host73-glaeda-2", [SIDE], busy=True),
                   runner("host73-glaeda-nightly", [slot, "glaeda-runner-host73-glaeda-nightly"])]
        modelled = {"host73-glaeda": started("macOS / Shell regressions (1)", 260),
                    "host73-glaeda-2": started("macOS / Shell regressions (2)", 270)}
        for case, entry in (("an unmodelled job", started("macOS / swift-test", 30)),
                            ("no snapshot entry", None),
                            ("a job past its p90", started("macOS / Shell regressions", 900))):
            running = dict(modelled, **({"host72-glaeda-2": entry} if entry else {}))
            labels, why = signing_runner.drained_runner(runners, [slot, SIDE], running=running, model=MODEL, now=NOW)
            self.assertEqual(json.loads(labels), [slot, "glaeda-runner-host73-glaeda-nightly"],
                             f"{case}: the mini with one busy runner of unknown length is not the one drained: {why}")
        labels, why = signing_runner.drained_runner(runners, [slot, SIDE], running=None, model=MODEL, now=NOW)
        self.assertEqual(labels, "", why)
        self.assertIn("2 of 2 with a busy runner whose remaining time is unknown (no fresh pool snapshot)", why)
        self.assertIn("signs on Blacksmith now", why)

    def test_no_mini_that_frees_up_within_the_horizon_means_blacksmith_now(self) -> None:
        """DRAIN_BY_REMAINING_TIME: a mini is offered only when every busy runner on it finishes within
        DRAIN_HORIZON_SECONDS (2 min); past that the job signs on Blacksmith at once instead of waiting out glaeda's
        600 s drain and being refused."""
        slot = "glaeda-nightly-std-xcode-26.6"
        self.assertEqual(signing_runner.DRAIN_HORIZON_SECONDS, 120.0)
        runners = [runner("host72-glaeda", [SIDE], busy=True),
                   runner("host72-glaeda-nightly", [slot, "glaeda-runner-host72-glaeda-nightly"])]
        for ran, offered in ((180, True), (179, False), (0, False)):  # 120 s, 121 s and 300 s left
            labels, why = signing_runner.drained_runner(
                runners, [slot], running={"host72-glaeda": started("macOS / Shell regressions", ran)}, model=MODEL,
                now=NOW)
            if offered:
                self.assertEqual(json.loads(labels), [slot, "glaeda-runner-host72-glaeda-nightly"], why)
                self.assertIn("about 120 s", why)
            else:
                self.assertEqual(labels, "", f"{300 - ran} s left is past the horizon: {why}")
                self.assertIn("frees up within 120 s (0 of 1 with a busy runner whose remaining time is unknown)", why)

    def test_drain_anyway_drains_the_soonest_mini_instead_of_blacksmith(self) -> None:
        """DRAIN_ANYWAY (nightly.yml's legacy sign, Leo 2026-10-30): past the horizon, or with no estimate, the nightly
        slot on the mini that frees up soonest is still offered; known waits come before unknown ones, then the fewest
        busy runners. Without it the horizon still sends the job to Blacksmith."""
        slot = "glaeda-nightly-std-xcode-26.6"
        runners = [runner("host72-glaeda", [SIDE], busy=True),
                   runner("host72-glaeda-2", [SIDE], busy=True),
                   runner("host72-glaeda-nightly", [slot, "glaeda-runner-host72-glaeda-nightly"]),
                   runner("host73-glaeda", [SIDE], busy=True),
                   runner("host73-glaeda-nightly", [slot, "glaeda-runner-host73-glaeda-nightly"])]
        self.assertEqual(signing_runner.drained_runner(runners, [slot], running=None, model=MODEL, now=NOW)[0], "")
        labels, why = signing_runner.drained_runner(runners, [slot], running=None, model=MODEL, now=NOW,
                                                    drain_anyway=True)
        self.assertEqual(json.loads(labels), [slot, "glaeda-runner-host73-glaeda-nightly"],
                         f"no estimate anywhere: the mini with the fewest busy runners: {why}")
        self.assertIn("to drain anyway", why)
        self.assertIn("remaining time unknown", why)
        running = {"host72-glaeda": started("macOS / Shell regressions (1)", 0),  # 300 s left
                   "host72-glaeda-2": started("macOS / Shell regressions (2)", 0)}  # 300 s left
        labels, why = signing_runner.drained_runner(runners, [slot], running=running, model=MODEL, now=NOW,
                                                    drain_anyway=True)
        self.assertEqual(json.loads(labels), [slot, "glaeda-runner-host72-glaeda-nightly"],
                         f"a known wait past the horizon beats an unknown one: {why}")
        self.assertIn("about 300 s", why)
        self.assertEqual(signing_runner.drained_runner(runners, [SIDE], running=None, model=MODEL, now=NOW,
                                                       drain_anyway=True)[0], "",
                         "a side label alone is still never drained for")
        env = {"ENABLED": "1", "GITHUB_RUN_ATTEMPT": "1", "ROUTE_TOKEN": "t", "SNAPSHOT_TOKEN": "t",
               "GITHUB_REPOSITORY": "o/r", "OWNED_LABELS": slot, "DRAIN_ANYWAY": "1"}
        labels, why = signing_runner.owned_pick(env, lambda token, repo: runners, lambda url: {"jobs": []},
                                                lambda token, repo: {}, now=NOW, sleep=lambda seconds: None)
        self.assertEqual(json.loads(labels), [slot, "glaeda-runner-host73-glaeda-nightly"], why)
        jobs = _workflow("nightly.yml")["jobs"]
        step = next(s for s in jobs["find-nightly-next-recovery"]["steps"] if s.get("id") == "sign-owned")
        self.assertEqual(step["env"].get("DRAIN_ANYWAY"), "1", "the recovery sign drains a mini before Blacksmith")

    def test_signing_jobs_reach_only_the_signers_label(self) -> None:
        """On 2026-11-04 eleven sign-nightly-identity-legacy jobs queued on the std nightly label reached an M5 Ultra
        Studio's nightly slot, a mini never enrolled for signing, and GitHub delivered their secrets there. The
        signing jobs and their pickers now ask only for the signer's label, which only a trusted-only mini that runs
        no pull request job carries; the pick never names a runner without it, however idle, and an idle shared
        nightly slot is never offered in its place."""
        signing = signing_runner.SIGNER_LABEL
        self.assertEqual(signing, "mac-trusted-signing")
        runners = [runner("ultra-glaeda", [SIDE]),
                   runner("ultra-glaeda-4", ["glaeda-nightly-std-xcode-26.6", "glaeda-runner-ultra-glaeda-4"]),
                   runner("host72-glaeda", [SIDE], busy=True),
                   runner("host72-glaeda-nightly", ["glaeda-nightly-std-xcode-26.6",
                                                    "glaeda-runner-host72-glaeda-nightly"]),
                   runner("host75-glaeda-1", [signing, "glaeda-runner-host75-glaeda-1"], busy=True),
                   runner("host75-glaeda-2", [signing, "glaeda-runner-host75-glaeda-2"])]
        labels, why = signing_runner.drained_runner(runners, [signing], running=None, model=MODEL, now=NOW,
                                                    drain_anyway=True, signer_only=True)
        self.assertEqual(json.loads(labels), [signing, "glaeda-runner-host75-glaeda-2"], why)
        self.assertEqual(signing_runner.owned_pool_label(labels), signing)
        # With the signer missing, nothing is offered: the job queues on the signer's label, never a shared slot.
        labels, why = signing_runner.drained_runner(runners[:4], [signing], running=None, model=MODEL, now=NOW,
                                                    drain_anyway=True, signer_only=True)
        self.assertEqual(labels, "", why)
        # A drifted OWNED_LABELS (a shared nightly slot, a side lane) yields no pick at all in nightly.yml's pick.
        shared = ["glaeda-nightly-std-xcode-26.6", SIDE]
        labels, why = signing_runner.drained_runner(runners, shared, running=None, model=MODEL, now=NOW,
                                                    drain_anyway=True, signer_only=True)
        self.assertEqual(labels, "", why)
        env = {"ENABLED": "1", "GITHUB_RUN_ATTEMPT": "1", "ROUTE_TOKEN": "t", "SNAPSHOT_TOKEN": "t",
               "GITHUB_REPOSITORY": "o/r", "OWNED_LABELS": " ".join(shared), "DRAIN_ANYWAY": "1"}
        labels, why = signing_runner.owned_pick(env, lambda token, repo: runners, lambda url: {"jobs": []},
                                                lambda token, repo: {}, now=NOW, sleep=lambda seconds: None,
                                                signer_only=True)
        self.assertEqual(labels, "", why)
        for valid_signing in signing_runner.SIGNER_LABELS:
            self.assertTrue(signing_runner.signing_route_label(valid_signing), valid_signing)
        for label in ("glaeda-trusted-next-signing-2", "mac-trusted-signing-2", "glaeda-nightly-std-xcode-26.6", SIDE, "glaeda-std-xcode-26.6"):
            self.assertFalse(signing_runner.signing_route_label(label), label)
        jobs = _workflow("nightly.yml")["jobs"]
        routes = set(signing_runner.SIGNER_LABELS)  # a literal: no variable chooses the label
        for job, step_id in (("find-nightly-next-recovery", "sign-owned"),):
            with self.subTest(job=job):
                step = next(s for s in jobs[job]["steps"] if s.get("id") == step_id)
                self.assertIn(step["env"]["OWNED_LABELS"], routes)
        for name in signing_runner.SIGNING_JOBS["nightly.yml"]:
            with self.subTest(job=name):
                runs_on = runs_on_text(jobs[name])
                self.assertIsNotNone(runs_on, "runs-on has a matrix value nothing resolves")
                # republish-nightly-deltas's signer arm sat behind vars.NIGHTLY_NEXT_REPUBLISH_ON_SIGNER, set nowhere;
                # #75070 folded it out, so it runs only on the one-job JIT VM and reaches no owned Mac at all.
                if not owned_route(jobs, jobs[name]):
                    continue
                self.assertTrue(runs_on.rstrip(" }").endswith(tuple(f"'{lbl}'" for lbl in signing_runner.SIGNER_LABELS)),
                                runs_on)
                for shared in ("CI_NIGHTLY_NEXT_BUILD_RUNNER", "CI_SIDE_LANE_RUNNER", "CI_NIGHTLY_SIGNING_POOL",
                               "CI_NIGHTLY_SIGN_RUNNER", "glaeda-nightly-std",
                               "glaeda-std-xcode", "glaeda-side-"):
                    self.assertNotIn(shared, runs_on)

    def test_owned_pick_drains_only_from_a_fresh_pool_snapshot(self) -> None:
        """owned_pick reads `running` from the queue janitor's pool snapshot (no new GitHub polling) and passes it on
        only when it is at most DRAIN_SNAPSHOT_MAX_MINUTES old; an older or unreadable one leaves every busy runner
        unknown, so nothing is drained."""
        slot = "glaeda-nightly-std-xcode-26.6"
        runners = [runner("host72-glaeda", [SIDE], busy=True),
                   runner("host72-glaeda-nightly", [slot, "glaeda-runner-host72-glaeda-nightly"])]
        env = {"ENABLED": "1", "GITHUB_RUN_ATTEMPT": "1", "ROUTE_TOKEN": "t", "SNAPSHOT_TOKEN": "t",
               "GITHUB_REPOSITORY": "o/r",
               "OWNED_LABELS": f"{slot} {SIDE}"}

        def snap(age_minutes: float) -> dict:
            return {"generated_at": (NOW - dt.timedelta(minutes=age_minutes)).strftime("%Y-%m-%dT%H:%M:%SZ"),
                    "pools": {}, "running": {"host72-glaeda": started("macOS / Shell regressions", 250)}}

        def pick(read_snapshot: Any) -> tuple[str, str]:
            return signing_runner.owned_pick(env, lambda token, repo: runners, lambda url: {"jobs": []},
                                             read_snapshot, now=NOW, sleep=lambda seconds: None)

        model = signing_runner.warm_distance.load_model
        signing_runner.warm_distance.load_model = lambda *a, **k: MODEL
        try:
            labels, why = pick(lambda token, repo: snap(5))
            self.assertEqual(json.loads(labels), [slot, "glaeda-runner-host72-glaeda-nightly"], why)
            for stale in (lambda token, repo: snap(16), lambda token, repo: {}):
                labels, why = pick(stale)
                self.assertEqual(labels, "", why)
                self.assertIn("no fresh pool snapshot", why)
        finally:
            signing_runner.warm_distance.load_model = model

    def test_owned_pick_is_off_unless_enabled_on_attempt_one_with_a_token(self) -> None:
        runners = [runner("host72-glaeda", [SIDE, "glaeda-runner-host72-glaeda"])]
        env = {"ENABLED": "1", "ROUTE_TOKEN": "t", "GITHUB_REPOSITORY": "manaflow-ai/cmux", "OWNED_LABELS": SIDE,
               "GITHUB_RUN_ATTEMPT": "1"}
        read = lambda token, repo: runners  # noqa: E731
        held: list[dict] = []  # signing jobs now running on an owned Mac, as the jobs API lists them

        run_status = ["in_progress"]

        def jobs(path: str) -> dict:
            if not path.endswith("&page=1"):
                return {}  # every listing here fits one page
            if "/runs?" in path:
                return {"workflow_runs": [{"id": 7}] if "nightly.yml" in path and f"status={run_status[0]}&" in path
                        else []}
            return {"jobs": held}

        self.assertTrue(signing_runner.owned_pick(env, read, jobs)[0])
        for change in ({"ENABLED": ""}, {"ENABLED": "0"}, {"GITHUB_RUN_ATTEMPT": "2"}, {"ROUTE_TOKEN": ""}):
            with self.subTest(change):
                self.assertEqual(signing_runner.owned_pick({**env, **change}, read, jobs)[0], "")
        # A workflow that picks again on a re-run and reads it only there (nightly.yml's legacy sign) opts in.
        self.assertTrue(signing_runner.owned_pick({**env, "GITHUB_RUN_ATTEMPT": "3", "PICK_ON_RERUN": "1"}, read,
                                                  jobs)[0])
        self.assertEqual(signing_runner.owned_pick({**env, "GITHUB_RUN_ATTEMPT": "3", "PICK_ON_RERUN": "0"}, read,
                                                   jobs)[0], "")
        self.assertEqual(signing_runner.owned_pick(env, read)[0], "", "no actions: read token: no owned Mac")

        def broken(token: str, repo: str) -> list:
            raise RuntimeError("403")

        self.assertEqual(signing_runner.owned_pick(env, broken, jobs)[0], "")

        def unreadable(path: str) -> dict:
            raise RuntimeError("403")

        self.assertEqual(signing_runner.owned_pick(env, read, unreadable)[0], "", "an uncounted cap fails closed")
        # At most one mini is held for signing: a signing job already pinned to an owned runner leaves none.
        held.append({"name": "build-sign-notarize-nightly", "status": "in_progress",
                     "labels": [SIDE, "glaeda-runner-host73-glaeda-3"]})
        owned, why = signing_runner.owned_pick(env, read, jobs)
        self.assertEqual(owned, "", why)
        self.assertIn("already hold an owned Mac", why)
        held[0]["labels"] = [SIDE]  # publication controls use the shared pool label, without a runner pin
        owned, why = signing_runner.owned_pick(env, read, jobs)
        self.assertEqual(owned, "", why)
        self.assertIn("already hold an owned Mac", why)
        held[0]["labels"] = [SIDE, "glaeda-runner-host73-glaeda-3"]
        for status in ("waiting", "pending", "requested"):  # every unfinished run status a started run can have
            with self.subTest(run_status=status):
                run_status[0] = status
                self.assertEqual(signing_runner.owned_pick(env, read, jobs)[0], "")
        run_status[0] = "queued"  # no job of a queued run has started, so none carries a pin: never read
        self.assertTrue(signing_runner.owned_pick(env, read, jobs)[0])
        reads: list[str] = []
        signing_runner.owned_signing_jobs(lambda path: reads.append(path) or {})
        self.assertFalse([path for path in reads if "status=queued" in path],
                         "over 100 queued runs failed every pick closed (runs 40897459413, 40905688542)")
        run_status[0] = "in_progress"
        fails = [502]

        def flaky(path: str) -> dict:
            if fails:
                import urllib.error  # noqa: PLC0415
                raise urllib.error.HTTPError(path, fails.pop(), "Bad Gateway", {}, None)
            return jobs(path)

        kept = list(held)
        held.clear()
        self.assertTrue(signing_runner.owned_pick(env, read, flaky)[0], "one 502 is retried, and the count goes on")
        self.assertEqual(fails, [])
        fails[:] = [404]
        self.assertEqual(signing_runner.owned_pick(env, read, flaky)[0], "", "a 4xx is not retried: fails closed")
        fails[:] = [502, 502, 502]
        self.assertEqual(signing_runner.owned_pick(env, read, flaky)[0], "", "persistent 5xx fails closed")
        held[:] = kept

        def lagging(path: str) -> dict:  # total_count ahead of what is listed: the pages are what counts
            if not path.endswith("&page=1"):
                return {}
            if "/runs?" in path:
                return {"total_count": 101, "workflow_runs": [{"id": 7}]}
            return {"total_count": 3, "jobs": []}

        self.assertTrue(signing_runner.owned_pick(env, read, lagging)[0], "total_count is never trusted")

        pinned = {"name": "build-sign-notarize-nightly", "status": "in_progress",
                  "labels": [SIDE, "glaeda-runner-host73-glaeda-3"]}

        def short_then_runs(path: str) -> dict:  # a short first page of runs, the held one on page 2
            if "/runs?" in path and "nightly.yml" in path and "status=in_progress" in path:
                return {"workflow_runs": [{"id": 7}] if path.endswith("&page=1") else
                        [{"id": 8}] if path.endswith("&page=2") else []}
            if "/runs?" in path:
                return {}
            return {"jobs": [pinned] if "/runs/8/" in path and path.endswith("&page=1") else []}

        self.assertEqual(signing_runner.owned_pick(env, read, short_then_runs)[0], "",
                         "a held job on a later page of runs is counted, however short page 1 is")

        def short_then_jobs(path: str) -> dict:  # a short first page of jobs, the held one on page 2
            if "/runs?" in path:
                return {"workflow_runs": [{"id": 7}]} if ("nightly.yml" in path and "status=in_progress" in path
                                                           and path.endswith("&page=1")) else {}
            return {"jobs": [{"name": "decide", "status": "completed"}] if path.endswith("&page=1") else
                    [pinned] if path.endswith("&page=2") else []}

        self.assertEqual(signing_runner.owned_pick(env, read, short_then_jobs)[0], "",
                         "so is one on a later page of a run's jobs")

        def endless(path: str) -> dict:
            return {"workflow_runs": [{"id": 7}]} if "/runs?" in path else {"jobs": []}

        self.assertEqual(signing_runner.owned_pick(env, read, endless)[0], "",
                         f"a listing past {signing_runner.MAX_PAGES} pages fails closed")
        order: list[str] = []
        signing_runner.owned_pick(env, lambda t, r: order.append("runners") or runners,
                                  lambda path: order.append("jobs") or jobs(path))
        self.assertEqual(order[0], "runners", "the runners are read before the signing jobs are counted")
        held[0]["labels"] = ["blacksmith-6vcpu-macos-26"]  # on Blacksmith: it holds no mini
        self.assertTrue(signing_runner.owned_pick(env, read, jobs)[0])
        held[0].update({"name": "verify-signed-nightly", "labels": [SIDE, "glaeda-runner-host73-glaeda-3"]})
        self.assertTrue(signing_runner.owned_pick(env, read, jobs)[0], "only a signing job counts")
        held[0].update({"name": "build-sign-notarize-nightly (arm64)", "status": "completed"})
        self.assertTrue(signing_runner.owned_pick(env, read, jobs)[0], "a finished one holds nothing")
        held[0]["status"] = "queued"
        self.assertEqual(signing_runner.owned_pick(env, read, jobs)[0], "", "a matrix leg counts by its job id")
        held.clear()
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "out"
            self.assertEqual(signing_runner.main({**env, "GITHUB_OUTPUT": os.fspath(output)}, ["owned"], read,
                                                 jobs), 0)
            # nightly's `owned` pick offers only the signer's label, and none of these runners carries it
            self.assertEqual(output.read_text(), 'owned=\nowned_pool=\n')
            output.unlink()
            self.assertEqual(signing_runner.main({**env, "GITHUB_OUTPUT": os.fspath(output), "ENABLED": "0"}, [],
                                                 read, jobs, lambda t, r: None), 0)
            values = dict(line.split("=", 1) for line in output.read_text().splitlines())
            self.assertEqual(values["owned"], "")
            self.assertTrue(values["runner"].startswith("blacksmith-"))
            self.assertTrue(values["alternate"].startswith("blacksmith-"))
            # No pool snapshot: the Blacksmith pick is unverified and says so, and takes the size with the
            # most slots rather than vars.MACOS_RUNNER_26 unchecked (HQ#5168).
            self.assertEqual(values["placement"], "unverified")
            self.assertEqual((values["runner"], values["alternate"]),
                             ("blacksmith-6vcpu-macos-26", "blacksmith-12vcpu-macos-26"))
            output.unlink()
            fresh = {"generated_at": "2099-01-01T00:00:00Z", "pools": {}}
            self.assertEqual(signing_runner.main({**env, "GITHUB_OUTPUT": os.fspath(output), "ENABLED": "0",
                                                  "CANDIDATE": "blacksmith-12vcpu-macos-26", "SNAPSHOT_TOKEN": "s"}, [], read, jobs,
                                                 lambda t, r: fresh,
                                                 dt.datetime(2099, 1, 1, 0, 1, tzinfo=dt.timezone.utc)), 0)
            values = dict(line.split("=", 1) for line in output.read_text().splitlines())
            self.assertEqual((values["runner"], values["placement"]), ("blacksmith-12vcpu-macos-26", "verified"))
            # Both picks share one bounded snapshot read (DRAIN_BY_REMAINING_TIME adds no GitHub read), and a read
            # that fails is kept as well: the Blacksmith pick never retries what the owned pick could not read.
            for result in (fresh, None):
                reads: list[str] = []

                def snapshot(token: str, repo: str) -> Any:
                    reads.append(token)
                    if result is None:
                        raise RuntimeError("HTTP Error 502: Bad Gateway")
                    return result

                output.unlink()
                self.assertEqual(signing_runner.main({**env, "GITHUB_OUTPUT": os.fspath(output),
                                                      "SNAPSHOT_TOKEN": "s"}, [], read, jobs, snapshot,
                                                     dt.datetime(2099, 1, 1, 0, 1, tzinfo=dt.timezone.utc),
                                                     lambda seconds: None), 0)
                self.assertEqual(len(reads), 1 if result else signing_runner.blacksmith_picker.SNAPSHOT_READS,
                                 "one bounded read for the owned and the Blacksmith pick")

    def test_owned_signing_cap_scales_with_online_dedicated_signers(self) -> None:
        """Multiple online trusted signing minis allow concurrent signing jobs up to their count, while shared PR
        minis without SIGNER_LABELS stay capped at MAX_OWNED_SIGNING (1)."""
        shared_only = [runner("host72-glaeda", [SIDE, "glaeda-runner-host72-glaeda"])]
        self.assertEqual(signing_runner.owned_signing_cap(shared_only), signing_runner.MAX_OWNED_SIGNING)

        signer_label = signing_runner.SIGNER_LABEL
        alt_signer_label = next(lbl for lbl in signing_runner.SIGNER_LABELS if lbl != signer_label)
        runners = [
            runner("host72-glaeda", [signer_label, "glaeda-runner-host72-glaeda"], busy=True),
            runner("host72-glaeda-1", [signer_label, "glaeda-runner-host72-glaeda-1"], busy=False),
            runner("host73-glaeda", [signer_label, "glaeda-runner-host73-glaeda"], busy=True),
            runner("host74-glaeda", [alt_signer_label, "glaeda-runner-host74-glaeda"], busy=False),
            runner("host75-glaeda", [signer_label, alt_signer_label, "glaeda-runner-host75-glaeda"], busy=False),
            runner("host76-glaeda", [signer_label, "glaeda-runner-host76-glaeda"], status="offline"),
        ]
        self.assertEqual(signing_runner.owned_signing_cap(runners), 4)

        env = {"ENABLED": "1", "ROUTE_TOKEN": "t", "SNAPSHOT_TOKEN": "s", "GITHUB_REPOSITORY": "manaflow-ai/cmux",
               "OWNED_LABELS": f"{signer_label} {alt_signer_label}", "GITHUB_RUN_ATTEMPT": "1"}
        read = lambda token, repo: runners  # noqa: E731
        held = [
            {"name": "nightly-next-one", "status": "in_progress", "labels": [signer_label, "glaeda-runner-host72-glaeda"]},
            {"name": "nightly-next-pkg", "status": "in_progress", "labels": [signer_label, "glaeda-runner-host73-glaeda"]},
            {"name": "sign-live-code-variant", "status": "in_progress", "labels": [alt_signer_label, "glaeda-runner-host74-glaeda"]},
        ]

        def jobs(path: str) -> dict:
            if not path.endswith("&page=1"):
                return {}
            if "/runs?" in path:
                return {"workflow_runs": [{"id": 9}] if "nightly.yml" in path and "status=in_progress&" in path else []}
            return {"jobs": held}

        owned, why = signing_runner.owned_pick(env, read, jobs, signer_only=True)
        self.assertTrue(owned, f"3 held across 4 online signers should still admit the 4th: {why}")
        self.assertIn("host74-glaeda", owned)

        held.append({"name": "nightly-next-deltas", "status": "in_progress", "labels": [signer_label, "glaeda-runner-host75-glaeda"]})
        owned, why = signing_runner.owned_pick(env, read, jobs, signer_only=True)
        self.assertEqual(owned, "", why)
        self.assertIn("4 signing job(s) already hold an owned Mac (at most 4 at once)", why)

    def test_the_cap_counts_every_signing_job_glaeda_holds_the_mini_for(self) -> None:
        """signing_runner.SIGNING_JOBS names the jobs by display name; each names exactly one job (or, for a
        PENDING_IN_CMUX entry, none yet), and this file's SIGNING_JOBS is read from it rather than kept beside it."""
        self.assertEqual(UNRESOLVED_SIGNING_JOBS, [])
        listed = sum(len(names) for names in signing_runner.SIGNING_JOBS.values())
        self.assertEqual(len(SIGNING_JOBS), listed - len(ABSENT_PENDING_JOBS))
        # Sanity: a parser regression that emptied the derived set would empty every check that reads it.
        self.assertLessEqual({("release.yml", "build-sign-notarize"), ("nightly.yml", "build-sign-notarize-nightly"),
                              ("cmux-next-dev-daily.yml", "sign")}, SIGNING_JOBS)


class PendingInCmuxTests(unittest.TestCase):
    """A pending entry may be absent from the tree; nothing else may, and a present one is held to every rule."""

    def _resolve(self, extra: dict, pending: dict) -> tuple[set, list, list]:
        saved = dict(signing_runner.SIGNING_JOBS)
        try:
            for workflow, names in extra.items():
                signing_runner.SIGNING_JOBS[workflow] = tuple(signing_runner.SIGNING_JOBS.get(workflow, ())) + names
            return picker_signing_jobs(pending)
        finally:
            signing_runner.SIGNING_JOBS.clear()
            signing_runner.SIGNING_JOBS.update(saved)

    def test_an_absent_unpended_entry_is_still_unresolved(self) -> None:
        _, unresolved, _ = self._resolve({"nightly.yml": ("no-such-signer-job",)}, {})
        self.assertIn("nightly.yml 'no-such-signer-job': names 0 jobs, not 1", unresolved)

    def test_an_absent_pending_entry_is_skipped_not_admitted(self) -> None:
        found, unresolved, absent = self._resolve({"nightly.yml": ("no-such-signer-job",)},
                                                  {("nightly.yml", "no-such-signer-job"): "cmux#0"})
        self.assertNotIn("nightly.yml 'no-such-signer-job': names 0 jobs, not 1", unresolved)
        self.assertEqual(absent[-1:], [("nightly.yml", "no-such-signer-job")])
        self.assertNotIn(("nightly.yml", "no-such-signer-job"), found)

    def test_a_present_pending_entry_is_checked_like_any_other(self) -> None:
        """Pending only excuses absence: a pended job in the tree joins SIGNING_JOBS, so the claim-gate checks run."""
        # Keep the real pending entries: a SIGNING_JOBS entry pended on its cmux PR and not yet in the tree would
        # otherwise read as unresolved here and differ from UNRESOLVED_SIGNING_JOBS.
        pended = {**PENDING_IN_CMUX, ("release.yml", "build-sign-notarize"): "cmux#0"}
        found, unresolved, absent = self._resolve({}, pended)
        self.assertIn(("release.yml", "build-sign-notarize"), found)
        self.assertIn(("release.yml", "build-sign-notarize"), GLAEDA_EXCLUSIVE_JOBS)
        self.assertNotIn(("release.yml", "build-sign-notarize"), absent)
        self.assertEqual(unresolved, UNRESOLVED_SIGNING_JOBS)


class GlaedaExclusiveClassTests(unittest.TestCase):
    """GLAEDA_EXCLUSIVE_JOBS is glaeda's own hook list, and rule 7a's owned route is proven for every entry.

    check() above covers the entries that make a keychain or hold a Sparkle key.  promote-nightly-next makes
    neither, so signing_job() skips it there; these cases hold its claim gate, its claim script before the
    release App key and its empty job env, which is what the keychain guard's rule 7a relies on."""

    EXTRA = {("nightly.yml", "promote-nightly-next"), ("nightly.yml", "promote-nightly-next-acked"),
             ("nightly.yml", "nightly-next-hedge")}

    def test_the_list_is_the_picker_jobs_plus_the_promote_job(self) -> None:
        self.assertEqual(SIGNING_JOBS - GLAEDA_EXCLUSIVE_JOBS, set())
        self.assertEqual(GLAEDA_EXCLUSIVE_JOBS - SIGNING_JOBS, self.EXTRA)

    def test_every_entry_claims_the_whole_mac_before_its_credential(self) -> None:
        documents = workflows()
        for workflow, job_id in sorted(GLAEDA_EXCLUSIVE_JOBS):
            label = f"{workflow} {job_id}"
            document = dotted(documents[workflow])
            job = (document.get("jobs") or {})[job_id]
            with self.subTest(job=label):
                steps = [step for step in keychain_guard.inline_step_scripts(job).get("steps") or []
                         if isinstance(step, dict)]
                gate = steps[0] if steps else {}
                self.assertEqual(gate.get("id"), CLAIM_GATE_ID, "the first step must be the claim gate")
                self.assertIn(str(gate.get("run", "")).strip(), claim_gates_for(workflow))
                self.assertEqual(set(gate) - {"name", "run", "shell", "id"}, set())
                self.assertFalse(reads_any_secret(document.get("env") or {}))
                self.assertTrue(keychain_guard.claim_gated(label, job), "rule 7a must hold for this job")
                claim = [index for index, step in enumerate(steps)
                         if keychain_guard.runs_the_claim_script(step)]
                self.assertTrue(claim, f"{label}: no step's run: is a CLAIM_COMMANDS line")
                # owned_route_failures() also refuses a conditional claim, which rule 7a's jobs must not have.
                # cmux-next-dev-daily's sign is in the class but takes no owned route through
                # OWNED_ROUTE_VARIABLES, and its claim carries the `if` that skips its whole body with no
                # source artifact (the unconditional first-step gate is what fails it); so it is held only to
                # the rules above, as check() above already holds it.
                runs_on = runs_on_text(job)
                self.assertIsNotNone(runs_on, f"{label}: runs-on has a matrix value nothing resolves")
                runs_on = keychain_guard.strip_literal_selectors(runs_on)
                owned = any((m.group(1) or m.group(2)).upper() in keychain_guard.OWNED_ROUTE_VARIABLES
                            for m in keychain_guard.RUNNER_VARIABLE.finditer(runs_on))
                if owned:
                    self.assertEqual(keychain_guard.owned_route_failures(label, job), [])
                    self.assertFalse(str(steps[claim[0]].get("if", "")).strip(),
                                     f"{label}: takes an owned route, so its claim runs unconditionally")


class ClassificationTests(unittest.TestCase):
    """GLAEDA_EXCLUSIVE_JOBS and SIGNING_JOBS are glaeda's and the picker's choices, so they stay lists; but every job
    with the trait each one is about is in it or named, with a reason, in its exempt set. The class #36559 hit
    (a job split out and nobody lists it) fails here instead of slipping past check() and the cap."""

    def test_every_job_with_the_trait_is_classified(self) -> None:
        failures, exclusive, picked = classification_failures(workflows())
        self.assertEqual(failures, [])
        self.assertGreaterEqual(exclusive, len(GLAEDA_EXCLUSIVE_JOBS), "the trait scan found too few jobs")
        # Two jobs read the owned pick since #70590 and #70704 moved sign-live-code-variant, nightly-next-one and
        # nightly-next-deltas to any glaeda-trusted-next-signing runner (they read no signer pin).
        self.assertGreaterEqual(picked, 2, "no job reads the owned pick: is this the right tree?")

    @staticmethod
    def _with(documents: dict, workflow: str, name: str, job: dict) -> dict:
        # Only copy the single modified workflow entry instead of deep-copying all ~350 workflows.
        updated_doc = dict(documents[workflow])
        updated_jobs = dict(updated_doc["jobs"])
        updated_jobs[name] = job
        updated_doc["jobs"] = updated_jobs
        return {**documents, workflow: updated_doc}

    def test_a_new_job_with_the_trait_and_no_entry_is_named(self) -> None:
        documents = workflows()
        base = copy.deepcopy(documents["release.yml"]["jobs"]["build-sign-notarize"])
        # A copy of an owned-routed signing job under a new id: the claim gate and the owned pick, on no list.
        found, _, _ = classification_failures(self._with(documents, "release.yml", "sign-split-fixture", base))
        named = [why for why in found if why.startswith("release.yml sign-split-fixture:")]
        self.assertTrue(any("not in GLAEDA_EXCLUSIVE_JOBS" in why for why in named), found)
        self.assertTrue(any("not in signing_runner.SIGNING_JOBS" in why for why in named), found)
        self.assertEqual(len(found), len(named), found)
        # No gate and no claim, only a Sparkle key on the trusted signer's literal label.
        bare = {"runs-on": "${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || 'glaeda-trusted-next-signing' }}",
                "steps": [{"run": "sign", "env": {"KEY": "${{ secrets.NIGHTLY_SPARKLE_PRIVATE_KEY }}"}}]}
        found, _, _ = classification_failures(self._with(documents, "nightly.yml", "sparkle-fixture", bare))
        self.assertEqual(found, ["nightly.yml sparkle-fixture: holds a signing secret on a route to an owned Mac but "
                                 "is not in GLAEDA_EXCLUSIVE_JOBS (add it there and to glaeda's SIGNING_JOBS) or "
                                 "EXCLUSIVE_EXEMPT with a reason"])

    def test_an_unlisted_job_reading_its_secret_by_index_or_in_lowercase_is_named(self) -> None:
        """Codex: an unlisted job got through with `${{ secrets['SENTRY_AUTH_TOKEN'] }}`. The trait is read through
        tests/workflow_jobs.py, so secrets['X'], secrets["X"], a lowercase name and toJSON(secrets) are all secrets."""
        documents = workflows()
        route = "${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || 'glaeda-trusted-next-signing' }}"
        for form, value in (("single bracket", "${{ secrets['NIGHTLY_SPARKLE_PRIVATE_KEY'] }}"),
                            ("double bracket", '${{ secrets["APPLE_CERTIFICATE_BASE64"] }}'),
                            ("lowercase", "${{ Secrets.apple_certificate_password }}"),
                            ("whole context", "${{ toJSON(secrets) }}")):
            with self.subTest(form=form):
                job = {"runs-on": route, "steps": [{"run": "sign", "env": {"KEY": value}}]}
                found, _, _ = classification_failures(self._with(documents, "nightly.yml", "bracket-fixture", job))
                self.assertEqual(found, ["nightly.yml bracket-fixture: holds a signing secret on a route to an owned "
                                         "Mac but is not in GLAEDA_EXCLUSIVE_JOBS (add it there and to glaeda's "
                                         "SIGNING_JOBS) or EXCLUSIVE_EXEMPT with a reason"])

    @staticmethod
    def _with_workflow_env_secret(documents: dict) -> dict:
        """Every workflow document, plus one workflow whose top-level env reads a Sparkle key and whose one job, on
        the trusted signer's label, names no secret itself. GitHub hands the workflow env to the job."""
        route = "${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || 'glaeda-trusted-next-signing' }}"
        workflow = workflow_jobs.inheriting({
            "on": "workflow_dispatch", "env": {"KEY": "${{ secrets.NIGHTLY_SPARKLE_PRIVATE_KEY }}"},
            "jobs": {"sign-env-fixture": {"runs-on": route, "steps": [{"run": "sign"}]}}})
        return {**documents, "env-fixture.yml": workflow}

    def test_an_unlisted_job_inheriting_a_workflow_env_secret_is_named(self) -> None:
        """Codex: a workflow-level `env: KEY: ${{ secrets.X }}` is inherited by every job, but the guard saw only the
        job's own mapping. workflow_jobs gives each job its effective secrets (workflow env, job env, steps)."""
        found, _, _ = classification_failures(self._with_workflow_env_secret(workflows()))
        self.assertEqual(found, ["env-fixture.yml sign-env-fixture: holds a signing secret on a route to an owned Mac "
                                 "but is not in GLAEDA_EXCLUSIVE_JOBS (add it there and to glaeda's SIGNING_JOBS) or "
                                 "EXCLUSIVE_EXEMPT with a reason"])

    def test_a_listed_job_inheriting_a_workflow_env_secret_stays_green(self) -> None:
        from unittest import mock
        listed = GLAEDA_EXCLUSIVE_JOBS | {("env-fixture.yml", "sign-env-fixture")}
        with mock.patch(f"{__name__}.GLAEDA_EXCLUSIVE_JOBS", listed):
            found, _, _ = classification_failures(self._with_workflow_env_secret(workflows()))
        self.assertEqual(found, [])

    def test_an_unlisted_job_reading_the_owned_pick_and_its_secrets_by_index_is_named(self) -> None:
        """signing_runner.SIGNING_JOBS' fixture: the owned pick read by index (needs['x'].outputs['y']) is the same
        read, and its secrets by bracket are the same secrets, so the cap list names the job too."""
        documents = workflows()
        base = copy.deepcopy(documents["release.yml"]["jobs"]["build-sign-notarize"])
        base = keychain_guard.bracketed(base)
        base["runs-on"] = re.sub(r"needs\.([\w-]+)\.outputs\.([\w-]+)", r"needs['\1'].outputs['\2']", workflow_jobs.single_runs_on(base))
        found, _, _ = classification_failures(self._with(documents, "release.yml", "sign-split-fixture", base))
        self.assertTrue(any(why.startswith("release.yml sign-split-fixture:") and "not in GLAEDA_EXCLUSIVE_JOBS" in why
                            for why in found), found)
        self.assertTrue(any(why.startswith("release.yml sign-split-fixture:")
                            and "not in signing_runner.SIGNING_JOBS" in why for why in found), found)

    def test_a_listed_job_added_to_the_whole_tree_stays_green(self) -> None:
        """The fixtures add one job to every workflow document; one that is on its list leaves the guard green."""
        documents = workflows()
        twin = copy.deepcopy(documents["release.yml"]["jobs"]["build-sign-notarize-blacksmith"])
        self.assertEqual(classification_failures(self._with(documents, "release.yml",
                                                            "build-sign-notarize-blacksmith", twin))[0], [])

    def test_an_exempt_twin_that_can_reach_an_owned_mac_is_named(self) -> None:
        documents = workflows()
        twin = copy.deepcopy(documents["release.yml"]["jobs"]["build-sign-notarize-blacksmith"])
        [twin["runs-on"]] = workflow_jobs.runs_on_cells(documents["release.yml"]["jobs"]["build-sign-notarize"])
        found, _, _ = classification_failures(self._with(documents, "release.yml", "build-sign-notarize-blacksmith", twin))
        self.assertTrue(any(why.startswith("release.yml build-sign-notarize-blacksmith: in EXCLUSIVE_EXEMPT")
                            and "can reach an owned Mac" in why for why in found), found)

    def test_with_isolates_modified_workflow_and_dotted_fast_path_matches_regex(self) -> None:
        base = {"a.yml": {"jobs": {"j1": {"runs-on": "ubuntu-24.04"}}}, "b.yml": {"jobs": {"j2": {"runs-on": "macos-26"}}}}
        added = {"runs-on": "${{ needs['pick'].outputs['runner'] }}"}
        mutated = self._with(base, "a.yml", "j_new", added)
        self.assertIn("j_new", mutated["a.yml"]["jobs"])
        self.assertNotIn("j_new", base["a.yml"]["jobs"])
        self.assertIs(mutated["b.yml"], base["b.yml"])
        self.assertEqual(dotted("plain string"), "plain string")
        self.assertEqual(dotted(added)["runs-on"], "${{ needs.pick.outputs.runner }}")

    def test_every_exempt_entry_gives_a_reason(self) -> None:
        for key, reason in {**EXCLUSIVE_EXEMPT, **OWNED_PICK_EXEMPT}.items():
            self.assertTrue(reason.strip(), key)


class ClaimInvocationTests(unittest.TestCase):
    """The claim is proven only by a verbatim CLAIM_COMMANDS line, never by text that resembles one.

    A regex over shell text cannot tell that the script runs, runs unconditionally, runs the real script, and
    fails the job when it fails. Two review rounds found bypasses of exactly that kind, so detection is now
    whole-text equality against a small reviewed set, as CLAIM_GATE already is. FAKE is the adversarial list:
    every way a line can look like it runs the script without unconditionally running that script."""

    # Each real call site in the tree, and the only forms accepted.
    REAL = (
        CLAIM,
        f"./{CLAIM}",
        f"bash {CLAIM}",
        f"bash .nightly-signing-control/{CLAIM}",
        f"bash .publish-tooling/{CLAIM}",
        f"  bash {CLAIM}  ",            # surrounding whitespace only
        f"bash {CLAIM}\n",              # YAML block scalar's trailing newline
    )
    FAKE = {
        # Round 2: the path present as text, never as a command.
        "a comment": f"# bash {CLAIM}",
        "an indented comment": f"  #   {CLAIM}",
        "an echo argument": f"echo {CLAIM}",
        "a printf argument": f"printf '%s\\n' {CLAIM}",
        "inside a quoted string": f"echo 'the first step checks that claim ({CLAIM})'",
        "a quoted assignment": f'CLAIM_SCRIPT="{CLAIM}"',
        "a step-summary line": f'echo "ran {CLAIM}" >> "$GITHUB_STEP_SUMMARY"',
        "read, not run": f"grep -q claim {CLAIM} || exit 1",
        # Round 3, F1: control flow, so the claim may not run or its failure is swallowed.
        "an if that is never taken": f"if false; then bash {CLAIM}; fi",
        "a conditional claim": f'if [ -n "${{OWNED:-}}" ]; then bash {CLAIM}; fi',
        "a swallowed failure": f"bash {CLAIM} || true",
        "a swallowed failure, exiting 0": f"bash {CLAIM} || exit 0",
        "a swallowed failure, echoing": f'bash {CLAIM} || echo "no claim"',
        "errexit turned off first": f"set +e\nbash {CLAIM}",
        "backgrounded, never waited on": f"bash {CLAIM} &",
        "negated": f"! bash {CLAIM}",
        "in a subshell whose failure is dropped": f"( bash {CLAIM} ) || true",
        "sequenced after a true": f"bash {CLAIM}; true",
        "right-hand side of &&": f'[ -d /Users/Shared/cmux-build-fleet ] && bash {CLAIM}',
        "in a loop that may not run": f"for _ in $NOTHING; do bash {CLAIM}; done",
        "in a while that may not run": f"while [ -n \"$FLAG\" ]; do bash {CLAIM}; done",
        "in a case arm": f"case \"$RUNNER_NAME\" in *-glaeda) bash {CLAIM} ;; esac",
        "deferred to a trap": f"trap 'bash {CLAIM}' EXIT\necho held",
        "defined but never called": f"claim() {{ bash {CLAIM}; }}\necho held",
        "written to a file by a heredoc": f"cat <<'EOF' > /tmp/c\nbash {CLAIM}\nEOF",
        "piped into another shell's stdin": f"echo 'held' | bash {CLAIM}",
        # Round 3, F2: a different script that merely ends with the same name.
        "a fake directory prefix": f"bash evil/{CLAIM}",
        "a nested fake prefix": f"bash tools/vendor/{CLAIM}",
        "an absolute path": f"bash /tmp/{CLAIM}",
        "a parent-directory escape": f"bash ../../../{CLAIM}",
        "a dot-slash fake prefix": f"./evil/{CLAIM}",
        # Round 2: a longer file name that starts with the real one.
        "a backup copy": f"bash {CLAIM}.bak",
        "no separator before a suffix": f"bash {CLAIM}im",
        # The bare form is accepted, so every trick above is re-checked without an interpreter in front.
        "a bare fake prefix": f"evil/{CLAIM}",
        "a bare nested fake prefix": f"tools/vendor/{CLAIM}",
        "a bare absolute path": f"/tmp/{CLAIM}",
        "a bare parent-directory escape": f"../../../{CLAIM}",
        "a bare sibling of the same name": f"a/{CLAIM}",
        "a bare call with an argument": f"{CLAIM} --skip",
        "a bare swallowed failure": f"{CLAIM} || true",
        "a bare backgrounded call": f"{CLAIM} &",
        "a bare call inside an if": f"if false; then {CLAIM}; fi",
        "a bare chained call": f"true && {CLAIM}",
        "a bare sequenced call": f"{CLAIM}; true",
        "a bare backup copy": f"{CLAIM}.bak",
        # Other interpreters: the text would not run as shell at all.
        "run by a non-bash shell": None,
    }

    def test_every_real_invocation_counts(self) -> None:
        for run in self.REAL:
            with self.subTest(run=run):
                self.assertTrue(keychain_guard.runs_the_claim_script({"run": run}))

    def test_no_lookalike_counts(self) -> None:
        for why, run in self.FAKE.items():
            if run is None:
                continue
            with self.subTest(faked_as=why):
                self.assertFalse(keychain_guard.runs_the_claim_script({"run": run}),
                                 f"{why} satisfied the claim requirement")

    def test_a_non_bash_shell_does_not_count(self) -> None:
        self.assertFalse(keychain_guard.runs_the_claim_script({"run": f"bash {CLAIM}", "shell": "python"}))
        self.assertTrue(keychain_guard.runs_the_claim_script({"run": f"bash {CLAIM}", "shell": "bash"}))

    def test_every_workflow_call_site_is_accepted(self) -> None:
        """Every `run:` in the tree that names the script is one of the accepted commands.

        So the exact-text contract breaks no call site, and a new one is a reviewed addition to
        CLAIM_COMMANDS rather than something a looser pattern would wave through. The one other form is
        NOT_A_CLAIM, word for word: a step that never counts as the claim, in a job that still runs a
        CLAIM_COMMANDS line before its first secret (rule 7a, SigningOwnedMacTests)."""
        sites = 0
        for workflow, document in workflows().items():
            for name, job in ((document.get("jobs") or {})).items():
                if not isinstance(job, dict):
                    continue
                for step in keychain_guard.inline_step_scripts(job).get("steps") or []:
                    if not isinstance(step, dict) or CLAIM not in str(step.get("run", "")):
                        continue
                    sites += 1
                    with self.subTest(job=f"{workflow} {name}"):
                        if NOT_A_CLAIM.get((workflow, name)) == str(step.get("run", "")).strip():
                            self.assertFalse(keychain_guard.runs_the_claim_script(step))
                            steps = keychain_guard.inline_step_scripts(job).get("steps") or []
                            later = steps[steps.index(step) + 1:]
                            claim = next((i for i, s in enumerate(later) if keychain_guard.runs_the_claim_script(s, job)), None)
                            first_secret = next((i for i, s in enumerate(later) if reads_any_secret(s)), None)
                            self.assertIsNotNone(claim, f"{workflow} {name}: NOT_A_CLAIM step with no real claim after it")
                            self.assertTrue(first_secret is None or first_secret > claim,
                                            f"{workflow} {name}: a secret before the real claim")
                            continue
                        self.assertTrue(keychain_guard.runs_the_claim_script(step),
                                        f"{workflow} {name} names {CLAIM} in a form CLAIM_COMMANDS rejects: "
                                        f"{str(step.get('run', '')).strip()!r}")
        self.assertGreaterEqual(sites, 11, "no workflow runs the claim script: is this the right tree?")

    def test_the_command_set_stays_small_and_trusted(self) -> None:
        """Every accepted command runs the real path, bare or from `./` or a sparse-checkout copy, nothing else.

        No absolute path, no `..`, no other directory, and no trailing arguments or operators: the set cannot
        grow a form that runs something else without this failing."""
        for command in keychain_guard.CLAIM_COMMANDS:
            with self.subTest(command=command):
                self.assertRegex(command, r"^(?:\./|bash (?:\.nightly-signing-control/|\.publish-tooling/|"
                                 r"\.nightly-next-deltas/\.publish-tooling/)?)?"
                                 + re.escape(CLAIM) + r"$")
        self.assertLessEqual(len(keychain_guard.CLAIM_COMMANDS), 6)

    def test_rule_7a_refuses_a_claim_that_may_not_run_or_may_fail_quietly(self) -> None:
        gate = {"name": CLAIM_GATE_NAME, "id": CLAIM_GATE_ID, "shell": "bash",
                "run": claim_gate_for("nightly.yml")}
        real = {"run": f"bash {CLAIM}"}
        label = "nightly.yml sign-live-code-variant"
        cases = {
            "without a step whose whole run: is one of": [gate, {"run": f"# bash {CLAIM}"},
                                                          OwnedRouteVariableTests.SPARKLE],
            "is conditional": [gate, {**real, "if": "runner.os == 'macOS'"}, OwnedRouteVariableTests.SPARKLE],
            "has continue-on-error": [gate, {**real, "continue-on-error": True},
                                      OwnedRouteVariableTests.SPARKLE],
        }
        for needle, steps in cases.items():
            with self.subTest(needle=needle):
                found: list[str] = []
                keychain_guard.check_job(label, {"runs-on": OwnedRouteVariableTests.RUNS_ON, "steps": steps},
                                         found)
                self.assertTrue(any(needle in why for why in found), found)


class PresenceConditionTests(unittest.TestCase):
    """A variable tested only for being set is a mode switch, not a route, and laundering one is not possible.

    nightly.yml's one-mini mode reads `vars.CI_NIGHTLY_MINI != '' && vars.CI_NIGHTLY_SIGN_RUNNER`: the mini
    variable gates the choice and the signing runner supplies the label, so CI_NIGHTLY_MINI's own value can
    never become the runs-on label. Only that comparison is dropped; whatever gives the label is still checked,
    so a presence test cannot be used to smuggle an unchecked variable past rule 7."""

    END = "|| 'blacksmith-6vcpu-macos-26' }}"

    def label_variables(self, runs_on: str) -> list[str]:
        stripped = keychain_guard.strip_literal_selectors(runs_on)
        return [(m.group(1) or m.group(2)).upper()
                for m in keychain_guard.RUNNER_VARIABLE.finditer(stripped)]

    def test_a_presence_test_is_not_a_route(self) -> None:
        runs_on = f"${{{{ vars.CI_NIGHTLY_MINI != '' && vars.CI_NIGHTLY_SIGN_RUNNER {self.END}"
        self.assertEqual(self.label_variables(runs_on), ["CI_NIGHTLY_SIGN_RUNNER"])

    def test_the_label_a_presence_test_selects_is_still_checked(self) -> None:
        """Dropping the condition must not drop the variable that actually gives the label."""
        runs_on = f"${{{{ vars.CI_NIGHTLY_MINI != '' && vars.SOME_SHARED_RUNNER {self.END}"
        self.assertEqual(self.label_variables(runs_on), ["SOME_SHARED_RUNNER"])
        # #53754 deleted rule 7 (a signing job's runs-on vars checks); what it asserted of check_job is gone.

    def test_a_variable_both_tested_and_read_is_still_checked(self) -> None:
        """Whether or not the condition is dropped, a variable that can give the label still faces checks.

        An unknown name is not a mode, so nothing is dropped and both reads stay. A mode variable's
        condition is dropped, and the read that remains is then checked like any other route."""
        self.assertEqual(self.label_variables(f"${{{{ vars.X != '' && vars.X {self.END}"), ["X", "X"])
        self.assertEqual(
            self.label_variables(f"${{{{ vars.CI_NIGHTLY_MINI != '' && vars.CI_NIGHTLY_MINI {self.END}"),
            ["CI_NIGHTLY_MINI"])

    def test_an_unknown_variable_is_never_treated_as_a_mode(self) -> None:
        """router-review F1 at a2414e56ffc: `vars.BAD != '' && 'macos-26'` must not reduce to literals.

        Dropping any `vars.X != '' &&` left an all-literal expression with no variable to check, so a job
        whose set branch sends secrets to a hosted Mac passed, where the unknown variable had failed it
        before. Only MODE_VARIABLES names are dropped now."""
        runs_on = f"${{{{ vars.BAD != '' && 'macos-26' {self.END}"
        self.assertEqual(self.label_variables(runs_on), ["BAD"])
        # #53754 deleted rule 7 (a signing job's runs-on vars checks); what it asserted of check_job is gone.
        self.assertNotIn("BAD", keychain_guard.MODE_VARIABLES)

    def test_a_mode_variable_selecting_a_literal_is_not_dropped(self) -> None:
        """Nothing here validates literal labels (the fork route puts a hosted `macos-26` in every nightly
        runs-on), so a mode clause that selects a literal keeps the mode variable in view and fails."""
        runs_on = f"${{{{ vars.CI_NIGHTLY_MINI != '' && 'macos-26' {self.END}"
        self.assertEqual(self.label_variables(runs_on), ["CI_NIGHTLY_MINI"])
        # #53754 deleted rule 7 (a signing job's runs-on vars checks); what it asserted of check_job is gone.

    def test_a_mode_variable_selecting_the_signer_label_is_dropped(self) -> None:
        """The one literal a mode clause may select is the signer's own label, the value runner_label_policy
        holds the signing route variables to; a look-alike that only starts with it is not that label."""
        runs_on = f"${{{{ vars.CI_NIGHTLY_MINI != '' && 'glaeda-trusted-next-signing' {self.END}"
        self.assertEqual(self.label_variables(runs_on), [])
        for label in ("glaeda-trusted-next-signing-x", "glaeda-trusted-next-signing,macos-26"):
            with self.subTest(label=label):
                runs_on = f"${{{{ vars.CI_NIGHTLY_MINI != '' && '{label}' {self.END}"
                self.assertEqual(self.label_variables(runs_on), ["CI_NIGHTLY_MINI"])

    def test_the_mode_list_stays_small(self) -> None:
        self.assertEqual(set(keychain_guard.MODE_VARIABLES), {"CI_NIGHTLY_MINI"})

    def test_only_an_empty_string_comparison_is_a_presence_test(self) -> None:
        for runs_on in (f"${{{{ vars.X != 'foo' && vars.X {self.END}",
                        f"${{{{ vars.X && vars.X {self.END}"):
            with self.subTest(runs_on=runs_on):
                self.assertEqual(self.label_variables(runs_on), ["X", "X"])

    def test_the_nightly_signing_jobs_keep_the_trusted_label_with_a_mini(self) -> None:
        """A configured mini may narrow the trusted signer pool, never replace its label."""
        from nightly_expr_eval import evaluate, parse_expression

        jobs = _workflow("nightly.yml")["jobs"]
        seen = 0
        for workflow, job_id in sorted(GLAEDA_EXCLUSIVE_JOBS):
            if workflow != "nightly.yml":
                continue
            runs_on = runs_on_text(jobs[job_id])
            self.assertIsNotNone(runs_on, f"{job_id}: runs-on has a matrix value nothing resolves")
            if "CI_NIGHTLY_MINI" not in runs_on:
                continue
            seen += 1
            for mini in ('host75', 'macos-26', 'untrusted"label'):
                with self.subTest(job=job_id, mini=mini):
                    route = evaluate(parse_expression(runs_on[3:-2].strip()), {
                        'github.repository_owner': 'manaflow-ai',
                        'github.ref': 'refs/heads/nightly-next',
                        'needs.decide.outputs.track': 'nightly-next',
                        'vars.CI_NIGHTLY_MINI': mini,
                        'vars.CI_NIGHTLY_SIGN_RUNNER': 'glaeda-trusted-next-signing',
                        # republish-nightly-deltas's signer route sits behind this switch (#69145); off, it takes the
                        # one-job JIT VM (test_nightly_next_republish_off_signer.py checks that arm).
                        'vars.NIGHTLY_NEXT_REPUBLISH_ON_SIGNER': 'on',
                    })
                    if isinstance(route, list):
                        self.assertEqual(route, ['glaeda-trusted-next-signing', 'glaeda-nightly-mini'])
                    else:
                        self.assertEqual(route, 'glaeda-trusted-next-signing')
        # #75070 folded vars.CI_NIGHTLY_MINI (set nowhere) out of every runs-on, so no signing job reads it today
        # and seen is 0; the loop still holds one that reads it again to the trusted label.
        self.assertLessEqual(seen, len(GLAEDA_EXCLUSIVE_JOBS))


class OwnedRouteVariableTests(unittest.TestCase):
    """The keychain guard's rule 7a waives a repository variable only for a job that proves the claim."""

    SPARKLE = {"name": "Sign the feed", "run": "echo sign", "env": {"KEY": "${{ secrets.NIGHTLY_SPARKLE_KEY }}"}}
    RUNS_ON = "${{ vars.CI_NIGHTLY_SIGN_RUNNER || 'glaeda-nightly-std-xcode-26.6' }}"

    def failures(self, label: str, job: dict) -> list[str]:
        found: list[str] = []
        keychain_guard.check_job(label, job, found)
        return found

    def gate(self, workflow: str) -> dict:
        return {"name": CLAIM_GATE_NAME, "id": CLAIM_GATE_ID, "shell": "bash", "run": claim_gate_for(workflow)}

    # #53754 deleted rule 7: a job outside the exclusive class or without the verbatim gate may read a runner
    # variable, so the two tests that it may not are gone.

    def test_a_gated_job_still_needs_the_claim_script_before_its_secret(self) -> None:
        gate = self.gate("nightly.yml")
        job = {"runs-on": self.RUNS_ON, "steps": [gate, self.SPARKLE, {"run": f"bash {CLAIM}"}]}
        found = self.failures("nightly.yml sign-live-code-variant", job)
        self.assertTrue(any("names a signing secret before or in the claim step" in why for why in found), found)
        job = {"runs-on": self.RUNS_ON, "steps": [gate, self.SPARKLE]}
        found = self.failures("nightly.yml sign-live-code-variant", job)
        self.assertTrue(any("without a step whose whole run: is one of" in why for why in found), found)

    def test_a_secret_step_may_not_survive_a_failed_claim(self) -> None:
        """router-review F1 at a4f1eccc7e7: coming after the claim is not enough.

        A secret-bearing step whose condition overrides failure (`always()`, `failure()`, `cancelled()`) runs
        even on an owned Mac whose claim the gate just refused, so the credential is in reach regardless of
        step order. test_ci_signing_owned_mac's check() has always held this for the jobs it covers; rule 7a
        now holds it for the rest of the exclusive class, promote-nightly-next included."""
        gate = {"name": CLAIM_GATE_NAME, "id": CLAIM_GATE_ID, "shell": "bash",
                "run": claim_gate_for("nightly.yml")}
        for condition in ("always()", "failure()", "cancelled()", "${{ always() }}",
                          "success() || always()", "!success()", "${{ !success() }}",
                          "success() || github.event_name == 'push'",
                          "${{ success() || github.event_name == 'push' }}",
                          "success() && github.ref == 'refs/heads/main' || true",
                          "github.ref == 'refs/heads/main' && success()", "SUCCESS() || true",
                          "success() && !cancelled()"):
            with self.subTest(condition=condition):
                job = {"runs-on": self.RUNS_ON,
                       "steps": [gate, {"run": f"bash {CLAIM}"},
                                 {**self.SPARKLE, "if": condition}]}
                found: list[str] = []
                keychain_guard.check_job("nightly.yml sign-live-code-variant", job, found)
                self.assertTrue(any("runs after a failed claim" in why for why in found), found)

    def test_a_secret_step_with_an_ordinary_condition_is_fine(self) -> None:
        """Only a failure-surviving condition is refused; a normal `if` on a secret step is allowed, as the
        tree has (promote-nightly-next's token step runs only when the decision says to promote)."""
        job = {"runs-on": self.RUNS_ON,
               "steps": [{"name": CLAIM_GATE_NAME, "id": CLAIM_GATE_ID, "shell": "bash",
                          "run": claim_gate_for("nightly.yml")},
                         {"run": f"bash {CLAIM}"},
                         {**self.SPARKLE, "if": "steps.decide.outputs.action == 'promote'"}]}
        self.assertEqual(self.failures("nightly.yml sign-live-code-variant", job), [])

    def test_an_explicit_leading_success_keeps_the_implicit_guard(self) -> None:
        """`success() && x` is what GitHub prefixes on its own, so it is no more than an ordinary `if`."""
        for condition in ("", None, "success()", "${{ success() }}", "  success()  ",
                          "success() && github.ref == 'refs/heads/nightly-next'",
                          "${{ success() && steps.decide.outputs.action == 'promote' }}",
                          "steps.decide.outputs.action == 'promote' || github.ref == 'refs/heads/main'"):
            with self.subTest(condition=condition):
                self.assertFalse(keychain_guard.runs_after_failure(condition))

    def test_no_exclusive_class_job_lets_a_secret_survive_a_failed_claim(self) -> None:
        """In the tree: no job of the class has a secret-bearing step that overrides failure."""
        documents = workflows()
        for workflow, job_id in sorted(GLAEDA_EXCLUSIVE_JOBS):
            job = (dotted(documents[workflow]).get("jobs") or {})[job_id]
            for index, step in enumerate(keychain_guard.inline_step_scripts(job).get("steps") or []):
                if not isinstance(step, dict):
                    continue
                if not keychain_guard.signing_secret(step):
                    continue
                with self.subTest(job=f"{workflow} {job_id}", step=index):
                    self.assertFalse(keychain_guard.runs_after_failure(step.get("if")), step.get("if"))

    def test_a_gated_job_may_not_hold_the_secret_in_its_job_env(self) -> None:
        job = {"runs-on": self.RUNS_ON, "env": {"KEY": "${{ secrets.NIGHTLY_SPARKLE_KEY }}"},
               "steps": [self.gate("nightly.yml"), {"run": f"bash {CLAIM}"}, {"run": "echo sign"}]}
        found = self.failures("nightly.yml sign-live-code-variant", job)
        self.assertTrue(any("job-level env names a signing secret" in why for why in found), found)

    def test_a_gated_job_takes_the_owned_route(self) -> None:
        job = {"runs-on": self.RUNS_ON,
               "steps": [self.gate("nightly.yml"), {"run": f"bash {CLAIM}"}, self.SPARKLE]}
        self.assertEqual(self.failures("nightly.yml sign-live-code-variant", job), [])

    def test_the_claim_runs_from_the_workspace_root(self) -> None:
        """router-review F1 at 9aacf011fd8: CLAIM_COMMANDS are checkout-relative, so a working directory
        (the step's, or the job's run default) would run some other tree's copy of the script."""
        self.assertFalse(keychain_guard.runs_the_claim_script({"run": f"bash {CLAIM}", "working-directory": "evil"}))
        self.assertFalse(keychain_guard.runs_the_claim_script(
            {"run": f"bash {CLAIM}"}, {"defaults": {"run": {"working-directory": "evil"}}}))
        self.assertTrue(keychain_guard.runs_the_claim_script({"run": f"bash {CLAIM}"}, {"defaults": {"run": {}}}))
        for job in ({"steps": [self.gate("nightly.yml"), {"run": f"bash {CLAIM}", "working-directory": "evil"},
                               self.SPARKLE]},
                    {"defaults": {"run": {"working-directory": "evil"}},
                     "steps": [self.gate("nightly.yml"), {"run": f"bash {CLAIM}"}, self.SPARKLE]}):
            with self.subTest(job=job):
                found = self.failures("nightly.yml sign-live-code-variant", workflow_jobs.copy_job(job, {"runs-on": self.RUNS_ON}))
                self.assertTrue(any("without a step whose whole run: is one of" in why for why in found), found)

    def test_a_secret_in_the_claim_steps_own_env_is_before_the_claim(self) -> None:
        """router-review F2 at 9aacf011fd8: a step's env is set before its script runs."""
        claim = {"run": f"bash {CLAIM}", "env": {"KEY": "${{ secrets.NIGHTLY_SPARKLE_KEY }}"}}
        job = {"runs-on": self.RUNS_ON, "steps": [self.gate("nightly.yml"), claim, self.SPARKLE]}
        found = self.failures("nightly.yml sign-live-code-variant", job)
        self.assertTrue(any("before or in the claim step" in why for why in found), found)

    def test_an_owned_variable_only_tested_in_a_condition_is_not_the_route(self) -> None:
        """router-review F1 at 1e9095d099b: the waiver is for the variable that gives the label. Tested in a
        condition, it lets whatever it selects be the label, and the claim gate does nothing on a hosted Mac."""
        # #53754 deleted rule 7, so a runs-on whose variable is only tested in a condition is no longer refused.
        # the tree's shape: the variable gives the label, after a mode test or among alternatives
        for runs_on in ("${{ vars.CI_NIGHTLY_MINI != '' && vars.CI_NIGHTLY_SIGN_RUNNER || "
                        "vars.CI_NIGHTLY_NEXT_BUILD_RUNNER || 'glaeda-nightly-std-xcode-26.6' }}",
                        "${{ github.event_name == 'push' && vars.CI_NIGHTLY_SIGN_RUNNER }}"):
            with self.subTest(runs_on=runs_on):
                job = {"runs-on": runs_on,
                       "steps": [self.gate("nightly.yml"), {"run": f"bash {CLAIM}"}, self.SPARKLE]}
                self.assertEqual(self.failures("nightly.yml sign-live-code-variant", job), [])


class ClaimScriptTests(unittest.TestCase):
    def run_claim(self, tmp: Path, **env: str) -> subprocess.CompletedProcess:
        security = tmp / "security"
        security.write_text('#!/bin/sh\n[ "$1" = delete-keychain ] && rm -f "$KEYCHAINS/$2-db"\n'
                            'echo "$@" >> "$KEYCHAINS/calls"\n')
        security.chmod(0o755)
        environ = git_fixture_env.fixture_env({
            "PATH": "/usr/bin:/bin", "HOME": os.fspath(tmp), "KEYCHAINS": os.fspath(tmp / "keychains"),
            "CMUX_SECURITY_TOOL": os.fspath(security), "CMUX_KEYCHAIN_DIR": os.fspath(tmp / "keychains"),
            "CMUX_FLEET_DIR": os.fspath(tmp / "no-fleet"), **env})
        return subprocess.run(["bash", os.fspath(ROOT / CLAIM)], env=environ, capture_output=True, text=True,
                              timeout=30, check=False)

    def test_claim(self) -> None:
        with tempfile.TemporaryDirectory() as raw:
            tmp = Path(raw)
            (tmp / "keychains").mkdir()
            ephemeral = self.run_claim(tmp, RUNNER_NAME="blacksmith-6vcpu-macos-26-abc")
            self.assertEqual(ephemeral.returncode, 0, ephemeral.stdout + ephemeral.stderr)
            self.assertIn("is ephemeral", ephemeral.stdout)
            for env in ({"RUNNER_NAME": "mini-glaeda-3"}, {"RUNNER_NAME": "mini-glaeda"},
                        {"RUNNER_NAME": "mini", "CMUX_FLEET_DIR": raw, "RUNNER_OS": "macOS"},
                        {"RUNNER_NAME": "mini-glaeda", "GLAEDA_JOB_CLAIM": "light"}):
                with self.subTest(env):
                    refused = self.run_claim(tmp, **env)
                    self.assertEqual(refused.returncode, 1, refused.stdout)
                    self.assertRegex(refused.stdout, CLAIM_REFUSED)
            # A Linux runner that has the fleet dir (a git mirror) is not an owned Mac.
            linux = self.run_claim(tmp, RUNNER_NAME="linux-jit-1", CMUX_FLEET_DIR=raw, RUNNER_OS="Linux")
            self.assertEqual(linux.returncode, 0, linux.stdout + linux.stderr)
            self.assertIn("is ephemeral", linux.stdout)
            # Any hook version's exclusive claim passes: the hook sha is not checked.
            for sha in (None, "", "x" * 64, "b" * 64):
                with self.subTest(sha=sha):
                    passed = self.run_claim(tmp, RUNNER_NAME="mini-glaeda-3", GLAEDA_JOB_CLAIM="exclusive",
                                            **({} if sha is None else {"GLAEDA_HOOK_SHA256": sha}))
                    self.assertEqual(passed.returncode, 0, passed.stdout + passed.stderr)
            # nightly-next-one's reserved class (glaeda#3258) holds its own units and passes too.
            reserved = self.run_claim(tmp, RUNNER_NAME="mini-glaeda-3", GLAEDA_JOB_CLAIM="reserved")
            self.assertEqual(reserved.returncode, 0, reserved.stdout + reserved.stderr)
            legacy = tmp / "keychains" / "build.keychain-db"
            legacy.write_text("another job may still use this keychain")
            claimed = self.run_claim(tmp, RUNNER_NAME="mini-glaeda-3", GLAEDA_JOB_CLAIM="exclusive")
            self.assertEqual(claimed.returncode, 0, claimed.stdout + claimed.stderr)
            self.assertRegex(claimed.stdout, CLAIM_HELD)
            self.assertIn("kept build.keychain: it is recent", claimed.stdout)
            self.assertTrue(legacy.exists())
            # The shared legacy name is safe to clean only after every signing job using it has ended.
            os.utime(legacy, (1, 1))
            # A runner name that is no fleet host: public cmux refuses an added line naming one (private-names).
            stale = self.run_claim(tmp, RUNNER_NAME="mini-glaeda-3", GLAEDA_JOB_CLAIM="exclusive")
            self.assertEqual(stale.returncode, 0, stale.stdout + stale.stderr)
            self.assertIn("removed the signing keychain build.keychain", stale.stdout)
            self.assertFalse(legacy.exists())


class PackedSigningJobsTests(unittest.TestCase):
    """KEYCHAIN_LEASE: two signing jobs packed on one Mac (SIGNING_PACK) each make, use and delete a keychain of their
    own. Neither job's claim sweep or delete touches the other's keychain or drops it from the search list; a
    keychain whose job is gone is swept. Run 48218940652 (2026-12-09) lost nightly-next-one's keychain to a packed
    sibling's claim 8 s before its codesign."""

    SECURITY = """#!/bin/sh
# a keychain is a file in $KEYCHAINS; the user search list is the file $KEYCHAINS/search
echo "security $*" >> "$CALLS"
case "$1" in
  create-keychain) : > "$KEYCHAINS/$4-db" ;;
  delete-keychain) [ -e "$KEYCHAINS/$2-db" ] || exit 50; rm -f "$KEYCHAINS/$2-db" ;;
  unlock-keychain) [ -e "$KEYCHAINS/$4-db" ] || exit 51 ;;
  find-certificate) printf "%s\\n%s\\n" "-----END CERTIFICATE-----" "-----END CERTIFICATE-----" ;;
  list-keychains)
    if [ "$4" = -s ]; then shift 4; : > "$KEYCHAINS/search"; for k in "$@"; do
      case "$k" in /*) echo "$k" ;; *) echo "$KEYCHAINS/$k-db" ;; esac >> "$KEYCHAINS/search"; done
    else [ -e "$KEYCHAINS/search" ] && sed 's/^/    "/; s/$/"/' "$KEYCHAINS/search"; fi ;;
esac
exit 0
"""

    def setUp(self) -> None:
        self.raw = tempfile.TemporaryDirectory()
        self.tmp = Path(self.raw.name)
        self.keychains = self.tmp / "keychains"
        self.keychains.mkdir()
        (self.keychains / "login.keychain-db").write_text("")
        (self.keychains / "search").write_text(f"{self.keychains}/login.keychain-db\n")
        bin_dir = self.tmp / "bin"
        bin_dir.mkdir()
        for name, body in (("security", self.SECURITY), ("launchctl", "#!/bin/sh\nexit 0\n"),
                           ("uuidgen", "#!/bin/sh\necho 00000000-0000-0000-0000-000000000000\n")):
            (bin_dir / name).write_text(body)
            (bin_dir / name).chmod(0o755)
        self.bin = bin_dir
        self.holders: list[subprocess.Popen] = []

    def tearDown(self) -> None:
        for holder in self.holders:
            if holder.poll() is None:
                holder.kill()
                holder.wait(timeout=10)
        self.raw.cleanup()

    def job(self, runner: str, run_id: str) -> dict[str, str]:
        holder = subprocess.Popen(["sleep", "300"])  # the job's Runner.Worker
        self.holders.append(holder)
        temp = self.tmp / f"temp-{runner}"
        temp.mkdir()
        return git_fixture_env.fixture_env({
            "PATH": f"{self.bin}:/usr/bin:/bin", "HOME": os.fspath(self.tmp), "CALLS": os.fspath(self.tmp / "calls"),
            "KEYCHAINS": os.fspath(self.keychains), "CMUX_KEYCHAIN_DIR": os.fspath(self.keychains),
            "CMUX_SECURITY_TOOL": os.fspath(self.bin / "security"), "CMUX_LAUNCHCTL_TOOL": os.fspath(self.bin / "launchctl"),
            "CMUX_FLEET_DIR": os.fspath(self.tmp / "no-fleet"), "RUNNER_TEMP": os.fspath(temp),
            "RUNNER_NAME": runner, "GITHUB_RUN_ID": run_id, "GITHUB_RUN_ATTEMPT": "1", "GLAEDA_JOB_CLAIM": "exclusive",
            "CMUX_SIGNING_HOLDER_PID": str(holder.pid),
            "APPLE_CERTIFICATE_BASE64": "cDEy", "APPLE_CERTIFICATE_PASSWORD": "pw"})

    def run_script(self, env: dict[str, str], *argv: str) -> subprocess.CompletedProcess:
        done = subprocess.run(["bash", *argv], env=env, capture_output=True, text=True, timeout=60, check=False)
        self.assertEqual(done.returncode, 0, f"{argv}: {done.stdout}{done.stderr}")
        return done

    def claim(self, env: dict[str, str]) -> subprocess.CompletedProcess:
        return self.run_script(env, os.fspath(ROOT / CLAIM))

    def keychain(self, env: dict[str, str], *args: str) -> subprocess.CompletedProcess:
        return self.run_script(env, os.fspath(ROOT / "scripts/ci/signing-keychain.sh"), *args)

    def name(self, env: dict[str, str]) -> str:
        return self.keychain(env, "name").stdout.strip()

    def search(self) -> list[str]:
        return (self.keychains / "search").read_text().split()

    def test_two_packed_signing_jobs_both_sign_and_neither_deletes_the_others_keychain(self) -> None:
        nightly, sibling = self.job("mini-glaeda", "48218940652"), self.job("mini-glaeda-1", "48215002765")
        self.claim(nightly)
        self.keychain(nightly, "create")
        ours, theirs = self.name(nightly), self.name(sibling)
        self.assertNotEqual(ours, theirs)
        self.assertEqual(ours, "cmux-signing-mini-glaeda-48218940652-1.keychain")
        # the sibling is admitted beside the nightly and runs its claim and create mid-way through the nightly's signing
        swept = self.claim(sibling)
        self.assertIn(f"kept {ours}: the job that made it still runs", swept.stdout)
        self.keychain(sibling, "create")
        self.assertTrue((self.keychains / f"{ours}-db").exists(), "the sibling's claim deleted the nightly's keychain")
        self.assertIn(f"{self.keychains}/{ours}-db", self.search())
        self.assertIn(f"{self.keychains}/{theirs}-db", self.search())
        # both sign: each unlocks its own keychain after the idle lock (Apple's wait) and finds it
        self.keychain(nightly, "unlock")
        self.keychain(sibling, "unlock")
        # the sibling ends first; the nightly's keychain stays, and stays searchable
        self.keychain(sibling, "delete")
        self.assertFalse((self.keychains / f"{theirs}-db").exists())
        self.assertTrue((self.keychains / f"{ours}-db").exists(), "the sibling's delete took the nightly's keychain")
        self.assertIn(f"{self.keychains}/{ours}-db", self.search(), "the sibling's delete dropped it from the list")
        self.keychain(nightly, "unlock")
        self.keychain(nightly, "delete")
        self.assertEqual(self.search(), [f"{self.keychains}/login.keychain-db"])
        self.assertEqual(sorted(p.name for p in self.keychains.glob("*-db")), ["login.keychain-db"])

    def test_a_keychain_whose_job_is_gone_is_swept_and_a_recent_unleased_one_is_kept(self) -> None:
        killed = self.job("mini-glaeda-2", "1")
        self.keychain(killed, "create")
        left = self.name(killed)
        self.holders[-1].kill()
        self.holders[-1].wait(timeout=10)
        (self.keychains / "build.keychain-db").write_text("an older tree's job, no lease")
        later = self.job("mini-glaeda-3", "2")
        swept = self.claim(later)
        self.assertIn(f"removed the signing keychain {left}", swept.stdout)
        self.assertFalse((self.keychains / f"{left}-db").exists())
        self.assertIn("kept build.keychain: it is recent", swept.stdout)
        self.assertTrue((self.keychains / "build.keychain-db").exists())


class SearchListTests(unittest.TestCase):
    """delete puts back the user search list create replaced, and falls back to the login keychain when create could
    not read it or nothing it saw is left, so an owned Mac never keeps the deleted signing keychain as its list."""

    def delete(self, tmp: Path) -> list[str]:
        security = tmp / "security"
        security.write_text('#!/bin/sh\necho "$@" >> "$CALLS"\n')
        security.chmod(0o755)
        env = git_fixture_env.fixture_env({"PATH": "/usr/bin:/bin", "HOME": os.fspath(tmp), "CALLS": os.fspath(tmp / "calls"),
               "CMUX_SECURITY_TOOL": os.fspath(security), "CMUX_KEYCHAIN_DIR": os.fspath(tmp / "keychains"),
               "CMUX_SIGNING_KEYCHAIN_STATE_DIR": os.fspath(tmp / "state")})
        done = subprocess.run(["bash", os.fspath(ROOT / "scripts/ci/signing-keychain.sh"), "delete"], env=env,
                              capture_output=True, text=True, timeout=30, check=False)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        calls = (tmp / "calls").read_text().splitlines() if (tmp / "calls").exists() else []
        (tmp / "calls").unlink(missing_ok=True)
        # the search list it sets (delete reads the current list first, KEYCHAIN_LEASE)
        return [call for call in calls if call.startswith("list-keychains") and " -s " in call]

    def test_search_list(self) -> None:
        with tempfile.TemporaryDirectory() as raw:
            tmp = Path(raw)
            (tmp / "keychains").mkdir()
            state = tmp / "state"
            state.mkdir()
            login = tmp / "keychains" / "login.keychain-db"
            login.write_text("")
            other = tmp / "keychains" / "other.keychain-db"
            other.write_text("")
            (state / "search-list").write_text(f"{login}\n{other}\n{tmp}/gone.keychain-db\n")
            self.assertEqual(self.delete(tmp), [f"list-keychains -d user -s {login} {other}"])
            self.assertFalse((state / "search-list").exists())
            (state / "search-list.failed").write_text("")
            self.assertEqual(self.delete(tmp), [f"list-keychains -d user -s {login}"], "the capture failed")
            self.assertFalse((state / "search-list.failed").exists())
            (state / "search-list").write_text(f"{tmp}/gone.keychain-db\n")
            self.assertEqual(self.delete(tmp), [f"list-keychains -d user -s {login}"], "nothing it saw is left")
            self.assertEqual(self.delete(tmp), [], "no create in this job: the list is left alone")


class TrustAgentRefreshTests(unittest.TestCase):
    """create restarts the user's trustd agent after the signing keychain joins the search list. An agent running since
    boot never reads a keychain added later, and codesign then fails with errSecInternalComponent ("unable to build
    chain to self-signed root"; two owned minis, every sign-nightly-identity-legacy job, 2026-10-31)."""

    def create(self, tmp: Path, launchctl_script: str) -> tuple[subprocess.CompletedProcess, list[str]]:
        bin_dir = tmp / "bin"
        bin_dir.mkdir(exist_ok=True)
        stubs = {
            # find-certificate -p: the two Developer ID intermediates import-apple-developer-id-intermediates.sh counts
            "security": '#!/bin/sh\necho "security $*" >> "$CALLS"\n'
                        'case "$1" in find-certificate) printf "%s\\n%s\\n" "-----END CERTIFICATE-----" '
                        '"-----END CERTIFICATE-----";; esac\nexit 0\n',
            "launchctl": launchctl_script,
            "uuidgen": "#!/bin/sh\necho 00000000-0000-0000-0000-000000000000\n",
        }
        for name, body in stubs.items():
            (bin_dir / name).write_text(body)
            (bin_dir / name).chmod(0o755)
        env = git_fixture_env.fixture_env({"PATH": f"{bin_dir}:/usr/bin:/bin", "HOME": os.fspath(tmp), "CALLS": os.fspath(tmp / "calls"),
               "CMUX_SECURITY_TOOL": os.fspath(bin_dir / "security"),
               "CMUX_LAUNCHCTL_TOOL": os.fspath(bin_dir / "launchctl"),
               "CMUX_KEYCHAIN_DIR": os.fspath(tmp / "keychains"),
               "CMUX_SIGNING_KEYCHAIN_STATE_DIR": os.fspath(tmp / "state"), "RUNNER_TEMP": os.fspath(tmp),
               "APPLE_CERTIFICATE_BASE64": "cDEy", "APPLE_CERTIFICATE_PASSWORD": "pw"})
        done = subprocess.run(["bash", os.fspath(ROOT / "scripts/ci/signing-keychain.sh"), "create"], env=env,
                              capture_output=True, text=True, timeout=30, check=False)
        calls = (tmp / "calls").read_text().splitlines() if (tmp / "calls").exists() else []
        (tmp / "calls").unlink(missing_ok=True)
        return done, calls

    def test_the_agent_restarts_after_the_keychain_joins_the_search_list(self) -> None:
        uid = os.getuid()
        service = f"user/{uid}/com.apple.trustd.agent"
        with tempfile.TemporaryDirectory() as raw:
            done, calls = self.create(Path(raw), '#!/bin/sh\necho "launchctl $*" >> "$CALLS"\nexit 0\n')
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            self.assertIn(f"launchctl kickstart -k {service}", calls)
            self.assertLess(calls.index("security list-keychains -d user -s build.keychain"),
                            calls.index(f"launchctl kickstart -k {service}"),
                            "the agent must start again after the search list names the signing keychain")
            self.assertIn("Restarted the trustd agent", done.stdout)
        with tempfile.TemporaryDirectory() as raw:
            # kickstart refused: the pid launchd reports for the label is stopped, and launchd starts it again
            sleeper = subprocess.Popen(["sleep", "30"])
            try:
                script = ('#!/bin/sh\necho "launchctl $*" >> "$CALLS"\n'
                          '[ "$1" = kickstart ] && exit 150\n'
                          f'[ "$1" = print ] && printf "\\tstate = running\\n\\tpid = {sleeper.pid}\\n"\nexit 0\n')
                done, calls = self.create(Path(raw), script)
                self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
                self.assertEqual(sleeper.wait(timeout=10), -15, "the agent launchd names gets SIGTERM")
                self.assertIn(f"pid {sleeper.pid}", done.stdout)
            finally:
                if sleeper.poll() is None:
                    sleeper.kill()
        with tempfile.TemporaryDirectory() as raw:
            done, calls = self.create(Path(raw), '#!/bin/sh\nexit 1\n')
            self.assertEqual(done.returncode, 0, "best effort: a refusal never fails the signing step")
            self.assertIn("could not restart the trustd agent", done.stderr)
            self.assertIn("Signing keychain build.keychain is ready", done.stdout)

    def test_live_sibling_signing_lease_skips_trustd_restart_while_dead_lease_restarts(self) -> None:
        uid = os.getuid()
        service = f"user/{uid}/com.apple.trustd.agent"
        sibling = "cmux-signing-sibling-49401538246-2.keychain"
        own_start = subprocess.run(
            ["ps", "-o", "lstart=", "-p", str(os.getpid())],
            capture_output=True, text=True, check=True,
        ).stdout.strip()

        def run_with_sibling(lease_body: str) -> tuple[subprocess.CompletedProcess, list[str]]:
            with tempfile.TemporaryDirectory() as raw:
                tmp = Path(raw)
                bin_dir = tmp / "bin"
                bin_dir.mkdir(exist_ok=True)
                keychains = tmp / "keychains"
                keychains.mkdir(exist_ok=True)
                sibling_path = keychains / f"{sibling}-db"
                sibling_path.write_text("")
                leases = tmp / "leases"
                leases.mkdir(exist_ok=True)
                (leases / f"{sibling}.lease").write_text(lease_body)
                sec_stub = (
                    '#!/bin/sh\n'
                    'echo "security $*" >> "$CALLS"\n'
                    'case "$1" in\n'
                    '  find-certificate) printf "%s\\n%s\\n" "-----END CERTIFICATE-----" "-----END CERTIFICATE-----";;\n'
                    '  list-keychains)\n'
                    '    case " $* " in\n'
                    '      *" -s "*) ;;\n'
                    f'      *) printf "    \\"%s\\"\\n" "{sibling_path}" ;;\n'
                    '    esac\n'
                    '    ;;\n'
                    'esac\n'
                    'exit 0\n'
                )
                stubs = {
                    "security": sec_stub,
                    "launchctl": '#!/bin/sh\necho "launchctl $*" >> "$CALLS"\nexit 0\n',
                    "uuidgen": "#!/bin/sh\necho 00000000-0000-0000-0000-000000000000\n",
                }
                for name, body in stubs.items():
                    (bin_dir / name).write_text(body)
                    (bin_dir / name).chmod(0o755)
                env = git_fixture_env.fixture_env({
                    "PATH": f"{bin_dir}:/usr/bin:/bin",
                    "HOME": os.fspath(tmp),
                    "CALLS": os.fspath(tmp / "calls"),
                    "CMUX_SECURITY_TOOL": os.fspath(bin_dir / "security"),
                    "CMUX_LAUNCHCTL_TOOL": os.fspath(bin_dir / "launchctl"),
                    "CMUX_KEYCHAIN_DIR": os.fspath(keychains),
                    "CMUX_SIGNING_LEASE_DIR": os.fspath(leases),
                    "CMUX_SIGNING_KEYCHAIN_STATE_DIR": os.fspath(tmp / "state"),
                    "RUNNER_TEMP": os.fspath(tmp),
                    "APPLE_CERTIFICATE_BASE64": "cDEy",
                    "APPLE_CERTIFICATE_PASSWORD": "pw",
                })
                done = subprocess.run(
                    ["bash", os.fspath(ROOT / "scripts/ci/signing-keychain.sh"), "create"],
                    env=env, capture_output=True, text=True, timeout=30, check=False,
                )
                calls = (tmp / "calls").read_text().splitlines() if (tmp / "calls").exists() else []
                return done, calls

        # Live sibling lease: never kill trustd out from under the sibling's active codesign.
        done, calls = run_with_sibling(f"{os.getpid()}\n{own_start}\n")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertFalse(any(c.startswith("launchctl ") for c in calls), f"unexpected launchctl call: {calls}")
        self.assertIn("Keeping the trustd agent running", done.stdout)
        self.assertIn(sibling, done.stdout)

        # Dead/mismatched sibling lease: still restart trustd so a stale boot-time trustd refreshes.
        done, calls = run_with_sibling("999999\nThu Jan  1 00:00:00 1970\n")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn(f"launchctl kickstart -k {service}", calls)
        self.assertIn("Restarted the trustd agent", done.stdout)


class ClaimGateTests(unittest.TestCase):
    def test_gate(self) -> None:
        with tempfile.TemporaryDirectory() as raw:
            output = Path(raw) / "output"
            # curl fails if the gate calls it: the gate reads nothing over the network.
            bin_dir = Path(raw) / "bin"
            bin_dir.mkdir()
            curl = bin_dir / "curl"
            curl.write_text("#!/bin/sh\nexit 22\n")
            curl.chmod(0o755)

            def gate(**env: str) -> subprocess.CompletedProcess:
                output.write_text("")
                return subprocess.run(["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", CLAIM_GATE],
                                      env=git_fixture_env.fixture_env({
                                          "PATH": f"{bin_dir}:/usr/bin:/bin", "GITHUB_OUTPUT": os.fspath(output),
                                          "GITHUB_REPOSITORY": "manaflow-ai/cmux", "GITHUB_SHA": "a" * 40, **env}),
                                      capture_output=True, text=True, timeout=30, check=False)

            fleet = Path("/Users/Shared/cmux-build-fleet").is_dir()
            if not fleet:
                self.assertEqual(gate(RUNNER_NAME="blacksmith-6vcpu-macos-26-abc").returncode, 0)
                self.assertEqual(output.read_text(), "", "an ephemeral runner claims nothing: its twin never runs")
            for env in ({"RUNNER_NAME": "host72-glaeda-3"},
                        {"RUNNER_NAME": "host72-glaeda", "GLAEDA_JOB_CLAIM": "light"}):
                with self.subTest(env):
                    refused = gate(**env)
                    self.assertEqual(refused.returncode, 1, refused.stdout)
                    self.assertRegex(refused.stdout, CLAIM_REFUSED)
                    self.assertEqual(output.read_text(), "", "a refused owned attempt leaves claim empty: the twin signs")
            # A new glaeda hook release never fails a signing job: whichever hook wrote the exclusive claim, it passes.
            owned = {"RUNNER_NAME": "host72-glaeda-3", "GLAEDA_JOB_CLAIM": "exclusive"}
            for sha in (None, "", "x" * 64, "b" * 64):
                with self.subTest(sha=sha):
                    passed = gate(**owned, **({} if sha is None else {"GLAEDA_HOOK_SHA256": sha}))
                    self.assertEqual(passed.returncode, 0, passed.stdout + passed.stderr)
                    self.assertEqual(output.read_text(), "claim=owned\n")


def _available_cpus() -> int:
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        try:
            quota = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us").read_text(encoding="utf-8").strip())
            period = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text(encoding="utf-8").strip())
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
        except (OSError, ValueError):
            pass
    return max(1, cpus)


def _run_one_signing_test(item: tuple[str, str]) -> tuple[int, list[tuple[str, str]], list[tuple[str, str]], int, int, int]:
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TextTestRunner(stream=io.StringIO(), verbosity=0).run(suite)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main() -> int:
    t0 = time.perf_counter()
    loader = unittest.defaultTestLoader
    work: list[tuple[str, str]] = []
    for obj in list(globals().values()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))

    # Schedule full-workflow scan classes first so the heaviest cases start immediately.
    _prio = {"ClassificationTests": 0, "SigningOwnedMacTests": 1, "ClaimInvocationTests": 2,
             "PackedSigningJobsTests": 3, "TrustAgentRefreshTests": 4}
    work.sort(key=lambda item: (_prio.get(item[0], 10), item[0], item[1]))
    workers = min(len(work), min(_available_cpus(), 8))

    # Pre-warm workflow parse & pickle caches once before fork() so workers share them copy-on-write.
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        _workflow_clone_source(path.read_text(encoding="utf-8"))

    total_run = 0
    all_failures: list[tuple[str, str]] = []
    all_errors: list[tuple[str, str]] = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_signing_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    finally:
        pool.close()
        pool.join()

    elapsed = time.perf_counter() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    if not ok:
        out.write("FAILED")
        if all_failures:
            infos.append(f"failures={len(all_failures)}")
        if all_errors:
            infos.append(f"errors={len(all_errors)}")
    else:
        out.write("OK")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        len(sys.argv) == 1
        and os.environ.get("TEST_CI_SIGNING_OWNED_MAC_SERIAL") != "1"
        and _available_cpus() > 1
        and len(threading.enumerate()) == 1
        and hasattr(os, "fork")
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
