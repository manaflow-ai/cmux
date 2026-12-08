#!/usr/bin/env python3
"""A job queued on a one-job owned Linux label spills to Namespace on its re-run.

Leo, 2026-12-08: "ok and why aren't they just falling back to namespace/blacksmith?" (after "we want to get our stuff
faster"), and "we're sponsored by both".

GitHub resolves `runs-on` once, when it creates the job, and never re-routes a queued job. Jobs that name a one-job
owned Linux label literally (`cmux-gcp-secret-jit-x64`, `cmux-gcp-gate-jit-x64`, `cmux-need-gate`, ...) therefore
waited 30-45 min there on 2026-12-08 (81 on cmux-need-gate, 41 on cmux-gcp-secret-jit-x64) while the GCP scaler was
full, and a cancel plus re-run only put them back at the tail of the same queue. The rescues all excluded them:
owned_pool_rescue.queued_pool() takes Mac labels only, hosted_light_rescue.MOVED_JIT_LABELS named two labels whose
re-run did not leave them, and the queue janitor's unclaimed-leg pass reads owned_pool_rescue.job_pool().

The fix has two halves, both keyed on the label class below, never on a list of today's names:
- the route: a job on such a label names it on attempt 1 only, `github.run_attempt == 1 && 'LABEL' || 'SPILL'`, so a
  re-run takes SPILL (rung(), rewrite(); tests/test_ci_owned_linux_spill.py is the detector: every such label in a
  runs-on of main's workflows has the rung, release-secret jobs aside);
- the move: hosted_light_rescue.py's backlog pass counts a job queued alone on such a label for STALL as stalled, and
  cancels and re-runs its run when spills_on_rerun() says the re-run leaves the label.

SPILL is a Namespace label, not Blacksmith. Both are ephemeral sponsors (runner_pools.EPHEMERAL), but cmuxterm-hq's
persistent pool runners also register every `blacksmith-*vcpu-ubuntu-2404` label (runner_pool.py POOL_LABELS), so a
job asking for a Blacksmith label can land on a reused VM, which tests/test_ci_secret_jobs_secret_jit.py forbids for a
secret-bearing job. No owned runner registers an `nscloud-*` label: each is a fresh Namespace VM for one job. So the
same rung serves gate (write token) and secret jobs. Jobs holding a release or signing secret keep their key JIT label
on every attempt (test_ci_secret_jobs_secret_jit.py test_release_jobs_take_only_a_key_jit_label).
"""

from __future__ import annotations

import re
from collections.abc import Iterable

# One-job owned Linux labels: GCP JIT VMs (`cmux-gcp-<role>-jit-x64`) and the provider-agnostic `cmux-need-<role>`
# words (cmux#76467), each a fresh 4 vCPU VM for one job. A label with a size or machine word asks for more than
# that (highmem, build, l, xl, quiet: a whole quiet host) and is not in the class: SPILL is 4 vCPU.
ONE_JOB_LABEL = re.compile(r"cmux-gcp-[a-z0-9-]+-jit-x64|cmux-need-[a-z0-9-]+")
SIZED_WORD = re.compile(r"-(?:highmem|build|l|xl|quiet)(?=-|$)")
# 4 vCPU and 16 GB, Blacksmith's 4 vCPU shape (runner_pools.NAMESPACE_LINUX; CI_CLOUD_LABEL_HEALTH probes it).
SPILL = "nscloud-ubuntu-24.04-amd64-4x16"
NAMESPACE_LABEL = re.compile(r"nscloud-ubuntu-\d+\.\d+-amd64-\d+x\d+")
# A job's spill is the smallest Namespace shape holding its measured size class: runner_vocabulary.shape_for(vocab,
# "namespace", CLASS) over .github/runner-vocabulary.json (cmux#77053, cmux-ci#532). The one-job class is 4 vCPU, so
# only s and m occur; an unmeasured job takes m, the label's own size. Namespace is the secret route's first carrier
# there ("secret": ["namespace", "blacksmith"]), and the only one a re-run takes here: Blacksmith labels can land on a
# reused VM (above). tests/test_ci_owned_linux_spill.py holds each rung to the job's measured class.
NAMESPACE_SHAPE = {"s": "nscloud-ubuntu-24.04-amd64-2x4", "m": SPILL}


def spill_for(size_class: str | None) -> str:
    """The Namespace shape a job of `size_class` spills to (m when unmeasured or larger than the one-job class)."""
    return NAMESPACE_SHAPE.get(size_class or "m", SPILL)


def one_job(label: object) -> bool:
    """`label` is a one-job owned Linux label of the 4 vCPU class."""
    value = str(label or "")
    return bool(ONE_JOB_LABEL.fullmatch(value)) and not SIZED_WORD.search(value.removesuffix("-jit-x64"))


# Queue-time routing is not here: on main no Linux runs-on reads a variable (#53905,
# test_ci_linux_runs_on_reads_no_variable), and the overflow switch is read only as the label itself. A label whose
# carriers are gone pages through starved_labels.py (the class is in its scope) within 10 minutes.
SWITCH = "!startsWith(vars.CI_OVERFLOW_LINUX, 'nscloud-')"  # accepted by _guarded() and unrung(), never written


def rung(label: str, spill: str = SPILL) -> str:
    """The attempt-1-only form of `label`: the owned label first, the sponsor on any re-run."""
    return f"github.run_attempt == 1 && '{label}' || '{spill}'"


def _guarded(label: str) -> re.Pattern[str]:
    return re.compile(r"github\.run_attempt == 1 && (?:" + re.escape(SWITCH) + r" && )?'" + re.escape(label)
                      + r"' \|\| '(" + NAMESPACE_LABEL.pattern + r")'")


def spills_on_rerun(runs_on: str, label: str) -> bool:
    """Whether a re-run of a job with this `runs-on`, created on `label`, leaves it for a Namespace label: every
    literal `'label'` in it sits in a rung()."""
    literal = f"'{label}'"
    total = runs_on.count(literal)
    return total > 0 and len(_guarded(label).findall(runs_on)) == total


def unguarded(runs_on: str) -> list[str]:
    """The one-job labels `runs-on` names outside a rung(): the job would re-queue on them when re-run."""
    found = []
    for label in sorted(set(re.findall(r"'([a-z0-9][a-z0-9.-]*)'", runs_on))):
        if one_job(label) and not spills_on_rerun(runs_on, label):
            found.append(label)
    return found


_TOP_OR = re.compile(r"\s*\|\|\s*")


def _tail(expression: str, start: int, end: int) -> bool:
    """The literal at [start, end) is a top-level `|| 'label'` operand: preceded by `||` (or the expression start)
    and followed only by the expression's close."""
    before = expression[:start].rstrip()
    after = expression[end:].strip()
    return (before.endswith("||") or before.endswith("${{")) and after == "}}" and expression.count("(", 0, start) \
        == expression.count(")", 0, start)


def rewrite_runs_on(runs_on: str, labels: Iterable[str] | None = None, spill: str = SPILL) -> str:
    """`runs-on` with each unguarded one-job label (or each of `labels`) put behind rung(). A top-level tail operand
    is written bare (what test_ci_secret_jobs_secret_jit.leads_with_jit reads); anywhere else it is parenthesized."""
    wanted = set(labels) if labels is not None else set(unguarded(runs_on))
    if not wanted or "${{" not in runs_on:
        return runs_on
    out, index = [], 0
    pattern = re.compile(r"'(" + "|".join(re.escape(label) for label in sorted(wanted)) + r")'")
    guarded_spans = [match.span() for label in wanted for match in _guarded(label).finditer(runs_on)]
    for match in pattern.finditer(runs_on):
        if any(start <= match.start() < end for start, end in guarded_spans):
            continue
        out.append(runs_on[index:match.start()])
        form = rung(match.group(1), spill)
        out.append(form if _tail(runs_on, match.start(), match.end()) else f"({form})")
        index = match.end()
    out.append(runs_on[index:])
    return "".join(out)


_RUNG = re.compile(r"\(?github\.run_attempt == 1 && (?:" + re.escape(SWITCH) + r" && )?('(?:" + ONE_JOB_LABEL.pattern
                   + r")') \|\| '"
                   + NAMESPACE_LABEL.pattern + r"'\)?")


def unrung(runs_on: str) -> str:
    """`runs-on` as attempt 1 sees it: each rung() back to its owned label. Guards that judge the attempt-1 route
    (the gate label, the secret JIT label, the write-token JIT label) read this; the spill itself is judged here."""
    return _RUNG.sub(lambda match: match.group(1), runs_on)


# Jobs that keep their owned label on every attempt: release, signing and deploy credentials stay on our one-job VMs
# (the coordinator relaying Leo, 2026-12-08: CI test and gate secrets only; signing and release keys untouched). A
# release or signing secret or environment (tests/test_ci_secret_jobs_secret_jit.py RELEASE_*), or a production,
# staging or deploy environment or database credential.
KEEP_SECRET = re.compile(
    r"secrets\.(?:CMUX_RELEASE_APP\w*|\w*(?:SIGN|NOTAR|APPLE|_P12|PRIVATE_KEY|SPARKLE|ASC_|RELEASE|MIGRATOR|DATABASE"
    r"|DEPLOY|PROD|CLOUDFLARE_API|FREESTYLE_API)\w*)")
KEEP_ENVIRONMENT = re.compile(r"release|sign|promote|notar|production|staging|deploy|prod\b")


def keeps_owned(job: dict) -> bool:
    """A job whose secrets or environment must never reach a vendor VM: it keeps its owned label on every attempt."""
    import json  # noqa: PLC0415
    environment = job.get("environment")
    environment = str((environment.get("name") if isinstance(environment, dict) else environment) or "")
    return bool(KEEP_SECRET.search(json.dumps(job)) or KEEP_ENVIRONMENT.search(environment))
