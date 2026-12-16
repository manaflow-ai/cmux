#!/usr/bin/env python3
"""Every nightly.yml job runs only on our own Mac minis.

Lawrence, 2026-10-30: nightlies run ONLY on our own Mac minis. Not Blacksmith
(tests/test_nightly_never_blacksmith.py), and not GitHub-hosted Ubuntu or macOS or the fleet's
GCP Linux VMs either. Run 41751864551 still put decide and sentry-dsyms-nightly on ubuntu-24.04
and the release-signer pool (signer-build, signer-app, signer-dmg-image, signer-dmg, and the
legacy-identity copies) on Linux.

1. Each job's runs-on, evaluated for manaflow-ai over sampled attempts, refs, events and picker
   outputs, names a glaeda label (or a variable that holds one). Lawrence, 2026-11-04: "Never move a
   nightly job to Blacksmith, a GitHub-hosted runner or another mini". HOSTED_TAIL_JOBS are the only
   exceptions, each with its reason, and this list may only shrink. CMUX_LINUX_JOBS, the secret-free Linux
   controls, take our own persistent Linux pool (cmux-linux) instead, and RESERVED_MEMORY_JOBS, whose rustc outgrows an
   elastic cmux-linux slot, the reserved nightly Linux label. Each HOSTED_TAIL_JOBS job holds a release secret
   (so never the nightly mini's shared light runners) and runs only in the tail (run_tail: on nightly-next
   the dispatched run outside the push group), so a JIT VM's start never holds the push group or the
   feed. On every attempt each takes the owned one-job JIT label cmux-need-xl (an ephemeral
   GCP VM), never GitHub-hosted Ubuntu: hosted runners start nothing in manaflow-ai (Leo, 2026-11-21:
   "the ci must flow"), and hosted ubuntu-24.04 had 307 jobs queued, the oldest for 39 min, on 2026-11-08. On the
   trusted signing runner each would hold the whole Mac (glaeda's exclusive class) for a long or
   wait-bound stretch while the next run builds and signs there. Every job in the push run, and every
   short secret job, takes the trusted signing runner instead. HOSTED_LOOP_JOBS is Leo's override for one
   loop-run job, the GitHub release upload (2026-11-08: "no. if this is still a good idea, we can still do it."):
   it holds the release App key, so it runs on an ephemeral one-job JIT VM, as publish-release-notes does with the
   same key, rather than holding the whole signing Mac; it never takes a mini or the whole-Mac claim.
2. The Linux release-signer pool is gone: the jobs, the sign_pool input and the
   CI_NIGHTLY_NEXT_SIGN_POOL switch. The Mac signers sign every nightly.
3. The fleet-Linux early admission is gone from decide: no step starts or reads it.
4. The secret-holding jobs glaeda already admits as exclusive hold the whole mini as the Mac
   signing jobs do: the claim gate first, the claim before any secret, a clean workdir, and an
   always() step that wipes this job's credentials and files.
5. The notarization recovery takes an owned pick of its own (signing_runner.py owned, held to its
   attempt), not the side lane.
6. ensure-gh.sh and reel-install-ffmpeg.sh work on a Mac (Homebrew), with no apt-get or sudo.
"""

from __future__ import annotations

import hashlib
import json
import os
import random
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from fork_runner_routing import parse_expression  # noqa: E402
from nightly_expr_eval import evaluate  # noqa: E402
import test_nightly_never_blacksmith as never_blacksmith  # noqa: E402
from test_nightly_never_blacksmith import JOBS, ROOT  # noqa: E402
import workflow_jobs  # noqa: E402
from test_nightly_never_blacksmith import manaflow_route as fork_free_route  # noqa: E402
from test_ci_signing_owned_mac import CLAIM, CLAIM_GATE_ID, claim_gate_for, picker_ref_failures  # noqa: E402

import yaml  # noqa: E402
sys.path.insert(0, str(ROOT / "scripts/ci"))
import gh_expressions  # noqa: E402  (finds each ${{ }}: a regex cuts at a }} in a string)

WORKFLOW_TEXT = (ROOT / ".github/workflows/nightly.yml").read_text(encoding="utf-8")
RAW = yaml.safe_load(WORKFLOW_TEXT)

# The owned one-job JIT label (an ephemeral GCP VM per job): every attempt of each job below. It replaced
# GitHub-hosted ubuntu-24.04, which starts nothing in manaflow-ai (Leo, 2026-11-21: "the ci must flow").
# The #75351 move put the hosted tail jobs and republish-nightly-deltas on the nightly Linux label that the pinned and
# memory-heavy jobs also name; each job's own expectation below says how it takes it.
JIT_LABEL = "cmux-need-xl"


def hosted_route(name: str, attempt: object) -> str:
    """The label an ephemeral (tail or loop) job resolves to on a manaflow-ai run: the JIT label on every attempt."""
    # The admission step reserves a source before the builder starts. Accept the exact
    # reserved control selector during rollout, and keep the previous selector on older refs.
    if name == "admit-nightly-next-source" and workflow_jobs.runs_on_cells(JOBS[name]) == [RESERVED_LINUX_CONTROL_RUNS_ON]:
        return NIGHTLY_LINUX
    return JIT_LABEL


# The only nightly.yml jobs off our minis: secret jobs that run only in the tail, outside the push group, whose
# whole-Mac hold on the trusted signing runner would be long or wait-bound. They take JIT_LABEL, never a hosted or
# Blacksmith runner. job -> why it stays off the minis.
HOSTED_TAIL_JOBS = {
    "republish-nightly-deltas": "R2 and feed uploads that wait out the rate limit (360 min timeout); needs no Mac (#75351)",
    "sentry-dsyms-nightly": "a Sentry upload of 10.8 and 19.7 min (runs 41471126151, 41466468306)",
    "sign-release-notes": "a span fetch that waits through API rate limits (70 min), and release-notes.py's "
                          "openssl pkeyutl -rawin, which macOS's LibreSSL lacks",
    "publish-release-notes": "up to 130 min of publish-lease and API rate-limit waits",
    "publish-nightly-reel": "an ffmpeg render of up to 90 min",
    # Leo, 2026-11-25: "freeing up the Mac's from doing things that don't need Mac's asap". No secret, but a
    # pull-requests: write token, so the one-job JIT VM rather than the shared persistent cmux-linux pool.
    "published-in": "up to 300 min of paced PR comments through the API (7.5 s a write); compiles nothing",
}
# #62726: a manual nightly-next dispatch (inputs.nightly_next_restore_notes) that restores archived notes and verifies
# the public signed pair behind the publish lease. It never runs in a push run, so it is not a tail job; no compile and
# no signing key, so the literal one-job JIT VM. job -> why.
HOSTED_RESTORE_JOBS = {
    "restore-historical-notes": "a manual note restore under the publish lease; compiles and signs nothing",
}
# The post-feed dispatch jobs (#56483): a refused dispatch moves to cmux-bot's and the CI pools' installation hours at
# once instead of sleeping out github.token's (run 45562645699 slept 18.4 and 12.9 min), so each mints those App
# tokens. #56483 moved them off the mini to keep the keys off it; they take the one-job JIT VM, not the PR-shared
# persistent Linux runners. They run in the push run too (after nightly-next-one or publish), so a slow JIT start
# delays the push group's end: the stated cost, as for HOSTED_LOOP_JOBS. They hold only the dispatch keys. job -> why.
HOSTED_DISPATCH_JOBS = {
    "wake-nightly-next-tick": "asks main's nightly-next tick; a refused dispatch moves to another App's hour",
    "dispatch-published-in": "asks for the post-publication run; a refused dispatch moves to another App's hour",
}
# supersede-queued-nightly-next (#78082) left the JIT label for the nightly-only Mac pool: no secret, an actions:
# write github.token, and it sat 7 min in that label's queue (tests/test_nightly_light_jobs_not_xl.py).
HOSTED_DISPATCH_SECRETS = {"CMUX_BOT_APP_KEY", "CMUX_CI_POOL_KEYS"}
HOSTED_DISPATCH_APP_SECRETS = {}
# Leo's override (2026-11-08, "no. if this is still a good idea, we can still do it."): loop-run jobs on an ephemeral
# VM (GitHub-hosted Ubuntu then, JIT_LABEL now). job -> why. Its whole-Mac hold on a fleet host (289-406 s a build, after 79-412 s queued behind keep-published-dsyms:
# runs 42547726872, 42552327203, 42555458535, 42563930397) kept the signer from the next sign; a hosted job queued
# 2-89 s in the same runs' tails. It holds the push group as before, so a slow JIT VM start would hold it too: the
# stated cost.
# The manual split path can arrive independently of this guard's pin.
HAS_MANUAL_SOURCE_ADMISSION = "manual_source_admission" in JOBS["decide"]["outputs"]
MANUAL_HOSTED_LOOP_JOBS = {
    "admit-manual-nightly-next-source": "waits for the same source before allocating the split signer",
    "release-manual-nightly-next-source": "releases the R2 reservation after split publication",
}
HOSTED_LOOP_JOBS = {
    "publish-nightly-next-github": "uploads only, with the release App key that publish-release-notes already takes to "
                                   "an ephemeral JIT VM; on the signer it held the whole Mac",
    "keep-published-dsyms": "downloads and retains symbols with release credentials; on the signer its API and R2 work "
                            "held the whole Mac",
    # 84 s of a 237 MB upload on the signer after the feed (run 46065369073); the DMG is already on R2.
    "nightly-next-variant-from-r2": "reads the tested DMG back from R2 with the nightly-next R2 keys and uploads the "
                                    "variant artifact; on the signer the upload held the whole Mac",
    "admit-nightly-next-source": "waits for the same source's publication reservation before allocating a signer",
    "release-unadopted-nightly-next-source": "releases the R2 reservation after a failed or skipped signer",
    **(MANUAL_HOSTED_LOOP_JOBS if HAS_MANUAL_SOURCE_ADMISSION else {}),
}
# The pin can precede the workflow update. Preflight shares decide's Mac route
# in the serial layout and has its own owned Linux route in the parallel layout.
# The preflight now takes the nightly control route (&nightly-control-runner: the nightly-only minis), so it is
# on our minis and needs no hosted listing.
HOSTED_PREFLIGHT_JOBS = (
    {} if RAW["jobs"]["decide"].get("needs") == "runner-preflight"
    or "vars.CI_NIGHTLY_ONLY_RUNNER" in workflow_jobs.runs_on(RAW["jobs"]["runner-preflight"])
    else {"runner-preflight": "checks runner availability in parallel with decide"}
)
# Secret-free Linux controls on our own persistent Linux pool, cmux-linux: one label for every own-branch Linux job.
HOSTED_DISPATCH_RUNS_ON = f"${{{{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || '{JIT_LABEL}' }}}}"
# A fork takes GitHub-hosted Ubuntu.
# #76094: under the NIGHTLY's own label, served by our owned scaler: a runner started for a NIGHTLY job on plain
# cmux-linux was taken by the bulk backlog (tests/test_ci_nightly_jobs_own_label.py).
NIGHTLY_LINUX = "cmux-need-secret-nightly"
CMUX_LINUX_RUNS_ON = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-need-secret-nightly' }}"
# The webview checks (no secret, no credential) take cmux-linux-nightly, the label only the NIGHTLY's own jobs name
# (cmux-ci owned_elastic_runners NIGHTLY_LINUX_LABEL, served first on every owned Linux host). On
# cmux-need-secret-nightly a runner minted for them is handed the label's oldest queued job, and cmux-tui artifacts'
# feat-cmux-next tree runs queue one "mark the commits whose tree is ready" there per push: 2026-12-14 07:41Z the
# webview checks and the client resolver waited 9.8-9.9 min behind mark jobs queued 10-18 min, and the checks before
# the signer 6.5 min. Over the last 10 nightly-next runs those three jobs waited a mean 2.5-2.9 min (max 9.9) there,
# while 64 jobs on cmux-linux-nightly that day (nightly-pr-build's coalesce, route, helpers) waited a mean 0.5 (max 2.8).
OWN_LABEL_RUNS_ON = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-linux-nightly' }}"
OWN_LABEL_JOBS = ("check-nightly-webviews", "early-nightly-webviews", "nightly-next-one-presign")
CMUX_LINUX_JOBS = ("prepare-nightly-variant-primary", "prepare-nightly-variant", "await-nightly-tree-marker",
                   "check-nightly-webviews", "early-nightly-webviews",
                   # The signer's webview checks, off the signer (no secret).
                   "nightly-next-one-presign",
                   # The hedge's one-row-per-signer summary (#63757): reads run state only, no secret.
                   "nightly-next-hedge-verdict",
                   # Waits for nightly-next-one's runner and pins the hedge elsewhere (2026-12-04): reads run state only.
                   "place-nightly-next-hedge")
# A read-only lookup token a control may hold (#60803: quota-goblin's one-repo read token), job -> secrets.
# None now: the Ghostty helper lookup, which held NIGHTLY_HELPER_LOOKUP_TOKEN here, takes decide's nightly-only route
# (test_nightly_trusted_routing.py: no credential on cmux-linux, which pull request jobs share).
# #81145: the hedge placement polls run state with the CI pool tokens (docs/ci/nightly-workflow-notes/2026-11-30-ci-pool-tokens.md),
# read-only reads that keep the job token for its last call.
CMUX_LINUX_READ_SECRETS: dict[str, set[str]] = {"place-nightly-next-hedge": {"CI_POOL_TOKEN_1", "CI_POOL_TOKEN_2"}}
# The live-ref overlay step (cmux/live_ref_steps.py, #78289) follows each cmux checkout in every nightly.yml job with a
# read-only token on cmux-infra's scripts/ci. It writes nothing and reaches nothing else, so it is no credential: a control
# that holds only it still "holds no secret", and the claim gate still comes before the first real secret.
READ_ONLY_INFRA_SECRETS = {"CI_INFRA_READ_TOKEN", "CI_INFRA_DEPLOY_KEY"}


def credential_names(node) -> set[str]:
    return workflow_jobs.secret_names(node) - READ_ONLY_INFRA_SECRETS
# report-nightly-shelf-red holds issues: write, so it takes the nightly-only route every nightly report job does.
# RFD 0021 route by need: of those, the essential ones take the nightly's reserved label on the first run, before a rerun or loop retry.
NIGHTLY_PINNED_JOBS = ("resolve-nightly-cmux-tui-client", "prepare-nightly-variant-primary", "prepare-nightly-variant",
                       "published-build")
NIGHTLY_PINNED_RUNS_ON = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || github.run_attempt == 1 && (github.event_name == 'push' || github.event_name == 'schedule' || github.event_name == 'workflow_dispatch' && inputs.nightly_next_loop_retry == '') && 'cmux-need-xl' || 'cmux-need-secret-nightly' }}"
# Secret-free advisory controls whose cold build has one rustc bigger than a cmux-linux elastic slot's 8 GiB
# memory.max (acpmux's lib peaks at 12.9 GiB, cmux run 47004098296): the reserved nightly Linux label on every
# attempt, which no elastic slot serves, as a rerun on cmux-linux can land on an elastic slot and die. A departure from RFD 0021 for
# these advisory jobs only (docs/ci/nightly-workflow-notes.md#note-52).
RESERVED_MEMORY_JOBS = ("check-nightly-app-store-shelf",)
RESERVED_MEMORY_RUNS_ON = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-need-xl' }}"
# #80259 gave retry-nightly-next the release App key. It uses the reserved secret Linux control route, as
# the other secret-bearing nightly controls do, so that key never reaches a shared mini.
RESERVED_LINUX_CONTROLS = {
    "retry-nightly-next": "dispatches nightly-next loop retries with the release App key on the reserved Linux control pool",
}
RESERVED_LINUX_CONTROL_RUNS_ON = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-need-secret-nightly' }}"
# The pinned ones that hold the CI pool tokens as GH_TOKEN_SPARES (c-bedbdb1917, tests/test_gh_budget_wait.py):
# no credential reaches cmux-linux, which pull request jobs share, so a rerun or loop retry takes decide's
# nightly-only route instead (test_nightly_trusted_routing.py).
CLIENT_RESOLVER = "resolve-nightly-cmux-tui-client"
NIGHTLY_PINNED_CREDENTIALED_JOBS = ("resolve-nightly-cmux-tui-client", "published-build")
NIGHTLY_ONLY_LABELS = ("glaeda-nightly-only-m4pro", "mac-nightly-only")
PARALLEL_DECIDE_ROUTES = tuple(
    f"${{{{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
    f"github.ref == 'refs/heads/nightly-next' && 'cmux-need-xl' || '{lbl}' }}}}"
    for lbl in NIGHTLY_ONLY_LABELS
)
PARALLEL_DECIDE_ROUTE = PARALLEL_DECIDE_ROUTES[0]
# decide behind its needs (#77941) takes the parallel decide's route, past the rc-dry clause, with the nightly-only
# pool variable: the reserved nightly label on nightly-next, else the nightly-only minis. Exactly this string.
DECIDE_ROUTES = tuple(
    f"${{{{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
    f"github.ref == 'refs/heads/nightly-next' && 'cmux-need-xl' || vars.CI_NIGHTLY_ONLY_RUNNER || "
    f"'{lbl}' }}}}"
    for lbl in NIGHTLY_ONLY_LABELS
)
DECIDE_ROUTE = DECIDE_ROUTES[0]
# An RC dry run (rc-dry/** on manaflow-ai, #80049; or an rc_dry=intel dispatch, #80173) builds on the general Mac pool,
# our own fleet: the nightly-only minis' admission takes protected refs only and refused it (run 48602701934). Every
# route that can name a nightly-only label leads with this clause (tests/test_nightly_rc_dry_publishes_nothing.py holds
# what such a run may do); the guards here read the route past it and admit no pool but mac-std in it.
RC_DRY_CLAUSE = re.compile(r"^\$\{\{ (?:startsWith\(github\.ref, 'refs/heads/rc-dry/'\)"
                           r"|\(startsWith\(github\.ref, 'refs/heads/rc-dry/'\) \|\| "
                           r"(?:startsWith\(github\.ref, 'refs/heads/rc/'\) \|\| )?inputs\.rc_dry == 'intel'\)"
                           r"|\(needs\.decide\.outputs\.rc_dry_run == 'true'\))"
                           r" && github\.repository_owner == 'manaflow-ai' && 'mac-std' \|\| ")
RC_DRY_POOL = "mac-std"
# RC_DRY_CLAUSE's body, read inside the one whole expression gh_expressions finds (a regex over the text cuts at a }}).
RC_DRY_LEAD = re.compile(r" (?:startsWith\(github\.ref, 'refs/heads/rc-dry/'\)"
                         r"|\(startsWith\(github\.ref, 'refs/heads/rc-dry/'\) \|\| "
                         r"(?:startsWith\(github\.ref, 'refs/heads/rc/'\) \|\| )?inputs\.rc_dry == 'intel'\)"
                         r"|\(needs\.decide\.outputs\.rc_dry_run == 'true'\))"
                         r" && github\.repository_owner == 'manaflow-ai' && 'mac-std' \|\| ")


def without_rc_dry(runs_on: str) -> str:
    """runs-on past its leading rc-dry clause (exactly RC_DRY_CLAUSE, which names only RC_DRY_POOL); unchanged without one."""
    def past_clause(expression: gh_expressions.Match) -> str:
        body = expression.group(1)
        lead = RC_DRY_LEAD.match(body) if expression.start() == 0 else None
        return expression.group(0) if lead is None else "${{ " + body[lead.end():] + "}}"
    return gh_expressions.EXPRESSION.sub(past_clause, runs_on)


NIGHTLY_PINNED_CREDENTIALED_RUNS_ON_VARIANTS = tuple(
    f"${{{{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || github.run_attempt == 1 && (github.event_name == 'push' || github.event_name == 'schedule' || github.event_name == 'workflow_dispatch' && inputs.nightly_next_loop_retry == '') && 'cmux-need-xl' || vars.CI_NIGHTLY_ONLY_RUNNER || '{lbl}' }}}}"
    for lbl in NIGHTLY_ONLY_LABELS
)
NIGHTLY_PINNED_CREDENTIALED_RUNS_ON = NIGHTLY_PINNED_CREDENTIALED_RUNS_ON_VARIANTS[0]
# The same route where a one-job nightly-next run (#77941) takes the one-job secret Linux VM instead of the reserved
# label on its first attempt: both are owned labels no pull request job can name.
NIGHTLY_PINNED_ONE_JOB_RUNS_ON_VARIANTS = tuple(
    v.replace(
        "&& 'cmux-need-xl' ||",
        "&& (needs.decide.outputs.track == 'nightly-next' && needs.decide.outputs.one_job == 'true' && "
        "'cmux-need-secret-nightly' || 'cmux-need-xl') ||", 1)
    for v in NIGHTLY_PINNED_CREDENTIALED_RUNS_ON_VARIANTS
)
NIGHTLY_PINNED_ONE_JOB_RUNS_ON = ONE_JOB_PINNED_CREDENTIALED_RUNS_ON = NIGHTLY_PINNED_ONE_JOB_RUNS_ON_VARIANTS[0]
# The macOS matrix's secret-free control jobs take the same route as the credentialed pinned ones: the reserved nightly
# label on the first run, then decide's nightly-only minis. The matrix cells themselves (macos-matrix-vm and its
# fallback) run on the VM host the runner preflight (or the retry route) picked, one output per matrix index.
MATRIX_CONTROL_JOBS = ("macos-matrix-dmg",)
# The light verdict trio (10 min or less, no secret) left the saturated reserved label for decide's nightly-only minis
# on every attempt (tests/test_nightly_light_jobs_not_xl.py): *nightly-control-runner.
MATRIX_LIGHT_JOBS = ("macos-matrix-due", "macos-matrix-nightly", "macos-matrix-retry-route")
NIGHTLY_CONTROL_RUNS_ON_VARIANTS = tuple(
    f"${{{{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
    f"vars.CI_NIGHTLY_ONLY_RUNNER || '{lbl}' }}}}"
    for lbl in NIGHTLY_ONLY_LABELS
)
NIGHTLY_CONTROL_RUNS_ON = NIGHTLY_CONTROL_RUNS_ON_VARIANTS[0]
VM_HOST_JOBS = {
    "macos-matrix-vm": "needs.runner-preflight.outputs.vm_host_",
    "macos-matrix-vm-fallback": "needs.macos-matrix-retry-route.outputs.host_",
}
VM_HOST_RUNS_ON = {name: "${{ " + " || ".join(f"matrix.i == {i} && {prefix}{i}" for i in range(6)) + " }}"
                   for name, prefix in VM_HOST_JOBS.items()}
# republish-nightly-deltas (#75351) no longer takes the signer: R2 and feed uploads need no Mac, so every track takes the
# reserved nightly Linux label. It keeps the claim-gate and wipe steps the exclusive publishers share.
REPUBLISH_ON_NIGHTLY_LINUX = "republish-nightly-deltas"
# Jobs on our minis for nightly-next only. Every other track (classic, RC) goes to the JIT label (GitHub-hosted until
# 2026-11-21) through this short-circuit, as before #38596: its release uploads may wait out the API rate limit for up to 360 min, which must
# not hold the exclusive signing Mac. job -> why.
NIGHTLY_NEXT_ONLY_OWNED = {
    "republish-nightly-deltas": "classic and RC release uploads wait out the rate limit (360 min timeout)",
}
TRACK_HOSTED = f"github.ref != 'refs/heads/nightly-next' && '{JIT_LABEL}' ||"
# Leo, 2026-11-10: "It's fine to sign on GitHub hosted tonight" (the only signer had no power). An operator switch:
# vars.CI_NIGHTLY_MINI_PUBLISHER set to exactly ubuntu-24.04 (the value is unchanged) now sends the three Linux
# publishers to the JIT label, since GitHub-hosted Ubuntu starts nothing in manaflow-ai; any other value, or unset,
# leaves every route below as it was. The variable is compared, never used as the label. The hosted-macOS signer
# switch (vars.CI_NIGHTLY_MINI_SIGNER == 'macos-26') is gone: hosted macOS starts nothing either. These tests check
# the owned route behind the switch.
_PUBLISHER_SWITCH = f"vars.CI_NIGHTLY_MINI_PUBLISHER == 'ubuntu-24.04' && '{JIT_LABEL}' || "
# republish-nightly-deltas needs no Mac (R2 and feed uploads), so on nightly-next it takes the JIT label unless
# vars.NIGHTLY_NEXT_REPUBLISH_ON_SIGNER == 'on' (docs/ci/nightly-workflow-notes/2026-11-30-republish-nightly-deltas-off-signer.md).
_REPUBLISH_OFF_SIGNER = f"vars.NIGHTLY_NEXT_REPUBLISH_ON_SIGNER != 'on' && '{JIT_LABEL}' || "
# The #75351 move dropped both operator switches (vars.CI_NIGHTLY_MINI_PUBLISHER, vars.NIGHTLY_NEXT_REPUBLISH_ON_SIGNER)
# from nightly.yml: no job carries one now, and the test below holds every job to zero.
HOSTED_SIGNING_SWITCHES: dict[str, str] = {}


def rc_dry_free_cells(job) -> list[str] | None:
    cells = workflow_jobs.runs_on_cells(job)
    return None if cells is None else [without_rc_dry(cell) for cell in cells]


def manaflow_route(name: str) -> str:
    """The manaflow-ai route of a nightly-next run: past the fork, the other-track short-circuits and the
    operator's hosted signing switch."""
    route = fork_free_route(name)
    if name in HOSTED_SIGNING_SWITCHES:
        route = route.replace(HOSTED_SIGNING_SWITCHES[name], "", 1)
    return route.replace(TRACK_HOSTED, "", 1) if name in NIGHTLY_NEXT_ONLY_OWNED else route


def manaflow_routes(name: str) -> list[str] | None:
    """manaflow_route of each matrix cell of the job's runs-on (`${{ matrix.pool }}` read as its values), or
    None when a matrix value nothing resolves: a guard counts that job as off our minis, never as on them."""
    routes = never_blacksmith.manaflow_routes(name)
    if routes is None:
        return None
    if name in HOSTED_SIGNING_SWITCHES:
        routes = [route.replace(HOSTED_SIGNING_SWITCHES[name], "", 1) for route in routes]
    return [route.replace(TRACK_HOSTED, "", 1) for route in routes] if name in NIGHTLY_NEXT_ONLY_OWNED else routes


# Secret jobs glaeda's SIGNING_JOBS gives the whole mini, that hold no signing keychain. The last two ran on
# GitHub-hosted Ubuntu until glaeda admitted them on the trusted signing runner; republish-nightly-deltas follows
# generate-nightly-deltas' own hold.
EXCLUSIVE_PUBLISHERS = ("promote-nightly-next",
                        "republish-nightly-deltas", "promote-nightly-next-acked")
# publish-nightly left the signer for the one-job secret Linux VM (#80769, docs/design/signer-service.md: publishing
# runs on Linux in the publish environment): no Mac to claim, so it takes exactly this route and still wipes its
# credentials (PublishOnTheSecretLinuxVm).
LINUX_PUBLISHER = "publish-nightly"
LINUX_PUBLISHER_RUNS_ON = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-need-secret-nightly' }}"
# #80769 moved publish-nightly off the whole Mac onto the one-job secret Linux VM (NIGHTLY_LINUX) on every attempt: no
# claim (its claim step moved to generate-nightly-deltas); it still empties its workspace first and wipes last.
JIT_PUBLISHERS = {"publish-nightly": "uploads, tags and feeds on the one-job secret Linux VM (#80769)"}
# Of those, the ones that need no sign pick: promote-nightly-next and its retired (if: false) acked twin share a route.
PROMOTE_ROUTE = ("promote-nightly-next", "promote-nightly-next-acked")
SIGNER = "glaeda-trusted-next-signing"
SIGNER_LABELS = ("glaeda-trusted-next-signing", "mac-trusted-signing")
SIGNER_POOL = ("launch-smoke-nightly", "signer-build", "signer-app", "signer-dmg-image", "signer-dmg",
               "legacy-signer-app", "legacy-signer-dmg-image", "legacy-signer-dmg",
               "verify-nightly-identity-legacy-pool")
# A label or variable that is not one of our minis: hosted, Blacksmith or fleet Linux.
NOT_OURS = re.compile(r"ubuntu-|macos-\d|windows-|blacksmith|cmux-fleet-linux", re.IGNORECASE)
# Off our minis: NOT_OURS, or the owned JIT VM that only the listed ephemeral jobs may take.
OFF_THE_MINIS = re.compile(NOT_OURS.pattern + "|" + re.escape(JIT_LABEL), re.IGNORECASE)
OWNED_PICK = ("needs.find-nightly-next-recovery.outputs.attempt == github.run_attempt && "
              "needs.find-nightly-next-recovery.outputs.sign_owned && "
              "fromJSON(needs.find-nightly-next-recovery.outputs.sign_owned)")


def sample(source: str, rng: random.Random) -> dict:
    context = never_blacksmith.sample(source, rng)
    for ref in list(context):
        if ref == "needs.find-nightly-next-recovery.outputs.sign_owned":
            context[ref] = rng.choice((never_blacksmith.OWNED_LABEL, ""))
    return context


def steps(name: str) -> list[dict]:
    return [step for step in JOBS[name].get("steps") or [] if isinstance(step, dict)]


class EveryJobOnOurMinis(unittest.TestCase):
    def test_every_route_resolves_to_a_mini(self) -> None:
        rng = random.Random(41751864551)
        failures = {}
        for name, job in JOBS.items():
            if name == "decide" and not job.get("needs"):
                self.assertIn(workflow_jobs.single_runs_on(job), PARALLEL_DECIDE_ROUTES)
                continue
            if name == "decide" and rc_dry_free_cells(job) in ([r] for r in DECIDE_ROUTES):
                # #77941's route: the reserved label on nightly-next, else the nightly-only minis. A decide without the
                # nightly-next clause (feat-cmux-next today) is held to the mini routes below like every other job.
                continue
            if name == LINUX_PUBLISHER:
                if workflow_jobs.runs_on_cells(job) != [LINUX_PUBLISHER_RUNS_ON]:
                    failures[name] = "publish-nightly takes only the one-job secret Linux VM"
                continue
            if (name in HOSTED_TAIL_JOBS or name in HOSTED_LOOP_JOBS or name in HOSTED_PREFLIGHT_JOBS
                    or name in HOSTED_RESTORE_JOBS or name == CLIENT_RESOLVER or job.get("uses")):
                continue
            if name in HOSTED_DISPATCH_JOBS:
                if (workflow_jobs.runs_on_cells(job) != [HOSTED_DISPATCH_RUNS_ON]
                        or not credential_names(job) <= HOSTED_DISPATCH_SECRETS | HOSTED_DISPATCH_APP_SECRETS.get(name, set())):
                    failures[name] = "a post-feed dispatch takes the one-job JIT VM and holds only the dispatch keys"
                continue
            if name in RESERVED_LINUX_CONTROLS:
                if (workflow_jobs.runs_on_cells(job) != [RESERVED_LINUX_CONTROL_RUNS_ON]
                        or not credential_names(job) <= {"CMUX_RELEASE_APP_ID", "CMUX_RELEASE_APP_KEY"}):
                    failures[name] = "a release control takes the reserved Linux label and holds only its release App keys"
                continue
            if name in VM_HOST_JOBS:
                if workflow_jobs.runs_on(job) != VM_HOST_RUNS_ON[name] or credential_names(job):
                    failures[name] = "a matrix cell runs only on the preflight's picked VM host and holds no secret"
                continue
            if name in NIGHTLY_PINNED_CREDENTIALED_JOBS or name in MATRIX_CONTROL_JOBS:
                # Attempt 1 the reserved nightly label no PR job can name; else decide's nightly-only route.
                # #76712 gave the shared anchor (&shared-runs-on-3) the client resolver's one-job arm: a fresh
                # one-job nightly-next run takes the secret JIT VM first, never a shared mini.
                if rc_dry_free_cells(job) not in (
                    *([v] for v in NIGHTLY_PINNED_CREDENTIALED_RUNS_ON_VARIANTS),
                    *([v] for v in NIGHTLY_PINNED_ONE_JOB_RUNS_ON_VARIANTS),
                ):
                    failures[name] = "a credentialed pinned control takes the reserved label, then the nightly-only minis"
                continue
            if name in MATRIX_LIGHT_JOBS:
                if rc_dry_free_cells(job) not in ([v] for v in NIGHTLY_CONTROL_RUNS_ON_VARIANTS) or credential_names(job):
                    failures[name] = "a light matrix verdict takes the nightly-only minis and holds no secret"
                continue
            if name in RESERVED_MEMORY_JOBS:
                if workflow_jobs.runs_on_cells(job) != [RESERVED_MEMORY_RUNS_ON] or credential_names(job):
                    failures[name] = "a memory-heavy control takes the reserved nightly Linux label and holds no secret"
                continue
            if name in CMUX_LINUX_JOBS:
                expected = NIGHTLY_PINNED_RUNS_ON if name in NIGHTLY_PINNED_JOBS else CMUX_LINUX_RUNS_ON
                # OWN_LABEL_JOBS may take either route while this copy and nightly.yml's move land apart.
                routes = [[expected], [OWN_LABEL_RUNS_ON]] if name in OWN_LABEL_JOBS else [[expected]]
                # #60803: the ghostty helper lookup reads on its own one-repo read token before github.token.
                allowed = CMUX_LINUX_READ_SECRETS.get(name, set())
                if workflow_jobs.runs_on_cells(job) not in routes or not credential_names(job) <= allowed:
                    failures[name] = "a cmux-linux control takes only cmux-linux and holds no secret"
                continue
            # Each matrix cell (`${{ matrix.pool }}` read as its values) is a route of its own.
            cells, routes = workflow_jobs.runs_on_cells(job), manaflow_routes(name)
            if cells is None or routes is None:
                failures[name] = "runs-on has a matrix value nothing resolves"
                continue
            for runs_on, route in zip(cells or [""], routes or [""]):
                if runs_on == "${{ needs.route-visual-gate-nightly.outputs.runs_on }}":
                    continue  # cmux_next_media_runner.py --idle-now: an idle owned session runner, else the job skips
                if not runs_on.startswith("${{"):
                    if not runs_on or OFF_THE_MINIS.search(runs_on):
                        failures[name] = runs_on
                    continue
                source = route.removeprefix("${{").removesuffix("}}")
                expression = parse_expression(source)
                for _ in range(400):
                    context = sample(source, rng)
                    value = evaluate(expression, context)
                    if value == NIGHTLY_LINUX:
                        continue  # the NIGHTLY's own Linux label (#76094), no pull request job may name it
                    if not value or OFF_THE_MINIS.search(str(value)) or not re.search(r"glaeda|^mac-", str(value)):  # RFD 0185: our minis also carry the unified mac-* labels (#61222)
                        failures[name] = (value, {k: v for k, v in context.items() if v})
                        break
        self.assertEqual(sorted(failures), [], "\n".join(f"{k}: {v}" for k, v in sorted(failures.items())))

    def test_client_resolver_uses_the_secret_lane_for_fresh_one_job_next_runs(self) -> None:
        route = workflow_jobs.single_runs_on(JOBS[CLIENT_RESOLVER]).removeprefix("${{").removesuffix("}}")
        expression = parse_expression(route)
        context = {
            "github.repository_owner": "manaflow-ai",
            "github.run_attempt": 1,
            "github.event_name": "push",
            "inputs.nightly_next_loop_retry": "",
            "needs.decide.outputs.track": "nightly-next",
            "needs.decide.outputs.one_job": "true",
            "vars.CI_NIGHTLY_ONLY_RUNNER": "glaeda-nightly-override",
        }
        for event in ("push", "schedule", "workflow_dispatch"):
            with self.subTest(event=event):
                self.assertEqual(evaluate(expression, context | {"github.event_name": event}), NIGHTLY_LINUX)
        for changes, expected in (
            ({"needs.decide.outputs.one_job": "false"}, JIT_LABEL),
            ({"needs.decide.outputs.track": "nightly"}, JIT_LABEL),
            ({"github.run_attempt": 2}, "glaeda-nightly-override"),
            ({"github.event_name": "workflow_dispatch", "inputs.nightly_next_loop_retry": "1"}, "glaeda-nightly-override"),
            ({"github.run_attempt": 2, "vars.CI_NIGHTLY_ONLY_RUNNER": ""}, NIGHTLY_ONLY_LABELS),
            ({"github.repository_owner": "fork-owner"}, "ubuntu-24.04"),
        ):
            with self.subTest(changes=changes):
                got = evaluate(expression, context | changes)
                if isinstance(expected, tuple):
                    self.assertIn(got, expected)
                else:
                    self.assertEqual(got, expected)

    def test_other_tracks_keep_the_hosted_route(self) -> None:
        for name in NIGHTLY_NEXT_ONLY_OWNED:
            with self.subTest(job=name):
                self.assertTrue(fork_free_route(name).lstrip("${ ").startswith(TRACK_HOSTED),
                                "a non-nightly-next track must not hold the signing Mac through its rate-limit waits")
                # Off nightly-next it is the ephemeral JIT VM, never GitHub-hosted (which starts nothing here).
                self.assertNotRegex(manaflow_route(name), NOT_OURS)  # the switch's compared value aside
                self.assertNotIn("'ubuntu-24.04' ||", fork_free_route(name))

    def test_the_hosted_signing_switch_is_only_on_the_signing_jobs(self) -> None:
        for name in JOBS:
            with self.subTest(job=name):
                cells = [workflow_jobs.runs_on(JOBS[name])] if name in VM_HOST_JOBS else workflow_jobs.runs_on_cells(JOBS[name])
                self.assertIsNotNone(cells, "a runs-on matrix nothing resolves")
                route = "\n".join(cells)
                switches = route.count("CI_NIGHTLY_MINI_SIGNER") + route.count("CI_NIGHTLY_MINI_PUBLISHER")
                self.assertEqual(switches, 1 if name in HOSTED_SIGNING_SWITCHES else 0)
                if name in HOSTED_SIGNING_SWITCHES:
                    self.assertIn(HOSTED_SIGNING_SWITCHES[name], route)
        # The hosted-macOS signer switch is gone: no route reads it.
        self.assertNotIn("CI_NIGHTLY_MINI_SIGNER", WORKFLOW_TEXT)

    def test_only_the_listed_tail_jobs_are_hosted(self) -> None:
        decide = JOBS["decide"]
        parallel_decide = not decide.get("needs")
        off = {name for name in JOBS if not JOBS[name].get("uses") and name not in VM_HOST_JOBS
               and not (name == "decide" and (parallel_decide or rc_dry_free_cells(decide) in ([r] for r in DECIDE_ROUTES)))
               and not (name == LINUX_PUBLISHER and workflow_jobs.runs_on_cells(JOBS[name]) == [LINUX_PUBLISHER_RUNS_ON])
               and name not in MATRIX_CONTROL_JOBS and name not in NIGHTLY_PINNED_JOBS
               and name not in NIGHTLY_PINNED_CREDENTIALED_JOBS and name not in RESERVED_MEMORY_JOBS
               and name not in RESERVED_LINUX_CONTROLS
               and (hosted_route(name, 1) == NIGHTLY_LINUX or (routes := manaflow_routes(name)) is None
                    or any(OFF_THE_MINIS.search(route) for route in routes))}
        self.assertEqual(off, set(HOSTED_TAIL_JOBS) | set(HOSTED_LOOP_JOBS) | set(HOSTED_PREFLIGHT_JOBS)
                         | set(HOSTED_DISPATCH_JOBS) | set(HOSTED_RESTORE_JOBS),
                         "a nightly job may not leave our minis")
        for name in sorted(off):
            with self.subTest(job=name, ephemeral="jit-only"):
                # Each listed job takes the owned one-job JIT VM on every attempt: never GitHub-hosted, never Blacksmith.
                routes = manaflow_routes(name)
                self.assertIsNotNone(routes)
                for route in routes:
                    self.assertNotRegex(route, NOT_OURS)
                    if name in HOSTED_RESTORE_JOBS:
                        self.assertEqual(route, JIT_LABEL)  # a bare literal: manaflow-only by its dispatch input
                    else:
                        self.assertIn(f"'{hosted_route(name, 1)}'", route)
        for name in HOSTED_PREFLIGHT_JOBS:
            with self.subTest(job=name):
                self.assertEqual(credential_names(JOBS[name]), set(), "the preflight holds no secret")
                # issues: write only, for the nightly-next-failure notice (the job's GITHUB_TOKEN; no secret).
                # issues: write opens the failure incident; contents: read is the preflight's contents API fallback
                # (tests/test_ci_contents_api_reads_have_contents_scope.py). Nothing else.
                self.assertEqual(JOBS[name].get("permissions"), {"issues": "write", "contents": "read"})
        for name in (*HOSTED_TAIL_JOBS, *HOSTED_LOOP_JOBS, *HOSTED_DISPATCH_JOBS):
            with self.subTest(job=name):
                permissions = JOBS[name].get("permissions")
                writes = isinstance(permissions, dict) and "write" in permissions.values()
                self.assertTrue(credential_names(JOBS[name]) or writes,
                                "a JIT job without a secret or a write token moves to the light runners")

    def test_the_hosted_loop_upload_never_reaches_a_mini(self) -> None:
        # Each of these secret jobs uses the reserved Linux label on every attempt. None needs to allocate a Mac.
        expected = {"publish-nightly-next-github", "keep-published-dsyms", "nightly-next-variant-from-r2",
                    "admit-nightly-next-source", "release-unadopted-nightly-next-source"}
        manual_jobs = set(MANUAL_HOSTED_LOOP_JOBS)
        expected_manual = manual_jobs if HAS_MANUAL_SOURCE_ADMISSION else set()
        self.assertEqual(manual_jobs & JOBS.keys(), expected_manual)
        self.assertEqual(set(HOSTED_LOOP_JOBS), expected | expected_manual)
        for name in HOSTED_LOOP_JOBS:
            job = JOBS[name]
            resolved = workflow_jobs.resolve(job, name)
            with self.subTest(job=name):
                self.assertEqual(resolved.runs_on_cells,
                                 ["${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
                                  f"'{hosted_route(name, 1)}' }}}}"])
                if name == "publish-nightly-next-github":
                    self.assertIn("secrets.CMUX_RELEASE_APP_KEY", json.dumps(job))
                else:
                    self.assertIn("secrets.NIGHTLY_NEXT_R2_ACCESS_KEY_ID", json.dumps(job))
                self.assertIn("release-next", resolved.environments)
                self.assertEqual(resolved.environments_unresolved, set())
                self.assertNotIn("pick-nightly-sign-runner", json.dumps(job))
                # It stays in the loop run, which the next decide reads (tests/test_nightly_next_tail_off_push_group).
                # nightly-next-variant-from-r2 runs only after this run's own feed write.
                if name in {"publish-nightly-next-github", "keep-published-dsyms"}:
                    self.assertIn("needs.published-build.outputs.cross_run != 'true'", str(job.get("if")))
                elif name == "nightly-next-variant-from-r2":
                    self.assertIn("needs.nightly-next-one.outputs.feed_written == 'true'", str(job.get("if")))
                ids = [step.get("id") for step in steps(name)]
                self.assertNotIn(CLAIM_GATE_ID, ids)
                self.assertFalse(any(CLAIM in str(step.get("run", "")) for step in steps(name)))

    def test_a_hosted_job_runs_only_in_the_tail(self) -> None:
        # The push run holds the push group until its last job ends: a JIT VM's start there delays the next build.
        # A tail job runs only when published-build says the tail runs here (run_tail), or after a job that does.
        def tail_only(name: str, seen: frozenset = frozenset()) -> bool:
            condition = str(JOBS[name].get("if", ""))
            if "needs.published-build.outputs.run_tail == 'true'" in condition:
                return True
            return any(other not in seen and other in JOBS and tail_only(other, seen | {name})
                       for other in re.findall(r"needs\.([\w-]+)\.result == 'success'", condition))
        for name in HOSTED_TAIL_JOBS:
            with self.subTest(job=name):
                self.assertTrue(tail_only(name), f"{name} may run in the push run, which holds the push group")
                condition = str(JOBS[name].get("if", ""))
                # always() only beside the run_tail gate, which a push run never satisfies.
                if "needs.published-build.outputs.run_tail == 'true'" not in condition:
                    self.assertNotIn("always()", condition)


class NoLinuxSignerPool(unittest.TestCase):
    def test_the_pool_jobs_are_gone(self) -> None:
        self.assertEqual([name for name in SIGNER_POOL if name in JOBS], [])
        for name, job in JOBS.items():
            needs = job.get("needs") or []
            needs = [needs] if isinstance(needs, str) else needs
            with self.subTest(job=name):
                self.assertFalse(set(needs) & set(SIGNER_POOL))
                self.assertFalse(re.search(r"needs\.(?:%s)\." % "|".join(map(re.escape, SIGNER_POOL)), json.dumps(job)))

    def test_no_switch_turns_it_on(self) -> None:
        dispatch = ((RAW.get("on") or RAW.get(True) or {}).get("workflow_dispatch") or {}).get("inputs") or {}
        self.assertNotIn("sign_pool", dispatch)
        self.assertNotIn("inputs.sign_pool", WORKFLOW_TEXT)
        self.assertNotIn("CI_NIGHTLY_NEXT_SIGN_POOL", WORKFLOW_TEXT)


class NoFleetLinuxAdmission(unittest.TestCase):
    def test_decide_starts_no_linux_admission(self) -> None:
        runs = " ".join(str(step.get("run", "")) for step in steps("decide"))
        self.assertNotIn("nightly_linux_admission.py", runs)
        self.assertNotIn("OVERFLOW_LINUX", json.dumps(JOBS["decide"]))

    def test_no_job_reads_a_linux_placement(self) -> None:
        for name in JOBS:
            with self.subTest(job=name):
                self.assertNotRegex(json.dumps(JOBS[name]),
                                    r"needs\.decide\.outputs\.early_(?:linux_\w+|admission_ready|resolve_\w+_runner|"
                                    r"find_\w+_runner|build_nightly_inputs_runner)\b"
                                    r"|needs\.build-nightly-app\.outputs\.light_linux_runner\b")
        self.assertNotIn("cmux-fleet-linux", WORKFLOW_TEXT)


class PublishersHoldTheWholeMini(unittest.TestCase):
    def test_route_is_the_owned_pool_held_to_its_attempt(self) -> None:
        # promote-nightly-next runs alone (a main dispatch, no build) and keeps its earlier route: the signer
        # refuses a dispatch (test_nightly_signing_on_cmux15.test_promote_keeps_its_earlier_route). The nightly-only
        # minis' admission (glaeda-nightly-only-admit) refuses every signing-class job, so no publisher may land there.
        for name in PROMOTE_ROUTE:
            self.assertEqual(without_rc_dry(manaflow_route(name)),
                             "${{  github.event_name == 'push' && github.ref == 'refs/heads/nightly-next' && "
                             "vars.CI_NIGHTLY_SIGN_RUNNER || 'mac-nightly' }}")
        for name in EXCLUSIVE_PUBLISHERS:
            with self.subTest(job=name):
                route = manaflow_route(name)
                if name == REPUBLISH_ON_NIGHTLY_LINUX:
                    self.assertEqual(workflow_jobs.runs_on_cells(JOBS[name]),
                                     ["${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
                                      f"github.ref != 'refs/heads/nightly-next' && '{JIT_LABEL}' || '{JIT_LABEL}' }}}}"])
                    continue
                if name not in PROMOTE_ROUTE:
                    signer_re = "|".join(re.escape(lbl) for lbl in SIGNER_LABELS)
                    self.assertRegex(route, rf"(?:\$\{{\{{|\|\|)\s*'(?:{signer_re})'")
                self.assertNotRegex(route, NOT_OURS)
                self.assertNotIn("CI_NIGHTLY_ONLY_RUNNER", route)
                for lbl in NIGHTLY_ONLY_LABELS:
                    self.assertNotIn(lbl, route)
                if name not in PROMOTE_ROUTE:
                    self.assertTrue(route.rstrip(" }").endswith(tuple(f"'{lbl}'" for lbl in SIGNER_LABELS)), route)

    def test_a_jit_publisher_takes_only_the_nightly_linux_vm(self) -> None:
        for name in JIT_PUBLISHERS:
            with self.subTest(job=name):
                self.assertEqual(manaflow_routes(name), [f"${{{{  '{NIGHTLY_LINUX}' }}}}"])
                self.assertEqual(steps(name)[0].get("id"), "clean-workdir")
                self.assertEqual(steps(name)[-1].get("id"), "wipe-credentials")

    def test_claim_gate_first_then_claim_and_clean_workdir_before_any_secret(self) -> None:
        for name in EXCLUSIVE_PUBLISHERS:
            if name == REPUBLISH_ON_NIGHTLY_LINUX:
                # It runs on the one-job JIT VM on every route (#75351): no Mac to claim, so no claim gate.
                continue
            with self.subTest(job=name):
                job_steps = steps(name)
                gate = job_steps[0]
                self.assertEqual(gate.get("id"), CLAIM_GATE_ID)
                expected_gate = claim_gate_for("nightly.yml").strip()
                accepted_gates = {
                    expected_gate,
                    expected_gate.replace("its signing slot", "the whole mini").replace("holds the signing slot", "holds the whole mini"),
                    expected_gate.replace("the whole mini", "its signing slot").replace("holds the whole mini", "holds the signing slot"),
                }
                self.assertIn(str(gate.get("run", "")).strip(), accepted_gates)
                self.assertFalse(set(gate) - {"name", "run", "shell", "id"})
                first_secret = next(i for i, step in enumerate(job_steps) if credential_names(step))
                claim = next((i for i, step in enumerate(job_steps) if CLAIM in str(step.get("run", ""))), None)
                # Second, before any checkout: the workspace an earlier job left is emptied on an owned Mac.
                clean = job_steps[1]
                self.assertEqual(clean.get("id"), "clean-workdir")
                self.assertNotIn("if", clean)
                self.assertRegex(str(clean.get("run", "")), r'find "\$ws" -mindepth 1 -maxdepth 1 -exec rm -rf')
                self.assertIsNotNone(claim)
                self.assertLess(claim, first_secret)
                self.assertEqual(credential_names(workflow_jobs.effective_env(None, JOBS[name])), set())

    def test_the_linux_publisher_takes_only_the_secret_vm_and_wipes_its_credentials(self) -> None:
        job = JOBS[LINUX_PUBLISHER]
        self.assertEqual(workflow_jobs.runs_on_cells(job), [LINUX_PUBLISHER_RUNS_ON])
        self.assertNotIn(SIGNER, workflow_jobs.runs_on(job))
        self.assertEqual(credential_names(workflow_jobs.effective_env(None, job)), set())
        last = steps(LINUX_PUBLISHER)[-1]
        self.assertEqual(last.get("id"), "wipe-credentials")
        self.assertEqual(str(last.get("if", "")), "always()")
        # The same wipe the Mac publishers run (test_credentials_are_wiped_after_the_job): runner temp and workspace.
        run = str(last.get("run", ""))
        self.assertIn('find "$tmp" -mindepth 1 -maxdepth 1', run)
        self.assertIn('find "$ws" -mindepth 1 -maxdepth 1 -exec rm -rf', run)

    def test_credentials_are_wiped_after_the_job(self) -> None:
        for name in EXCLUSIVE_PUBLISHERS:
            with self.subTest(job=name):
                last = steps(name)[-1]
                self.assertEqual(last.get("id"), "wipe-credentials")
                self.assertEqual(str(last.get("if", "")), "always()")
                run = str(last.get("run", ""))
                self.assertIn('find "$tmp" -mindepth 1 -maxdepth 1', run)
                self.assertIn('find "$ws" -mindepth 1 -maxdepth 1 -exec rm -rf', run)


class OwnedWorkdirSteps(unittest.TestCase):
    """The clean and wipe steps, run: they empty the workspace (and the temp dir, but the runner's own) on an
    owned Mac, and touch nothing on an ephemeral runner."""

    # The owned-fleet marker the steps test besides the runner name. Fleet Linux hosts (the cmux-linux pool, lane
    # VMs) carry it too, so the test points the step at a marker of its own instead of reading the host's: with the
    # host's, "an ephemeral runner" emptied its workspace there and both tests went red (feat-cmux-next 82b21593).
    FLEET_MARKER = "/Users/Shared/cmux-build-fleet"

    def run_step(self, step: dict, runner: str, runner_os: str, fleet: bool = False) -> tuple[set, set]:
        with tempfile.TemporaryDirectory() as temp:
            ws, tmp = Path(temp) / "ws", Path(temp) / "tmp"
            for directory in (ws / "nightly-out", ws / ".publish-tooling", tmp / "gh-app-token", tmp / "_runner_file_commands"):
                directory.mkdir(parents=True)
            (ws / "appcast.xml").write_text("feed")
            (tmp / "gh-app-token" / "token").write_text("x")
            marker = Path(temp) / "fleet-marker"
            if fleet:
                marker.mkdir()
            run = str(step["run"])
            self.assertIn(f"[ -d {self.FLEET_MARKER} ]", run)
            run = run.replace(self.FLEET_MARKER, str(marker))
            subprocess.run(["/bin/bash", "-e", "-c", run], check=True,
                           env={"PATH": "/usr/bin:/bin", "HOME": temp, "RUNNER_NAME": runner,
                                "RUNNER_OS": runner_os,
                                "GITHUB_WORKSPACE": str(ws), "RUNNER_TEMP": str(tmp)}, stdin=subprocess.DEVNULL)
            return {p.name for p in ws.iterdir()}, {p.name for p in tmp.iterdir()}

    def run_claim_gate(self, runner: str, runner_os: str, claim: str = "") -> tuple[subprocess.CompletedProcess, str]:
        with tempfile.TemporaryDirectory() as temp:
            output = Path(temp) / "github-output"
            env = {"PATH": "/usr/bin:/bin", "HOME": temp, "RUNNER_NAME": runner,
                   "RUNNER_OS": runner_os, "GITHUB_OUTPUT": str(output)}
            if claim:
                env["GLAEDA_JOB_CLAIM"] = claim
            result = subprocess.run(["/bin/bash", "-e", "-c", str(steps("generate-nightly-deltas")[0]["run"])],
                                    capture_output=True, text=True, env=env, stdin=subprocess.DEVNULL)
            return result, output.read_text() if output.exists() else ""

    def test_claim_gate_does_not_treat_a_linux_shared_path_as_owned(self) -> None:
        result, output = self.run_claim_gate("GitHub Actions 12", "Linux")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(output, "")
        result, output = self.run_claim_gate("glaeda-runner-cmux7-glaeda-nightly-only-4", "Linux", "exclusive")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(output, "claim=owned\n")

    def test_clean_empties_the_workspace_on_an_owned_mac(self) -> None:
        clean = next(step for step in steps("publish-nightly") if step.get("id") == "clean-workdir")
        self.assertEqual(self.run_step(clean, "glaeda-runner-cmux15-glaeda-nightly-only-3", "macOS"),
                         (set(), {"gh-app-token", "_runner_file_commands"}))
        self.assertEqual(self.run_step(clean, "GitHub Actions 12", "Linux")[0], {"nightly-out", ".publish-tooling", "appcast.xml"})
        # A fleet Mac whose runner name is not glaeda's is owned by its marker.
        self.assertEqual(self.run_step(clean, "GitHub Actions 12", "macOS", fleet=True)[0], set())
        # A fleet Linux host carries the marker too, but it is not an owned Mac: its workspace stays.
        self.assertEqual(self.run_step(clean, "GitHub Actions 12", "Linux", fleet=True)[0], {"nightly-out", ".publish-tooling", "appcast.xml"})

    def test_wipe_removes_tokens_and_files_but_the_runners_own(self) -> None:
        wipe = steps("publish-nightly")[-1]
        self.assertEqual(self.run_step(wipe, "glaeda-runner-cmux7s-glaeda-nightly-only-4", "macOS"), (set(), {"_runner_file_commands"}))
        self.assertEqual(self.run_step(wipe, "GitHub Actions 12", "Linux")[1], {"gh-app-token", "_runner_file_commands"})
        self.assertEqual(self.run_step(wipe, "GitHub Actions 12", "macOS", fleet=True), (set(), {"_runner_file_commands"}))
        self.assertEqual(self.run_step(wipe, "GitHub Actions 12", "Linux", fleet=True)[1], {"gh-app-token", "_runner_file_commands"})


class RecoveryTakesAnOwnedPick(unittest.TestCase):
    def test_find_recovery_picks_an_owned_mini(self) -> None:
        job = JOBS["find-nightly-next-recovery"]
        outputs = job.get("outputs") or {}
        self.assertEqual(str(outputs.get("attempt", "")).strip(), "${{ github.run_attempt }}")
        step_id = re.search(r"steps\.([\w-]+)\.outputs\.owned\b", str(outputs.get("sign_owned", "")))
        self.assertTrue(step_id, outputs.get("sign_owned"))
        pick = next(step for step in steps("find-nightly-next-recovery") if step.get("id") == step_id.group(1))
        self.assertIn("scripts/ci/signing_runner.py owned", str(pick.get("run", "")))
        self.assertNotIn("sign_runner", outputs)
        self.assertNotIn("sign_alternate", outputs)
        self.assertEqual(picker_ref_failures("find-nightly-next-recovery", job), [])

    def test_recovery_jobs_read_the_pick(self) -> None:
        route = re.sub(r"\s+", " ", manaflow_route("recover-nightly-next-notarization"))
        self.assertIn(OWNED_PICK, route)
        self.assertNotIn("CI_SIDE_LANE_RUNNER", route)
        self.assertNotIn("'glaeda-std-xcode-26.6'", route)

    def test_recovered_verify_never_takes_the_signer_pin(self) -> None:
        # glaeda admits only signing jobs on a signing mini: on the recovery signer's pin this secret-free job was
        # refused ("untrusted: NEXT nightly needs its exact nightly.yml signing job", run 43224144950), so a build
        # whose notarization outlasted 20 minutes never published (ask-2f54cdc7fc).
        route = re.sub(r"\s+", " ", manaflow_route("verify-recovered-nightly-next"))
        self.assertNotIn("sign_owned", route)
        self.assertNotIn(SIGNER, route)
        self.assertIn("vars.CI_NIGHTLY_NEXT_BUILD_RUNNER", route)


def stub(directory: Path, name: str, body: str) -> None:
    path = directory / name
    path.write_text("#!/bin/bash\n" + body + "\n")
    path.chmod(path.stat().st_mode | stat.S_IEXEC)


class ToolInstallersWorkOnAMac(unittest.TestCase):
    def run_script(self, script: str, present: tuple[str, ...]) -> tuple[subprocess.CompletedProcess, str]:
        with tempfile.TemporaryDirectory() as temp:
            bin_dir, log = Path(temp) / "bin", Path(temp) / "calls.log"
            bin_dir.mkdir()
            for tool in ("bash", "cat", "chmod", "dirname", "mkdir", "grep", "tr", "head"):
                real = subprocess.run(["/usr/bin/which", tool], capture_output=True, text=True).stdout.strip()
                if real:
                    os.symlink(real, bin_dir / tool)
            stub(bin_dir, "uname", 'echo Darwin')
            for tool in ("sudo", "apt-get", "dpkg"):
                stub(bin_dir, tool, f'echo "{tool} $*" >> "{log}"; exit 1')
            stub(bin_dir, "brew", f'echo "brew $*" >> "{log}"\n'
                                  f'if [ "$1" = install ]; then shift; for t in "$@"; do '
                                  f'[ "$t" = fontconfig ] && t=fc-match; '
                                  f'printf "#!/bin/bash\\n" > "{bin_dir}/$t"; chmod +x "{bin_dir}/$t"; done; fi')
            for tool in present:
                stub(bin_dir, tool, "exit 0")
            result = subprocess.run(["/bin/bash", str(ROOT / script)], capture_output=True, text=True,
                                    env={"PATH": str(bin_dir), "HOME": temp}, stdin=subprocess.DEVNULL)
            return result, log.read_text() if log.exists() else ""

    def test_ensure_gh_installs_with_brew(self) -> None:
        result, calls = self.run_script("scripts/ci/nightly-steps/ensure-gh.sh", ())
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("brew install gh", calls)
        self.assertNotRegex(calls, r"sudo|apt-get")

    def test_ensure_gh_keeps_an_installed_gh(self) -> None:
        result, calls = self.run_script("scripts/ci/nightly-steps/ensure-gh.sh", ("gh",))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls, "")

    def run_pinned_gh(self, sha256: str | None, linux_deb: bool = False,
                      distro_has_gh: bool = False) -> tuple[subprocess.CompletedProcess, str, str, Path]:
        """ensure-gh.sh on a Linux x86_64 runner without gh: curl serves a local gh_<v>_linux_amd64.tar.gz.
        Returns the result, the calls log, the GITHUB_PATH file's text and the RUNNER_TEMP dir (deleted after)."""
        temp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, temp, True)
        bin_dir, log, gh_path = temp / "bin", temp / "calls.log", temp / "github_path"
        bin_dir.mkdir()
        for tool in ("bash", "cat", "chmod", "dirname", "mkdir", "grep", "tr", "head", "cut", "rm", "mv", "cp",
                     "tar", "gzip", "sha256sum", "shasum", "perl"):
            real = shutil.which(tool)
            if real:
                os.symlink(real, bin_dir / tool)
        stub(bin_dir, "uname", 'case "$1" in -m) echo x86_64 ;; *) echo Linux ;; esac')
        for tool in ("sudo", "apt-get", "dpkg", "brew"):
            stub(bin_dir, tool, f'echo "{tool} $*" >> "{log}"; exit 1')
        if linux_deb:
            # apt-get as a user: `download` drops gh_*.deb in the cwd when the lists it reads have gh (the runner's
            # own, or a private sources list); `update` succeeds only on a private lists dir, never /var/lib/apt.
            stub(bin_dir, "apt-get", f'echo "apt-get $*" >> "{log}"\n'
                                     'case "$*" in *Dir::State::Lists=/var/lib/apt*) exit 1 ;; esac\n'
                                     'case "$*" in *" update"*) case "$*" in *Dir::State::Lists=*) exit 0 ;; esac; exit 1 ;; esac\n'
                                     f'if [ {"1" if distro_has_gh else "0"} = 1 ] || [[ "$*" == *SourceList=* ]]; then '
                                     ': > gh_9.9.9_amd64.deb; exit 0; fi; exit 100')
            stub(bin_dir, "dpkg", f'echo "dpkg $*" >> "{log}"; echo amd64')
            stub(bin_dir, "dpkg-deb", f'echo "dpkg-deb $*" >> "{log}"\n'
                                      'mkdir -p "$3/usr/bin" && printf "#!/bin/bash\\necho gh version deb\\n" > "$3/usr/bin/gh"'
                                      ' && chmod +x "$3/usr/bin/gh"')
        version = re.search(r"^GH_PIN_VERSION=(\S+)", (ROOT / "scripts/ci/nightly-steps/ensure-gh.sh").read_text(), re.M)[1]
        name = f"gh_{version}_linux_amd64"
        (temp / "src" / name / "bin").mkdir(parents=True)
        stub(temp / "src" / name / "bin", "gh", 'echo "gh version test"')
        archive = temp / f"{name}.tar.gz"
        subprocess.run(["tar", "-czf", str(archive), "-C", str(temp / "src"), name], check=True)
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        stub(bin_dir, "curl", f'echo "curl $*" >> "{log}"\n'
                              f'while [ $# -gt 0 ]; do [ "$1" = -o ] && cp "{archive}" "$2"; shift; done')
        runner_temp = temp / "runner"
        runner_temp.mkdir()
        result = subprocess.run(["/bin/bash", str(ROOT / "scripts/ci/nightly-steps/ensure-gh.sh")],
                                capture_output=True, text=True,
                                env={"PATH": str(bin_dir), "HOME": str(temp), "RUNNER_TEMP": str(runner_temp),
                                     "GITHUB_PATH": str(gh_path), "GH_PIN_URL": f"https://example.invalid/{name}.tar.gz",
                                     "GH_PIN_SHA256": sha256 if sha256 is not None else digest}, stdin=subprocess.DEVNULL)
        return (result, log.read_text() if log.exists() else "",
                gh_path.read_text() if gh_path.exists() else "", runner_temp)

    def test_ensure_gh_takes_the_pinned_checksummed_release_first(self) -> None:
        result, calls, github_path, runner_temp = self.run_pinned_gh(None)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("from the pinned, sha256-checked release", result.stdout)
        self.assertIn("curl ", calls)
        self.assertNotRegex(calls, r"brew|sudo|apt-get")
        added = github_path.strip()
        self.assertTrue(added.startswith(str(runner_temp)), github_path)
        self.assertTrue(os.access(Path(added) / "gh", os.X_OK))

    def test_ensure_gh_refuses_a_release_with_the_wrong_sha256(self) -> None:
        result, calls, github_path, _ = self.run_pinned_gh("0" * 64)
        self.assertIn("not the pinned", result.stdout)
        self.assertEqual(github_path, "")
        # It falls back to the old route (apt here; every stub refuses), then fails loudly.
        self.assertIn("apt-get", calls)
        self.assertEqual(result.returncode, 1)
        self.assertIn("::error title=No GitHub CLI::", result.stdout)

    def run_linux_deb_gh(self, distro_has_gh: bool) -> tuple[subprocess.CompletedProcess, str, str]:
        """ensure-gh.sh on Linux x86_64 whose pinned download fails its sha256: the .deb route, as a user with no sudo.
        apt-get download writes a gh_*.deb (from the runner's lists when distro_has_gh, else only once a private
        sources list is passed), dpkg-deb -x unpacks a usr/bin/gh. Returns the result, the calls log, GITHUB_PATH."""
        result, calls, github_path, _ = self.run_pinned_gh("0" * 64, linux_deb=True, distro_has_gh=distro_has_gh)
        return result, calls, github_path

    def test_ensure_gh_on_linux_takes_the_distro_deb_without_sudo(self) -> None:
        result, calls, github_path = self.run_linux_deb_gh(distro_has_gh=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("unpacked without root", result.stdout)
        self.assertIn("apt-get download -q gh", calls)
        self.assertIn("dpkg-deb -x", calls)
        self.assertNotRegex(calls, r"sudo|apt-get[^\n]* update|apt-get install")
        self.assertTrue(github_path.strip().endswith("apt-gh/root/usr/bin"), github_path)

    def test_ensure_gh_on_linux_reads_cli_github_com_through_private_apt_state(self) -> None:
        result, calls, github_path = self.run_linux_deb_gh(distro_has_gh=False)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("githubcli-archive-keyring.gpg", calls)
        self.assertRegex(calls, r"apt-get -o Dir::Etc::SourceList=\S+/apt-gh/sources\.list .*Dir::State::Lists=\S+/apt-gh/lists")
        self.assertNotRegex(calls, r"sudo|/etc/apt|apt-get install")
        self.assertTrue(github_path.strip().endswith("apt-gh/root/usr/bin"), github_path)

    def test_ensure_gh_has_no_sudo(self) -> None:
        # cmux tests/test_ci_owned_linux_secret_jobs_no_sudo.py counts sudo in every script a job on an owned
        # cmux-need-secret* runner runs; that runner's user has no sudo.
        script = (ROOT / "scripts/ci/nightly-steps/ensure-gh.sh").read_text()
        code = [line for line in script.splitlines() if not line.lstrip().startswith("#")]
        self.assertEqual([line for line in code if re.search(r"(?<![\w./-])sudo(?![\w-])", line)], [])

    def test_ensure_gh_pins_every_runner_platform(self) -> None:
        script = (ROOT / "scripts/ci/nightly-steps/ensure-gh.sh").read_text()
        for platform in ("Darwin/arm64", "Darwin/x86_64", "Linux/x86_64", "Linux/aarch64"):
            self.assertRegex(script, re.escape(platform) + r"[^\n]*sum=[0-9a-f]{64}")

    def test_reel_ffmpeg_installs_with_brew(self) -> None:
        result, calls = self.run_script("scripts/ci/nightly-steps/reel-install-ffmpeg.sh", ())
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("brew install", calls)
        self.assertIn("ffmpeg", calls)
        self.assertNotRegex(calls, r"sudo|apt-get")

    def test_reel_ffmpeg_keeps_installed_tools(self) -> None:
        result, calls = self.run_script("scripts/ci/nightly-steps/reel-install-ffmpeg.sh", ("ffmpeg", "fc-match"))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls, "")


if __name__ == "__main__":
    unittest.main()
