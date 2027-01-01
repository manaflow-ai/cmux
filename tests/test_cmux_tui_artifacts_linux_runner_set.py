#!/usr/bin/env python3
"""Check the artifact workflow’s Linux routes and the tools its runners can use."""

from __future__ import annotations

import functools
import itertools
import json
import re
import sys
import unittest
from pathlib import Path

import yaml

_BASE_LOADER = getattr(yaml, "CBaseLoader", yaml.BaseLoader)
_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


@functools.lru_cache(maxsize=8)
def _load_base_cached(path_str: str, mtime_ns: int, size: int) -> dict:
    return yaml.load(Path(path_str).read_text(encoding="utf-8"), Loader=_BASE_LOADER)


def _load_base(path: Path) -> dict:
    st = path.stat()
    return _load_base_cached(str(path), st.st_mtime_ns, st.st_size)
sys.path.insert(0, str(Path(__file__).resolve().parent)); import fork_pool; fork_pool.install()  # noqa: E402,E702  (RFD 0272: reads the fork pool pick as its GitHub-hosted label)

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))

from blacksmith_linux_sizes import RUNNERS, failover_label, size_label  # noqa: E402
from runs_on_labels import pool_members, resolve_labels, without_fork_branch  # noqa: E402
import workflow_jobs  # noqa: E402

WORKFLOW = ROOT / ".github" / "workflows" / "cmux-tui-artifacts.yml"
BIG = "blacksmith-32vcpu-ubuntu-2404"
SMALL = "blacksmith-16vcpu-ubuntu-2404"


PERSISTENT = "cmux-linux"

def blacksmith_set(job: str) -> set[str]:
    """Members of the pools selected for this job's size and failover."""
    labels = (size_label(WORKFLOW.name, job), failover_label(WORKFLOW.name, job))
    return {member for label in labels for member in pool_members(pool_for_label(label))}


def pool_for_label(label: str) -> str:
    """The declared pool corresponding to a measured Blacksmith label."""
    return f"linux_{re.search(r'[0-9]+', label).group()}"


# cmux#79936: a busy job first reads its per-job split label, `fromJSON(vars.CI_LINUX_SPLIT || '{}')['wf/job'] ||`.
# The repository leaves CI_LINUX_SPLIT unset (as the overrides above), so the read is null and the route goes on to what
# follows it; the evaluator cannot read a subscript, so the unset read is folded out here.
SPLIT_READ = re.compile(r"fromJSON\(vars\.CI_LINUX_SPLIT \|\| '\{\}'\)\['[^']*'\] \|\| ")


def readable(runs_on: str) -> str:
    return SPLIT_READ.sub("", runs_on)


def resolved(runs_on: str, owner: str, linux_runner: str, overflow: str, trusted: str,
             darwin_cross: str = "") -> set[str]:
    """Resolve the route through RUNNER_POOLS, keeping picker contexts silent."""
    return resolve_labels(
        readable(runs_on),
        owner=owner,
        variables={
            "LINUX_RUNNER": [linux_runner],
            "CI_CLOUD_OVERFLOW_SAVED": [overflow],
            "CI_TRUSTED_RUNNER": [trusted],
            "LINUX_RUNNER_DARWIN_CROSS": [darwin_cross],
            **UNSET_ROUTE_VARIABLES,
        },
        silent=("needs",),
    )
# A non-Blacksmith Linux pool LINUX_RUNNER may name (the GCP pool, say).
POOL = "gcp-linux-pool"
# The overflow switch writes GitHub-hosted Ubuntu into LINUX_RUNNER when it fails over.
HOSTED = "ubuntu-24.04"
# The one job with its own override: the Darwin cross-compile shadow.
DARWIN_CROSS_JOB = "macos-cross-shadow"
DARWIN_CROSS = "darwin-cross-pool"
# The darwin cross build lane (cmuxterm-hq build-fleet/swift-linux-builder/lane-build-runners).
DARWIN_CROSS_HOST = "cmux-need-l"
# The remaining nightly publication jobs take this label on their first attempt.
NIGHTLY = "cmux-need-xl"
# The JIT-only nightly label (#47905) runs trusted jobs in isolated one-job VMs.
NIGHTLY_JIT = "cmux-need-secret-nightly"
# R2 writers and release-alias signers share the isolated credentialed deploy route.
DEPLOY = "cmux-need-secret-deploy"
DEPLOY_JOBS = {"mark-tree-commits", "publish", "publish-try-mac-live"}
# Every x64 pool leads with our own one-job fleet label (#47803); its Blacksmith members follow in size order.
FLEET = "cmux-fleet-linux-x64"
LANE_BUILD = "cmux-need-l"
LINUX_LABEL_JOBS = {"tree-preflight", "tree-owner-wait", "darwin-fallback-plan", "cmux-next-daemon-tests"}
# The one-label tail scripts/ci/one_linux_label.py writes (Leo, 2026-11-20: "Just send it somewhere"): after its fork
# branch, every own-branch run takes cmux-linux.
ONE_LABEL_TAIL = "|| 'cmux-linux' }}"


def one_label(name: str, runs_on: str) -> bool:
    return name in LINUX_LABEL_JOBS or runs_on.rstrip().endswith(ONE_LABEL_TAIL)
# publish left the nightly pin for its Blacksmith size (run 47627694623, 2026-12-06: its runner on
# cmux-need-xl was lost 17 min in after every leg was green); it holds only R2 credentials.
NIGHTLY_TREE_JOBS = ("publish-tree",)
# Credentialed jobs whose runs-on line is marked `# frozen-label:` (tests/test_ci_linux_overflow_switch_read.py):
# pinned to one Blacksmith label on purpose, so the overflow switch does not move them.
FROZEN_LABEL_JOBS = DEPLOY_JOBS
# RFD 0021 route by need: the essential nightly controls take the same nightly pin, so no essential nightly job
# shares a label with PR lanes (no PR job may ask for it: tests/test_ci_nightly_labels_reserved.py).
NIGHTLY_CONTROL_JOBS = ("reject-untrusted-pin-ref", "push-gate", "tree-preflight", "tree-owner-wait",
                        "darwin-fallback-plan", "darwin-fallback-plan-intel", "verify-publish",
                        "adopt-commit-manifest", "verify-cdn-publication",
                        # #72187: a compile red ends the Linux legs' wait, and a lost leg's retry plan, on the same pin.
                        "stop-linux-legs-on-compile-red", "linux-retry-plan",
                        # Moved off cmux-need-secret-nightly onto cmux-need-xl: daemon-tests peaks at 47.5-62.5 GiB
                        # and poisoned match_need for Nightly Next secret jobs; watchers hold no release signing keys.
                        "cmux-next-daemon-tests", "queued-leg-watch", "clear-linux-cross")
# Trunk runs go ahead of pull request jobs (Leo, 2026-12-05: "fix it then"; nightly-next sat 17 commits behind while
# feat-cmux-next's keep-feat-channel and supersede-feat-runs queued 25-31 min on cmux-linux behind PR gate jobs). Every
# other one-label job of this workflow takes the same nightly pin; a re-run and any other branch keep cmux-linux.
NIGHTLY_TAIL_JOBS = ("fixit-handoff", "record-input-pass", "publish-ref-notice", "sentry-dsyms",
                     "rerun-deferred-commits", "publish-windows", "publish-tree-windows", "publish-tree-tested",
                     "request-team-signed-tree", "keep-feat-channel", "point-feat-channel", "point-windows-channel",
                     "sweep-commit-manifests", "sweep-pending-tree-notify", "sign-nightly-linux-release",
                     "point-machine-channel", "point-mac-live-channel", "request-image-roll", "request-nightly-next",
                     "notify-unpublished-tree", "drop-build-artifacts")
NIGHTLY_PINNED_JOBS = NIGHTLY_TREE_JOBS + NIGHTLY_CONTROL_JOBS + NIGHTLY_TAIL_JOBS
# Rerun-only repair of a non-required check that uses the shared pool on every ref (none since clear-linux-cross took
# the trunk JIT arm).
SHARED_POOL_DIAGNOSTICS: set[str] = set()
# #75673: the nightly path's pin is the nightly label itself on every attempt (the workflow reads no override).
# The release path (release-next and each rc/* cut, cmux#80049 and #80094) takes the same pin.
NIGHTLY_REFS = ("(github.event_name == 'workflow_dispatch' || github.ref == 'refs/heads/nightly-next' "
                "|| github.ref == 'refs/heads/feat-cmux-next' || github.ref == 'refs/heads/release-next' "
                "|| startsWith(github.ref, 'refs/heads/rc/'))")
NIGHTLY_ARM = NIGHTLY_REFS + " && 'cmux-need-xl' || "
# #75561: a compound cmux-linux route reads the Linux overflow switch ahead of its one label.
OVERFLOW_READ = "vars.CI_OVERFLOW_LINUX || "
# Runner variables these routes read that the repository leaves unset: the overrides (#75617) and the overflow
# switch (#75561). Unset, each route takes the label the tests below name.
UNSET_ROUTE_VARIABLES = {"CMUX_TUI_NIGHTLY_RUNNER": [""], "CMUX_TUI_PUBLISH_RUNNER": [""], "CI_OVERFLOW_LINUX": [""]}
# cmux_next_ daemon tests: a nightly rerun leaves the pool that failed it (#64136), and the push that saves the test
# target follows the overflow switch to where pr-pipeline.yml's linux job restores it (scripts/ci/cmux-tui-test-target.sh).
# #66718: the nightly path takes the nightly's one-job JIT VM on every attempt (a cmux-linux slot's 14 GiB OOMs it).
NIGHTLY_JIT_ARM = NIGHTLY_REFS + " && 'cmux-need-secret-nightly' || "
OVERFLOW_RECORD = '{"probe":"blacksmith-4vcpu-ubuntu-2404"}'
# The short jobs that sat queued on 2026-10-30; each must stay in the set.
SHORT_JOBS = (
    "reject-untrusted-pin-ref",
    "tree-preflight",
    "tree-owner-wait",
    "darwin-fallback-plan",
    "publish-ref-notice",
    "sentry-dsyms",
    "publish-tree-tested",
    "point-feat-channel",
    "point-machine-channel",
    "mark-tree-commits",
    "request-nightly-next",
    "notify-unpublished-tree",
)
LINUX_RUNNER_VALUES = (
    "",
    "blacksmith-2vcpu-ubuntu-2404",
    "blacksmith-4vcpu-ubuntu-2404",
    SMALL,
    BIG,
    POOL,
    HOSTED,
)
TRUSTED_RUNNER_VALUES = ("", "ubuntu-24.04", "blacksmith-4vcpu-ubuntu-2404")
# The one job outside this workflow's measured sizes on purpose: a ~20 s decision, before any
# job takes a preflight-sized runner, whether a lane-branch push is superseded. It reads the
# one-minute control pool, RUNNER_POOLS.linux_2 (tests/test_cmux_tui_superseded_gate.py pins it).
HOSTED_GATE_JOBS = ("push-gate",)
# This controller pin has a fork-hosted arm, yet the manaflow-ai route belongs to the controller host,
# outside the measured Linux size pools.
CONTROL_HOST_JOBS = ("compile-check-fleet",)
# Mac jobs of this workflow, as .github/runners.json `macos_jobs` declares them. compile-check-fleet (#72187, #72981)
# holds the gateway Mac; only its fork branch names ubuntu-24.04, which a manaflow-ai run never takes, so it is no
# Linux route and has no Blacksmith Linux size.
MAC_JOBS = frozenset(key.split("#", 1)[1] for key in json.loads(RUNNERS.read_text(encoding="utf-8"))["macos_jobs"]
                     if key.startswith(f"{WORKFLOW.name}#"))


def linux_routes() -> list[tuple[str, str]]:
    """(job, route) for every Linux route: each matrix cell of a runs-on (`${{ matrix.runner }}` read as its
    values) is a route of its own. A runs-on with a matrix value nothing resolves fails, never drops out."""
    routes = []
    for name, job in _load_base(WORKFLOW)["jobs"].items():
        cells = workflow_jobs.runs_on_cells(job)
        if cells is None:
            raise AssertionError(f"{WORKFLOW.name}#{name}: runs-on has a matrix value nothing resolves")
        if name in HOSTED_GATE_JOBS or name in CONTROL_HOST_JOBS or name in MAC_JOBS:
            continue
        routes.extend((name, runs_on) for runs_on in cells if "ubuntu" in runs_on)
    return routes


def context(owner: str, linux_runner: str, overflow: str, trusted: str, darwin_cross: str = "") -> dict:
    return {
        "github.repository_owner": owner,
        "github.repository": f"{owner}/cmux",
        "github.event_name": "push",
        "github.ref": "refs/heads/feat-cmux-next",
        "github.run_attempt": 1,
        "vars.LINUX_RUNNER": linux_runner,
        "vars.CI_CLOUD_OVERFLOW_SAVED": overflow,
        "vars.CI_TRUSTED_RUNNER": trusted,
        "vars.LINUX_RUNNER_DARWIN_CROSS": darwin_cross,
    }


class CmuxTuiArtifactsLinuxRunnerSetTest(unittest.TestCase):
    def test_tree_jobs_use_the_linux_label(self) -> None:
        jobs = yaml.load(WORKFLOW.read_text(encoding="utf-8"), Loader=_SAFE_LOADER)["jobs"]
        for job in sorted(LINUX_LABEL_JOBS):
            with self.subTest(job=job):
                arm = (NIGHTLY_ARM if job in NIGHTLY_CONTROL_JOBS
                       else NIGHTLY_JIT_ARM if job in NIGHTLY_JIT_JOBS else "")
                self.assertEqual(jobs[job]["runs-on"].replace(OVERFLOW_READ, ""),
                                 "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || " + arm + "'cmux-linux' }}")
        for job in ("build", "build-linux"):
            with self.subTest(job=job):
                self.assertEqual(jobs[job]["with"]["linux_runner"], "cmux-linux")

    def test_package_jobs_keep_their_fork_routes(self) -> None:
        package = WORKFLOW.with_name("cmux-tui-build-package.yml")
        jobs = yaml.load(package.read_text(encoding="utf-8"), Loader=_SAFE_LOADER)["jobs"]
        targets = next(step for step in jobs["plan-build"]["steps"] if step.get("id") == "targets")
        # plan-build and package take the nightly's label on attempt 1 when a nightly-path caller says so (RFD 0021).
        pin = "inputs.nightly_runner && 'cmux-need-xl' || "
        for expr, arm in ((jobs["plan-build"]["runs-on"], pin), (jobs["package"]["runs-on"], pin)):
            with self.subTest(expression=expr):
                self.assertEqual(expr.replace(OVERFLOW_READ, ""), "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || " + arm +
                                 "github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name "
                                 "!= github.repository && 'ubuntu-24.04' || 'cmux-linux' " + "}}")
        self.assertEqual(
            targets["env"]["LINUX_RUNNER"],
            "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
            "github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name != github.repository "
            "&& 'ubuntu-24.04' || github.ref != 'refs/heads/nightly-next' && vars.CI_OVERFLOW_LINUX && "
            "vars.CI_OVERFLOW_LINUX_L || 'cmux-linux' }}",
        )

    def test_the_short_jobs_are_linux_jobs_of_this_workflow(self) -> None:
        names = {name for name, _ in linux_routes()}
        for name in SHORT_JOBS:
            with self.subTest(job=name):
                self.assertIn(name, names)

    def test_every_linux_job_resolves_into_the_shared_set(self) -> None:
        routes = linux_routes()
        for (name, runs_on), linux_runner, overflow, trusted in itertools.product(
            routes, LINUX_RUNNER_VALUES, ("", OVERFLOW_RECORD), TRUSTED_RUNNER_VALUES
        ):
            labels = resolved(without_fork_branch(runs_on), "manaflow-ai", linux_runner, overflow, trusted)
            if name in DEPLOY_JOBS:
                with self.subTest(job=name):
                    self.assertEqual(labels, {DEPLOY})
                continue
            if one_label(name, runs_on):
                with self.subTest(job=name):
                    # A nightly tree job's nightly pin keeps its place before the one label.
                    expected = {"cmux-linux"}
                    if name in NIGHTLY_PINNED_JOBS:
                        expected.add(NIGHTLY)
                    if name in DEPLOY_JOBS:
                        expected.add(DEPLOY)
                    self.assertEqual(labels, expected)
                continue
            allowed = (blacksmith_set(name) | ({linux_runner} if linux_runner in (POOL, HOSTED) else set())
                       # #64561 pins the shadow cross build to the lane build VM by label.
                       | ({LANE_BUILD} if name == DARWIN_CROSS_JOB else set())
                       | ({PERSISTENT} if runs_on.rstrip().endswith(f"'{PERSISTENT}' }}}}") else set())
                       | ({NIGHTLY} if name in NIGHTLY_PINNED_JOBS else set())
                       | ({DEPLOY} if name in DEPLOY_JOBS else set()))
            with self.subTest(job=name, linux_runner=linux_runner, overflow=bool(overflow), trusted=trusted):
                self.assertTrue(labels <= allowed, labels - allowed)
                self.assertNotIn(NIGHTLY_JIT, labels)


    def test_the_overflow_switch_moves_every_linux_job_to_the_other_size(self) -> None:
        for name, runs_on in linux_routes():
            if one_label(name, runs_on):
                continue
            # A write-token job reads only the ephemeral_only linux_4 pool, whose own next member is its overflow
            # (tests/test_ci_ephemeral_pool_readers.py); the switch does not move it.
            if "CI_CLOUD_OVERFLOW_SAVED" not in runs_on and runs_on.rstrip().endswith("fromJSON(vars.RUNNER_POOLS).linux_4 }}"):
                continue
            if name in FROZEN_LABEL_JOBS:
                continue
            # The persistent pool is one label; there is no other Blacksmith size to move to.
            if runs_on.rstrip().endswith(f"'{PERSISTENT}' }}}}"):
                continue
            # A host pin (the darwin cross build lane) names its host, not a size: nothing to move.
            if runs_on.rstrip().endswith(f"'{DARWIN_CROSS_HOST}' }}}}"):
                continue
            for linux_runner in ("", "blacksmith-4vcpu-ubuntu-2404", SMALL):
                with self.subTest(job=name, linux_runner=linux_runner):
                    size = size_label(WORKFLOW.name, name)
                    failover = failover_label(WORKFLOW.name, name)
                    size_pool = pool_for_label(size)
                    failover_pool = pool_for_label(failover)
                    self.assertIn(f"fromJSON(vars.RUNNER_POOLS).{size_pool}", runs_on)
                    self.assertIn(f"fromJSON(vars.RUNNER_POOLS).{failover_pool}", runs_on)
                    self.assertIn(size, resolved(runs_on, "manaflow-ai", linux_runner, "", ""))
                    self.assertIn(failover, resolved(runs_on, "manaflow-ai", linux_runner, OVERFLOW_RECORD, ""))
                    self.assertEqual([m for m in pool_members(size_pool) if m != FLEET][0], size)
                    self.assertEqual([m for m in pool_members(failover_pool) if m != FLEET][0], failover)

    def test_frozen_label_jobs_carry_the_marker(self) -> None:
        lines = WORKFLOW.read_text(encoding="utf-8").splitlines()
        for name in sorted(FROZEN_LABEL_JOBS):
            with self.subTest(job=name):
                start = lines.index(f"  {name}:")
                runs_on = next(line for line in lines[start:] if line.lstrip().startswith("runs-on:"))
                self.assertIn("# frozen-label:", runs_on)

    def test_only_the_darwin_cross_shadow_pins_the_cross_build_lane(self) -> None:
        # linux-pickers-gone (host pins): the shadow names the lane's label, not vars.LINUX_RUNNER_DARWIN_CROSS.
        for name, runs_on in linux_routes():
            with self.subTest(job=name):
                self.assertNotIn("LINUX_RUNNER_DARWIN_CROSS", runs_on)
                labels = resolved(runs_on, "manaflow-ai", "", "", "")
                if name == DARWIN_CROSS_JOB:
                    self.assertIn(DARWIN_CROSS_HOST, labels)
                    self.assertNotIn("cmux-linux", labels)
                else:
                    self.assertNotIn(DARWIN_CROSS_HOST, labels)

    def test_the_nightly_path_takes_the_owned_pool_first(self) -> None:
        # The tree request and publication jobs use the nightly runners on their first attempt.
        pinned = set(NIGHTLY_PINNED_JOBS) | DEPLOY_JOBS
        routes = [(WORKFLOW.name, name, runs_on) for name, runs_on in linux_routes() if name in pinned]
        self.assertEqual({name for _, name, _ in routes}, pinned - set(HOSTED_GATE_JOBS))
        own = len(routes)
        request = "cmux-tui-tree-request.yml"
        jobs = _load_base(WORKFLOW.parent / request)["jobs"]
        routes.extend((request, name, job["runs-on"]) for name, job in jobs.items()
                      if "vars.LINUX_RUNNER" in str(job.get("runs-on", ""))
                      or str(job.get("runs-on", "")).rstrip().endswith(ONE_LABEL_TAIL))
        self.assertGreater(len(routes), own, "the tree request's routes are read too")
        nightly = {"event": "'push'", "ref": "'refs/heads/feat-cmux-next'", "attempt": "1"}
        cases = (
            ("feat-cmux-next push", nightly, NIGHTLY),
            ("nightly-next push", {**nightly, "ref": "'refs/heads/nightly-next'"}, NIGHTLY),
            ("dispatch", {**nightly, "event": "'workflow_dispatch'", "ref": "'refs/heads/feat-cmux-next'"}, NIGHTLY),
            ("re-run", {**nightly, "attempt": "2"}, NIGHTLY),
            ("lane push", {**nightly, "ref": "'refs/heads/lane/x'"}, None),
        )
        for workflow, name, runs_on in routes:
            for case, values, owned in cases:
                if workflow == "cmux-tui-tree-request.yml" and case in ("lane push", "feat-cmux-next push"):
                    continue  # it runs only as a feat-cmux-next dispatch
                text = without_fork_branch(runs_on).replace("github.run_attempt", values["attempt"])
                text = text.replace("github.event_name", values["event"])
                text = re.sub(r"\bgithub\.ref\b", values["ref"], text)
                text = text.replace("github.workflow_ref",
                                    "'manaflow-ai/cmux/.github/workflows/cmux-tui-artifacts.yml@refs/heads/x'")
                for linux_runner in LINUX_RUNNER_VALUES:
                    labels = resolve_labels(readable(text), owner="manaflow-ai", silent=("needs", "inputs"), variables={
                        "LINUX_RUNNER": [linux_runner], "CI_CLOUD_OVERFLOW_SAVED": [""], **UNSET_ROUTE_VARIABLES})
                    with self.subTest(workflow=workflow, job=name, case=case, linux_runner=linux_runner):
                        if owned:
                            expected = DEPLOY if workflow == WORKFLOW.name and name in DEPLOY_JOBS else owned
                            self.assertEqual(labels, {expected})
                        else:
                            self.assertFalse(labels & {"cmux-need-l", NIGHTLY, NIGHTLY_JIT}, labels)

    def test_no_trunk_job_shares_the_pr_label(self) -> None:
        # A one-label job without the trunk pin queues a feat-cmux-next or nightly-next run behind every PR job.
        for name, runs_on in linux_routes():
            if not runs_on.rstrip().endswith(ONE_LABEL_TAIL):
                continue
            with self.subTest(job=name):
                if name in SHARED_POOL_DIAGNOSTICS:
                    self.assertEqual(resolved(runs_on, "manaflow-ai", "", "", ""), {"cmux-linux"})
                elif name in DEPLOY_JOBS:
                    self.assertIn(DEPLOY, runs_on)
                else:
                    self.assertIn(NIGHTLY_ARM, runs_on)
                    self.assertIn(name, NIGHTLY_PINNED_JOBS)

    def test_a_fork_keeps_github_hosted_ubuntu(self) -> None:
        for name, runs_on in linux_routes():
            with self.subTest(job=name):
                self.assertEqual(resolved(runs_on, "someone-else", "", "", ""), {"ubuntu-24.04"})


# The routes that can name an owned self-hosted Linux label whose runner user has no sudo:
# cmux-need-l, the build-lane runners on the GCP agent lanes (cmuxterm-hq
# build-fleet/swift-linux-builder/lane-build-runners). LINUX_BUILD_RUNNER and LINUX_RUNNER_DARWIN_CROSS name it,
# and a matrix runner carries it in the workflows that read those variables.
OWNED_ROUTE = re.compile(
    r"vars\.(?:LINUX_BUILD_RUNNER|LINUX_RUNNER_DARWIN_CROSS|CMUX_TUI_GATE_RUNNER)\b"
    r"|inputs\.linux(?:_build)?_runner\b"
    r"|needs\.[\w-]+\.outputs\.[\w-]*runner\b"
    r"|'cmux-need-l'"
)
SUDO = re.compile(r"(?<![\w-])sudo(?![\w-])")
APT_INSTALL = re.compile(r"\bapt(?:-get)?\s+(?:[^|;&\n]*\s)?install\b")


def shell_code_only(script: str) -> str:
    """script with its comments and quoted text blanked, so only what the shell runs is left.

    An unquoted # that starts a word begins a comment to the end of the line; text in single quotes
    and literal text in double quotes is data (an echo's message), except a $( ... ) inside double
    quotes, which the shell runs. Blanked characters become spaces and newlines stay, so lines and
    columns still match the script's.
    """
    out = []
    stack = ["code"]
    i, n = 0, len(script)
    while i < n:
        c = script[i]
        state = stack[-1]
        if state == "comment":
            if c == "\n":
                stack.pop()
                out.append(c)
            else:
                out.append(" ")
            i += 1
            continue
        if state == "sq":
            if c == "'":
                stack.pop()
            out.append(c if c in "'\n" else " ")
            i += 1
            continue
        if state == "dq":
            if c == "\\" and i + 1 < n:
                out.append(" " + ("\n" if script[i + 1] == "\n" else " "))
                i += 2
                continue
            if c == '"':
                stack.pop()
                out.append(c)
            elif script.startswith("$(", i):
                stack.append("code")
                out.append("$(")
                i += 2
                continue
            else:
                out.append(c if c == "\n" else " ")
            i += 1
            continue
        # code
        if c == "\\" and i + 1 < n:
            out.append(script[i : i + 2])
            i += 2
            continue
        if c == "#" and (i == 0 or script[i - 1] in " \t\n;|&()"):
            stack.append("comment")
            out.append(" ")
        elif c == "'":
            stack.append("sq")
            out.append(c)
        elif c == '"':
            stack.append("dq")
            out.append(c)
        elif c == "(":
            stack.append("code")
            out.append(c)
        elif c == ")":
            if len(stack) > 1:
                stack.pop()
            out.append(c)
        else:
            out.append(c)
        i += 1
    return "".join(out)


def sudo_without_n(code_line: str) -> list[str]:
    """The sudo invocations in a shell_code_only line that do not pass -n first."""
    return [
        code_line[match.start():].strip()
        for match in SUDO.finditer(code_line)
        if not code_line[match.end():].lstrip().startswith("-n")
    ]


def owned_routable_jobs() -> list[tuple[str, str, dict]]:
    """(workflow, job, body) for every job whose runs-on can resolve to an owned label."""
    found = []
    for path in sorted((ROOT / ".github" / "workflows").glob("*.yml")):
        text = path.read_text(encoding="utf-8")
        artifact_workflow = path.name in (WORKFLOW.name, "cmux-tui-build-package.yml")
        if not (OWNED_ROUTE.search(text) or (artifact_workflow and "cmux-linux" in text)):
            continue
        for name, job in workflow_jobs.jobs(path).items():
            runs_on = workflow_jobs.runs_on(job)
            if OWNED_ROUTE.search(runs_on) or "matrix." in runs_on or (artifact_workflow and "cmux-linux" in runs_on):
                found.append((path.name, name, job))
    return found


class OwnedRunnerNeedsNoPasswordTest(unittest.TestCase):
    """A job that can land on an owned runner never asks sudo for a password.

    On 2026-11-18 LINUX_BUILD_RUNNER named cmux-need-l and every musl leg of run 44363923089
    died in its first step, `sudo apt-get install ... musl-tools`, with "sudo: a password is required": that
    label's runner user has no sudo. Such a job installs packages through scripts/ci/apt-ensure.sh (nothing
    to do when the image has them; `sudo -n` otherwise, failing at once with the packages to provision), and
    any other sudo it runs is `sudo -n`. A step only GitHub-hosted runners take is exempt.
    """

    def test_the_musl_legs_are_found(self) -> None:
        names = {(workflow, job) for workflow, job, _ in owned_routable_jobs()}
        self.assertIn(("cmux-tui-build-package.yml", "build"), names)
        self.assertIn(("cmux-tui-artifacts.yml", DARWIN_CROSS_JOB), names)

    def test_no_password_prompt_on_an_owned_route(self) -> None:
        for workflow, name, job in owned_routable_jobs():
            for step in job.get("steps") or []:
                run = step.get("run")
                if not isinstance(run, str) or "github-hosted" in str(step.get("if", "")):
                    continue
                for line, code in zip(run.splitlines(), shell_code_only(run).splitlines()):
                    with self.subTest(workflow=workflow, job=name, step=step.get("name"), line=line.strip()):
                        self.assertIsNone(
                            APT_INSTALL.search(code),
                            "install packages with scripts/ci/apt-ensure.sh PACKAGE..., not apt-get install",
                        )
                        self.assertEqual(sudo_without_n(code), [], "use sudo -n")

    def test_the_detector_flags_the_failing_step(self) -> None:
        self.assertTrue(APT_INSTALL.search("sudo apt-get install -y binutils clang musl-tools"))
        self.assertTrue(APT_INSTALL.search("sudo apt-get -o DPkg::Lock::Timeout=300 install -y zsh"))
        self.assertIsNone(APT_INSTALL.search("bash scripts/ci/apt-ensure.sh musl-tools"))

        def flagged(script: str) -> list[str]:
            return [hit for line in shell_code_only(script).splitlines() for hit in sudo_without_n(line)]

        # sudo run as a command without -n is flagged, wherever the shell runs it
        self.assertTrue(flagged("sudo apt-get update"))
        self.assertTrue(flagged("x && sudo sysctl -w kernel.foo=0"))
        self.assertTrue(flagged('v="$(sudo cat /etc/shadow)"'))
        self.assertTrue(flagged("v=$(sudo cat /etc/shadow)"))
        self.assertTrue(flagged("true; sudo true # sudo -n later"))
        # sudo -n, and the word sudo in a comment or a message, is not
        self.assertFalse(flagged("sudo -n true"))
        self.assertFalse(flagged('if sudo -n true 2>/dev/null; then sudo -n sysctl -w k=0; fi'))
        self.assertFalse(flagged("# sudo only where the probe fails and sudo needs no password"))
        self.assertFalse(flagged('  # owned runner user has none ("sudo: a password is required").'))
        self.assertFalse(flagged('echo "::error::runner has no passwordless sudo: set it up"'))
        self.assertFalse(flagged("echo 'sudo apt-get install is not allowed'"))
        self.assertFalse(flagged('echo "multi-line\nsudo text"\nsudo -n true'))
        self.assertFalse(flagged('[ "$(cat "$f")" != 0 ] && sudo -n true'))
        self.assertTrue(OWNED_ROUTE.search("${{ needs.route.outputs.runner }}"))
        self.assertTrue(OWNED_ROUTE.search("github.run_attempt == 1 && 'cmux-need-l' || vars.LINUX_RUNNER"))


if __name__ == "__main__":
    unittest.main()
