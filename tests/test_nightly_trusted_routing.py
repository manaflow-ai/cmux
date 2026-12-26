#!/usr/bin/env python3
"""Execute nightly runner selectors for pooled native work and Linux control work.

Nightlies never run on Blacksmith (Lawrence, 2026-10-30). Every nightly.yml route ends on our own runners:
a job holding a signing or publication secret on the owned one-job JIT VM label cmux-need-secret-nightly on every
attempt (the ephemeral runner the signing-secret rules allow; GitHub-hosted Ubuntu starts nothing in manaflow-ai, so
only a fork's branch names it), the light placed controls and decide on our own runners, the early native jobs on the owned nightly
slot, build-nightly-app and every other job on the nightly-only Mac pool.
"""
import concurrent.futures
import contextlib
import copy
import io
import json
import multiprocessing
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
from nightly_workflow_text import expand as nightly_expand  # noqa: E402  (moved step scripts back inline)
import workflow_jobs  # noqa: E402
from workflow_jobs import environment_spec  # noqa: E402

# #78289: most nightly.yml jobs read CI_INFRA_READ_TOKEN to fetch cmux-infra's scripts/ci at its ci-stable ref. It is a
# read-only token for that one private repo, not a routing credential: the secret test below does not count it, so
# the jobs that hold nothing else stay light jobs and controls.
READ_ONLY_SECRETS = frozenset({'CI_INFRA_READ_TOKEN', 'CI_INFRA_DEPLOY_KEY'})


def secret_names(job):
    """workflow_jobs.secret_names without the read-only secrets."""
    return workflow_jobs.secret_names(job) - READ_ONLY_SECRETS


def holds_secret(job):
    return bool(secret_names(job)) or environment_spec(job) is not None

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)

sys.path.insert(0, str(Path(__file__).parent))
try:  # the readers' new home once the cmux-infra pin carries it; the retired guard's file until then
    from fork_runner_routing import parse_expression  # noqa: E402
except ModuleNotFoundError:
    from test_ci_fork_runner_routing import parse_expression  # noqa: E402
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import gh_expressions  # noqa: E402  (finds each ${{ }}: a regex cuts at a }} in a string)
from test_nightly_next_signer_admission import MemoryStore, admission  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW_FILE = Path(os.environ.get('NIGHTLY_WORKFLOW_FILE', ROOT / '.github/workflows/nightly.yml'))
DOC = workflow_jobs.document(nightly_expand(WORKFLOW_FILE.read_text()))
# The nightly signer jobs: the JIT nightly label on every attempt (a fork: hosted Ubuntu), never Blacksmith.
SIGNER_JOBS = ('signer-build', 'signer-app', 'signer-dmg')
# They and the cmux NIGHTLY-identity copy's release-signer jobs (all on the signer route itself)
# have their own routes, outside the 16/32 rule.
SIGNER_ROUTE_JOBS = SIGNER_JOBS + ('legacy-signer-app', 'legacy-signer-dmg')
TAIL_CONTROL_JOBS = (
    'visual-gate-nightly-verdict', 'report-visual-gate-nightly',
    'report-nightly-failure', 'report-nightly-shelf-red',
)
# Our runners' fallback labels (nightly.yml): the nightly-only Mac pool (vars.CI_NIGHTLY_ONLY_RUNNER), the
# owned nightly slot (vars.CI_NIGHTLY_NEXT_BUILD_RUNNER) and, for a fork only, GitHub-hosted Ubuntu.
NIGHTLY_ONLY = 'mac-nightly-only'
# RFD 0185 phase 2 (#61222, Leo 2026-11-27: "unify labels to simplify things"): the slot's unified label.
NIGHTLY_SLOT = 'mac-nightly'
# The signer's label: only a trusted-only mini that runs no pull request job carries it, and the secret-bearing
# jobs end on it as a literal, never on a label nightly builds or PR side lanes share.
SIGNING_SLOT = 'mac-trusted-signing'
HOSTED = 'ubuntu-24.04'
OUR_LABELS = {NIGHTLY_ONLY, NIGHTLY_SLOT, SIGNING_SLOT, HOSTED}
# The light jobs that hold no routing key run on our Linux pool under the NIGHTLY's own label: a runner started for a
# NIGHTLY job on plain cmux-linux was taken by the bulk backlog (tests/test_ci_nightly_jobs_own_label.py).
CMUX_LINUX = 'cmux-need-secret-nightly'
# The webview checks hold no secret and take the label only the NIGHTLY's own jobs name, so a runner minted for them
# is never handed a cmux-tui tree job queued on cmux-need-secret-nightly (test_nightly_owned_minis_only.OWN_LABEL_JOBS).
OWN_LABEL = 'cmux-linux-nightly'
OWN_LABEL_JOBS = ('check-nightly-webviews', 'early-nightly-webviews', 'nightly-next-one-presign')
CMUX_LINUX_JOBS = ('prepare-nightly-variant-primary', 'prepare-nightly-variant', 'await-nightly-tree-marker',
                   'check-nightly-webviews',
                   'early-nightly-webviews', 'nightly-next-one-presign', 'nightly-next-hedge-verdict',
                   'place-nightly-next-hedge')
# These publication controls intentionally use the ephemeral nightly Linux label, including re-runs. They are
# separate from the secret-free light jobs above so the route policy documents their credential-bearing purpose.
# #81145: place-nightly-next-hedge polls with the CI pool tokens (POOL_TOKENS) on its one-job JIT label (need-secret-runner).
# nightly-next-deltas-publish uploads the signed deltas with the feed R2 keys on the same label, off the signer (RFD 0217).
# upload-live-code-modules and publish-live-code-variant upload the live code variant with the feed R2 keys on the same label, off the signer (RFD 0217).
JIT_LINUX_JOBS = ('retry-nightly-next', 'publish-nightly', 'place-nightly-next-hedge', 'nightly-next-deltas-publish',
                  'upload-live-code-modules', 'publish-live-code-variant')
# The secret-free advisory jobs whose one rustc outgrows a cmux-linux elastic slot's 8 GiB (acpmux's lib: 12.9 GiB,
# cmux run 47004098296) take the nightly's reserved Linux label on every attempt, which no elastic slot serves
# (docs/ci/nightly-workflow-notes.md#note-52; test_nightly_owned_minis_only.RESERVED_MEMORY_JOBS).
RESERVED_LINUX = 'cmux-need-xl'
RESERVED_MEMORY_JOBS = ('check-nightly-app-store-shelf',)
# The tail's secret jobs that take the ephemeral JIT nightly label, outside the push group, never Blacksmith
# (test_nightly_owned_minis_only.HOSTED_TAIL_JOBS has each one's reason). Every other nightly job runs on our own minis.
# publish-nightly-next-github and keep-published-dsyms are loop-run hosted jobs (test_nightly_owned_minis_only.HOSTED_LOOP_JOBS).
# The former uploads with the release App key and the latter retains dSYMs. The names keep "hosted": these jobs take an
# ephemeral VM, never a mini, though since 2026-11-21 that VM is ours, not GitHub's.
HOSTED_SECRET_JOBS = ('sentry-dsyms-nightly', 'sign-release-notes', 'publish-release-notes', 'publish-nightly-reel',
                      'publish-nightly-next-github', 'keep-published-dsyms', 'published-in', 'wake-nightly-next-tick',
                      'dispatch-published-in', 'nightly-next-variant-from-r2',
                      'admit-nightly-next-source', 'release-unadopted-nightly-next-source',
                      'admit-manual-nightly-next-source', 'release-manual-nightly-next-source',
                      # #62726: a manual note restore on the literal one-job JIT VM
                      # (test_nightly_owned_minis_only.HOSTED_RESTORE_JOBS).
                      'restore-historical-notes',
                      # #76134: test_nightly_owned_minis_only.HOSTED_TAIL_JOBS names it (the reserved label since #75351).
                      'republish-nightly-deltas')
# supersede-queued-nightly-next (#78082) holds no secret, only its job's actions: write token; it left RESERVED_LINUX
# for the nightly-only Mac pool after it sat 7 min in that label's queue (tests/test_nightly_light_jobs_not_xl.py).
# Leo, 2026-11-19 (ask-b3e8183722): "why isn't nightly getting priority then? on the linux things". These hosted
# jobs queued behind the org's busy hosted pool (publish-release-notes waited 24 min on ubuntu-24.04, run
# 44556480014), so on attempt 1 they take cmux-need-secret-nightly first: one-job GCE VMs (no service account, no
# ingress, deleted after the job) that only cmuxterm-hq gha-runners serve and no PR job may name
# (tests/test_ci_nightly_labels_reserved.py). Ephemeral like the hosted VM, so each secret stays off persistent
# runners. Leo, 2026-11-21 00:14Z: "the ci must flow": GitHub-hosted runners start nothing in manaflow-ai, so every
# attempt (re-runs too) takes the JIT label, and publish-nightly-reel with them; only a fork's branch names hosted.
JIT_LABEL = 'cmux-need-secret-nightly'
# The retired attempt-1-only arm (re-runs went back to hosted Ubuntu): no nightly route may name it now.
JIT_ARM = f"github.run_attempt == 1 && '{JIT_LABEL}' || "
JIT_ARM_JOBS = frozenset({'sentry-dsyms-nightly', 'sign-release-notes', 'publish-release-notes',
                          'publish-nightly-next-github', 'publish-nightly-reel'})


def hosted_route(name: str, attempt: object) -> str:
    """Source admission shares the publisher's reserved route. Other loop and tail jobs keep their route."""
    return CMUX_LINUX if name == 'admit-nightly-next-source' else RESERVED_LINUX


# Runner preflight left the reserved Linux label for the nightly-only Mac pool (RFD 0021 step 2: on
# cmux-need-xl the 1 GiB gate waited up to 580 s behind the band's largest xl job), so it is checked as an owned
# control like the rest; no preflight takes the hosted route now.
HOSTED_PREFLIGHT_JOBS = ()
# On our minis for nightly-next only; classic and RC take the ephemeral JIT nightly label, as their release uploads may wait out
# the rate limit for 360 min (test_nightly_owned_minis_only.NIGHTLY_NEXT_ONLY_OWNED).
NIGHTLY_NEXT_ONLY_OWNED = ('republish-nightly-deltas',)
# Every other nightly.yml job that holds a secret (holds_secret) runs on our own runners. HOSTED_SECRET_JOBS is a
# route choice, so it stays a hand list; this is the other half of it: job -> why it is not hosted. A new secret job
# must be named in one of the two (test_every_secret_job_is_hosted_or_named_owned), so none escapes the route check.
OWNED_SECRET_JOBS = {
    "place-nightly-next-hedge": "polls the hedge placement with the CI pool tokens (POOL_TOKENS) on the ephemeral nightly Linux label (#81145)",
    "retry-nightly-next": "dispatches nightly-next loop retries with CMUX_RELEASE_APP_ID/KEY on the ephemeral nightly Linux label",
    "nightly-next-deltas": "signs the prebuilt post-feed deltas on the owned signing Mac behind its own whole-Mac claim",
    "nightly-next-deltas-prebuild": "the CI pool tokens (ci-routing-agent) for its artifact reads; keyless BinaryDelta on the nightly-only Mac pool",
    "nightly-next-deltas-publish": "feed R2 keys to upload the signed deltas; the one-job secret nightly Linux label",
    'nightly-next-one': "builds, signs and publishes nightly-next in one job on cmux15's signer label (NIGHTLY_NEXT_ONE_JOB)",
    'nightly-next-hedge': "nightly-next-one's unsigned compile on the signer Mac the pick did not take (hedge_pin); "
                          "its GH_TOKEN_SPARES gh steps, no signing secret",
    'nightly-next-build': "nightly-next-prebuild's steps on the nightly-only pool, off every signer: no signing key or environment secret; "
                          "its GH_TOKEN_SPARES gh steps only",
    'nightly-next-prebuild': "nightly-next-one's compile on the signing Mac as the non-admin compile-guest user: no signing key or environment secret; "
                             "its GH_TOKEN_SPARES gh steps only",
    'sign-live-code-variant': "signs and notarizes nightly-next-one's live code variant on the same signer label",
    'upload-live-code-modules': "feed R2 keys to upload the live code module outputs; the one-job secret nightly Linux label",
    'publish-live-code-variant': "feed R2 keys to publish the notarized live code variant; the one-job secret nightly Linux label",
    'decide': 'reads the routing App key (ci-routing-agent) to place early controls; a credentialed control',
    # #80293: the failure report files and closes its issue as the cmux bot App, on the tail control route.
    'report-nightly-failure': "mints the cmux bot App token (CMUX_BOT_APP_KEY) for the nightly failure issue; no signing secret",
    'pick-nightly-build-runner': 'reads the routing App key (ci-routing-agent) to pick the build mini; a credentialed control',
    'find-nightly-next-recovery': 'reads the routing App key (ci-routing-agent) to pick the recovery signer; a credentialed control',
    'route-visual-gate-nightly': 'reads the routing App key (ci-routing-agent) to pick the visual gate mini; a credentialed control',
    'pick-nightly-next-signer': 'reads the glaeda-route App key for a read-only token to pick the signer Mac; a credentialed control',
    'shadow-release-publisher': "the nightly-next R2 keys under release-next, on cmux-linux, owner-only on nightly-next "
                                "(#75046): writes only R2's nightly-next/shadow/ prefix, which no app reads "
                                "(test_ci_fork_runner_routing.RELEASE_JOBS_FORK_GATED)",
    'await-release-surface-ack': "retired (if: false); its environment is the release-surface ack, on the nightly-only pool",
    'promote-nightly-next': 'a main dispatch the signer refuses; ends on the nightly slot (test_no_signing_job_reads_an_owned_runner_variable)',
    'promote-nightly-next-acked': "retired (if: false) twin of promote-nightly-next, same route",
    'refresh-compilation-caches': "the call into nightly-compilation-cache.yml (cache-writer R2 keys, attestations); "
                                  "its runs-on input is the nightly-only Mac pool",
    'resolve-nightly-ghostty-cli-helper': "reads NIGHTLY_HELPER_LOOKUP_TOKEN (#60803) in ci-routing-agent; decide's "
                                          "nightly-only route, so the token never reaches cmux-linux",
    'resolve-nightly-cmux-tui-client': "the CI pool tokens as GH_TOKEN_SPARES (c-bedbdb1917) in ci-routing-agent; "
                                       "attempt 1 the reserved nightly label, a rerun decide's nightly-only route",
    'published-build': "the CI pool tokens as GH_TOKEN_SPARES (c-bedbdb1917) in ci-routing-agent; attempt 1 the "
                       "reserved nightly label, a rerun decide's nightly-only route",
    'build-nightly-deltas': "the CI pool tokens (ci-routing-agent) for its artifact reads; the nightly-only Mac pool",
    'visual-gate-nightly': "ci-cache-writer on main only, for the GhosttyKit R2 read; route-visual-gate-nightly's "
                           "pick, an owned visual-gate mini",
    'build-nightly-app': 'cache, CEF and Sentry credentials for the build itself; the nightly-only Mac pool',
    'build-sign-notarize-nightly': "signing keys; the signer's label alone (test_nightly_sign_runner.py SECRET_JOBS)",
    'recover-nightly-next-notarization': "signing keys; the signer's label alone (test_nightly_sign_runner.py SECRET_JOBS)",
    'generate-nightly-deltas': "Sparkle keys; the signer's label alone (test_nightly_sign_runner.py SECRET_JOBS)",
    'publish-nightly': "release and feed credentials in the push run; the ephemeral nightly Linux label",
    'nightly-next-pkg': "the .pkg's Installer identity (RFD 0134 cut 2, #54859); the signer's label, after publish",
    'shadow-release-publisher': "the nightly-next R2 keys for the shadow feed (RFD 0217 part 6, #75046); nightly-next "
                                "only, on the NIGHTLY's own Linux label cmux-need-secret-nightly",
}
# Parser anchors: a regression in holds_secret that empties the derived sets would empty the checks with them.
SECRET_ANCHORS = {'decide', 'build-sign-notarize-nightly', 'publish-nightly', 'publish-nightly-next-github'}
CONTROL_ANCHORS = {'decide', 'route-visual-gate-nightly', 'attest-nightly-remote-daemon'}


def runs_on_text(job, name=''):
    """A job's runs-on as written, one line per matrix cell (workflow_jobs.runs_on_cells; '' when it has none). A
    matrix runner nothing resolves fails the caller: it is never read as the raw string."""
    cells = audited_cells(job, name)
    if cells is None:
        raise AssertionError(f'{name or job}: runs-on has a matrix value nothing resolves')
    return '\n'.join(cells)


def audited_cells(job, name=''):
    """workflow_jobs.runs_on_cells, or, for a job whose matrix workflow_jobs.audited_matrix names (nightly.yml's
    macos-matrix-vm legs: runner-preflight routes each, tests/test_nightly_runner_preflight.py checks it), its runs-on
    as written, so every check still reads that text; None for any other matrix nothing resolves."""
    cells = workflow_jobs.runs_on_cells(job)
    if cells is None and name and workflow_jobs.audited_matrix('nightly.yml', name):
        return [str(job.get('runs-on'))]
    return cells


def holds_credential(job):
    """A secret, or a token that can write: id-token, attestations, pull requests, issues, actions or contents."""
    permissions = job.get('permissions')
    writes = permissions == 'write-all' or (
        isinstance(permissions, dict) and any(value == 'write' for value in permissions.values()))
    return holds_secret(job) or writes


def secret_jobs(doc):
    return {name for name, job in workflow_jobs.jobs(doc).items() if holds_secret(job)}


def unclassified_secret_jobs(doc):
    """Secret jobs neither HOSTED_SECRET_JOBS nor OWNED_SECRET_JOBS names."""
    return secret_jobs(doc) - set(HOSTED_SECRET_JOBS) - set(OWNED_SECRET_JOBS)


def linux_routes(doc):
    """(job, its body, one matrix cell's runs-on) for each cell whose route can name Ubuntu and no macOS label
    (workflow_jobs.runs_on_cells). A job whose matrix runner nothing resolves fails here: it may be either."""
    for name, job in workflow_jobs.jobs(doc).items():
        cells = audited_cells(job, name)
        if cells is None:
            raise AssertionError(f'{name}: runs-on has a matrix value nothing resolves')
        for cell in cells:
            if 'ubuntu' in cell and 'macos' not in cell:
                yield name, job, cell


def credentialed_control_jobs(doc):
    """Every Linux control that holds a credential, outside the hosted secret jobs and the signer route (whose
    jobs end on the signer's label, test_nightly_sign_runner.py and the publish tests): derived, not kept by hand."""
    found = set()
    for name, job in workflow_jobs.jobs(doc).items():
        # Every matrix cell's runs-on (workflow_jobs.runs_on_cells): `${{ matrix.runner }}` is the labels the
        # matrix gives it, and a runner nothing resolves counts as a control, so control_route_failures names it.
        cells = workflow_jobs.runs_on_cells(job)
        if cells is not None:
            cells = [cell for cell in cells if 'ubuntu' in cell and 'macos' not in cell]
            if not cells or all(cell.rstrip().endswith(f"|| '{SIGNING_SLOT}' }}}}") for cell in cells):
                continue
        # The hosted preflight's one credential is its own GITHUB_TOKEN's issues: write, for the failure notice
        # (test_nightly_owned_minis_only pins it to that and no secret); it stays on hosted Ubuntu by design.
        if name in HOSTED_SECRET_JOBS or name in HOSTED_PREFLIGHT_JOBS:
            continue
        if holds_credential(job):
            found.add(name)
    return found

DEFAULT_POOL_MEMBERS = {
    'linux_2': 'blacksmith-2vcpu-ubuntu-2404',
    'linux_4': 'blacksmith-4vcpu-ubuntu-2404',
    'linux_8': 'blacksmith-8vcpu-ubuntu-2404',
    'linux_16': 'blacksmith-16vcpu-ubuntu-2404',
    'linux_32': 'blacksmith-32vcpu-ubuntu-2404',
    'macos_15': 'blacksmith-6vcpu-macos-15',
    'macos_26': 'blacksmith-6vcpu-macos-26',
    'macos_26_large': 'blacksmith-12vcpu-macos-26',
}


def evaluate(node, context):
    kind = node[0]
    if kind in ('and', 'or'):
        value = None
        for child in node[1]:
            value = evaluate(child, context)
            if bool(value) == (kind == 'or'):
                return value
        return value
    if kind == 'literal':
        value = node[1]
        if value.startswith("'"):
            return value[1:-1].replace("''", "'")
        return {'true': True, 'false': False, 'null': None}.get(value, value)
    if kind == 'ref':
        return context.get(node[1], '')
    if kind == 'pool':
        # Resolve the same declared pool members as runs_on_labels.py. A test
        # may provide RUNNER_POOLS JSON to exercise a reconciled member; when
        # it does not, use the declaration's first member as the stable
        # fixture value.
        configured = context.get('vars.RUNNER_POOLS', '')
        try:
            pools = json.loads(configured) if configured else {}
        except (TypeError, json.JSONDecodeError):
            pools = {}
        if isinstance(pools, dict) and isinstance(pools.get(node[1]), str):
            return pools[node[1]]
        declaration = json.loads((ROOT / '.github/runners.json').read_text())
        members = declaration.get('pools', {}).get(node[1], {}).get('members', [])
        return members[0] if members else ''
    if kind == 'cmp':
        left, right = (str(evaluate(arg, context)).lower() for arg in node[2:])
        if node[1] in ('>', '<', '>=', '<='):
            left, right = float(left or 0), float(right or 0)
            return {'>': left > right, '<': left < right, '>=': left >= right, '<=': left <= right}[node[1]]
        return (left == right) == (node[1] == '==')
    if kind == 'not':
        return not evaluate(node[1], context)
    if kind == 'call':
        args = [evaluate(arg, context) for arg in node[2]]
        if node[1].lower() == 'startswith':
            return str(args[0]).lower().startswith(str(args[1]).lower())
        if node[1].lower() == 'endswith':
            return str(args[0]).lower().endswith(str(args[1]).lower())
        if node[1].lower() == 'format':
            return args[0].format(*args[1:])
        if node[1].lower() == 'fromjson':
            try:
                return json.loads(args[0])
            except (TypeError, json.JSONDecodeError):
                return {}
        if node[1].lower() == 'contains':
            return str(args[1]).lower() in str(args[0]).lower()
        # Status functions read the run's state from the context (`job.status`: success, failure or cancelled).
        if node[1].lower() == 'cancelled':
            return context.get('job.status', 'success') == 'cancelled'
        if node[1].lower() == 'success':
            return context.get('job.status', 'success') == 'success'
        if node[1].lower() == 'failure':
            return context.get('job.status', 'success') == 'failure'
        if node[1].lower() == 'always':
            return True
    if kind == 'prop':
        value = evaluate(node[1], context)
        return value.get(node[2], DEFAULT_POOL_MEMBERS.get(node[2], '')) if isinstance(value, dict) else DEFAULT_POOL_MEMBERS.get(node[2], '')
    raise ValueError(node)


def select(field='runs-on', **changes):
    context = {
        'github.repository_owner': 'manaflow-ai', 'github.repository': 'manaflow-ai/cmux', 'github.event_name': 'push',
        'github.ref': 'refs/heads/nightly-next', 'github.run_attempt': 1,
        # The picker ran on this attempt; a re-run of failed jobs keeps an older value.
        'needs.pick-nightly-build-runner.outputs.attempt': '1',
        'vars.CI_PR_POOL_OWNED': '1',
        'vars.CI_SIDE_LANE_RUNNER': 'glaeda-side-std-xcode-26.6',
        'vars.CI_SEED_TRUSTED_POOL': 'glaeda-trusted-std-xcode-26.6',
        'vars.MACOS_RUNNER_26': 'blacksmith-12vcpu-macos-26',
        'vars.LINUX_RUNNER': 'blacksmith-16vcpu-ubuntu-2404',
    }
    context.update(changes)
    source = DOC['jobs']['build-nightly-app'][field].removeprefix('${{').removesuffix('}}')
    return evaluate(parse_expression(source), context)


def tail_control_route(job, name):
    # The issue closer became a reusable workflow. Audit both the caller's
    # placement input and the callee's consumption of that exact input.
    if name == 'close-nightly-failure-issue':
        assert job['uses'] == './.github/workflows/nightly-close-failure-issue.yml'
        callee = workflow_jobs.document((ROOT / '.github/workflows/nightly-close-failure-issue.yml').read_text())
        assert callee['jobs'][name]['runs-on'] == '${{ inputs.runner_label }}'
        return job['with']['runner_label']
    return runs_on_text(job, name)


class EarlyWebviewProof(unittest.TestCase):
    def setUp(self):
        import runpy
        self.proof = runpy.run_path(str(ROOT / ".github/scripts/nightly/early-webview-proof.py"))
        self.sha = "a" * 40
        self.env = dict(GITHUB_REPOSITORY="manaflow-ai/cmux", GITHUB_EVENT_NAME="push",
                        GITHUB_REF="refs/heads/nightly-next", GITHUB_RUN_ATTEMPT="1", GITHUB_RUN_ID="123",
                        GITHUB_SHA=self.sha, GITHUB_WORKFLOW_SHA=self.sha, CHECK_SHA=self.sha)
        self.early = DOC["jobs"]["early-nightly-webviews"]
        self.presign = DOC["jobs"]["nightly-next-one-presign"]
        self.steps = {s.get("id"): s for s in self.early["steps"]}
        self.job = dict(name=self.early["name"], head_sha=self.sha, run_id=123, run_attempt=1,
                        status="completed", conclusion="success", steps=[
                            dict(name=self.steps[key]["name"], status="completed", conclusion="success")
                            for key in ("checks", "clean-proof")])

    def test_same_attempt_only_after_success(self):
        accepts = self.proof["accepts"]
        self.assertTrue(accepts([self.job], 123, self.sha))
        for field, value in (("head_sha", "b" * 40), ("run_id", 124), ("run_attempt", 2),
                             ("status", "in_progress"), ("conclusion", "cancelled"),
                             ("conclusion", "failure"), ("steps", [])):
            self.assertFalse(accepts([{**self.job, field: value}], 123, self.sha), field)
        for i in range(2):
            job = copy.deepcopy(self.job)
            job["steps"][i]["conclusion"] = "skipped"
            self.assertFalse(accepts([job], 123, self.sha))
        for jobs in ([], [self.job, self.job], [None], [{}]):
            self.assertFalse(accepts(jobs, 123, self.sha))

    def test_only_the_push_source_and_clean_report_qualify(self):
        eligible = self.proof["eligible"]
        self.assertTrue(eligible(self.env))
        for field in self.env:
            self.assertFalse(eligible({**self.env, field: ""}), field)
        for field, value in (("CHECK_SHA", "b" * 40), ("GITHUB_WORKFLOW_SHA", "b" * 40),
                             ("GITHUB_EVENT_NAME", "workflow_dispatch"), ("GITHUB_RUN_ATTEMPT", "2")):
            self.assertFalse(eligible({**self.env, field: value}))
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "lint.json"
            clean = self.proof["clean"]
            self.assertFalse(clean(path))
            for bad in ("{", "{}", "null", '{"failed":[{"check":"lint"}]}', '{"failed":[],"other":1}',
                        '{"failed":[{"check":"lint"}],"failed":[]}'):
                path.write_text(bad)
                self.assertFalse(clean(path))
            path.write_text(json.dumps({"failed": []}, indent=2) + "\n")
            self.assertTrue(clean(path))

    def test_tool_mismatch_and_incomplete_pages_fall_back(self):
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(subprocess, "check_output") as read:
            env = dict(self.env, RUNNER_TEMP=tmp)
            report = Path(tmp) / "webview-lint.json"
            node = "v" + (ROOT / ".node-version").read_text().strip()
            check = self.proof["check"]
            with mock.patch.object(sys, "platform", "linux"), mock.patch.object(os, "uname") as uname:
                uname.return_value.machine = "x86_64"
                read.side_effect = [self.sha, node, "1.0.0"]
                self.assertFalse(check("reuse", env))
                self.assertEqual(read.call_count, 3)
                for total in (2, 1):
                    read.reset_mock()
                    page = json.dumps({"total_count": total, "jobs": [self.job]})
                    read.side_effect = [self.sha, node, "1.4.4", "", page]
                    self.assertEqual(check("reuse", env), total == 1)
                    self.assertEqual(report.exists(), total == 1)
                    self.assertEqual(read.call_count, 5)
                    self.assertIn("/runs/123/attempts/1/jobs?", read.call_args.args[0][-1])
            self.assertEqual(report.read_text(), json.dumps({"failed": []}, indent=2) + "\n")

    def test_reuse_preserves_the_original_check_and_report(self):
        self.assertNotIn("early-nightly-webviews", self.presign["needs"])
        self.assertEqual(self.presign["permissions"], {"contents": "read"})
        self.assertIn("steps.checks.outcome == 'success'", self.steps["verify-clean"]["if"])
        self.assertIn("steps.verify-clean.outcome == 'success'", self.steps["clean-proof"]["if"])
        self.assertEqual(self.steps["verify-clean"]["env"]["CHECK_SHA"], "${{ needs.decide.outputs.head_sha }}")
        step = next(s for s in self.presign["steps"] if s.get("id") == "webview-checks")
        self.assertEqual(step["env"]["CHECK_SHA"], "${{ needs.resolve-nightly-cmux-tui-client.outputs.build_sha }}")
        self.assertIn(self.steps["checks"]["run"], step["run"])
        self.assertIn("early-webview-proof.py reuse", step["run"])
        self.assertEqual(self.presign["outputs"]["webview_check"], "${{ steps.webview-checks.outcome }}")


class NightlyTrustedRouting(unittest.TestCase):
    def test_tail_controls_ignore_stale_prebuild_placement(self):
        prefix = 'needs.pick-nightly-build-runner.outputs.'
        for name in TAIL_CONTROL_JOBS:
            source = tail_control_route(DOC['jobs'][name], name).removeprefix('${{').removesuffix('}}')
            expr = parse_expression(source)
            for helper in ('', 'glaeda-side-std-xcode-26.6', 'glaeda-trusted-next-nightly',
                           'blacksmith-6vcpu-macos-26'):
                for attempt in (1, 2, 3):
                    for overflow in ('', 'blacksmith-16vcpu-ubuntu-2404'):
                        context = {
                            'github.repository_owner': 'manaflow-ai', 'github.run_attempt': attempt,
                            prefix + 'attempt': str(attempt), prefix + 'helper': helper,
                            prefix + 'owned': helper, prefix + 'dedicated': 'glaeda-trusted-next-nightly',
                            'vars.LINUX_RUNNER': overflow,
                        }
                        # Every attempt takes the nightly-only pool, never hosted Ubuntu or Blacksmith, whatever
                        # LINUX_RUNNER holds: nightlies run only on our own minis (Lawrence, 2026-10-30).
                        expected = NIGHTLY_ONLY
                        with self.subTest(job=name, helper=helper, attempt=attempt, overflow=overflow):
                            self.assertEqual(evaluate(expr, context), expected)
                            self.assertEqual(evaluate(expr, {**context, 'github.repository_owner': 'fork'}),
                                             'ubuntu-24.04')

    def test_tail_controls_prefer_only_the_activated_nightly_mini(self):
        dedicated = NIGHTLY_ONLY
        for name in TAIL_CONTROL_JOBS:
            job = DOC['jobs'][name]
            self.assertIn('decide', job['needs'])
            expr = parse_expression(tail_control_route(job, name).removeprefix('${{').removesuffix('}}'))
            for owner, repository in (('manaflow-ai', 'manaflow-ai/cmux'),
                                      ('manaflow-ai', 'manaflow-ai/other'), ('fork', 'fork/cmux')):
                for track in ('nightly-next', 'nightly', ''):
                    for attempt in (1, 2, 3):
                        for activation in (dedicated, '', 'glaeda-trusted-next-nightly',
                                           'glaeda-runner-unserved', 'macos-26', 'ubuntu-24.04'):
                            for overflow in ('', 'blacksmith-16vcpu-ubuntu-2404'):
                                context = {
                                    'github.repository_owner': owner, 'github.repository': repository,
                                    'github.run_attempt': attempt,
                                    'needs.decide.outputs.track': track,
                                    'vars.CI_NIGHTLY_ONLY_RUNNER': activation,
                                    'vars.LINUX_RUNNER': overflow,
                                }
                                # A re-run takes the nightly-only pool variable, else its literal, never
                                # Blacksmith; runner_label_policy.py keeps the variable at '' or the label
                                # (test_nightly_dedicated_mini.py test_reservation_variable_rejects_unknown_or_hosted_labels).
                                expected = ('ubuntu-24.04' if owner != 'manaflow-ai'
                                            else activation or NIGHTLY_ONLY)
                                if repository == 'manaflow-ai/cmux' and track == 'nightly-next' and attempt == 1 and activation == dedicated:
                                    expected = dedicated
                                with self.subTest(job=name, **context):
                                    self.assertEqual(evaluate(expr, context), expected)

    def test_next_push_selects_the_picked_idle_owned_mac(self):
        picked = {'needs.pick-nightly-build-runner.outputs.owned': 'glaeda-side-std-xcode-26.6',
                  'needs.pick-nightly-build-runner.outputs.blacksmith': 'blacksmith-6vcpu-macos-26'}
        self.assertEqual(select(**picked), 'glaeda-side-std-xcode-26.6')
        # No idle owned runner now: the plain nightly-only pool, never the picker's Blacksmith label, and
        # never the warm builder label, which only its idle pick names (test_ci_runs_on_fallback.py).
        self.assertEqual(select(**{**picked, 'needs.pick-nightly-build-runner.outputs.owned': ''}), NIGHTLY_ONLY)
        self.assertEqual(select(**{**picked, 'needs.pick-nightly-build-runner.outputs.owned': '',
                                   'vars.CI_NIGHTLY_ONLY_BUILDER_RUNNER': 'mac-nightly-only-builder'}),
                         NIGHTLY_ONLY)

    def test_main_keeps_its_worker_and_writer_environment(self):
        changes = {'github.ref': 'refs/heads/main'}
        self.assertEqual(select(**changes), 'glaeda-trusted-std-xcode-26.6')
        self.assertEqual(select('environment', **changes), 'ci-cache-writer')
        # nightly-next enters artifacts for the App Store signing key (CMUX_STORE_SIGNING_KEY); any other ref none.
        self.assertEqual(select('environment'), 'artifacts')
        self.assertEqual(select('environment', **{'github.ref': 'refs/heads/feat-cmux-next'}), '')

    def test_next_build_never_waits_on_one_label_with_no_fallback(self):
        # Row 3 of the 2026-10-27 nightly path audit: the build read vars.CI_NIGHTLY_NEXT_BUILD_RUNNER
        # alone for every attempt, so two runs died at "Set up runner" and a rescue re-run went back
        # to the label that had refused it. The variable now only feeds the picker (OWNED_LABELS), and a
        # re-run of failed jobs (attempt 2, the rescue's), which keeps attempt 1's pick, takes the nightly-only
        # builder pool (many minis, never one label), never Blacksmith. A re-run that picks again reads its own pick.
        picked = {'needs.pick-nightly-build-runner.outputs.owned': 'glaeda-side-std-xcode-26.6',
                  'needs.pick-nightly-build-runner.outputs.blacksmith': 'blacksmith-6vcpu-macos-26',
                  'vars.CI_NIGHTLY_NEXT_BUILD_RUNNER': 'glaeda-dev-std-xcode-26.6'}
        self.assertEqual(select(**{**picked, 'github.run_attempt': 2}), NIGHTLY_ONLY)
        self.assertEqual(select(**{**picked, 'github.run_attempt': 3}), NIGHTLY_ONLY)
        self.assertEqual(select(**{**picked, 'github.run_attempt': 2,
                                   'needs.pick-nightly-build-runner.outputs.attempt': '2'}),
                         'glaeda-side-std-xcode-26.6')
        self.assertEqual(select(**{**picked, 'github.event_name': 'workflow_dispatch'}), 'glaeda-side-std-xcode-26.6')
        # A failed pick (empty outputs) takes the plain nightly-only pool, never an unvalidated variable.
        for variable in ('macos-26', 'macos-15', 'glaeda-side-std-xcode-26.6', 'blacksmith-12vcpu-macos-26', ''):
            for attempt in (1, 2):
                with self.subTest(variable=variable, attempt=attempt):
                    self.assertEqual(select(**{'vars.CI_NIGHTLY_NEXT_BUILD_RUNNER': 'glaeda-dev-std-xcode-26.6',
                                               'vars.MACOS_RUNNER_26': variable, 'github.run_attempt': attempt}),
                                     NIGHTLY_ONLY)
        # An unsigned resume reads its pick like a build: restore work never leaves our runners.
        self.assertEqual(select(**{**picked, 'inputs.nightly_next_unsigned_run': '123'}), 'glaeda-side-std-xcode-26.6')
        self.assertEqual(select(**{**picked, 'github.repository_owner': 'someone'}), 'macos-26')

    def test_decide_uses_only_read_permissions_for_metadata_and_placement(self):
        job = DOC['jobs']['decide']
        self.assertEqual(job['permissions'], {'actions': 'read', 'checks': 'read', 'contents': 'read'})
        script = next(step['with']['script'] for step in job['steps'] if step.get('id') == 'decide')
        self.assertNotRegex(script, r"github\.rest\.[A-Za-z]+\.(?:create|update|delete|upload)")
        self.assertNotIn('core.exportVariable', script)

    def test_decide_bootstraps_on_owned_runners_without_phantom_fleet(self):
        route = runs_on_text(DOC['jobs']['decide'], 'decide').removeprefix('${{').removesuffix('}}')
        for attempt in (1, 2, 3):
            for configured in ('', 'unregistered-fleet', 'blacksmith-16vcpu-ubuntu-2404'):
                context = {'github.repository_owner': 'manaflow-ai', 'github.run_attempt': attempt,
                           'vars.CI_CONTROL_RUNNER': 'unregistered-fleet',
                           'vars.CI_NIGHTLY_NEXT_BUILD_RUNNER': 'unregistered-mini',
                           'vars.LINUX_RUNNER': configured}
                self.assertEqual(evaluate(parse_expression(route), context), NIGHTLY_ONLY)
                self.assertEqual(evaluate(parse_expression(route), {**context, 'github.ref': 'refs/heads/nightly-next'}),
                                 NIGHTLY_ONLY)
                self.assertEqual(evaluate(parse_expression(route), {**context, 'github.repository_owner': 'fork'}),
                                 'ubuntu-24.04')
        self.assertEqual(workflow_jobs.resolve(DOC['jobs']['decide']).environment,
                         {"name": "ci-routing-agent", "deployment": False})

    def test_no_signing_job_reads_an_owned_runner_variable(self):
        # main's "CI repository variables" check (scripts/ci/signing_runner_variables.py on main) reads this
        # branch's workflows and holds every variable a signing job's runs-on reads to blacksmith-*/ubuntu-*.
        # These variables name owned Macs, so a signing job that reads one turns that check red on main
        # (#26450: promote-nightly-next fell back to vars.CI_NIGHTLY_NEXT_BUILD_RUNNER). Such a job ends on
        # the owned label as a literal instead. Signing job: main's rule, a signing secret or a release environment.
        signing_secret = re.compile(
            r"secrets(\.|\[\s*(format\(\s*)?\\?['\"])(APPLE_|ASC_API_|IOS_|SPARKLE_|NIGHTLY_SPARKLE_|CMUX_RELEASE_APP_"
            r"|CONTENT_SIGNING_)", re.IGNORECASE)
        release_environment = re.compile(
            r"\b(release|release-next|content-signing|nightly-next-promote|release-surface-ack)\b")
        owned = re.compile(r"vars(?:\.|\[\s*['\"])(CI_NIGHTLY_NEXT_BUILD_RUNNER|CI_SIDE_LANE_RUNNER)\b", re.IGNORECASE)
        found = []
        for path in sorted((ROOT / '.github/workflows').glob('*.y*ml')):
            for name, job in workflow_jobs.jobs(workflow_jobs.document(path)).items():
                # The job and the env its steps start from (the workflow's, then its own); every environment name
                # it can take, casefolded, and one nothing resolves counts as a release environment.
                resolved = workflow_jobs.resolve(job, name, path.name)
                signing = (signing_secret.search(json.dumps([job, resolved.env], default=str))
                           or resolved.environments_unresolved
                           or any(release_environment.search(env) for env in resolved.environments))
                if not signing:
                    continue
                if resolved.runs_on_cells is None:
                    if resolved.matrix_audit is None:
                        found.append(f'{path.name}:{name}: runs-on has a matrix value nothing resolves')
                    continue
                if owned.search('\n'.join(resolved.runs_on_cells)):
                    found.append(f'{path.name}:{name}')
        self.assertEqual(found, [])

    def test_only_the_nightly_routes_read_the_next_build_runner(self):
        readers = sorted(path.name for path in (ROOT / '.github/workflows').glob('*.y*ml')
                         if 'vars.CI_NIGHTLY_NEXT_BUILD_RUNNER' in path.read_text()
                         and 'CMUX_CI_RUNNER_VARIABLES' not in path.read_text())
        self.assertEqual(readers, ['nightly.yml'])
        uses = sorted(name for name, job in DOC['jobs'].items() if 'CI_NIGHTLY_NEXT_BUILD_RUNNER' in runs_on_text(job, name))
        # The owned-only Mac signing and verify jobs end on the owned nightly slot, then the side lane, then
        # the std pool (test_nightly_sign_runner.py OWNED_ONLY_JOBS); the early native jobs
        # (build-nightly-inputs, the Ghostty helper) fall back to the nightly slot.
        # The secret-bearing jobs and their pickers end on the signer's label instead (SIGNING_SLOT);
        # promote-nightly-next keeps its earlier route (a main dispatch, which the signer refuses) but ends on the
        # nightly slot's label as a literal, and its retired (if: false) acked twin shares it
        # (test_no_signing_job_reads_an_owned_runner_variable).
        self.assertEqual(uses, ['build-nightly-ghostty-cli-helper', 'build-nightly-inputs', 'verify-final-dmg-nightly',
                                'verify-recovered-nightly-next', 'verify-signed-nightly'])
        steps = sorted(name for name, job in DOC['jobs'].items() if 'CI_NIGHTLY_NEXT_BUILD_RUNNER' in str(job.get('steps', '')))
        # Only the build's pick offers these labels; the recovery's (find-nightly-next-recovery) offers only the
        # signing label.
        self.assertEqual(steps, ['pick-nightly-build-runner'])
        # Their OWNED_LABELS is the signer's label as a literal: no variable chooses it.
        signing = sorted(name for name, job in DOC['jobs'].items()
                         if any((step.get('env') or {}).get('OWNED_LABELS') == SIGNING_SLOT for step in job.get('steps', [])))
        self.assertEqual(signing, ['find-nightly-next-recovery'])
        self.assertNotIn('CI_NIGHTLY_SIGNING_POOL', str(DOC['jobs']))

    def test_ghostty_helper_takes_owned_macos_26_then_the_nightly_slot(self):
        # Leo: "bro what is the point of 15???????? WHY". The helper builds with
        # Zig 0.16.0 against the macOS 26 SDK, so it takes build-nightly-app's owned pools
        # and falls back to the owned nightly slot: never macOS 15, never a hosted Mac, never Blacksmith.
        def helper(**changes):
            return evaluate(parse_expression(
                runs_on_text(DOC['jobs']['build-nightly-ghostty-cli-helper'], 'build-nightly-ghostty-cli-helper').removeprefix('${{').removesuffix('}}')),
                {'github.repository_owner': 'manaflow-ai', 'github.repository': 'manaflow-ai/cmux',
                 'github.event_name': 'push', 'github.ref': 'refs/heads/nightly-next', 'github.run_attempt': 1,
                 'vars.CI_PR_POOL_OWNED': '1', 'vars.CI_SIDE_LANE_RUNNER': 'glaeda-side-std-xcode-26.6',
                 'vars.CI_SEED_TRUSTED_POOL': 'glaeda-trusted-std-xcode-26.6',
                 # nightly-next reads pick-nightly-build-runner's owned picks
                 # (tests/test_nightly_build_runner.py covers every combination).
                 'needs.pick-nightly-build-runner.outputs.helper': 'glaeda-side-std-xcode-26.6',
                 'needs.pick-nightly-build-runner.outputs.attempt': '1',
                 'needs.pick-nightly-build-runner.outputs.dedicated': '',
                 'needs.pick-nightly-build-runner.outputs.blacksmith': 'blacksmith-6vcpu-macos-26', **changes})
        self.assertEqual(helper(), 'glaeda-side-std-xcode-26.6')
        # A retry or rescue re-run (a re-run of failed jobs keeps attempt 1's pick) leaves a busy mini for
        # the owned nightly slot; a dispatch, or a re-run that picked again, takes its own owned pick.
        self.assertEqual(helper(**{'github.run_attempt': 2}), NIGHTLY_SLOT)
        self.assertEqual(helper(**{'github.event_name': 'workflow_dispatch'}), 'glaeda-side-std-xcode-26.6')
        self.assertEqual(helper(**{'github.run_attempt': 2, 'needs.pick-nightly-build-runner.outputs.attempt': '2'}),
                         'glaeda-side-std-xcode-26.6')
        # The dedicated builder admits only build-nightly-app: the helper never takes it.
        self.assertEqual(helper(**{'needs.pick-nightly-build-runner.outputs.helper': 'glaeda-trusted-next-nightly',
                                   'needs.pick-nightly-build-runner.outputs.dedicated': 'glaeda-trusted-next-nightly'}),
                         NIGHTLY_SLOT)
        # While the app build holds the dedicated builder, the helper takes its own idle owned pick.
        self.assertEqual(helper(**{'needs.pick-nightly-build-runner.outputs.owned': 'glaeda-trusted-next-nightly',
                                   'needs.pick-nightly-build-runner.outputs.dedicated': 'glaeda-trusted-next-nightly'}),
                         'glaeda-side-std-xcode-26.6')
        self.assertEqual(helper(**{'github.ref': 'refs/heads/main'}), 'glaeda-trusted-std-xcode-26.6')
        self.assertEqual(helper(**{'github.ref': 'refs/heads/main', 'github.event_name': 'schedule'}),
                         'glaeda-trusted-std-xcode-26.6')
        # No owned pick (busy fleet, no routing token): the owned nightly slot, never Blacksmith.
        for changes in ({'github.run_attempt': 2},
                        {'github.event_name': 'workflow_dispatch', 'needs.pick-nightly-build-runner.outputs.helper': ''},
                        {'github.ref': 'refs/heads/main', 'vars.CI_PR_POOL_OWNED': '0'},
                        {'needs.pick-nightly-build-runner.outputs.helper': ''},
                        {'github.ref': 'refs/heads/main', 'vars.CI_SEED_TRUSTED_POOL': ''},
                        {'github.ref': 'refs/heads/other'}):
            with self.subTest(changes=changes):
                self.assertEqual(helper(**changes), NIGHTLY_SLOT)
        # An unsigned resume reads the helper pick like a build.
        self.assertEqual(helper(**{'inputs.nightly_next_unsigned_run': '123'}), 'glaeda-side-std-xcode-26.6')
        # The nightly-only reservation, when enabled, comes first on attempt 1 only.
        self.assertEqual(helper(**{'vars.CI_NIGHTLY_ONLY_RUNNER': NIGHTLY_ONLY,
                                   'needs.decide.outputs.track': 'nightly-next'}), NIGHTLY_ONLY)
        self.assertEqual(helper(**{'vars.CI_NIGHTLY_ONLY_RUNNER': NIGHTLY_ONLY, 'github.run_attempt': 2,
                                   'needs.decide.outputs.track': 'nightly-next'}), NIGHTLY_SLOT)
        self.assertEqual(helper(**{'github.repository_owner': 'someone'}), 'macos-26')
        self.assertNotIn('macos-15', nightly_expand(WORKFLOW_FILE.read_text()))

    def test_next_build_and_prepare_never_name_a_hosted_mac_past_the_fork_branch(self):
        for name in ('build-nightly-app',):
            with self.subTest(job=name):
                source = runs_on_text(DOC['jobs'][name], name).replace("github.repository_owner != 'manaflow-ai' && 'macos-26'", '')
                self.assertIsNone(re.search(r"'macos-[0-9]+'", source))

    def test_missing_owned_pool_uses_the_nightly_only_builder(self):
        self.assertEqual(select(**{'vars.CI_SIDE_LANE_RUNNER': ''}), NIGHTLY_ONLY)

    def test_retries_take_the_nightly_only_builder_never_hosted_or_blacksmith(self):
        # A NEXT or main retry with no pick takes the plain nightly-only pool, never hosted, never
        # Blacksmith, whatever vars.MACOS_RUNNER_26 holds.
        self.assertEqual(select(**{'github.run_attempt': 2}), NIGHTLY_ONLY)
        self.assertEqual(select(**{'github.run_attempt': 2, 'github.ref': 'refs/heads/main'}), NIGHTLY_ONLY)

    def test_prepare_takes_the_nightly_label_then_our_linux_pool(self):
        def prepare(**changes):
            source = runs_on_text(DOC['jobs']['prepare-nightly-variant-primary'], 'prepare-nightly-variant-primary').removeprefix('${{').removesuffix('}}')
            context = {'github.repository_owner': 'manaflow-ai', 'github.repository': 'manaflow-ai/cmux',
                       'github.event_name': 'push', 'github.ref': 'refs/heads/nightly-next', 'github.run_attempt': 1,
                       'vars.CI_PR_POOL_OWNED': '1', **changes}
            return evaluate(parse_expression(source), context)
        # Attempt 1 takes the nightly's reserved label (RFD 0021), a rerun our Linux pool; never Blacksmith.
        self.assertEqual(prepare(), 'cmux-need-xl')
        self.assertEqual(prepare(**{'github.run_attempt': 2}), CMUX_LINUX)
        self.assertEqual(prepare(**{'inputs.nightly_next_unsigned_run': '123'}), 'cmux-need-xl')
        self.assertEqual(prepare(**{'github.event_name': 'pull_request'}), CMUX_LINUX)
        self.assertEqual(prepare(**{'github.repository_owner': 'someone'}), 'ubuntu-24.04')

    def test_prepare_fallback_follows_the_primary_then_retries_on_our_linux_pool(self):
        # After a primary success the fallback is a no-op on the primary's label; a retry after a failed
        # primary takes our Linux pool (many runners, never one host), never Blacksmith.
        def label(job, runner, primary_result=''):
            source = runs_on_text(DOC['jobs'][job], job).removeprefix('${{').removesuffix('}}')
            context = {'github.repository_owner': 'manaflow-ai', 'vars.LINUX_RUNNER': runner,
                               'github.run_attempt': 1,
                               'needs.decide.outputs.track': 'nightly-next',
                       'needs.prepare-nightly-variant-primary.result': primary_result}
            return evaluate(parse_expression(source), context)
        for runner in ('', 'blacksmith-16vcpu-ubuntu-2404', 'blacksmith-32vcpu-ubuntu-2404'):
            with self.subTest(runner=runner):
                primary = label('prepare-nightly-variant-primary', runner)
                self.assertEqual(label('prepare-nightly-variant', runner, 'success'), primary)
                self.assertEqual(label('prepare-nightly-variant', runner, 'failure'), CMUX_LINUX)
        # Whatever LINUX_RUNNER holds, the retry never reads it.
        for runner in ('', 'ubuntu-24.04', 'blacksmith-4vcpu-ubuntu-2404', 'blacksmith-16vcpu-ubuntu-2404'):
            with self.subTest(runner=runner):
                self.assertEqual(label('prepare-nightly-variant', runner, 'failure'), CMUX_LINUX)
        for job in ('prepare-nightly-variant-primary', 'prepare-nightly-variant'):
            self.assertNotIn('LINUX_RUNNER', runs_on_text(DOC['jobs'][job], job))
            self.assertNotIn('RUNNER_POOLS', runs_on_text(DOC['jobs'][job], job))



    def test_publication_controls_reject_unavailable_dedicated_m4pro(self):
        # Publication cannot use the dedicated label: glaeda-nightly-only-admit refuses every signing-class job,
        # since those minis have no exclusive-claim capacity. It takes the ephemeral nightly Linux label, never
        # Blacksmith.
        jobs = DOC["jobs"]
        dedicated = {
            "github.repository_owner": "manaflow-ai",
            "github.repository": "manaflow-ai/cmux",
            "github.ref": "refs/heads/nightly-next",
            "github.event_name": "push",
            "github.run_attempt": 1,
            "vars.CI_NIGHTLY_ONLY_RUNNER": "glaeda-nightly-only-m4pro",
            "vars.LINUX_RUNNER": "blacksmith-16vcpu-ubuntu-2404",
            "needs.pick-nightly-sign-runner.outputs.attempt": "1",
            "needs.pick-nightly-sign-runner.outputs.sign_owned_pool": "",
        }
        for name in ("publish-nightly",):
            source = runs_on_text(jobs[name], name).removeprefix("${{").removesuffix("}}")
            expr = parse_expression(source)
            with self.subTest(job=name):
                self.assertNotEqual(evaluate(expr, dedicated), "glaeda-nightly-only-m4pro")
                self.assertEqual(evaluate(expr, dedicated), CMUX_LINUX)
                self.assertNotEqual(evaluate(expr, {**dedicated, "github.repository": "someone/cmux",
                                                   "github.repository_owner": "someone"}),
                                    "glaeda-nightly-only-m4pro")
                self.assertEqual(evaluate(expr, {**dedicated, "github.repository": "someone/cmux",
                                                 "github.repository_owner": "someone"}), "ubuntu-24.04")
                for changes in ({"github.run_attempt": 2},
                                {"github.event_name": "schedule"},
                                {"github.ref": "refs/heads/main"},
                                {"vars.CI_NIGHTLY_ONLY_RUNNER": ""}):
                    with self.subTest(changes=changes):
                        self.assertNotEqual(evaluate(expr, {**dedicated, **changes}),
                                            "glaeda-nightly-only-m4pro")

    def test_every_linux_nightly_job_takes_one_of_our_runners(self):
        # Nightlies never use Blacksmith (Lawrence, 2026-10-30). Every job whose route can name Ubuntu (a
        # Linux control, or a fork's fallback) resolves, with no placement or pick, to the owned nightly slot,
        # the nightly-only Mac pool, our Linux pool (cmux-linux), the reserved nightly Linux label
        # or (a secret job glaeda does not give the whole mini yet) the ephemeral JIT
        # nightly label on every attempt, whatever LINUX_RUNNER or RUNNER_POOLS hold. Never GitHub-hosted Ubuntu:
        # it starts nothing in manaflow-ai.
        checked = 0
        for name, job, runs_on in linux_routes(DOC):
            checked += 1
            source = runs_on.strip().removeprefix('${{').removesuffix('}}') if runs_on.strip().startswith('${{') \
                else repr(runs_on.strip())
            self.assertNotIn('blacksmith', source, name)
            self.assertNotIn('RUNNER_POOLS', source, name)
            self.assertNotIn('LINUX_RUNNER', source, name)
            # The retired attempt-1-only JIT arm sent re-runs back to hosted Ubuntu.
            self.assertNotIn(JIT_ARM.strip(), ' '.join(source.split()), name)
            for runner in ('', 'ubuntu-24.04', 'blacksmith-4vcpu-ubuntu-2404', 'blacksmith-16vcpu-ubuntu-2404',
                           'blacksmith-32vcpu-ubuntu-2404'):
                for attempt in (1, 2, 3):
                    for primary in ('success', 'failure'):
                        context = {'github.repository_owner': 'manaflow-ai', 'github.repository': 'manaflow-ai/cmux',
                                   'vars.LINUX_RUNNER': runner, 'github.run_attempt': attempt,
                                   'vars.RUNNER_POOLS': json.dumps({'linux': runner or 'blacksmith-4vcpu-ubuntu-2404'}),
                                   'needs.decide.outputs.track': 'nightly-next',
                                   'github.ref': 'refs/heads/nightly-next',
                                   'vars.CI_CLOUD_OVERFLOW_SAVED': '{"probe":"x"}',
                                   'needs.prepare-nightly-variant-primary.result': primary,
                                   # #69145 keeps republish-nightly-deltas off the signer unless this is on; the
                                   # default (JIT) route is test_nightly_next_republish_off_signer.py's.
                                   'vars.NIGHTLY_NEXT_REPUBLISH_ON_SIGNER': 'on'}
                        allowed = ({hosted_route(name, attempt)} if name in HOSTED_SECRET_JOBS or name in HOSTED_PREFLIGHT_JOBS
                                   else {OWN_LABEL} if name in OWN_LABEL_JOBS
                                   else {CMUX_LINUX} if name in CMUX_LINUX_JOBS or name in JIT_LINUX_JOBS
                                   else {RESERVED_LINUX} if name in RESERVED_MEMORY_JOBS
                                   else {CMUX_LINUX} if name in RESERVED_LINUX_CONTROLS
                                   else OUR_LABELS - {HOSTED} | {RESERVED_LINUX} if name in NIGHTLY_NEXT_ONLY_OWNED
                                   else OUR_LABELS - {HOSTED})
                        with self.subTest(job=name, runner=runner, attempt=attempt, primary=primary):
                            self.assertIn(evaluate(parse_expression(source), context), allowed)
                        if name in NIGHTLY_NEXT_ONLY_OWNED:
                            # Classic (main) and RC runs: the nightly's reserved Linux label (the JIT label until
                            # #75351), so their rate-limit waits never hold the signer.
                            for ref in ('refs/heads/main', 'refs/heads/rc/1.2'):
                                with self.subTest(job=name, runner=runner, attempt=attempt, primary=primary, ref=ref):
                                    self.assertEqual(evaluate(parse_expression(source), {
                                        **context, 'github.ref': ref, 'needs.decide.outputs.track': 'nightly'}), RESERVED_LINUX)
        self.assertGreater(checked, 20)

    def test_visual_gate_only_reads_public_cache_on_the_session_runner(self):
        self.assertFalse(secret_names(DOC['jobs']['visual-gate-nightly']))

    def test_every_secret_job_is_hosted_or_named_owned(self):
        # HOSTED_SECRET_JOBS is a route choice, so a new secret job must be named in it or in OWNED_SECRET_JOBS
        # (with its reason): one on a route this test's Ubuntu filter skips (a matrix pool, a reusable workflow)
        # or a hosted one nobody listed must not pass unseen.
        found = secret_jobs(DOC)
        self.assertLessEqual(SECRET_ANCHORS, found)
        self.assertEqual(unclassified_secret_jobs(DOC), set(),
                         'a nightly.yml job holds a secret but neither HOSTED_SECRET_JOBS nor OWNED_SECRET_JOBS names '
                         'it: give it our runners and add it to OWNED_SECRET_JOBS with the reason, or (Leo\'s call) '
                         'hosted Ubuntu with a reason in test_nightly_owned_minis_only.py')
        self.assertEqual(set(HOSTED_SECRET_JOBS) & set(OWNED_SECRET_JOBS), set())
        # No stale entry: each one still names a secret job.
        # published-in holds no secret but a pull-requests: write token, so it takes the JIT VM all the same.
        write_token = {name for name in HOSTED_SECRET_JOBS
                       if 'write' in (workflow_jobs.jobs(DOC)[name].get('permissions') or {}).values()}
        self.assertEqual((set(HOSTED_SECRET_JOBS) | set(OWNED_SECRET_JOBS)) - found - write_token, set())
        for name, reason in OWNED_SECRET_JOBS.items():
            with self.subTest(job=name):
                self.assertTrue(reason.strip())
        # The hosted half keeps its reasons in one place.
        from test_nightly_owned_minis_only import (HOSTED_DISPATCH_JOBS, HOSTED_LOOP_JOBS, HOSTED_RESTORE_JOBS,
                                                   HOSTED_TAIL_JOBS)
        self.assertEqual(set(HOSTED_SECRET_JOBS),
                         set(HOSTED_TAIL_JOBS) | set(HOSTED_LOOP_JOBS) | set(HOSTED_DISPATCH_JOBS)
                         | set(HOSTED_RESTORE_JOBS))

    def test_a_new_secret_job_is_named_until_classified(self):
        """The class #36559 hit in backend.yml: a job split out with a secret that nobody lists."""
        hosted = f"${{{{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || '{JIT_LABEL}' }}}}"
        matrix = '${{ matrix.pool }}'
        for name, runs_on, extra in (
            ('upload-fixture-nightly', hosted,
             {'steps': [{'run': 'gh release upload', 'env': {'KEY': '${{ secrets.CMUX_RELEASE_APP_KEY }}'}}]}),
            ('env-fixture-nightly', hosted, {'environment': 'release-next', 'steps': [{'run': 'true'}]}),
            ('matrix-fixture-nightly', matrix, {'strategy': {'matrix': {'pool': [NIGHTLY_ONLY]}},
                                                'steps': [{'run': 'true', 'env': {'T': '${{ secrets.SENTRY_AUTH_TOKEN }}'}}]}),
            ('inherit-fixture-nightly', None, {'uses': './.github/workflows/x.yml', 'secrets': 'inherit'}),
            # Read only by bracket: no `secrets.` anywhere in the job (Codex, #40754 review).
            ('bracket-fixture-nightly', hosted,
             {'steps': [{'run': 'sentry-cli upload', 'env': {'T': "${{ secrets['SENTRY_AUTH_TOKEN'] }}"}}]}),
        ):
            with self.subTest(job=name):
                doc = copy.deepcopy(DOC)
                doc['jobs'][name] = {**({'runs-on': runs_on} if runs_on else {}), **extra}
                self.assertIn(name, secret_jobs(doc))
                self.assertEqual(unclassified_secret_jobs(doc), {name})

    def test_a_new_secret_job_named_owned_stays_green(self):
        """The positive half: the same bracket-secret job, once OWNED_SECRET_JOBS names it, is classified."""
        doc = copy.deepcopy(DOC)
        doc['jobs']['bracket-fixture-nightly'] = {
            'runs-on': f"${{{{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || '{NIGHTLY_ONLY}' }}}}",
            'steps': [{'run': 'sentry-cli upload', 'env': {'T': "${{ secrets['SENTRY_AUTH_TOKEN'] }}"}}]}
        self.assertIn('bracket-fixture-nightly', secret_jobs(doc))
        with mock.patch.dict(OWNED_SECRET_JOBS, {'bracket-fixture-nightly': 'fixture'}):
            self.assertEqual(unclassified_secret_jobs(doc), set())

    def test_dispatch_fast_retries_rc_and_disabled_owned_use_the_nightly_only_builder(self):
        cases = [
            {'github.event_name': 'workflow_dispatch'},
            {'needs.decide.outputs.fast_build': 'true'}, {'vars.CI_PR_POOL_OWNED': '0'},
            {'github.ref': 'refs/heads/rc/1.2'}, {'github.repository': 'manaflow-ai/another'}, {'github.ref': 'refs/heads/feat-cmux-next'},
        ]
        for changes in cases:
            with self.subTest(changes=changes):
                # No pick, any ref: the plain nightly-only pool, never vars.MACOS_RUNNER_26 or Blacksmith.
                self.assertEqual(select(**changes), NIGHTLY_ONLY)
        self.assertEqual(select(**{'github.repository_owner': 'someone'}), 'macos-26')

    def test_trusted_next_uses_its_own_state_without_shared_cache_secrets(self):
        steps = {step.get('name'): step for step in DOC['jobs']['build-nightly-app']['steps']}
        context = {
            'needs.decide.outputs.track': 'nightly-next',
            'needs.decide.outputs.cold_cache': 'false',
            'steps.compilation-cache-bound.outputs.save': 'true',
            'steps.compilation-cache-restore.outputs.cache-hit': 'false',
            'steps.swift-packages-restore.outputs.cache-hit': 'false',
        }
        # The dedicated builder keeps DerivedData and its cache on its own
        # runner. A normal owned Mac starts clean but must use the shared cache.
        for name in ('Restore Xcode compilation cache', 'Cache Swift packages',
                     'Save Xcode compilation cache', 'Save Swift packages'):
            with self.subTest(step=name):
                self.assertFalse(evaluate(parse_expression(steps[name]['if']),
                                          {**context, 'steps.release-derived-data.outputs.mode': 'incremental'}))
                self.assertTrue(evaluate(parse_expression(steps[name]['if']),
                                         {**context, 'steps.release-derived-data.outputs.mode': ''}))

    def test_next_runs_do_not_hold_the_workflow_lock_for_post_publication_checks(self):
        group = DOC["concurrency"]["group"]
        self.assertIn(
            "github.ref == 'refs/heads/nightly-next' && ((github.event_name == 'push' || "
            "github.event_name == 'workflow_dispatch' && inputs.nightly_next_loop_retry != '') && "
            "((vars.NIGHTLY_NEXT_ONE_JOB || 'on') != 'on' || vars.NIGHTLY_NEXT_SUBMISSIONS_PAUSED == '1' || "
            "vars.NIGHTLY_NEXT_NOTARY_PAUSED == '1') && 'push' || "
            "format('run-{0}', github.run_id))",
            group,
        )
        # A loop run's dispatched tail (nightly_next_post_publish) is run-scoped: it never holds the push group.
        self.assertNotIn("nightly_next_post_publish", group)
        self.assertIn("github.ref_name == 'main' && 'nightly-shared'", group)

    def test_owned_next_and_main_have_independent_pending_slots(self):
        def group(branch, run_id=''):
            context = {
                'github.ref_name': branch,
                'github.ref': f'refs/heads/{branch}',
                'github.event_name': 'push',
                'github.run_id': run_id,
            }
            return gh_expressions.EXPRESSION.sub(lambda match: str(evaluate(parse_expression(match[1]), context)),
                          DOC['concurrency']['group'])
        self.assertEqual(group('main'), 'nightly-build-nightly-shared-full')
        # Same-host nightly-next runs use a run-scoped group so a publication tail can finish independently.
        self.assertEqual(group('nightly-next', '39124573091'), 'nightly-build-nightly-next-run-39124573091')
        self.assertNotEqual(group('nightly-next', '39124573091'), group('nightly-next', '39124573100'))
        self.assertNotEqual(group('main'), group('nightly-next', '39124573091'))

    def test_every_nightly_build_has_its_own_slot(self):
        # A shared warm slot (nightly-next-build-app-warm) replaced waiting builds, which
        # the nightly rule forbids, and its holder stuck on a dead label (2026-10-26)
        # held every newer promotion. The warm route is a pool now, so every route,
        # warm or the nightly-only builder, keeps a slot per run.
        job = DOC['jobs']['build-nightly-app']
        def group(**changes):
            context = {
                'github.repository': 'manaflow-ai/cmux', 'github.event_name': 'push',
                'github.ref': 'refs/heads/nightly-next', 'github.run_attempt': 1, 'github.run_id': '1',
                'needs.decide.outputs.fast_build': 'false', 'vars.CI_PR_POOL_OWNED': '1',
                'vars.CI_SIDE_LANE_RUNNER': 'glaeda-side-std-xcode-26.6',
            }
            context.update(changes)
            return gh_expressions.EXPRESSION.sub(lambda match: str(evaluate(parse_expression(match[1]), context)),
                          job['concurrency']['group'])
        self.assertEqual(group(), 'nightly-build-app-1')
        self.assertNotEqual(group(**{'github.run_id': '2'}), group())
        self.assertIn('glaeda-side-std-xcode-26.6', select(**{'needs.pick-nightly-build-runner.outputs.owned': 'glaeda-side-std-xcode-26.6'}))
        self.assertEqual(select(**{'github.run_attempt': 2}), NIGHTLY_ONLY)
        self.assertEqual(select(**{'vars.CI_SIDE_LANE_RUNNER': ''}), NIGHTLY_ONLY)
        self.assertEqual(group(**{'vars.CI_SIDE_LANE_RUNNER': '', 'github.run_id': '1'}), 'nightly-build-app-1')
        self.assertEqual(group(**{'github.run_attempt': 2}), 'nightly-build-app-1')
        self.assertEqual(group(**{'github.event_name': 'workflow_dispatch'}), 'nightly-build-app-1')
        self.assertEqual(group(**{'github.ref': 'refs/heads/main'}), 'nightly-build-app-1')
        self.assertNotEqual(group(**{'github.event_name': 'workflow_dispatch'}), group(**{'github.event_name': 'workflow_dispatch', 'github.run_id': '2'}))
        self.assertFalse(job['concurrency']['cancel-in-progress'])

    def test_a_superseded_next_run_never_enters_the_build_slot(self):
        # Job concurrency is decided when the job becomes ready, not in push order:
        # an older run whose resolver finished late could otherwise replace the
        # newer run's waiting build. The resolver re-reads nightly-next last.
        resolver = DOC['jobs']['resolve-nightly-cmux-tui-client']
        # Only output-free cleanup may follow it (#64910 drops the mirror-borrowing git store after):
        # no step after the re-read can set an output or change what it decided.
        last = max(i for i, step in enumerate(resolver['steps']) if 'id' in step)
        self.assertEqual(resolver['steps'][last]['id'], 'superseded')
        for step in resolver['steps'][last + 1:]:
            self.assertTrue(step['if'].startswith('always()'), step['name'])
            # It drops .git only when it borrowed the mirror's objects, and writes no output.
            self.assertIn('rm -rf -- "$d/.git"', step['run'], step['name'])
            self.assertNotIn('GITHUB_OUTPUT', step['run'], step['name'])
        run = resolver['steps'][last]['run']
        script = Path(__file__).resolve().parents[1] / run.split('bash ', 1)[1].strip() if run.startswith('bash scripts/') else None
        self.assertIn('git/ref/heads/nightly-next', script.read_text() if script else run)
        self.assertIn('superseded', resolver['outputs'])
        context = {'needs.decide.outputs.should_build': 'true', 'github.event_name': 'push',
                   'needs.resolve-nightly-cmux-tui-client.outputs.already_published': 'false',
                   'needs.decide.outputs.continue_only': 'false',
                   # The builds gate on their needs' success, not on the continue-on-error pick's (2026-11-12).
                   'needs.decide.result': 'success', 'needs.resolve-nightly-cmux-tui-client.result': 'success',
                   'needs.resolve-nightly-ghostty-cli-helper.result': 'success'}
        for job in ('build-nightly-app', 'build-nightly-ghostty-cli-helper'):
            build_if = parse_expression(DOC['jobs'][job]['if'])
            with self.subTest(job=job):
                self.assertTrue(evaluate(build_if, {**context, 'needs.resolve-nightly-cmux-tui-client.outputs.superseded': 'false'}))
                self.assertFalse(evaluate(build_if, {**context, 'needs.resolve-nightly-cmux-tui-client.outputs.superseded': 'true'}))

    def test_keyed_deltas_take_the_signer_under_any_mini(self):
        # The jobs that hold the Sparkle private key sign on the trusted signer label alone, never the shared
        # nightly-only pool (#78425 moved them there; this PR put them back). The keyless BinaryDelta prebuild
        # (build-nightly-deltas) stays on the pool. Forks take hosted macOS.
        for job in ('nightly-next-deltas', 'generate-nightly-deltas'):
            route = parse_expression(DOC['jobs'][job]['runs-on'][3:-2].strip())
            for mini in ('', 'glaeda-nightly-mini', 'label"with-quote'):
                for owner in ('manaflow-ai', 'fork'):
                    with self.subTest(job=job, owner=owner, mini=mini):
                        expected = 'macos-26' if owner != 'manaflow-ai' else SIGNING_SLOT
                        self.assertEqual(evaluate(route, {'github.repository_owner': owner,
                                                         'vars.CI_NIGHTLY_MINI': mini}), expected)

    def test_only_a_build_replaced_before_it_started_goes_unreported(self):
        script = next(step for step in DOC['jobs']['report-nightly-failure']['steps']
                      if step.get('name') == 'Open or update the nightly failure issue')['with']['script']
        self.assertIn("require('./.publish-tooling/scripts/ci/nightly-steps/report-nightly-failure.cjs')", script)
        checkout = next(s for s in DOC['jobs']['report-nightly-failure']['steps']
                        if str(s.get('uses', '')).startswith('actions/checkout@'))
        self.assertEqual(checkout['with']['path'], '.publish-tooling')
        self.assertIn('actions/checkout@', checkout['uses'])
        self.assertEqual(checkout['with']['ref'], '${{ github.sha }}')
        self.assertIs(checkout['with']['persist-credentials'], False)
        self.assertEqual(checkout['with']['sparse-checkout'], 'scripts/ci/nightly-steps')
        script = (ROOT / 'scripts/ci/nightly-steps/report-nightly-failure.cjs').read_text()
        # A replaced build never got a runner; a timed-out or cancelled one did.
        self.assertIn("!build.runner_name && !(build.steps || []).length", script)
        # Other failed jobs of the run still report.
        self.assertIn("!(replaced && k === 'build-nightly-app')", script)
        # listJobsForWorkflowRun needs Actions read; without it the timeout this
        # must still report would throw before any issue is opened.
        self.assertEqual(DOC['jobs']['report-nightly-failure']['permissions'].get('actions'), 'read')
        # A build cancelled while queued for a runner also never started; only a
        # newer push (nightly-next moved past this run's tip) makes it a replacement.
        step = next(step for step in DOC['jobs']['report-nightly-failure']['steps']
                    if step.get('name') == 'Open or update the nightly failure issue')
        self.assertIn('needs.decide.outputs.head_sha', step['env']['TIP_SHA'])
        self.assertIn("ref: 'heads/nightly-next'", script)
        self.assertIn("process.env.TIP_SHA", script)
        # An unreadable job list reports rather than going silent.
        self.assertIn("catch (error)", script.split("listJobsForWorkflowRun")[1][:600])

    def test_runner_guard_accepts_only_the_complete_nightly_capability_tuple(self):
        source = (ROOT / 'tests/test_ci_self_hosted_guard.sh').read_text()
        function = re.search(r'^check_no_self_hosted_fleet_runners\(\) \{\n.*?^\}',
                             source, re.M | re.S).group()
        with tempfile.TemporaryDirectory() as directory:
            fixture = Path(directory)
            workflows = fixture / '.github/workflows'
            workflows.mkdir(parents=True)
            nightly = workflows / 'nightly.yml'
            nightly.write_text('runs-on: ' + runs_on_text(DOC['jobs']['build-nightly-app'], 'build-nightly-app') + '\n')
            script = 'ROOT_DIR="$1"\n' + function + '\ncheck_no_self_hosted_fleet_runners'
            def check():
                return subprocess.run(['bash', '-c', script, 'guard', str(fixture)], capture_output=True, text=True)
            self.assertEqual(check().returncode, 0)
            nightly.write_text('runs-on: glaeda-trusted-next-nightly\n')
            self.assertNotEqual(check().returncode, 0)

    def test_runner_guard_accepts_only_the_scoped_nightly_only_route(self):
        source = (ROOT / 'tests/test_ci_self_hosted_guard.sh').read_text()
        function = re.search(r'^check_no_self_hosted_fleet_runners\(\) \{\n.*?^\}',
                             source, re.M | re.S).group()
        script = 'ROOT_DIR="$1"\n' + function + '\ncheck_no_self_hosted_fleet_runners'
        route = workflow_jobs.single_runs_on(DOC['jobs'][TAIL_CONTROL_JOBS[0]])
        handoff = DOC['jobs']['nightly-handoff-gate']
        handoff_name = Path(handoff['uses']).name
        handoff_route = _safe_load_yaml((ROOT / handoff['uses']).read_text())['jobs']['nightly-handoff-gate']['runs-on']

        # (workflow_file, route_text, expect_zero, subtest_kwargs)
        cases = [
            ('nightly.yml', runs_on_text(DOC['jobs'][name], name), True, {'job': name})
            for name in TAIL_CONTROL_JOBS
        ] + [
            ('nightly.yml', route.replace(old, new), False, {'mutation': new})
            for old, new in (("github.repository == 'manaflow-ai/cmux'", "github.repository == 'manaflow-ai/other'"),
                             ("track == 'nightly-next'", "track == 'nightly'"),
                             ("github.run_attempt == 1", "github.run_attempt >= 1"),
                             ('mac-nightly-only', 'mac-nightly-only-unregistered'))
        ] + [
            ('nightly.yml', 'mac-nightly-only', False, None),
            # The reusable handoff also checks repository identity. Neither
            # runner operand may hide a bare label behind that predicate.
            (handoff_name, handoff_route, True, None),
            (handoff_name, handoff_route.replace(OWN_LABEL, 'cmux'), False, None),
            (handoff_name, handoff_route.replace('inputs.runner_label', "'self-hosted'"), False, None),
        ]

        with tempfile.TemporaryDirectory() as directory:
            root_dir = Path(directory)

            def run_one(idx_case):
                idx, (wf_name, route_text, _expect_zero, _st) = idx_case
                fixture = root_dir / f'case-{idx}'
                wf_dir = fixture / '.github/workflows'
                wf_dir.mkdir(parents=True)
                (wf_dir / wf_name).write_text('runs-on: ' + route_text + '\n')
                result = subprocess.run(['bash', '-c', script, 'guard', str(fixture)],
                                        capture_output=True, text=True, timeout=60)
                return result.returncode

            if os.environ.get('TEST_NIGHTLY_TRUSTED_ROUTING_SERIAL') == '1' or _available_cpus() <= 1:
                rcs = [run_one(item) for item in enumerate(cases)]
            else:
                with concurrent.futures.ThreadPoolExecutor(max_workers=min(len(cases), min(_available_cpus(), 8))) as ex:
                    rcs = list(ex.map(run_one, enumerate(cases)))

            for (_wf_name, _route_text, expect_zero, st), rc in zip(cases, rcs):
                if st is not None:
                    with self.subTest(**st):
                        if expect_zero:
                            self.assertEqual(rc, 0)
                        else:
                            self.assertNotEqual(rc, 0)
                elif expect_zero:
                    self.assertEqual(rc, 0)
                else:
                    self.assertNotEqual(rc, 0)

    @unittest.skipUnless('nightly_next_unsigned_run' in DOC[True]['workflow_dispatch']['inputs'],
                         'unsigned resume is owned by PR 21161, not landed on this base yet')
    def test_unsigned_resume_stays_on_our_runners(self):
        # A resume restores the original inputs on the plain nightly-only pool (no Blacksmith Linux leg).
        self.assertEqual(select(**{'inputs.nightly_next_unsigned_run': '123'}), NIGHTLY_ONLY)
        self.assertNotIn('nightly_next_unsigned_run', runs_on_text(DOC['jobs']['build-nightly-app'], 'build-nightly-app'))



class ManualSourceAdmission(unittest.TestCase):
    admission = 'admit-manual-nightly-next-source'
    context = {
        'github.repository': 'manaflow-ai/cmux',
        'github.ref': 'refs/heads/nightly-next',
        'github.event_name': 'workflow_dispatch',
        'steps.decide.outputs.track': 'nightly-next',
        'steps.decide.outputs.should_build': 'true',
        'steps.decide.outputs.should_publish': 'true',
    }

    def test_only_fresh_manual_nightly_next_publish_is_covered(self):
        route = DOC['jobs']['decide']['outputs']['manual_source_admission']
        expression = parse_expression(route.strip()[3:-2].strip())
        self.assertTrue(evaluate(expression, self.context))
        self.assertTrue(evaluate(expression, {**self.context, 'steps.decide.outputs.force': 'true'}))
        for ref, value in (
            ('github.repository', 'other/cmux'),
            ('github.ref', 'refs/heads/main'),
            ('github.ref', 'refs/heads/rc/test'),
            ('github.event_name', 'schedule'),
            ('github.event_name', 'push'),
            ('inputs.nightly_next_loop_retry', '1'),
            ('inputs.nightly_next_unsigned_run', '123'),
            ('steps.decide.outputs.republish_run', '123'),
            ('steps.decide.outputs.continue_only', 'true'),
            ('steps.decide.outputs.no_publish', 'true'),
            ('steps.decide.outputs.fast_build', 'true'),
            ('steps.decide.outputs.build_only', 'true'),
        ):
            with self.subTest(ref=ref, value=value):
                self.assertFalse(evaluate(expression, {**self.context, ref: value}))

    def test_signer_requires_successful_admission_and_no_covered_feed(self):
        jobs = DOC['jobs']
        self.assertEqual(jobs[self.admission]['concurrency'], jobs['admit-nightly-next-source']['concurrency'])
        self.assertEqual(jobs[self.admission]['steps'], jobs['admit-nightly-next-source']['steps'])
        sign = jobs['build-sign-notarize-nightly']
        self.assertIn(self.admission, sign['needs'])
        condition = parse_expression(sign['if'])
        context = {
            'github.event_name': 'workflow_dispatch',
            'needs.decide.outputs.manual_source_admission': 'true',
            'needs.decide.outputs.should_build': 'true',
            **{f'needs.{job}.result': 'success' for job in sign['needs']},
            f'needs.{self.admission}.outputs.attempt': '1',
        }
        self.assertTrue(evaluate(condition, context))
        self.assertFalse(evaluate(condition, {**context, f'needs.{self.admission}.result': 'failure'}))
        self.assertFalse(evaluate(condition, {**context, f'needs.{self.admission}.outputs.published': 'true'}))
        self.assertTrue(evaluate(condition, {**context, 'needs.decide.outputs.manual_source_admission': 'false',
                                            f'needs.{self.admission}.result': 'skipped'}))

    def test_current_attempt_owns_the_exact_source_through_split_publication(self):
        jobs = DOC['jobs']
        sign = jobs['build-sign-notarize-nightly']['steps']
        sign_fence = next(step for step in sign if step.get('name') == 'Confirm the manual source reservation before signing')
        codesign = next(step for step in sign if step.get('name') == 'Codesign apps')
        self.assertLess(sign.index(sign_fence), sign.index(codesign))
        publish = jobs['publish-nightly']['steps']
        publish_fence = next(step for step in publish if step.get('name') == 'Confirm the manual source reservation before publishing')
        self.assertIn("steps.source.outputs.source == 'own'", publish_fence['if'])
        self.assertEqual(publish_fence['env']['BUILD_SHA'], '${{ steps.source.outputs.build_sha }}')
        # The signed build's sha goes in under an OWN_ name: publish reads the own build only as OWN_*
        # (tests/test_nightly_next_recovery.py, every build detail from the selected source).
        self.assertEqual(publish_fence['env']['OWN_BUILD_SHA'], sign_fence['env']['BUILD_SHA'])
        for steps, fence, phase in (
            (sign, sign_fence, 'signing'), (publish, publish_fence, 'publication'),
        ):
            guard = next(step for step in steps
                         if step.get('name') == f'Refuse stray processes before the manual {phase} reservation')
            self.assertEqual(guard['if'], fence['if'])
            self.assertIn('refuse_stray_processes.py', guard['run'])
            self.assertLess(steps.index(guard), steps.index(fence))
        for fence in (sign_fence, publish_fence):
            self.assertIn('acquire --public-owner-status --wait-seconds 0', fence['run'])
            self.assertNotIn('adopt ', fence['run'])
        self.assertLess(publish_fence['run'].index('test "$BUILD_SHA" = "$OWN_BUILD_SHA"'),
                        publish_fence['run'].index('acquire --'))
        release = jobs['release-manual-nightly-next-source']
        self.assertIn('build-sign-notarize-nightly', release['needs'])
        self.assertIn('publish-nightly', release['needs'])
        self.assertTrue(release['if'].startswith('always()'))
        mirror = next(s for s in release['steps'] if s.get('id') == 'mirror-scripts')
        checkout = next(s for s in release['steps'] if 'uses' in s and
                        "steps.mirror-scripts.outputs.ok" in s.get('if', ''))
        self.assertLess(release['steps'].index(mirror), release['steps'].index(checkout))
        fallback = parse_expression(checkout['if'])
        self.assertFalse(evaluate(fallback, {'steps.mirror-scripts.outputs.ok': 'true'}))
        self.assertTrue(evaluate(fallback, {}))
        cleanup = release['steps'][-1]
        self.assertEqual(cleanup['env']['BUILD_SHA'], sign_fence['env']['BUILD_SHA'])
        self.assertTrue(cleanup['run'].endswith(' release'))

    def test_competing_automatic_run_cannot_take_or_release_the_manual_reservation(self):
        source = 'a' * 40
        store = MemoryStore()
        manual = admission.Reservation(source, source, store=store)
        automatic = admission.Reservation(source, source, store=store)
        manual_owner = admission.Owner(100, 2)
        stale_manual_owner = admission.Owner(100, 1)
        automatic_owner = admission.Owner(101, 1)
        active_owner = mock.Mock(return_value=False)
        manual.acquire(manual_owner, wait=0, terminal=active_owner)
        with self.assertRaises(admission.Contended):
            automatic.acquire(automatic_owner, wait=0, terminal=active_owner)
        active_owner.assert_called_once_with(manual_owner)

        for contender in (stale_manual_owner, automatic_owner):
            automatic.update(contender, adopt=False)
            self.assertEqual(manual.read()[1], manual_owner)
        manual.update(manual_owner, adopt=False)
        automatic.acquire(automatic_owner, wait=0, terminal=active_owner)
        manual.update(manual_owner, adopt=False)
        self.assertEqual(automatic.read()[1], automatic_owner)

    def test_stale_manual_admission_rechecks_the_feed_after_acquisition(self):
        jobs = DOC['jobs']
        sign = jobs['build-sign-notarize-nightly']
        step = next(s for s in sign['steps'] if s.get('id') == 'manual-source-fence')
        self.assertEqual(step['env']['ADMITTED_ATTEMPT'], '${{ needs.admit-manual-nightly-next-source.outputs.attempt }}')
        self.assertEqual(sign['outputs']['already_published'], '${{ steps.manual-source-fence.outputs.published }}')
        fence_script = Path(__file__).resolve().parents[1] / 'scripts/ci/nightly-steps/sign-manual-source-fence.sh'
        raw_sign = workflow_jobs.document(WORKFLOW_FILE.read_text())['jobs']['build-sign-notarize-nightly']
        raw_step = next(s for s in raw_sign['steps'] if s.get('id') == 'manual-source-fence')
        self.assertEqual(raw_step['run'].strip(), 'bash .nightly-signing-control/scripts/ci/nightly-steps/sign-manual-source-fence.sh')
        with tempfile.TemporaryDirectory() as temp:
            work = Path(temp)
            helper = work / 'python3'
            helper.write_text(
                '#!/bin/bash\n'
                'if [[ "$1" == *nightly_next_same_sha.py ]]; then\n'
                '  printf "proof %s\\n" "$2" >> "$COMMANDS"\n'
                '  exit "$PROOF_STATUS"\n'
                'fi\n'
                'echo "$2" >> "$COMMANDS"\n'
                '[[ "$2" != acquire || "$BLOCKED" != true ]]\n'
            )
            helper.chmod(0o755)
            ci = work / '.nightly-signing-control/scripts/ci'
            ci.mkdir(parents=True)
            (ci / 'timeout.sh').write_text('shift\nexec "$@"\n')
            output, env_file, commands = work / 'output', work / 'env', work / 'commands'
            sha = 'a' * 40
            for admitted, force, proof_status, blocked, calls, published in (
                ('1', 'false', '0', 'false', ['acquire', f'proof {sha}', 'release'], True),
                ('1', 'false', '1', 'false', ['acquire', f'proof {sha}'], False),
                ('1', 'false', '124', 'false', ['acquire', f'proof {sha}'], False),
                ('1', 'true', '0', 'false', ['acquire'], False),
                ('2', 'false', '0', 'false', ['acquire'], False),
                ('1', 'false', '0', 'true', ['acquire'], False),
            ):
                with self.subTest(admitted=admitted, force=force, proof=proof_status, blocked=blocked):
                    for path in (output, env_file, commands):
                        path.write_text('')
                    result = subprocess.run(['bash', str(fence_script)], cwd=work, capture_output=True, env={
                        **os.environ, 'PATH': f"{temp}:{os.environ['PATH']}",
                        'GITHUB_OUTPUT': str(output), 'GITHUB_ENV': str(env_file), 'COMMANDS': str(commands),
                        'GITHUB_RUN_ATTEMPT': '2', 'ADMITTED_ATTEMPT': admitted, 'FORCE_BUILD': force,
                        'PROOF_STATUS': proof_status, 'BLOCKED': blocked, 'BUILD_SHA': sha,
                    }, check=False)
                    self.assertEqual(result.returncode == 0, blocked == 'false')
                    self.assertEqual(commands.read_text().splitlines(), calls)
                    self.assertEqual(output.read_text(), 'published=true\n' if published else '')
                    self.assertEqual(env_file.read_text(), 'LEFT_SLOT=1\n' if published else '')

        for name in (
            'Codesign apps', 'Start the signed-app checks (they run during notarization)',
            'Notarize app ticket through final DMG', 'Upload nightly variant artifacts',
        ):
            with self.subTest(step=name):
                guarded = next(s for s in sign['steps'] if s.get('name') == name)
                condition = parse_expression(guarded['if'].strip().removeprefix('${{').removesuffix('}}').strip())
                self.assertFalse(evaluate(condition, {'env.LEFT_SLOT': '1'}))

        for verify in ('verify-signed-nightly', 'verify-final-dmg-nightly'):
            with self.subTest(job=verify):
                condition = parse_expression(jobs[verify]['if'])
                sign_success = {'needs.build-sign-notarize-nightly.result': 'success'}
                self.assertTrue(evaluate(condition, sign_success))
                self.assertFalse(evaluate(condition, {
                    **sign_success, 'needs.build-sign-notarize-nightly.outputs.already_published': 'true',
                }))


class ClassicHandoff(unittest.TestCase):
    def test_only_next_push_uses_the_nightly_linux_pool(self):
        caller = DOC['jobs']['nightly-handoff-gate']
        workflow = _safe_load_yaml((ROOT / caller['uses']).read_text(encoding='utf-8'))
        job = workflow['jobs']['nightly-handoff-gate']
        self.assertNotIn('if', job)
        self.assertEqual(caller['if'], DOC['jobs']['decide']['if'])
        route = parse_expression(job['runs-on'].removeprefix('${{').removesuffix('}}').strip())
        for repo, event, branch, expected in (
            ('manaflow-ai/cmux', 'push', 'nightly-next', OWN_LABEL),
            ('manaflow-ai/cmux', 'push', 'main', 'caller'),
            ('manaflow-ai/cmux', 'push', 'rc/v2', 'caller'),
            ('manaflow-ai/cmux', 'schedule', 'main', 'caller'),
            ('manaflow-ai/cmux', 'workflow_dispatch', 'nightly-next', 'caller'),
            ('fork/cmux', 'push', 'nightly-next', 'caller'),
        ):
            with self.subTest(repo=repo, event=event, branch=branch):
                ctx = {'github.repository': repo, 'github.event_name': event,
                       'github.ref': 'refs/heads/' + branch, 'inputs.runner_label': 'caller'}
                self.assertEqual(evaluate(route, ctx), expected)


class SourceAdmission(unittest.TestCase):
    job_name = 'admit-nightly-next-source'
    context = {
        'github.repository': 'manaflow-ai/cmux',
        'github.ref': 'refs/heads/nightly-next',
        'github.event_name': 'push',
        'vars.NIGHTLY_NEXT_SLOTS': '2',
        'needs.decide.result': 'success',
        'needs.decide.outputs.track': 'nightly-next',
        'needs.decide.outputs.one_job': 'true',
        'needs.decide.outputs.push_like': 'true',
        'needs.decide.outputs.should_build': 'true',
        'needs.decide.outputs.should_publish': 'true',
        'needs.runner-preflight.result': 'success',
        'needs.resolve-nightly-cmux-tui-client.result': 'success',
    }

    def enabled(self, name, changes):
        condition = DOC['jobs'][name]['if']
        return bool(evaluate(parse_expression(condition), {**self.context, **changes}))

    def test_resolver_mirror_miss_limits_only_the_same_commit_one_job_checkout(self):
        steps = DOC['jobs']['resolve-nightly-cmux-tui-client']['steps']
        first, retry = [step for step in steps if step.get('uses', '').startswith('actions/checkout@')]
        self.assertEqual(first['if'], "steps.mirror.outputs.served != 'true'")
        self.assertEqual(retry['if'], "steps.checkout.outcome == 'failure'")
        options = dict(first['with'])
        sparse = parse_expression(options.pop('sparse-checkout').removeprefix('${{').removesuffix('}}'))
        self.assertEqual(options, retry['with'])
        self.assertEqual(options['fetch-depth'], 64)
        self.assertFalse(options['persist-credentials'])
        pack = next(s['run'] for s in steps if s.get('id') == 'scripts-pack')
        self.assertIn('git config --bool core.sparseCheckout', pack)
        self.assertIn('"$(git rev-parse HEAD)" == "$GITHUB_SHA"', pack)
        self.assertIn('attrs=(--worktree-attributes)', pack)
        self.assertIn('GIT_NO_LAZY_FETCH=1 git archive "${attrs[@]}"', pack)
        for one_job in ('true', 'false'):
            for ref in ('tip', 'older'):
                with self.subTest(one_job=one_job, ref=ref):
                    ctx = {'needs.decide.outputs.one_job': one_job, 'needs.decide.outputs.head_sha': ref,
                           'github.sha': 'tip'}
                    expected = '.github\nscripts' if one_job == 'true' and ref == 'tip' else ''
                    self.assertEqual(evaluate(sparse, ctx), expected)

    def test_superseding_queued_runs_requires_a_successful_preflight(self):
        name = 'supersede-queued-nightly-next'
        self.assertIn('runner-preflight', DOC['jobs'][name]['needs'])
        self.assertTrue(self.enabled(name, {}))
        self.assertFalse(self.enabled(name, {'needs.decide.outputs.push_like': 'false'}))
        for result in ('failure', 'cancelled', 'skipped'):
            with self.subTest(result=result):
                self.assertFalse(self.enabled(name, {'needs.runner-preflight.result': result}))

    def test_admission_uses_the_publication_control_runner(self):
        job = DOC['jobs'][self.job_name]
        self.assertEqual(job['permissions'], {'contents': 'read'})
        self.assertEqual(job['environment'], {'name': 'release-next', 'deployment': False})
        self.assertEqual(job['needs'], ['decide', 'resolve-nightly-cmux-tui-client'])
        selector = parse_expression(runs_on_text(job, self.job_name).removeprefix('${{').removesuffix('}}'))
        for owner, expected in (('manaflow-ai', CMUX_LINUX), ('fork', 'ubuntu-24.04')):
            for attempt in (1, 2):
                ctx = {**self.context, 'github.repository_owner': owner, 'github.run_attempt': attempt}
                with self.subTest(owner=owner, attempt=attempt):
                    self.assertEqual(evaluate(selector, ctx), expected)
        self.assertFalse(self.enabled(self.job_name, {'github.repository': 'fork/cmux'}))

    def test_automated_source_builds_reserve_and_special_dispatches_keep_their_path(self):
        self.assertTrue(self.enabled(self.job_name, {}))
        self.assertTrue(self.enabled(self.job_name, {'needs.decide.outputs.force': 'true'}))
        dispatch = {'github.event_name': 'workflow_dispatch', 'needs.decide.outputs.push_like': 'false'}
        self.assertFalse(self.enabled(self.job_name, dispatch))
        retry = {**dispatch, 'inputs.nightly_next_loop_retry': '1', 'needs.decide.outputs.push_like': 'true'}
        self.assertTrue(self.enabled(self.job_name, retry))
        self.assertFalse(self.enabled(self.job_name, {**retry, 'inputs.nightly_next_unsigned_run': '123'}))
        self.assertFalse(self.enabled(self.job_name, {'github.ref': 'refs/heads/main'}))
        admission = DOC['jobs'][self.job_name]
        self.assertEqual(admission['concurrency'], {
            'group': 'nightly-next-source-admission-${{ needs.resolve-nightly-cmux-tui-client.outputs.build_sha }}',
            'queue': 'max',
        })
        self.assertGreaterEqual(admission['timeout-minutes'], DOC['jobs']['nightly-next-one']['timeout-minutes'])

    def test_proof_skips_signing_and_retry_while_failed_admission_can_retry(self):
        for job in ('pick-nightly-next-signer', 'nightly-next-one'):
            for result, published, enabled in (
                ('success', '', True), ('success', 'true', False), ('failure', '', False), ('skipped', '', True),
            ):
                with self.subTest(job=job, result=result, published=published):
                    self.assertEqual(self.enabled(job, {
                        'needs.admit-nightly-next-source.result': result,
                        'needs.admit-nightly-next-source.outputs.published': published,
                    }), enabled)
        skipped_signer = {'needs.nightly-next-one.result': 'skipped'}
        self.assertTrue(self.enabled('retry-nightly-next', skipped_signer))
        self.assertFalse(self.enabled('retry-nightly-next', {
            **skipped_signer, 'needs.admit-nightly-next-source.outputs.published': 'true',
        }))

    def test_resolver_proof_skips_signer_pick(self):
        pick = 'pick-nightly-next-signer'
        self.assertIn(self.job_name, DOC['jobs'][pick]['needs'])
        skipped_admission = {'needs.admit-nightly-next-source.result': 'skipped'}
        self.assertTrue(self.enabled(pick, skipped_admission))
        for output in ('already_published', 'superseded'):
            with self.subTest(output=output):
                self.assertFalse(self.enabled(pick, {
                    **skipped_admission,
                    f'needs.resolve-nightly-cmux-tui-client.outputs.{output}': 'true',
                }))
        self.assertFalse(self.enabled(pick, {
            **skipped_admission, 'needs.resolve-nightly-cmux-tui-client.result': 'failure',
        }))

    def test_force_reserves_and_a_published_source_skips_the_wait(self):
        # RFD 0021: the reservation is per source, so a source already in the appcasts needs no wait; the proof
        # runs before acquire (and again after it). A forced build never skips. The proof during the wait is
        # tests/test_nightly_admission_stops_when_published.py's.
        step = next(s for s in DOC['jobs'][self.job_name]['steps'] if s.get('id') == 'acquire')
        with tempfile.TemporaryDirectory() as temp:
            helper = Path(temp) / 'python3'
            helper.write_text(
                '#!/bin/bash\nprintf "%s\\n" "$*" >> "$COMMANDS"\n'
                'if [[ "$1" == *nightly_next_same_sha.py ]]; then [[ "$PUBLISHED" == true ]]; exit; fi\n'
                '[[ "$2" != acquire || "$BLOCKED" != true ]]\n'
            )
            helper.chmod(0o755)
            scripts = Path(temp) / 'scripts' / 'ci'
            scripts.mkdir(parents=True)
            (scripts / 'timeout.sh').write_text('shift\nexec "$@"\n')
            cases = (
                ('false', 'false', 'true', 'published=true\n', ['proof', 'release']),
                ('false', 'false', 'false', 'attempt=2\n', ['proof', 'acquire', 'proof']),
                ('true', 'false', 'true', 'attempt=2\n', ['acquire']),
                ('false', 'true', 'false', '', ['proof', 'acquire']),
            )

            def run_one(idx_case):
                idx, (force, blocked, published, _expected, _actions) = idx_case
                output = Path(temp) / f'output-{idx}'
                commands = Path(temp) / f'commands-{idx}'
                output.write_text('')
                commands.write_text('')
                result = subprocess.run(['bash', '-c', step['run']], cwd=temp, capture_output=True, env={
                    **os.environ, 'PATH': f"{temp}:{os.environ['PATH']}", 'GITHUB_OUTPUT': str(output),
                    'COMMANDS': str(commands), 'FORCE_BUILD': force, 'BLOCKED': blocked,
                    'PUBLISHED': published, 'GITHUB_RUN_ATTEMPT': '2', 'BUILD_SHA': 'a' * 40,
                }, check=False, timeout=60)
                return result.returncode, output.read_text(), commands.read_text()

            if os.environ.get('TEST_NIGHTLY_TRUSTED_ROUTING_SERIAL') == '1' or _available_cpus() <= 1:
                outcomes = [run_one(item) for item in enumerate(cases)]
            else:
                with concurrent.futures.ThreadPoolExecutor(max_workers=min(len(cases), min(_available_cpus(), 4))) as ex:
                    outcomes = list(ex.map(run_one, enumerate(cases)))

            for (force, blocked, published, expected, actions), (rc, out_text, cmd_text) in zip(cases, outcomes):
                with self.subTest(force=force, blocked=blocked, published=published):
                    self.assertEqual(rc == 0, blocked == 'false')
                    self.assertEqual(out_text, expected)
                    calls = ['proof' if 'nightly_next_same_sha.py' in line else line.split()[1]
                             for line in cmd_text.splitlines()]
                    self.assertEqual(calls, actions)


class LightJobsOnCmuxLinux(unittest.TestCase):
    """The nightly's light jobs take our Linux pool (CMUX_LINUX), forks GitHub-hosted Ubuntu.

    await-nightly-tree-marker (bash, curl, python3) and the preparation jobs have no environment and no
    secret. No job reads a placement output and build-nightly-app places nothing."""

    LIGHT = ('prepare-nightly-variant-primary', 'prepare-nightly-variant', 'await-nightly-tree-marker')

    def runs_on(self, job, **changes):
        context = {'github.repository_owner': 'manaflow-ai', 'github.run_attempt': 1, **changes}
        source = runs_on_text(DOC['jobs'][job], job).removeprefix('${{').removesuffix('}}')
        return evaluate(parse_expression(source), context)

    def test_a_light_job_takes_cmux_linux(self):
        for job in self.LIGHT:
            for changes, expected in (({}, CMUX_LINUX), ({'github.run_attempt': 2}, CMUX_LINUX),
                                      ({'github.repository_owner': 'someone'}, 'ubuntu-24.04')):
                with self.subTest(job=job, changes=changes):
                    self.assertEqual(self.runs_on(job, **changes), expected)
            with self.subTest(job=job, reads='vars'):
                self.assertNotIn('vars.', runs_on_text(DOC['jobs'][job], job))

    def test_light_jobs_hold_no_environment_and_no_secret(self):
        for job in self.LIGHT:
            with self.subTest(job=job):
                self.assertNotIn('environment', DOC['jobs'][job])
                self.assertEqual(secret_names(DOC['jobs'][job]), set())
                self.assertNotIn('id-token', DOC['jobs'][job].get('permissions', {}))

    def test_the_build_job_places_nothing(self):
        build = DOC['jobs']['build-nightly-app']
        self.assertFalse([key for key in build['outputs'] if key.startswith('light_')])
        ids = {step.get('id') for step in build['steps']}
        self.assertFalse(ids & {'light-route-token', 'place-light-start', 'place-light'})
        self.assertFalse(any('light_mini' in runs_on_text(job, name) for name, job in DOC['jobs'].items()))
        self.assertFalse((ROOT / 'scripts/ci/nightly-steps/light-placement.sh').exists())


class MemoryHeavyJobsOffElasticSlots(unittest.TestCase):
    """The nightly App Store shelf never takes cmux-linux.

    Its cold build's acpmux rustc peaks at 12.9 GiB (cmux run 47004098296, CARGO_BUILD_JOBS=1), over the 8 GiB
    memory.max of a cmux-linux elastic slot (ovh-N-el-wK, hetzner-N-el-wK): job 143853692974 on ovh-2-el-w11 died
    there with rustc "signal: 9, SIGKILL". So it takes the reserved nightly label, which no elastic slot serves, on a
    rerun and a loop retry too, since cmux-linux can hand any attempt an elastic slot; a fork takes hosted Ubuntu
    (docs/ci/nightly-workflow-notes.md#note-52)."""

    def runs_on(self, job, **changes):
        context = {'github.repository_owner': 'manaflow-ai', 'github.run_attempt': 1, 'github.event_name': 'push',
                   **changes}
        source = runs_on_text(DOC['jobs'][job], job).removeprefix('${{').removesuffix('}}')
        return evaluate(parse_expression(source), context)

    def test_the_shelf_takes_the_reserved_label_on_every_attempt(self):
        for job in RESERVED_MEMORY_JOBS:
            for changes, expected in (({}, RESERVED_LINUX), ({'github.run_attempt': 2}, RESERVED_LINUX),
                                      ({'github.run_attempt': 3}, RESERVED_LINUX),
                                      ({'github.event_name': 'workflow_dispatch',
                                        'inputs.nightly_next_loop_retry': '46989580193'}, RESERVED_LINUX),
                                      ({'github.event_name': 'schedule'}, RESERVED_LINUX),
                                      ({'github.repository_owner': 'someone'}, 'ubuntu-24.04')):
                with self.subTest(job=job, changes=changes):
                    self.assertEqual(self.runs_on(job, **changes), expected)
            with self.subTest(job=job, reads='labels'):
                text = runs_on_text(DOC['jobs'][job], job)
                self.assertNotIn(CMUX_LINUX, text)
                self.assertNotIn('vars.', text)

    def test_the_shelf_holds_no_environment_and_no_secret(self):
        # The reserved label is the nightly's own, but this job carries nothing a slot could keep.
        for job in RESERVED_MEMORY_JOBS:
            with self.subTest(job=job):
                self.assertNotIn('environment', DOC['jobs'][job])
                self.assertEqual(secret_names(DOC['jobs'][job]), set())
                self.assertNotIn('id-token', DOC['jobs'][job].get('permissions', {}))


class CmuxTuiClientPrefetch(unittest.TestCase):
    """The cmux-tui client "Bundle the cmux-tui client" installs is fetched beside the compile into the
    cache that step reads, with the same manifest and checks, and joined before the install."""

    def test_the_prefetch_fetches_what_the_bundle_step_installs_into_its_cache(self):
        steps = DOC['jobs']['build-nightly-app']['steps']
        by_name = {step.get('name'): step for step in steps}
        fetch, bundle = by_name['Fetch the resolved cmux-tui tree companions'], by_name['Bundle the cmux-tui client']
        for key in ('CMUX_TUI_CLIENT_COMMIT', 'CMUX_TUI_CLIENT_CACHE'):
            with self.subTest(env=key):
                self.assertEqual(fetch['env'][key], bundle['env'][key])
        # GH_TOKEN would change how pin-cmux-tui.sh reads GitHub in the same step: only the prefetch gets it.
        self.assertNotIn('GH_TOKEN', fetch['env'])
        self.assertEqual(fetch['env']['PREFETCH_GH_TOKEN'], bundle['env']['GH_TOKEN'])
        # The prefetch never runs where the bundle step does not, nor before the tree is published.
        for condition in ("needs.decide.outputs.fast_build != 'true'", "needs.decide.outputs.build_only != 'true'"):
            self.assertIn(condition, fetch['if'])
            self.assertIn(condition, bundle['if'])
        self.assertIn("needs.resolve-nightly-cmux-tui-client.outputs.tree_pending != 'true'", fetch['if'])
        self.assertLess(steps.index(fetch), [step.get('name') for step in steps].index('Build nightly app (Release)'))
        prefetch = (ROOT / 'scripts/ci/nightly-steps/app-fetch-tree-companions.sh').read_text()
        install = (ROOT / 'scripts/ci/nightly-steps/app-bundle-cmux-tui-client.sh').read_text()
        for flag in ('--require-capability wireguard-hub', '--require-acpmux',
                     'https://files.cmux.com/cmux-tui/${'):
            with self.subTest(flag=flag):
                self.assertIn(flag, prefetch)
                self.assertIn(flag, install)
        self.assertIn('background_build.py start --state "$RUNNER_TEMP/nightly-helper-builds" cmux-tui-client', prefetch)
        join = install.index('background_build.py join --state "$state" cmux-tui-client')
        self.assertLess(join, install.index('./scripts/install-cmux-tui-client.sh'))
        # A failed prefetch drops its cache, so the install downloads everything itself.
        self.assertIn('rm -rf "${CMUX_TUI_CLIENT_CACHE:?}"', install[join:install.index('./scripts/install-cmux-tui-client.sh')])


class PrimaryPreparationOnFleetLinux(unittest.TestCase):
    """prepare-nightly-variant-primary runs on Linux: median 45 s on Linux against 202 s on a dedicated
    nightly Mac (download 49 s and upload 85 s on the Mac network)."""

    def test_the_fallback_leg_follows_the_primary(self):
        fallback = DOC['jobs']['prepare-nightly-variant']
        self.assertNotIn('light_linux_runner', runs_on_text(fallback, 'prepare-nightly-variant'))
        self.assertIn('prepare-nightly-variant-primary', fallback['needs'])



class DaemonBesideTheApp(unittest.TestCase):
    """build-nightly-remote-daemon (a Go cross-compile on Linux) builds while build-nightly-app compiles,
    not after it: its queue and build sat between the app and signing (Leo, 2026-10-31, on "the daemon
    built alongside the app": "just do whatever hurries all this stuff up"). Both take the run's build
    number from resolve-nightly-cmux-tui-client, so a re-run of only one of them (the owned-pool rescue
    re-runs the app's picker and its dependents) still names the same daemon assets."""

    def test_the_daemon_does_not_wait_for_the_app(self):
        daemon = DOC['jobs']['build-nightly-remote-daemon']
        self.assertNotIn('build-nightly-app', daemon['needs'])
        self.assertNotIn('needs.build-nightly-app', json.dumps(daemon))
        # It runs exactly when the app builds (and never for a build-only measurement).
        app_if = DOC['jobs']['build-nightly-app']['if']
        common_if, _, _ = app_if.partition(" && (!inputs.verify_xcode_27_2")
        self.assertTrue(daemon['if'].startswith(common_if), daemon['if'])
        self.assertIn("needs.decide.outputs.build_only != 'true'", daemon['if'])

    def test_one_build_number_for_the_app_and_the_daemon(self):
        jobs = DOC['jobs']
        resolve = jobs['resolve-nightly-cmux-tui-client']
        self.assertEqual(resolve['outputs']['daemon_build'], '${{ steps.daemon-build.outputs.build }}')
        step = next(step for step in resolve['steps'] if step.get('id') == 'daemon-build')
        self.assertIn('${GITHUB_RUN_ID}$(printf \'%02d\' "${GITHUB_RUN_ATTEMPT:-1}")', step['run'])
        source = '${{ needs.resolve-nightly-cmux-tui-client.outputs.daemon_build }}'
        metadata = next(step for step in jobs['build-nightly-app']['steps'] if step.get('id') == 'remote_daemon')
        # The step passes the resolver's build to its script (scripts/ci/nightly-steps/) through env.
        self.assertEqual(metadata['env']['RESOLVED_DAEMON_BUILD'], source)
        self.assertIn('build="${RESOLVED_DAEMON_BUILD}"', metadata['run'])
        self.assertNotIn('GITHUB_RUN_ATTEMPT', metadata['run'])
        build = next(step for step in jobs['build-nightly-remote-daemon']['steps']
                     if step['name'] == 'Build immutable SSH daemon assets once for every app variant')
        self.assertEqual(build['env']['BUILD'], source)
        # The same version formula as the app's step; verify_remote_daemon_release.py refuses a mismatch.
        self.assertIn('nightly_version.py marketing --track "$TRACK"', build['run'])
        self.assertIn('--next-base "$(python3 scripts/ci/nightly_version.py next-base)"', build['run'])

    def test_the_daemon_takes_the_helper_pick_else_the_owned_nightly_pool(self):
        # Nightlies never run on Blacksmith (user, Oct 30): run 41683652930 built the daemon on
        # blacksmith-32vcpu-ubuntu-2404 because the helper pick was empty. With no helper, NEXT's first
        # attempt takes the all-nightly reservation, and every other case our nightly-only pool.
        source = runs_on_text(DOC['jobs']['build-nightly-remote-daemon'], 'build-nightly-remote-daemon').removeprefix('${{').removesuffix('}}')
        mini = 'glaeda-side-std-xcode-26.6'
        base = {'github.repository_owner': 'manaflow-ai', 'github.repository': 'manaflow-ai/cmux',
                'github.ref': 'refs/heads/nightly-next', 'github.run_attempt': 1,
                'needs.decide.outputs.track': 'nightly-next',
                'vars.LINUX_RUNNER': 'blacksmith-32vcpu-ubuntu-2404',
                'vars.CI_NIGHTLY_ONLY_RUNNER': NIGHTLY_ONLY,
                'needs.pick-nightly-build-runner.outputs.attempt': '1',
                'needs.pick-nightly-build-runner.outputs.helper': mini,
                'needs.pick-nightly-build-runner.outputs.dedicated': 'glaeda-nightly-dedicated'}
        self.assertEqual(evaluate(parse_expression(source), base), mini)
        for changes in ({'needs.pick-nightly-build-runner.outputs.helper': ''},
                        {'needs.pick-nightly-build-runner.outputs.dedicated': mini},
                        {'github.run_attempt': 2},
                        {'github.ref': 'refs/heads/main', 'needs.decide.outputs.track': 'nightly'},
                        {'needs.pick-nightly-build-runner.outputs.helper': '', 'vars.CI_NIGHTLY_ONLY_RUNNER': ''}):
            with self.subTest(changes=changes):
                self.assertEqual(evaluate(parse_expression(source), {**base, **changes}), NIGHTLY_ONLY)
        self.assertNotIn('RUNNER_POOLS', source)
        self.assertNotIn('blacksmith', source)
        self.assertEqual(evaluate(parse_expression(source), {**base, 'github.repository_owner': 'fork'}), 'ubuntu-24.04')

    def test_the_daemon_attestation_takes_the_owned_nightly_pool_first(self):
        job = DOC['jobs']['attest-nightly-remote-daemon']
        source = runs_on_text(job, 'attest-nightly-remote-daemon').removeprefix('${{').removesuffix('}}')
        context = {'github.repository_owner': 'manaflow-ai', 'github.repository': 'manaflow-ai/cmux',
                   'github.ref': 'refs/heads/nightly-next', 'github.run_attempt': 1,
                   'vars.CI_NIGHTLY_ONLY_RUNNER': 'glaeda-nightly-only-m4pro'}
        self.assertEqual(evaluate(parse_expression(source), context), 'glaeda-nightly-only-m4pro')
        self.assertEqual(evaluate(parse_expression(source), {'github.repository_owner': 'fork'}), 'ubuntu-24.04')
        self.assertEqual(job['permissions'], {'contents': 'read', 'attestations': 'write', 'id-token': 'write'})

    def test_the_daemon_is_a_peer_the_app_build_stops_for(self):
        peers = workflow_jobs.resolve(DOC['jobs']['build-nightly-app']).env['NIGHTLY_PUBLISH_PEERS'].split()
        self.assertIn('build-nightly-remote-daemon', peers)


class PickerReRun(unittest.TestCase):
    """The owned-pool rescue and the nightly-next tick re-run pick-nightly-build-runner, and with it every job
    that needs it, so a re-run picks its runner fresh (repick_job() in cmux main's owned-pool rescue).
    That re-runs the Ghostty helper even after it succeeded, and an artifact name it already uploaded is
    refused unless the upload overwrites: without that, the rescue falls back to a re-run of failed jobs,
    which keeps attempt 1's stalled pick."""

    def test_the_ghostty_helper_s_uploads_overwrite(self):
        steps = DOC['jobs']['build-nightly-ghostty-cli-helper']['steps']
        uploads = [step for step in steps if 'actions/upload-artifact@' in str(step.get('uses', ''))]
        self.assertTrue(uploads)
        for step in uploads:
            self.assertIs(step['with'].get('overwrite'), True, step['with'].get('name'))

    def test_the_daemon_s_upload_overwrites(self):
        # It builds beside the app, so a picker re-run that rescues a stuck app build re-runs it after it succeeded.
        steps = DOC['jobs']['build-nightly-remote-daemon']['steps']
        uploads = [step for step in steps if 'actions/upload-artifact@' in str(step.get('uses', ''))]
        self.assertTrue(uploads)
        for step in uploads:
            self.assertIs(step['with'].get('overwrite'), True, step['with'].get('name'))

    def test_the_picker_s_own_marker_upload_overwrites(self):
        steps = DOC['jobs']['pick-nightly-build-runner']['steps']
        for step in steps:
            if 'actions/upload-artifact@' in str(step.get('uses', '')):
                self.assertIs(step['with'].get('overwrite'), True, step['with'].get('name'))


# Derived from nightly.yml (credentialed_control_jobs), not kept by hand: the hand list named three of the
# credentialed Linux controls, so a new one (a dispatcher with actions: write, a reporter with issues: write) took
# no route check. Each one's credential scope is pinned by name below.
CREDENTIALED_CONTROL_JOBS = tuple(sorted(credentialed_control_jobs(DOC)))
# Credentialed Linux-forked jobs whose route is a choice of its own, not the nightly-only pool. job -> why.
CONTROL_ROUTE_EXEMPT = {
    'promote-nightly-next': 'a main dispatch the signer refuses; ends on the owned nightly slot '
                            '(test_no_signing_job_reads_an_owned_runner_variable pins it)',
    'promote-nightly-next-acked': 'retired (if: false) twin of promote-nightly-next, same route',
}
# Credentialed Linux controls whose every manaflow-ai route is the nightly's reserved Linux label (RESERVED_LINUX), which
# no pull request job may name (tests/test_ci_nightly_labels_reserved.py): checked as the nightly-only pool is, every
# attempt and every RUNNER_POOLS value, forks on hosted Ubuntu. job -> why.
RESERVED_LINUX_CONTROLS: dict[str, str] = {
    # republish-nightly-deltas moved to HOSTED_SECRET_JOBS (#76134 lists it in HOSTED_TAIL_JOBS): every attempt
    # resolves to RESERVED_LINUX there (hosted_route).
    # #80259: retry-nightly-next mints the release App token on the reserved Linux control route, never a shared mini.
    'retry-nightly-next': 'dispatches the nightly-next retry with CMUX_RELEASE_APP_ID/KEY on the reserved Linux control pool',
}
CONTROL_SCOPES = {
    'attest-nightly-remote-daemon': ('permissions', {'contents': 'read', 'attestations': 'write', 'id-token': 'write'}),
    'route-visual-gate-nightly': ('environment', {'name': 'ci-routing-agent', 'deployment': False}),
    'published-in': ('permissions', {'contents': 'read', 'pull-requests': 'write'}),
    'supersede-queued-nightly-next': ('permissions', {'contents': 'read', 'actions': 'write'}),
}


def control_select(doc, job, pool='', attempt=1, owner='manaflow-ai', variable='', runs_on=None,
                   ref='refs/heads/nightly-next'):
    runs_on = runs_on_text(doc['jobs'][job], job) if runs_on is None else runs_on
    if not runs_on.strip().startswith('${{'):
        return runs_on.strip()
    source = runs_on.strip().removeprefix('${{').removesuffix('}}')
    return evaluate(parse_expression(source), {
        'github.repository_owner': owner, 'github.repository': f'{owner}/cmux',
        'github.ref': ref, 'needs.decide.outputs.track': 'nightly-next',
        'github.run_attempt': attempt, 'vars.RUNNER_POOLS': pool, 'vars.CI_NIGHTLY_ONLY_RUNNER': variable,
    })


def control_route_failures(doc):
    """Each credentialed control whose route can leave the nightly-only pool, with the reason."""
    failures = {}
    for job in sorted(credentialed_control_jobs(doc) - set(CONTROL_ROUTE_EXEMPT)):
        cells = workflow_jobs.runs_on_cells(doc['jobs'][job])
        if not cells:
            failures[job] = 'runs-on has a matrix value nothing resolves' if cells is None else 'no runs-on'
            continue
        for runs_on in cells:
            for needle in ('RUNNER_POOLS', 'blacksmith', 'LINUX_RUNNER'):
                if needle in runs_on and job not in failures:
                    failures[job] = f'runs-on reads {needle}'
            if job in failures:
                break
            # decide also runs on main and rc pushes; every ref takes the same owned route, so check all three.
            refs = ('refs/heads/nightly-next', 'refs/heads/main', 'refs/heads/rc') if job == 'decide' else ('refs/heads/nightly-next',)
            for ref in refs:
                expected = (CMUX_LINUX
                            if job in JIT_LINUX_JOBS or job in RESERVED_LINUX_CONTROLS
                            else NIGHTLY_ONLY)
                for pool in ('', '{}', '{"linux":"blacksmith-16vcpu-ubuntu-2404"}', '{"linux":"cmux-fleet-linux-x64"}'):
                    for attempt in (1, 2, 3):
                        for variable in ('', NIGHTLY_ONLY):
                            got = control_select(doc, job, pool, attempt, variable=variable, runs_on=runs_on, ref=ref)
                            if got != expected and job not in failures:
                                failures[job] = f'{ref} attempt {attempt} with RUNNER_POOLS={pool!r} takes {got!r}'
            got = control_select(doc, job, 'not json', owner='someone', runs_on=runs_on)
            if got != HOSTED and job not in failures:
                failures[job] = f'a fork takes {got!r}, not {HOSTED!r}'
    return failures


class CredentialedControls(unittest.TestCase):
    """Every credentialed Linux control (credentialed_control_jobs: a secret, an environment or a write token, outside
    the hosted secret jobs and the signer route) never reads RUNNER_POOLS or another Blacksmith route (nightlies never
    use Blacksmith): every attempt takes a reserved Nightly route, and a fork takes hosted Ubuntu."""

    def test_the_derived_set_holds_its_anchors(self):
        self.assertLessEqual(CONTROL_ANCHORS, set(CREDENTIALED_CONTROL_JOBS))
        # No stale exemption: each one is still a credentialed control, and still off the nightly-only pool.
        for job, reason in CONTROL_ROUTE_EXEMPT.items():
            with self.subTest(job=job):
                self.assertIn(job, CREDENTIALED_CONTROL_JOBS)
                self.assertTrue(reason.strip())
                self.assertTrue(runs_on_text(DOC['jobs'][job], job).endswith(f"|| '{NIGHTLY_SLOT}' }}}}"))
    def test_every_control_takes_our_nightly_pool_and_forks_take_hosted(self):
        self.assertEqual(control_route_failures(DOC), {})

    def test_a_new_credentialed_control_on_a_pool_route_fails(self):
        """A control split out with a write token on the pool route, which nobody lists."""
        pool = ("${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
                "fromJSON(vars.RUNNER_POOLS).linux || 'ubuntu-24.04' }}")
        hosted_fallback = ("${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
                           "github.run_attempt == 1 && vars.CI_NIGHTLY_ONLY_RUNNER || 'ubuntu-24.04' }}")
        for name, runs_on, extra in (
            ('comment-fixture-nightly', pool, {'permissions': {'contents': 'read', 'pull-requests': 'write'}}),
            ('dispatch-fixture-nightly', hosted_fallback, {'permissions': {'actions': 'write'}}),
            ('routing-fixture-nightly', hosted_fallback, {'environment': {'name': 'ci-routing-agent'}}),
            ('bracket-fixture-nightly', hosted_fallback,
             {'env': {'K': "${{ secrets[\"GLAEDA_ROUTE_APP_KEY\"] }}"}}),
        ):
            with self.subTest(job=name):
                doc = copy.deepcopy(DOC)
                doc['jobs'][name] = {'runs-on': runs_on, 'steps': [{'run': 'true'}], **extra}
                self.assertIn(name, credentialed_control_jobs(doc))
                self.assertEqual(set(control_route_failures(doc)), {name})

    def test_a_credentialed_control_whose_runner_comes_from_its_matrix_fails(self):
        """Codex: `runs-on: ${{ matrix.runner }}` hid a Linux job with issues: write from the raw-string read. Each
        matrix cell is a route; a matrix nothing resolves counts as a control and fails."""
        for name, strategy in (
            ('matrix-control-fixture-nightly', {'matrix': {'runner': ['ubuntu-24.04']}}),
            ('matrix-include-control-fixture-nightly', {'matrix': {'include': [{'runner': 'blacksmith-4vcpu-ubuntu-2404'}]}}),
            ('matrix-json-control-fixture-nightly', {'matrix': '${{ fromJSON(needs.decide.outputs.matrix) }}'}),
        ):
            with self.subTest(job=name):
                doc = copy.deepcopy(DOC)
                doc['jobs'][name] = {'runs-on': '${{ matrix.runner }}', 'strategy': strategy,
                                     'permissions': {'issues': 'write'}, 'steps': [{'run': 'true'}]}
                self.assertIn(name, credentialed_control_jobs(doc))
                self.assertEqual(set(control_route_failures(doc)), {name})

    def test_a_matrix_control_on_the_nightly_pool_stays_green(self):
        doc = copy.deepcopy(DOC)
        doc['jobs']['matrix-pool-control-fixture-nightly'] = {
            'runs-on': '${{ matrix.runner }}',
            'strategy': {'matrix': {'runner': [runs_on_text(DOC['jobs']['decide'], 'decide')]}},
            'permissions': {'issues': 'write'}, 'steps': [{'run': 'true'}]}
        self.assertIn('matrix-pool-control-fixture-nightly', credentialed_control_jobs(doc))
        self.assertEqual(control_route_failures(doc), {})

    def test_a_new_credentialed_control_on_the_nightly_pool_stays_green(self):
        """The positive half: a bracket-secret control on the nightly-only pool passes."""
        doc = copy.deepcopy(DOC)
        doc['jobs']['bracket-control-fixture-nightly'] = {
            'runs-on': runs_on_text(DOC['jobs']['decide'], 'decide'), 'steps': [{'run': 'true'}],
            'env': {'K': "${{ secrets['GLAEDA_ROUTE_APP_KEY'] }}"}}
        self.assertIn('bracket-control-fixture-nightly', credentialed_control_jobs(doc))
        self.assertEqual(control_route_failures(doc), {})

    def test_credential_permissions_remain_scoped_to_each_control(self):
        for job, (field, expected) in CONTROL_SCOPES.items():
            with self.subTest(job=job):
                # published-in left the nightly pool for the one-job JIT VM (HOSTED_SECRET_JOBS); its write token
                # stays scoped all the same.
                if job not in HOSTED_SECRET_JOBS:
                    self.assertIn(job, CREDENTIALED_CONTROL_JOBS)
                self.assertEqual(DOC['jobs'][job][field], expected)



def _available_cpus() -> int:
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = pathlib.Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, quota // period))
    except (OSError, ValueError):
        try:
            q = int(pathlib.Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us").read_text(encoding="utf-8").strip())
            p = int(pathlib.Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text(encoding="utf-8").strip())
            if q > 0 and p > 0:
                cpus = min(cpus, max(1, q // p))
        except (OSError, ValueError):
            pass
    return max(1, cpus)


@contextlib.contextmanager
def _managed_fork_pool(workers: int):
    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        yield pool
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: reaps terminated fork workers
        raise
    else:
        pool.close()
        pool.join()  # bounded: reaps finished fork workers


def _run_case_worker(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    stream = io.StringIO()
    runner = unittest.TextTestRunner(stream=stream, verbosity=1)
    result = runner.run(suite)
    failures = [(str(t), tb) for t, tb in result.failures]
    errors = [(str(t), tb) for t, tb in result.errors]
    return (result.testsRun, len(result.skipped), failures, errors)


def _run_parallel_or_main() -> None:
    if (
        len(sys.argv) != 1
        or os.environ.get('TEST_NIGHTLY_TRUSTED_ROUTING_SERIAL') == "1"
        or _available_cpus() <= 1
        or threading.active_count() != 1
        or multiprocessing.current_process().daemon
        or not hasattr(os, "fork")
    ):
        unittest.main()
        return

    loader = unittest.defaultTestLoader
    work = []
    for name, obj in list(globals().items()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
        ):
            for method_name in loader.getTestCaseNames(obj):
                work.append((name, method_name))

    if len(work) <= 1:
        unittest.main()
        return

    workers = min(len(work), min(_available_cpus(), 8))
    t0 = time.monotonic()
    total_run = 0
    total_skipped = 0
    all_failures = []
    all_errors = []
    with _managed_fork_pool(workers) as pool:
        for tests_run, skipped, failures, errors in pool.imap_unordered(_run_case_worker, work, chunksize=1):
            total_run += tests_run
            total_skipped += skipped
            all_failures.extend(failures)
            all_errors.extend(errors)

    elapsed = time.monotonic() - t0
    for kind, items in (("ERROR", all_errors), ("FAIL", all_failures)):
        for test_id, tb in items:
            sys.stderr.write("=" * 70 + "\n")
            sys.stderr.write(f"{kind}: {test_id}\n")
            sys.stderr.write("-" * 70 + "\n")
            sys.stderr.write(tb + "\n")
    sys.stderr.write("-" * 70 + "\n")
    sys.stderr.write(f"Ran {total_run} tests in {elapsed:.3f}s\n\n")
    if all_failures or all_errors:
        parts = []
        if all_failures:
            parts.append(f"failures={len(all_failures)}")
        if all_errors:
            parts.append(f"errors={len(all_errors)}")
        if total_skipped:
            parts.append(f"skipped={total_skipped}")
        sys.stderr.write(f"FAILED ({', '.join(parts)})\n")
        sys.exit(1)
    if total_skipped:
        sys.stderr.write(f"OK (skipped={total_skipped})\n")
    else:
        sys.stderr.write("OK\n")
    sys.exit(0)


if __name__ == '__main__':
    _run_parallel_or_main()
