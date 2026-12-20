"""Linux jobs that compile run on the Blacksmith size .github/runners.json linux_sizes measured for them.

Leo, 2026-11-01, on 1,531 jobs queued on 32 vCPU: "ok. we clearly are not able to use them. so we should have
resized a long time ago." Blacksmith caps concurrency in vCPUs, so each job below now takes the smallest
size its measurement fits (tests/test_ci_blacksmith_linux_sizes.py), and fails over to another small size.
Jobs whose entry is `pending` keep the 32 or 16 vCPU size listed here until their open pull request lands.

History: 
Leo, 2026-10-21: "MOVE STUFF TO BLACKSMITH 16 OR 32. IF WE HAVE 256 OF 32,
JUST USE 32." Every Linux job below compiles (cargo, Swift, cross builds, zig, Go,
C++, Gradle) or runs a web build or test suite, so its manaflow-ai runner is
`blacksmith-32vcpu-ubuntu-2404`, or `blacksmith-16vcpu-ubuntu-2404` for the
small ones.

The size must not come from `vars.LINUX_RUNNER` while it names a Blacksmith
label: that shared variable names `blacksmith-4vcpu-ubuntu-2404` for every
small Linux job (docs/ci-runners.md), so `vars.LINUX_RUNNER ||
'blacksmith-32vcpu-ubuntu-2404'` would still run on 4 vCPU. But the Blacksmith
outage switch (scripts/ci/cloud_overflow_switch.py) moves Linux overflow to
another Blacksmith size while its CI_CLOUD_OVERFLOW_SAVED record exists, and
these jobs move with it (16 and 32 vCPU swap), or the switch's force-cancel and
rerun sends them straight back to the stalled pool; a non-Blacksmith
`LINUX_RUNNER` an operator sets still wins. Never GitHub-hosted Ubuntu (Leo,
2026-10-27: "just put it on blacksmith / 16vcpu blacksmiths do exist"). So
each trusted fallback ends in exactly

    !startsWith(vars.LINUX_RUNNER, 'blacksmith-') && vars.LINUX_RUNNER
      || vars.CI_CLOUD_OVERFLOW_SAVED && '<other size>' || '<size>'

Fork pull requests use the same sized Blacksmith lane as the trusted job for
the compile and test suites below. Small routing/status jobs can keep the
4-vCPU lane.
"""

from __future__ import annotations

import functools
import json
import re
import sys
import unittest
from pathlib import Path

import yaml
sys.path.insert(0, str(Path(__file__).resolve().parent)); import fork_pool; fork_pool.install()  # noqa: E402,E702  (RFD 0272: reads the fork pool pick as its GitHub-hosted label)

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
from blacksmith_linux_sizes import label as size_label, table  # noqa: E402
from runs_on_labels import holds_signing_material, unwrap_fork_pool_reads  # noqa: E402
import workflow_jobs  # noqa: E402
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
# A route written as owned_linux_spill.rung() is judged here as attempt 1 sees it (unrung): its owned label; the
# re-run's Namespace label is judged by tests/test_ci_owned_linux_spill.py, as tests/test_ci_write_token_jit_label.py does.
from owned_linux_spill import unrung  # noqa: E402
WORKFLOWS = ROOT / ".github" / "workflows"

BIG = "blacksmith-32vcpu-ubuntu-2404"
SMALL = "blacksmith-16vcpu-ubuntu-2404"

POOL_BY_LABEL = {
    "blacksmith-2vcpu-ubuntu-2404": "linux_2",
    "blacksmith-4vcpu-ubuntu-2404": "linux_4",
    "blacksmith-8vcpu-ubuntu-2404": "linux_8",
    "blacksmith-16vcpu-ubuntu-2404": "linux_16",
    "blacksmith-32vcpu-ubuntu-2404": "linux_32",
    "blacksmith-4vcpu-ubuntu-2404-arm": "linux_arm64",
}

# (workflow, job, where the label lives, expected label). `where` is "runs-on",
# "matrix:<key>=<value>:<field>" for a matrix row, or "env:<step id>:<NAME>"
# for a runner a planning step hands to the build legs.
EXPECTED: tuple[tuple[str, str, str, str], ...] = (
    # Rust: cargo build, test, clippy, cross builds.
    ("ci-web.yml", "diff-sidecar-check", "runs-on", BIG),
    ("cmux-next-fast-gates.yml", "fast-gates", "runs-on", SMALL),
    ("cloudflare-relay.yml", "cloudflare-relay", "runs-on", BIG),
    ("cmux-browser-host-chromium.yml", "chromium", "runs-on", BIG),
    ("cmux-browser-host-release.yml", "build", "matrix:target=x86_64-unknown-linux-gnu:runs_on", BIG),
    ("cmux-cloud-cli.yml", "test", "runs-on", BIG),
    ("cmux-mobile-ffi.yml", "rust", "runs-on", BIG),
    ("cmux-mobile-ffi.yml", "android", "runs-on", BIG),
    ("cmux-next-car-guards.yml", "linux", "runs-on", BIG),
    ("cmux-next-source-archive.yml", "vt-link-graph", "runs-on", BIG),
    ("cmux-tui-artifacts.yml", "macos-cross-shadow", "runs-on", BIG),
    ("cmux-tui-headless-debug.yml", "build", "runs-on", BIG),
    ("cmux-tui-spec.yml", "acpmux-protocol-ir", "runs-on", BIG),
    ("cmux-tui-sdks.yml", "packages", "runs-on", BIG),
    ("cmux-tui-sdks.yml", "consumers", "runs-on", BIG),
    ("cmux-tui-sdks.yml", "conformance", "runs-on", BIG),
    ("cmux-tui-sdks.yml", "rust-msrv", "runs-on", BIG),
    ("cmux-tui-windows-check.yml", "windows-gnu-check", "runs-on", BIG),
    ("cmux-tui.yml", "optchat-chief", "runs-on", BIG),
    ("cmux-vm-clients.yml", "rust", "runs-on", BIG),
    ("macos-cross-parity.yml", "linux-build", "runs-on", BIG),
    ("rust-workspaces.yml", "workspace", "runs-on", BIG),
    ("sdk-publish-crates.yml", "bindings-e2e-rust", "runs-on", BIG),
    ("sdk-publish-go.yml", "bindings-e2e-go", "runs-on", BIG),
    ("sdk-publish-java.yml", "bindings-e2e-java", "runs-on", BIG),
    ("sdk-publish-npm.yml", "bindings-e2e-typescript", "runs-on", BIG),
    ("sdk-publish-python.yml", "bindings-e2e-python", "runs-on", BIG),
    # Swift on Linux: swift build and swift test of the portable packages in the swift.org
    # container (ask-d3f5804560: "WE CAN COMPILE SWIFT ON LINUX").
    ("swift-linux-packages.yml", "swift-linux-packages", "runs-on", BIG),
    # Web: production builds, bundle builds, the backend build and suites.
    ("backend.yml", "test", "runs-on", BIG),
    ("ci-web.yml", "web-production-build", "runs-on", BIG),
    ("cmux-next-web-bundle-publish.yml", "build", "runs-on", BIG),
    ("cmux-next-web-bundles.yml", "bundles", "runs-on", BIG),
    ("cmux-next.yml", "web-bundles", "runs-on", BIG),
    # Small compiles: one type check, a small test suite, Go, C++ shims.
    # web-validation.yml's build and tests and gallery-health.yml's health read the live Linux pool
    # (fromJSON(vars.RUNNER_POOLS).linux, tests/test_ci_runner_set.py) instead of one fixed size.
    ("ci-web.yml", "web-typecheck", "runs-on", SMALL),
    ("ci-web.yml", "webviews-typecheck", "runs-on", SMALL),
    ("ci-web.yml", "web-tests", "runs-on", SMALL),
    ("ci-web.yml", "web-instant-navigation", "runs-on", SMALL),
    ("cmux-next-web-bundles.yml", "webviews-checks", "runs-on", SMALL),
    ("cmux-actions.yml", "check", "runs-on", SMALL),
    ("cmux-vm.yml", "check", "runs-on", SMALL),
    ("cmux-vm-cloud.yml", "check", "runs-on", SMALL),
    ("cmux-vm-clients.yml", "sdk", "runs-on", SMALL),
    ("iroh-v2.yml", "backend", "runs-on", SMALL),
    ("presence.yml", "test", "runs-on", SMALL),
    ("cmux-tui.yml", "web-frontend", "runs-on", SMALL),
    ("cmux-tui.yml", "go-pane", "runs-on", SMALL),
    ("cmux-tui-spec.yml", "api-compat", "runs-on", SMALL),
    ("cmux-next-shim-cpp.yml", "shim-downloads-cpp", "runs-on", SMALL),
    ("remote-daemon.yml", "remote-daemon-tests", "runs-on", SMALL),
    ("sdk-publish-go.yml", "validate-go-module", "runs-on", SMALL),
    ("sdk-publish-go.yml", "verify-versioned-go-module", "runs-on", SMALL),
)

SIZES = table()["jobs"]


def measured(workflow: str, job_id: str) -> dict | None:
    """The job's linux_sizes entry once it has moved off its old size, else None."""
    entry = SIZES.get(f"{workflow}#{job_id}")
    return entry if entry and not entry.get("pending") else None


# The size each job takes now: its measured size, or the old size while its move is pending.
EXPECTED = tuple(
    (workflow, job_id, where, size_label(measured(workflow, job_id)["size"]) if measured(workflow, job_id) else label)
    for workflow, job_id, where, label in EXPECTED
)
# The failover each job takes while the overflow record exists.
OTHER = {
    (workflow, job_id): size_label(measured(workflow, job_id)["failover"])
    for workflow, job_id, _, _ in EXPECTED
    if measured(workflow, job_id)
}

# Linux CI is one persistent pool (hq decisions/junctions.md 2026-11-20): these own-branch routes name cmux-linux
# directly; a fork pull request keeps its Blacksmith size.
CMUX_LINUX = {("cmux-next-fast-gates.yml", "fast-gates", "runs-on")}
CMUX_LINUX_TAIL = "|| 'cmux-linux' }}"
CMUX_LINUX_TAILS = (
    CMUX_LINUX_TAIL,
    """|| fromJSON('["cmux-linux","cmux-has-netem"]') }}""",
    """|| fromJSON('["cmux-fleet-linux-x64","cmux-has-netem"]') }}""",
    # A Docker-only job asks for a one-job VM by cmux-has-docker; netem stays for jobs that shape links.
    """|| fromJSON('["cmux-linux","cmux-has-docker"]') }}""",
    # backend.yml's Docker test job when no owned runner carries a Docker label (2026-12-08): Namespace.
    """|| 'nscloud-ubuntu-24.04-amd64-8x32' }}""",
)

# `vars.LINUX_RUNNER` exactly; `vars.LINUX_RUNNER_DARWIN_CROSS` is its own knob.
SHARED_VARIABLE = re.compile(r"vars\.LINUX_RUNNER(?!\w)")


def route_ref(label: str, workflow: str, job_id: str) -> str:
    """A job's route to `label`: its pool, or the literal in a job that holds signing material (runner trust policy)."""
    return f"'{label}'" if holds_signing_material(load(workflow)["jobs"][job_id]) else pool_ref(label)


def pool_ref(label: str) -> str:
    try:
        pool = POOL_BY_LABEL[label]
    except KeyError as error:
        raise AssertionError(f"no declared pool for {label}") from error
    return f"fromJSON(vars.RUNNER_POOLS).{pool}"


def trusted_fallback(label: str, other: str | None = None, ref=pool_ref) -> str:
    """The size; the other size while the outage record exists; an operator's non-Blacksmith runner first."""
    other = other or (SMALL if label == BIG else BIG)
    return (f"!startsWith(vars.LINUX_RUNNER, 'blacksmith-') && vars.LINUX_RUNNER || "
            f"vars.CI_CLOUD_OVERFLOW_SAVED && {ref(other)} || {ref(label)}")


# What comes before the trusted fallback: the fork and fork pull request
# branches as they were before the move, byte for byte.
OWNER = "github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
FORK_PULL_REQUEST = (
    "github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name"
    " != github.repository && '{label}' || "
)
# cmux-linux jobs: a fork pull request takes the GitHub-hosted 'ubuntu-24.04' literal
# (scripts/ci/one_linux_label.py), not a Blacksmith literal.
FORK_RUNNER_PULL_REQUEST = (
    "github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name"
    " != github.repository && 'ubuntu-24.04' || "
)
FORK_PR_LABELS = {
    ("ci-web.yml", "web-typecheck", "runs-on"): SMALL,
    ("ci-web.yml", "webviews-typecheck", "runs-on"): SMALL,
    ("ci-web.yml", "web-production-build", "runs-on"): BIG,
    ("ci-web.yml", "web-tests", "runs-on"): SMALL,
    ("ci-web.yml", "web-instant-navigation", "runs-on"): SMALL,
    ("ci-web.yml", "diff-sidecar-check", "runs-on"): BIG,
    ("cmux-next-fast-gates.yml", "fast-gates", "runs-on"): SMALL,
    ("cmux-vm-clients.yml", "rust", "runs-on"): "blacksmith-8vcpu-ubuntu-2404",
    ("cmux-vm-clients.yml", "sdk", "runs-on"): SMALL,
    ("remote-daemon.yml", "remote-daemon-tests", "runs-on"): SMALL,
}
# Jobs whose fork pull request branch names a literal (since #68244, 'ubuntu-24.04') rather than
# the fork runner variable.
FORK_LITERAL = {
    ("ci-web.yml", "webviews-typecheck", "runs-on"),
    ("cloudflare-relay.yml", "cloudflare-relay", "runs-on"),
}
PREFIX: dict[tuple[str, str, str], tuple[str, str]] = {
    # (prefix, closing) for selectors with a special owner/fork expression.
    ("cmux-tui-sdks.yml", "conformance", "runs-on"): (
        OWNER + FORK_RUNNER_PULL_REQUEST, ""),
    # These read no variable before the move, so a fork pull request took the
    # trusted literal. Reading LINUX_RUNNER now needs the fork pull request
    # branch first (test_ci_fork_runner_routing.py).
    ("cmux-next-car-guards.yml", "linux", "runs-on"): (
        OWNER + FORK_RUNNER_PULL_REQUEST, ""),
    # A fork pull request keeps the 16 vCPU literal it took before the move.
    ("swift-linux-packages.yml", "swift-linux-packages", "runs-on"): (
        OWNER + FORK_RUNNER_PULL_REQUEST, ""),
    ("cmux-tui-artifacts.yml", "macos-cross-shadow", "runs-on"): (OWNER + "vars.LINUX_RUNNER_DARWIN_CROSS || ", ""),
    # Its pull request run is an advisory copy of the push run (post-merge-checks.json, CI v2 step 5): the 4 vCPU
    # pool, since a compile there only reports, and the 8/16 vCPU sizes stall first.
    ("cmux-mobile-ffi.yml", "rust", "runs-on"): (
        OWNER + FORK_RUNNER_PULL_REQUEST, ""),
    ("macos-cross-parity.yml", "linux-build", "runs-on"): (OWNER + "vars.LINUX_RUNNER_DARWIN_CROSS || ", ""),
    # Owner-gated jobs with no fork branch.
    ("cmux-next-terminal.yml", "rust-terminal-linux", "runs-on"): ("", ""),
    ("cmux-next-terminal.yml", "swift-terminal-linux", "runs-on"): ("", ""),
    ("cmux-tui-headless-debug.yml", "build", "runs-on"): ("", ""),
}
# Selectors with the owner branch and no fork pull request branch.
OWNER_ONLY = {
    ("cmux-browser-host-chromium.yml", "chromium"),
    ("cmux-browser-host-release.yml", "build"),
    ("cmux-mobile-ffi.yml", "rust"),
    ("cmux-mobile-ffi.yml", "android"),
    ("cmux-next-source-archive.yml", "vt-link-graph"),
    ("cmux-tui-windows-check.yml", "windows-gnu-check"),
    ("sdk-publish-crates.yml", "bindings-e2e-rust"),
    ("sdk-publish-go.yml", "bindings-e2e-go"),
    ("sdk-publish-java.yml", "bindings-e2e-java"),
    ("sdk-publish-npm.yml", "bindings-e2e-typescript"),
    ("sdk-publish-python.yml", "bindings-e2e-python"),
    ("cmux-next-web-bundle-publish.yml", "build"),
    ("presence.yml", "test"),
    ("sdk-publish-go.yml", "validate-go-module"),
    ("sdk-publish-go.yml", "verify-versioned-go-module"),
}


def fork_branch(workflow: str, job_id: str, where: str) -> str:
    """The fork pull request branch: the fork runner variable, or the literal label a job kept."""
    if (workflow, job_id, where) in FORK_LITERAL:
        # #68244 retired the blacksmith-* labels: a kept fork literal is the hosted one-job Ubuntu.
        fork_label = "ubuntu-24.04"
        return FORK_PULL_REQUEST.format(label=fork_label)
    return FORK_RUNNER_PULL_REQUEST


def expected_selector(workflow: str, job_id: str, where: str, label: str) -> str:
    prefix, closing = PREFIX.get((workflow, job_id, where), (None, ""))
    if prefix is None:
        if (workflow, job_id) in OWNER_ONLY:
            prefix = OWNER
        else:
            prefix = OWNER + fork_branch(workflow, job_id, where)
    ref = lambda size: route_ref(size, workflow, job_id)  # noqa: E731
    return "${{ " + prefix + trusted_fallback(label, OTHER.get((workflow, job_id)), ref) + closing + " }}"


_YAML_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _clone_yaml(value):
    t = type(value)
    if t is dict:
        return {k: _clone_yaml(v) for k, v in value.items()}
    if t is list:
        return [_clone_yaml(v) for v in value]
    return value


@functools.lru_cache(maxsize=64)
def _load_yaml_cached(path_str: str, mtime_ns: int, size: int):
    del mtime_ns, size
    return yaml.load(Path(path_str).read_text(encoding="utf-8"), Loader=_YAML_LOADER)


def _load_yaml(path: Path) -> dict:
    st = path.stat()
    return _clone_yaml(_load_yaml_cached(str(path), st.st_mtime_ns, st.st_size))


def load(name: str) -> dict:
    return _load_yaml(WORKFLOWS / name)


def selector(job: dict, where: str) -> str:
    return unrung(raw_selector(job, where))


def raw_selector(job: dict, where: str) -> str:
    if where == "runs-on":
        cells = workflow_jobs.runs_on_cells(job)
        if cells is None or len(cells) != 1:
            raise AssertionError(f"expected one runs-on, read {cells!r}")
        return cells[0]
    kind, _, rest = where.partition(":")
    if kind == "matrix":
        match, field = rest.rsplit(":", 1)
        key, value = match.split("=", 1)
        rows = [row for row in job["strategy"]["matrix"]["include"] if str(row.get(key)) == value]
        if len(rows) != 1:
            raise AssertionError(f"expected one matrix row {key}={value}, found {len(rows)}")
        return str(rows[0][field])
    if kind == "env":
        step_id, name = rest.split(":", 1)
        steps = [s for s in job["steps"] if s.get("id") == step_id]
        if len(steps) != 1:
            raise AssertionError(f"expected one step with id {step_id!r}, found {len(steps)}")
        return str(steps[0]["env"][name])
    raise AssertionError(f"unknown location {where!r}")


# Every other own-branch route that names cmux-linux past its fork branches (cmux#49215 moved the rest of the
# RUNNER_POOLS reads; tests/test_ci_same_repo_linux_owned_first.py is the rule) takes the same checks.
CMUX_LINUX |= {
    (workflow, job_id, where)
    for workflow, job_id, where, _label in EXPECTED
    if selector(load(workflow)["jobs"][job_id], where).endswith(CMUX_LINUX_TAILS)
}

# A job in a measured size class (RFD 0106) asks the owned pool of that class by its one label, cmux-need-<class>, and
# while the overflow switch is on the overflow pool of the same class: the tail tests/test_ci_linux_runs_on_no_variable.py
# sanctions. cmux#81452 moved cmux-tui-spec.yml acpmux-protocol-ir there (protocol IR 25.0 GiB p95, class l); this test
# knew only the cmux-linux tails, so its three route tests went red on that sanctioned route. The class in the label
# must be the job's measured class in .github/job-size-classes.json, on both sides of the switch.
OWNED_CLASS_TAIL = re.compile(
    r"\|\| vars\.CI_OVERFLOW_LINUX && fromJSON\(vars\.RUNNER_POOLS \|\| '\{\}'\)\.overflow_linux_(s|m|l|xl|2xl)"
    r" \|\| 'cmux-need-\1' \}\}$")
SIZE_CLASSES = json.loads((ROOT / ".github" / "job-size-classes.json").read_text(encoding="utf-8"))["jobs"]


def measured_class(workflow: str, job_id: str) -> str | None:
    """The job's measured size class (.github/job-size-classes.json, keyed by its display name), or None."""
    job = load(workflow)["jobs"][job_id]
    entry = SIZE_CLASSES.get(f".github/workflows/{workflow}|{job.get('name', job_id)}")
    return entry["class"] if entry else None


OWNED_CLASS = {
    (workflow, job_id, where)
    for workflow, job_id, where, _label in EXPECTED
    if OWNED_CLASS_TAIL.search(selector(load(workflow)["jobs"][job_id], where))
} - CMUX_LINUX


def assert_owned_class_route(case: unittest.TestCase, workflow: str, job_id: str, value: str) -> None:
    """The owned size-class route: the measured class on both sides of the switch, and no other variable read."""
    match = OWNED_CLASS_TAIL.search(value)
    case.assertIsNotNone(match, value)
    case.assertEqual(match.group(1), measured_class(workflow, job_id),
                     f"{workflow}:{job_id} asks cmux-need-{match.group(1)}, not its measured class: {value}")
    head = value[:match.start()]
    case.assertEqual(SHARED_VARIABLE.findall(value), [], value)
    case.assertNotIn("inputs.runner", value)
    case.assertNotIn("vars.", head, f"{workflow}:{job_id} reads a variable before its owned class route: {value}")
    case.assertNotIn("fromJSON(vars.RUNNER_POOLS", head, value)


# A route frozen to one literal label (cmux#54437) reads no variable; it keeps its fork branch and names its label.
FROZEN_LITERAL = {
    (workflow, job_id, where)
    for workflow, job_id, where, _label in EXPECTED
    if "vars." not in selector(load(workflow)["jobs"][job_id], where)
    # A literal label set (fromJSON('["cmux-fleet-linux-x64","cmux-has-netem"]'), an owned-pool-unfit pin) is frozen too.
    and re.search(r"\|\| ('[a-z0-9-]+'|fromJSON\('\[[^]]*\]'\)) \}\}$", selector(load(workflow)["jobs"][job_id], where))
} - CMUX_LINUX - OWNED_CLASS


class LinuxCompileRunners(unittest.TestCase):
    def test_each_compile_job_runs_on_its_measured_size(self) -> None:
        docs: dict[str, dict] = {}
        for workflow, job_id, where, label in EXPECTED:
            with self.subTest(workflow=workflow, job=job_id, where=where):
                doc = docs.setdefault(workflow, load(workflow))
                job = doc["jobs"].get(job_id)
                self.assertIsNotNone(job, f"{workflow} has no job {job_id!r}")
                value = selector(job, where)
                if (workflow, job_id, where) in FROZEN_LITERAL:
                    continue
                if (workflow, job_id, where) in OWNED_CLASS:
                    assert_owned_class_route(self, workflow, job_id, value)
                    continue
                if (workflow, job_id, where) in CMUX_LINUX:
                    self.assertTrue(value.endswith(CMUX_LINUX_TAILS), value)
                    self.assertEqual(SHARED_VARIABLE.findall(value), [], value)
                    self.assertNotIn("inputs.runner", value)
                    continue
                route = route_ref(label, workflow, job_id)
                self.assertIn(route, value, f"{workflow}:{job_id} {where} names no {route} route: {value}")
                # vars.LINUX_RUNNER appears only in the outage guard, never as
                # a plain `vars.LINUX_RUNNER ||` that would pick 4 vCPU.
                self.assertEqual(
                    len(SHARED_VARIABLE.findall(value)), 2,
                    f"{workflow}:{job_id} {where} must read vars.LINUX_RUNNER only in "
                    f"{trusted_fallback(label, OTHER.get((workflow, job_id)), lambda size: route_ref(size, workflow, job_id))!r}: {value}",
                )

    def test_each_compile_job_follows_the_blacksmith_outage_switch(self) -> None:
        # cloud_overflow_switch.py sets LINUX_RUNNER=ubuntu-24.04 when Blacksmith
        # stalls; the guard sends these jobs there too, and keeps the size otherwise.
        for workflow, job_id, where, label in EXPECTED:
            # A fork keeps its label (test_fork_pull_requests_use_the_selected_blacksmith_size); this is every other run.
            value = unwrap_fork_pool_reads(selector(load(workflow)["jobs"][job_id], where))
            with self.subTest(workflow=workflow, job=job_id, where=where):
                if (workflow, job_id, where) in FROZEN_LITERAL:
                    continue
                if (workflow, job_id, where) in OWNED_CLASS:
                    assert_owned_class_route(self, workflow, job_id, value)
                    continue
                if (workflow, job_id, where) in CMUX_LINUX:
                    self.assertTrue(value.endswith(CMUX_LINUX_TAILS), value)
                    self.assertNotIn("RUNNER_POOLS", value)
                    continue
                self.assertEqual(value.count(trusted_fallback(label, OTHER.get((workflow, job_id)), lambda size: route_ref(size, workflow, job_id))), 1, f"{workflow}:{job_id} {where}: {value}")
                self.assertRegex(
                    value, re.escape(trusted_fallback(label, OTHER.get((workflow, job_id)), lambda size: route_ref(size, workflow, job_id))) + r"\)? \}\}$",
                    f"{workflow}:{job_id} {where}: the outage guard must be the trusted fallback",
                )

    def test_fork_pull_requests_use_the_selected_blacksmith_size(self) -> None:
        # The trusted job's size is also the fork pull request's size, while
        # small routing/status jobs retain the 4-vCPU default.
        for workflow, job_id, where, label in EXPECTED:
            value = selector(load(workflow)["jobs"][job_id], where)
            with self.subTest(workflow=workflow, job=job_id, where=where):
                if (workflow, job_id, where) in FROZEN_LITERAL:
                    continue
                if (workflow, job_id, where) in CMUX_LINUX | OWNED_CLASS:
                    if (workflow, job_id, where) in OWNED_CLASS:
                        assert_owned_class_route(self, workflow, job_id, value)
                    else:
                        self.assertTrue(value.endswith(CMUX_LINUX_TAILS), value)
                    prefix = PREFIX.get((workflow, job_id, where), (None, ""))[0]
                    if prefix is not None:
                        self.assertTrue(value.startswith("${{ " + prefix), value)
                    elif (workflow, job_id) in OWNER_ONLY:
                        self.assertTrue(value.startswith("${{ " + OWNER), value)
                    else:
                        # A fork keeps the Blacksmith size it had; only the own-repository run moved.
                        fork = re.escape(OWNER + fork_branch(workflow, job_id, where))
                        self.assertRegex(value, r"^\$\{\{ " + fork, value)
                    continue
                # A pool read a fork could reach is wrapped to keep the fork's old label
                # (tests/test_ci_no_single_size_pins.py); compare what every other run takes.
                self.assertEqual(unwrap_fork_pool_reads(value), expected_selector(workflow, job_id, where, label))
                if "repository_owner != 'manaflow-ai'" in value:
                    self.assertRegex(value, r"github\.repository_owner != 'manaflow-ai' && '(ubuntu-24\.04|ubuntu-latest)'")
                if (workflow, job_id) not in OWNER_ONLY and (workflow, job_id, where) not in PREFIX:
                    self.assertIn(
                        OWNER + fork_branch(workflow, job_id, where),
                        value,
                        "fork pull requests use their declared fork runner",
                    )

    def test_every_listed_label_is_known_to_actionlint(self) -> None:
        config = _load_yaml(ROOT / ".github" / "actionlint.yaml")
        known = set(config["self-hosted-runner"]["labels"])
        self.assertLessEqual({label for _, _, _, label in EXPECTED} | set(OTHER.values()) | {"cmux-fleet-linux-x64"}, known)


if __name__ == "__main__":
    unittest.main()
