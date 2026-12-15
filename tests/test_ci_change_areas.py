# Keep CI change-area routing exercised when guard policy files change.
#!/usr/bin/env python3
"""Behavioral tests for the CI path filter."""

from __future__ import annotations

import importlib.util
import fnmatch
import functools
import copy
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap
from pathlib import Path
from typing import Optional
from unittest.mock import patch

import yaml

# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)
# tests/workflow_jobs.py, imported by name, never loaded by path: scripts/ci imports it by name too, and a load
# by path makes a second module object for the one file (tests/test_script_module_loads.py). `python3 -I` puts
# no script folder on sys.path, so this file adds its own folder.
if str(Path(__file__).resolve().parent) not in sys.path:
    sys.path.insert(0, str(Path(__file__).resolve().parent))
import workflow_jobs  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / "scripts" / "ci" / "detect_ci_change_areas.py"
CI_WORKFLOW = ROOT / ".github" / "workflows" / "ci.yml"
GUARD_WORKFLOW = ROOT / ".github" / "workflows" / "ci-guards.yml"
WEB_WORKFLOW = ROOT / ".github" / "workflows" / "ci-web.yml"
MACOS_WORKFLOW = ROOT / ".github" / "workflows" / "ci-macos.yml"
FIXTURE_OVERLAY_REF = "a" * 40


@functools.lru_cache(maxsize=16)
def _parsed_workflow(text: str) -> dict:
    return yaml.safe_load(text)


def _prime_workflow_cache() -> None:
    # Each fork runs one test. Only parses done in the parent reach later workers.
    # Preload the most frequently read workflow. Leave the rest off the serial path.
    try:
        _parsed_workflow(MACOS_WORKFLOW.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, yaml.YAMLError):
        # Let the tests that read this file report their own failures.
        return


def read_workflow(path: Path) -> dict:
    """Reuse parsing of identical file contents; each test owns its own graph."""
    return copy.deepcopy(_parsed_workflow(path.read_text(encoding="utf-8")))


@functools.lru_cache(maxsize=None)
def router_helper_files() -> tuple[tuple[str, str], ...]:
    """The detector and every scripts/ci module it imports, as (path, text). CI and the fleet lay cmux-infra's
    scripts/ci over the checkout (.github/actions/ci-infra-lay), and that detector imports
    ci_process_tree; a fixture repository holding the detector alone failed every detect step on import."""
    files: dict[str, str] = {}
    todo = [HELPER]
    while todo:
        path = todo.pop()
        relative = path.relative_to(ROOT).as_posix()
        if relative in files:
            continue
        files[relative] = path.read_text(encoding="utf-8")
        for named in re.findall(r"(?m)^[ \t]*(?:from[ \t]+([A-Za-z_]\w*)[ \t]+import|import[ \t]+([A-Za-z_]\w*))", files[relative]):
            sibling = HELPER.parent / f"{named[0] or named[1]}.py"
            if sibling.is_file():
                todo.append(sibling)
    return tuple(sorted(files.items()))


def write_router_helper(repo: Path) -> None:
    for relative, text in router_helper_files():
        target = repo / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text, encoding="utf-8")


def patch_process_runs(target, fake):
    """Replaces how `target`, a scripts/ci module, starts a process with `fake` (subprocess.run's arguments and
    CompletedProcess). cmux-infra's copy, laid over scripts/ci in CI and on the fleet, starts them with
    ci_process_tree.run_bounded; cmux's own copy with subprocess.run. A patch of only one seam let the other
    run the real command."""
    if hasattr(target, "run_bounded"):
        return patch.object(target, "run_bounded", fake)
    return patch.object(target.subprocess, "run", fake)


def fake_gh(admission, reply=None, **mock):
    """Stands in for every `gh` find_admitted_build.py runs, so no test needs the gh binary (the fleet has none)
    and none reaches GitHub. reply(command, timeout) returns gh's stdout or raises; `mock` sets the Mock (e.g.
    side_effect=FileNotFoundError("gh")). The patch's Mock records each call's arguments."""
    from unittest.mock import MagicMock
    request = MagicMock(**mock)
    if reply is not None:
        request.side_effect = lambda command, **kwargs: reply(command, kwargs.get("timeout"))
    elif "side_effect" not in mock:
        request.return_value = "{}"
    if hasattr(admission, "run_bounded"):
        def run(command, **kwargs):
            return subprocess.CompletedProcess(command, 0, stdout=request(command, **kwargs))
        bounded = MagicMock(side_effect=run)
        return _FakeGh(patch.object(admission, "run_bounded", bounded), request)
    return _FakeGh(patch.object(admission.subprocess, "check_output", request), request)


class _FakeGh:
    def __init__(self, patcher, request):
        self.patcher, self.request = patcher, request

    def __enter__(self):
        self.patcher.__enter__()
        return self.request

    def __exit__(self, *exc):
        return self.patcher.__exit__(*exc)
WEB_VALIDATION_WORKFLOW = ROOT / ".github" / "workflows" / "web-validation.yml"
BROWSER_WORKFLOW = ROOT / ".github" / "workflows" / "cmux-browser.yml"
REMOTE_DAEMON_WORKFLOW = ROOT / ".github" / "workflows" / "remote-daemon.yml"
GUARD_JOBS = (
    "workflow-guard-submodule-forward-only",
    "workflow-guard-tests",
    "workflow-guard-history",
    "workflow-guard-cli-scripts",
    "workflow-guard-source-lints",
)
GUARD_ROUTE_JOBS = {
    "linux_guard_tests": "workflow-guard-tests",
    "linux_guard_history": "workflow-guard-history",
    "linux_guard_cli": "workflow-guard-cli-scripts",
    "linux_guard_source": "workflow-guard-source-lints",
}
GUARD_ALWAYS_JOBS = ("workflow-guard-submodule-forward-only",)
WEB_JOBS = (
    "web-subarea-scope",
    "web-typecheck",
    "webviews-typecheck",
    "web-production-build",
    "web-tests",
    "web-instant-navigation",
    "react-apps-check",
    "agent-pane-real-acpmux",
    "diff-sidecar-check",
    "web-db-migrations",
)
MACOS_JOBS = (
    "macos-compile-admission",
    "cli-product-tests",
    "swift-package-tests",
    "release-admission",
    "release-build",
)

# Imported by name, never loaded by path: one module object per file, so a test that patches it
# patches what every other test reads (tests/test_script_module_loads.py).
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
import detect_ci_change_areas as module  # noqa: E402
import web_subareas  # noqa: E402
import select_package_tests  # noqa: E402

TEST_EXECUTION_VALIDATOR = ROOT / "scripts" / "ci" / "validate_test_execution_registry.py"
# Imported by name, never loaded by path: one module object per file (tests/test_script_module_loads.py).
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
import validate_test_execution_registry as test_execution_validator  # noqa: E402


def test_execution_registry_lane_discovery_ignores_yaml_comments() -> None:
    workflow = """
# scripts/ci/run_python_test_lane.py --lane full-line-comment
run: echo ok # scripts/ci/run_python_test_lane.py --lane inline-comment
run: scripts/ci/run_python_test_lane.py --lane live-lane # trailing comment
"""
    assert test_execution_validator.runner_lanes_from_workflow_text(workflow) == {"live-lane"}


def assert_areas(
    paths: list[str],
    *,
    macos: bool,
    web: bool,
    agent_session_web: bool = False,
) -> None:
    actual = module.classify_files(paths)
    assert actual.macos is macos, (paths, actual)
    assert actual.web is web, (paths, actual)
    assert actual.agent_session_web is agent_session_web, (paths, actual)
    # The Release build is a macOS job, so it can never run without that area.
    assert actual.macos or not actual.release_build, (paths, actual)


def test_test_only_changes_skip_the_release_build() -> None:
    for paths in (
        ["Packages/macOS/CmuxNext/Tests/CmuxNextTests/LayoutTests.swift"],
        ["Packages/macOS/CmuxUpdater/Tests/CmuxUpdaterTests/Probe.swift", "docs/ci.md"],
    ):
        actual = module.classify_files(paths)
        assert actual.macos is True, (paths, actual)
        assert actual.release_build is False, (paths, actual)


def test_portable_guard_runner_and_tests_are_linux_control_plane_only() -> None:
    paths = ["scripts/ci/run_ci_guards.py", "tests/test_ci_run_guards.py"]
    actual = module.classify_files(paths)
    assert actual == module.ChangeAreas(
        macos=False,
        web=False,
        agent_session_web=False,
        swift_packages=False,
        release_build=False,
    ), (paths, actual)


def test_the_one_linux_label_keeps_the_guard_tests_linux_only() -> None:
    # Own-branch Linux jobs take the one label cmux-linux; the guard tests that job names stay off
    # the macOS and Release lanes. A needs or inputs expression still fails open.
    runs_on = ("${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
               "github.event.pull_request.head.repo.full_name != github.repository && "
               "'blacksmith-4vcpu-ubuntu-2404' || 'cmux-linux' }}")
    assert module.is_plainly_linux_runner(runs_on)
    assert module.is_plainly_linux_runner("cmux-linux") is False
    assert not module.is_plainly_linux_runner(runs_on.replace("'cmux-linux'", "inputs.guard_tests_runner"))
    actual = module.classify_files(["tests/test_ci_nightly_push_throttle.py"])
    assert actual.macos is False and actual.release_build is False, actual


def test_portable_guard_runner_does_not_hide_a_native_change() -> None:
    paths = [
        "scripts/ci/run_ci_guards.py",
        "tests/test_ci_run_guards.py",
        "Packages/macOS/CmuxNext/Sources/CmuxNextControl/ControlService.swift",
    ]
    actual = module.classify_files(paths)
    assert actual.macos is True, (paths, actual)


def test_the_router_keeps_guard_references_linux_only() -> None:
    workflow = (ROOT / module.CI_WORKFLOW_PATH).read_text(encoding="utf-8")
    _, jobs = module.split_workflow_jobs(workflow)
    router = jobs["changes"]
    assert module.job_is_plainly_linux(router)
    references = module.macos_job_test_references("\njobs:\n  " + router)
    assert references is not None and references[0] == frozenset(), references
    # One owned Linux label for the events no Ubuntu or secret label takes (it was cmux-fleet-linux-x64-light,
    # now cmux-linux), no placement job (hq decisions/junctions.md 2026-11-20); a Mac label or a needs expression
    # in its place is no longer plainly Linux.
    runs_on = re.search(r"(?m)^    runs-on: (.*)$", router)
    assert runs_on, router
    fallback = re.search(r"\|\| ('[\w.-]+') \}\}", runs_on.group(1))
    assert fallback and "linux" in fallback.group(1), runs_on.group(1)
    for unknown in (
        router.replace(runs_on.group(0), runs_on.group(0).replace(fallback.group(0), "|| 'macos-26' }}")),
        router.replace(runs_on.group(0), runs_on.group(0).replace(fallback.group(0), "|| needs.place.outputs.runner }}")),
    ):
        assert unknown != router
        assert not module.job_is_plainly_linux(unknown), unknown


def test_resources_bin_release_neutral_inputs_are_text_scripts() -> None:
    # The Release lane validates compiled binaries' slices; a bundled text
    # script cannot fail it. A binary in this list would skip that check.
    scripts = sorted(p for p in module.RELEASE_BUILD_NEUTRAL_INPUTS if p.startswith("Resources/bin/"))
    assert scripts
    for path in scripts:
        data = (ROOT / path).read_bytes()
        assert b"\0" not in data, f"{path} is not a text script"
        actual = module.classify_files([path])
        assert actual.macos is True, (path, actual)
        assert actual.release_build is False, (path, actual)


def test_linux_guard_only_scripts_reach_no_other_runner() -> None:
    references = module.load_macos_job_test_references(ROOT)
    assert references is not None
    guard_jobs = read_workflow(GUARD_WORKFLOW)["jobs"]
    for path in sorted(module.LINUX_GUARD_ONLY_SCRIPTS):
        assert (ROOT / path).is_file(), path
        # The stem, so a name built as stem + ".py" is found too.
        name = path.rsplit("/", 1)[-1].rsplit(".", 1)[0]
        referrers = subprocess.run(
            ["git", "grep", "-lF", name], cwd=ROOT, capture_output=True, text=True, check=True,
        ).stdout.split()
        for referrer in referrers:
            if referrer in {path, "scripts/ci/detect_ci_change_areas.py"} or referrer.endswith(".md"):
                continue
            if referrer == ".github/workflows/ci-guards.yml":
                for job_name, job in guard_jobs.items():
                    if name in yaml.safe_dump(job):
                        cells = workflow_jobs.runs_on_cells(job)
                        assert cells is not None or workflow_jobs.audited_matrix(GUARD_WORKFLOW.name, job_name), \
                            (path, job_name, "runs-on matrix does not resolve")
                        # No runs-on (a reusable call) is not plainly Linux.
                        assert all(module.is_plainly_linux_runner(cell) for cell in cells or [""]), (path, job_name)
                continue
            if referrer.startswith("tests/"):
                assert module.is_guard_only_test(referrer, references), (path, referrer)
                continue
            if referrer.endswith(".swift"):
                # Comments and failure messages may point at the lint, but a
                # Swift file that names it must not launch processes at all.
                source = (ROOT / referrer).read_text(encoding="utf-8")
                launches = r"\bProcess\s*[.(]|executableURL|launchPath|posix_spawn|\bNSTask\b|\bsystem\(|\bpopen\("
                assert not re.search(launches, source), (path, referrer)
                continue
            raise AssertionError(f"{referrer} names {path}; it may run on a Mac")
        actual = module.classify_files([path])
        assert not (actual.macos or actual.release_build or actual.web), (path, actual)


def test_anything_the_app_can_build_from_runs_the_release_build() -> None:
    for path in (
        "Sources/AppDelegate.swift",
        "cmux.xcodeproj/project.pbxproj",
        "Packages/macOS/CmuxTerminal/Sources/CmuxTerminal/TerminalEngine.swift",
        "Packages/macOS/CmuxTerminal/Package.swift",
        "Resources/InfoPlist.xcstrings",
        "scripts/thin-app-bundle.sh",
        "tests/test_thin_app_bundle.sh",
        "package.json",
        "some-new-top-level-dir/file.txt",
    ):
        paths = ["cmuxTests/GhosttyConfigTests.swift", path]
        actual = module.classify_files(paths)
        assert actual.macos is True, (paths, actual)
        assert actual.release_build is True, (paths, actual)


def test_package_changes_route_the_package_test_lane() -> None:
    # PRs #13786 and #13790 move ~150 assertions into package test targets.
    # Under the compile-only pull-request suite the only macOS signal is
    # compile admission, which builds package library targets and never their
    # test targets, so those assertions would land with zero CI execution.
    for path in (
        "Packages/macOS/CmuxUpdater/Tests/CmuxUpdaterTests/Probe.swift",
        "Packages/macOS/CmuxUpdater/Sources/CmuxUpdater/Probe.swift",
        "Packages/macOS/CmuxUpdater/Package.swift",
        # A dependency of packages the job runs, reached through Package.swift
        # path dependencies rather than by name.
        "Packages/Shared/CMUXMobileCore/Sources/CMUXMobileCore/Whatever.swift",
    ):
        assert module.classify_files([path]).swift_packages is True, path


def test_routed_lane_names_the_packages_the_job_would_run() -> None:
    # The area is the job's own selection, so routing and the job's package
    # list cannot disagree about what a change affects.
    assert module.swift_package_test_selection(
        ["Packages/macOS/CmuxUpdater/Tests/CmuxUpdaterTests/Probe.swift"]
    ) == ("CmuxUpdater",)
    # A dependency pulls in its dependents, and nothing else.
    auth_core = module.swift_package_test_selection(["Packages/Shared/CMUXAuthCore/Package.swift"])
    # CmuxHomeRender depends on CMUXAuthCore, so it is a dependent; CmuxUpdater is not. CMUXAuthCore and
    # CmuxAuthRuntime run on Linux (scripts/ci/swift-linux-packages.txt), not in this lane.
    assert "CmuxHomeRender" in auth_core
    assert "CMUXAuthCore" not in auth_core
    assert "CmuxAuthRuntime" not in auth_core
    assert "CmuxUpdater" not in auth_core
    assert module.swift_package_test_selection(["Sources/AppDelegate.swift"]) == ()


def test_non_package_changes_leave_the_package_test_lane_unrouted() -> None:
    # The lane costs a macOS runner, so it stays narrow. Everything here is
    # either covered by another lane or cannot reach a package test target.
    for path in (
        "Sources/AppDelegate.swift",
        "cmuxTests/GhosttyConfigTests.swift",
        "cmuxUITests/SidebarUITests.swift",
        "cmux.xcodeproj/project.pbxproj",
        "web/app/page.tsx",
        "webviews/src/agent-session/index.tsx",
        "docs/ci.md",
        "README.md",
        "package.json",
        "Resources/InfoPlist.xcstrings",
        # A package the job does not run. Routing it would start the lane only
        # for it to select nothing and test nothing.
        "Packages/iOS/CmuxMobileShellUI/Tests/CmuxMobileShellUITests/Foo.swift",
    ):
        assert module.classify_files([path]).swift_packages is False, path


def test_lane_wide_inputs_do_not_turn_the_lane_into_a_full_sweep() -> None:
    # select_package_tests.py fails open for these: each one selects every
    # package, which on a pull request is the 30-minute sweep under another
    # name. Over the last 200 merged pull requests, routing them would have
    # queued 34 full runs. They keep their coverage from the push to main.
    for path in (
        ".github/workflows/ci-macos.yml",
        ".github/workflows/ci.yml",
        "scripts/ci/select_package_tests.py",
        "scripts/ci/run-swift-testing-suites.sh",
        "scripts/download-prebuilt-ghosttykit.sh",
        ".xcode-version",
        "ghostty",
        # An unowned scripts/ci helper forces every other area open; the
        # package lane is the one area where fail-open means a full sweep.
        "scripts/ci/triage-radar.py",
    ):
        assert path in set(select_package_tests.GLOBAL_INPUTS) or path.startswith("scripts/ci/"), path
        assert module.classify_files([path]).swift_packages is False, path


def test_package_lane_reads_the_job_package_list_from_the_workflow() -> None:
    packages = module.swift_package_test_packages()
    assert packages is not None
    # The same list the job's lane script declares.
    lane = (ROOT / "scripts/ci/package-test-lane.sh").read_text(encoding="utf-8")
    body = lane.split("PACKAGES=(", 1)[1].split("\n  )", 1)[0]
    assert set(packages) == set(body.split()), set(packages) ^ set(body.split())
    assert "CmuxUpdater" in packages
    path = "Packages/macOS/CmuxUpdater/Tests/CmuxUpdaterTests/Probe.swift"
    assert module.classify_files([path]).swift_packages is True
    assert "CmuxUpdater" in module.swift_package_test_selection([path])
    # These run on Linux (scripts/ci/swift-linux-packages.txt), their Apple-only suites in
    # auth-refresh-tests.yml: never in the macOS lane as well.
    linux = (ROOT / "scripts/ci/swift-linux-packages.txt").read_text(encoding="utf-8")
    for name in ("CmuxAuthRuntime", "CmuxPhonePush"):
        assert name not in packages, name
        assert f"/{name}  " in linux, name
    for name in packages:
        assert any((ROOT / "Packages").glob(f"*/{name}/Package.swift")), name


def test_package_lane_does_not_widen_any_other_area() -> None:
    # Routing the package lane must not drag the 30-minute suite along: a
    # package test source still skips the Release build, and nothing here
    # turns on web work.
    actual = module.classify_files([
        "Packages/macOS/CmuxUpdater/Tests/CmuxUpdaterTests/Probe.swift"
    ])
    assert actual.swift_packages is True
    assert actual.release_build is False
    assert actual.web is False
    assert actual.agent_session_web is False


def test_ci_script_only_change_keeps_linux_guards() -> None:
    # PR #13721 (ci/queue-janitor) and its neighbours: CI work that only
    # Linux guards run.
    changed = [
        ".github/workflows/ci-guards.yml",
        "scripts/ci/workflow_guard_groups.py",
        "tests/test-execution.toml",
    ]
    with tempfile.TemporaryDirectory() as temp_dir:
        files_path = Path(temp_dir) / "files.txt"
        files_path.write_text("\n".join(changed) + "\n", encoding="utf-8")
        result = subprocess.run(
            [
                sys.executable,
                str(ROOT / "scripts/ci/detect_linux_guard_changes.py"),
                "--event-name",
                "pull_request",
                "--macos",
                "false",
                "--files-from",
                str(files_path),
            ],
            capture_output=True,
            text=True,
            check=True,
        )
    guards = dict(
        line.split("=", 1) for line in result.stdout.splitlines() if "=" in line
    )
    assert guards["linux_guard_tests"] == "true", result.stdout


HANG_WORKFLOW = ROOT / ".github" / "workflows" / "terminal-hang-diagnostics.yml"


def hang_diagnostics_paths() -> list[str]:
    workflow = read_workflow(HANG_WORKFLOW)
    return list(workflow[True]["pull_request"]["paths"])


def runs_hang_diagnostics(path: str) -> bool:
    for pattern in hang_diagnostics_paths():
        expression = "".join(
            ".*" if part == "**" else ("[^/]*" if part == "*" else re.escape(part))
            for part in re.split(r"(\*\*|\*)", pattern)
        )
        if re.fullmatch(expression, path):
            return True
    return False


def test_terminal_sources_the_hang_jobs_build_run_the_diagnostics() -> None:
    for path in (
        "Packages/Shared/CMUXMobileCore/Sources/CMUXMobileCore/TerminalWorkInterval.swift",
        "Packages/Shared/CmuxSentryTelemetry/Sources/CmuxSentryTelemetry/TerminalWorkSentryContext.swift",
        "cmux.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",
        "scripts/select-ci-xcode.sh",
        "scripts/terminal-hang-release-gate.py",
        "tests/test_terminal_hang_release_gate.py",
        ".github/workflows/terminal-hang-diagnostics.yml",
    ):
        assert runs_hang_diagnostics(path), path


def test_unrelated_app_changes_skip_the_two_macos_hang_diagnostics_jobs() -> None:
    for path in (
        "Sources/Workspace.swift",
        "Sources/AppDelegate.swift",
        "Sources/GhosttyTerminalView.swift",
        "Packages/macOS/CmuxTerminal/Sources/CmuxTerminal/TerminalEngine.swift",
        "Packages/iOS/CmuxMobileTerminal/Sources/CmuxMobileTerminal/Terminal.swift",
        "web/app/page.tsx",
    ):
        assert not runs_hang_diagnostics(path), path


def test_hang_diagnostics_paths_cover_every_file_its_jobs_read() -> None:
    workflow = HANG_WORKFLOW.read_text(encoding="utf-8")
    jobs = workflow.partition("\njobs:\n")[2]
    # Comment lines name files the jobs do not read (a job's comment may
    # point at the ci/steps.toml step that runs it on pull requests).
    jobs = "\n".join(line for line in jobs.splitlines() if not line.lstrip().startswith("#"))
    # Keeps the filter honest as the jobs change: every repository file the job
    # steps name must be routed, and every routed pattern must match something.
    references = {
        reference.lstrip("./")
        for reference in re.findall(r"[\w./+-]+\.(?:swift|sh|py|json|resolved|toml)", jobs)
    }
    references |= {
        f"{package}/Package.swift" for package in re.findall(r"--package-path (\S+)", jobs)
    }
    for reference in sorted(references):
        if not (ROOT / reference).exists():
            continue
        assert runs_hang_diagnostics(reference), reference
    for pattern in hang_diagnostics_paths():
        assert list(ROOT.glob(pattern)), pattern
    assert "workflow_dispatch:" in workflow


def test_release_build_follows_the_other_areas_when_macos_is_skipped_or_forced() -> None:
    assert module.classify_files(["docs/ci.md"]).release_build is False
    assert module.classify_files([".github/workflows/ci.yml"]).release_build is True
    assert module.classify_files([".github/workflows/ci-guards.yml"]).release_build is False
    assert module.ChangeAreas.all().release_build is True


def test_release_build_waits_for_linux_preflight_admission() -> None:
    admission = workflow_job_block("release-admission", MACOS_WORKFLOW)
    release = workflow_job_block("release-build", MACOS_WORKFLOW)
    status = workflow_job_block("macos-status", MACOS_WORKFLOW)

    # Own-branch Linux jobs take the one cmux-linux label (#48644).
    assert (
        "runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04'"
        " || github.event_name == 'pull_request'"
        " && github.event.pull_request.head.repo.full_name != github.repository"
        " && 'ubuntu-24.04' || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}"
    ) in admission
    assert 'TARGET_JOB: "linux-preflight"' in admission
    assert "actions/runs/{run_id}/jobs?filter=latest&per_page=100" in admission
    assert "- release-admission" in release
    assert "needs.release-admission.result == 'success'" in release
    assert "- release-admission" in status


def test_native_diff_sidecar_inputs_route_the_web_workflow_explicitly() -> None:
    for path in (
        "Native/DiffSidecar/src/server.rs",
        "scripts/build-diff-sidecar.sh",
    ):
        actual = module.classify_files([path])
        assert actual.macos is True, (path, actual)
        assert actual.web is True, (path, actual)


def test_test_only_pull_request_routes_macos_without_the_release_build() -> None:
    result, outputs = run_detect_step_for_paths(["Packages/macOS/CmuxNext/Tests/CmuxNextTests/LayoutTests.swift"])

    assert result.returncode == 0, result.stderr
    assert outputs == ["macos=true", "web=false", "agent_session_web=false", "swift_packages=false", "release_build=false"]


def test_docs_only_skips_expensive_areas() -> None:
    assert_areas(["docs/ci.md", "README.md"], macos=False, web=False)


def test_agent_instructions_and_skill_docs_skip_expensive_areas() -> None:
    assert_areas(
        [
            "CLAUDE.md",
            "AGENTS.md",
            "Packages/iOS/AGENTS.md",
            "skills/cmux-testing/references/local-vs-ci-validation.md",
            "skills/cmux/SKILL.md",
        ],
        macos=False,
        web=False,
    )


def test_operational_ci_helpers_skip_product_areas() -> None:
    # Janitors, census/reporting and registry validation run only in Linux
    # workflows and are never read by the Xcode product.
    for path in (
        "scripts/ci/actions_artifact_prune.py",
        "scripts/ci/triage-radar.py",
        "scripts/ci/notify-indexnow.py",
        "scripts/ci/r2_cache_census.py",
        "scripts/ci/r2_cache_prune.py",
        "scripts/ci/cmux_binaries_prune.py",
        "scripts/ci/r2_storage_census.py",
        "scripts/ci/verify-r2-canary.py",
        "scripts/ci/build_graph_health.py",
        "scripts/ci/validate_test_execution_registry.py",
        "scripts/ci/swift_incremental_diagnostics.py",
        "scripts/ci/cmux_workload_profile.py",
        "scripts/ci/r2-canary-cloudflare.py",
    ):
        assert_areas([path], macos=False, web=False)


def test_merge_gate_policy_changes_skip_native_compile() -> None:
    for path in (
        "scripts/gh-merge-green",
        "scripts/ci/vercel_merge_gate.py",
        "scripts/tests/test_vercel_merge_gate.py",
    ):
        assert_areas([path], macos=False, web=False)


def test_web_subarea_router_keeps_web_without_macos() -> None:
    # Editing the ci-web.yml subarea router must still run web validation --
    # the helper lists itself in ALL_SUBAREA_INPUTS -- but never a Mac.
    actual = module.classify_files(["scripts/ci/web_subareas.py"])
    assert actual.web is True, actual
    assert actual.macos is False, actual
    assert actual.release_build is False, actual


def test_routing_policy_and_build_helpers_still_run_macos() -> None:
    # The boundary the carveout must not cross: the router itself decides
    # macOS selection, and the helpers below are real macOS build inputs.
    for path in (
        # Routing policy: these decide macOS selection, so they must not
        # certify themselves.
        "scripts/ci/detect_ci_change_areas.py",
        "scripts/ci/detect_linux_guard_changes.py",
        "scripts/ci/workflow_guard_groups.py",
        # Reached from a macOS job through run_python_test_lane.py.
        "scripts/ci/test_execution_registry.py",
    ):
        assert_areas([path], macos=True, web=True, agent_session_web=True)
    # Reached from ci-macos.yml's jobs through the cache-restore composite
    # action, the only routed workflow that uses it: macOS and Release.
    actual = module.classify_files(["scripts/ci/cache_restore_receipt.py"])
    assert actual.macos is True and actual.release_build is True, actual


def test_contributor_prose_skips_expensive_areas() -> None:
    assert_areas(
        ["STYLE.md", "CONTRIBUTING.md", ".github/pull_request_template.md"],
        macos=False,
        web=False,
    )
    # The Release build is the expensive half of the waste: a writing-guidance
    # edit used to select a universal app build.
    assert module.classify_files(["STYLE.md"]).release_build is False


def test_shared_vite_plus_check_config_runs_web_only() -> None:
    # Lint and format settings for the web packages never reach the app build.
    assert_areas(["config/vite-plus/check.ts"], macos=False, web=True)


def test_generated_agent_pane_page_runs_its_web_check_and_the_app_build() -> None:
    # The page ships in the app and is built from webviews, so both lanes see it.
    assert_areas(
        ["Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane/index.html"],
        macos=True,
        web=True,
    )


def test_bundled_root_markdown_still_runs_macos() -> None:
    # THIRD_PARTY_LICENSES.md is root Markdown like the files above, but it
    # ships in Resources/ and AboutLicenseContent.swift reads it, so it is a
    # real product input. This is the boundary the prose carveout must not cross.
    assert_areas(["THIRD_PARTY_LICENSES.md"], macos=True, web=False)


def test_bundled_and_executable_skill_files_run_macos() -> None:
    # The app bundles skills/cmux-computer-use as a folder resource.
    assert_areas(["skills/cmux-computer-use/SKILL.md"], macos=True, web=False)
    assert_areas(["skills/cmux-settings/scripts/cmux-settings"], macos=True, web=False)
    assert_areas(["skills/cmux-browser/agents/openai.yaml"], macos=True, web=False)


def test_cli_contract_doc_is_docs_only() -> None:
    # The Swift CLI contract tests that read it are gone; no macOS job reads it.
    assert_areas(["docs/cli-contract.md"], macos=False, web=False)


def _web_bundle_key():
    key_spec = importlib.util.spec_from_file_location(
        "web_bundle_key_for_routing_test", ROOT / "scripts" / "cmux-next" / "web-bundle-key.py"
    )
    assert key_spec and key_spec.loader
    key = importlib.util.module_from_spec(key_spec)
    key_spec.loader.exec_module(key)
    return key


def test_settings_schema_only_diff_runs_the_web_checks() -> None:
    # #31238 changed only the settings schema (with Swift and a catalog); the
    # settings page imports it and gen-strings.mjs reads it, yet every web check
    # skipped and the webview suite went red on base.
    path = "schemas/settings/settings-schema.json"
    assert module.classify_files([path]).web is True
    assert web_subareas.classify_paths([path], ROOT).react_apps is True


def test_relay_params_rule_runs_the_page_params_contract() -> None:
    # cmux#46563: the page sent a key the relay's params rule refused. The webviews contract test
    # reads the rule and its Rust mirror, so a PR changing only those still runs react-apps-check.
    for path in sorted(module.RELAY_PARAMS_RULE):
        assert (ROOT / path).is_file(), path
        assert module.classify_files([path]).web is True, path
        assert web_subareas.classify_paths([path], ROOT).react_apps is True, path
        assert path in web_subareas.REACT_EXACT, path


def test_every_web_bundle_input_outside_webviews_runs_the_web_checks() -> None:
    # Derived, not listed: whatever web-bundle-key.py finds a webviews source
    # importing (or gen-strings.mjs reading) routes the web area and its
    # react-apps-check, so a new import is covered without editing the router.
    key = _web_bundle_key()
    outside = [
        path for path in key.git_files(str(ROOT), key.routed_inputs(str(ROOT)))
        if not path.startswith("webviews/")
    ]
    for want in (
        "schemas/settings/settings-schema.json",
        "web/data/model-catalog/snapshot.json",
    ):
        assert want in outside, want
    # Catalogs are one file per key under NAME.xcstrings.d since #56351.
    assert any(
        path.startswith("Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Localizable.xcstrings.d/")
        for path in outside
    )
    assert any(path.startswith("release-notes/next/highlights/") for path in outside)
    unrouted = [
        path for path in outside
        if not module.is_web_change(path) or not web_subareas.classify_paths([path], ROOT).react_apps
    ]
    assert not unrouted, unrouted


def test_swift_and_unread_catalog_edits_do_not_run_the_web_checks() -> None:
    # The derivation narrows the key's catalog glob to the catalogs a web page
    # reads, so Swift work and its own strings stay off the web lane.
    key = _web_bundle_key()
    read = set(key.gen_strings_catalogs(str(ROOT)) or ())
    # Catalogs are one file per key under NAME.xcstrings.d since #56351.
    assert "Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Localizable.xcstrings.d" in read
    unread = [
        path for path in key.git_files(str(ROOT), [key.CATALOG_GLOB])
        if path not in read and not any(path.startswith(catalog + "/") for catalog in read)
    ]
    assert unread, "every CmuxNext catalog is read by a web page; pick another unread path"
    for path in (
        "Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Schema/SettingsPageLayout+Categories.swift",
        unread[0],
    ):
        assert module.classify_files([path]).web is False, path
        assert web_subareas.classify_paths([path], ROOT).react_apps is False, path


def test_changelog_runs_web_validation() -> None:
    assert_areas(["CHANGELOG.md"], macos=True, web=True)


def test_web_only_runs_web_and_one_native_compile_for_webviews() -> None:
    # Web app changes stay web-only, while webview sources also feed native
    # bundles and therefore get one compile admission.
    assert_areas(["web/app/page.tsx"], macos=False, web=True)
    assert_areas(["webviews/src/diff/App.tsx"], macos=True, web=True)
    assert_areas(
        [
            "workers/presence/src/index.ts",
            "config/iroh/managed-relay-catalog.json",
            "vercel.json",
            ".vercelignore",
        ],
        macos=False,
        web=True,
    )


def test_macos_config_stays_macos_relevant() -> None:
    assert_areas(["config/IrohRelayPolicyProduction.xcconfig"], macos=True, web=True)


def test_standalone_browser_and_remote_daemon_skip_app_host_macos() -> None:
    browser_area = module.classify_files(["cmux-browser/src/main.ts"])
    assert browser_area.macos is False
    assert browser_area.release_build is False

    daemon_area = module.classify_files(["daemon/remote/cmd/cmuxd-remote/cli.go"])
    assert daemon_area.macos is False
    assert daemon_area.release_build is False


def test_required_ci_owns_standalone_browser_and_remote_daemon_pr_validation() -> None:
    changes = workflow_job_block("changes")
    # A draft head's cheap tier (scripts/ci/head_tier.py, #48920) runs neither; every other tier takes the router's answer.
    tier_off = "(steps.tier.outputs.tier == 'cheap' || steps.tier.outputs.tier == 'none') && 'false'"
    assert f"browser: ${{{{ {tier_off} || (steps.standalone.outputs.browser) }}}}" in changes
    assert f"remote_daemon: ${{{{ {tier_off} || (steps.standalone.outputs.remote_daemon) }}}}" in changes
    route = workflow_job_step_script("changes", "Route standalone project workflows")
    assert "cmux-browser/*|.github/workflows/cmux-browser.yml" in route
    assert "daemon/remote/*|scripts/*remote_daemon*" in route

    browser_job = workflow_job_block("browser")
    assert "uses: ./.github/workflows/cmux-browser.yml" in browser_job
    daemon_job = workflow_job_block("remote-daemon")
    assert "uses: ./.github/workflows/remote-daemon.yml" in daemon_job

    browser_text = BROWSER_WORKFLOW.read_text(encoding="utf-8")
    assert "  workflow_call:" in browser_text
    assert "  pull_request:" not in browser_text
    assert "group: cmux-browser-${{ github.ref }}" in browser_text
    remote_text = REMOTE_DAEMON_WORKFLOW.read_text(encoding="utf-8")
    assert "  workflow_call:" in remote_text
    assert "  pull_request:" not in remote_text
    assert "      - name: Reject stale pull request rerun" in remote_text


def test_stale_run_check_ignores_github_api_errors() -> None:
    """An API error is not a head SHA.

    On a rate limit `gh api --jq` prints the error body on stdout and exits
    non-zero; `|| true` kept that body as the "current head", so compile
    admission refused its own current run as stale (#14486, job 108058643725).
    """
    head = "cf20bda57151addcf63748168bd553ce32065b85"
    error = '{"message": "API rate limit exceeded for installation.", "status": "403"}'
    steps = (
        (MACOS_WORKFLOW, "macos-compile-admission", {"RUN_ID": "1"}),
        (REMOTE_DAEMON_WORKFLOW, "remote-daemon-admission", {"RUN_HEAD_SHA": head}),
    )
    for workflow, job, extra in steps:
        script = workflow_job_step_script(job, "Reject stale pull request rerun", workflow)
        for pulls_output, pulls_status, expected in (
            (error, 1, 0),      # API error: continue with normal CI
            (head, 0, 0),       # current run
            ("0" * 40, 0, 1),   # a newer head really is stale
        ):
            with tempfile.TemporaryDirectory() as directory:
                fake = Path(directory) / "gh"
                fake.write_text(
                    "#!/bin/bash\n"
                    'case "$2" in\n'
                    f"  */pulls/*) echo '{pulls_output}'; exit {pulls_status} ;;\n"
                    f"  *) echo '{head}' ;;\n"
                    "esac\n",
                    encoding="utf-8",
                )
                fake.chmod(0o755)
                env = {**os.environ, "PATH": f"{directory}:{os.environ['PATH']}",
                       "GITHUB_REPOSITORY": "manaflow-ai/cmux", "PR_NUMBER": "1", **extra}
                run = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True)
                assert run.returncode == expected, (job, pulls_output, run.stdout, run.stderr)


def test_standalone_routes_preserve_missing_empty_and_owned_diffs() -> None:
    script = changed_files_from_env(workflow_job_step_script("changes", "Route standalone project workflows"))
    cases = (
        (None, "true", "true"),
        ("", "false", "false"),
        ("README.md\n", "false", "false"),
        (".github/workflows/ci.yml\n", "true", "true"),
        ("cmux-browser/src/main.ts\n", "true", "false"),
        ("daemon/remote/main.go\n", "false", "true"),
    )
    for contents, browser, daemon in cases:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            changed = root / "changed.txt"
            if contents is not None:
                changed.write_text(contents)
            output = root / "output.txt"
            subprocess.run(["bash", "-c", isolate_ci_tmp(script, root)], check=True, capture_output=True,
                           env={**os.environ, "CHANGED_FILES": str(changed), "GITHUB_OUTPUT": str(output)})
            assert output.read_text().splitlines() == [f"browser={browser}", f"remote_daemon={daemon}", f"remote_daemon_native={daemon}"]


def test_publishing_changes_keep_daemon_linux_checks_without_native_rerun() -> None:
    script = changed_files_from_env(workflow_job_step_script("changes", "Route standalone project workflows"))
    cases = (
        (".github/workflows/nightly.yml\nscripts/sparkle_generate_appcast.sh\n", "false"),
        (".github/workflows/release.yml\n", "false"),
        (".github/workflows/nightly.yml\ndaemon/remote/main.go\n", "true"),
        ("daemon/remote/go.mod\n", "true"),
        ("scripts/build_remote_daemon.sh\n", "true"),
        ("tests/test_remote_daemon_release_assets.py\n", "true"),
        (".github/workflows/remote-daemon.yml\n", "true"),
        (".github/workflows/ci.yml\n", "true"),
        (None, "true"),
    )
    for contents, native in cases:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            changed, output = root / "changed", root / "output"
            if contents is not None:
                changed.write_text(contents)
            subprocess.run(["bash", "-c", isolate_ci_tmp(script, root)], check=True, capture_output=True,
                           env={**os.environ, "CHANGED_FILES": str(changed), "GITHUB_OUTPUT": str(output)})
            values = dict(line.split("=", 1) for line in output.read_text().splitlines())
            assert values["remote_daemon"] == "true", (contents, values)
            assert values.get("remote_daemon_native") == native, (contents, values)


def test_diff_failure_does_not_look_like_a_known_empty_standalone_diff() -> None:
    detector = changed_files_from_env(detect_step_script())
    route = changed_files_from_env(workflow_job_step_script("changes", "Route standalone project workflows"))
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        git = root / "git"
        git.write_text("#!/bin/sh\nexit 1\n")
        git.chmod(0o755)
        changed = root / "changed.txt"
        output = root / "output.txt"
        env = {**os.environ, "PATH": str(root) + os.pathsep + os.environ["PATH"],
               "EVENT_NAME": "pull_request", "BASE_SHA": "missing", "MERGE_SHA": "missing",
               "CHANGED_FILES": str(changed), "GITHUB_OUTPUT": str(output)}
        subprocess.run(["bash", "-c", isolate_ci_tmp(detector, root)], env=env, capture_output=True, check=True)
        assert not changed.exists(), "failed git diff must not leave its truncated output behind"
        subprocess.run(["bash", "-c", isolate_ci_tmp(route, root)], env=env, capture_output=True, check=True)
        assert output.read_text().splitlines()[-3:] == ["browser=true", "remote_daemon=true", "remote_daemon_native=true"]


def test_remote_daemon_rejects_stale_heads_before_allocating_macos() -> None:
    jobs = read_workflow(REMOTE_DAEMON_WORKFLOW)["jobs"]
    admission = jobs["remote-daemon-admission"]
    # Own-branch Linux jobs take the one cmux-linux label (#48644).
    cells = workflow_jobs.runs_on_cells(admission)
    assert cells is not None, "remote-daemon-admission: runs-on matrix does not resolve"
    assert "cmux-linux" in "\n".join(cells)
    assert jobs["remote-daemon-macos-tests"]["needs"] == "remote-daemon-admission"
    script = admission["steps"][0]["run"]
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        gh = root / "gh"
        gh.write_text('#!/bin/sh\n[ "$CURRENT_HEAD" != unavailable ] || exit 1\nprintf "%s\\n" "$CURRENT_HEAD"\n')
        gh.chmod(0o755)
        head, newer = "a" * 40, "b" * 40
        for current, expected in ((head, 0), (newer, 1), ("unavailable", 0)):
            env = {**os.environ, "PATH": str(root) + os.pathsep + os.environ["PATH"],
                   "GITHUB_REPOSITORY": "example/repo", "PR_NUMBER": "1",
                   "RUN_HEAD_SHA": head, "CURRENT_HEAD": current}
            result = subprocess.run(["bash", "-c", script], env=env, capture_output=True)
            assert result.returncode == expected, (current, result.stderr)


def test_cmux_tui_only_skips_macos() -> None:
    # cmux-tui is a standalone Rust project with its own `cmux-tui` workflow; its
    # changes must not require the macOS app-host tests.
    assert_areas(
        ["cmux-tui/crates/cmux-tui-core/src/browser.rs", "cmux-tui/README.md", "cmux-tui/docs/protocol.md"],
        macos=False,
        web=False,
    )


def test_website_only_does_not_run_agent_session_resource_check() -> None:
    assert_areas(["web/app/page.tsx"], macos=False, web=True, agent_session_web=False)
    assert_areas(["scripts/ci/web_validation.py"], macos=False, web=True, agent_session_web=False)


def test_review_rules_skip_app_builds_but_preserve_unknown_and_mixed_inputs() -> None:
    paths = [".coderabbit.yaml", ".greptile/rules.md",
             ".github/review-bot-rules/user-facing-errors.md"]
    for changed in [[path] for path in paths] + [paths]:
        assert module.classify_files(changed) == module.ChangeAreas(
            macos=False,
            web=False,
            agent_session_web=False,
            swift_packages=False,
            release_build=False,
        )
    for unknown in (".greptile/new-policy.json", ".github/review-bot-rules/new-rule.md",
                    ".coderabbit.yml", ".github/swift-warning-budget.tsv"):
        actual = module.classify_files(paths + [unknown])
        assert actual.macos and actual.release_build, (unknown, actual)
    actual = module.classify_files(paths + ["Sources/App.swift"])
    assert actual.macos and actual.release_build, actual
    actual = module.classify_files(paths + ["web/app/page.tsx"])
    assert not actual.macos and actual.web, actual


def test_review_rules_workflow_skips_native_but_still_requires_linux_guards() -> None:
    _, outputs = run_detect_step_for_paths([
        ".coderabbit.yaml", ".greptile/rules.md",
        ".github/review-bot-rules/user-facing-errors.md",
    ])
    assert outputs == [
        "macos=false",
        "web=false",
        "agent_session_web=false",
        "swift_packages=false",
        "release_build=false",
    ]
    result = run_linux_preflight(linux_preflight_needs(
        outputs=dict(line.split("=", 1) for line in outputs), results={"guards": "failure"},
    ))
    assert result.returncode != 0, result.stdout


def test_agent_session_webview_sources_run_bundled_asset_check() -> None:
    assert_areas(
        ["webviews/src/agent-session/shared/message.test.ts"],
        macos=True,
        web=True,
        agent_session_web=True,
    )


def test_markdown_viewer_webview_app_does_not_run_agent_session_resource_check() -> None:
    assert_areas(
        ["Resources/markdown-viewer/webviews-app/index.js", "Resources/markdown-viewer/marked.min.js"],
        macos=True,
        web=True,
        agent_session_web=False,
    )


def test_root_agent_web_dependencies_run_web_and_macos() -> None:
    assert_areas(
        ["package.json", "bun.lock"],
        macos=True,
        web=True,
        agent_session_web=True,
    )


def test_ios_only_skips_main_macos_ci() -> None:
    assert_areas(["ios/cmux/ContentView.swift"], macos=False, web=False)


def test_ios_packages_keep_macos_dependency_coverage() -> None:
    # #50754 dropped the last Packages/iOS edge from the desktop graph, so an
    # iOS package edit no longer compiles the macOS app. A package the
    # desktop closure does reach still runs macOS (patched closure below).
    assert_areas(
        ["Packages/iOS/CmuxMobileRPC/Sources/CmuxMobileRPC/MobileTerminalLaneConnection.swift"],
        macos=False,
        web=False,
    )
    original = module.load_macos_ios_package_closure
    module.load_macos_ios_package_closure = lambda: frozenset({"Packages/iOS/CmuxMobileRPC"})
    try:
        assert_areas(
            ["Packages/iOS/CmuxMobileRPC/Sources/CmuxMobileRPC/MobileTerminalLaneConnection.swift"],
            macos=True,
            web=False,
        )
    finally:
        module.load_macos_ios_package_closure = original


def test_pbx_list_ids_accepts_bare_and_commented_references() -> None:
    body = textwrap.dedent(
        """\
        packageProductDependencies = (
            COMMENTED /* Root */,
            BARE,
        );
        """
    )

    assert module._pbx_list_ids(body, "packageProductDependencies") == [
        "COMMENTED",
        "BARE",
    ]


def test_pbx_list_ids_rejects_present_malformed_optional_lists() -> None:
    assert module._pbx_list_ids("name = cmux;", "dependencies") == []
    assert module._pbx_list_ids("dependencies = (\n);", "dependencies") == []

    for body in ("dependencies = (\nTARGET,\n", "dependencies = TARGET;"):
        try:
            module._pbx_list_ids(body, "dependencies")
        except ValueError as error:
            assert "unreadable pbx list dependencies" in str(error)
        else:
            raise AssertionError("present malformed optional PBX list must fail open")


def test_macos_ios_package_closure_matches_current_desktop_graph() -> None:
    # #50754 removed CmuxNext's test-only CmuxMobileRPC/CmuxMobileSSH path
    # dependencies; no macOS or Shared package names Packages/iOS since.
    assert module.macos_ios_package_closure(ROOT) == frozenset()


def test_ios_package_tests_skip_macos_compile_but_keep_package_lane() -> None:
    # Tests are never compiled into the desktop app target, so the macOS area
    # is neutralized here. No package in the macOS package lane depends on
    # CmuxMobileShellModel since the legacy iOS packages were deleted; its own
    # suite runs in test-ios.yml's mobile-core-linux job instead.
    actual = module.classify_files([
        "Packages/iOS/CmuxMobileShellModel/Tests/CmuxMobileShellModelTests/MacSurfaceRendererTests.swift"
    ])
    assert actual.macos is False, actual
    assert actual.release_build is False, actual
    assert actual.swift_packages is False, actual


def test_ios_package_routing_follows_desktop_dependency_closure() -> None:
    mac_relevant = (
        "CmuxMobileRPC",
        "CmuxMobileSSH",
        "CmuxMobileShellModel",
        "CmuxMobileSupport",
        "CmuxMobileTunnel",
    )
    original = module.load_macos_ios_package_closure
    module.load_macos_ios_package_closure = lambda: frozenset(
        f"Packages/iOS/{package}" for package in mac_relevant
    )
    try:
        for package in mac_relevant:
            path = f"Packages/iOS/{package}/Sources/{package}/Probe.swift"
            actual = module.classify_files([path])
            assert actual.macos is True, (path, actual)
            assert actual.release_build is True, (path, actual)
    finally:
        module.load_macos_ios_package_closure = original

    # The real desktop graph reaches no iOS package (#50754).
    for package in mac_relevant + ("CmuxMobileAnalytics", "CmuxMobileShellUI", "CmuxMobileDiagnostics"):
        path = f"Packages/iOS/{package}/Sources/{package}/Probe.swift"
        actual = module.classify_files([path])
        assert actual.macos is False, (path, actual)
        assert actual.release_build is False, (path, actual)


def test_ios_package_routing_preserves_nested_package_roots() -> None:
    original = module.load_macos_ios_package_closure
    module.load_macos_ios_package_closure = lambda: frozenset(
        {"Packages/iOS/Group/Leaf"}
    )
    try:
        covered = module.classify_files(
            ["Packages/iOS/Group/Leaf/Sources/Leaf/Probe.swift"]
        )
        sibling = module.classify_files(
            ["Packages/iOS/Group/Other/Sources/Other/Probe.swift"]
        )
    finally:
        module.load_macos_ios_package_closure = original

    assert covered.macos is True, covered
    assert covered.release_build is True, covered
    assert sibling.macos is False, sibling
    assert sibling.release_build is False, sibling


def test_recent_ios_pr_shapes_skip_unobservable_macos_compile() -> None:
    # PR #13441: iOS-only ShellUI sources plus an unrelated reusable guard workflow.
    pr_13441 = [
        ".github/workflows/ci-guards.yml",
        "Packages/iOS/CmuxMobileShellUI/Sources/CmuxMobileShellUI/TaskComposer/TaskComposerAttachmentPickerModifier.swift",
        "Packages/iOS/CmuxMobileShellUI/Sources/CmuxMobileShellUI/TaskComposer/TaskComposerAttachmentStager.swift",
        "Packages/iOS/CmuxMobileShellUI/Sources/CmuxMobileShellUI/TaskComposer/TaskComposerSheet+Attachments.swift",
        "Packages/iOS/CmuxMobileShellUI/Sources/CmuxMobileShellUI/TerminalComposerView.swift",
    ]
    actual = module.classify_files(pr_13441)
    assert actual.macos is False, actual
    assert actual.release_build is False, actual

    # PR #13459: iOS-only analytics plus web and docs work. Web still routes.
    pr_13459 = [
        "Packages/iOS/CmuxMobileAnalytics/Sources/CmuxMobileAnalytics/MobileNetworkOutcomeReporter.swift",
        "Packages/iOS/CmuxMobileAnalytics/Tests/CmuxMobileAnalyticsTests/MobileNetworkOutcomeReporterTests.swift",
        "docs/transport-sentry-diagnostics.md",
        "web/services/observability/mobileNetworkOutcome.ts",
        "web/tests/mobile-network-observability-route.test.ts",
    ]
    actual = module.classify_files(pr_13459)
    assert actual.macos is False, actual
    assert actual.release_build is False, actual
    assert actual.web is True, actual


def test_macos_ios_package_closure_is_derived_transitively() -> None:
    with tempfile.TemporaryDirectory() as temporary_directory:
        root = Path(temporary_directory)
        project = root / "cmux.xcodeproj"
        project.mkdir()
        (project / "project.pbxproj").write_text(
            textwrap.dedent(
                """\
                /* Begin PBXNativeTarget section */
                    TARGET /* cmux-next */ = {
                        isa = PBXNativeTarget;
                        name = "cmux-next";
                        packageProductDependencies = (
                            PRODUCT /* DesktopRoot */,
                        );
                    };
                /* End PBXNativeTarget section */

                /* Begin XCLocalSwiftPackageReference section */
                    ROOTREF /* XCLocalSwiftPackageReference "DesktopRoot" */ = {
                        isa = XCLocalSwiftPackageReference;
                        relativePath = Packages/macOS/DesktopRoot;
                    };
                /* End XCLocalSwiftPackageReference section */

                /* Begin XCSwiftPackageProductDependency section */
                    PRODUCT /* DesktopRoot */ = {
                        isa = XCSwiftPackageProductDependency;
                        package = ROOTREF /* XCLocalSwiftPackageReference "DesktopRoot" */;
                        productName = DesktopRoot;
                    };
                /* End XCSwiftPackageProductDependency section */
                """
            ),
            encoding="utf-8",
        )
        packages = {
            "Packages/macOS/DesktopRoot": (
                "DesktopRoot",
                '.package(path: "../../iOS/Bridge"),',
            ),
            "Packages/iOS/Bridge": (
                "Bridge",
                '.package(path: "../Leaf"),',
            ),
            "Packages/iOS/Leaf": ("Leaf", ""),
            "Packages/iOS/Ignored": ("Ignored", ""),
        }
        for directory, (name, dependency) in packages.items():
            package = root / directory
            package.mkdir(parents=True)
            dependencies = f"dependencies: [{dependency}]," if dependency else ""
            (package / "Package.swift").write_text(
                textwrap.dedent(
                    f"""\
                    // swift-tools-version: 6.0
                    import PackageDescription
                    let package = Package(
                        name: "{name}",
                        products: [.library(name: "{name}", targets: ["{name}"])],
                        {dependencies}
                        targets: [.target(name: "{name}")]
                    )
                    """
                ),
                encoding="utf-8",
            )

        assert module.macos_ios_package_closure(root) == frozenset(
            {"Packages/iOS/Bridge", "Packages/iOS/Leaf"}
        )


def test_macos_ios_package_closure_rejects_ambiguous_unowned_product() -> None:
    with tempfile.TemporaryDirectory() as temporary_directory:
        root = Path(temporary_directory)
        project = root / "cmux.xcodeproj"
        project.mkdir()
        (project / "project.pbxproj").write_text(
            textwrap.dedent(
                """\
                /* Begin PBXNativeTarget section */
                    TARGET /* cmux-next */ = {
                        isa = PBXNativeTarget;
                        name = "cmux-next";
                        packageProductDependencies = (
                            PRODUCTA /* RootA */,
                            PRODUCTB /* RootB */,
                            AMBIGUOUS /* SharedUI */,
                        );
                    };
                /* End PBXNativeTarget section */

                /* Begin XCLocalSwiftPackageReference section */
                    REFA /* XCLocalSwiftPackageReference "RootA" */ = {
                        isa = XCLocalSwiftPackageReference;
                        relativePath = Packages/macOS/RootA;
                    };
                    REFB /* XCLocalSwiftPackageReference "RootB" */ = {
                        isa = XCLocalSwiftPackageReference;
                        relativePath = Packages/macOS/RootB;
                    };
                /* End XCLocalSwiftPackageReference section */

                /* Begin XCSwiftPackageProductDependency section */
                    PRODUCTA /* RootA */ = {
                        isa = XCSwiftPackageProductDependency;
                        package = REFA /* XCLocalSwiftPackageReference "RootA" */;
                        productName = RootA;
                    };
                    PRODUCTB /* RootB */ = {
                        isa = XCSwiftPackageProductDependency;
                        package = REFB /* XCLocalSwiftPackageReference "RootB" */;
                        productName = RootB;
                    };
                    AMBIGUOUS /* SharedUI */ = {
                        isa = XCSwiftPackageProductDependency;
                        productName = SharedUI;
                    };
                /* End XCSwiftPackageProductDependency section */
                """
            ),
            encoding="utf-8",
        )
        for directory, name in (
            ("Packages/macOS/RootA", "RootA"),
            ("Packages/macOS/RootB", "RootB"),
        ):
            package = root / directory
            package.mkdir(parents=True)
            (package / "Package.swift").write_text(
                textwrap.dedent(
                    f"""\
                    // swift-tools-version: 6.0
                    import PackageDescription
                    let package = Package(
                        name: "{name}",
                        products: [
                            .library(name: "{name}", targets: ["{name}"]),
                            .library(name: "SharedUI", targets: ["{name}"]),
                        ],
                        targets: [.target(name: "{name}")]
                    )
                    """
                ),
                encoding="utf-8",
            )

        try:
            module.macos_ios_package_closure(root)
        except ValueError:
            pass
        else:
            raise AssertionError("ambiguous package product ownership must fail open")


def test_macos_ios_package_closure_rejects_xcode_path_escape() -> None:
    with tempfile.TemporaryDirectory() as temporary_directory:
        root = Path(temporary_directory) / "repo"
        root.mkdir()
        project = root / "cmux.xcodeproj"
        project.mkdir()
        (project / "project.pbxproj").write_text(
            textwrap.dedent(
                """\
                /* Begin PBXNativeTarget section */
                    TARGET /* cmux-next */ = {
                        isa = PBXNativeTarget;
                        name = "cmux-next";
                        packageProductDependencies = (
                            PRODUCT /* Escape */,
                        );
                    };
                /* End PBXNativeTarget section */

                /* Begin XCLocalSwiftPackageReference section */
                    ESCAPE /* XCLocalSwiftPackageReference "Escape" */ = {
                        isa = XCLocalSwiftPackageReference;
                        relativePath = ../outside;
                    };
                /* End XCLocalSwiftPackageReference section */

                /* Begin XCSwiftPackageProductDependency section */
                    PRODUCT /* Escape */ = {
                        isa = XCSwiftPackageProductDependency;
                        package = ESCAPE /* XCLocalSwiftPackageReference "Escape" */;
                        productName = Escape;
                    };
                /* End XCSwiftPackageProductDependency section */
                """
            ),
            encoding="utf-8",
        )
        outside = root.parent / "outside"
        outside.mkdir()
        (outside / "Package.swift").write_text(
            '// swift-tools-version: 6.0\nimport PackageDescription\n',
            encoding="utf-8",
        )

        try:
            module.macos_ios_package_closure(root)
        except ValueError as error:
            assert "escapes repository" in str(error)
        else:
            raise AssertionError("escaping Xcode package roots must fail open")


def test_ios_package_dependency_parser_failure_fails_open_to_macos() -> None:
    original = module.load_macos_ios_package_closure
    module.load_macos_ios_package_closure = lambda: None
    try:
        actual = module.classify_files(
            ["Packages/iOS/CmuxMobileAnalytics/Sources/CmuxMobileAnalytics/AnalyticsEmitter.swift"]
        )
    finally:
        module.load_macos_ios_package_closure = original

    assert actual.macos is True, actual
    assert actual.release_build is True, actual


def test_app_source_runs_macos() -> None:
    assert_areas(["Sources/AppDelegate.swift"], macos=True, web=False)


def test_workflow_changes_run_everything() -> None:
    assert_areas(
        [".github/workflows/ci.yml"],
        macos=True,
        web=True,
        agent_session_web=True,
    )


def test_publishing_helpers_skip_unrelated_product_builds() -> None:
    helpers = ["scripts/ci/download-run-artifact.py", "scripts/prebuild_sparkle_deltas.sh", "scripts/sparkle_generate_appcast.sh", "scripts/build-sign-upload.sh"]
    for path in helpers:
        actual = module.classify_files([path])
        assert not any((actual.macos, actual.web, actual.agent_session_web, actual.swift_packages, actual.release_build)), (path, actual)
    actual = module.classify_files(helpers + ["Sources/AppDelegate.swift"])
    assert actual.macos and actual.release_build
    actual = module.classify_files(helpers + ["scripts/ci/unknown_publishing_helper.py"])
    assert actual.macos and actual.release_build and actual.web
    result, outputs = run_detect_step_for_paths(helpers + [".github/workflows/nightly.yml", "tests/test_sparkle_generate_appcast_no_deltas.sh"])
    assert outputs == ["macos=false", "web=false", "agent_session_web=false", "swift_packages=false", "release_build=false"], (result.stdout, outputs)


def test_macos_admission_control_helpers_run_admission_without_web_or_release() -> None:
    for path in (
        "scripts/ci/build_input_fingerprint.py",
        "scripts/ci/find_admitted_build.py",
    ):
        actual = module.classify_files([path])
        assert actual.macos is True, (path, actual)
        assert actual.web is False, (path, actual)
        assert actual.agent_session_web is False, (path, actual)
        assert actual.release_build is False, (path, actual)


def test_macos_test_product_ci_helpers_run_admission_without_web_or_release() -> None:
    for path in (
        "scripts/ci/app_host_test_products.py",
        "scripts/ci/parallel_artifact_download.py",
        "scripts/ci/canonical-build-root.sh",
        "scripts/ci/compile-app-host-test-product.sh",
        "scripts/ci/product_input_identity.py",
        "scripts/ci/peer_product_source.py",
        "scripts/ci/relocate_package_framework_rpaths.py",
        "scripts/ci/restore-app-host-test-product.sh",
        "scripts/ci/reuse_app_host_products.py",
        "scripts/ci/sanitize-xcode-source-packages-cache.py",
    ):
        actual = module.classify_files([path])
        assert actual.macos is True, (path, actual)
        assert actual.web is False, (path, actual)
        assert actual.agent_session_web is False, (path, actual)
        assert actual.release_build is False, (path, actual)


def test_unknown_ci_helper_still_fails_open_to_every_area_the_lane_can_reach() -> None:
    actual = module.classify_files(["scripts/ci/future_unknown_helper.py"])
    assert actual.macos is True
    assert actual.web is True
    assert actual.agent_session_web is True
    assert actual.release_build is True


def test_guard_workflow_and_self_hosted_guard_skip_product_areas() -> None:
    for path in (
        ".github/workflows/ci-guards.yml",
        "tests/test_ci_self_hosted_guard.sh",
    ):
        assert_areas([path], macos=False, web=False)


def test_reusable_web_workflow_edit_runs_every_owned_web_job() -> None:
    actual = module.classify_files([".github/workflows/ci-web.yml"])
    assert actual.macos is False
    assert actual.web is True
    assert actual.agent_session_web is True
    assert actual.release_build is False


def test_reusable_macos_workflow_edit_runs_owned_macos_jobs() -> None:
    actual = module.classify_files([".github/workflows/ci-macos.yml"])
    assert actual.macos is True
    assert actual.web is False
    assert actual.agent_session_web is False
    assert actual.release_build is True


def test_other_workflow_changes_skip_macos_and_web() -> None:
    # Unrelated workflow edits are validated by the guard lane and by their
    # own workflow triggers. The reusable guard workflow itself is part of CI
    # routing and is intentionally covered by the fail-open assertion above.
    assert_areas(
        [".github/workflows/relay-tls.yml", ".github/actionlint.yaml"],
        macos=False,
        web=False,
    )


def test_linux_registry_changes_skip_native_but_preserve_native_changes() -> None:
    base = 'version = 1\n[[test]]\npath = "tests/native.py"\nlane = "macos-shell"\n'
    guard = '\n[[test]]\npath = "tests/guard.py"\nlane = "linux-guard"\n'
    assert module.test_registry_change_is_linux_only(base, base + guard)
    assert module.test_registry_change_is_linux_only(base + guard, base)
    assert module.test_registry_change_is_linux_only(base, base + '\n# comment\n')
    # The split into area fragments re-ordered the entries; order alone is no native change.
    two = base + '\n[[test]]\npath = "tests/native2.py"\nlane = "macos-shell"\n'
    swapped = 'version = 1\n[[test]]\npath = "tests/native2.py"\nlane = "macos-shell"\n' + base.removeprefix('version = 1\n')
    assert module.test_registry_change_is_linux_only(two, swapped)
    # The registry has serial entries; one is no reason to treat every edit as native.
    serial_native = base + 'serial = true\n'
    assert module.test_registry_change_is_linux_only(serial_native, serial_native + guard)
    assert module.test_registry_change_is_linux_only(base, base + guard + 'serial = true\n')
    assert not module.test_registry_change_is_linux_only(base, serial_native), "a native entry's serial is native"
    # An unchanged guard entry with requirements (the registry's fish one) does not make every edit native.
    fish_guard = '\n[[test]]\npath = "tests/fish.py"\nlane = "linux-guard"\nrequirements = ["fish"]\n'
    assert module.test_registry_change_is_linux_only(base + fish_guard, base + fish_guard + guard)
    assert not module.test_registry_change_is_linux_only(base, base + fish_guard), "adding one still needs fish"
    for candidate in (
        base.replace('macos-shell', 'linux-guard'),
        base.replace('native.py', 'other.py'),
        base + 'requirements = ["fish"]\n',
        base.replace('version = 1', 'version = 2'),
        'invalid TOML',
        base + guard + guard,
    ):
        assert not module.test_registry_change_is_linux_only(base, candidate), candidate
    assert not module.test_registry_change_is_linux_only('invalid TOML', base)


def test_workflow_registry_fragment_diff_reaches_normal_and_trusted_router() -> None:
    """The registry split into tests/test-execution.d/<area>.toml: a fragment edit is judged the same way."""
    fragment = "tests/test-execution.d/other.toml"
    base = '[[test]]\npath = "tests/native.py"\nlane = "macos-shell"\n'
    guard = '\n[[test]]\npath = "tests/guard.py"\nlane = "linux-guard"\n'
    for policy_change in ([], ["scripts/ci/detect_ci_change_areas.py"]):
        for candidate, expected in ((base + guard, "false"),
                                    (base.replace("native.py", "other.py"), "true")):
            result, outputs = run_detect_step_for_paths(
                [fragment, *policy_change],
                base_files={fragment: base}, head_files={fragment: candidate},
            )
            assert f"macos={expected}" in outputs, (result.stdout, result.stderr)
            assert f"release_build={expected}" in outputs, outputs


def test_registry_cli_uses_base_and_keeps_mixed_product_changes() -> None:
    base = 'version = 1\n[[test]]\npath = "tests/native.py"\nlane = "macos-shell"\n'
    with tempfile.TemporaryDirectory() as temp_dir:
        root = Path(temp_dir)
        (root / 'tests').mkdir()
        head = root / 'tests/test-execution.toml'
        head.write_text(base + '\n[[test]]\npath = "tests/guard.py"\nlane = "linux-guard"\n')
        before = root / 'base.toml'
        before.write_text(base)
        files = root / 'files.txt'
        files.write_text('tests/test-execution.toml\n')
        env = {**os.environ, 'CMUX_CI_HEAD_TEST_REFERENCE_ROOT': str(root)}
        command = [sys.executable, str(HELPER), '--event-name', 'pull_request',
                   '--files-from', str(files), '--test-registry-base', str(before)]
        result = subprocess.run(command, env=env, capture_output=True, text=True, check=True)
        assert 'macos=false' in result.stdout, result.stdout
        assert 'release_build=false' in result.stdout, result.stdout
        files.write_text('tests/test-execution.toml\nSources/AppDelegate.swift\n')
        result = subprocess.run(command, env=env, capture_output=True, text=True, check=True)
        assert 'macos=true' in result.stdout, result.stdout
        before.unlink()
        files.write_text('tests/test-execution.toml\n')
        result = subprocess.run(command, env=env, capture_output=True, text=True, check=True)
        assert 'macos=true' in result.stdout, result.stdout


def test_guard_only_tests_skip_macos() -> None:
    # Referenced only by Linux jobs in the CI caller or reusable guard workflow.
    assert_areas(["tests/test_ci_self_hosted_guard.sh"], macos=False, web=False)
    assert_areas(
        [".github/workflows/ios-testflight.yml", "tests/test_ios_testflight_main_push_filter.py"],
        macos=False,
        web=False,
    )


def test_tests_run_by_macos_jobs_run_macos() -> None:
    assert_areas(["tests/test_issue_11257_prompt_command_export.py"], macos=True, web=False)
    # A macOS job runs these through a glob.
    assert_areas(["tests/test_nushell_integration_hooks.py"], macos=True, web=False)
    # Shared by a Linux guard job and release-build.
    assert_areas(["tests/test_install_cmux_tui_client.sh"], macos=True, web=False)


def test_unreferenced_tests_run_macos() -> None:
    # Nothing in ci.yml names it, so a macOS-run test may import it.
    assert_areas(["tests/some_new_helper.py"], macos=True, web=False)


def test_guard_only_change_with_app_source_runs_macos() -> None:
    assert_areas(
        [".github/workflows/relay-tls.yml", "Sources/AppDelegate.swift"],
        macos=True,
        web=False,
    )


def test_only_a_plainly_linux_job_makes_a_test_guard_only() -> None:
    def workflow(runs_on: str) -> str:
        return (
            "name: CI\njobs:\n  guard:\n"
            "    runs-on: ${{ vars.LINUX_RUNNER || 'blacksmith-4vcpu-ubuntu-2404' }}\n"
            "    steps:\n      - run: python3 tests/test_guard.py\n"
            f"  other:\n    runs-on:{runs_on}\n"
            "    steps:\n      - run: python3 tests/test_other.py\n"
        )

    for runs_on in (
        " ${{ matrix.runner }}",
        " ${{ needs.pick.outputs.runner }}",
        "\n      - self-hosted\n      - arm64",
        "\n      group: big-macs",
        " ${{ vars.MACOS_RUNNER_15 || 'blacksmith-6vcpu-macos-15' }}",
        " ${{ vars.LINUX_RUNNER || vars.MACOS_RUNNER_15 }}",
    ):
        references = module.macos_job_test_references(workflow(runs_on))
        assert module.is_guard_only_test("tests/test_guard.py", references), runs_on
        assert not module.is_guard_only_test("tests/test_other.py", references), runs_on

    references = module.macos_job_test_references(workflow(" ubuntu-24.04"))
    assert module.is_guard_only_test("tests/test_other.py", references)


CI_DIFF_BASE = """name: CI
on:
  pull_request:
env:
  FOO: "1"
jobs:
  changes:
    runs-on: ${{ vars.LINUX_RUNNER || 'blacksmith-4vcpu-ubuntu-2404' }}
    steps:
      - run: route
  workflow-guard-tests:
    runs-on: ${{ vars.LINUX_RUNNER || 'blacksmith-4vcpu-ubuntu-2404' }}
    steps:
      - run: guard
  macos-compile-admission:
    runs-on: ${{ vars.MACOS_RUNNER_15 || 'blacksmith-6vcpu-macos-15' }}
    steps:
      - run: compile
  ci-status:
    runs-on: ${{ vars.LINUX_RUNNER || 'blacksmith-4vcpu-ubuntu-2404' }}
    steps:
      - run: gate
"""


def test_ci_workflow_change_is_linux_only_for_linux_job_edits() -> None:
    linux_only = module.ci_workflow_change_is_linux_only
    assert linux_only(CI_DIFF_BASE, CI_DIFF_BASE.replace("- run: guard", "- run: guard\n      - run: more"))
    added_linux_job = CI_DIFF_BASE.replace(
        "  ci-status:",
        "  new-linux:\n    runs-on: ubuntu-24.04\n    steps:\n      - run: x\n  ci-status:",
    )
    assert linux_only(CI_DIFF_BASE, added_linux_job)


def test_ci_workflow_change_runs_macos_when_it_could_matter() -> None:
    linux_only = module.ci_workflow_change_is_linux_only
    for head in (
        CI_DIFF_BASE.replace("- run: compile", "- run: compile --faster"),
        CI_DIFF_BASE.replace("blacksmith-6vcpu-macos-15", "blacksmith-6vcpu-macos-26"),
        CI_DIFF_BASE.replace('FOO: "1"', 'FOO: "2"'),
        CI_DIFF_BASE.replace("- run: route", "- run: route --differently"),
        CI_DIFF_BASE.replace("- run: gate", "- run: gate || true"),
        # A Linux job that becomes a macOS job, and a removed macOS job.
        CI_DIFF_BASE.replace(
            "  workflow-guard-tests:\n    runs-on: ${{ vars.LINUX_RUNNER || 'blacksmith-4vcpu-ubuntu-2404' }}",
            "  workflow-guard-tests:\n    runs-on: ${{ matrix.runner }}",
        ),
        CI_DIFF_BASE.replace(
            "  macos-compile-admission:\n    runs-on: ${{ vars.MACOS_RUNNER_15 || 'blacksmith-6vcpu-macos-15' }}\n    steps:\n      - run: compile\n",
            "",
        ),
        "not a workflow",
    ):
        assert not linux_only(CI_DIFF_BASE, head), head
    assert not linux_only("not a workflow", CI_DIFF_BASE)
    assert not linux_only(CI_DIFF_BASE, CI_DIFF_BASE)


def edit_job(workflow: str, job: str, marker: str = "# edited") -> str:
    """Append a comment line to one top-level job's block."""
    parts = module.split_workflow_jobs(workflow)
    assert parts is not None
    preamble, jobs = parts
    assert job in jobs, job
    edited = jobs[job].rstrip("\n") + f"\n    {marker}\n\n"
    # The split drops each job's two-space indent.
    return preamble + "\njobs:\n" + "".join(
        "  " + (edited if name == job else block) for name, block in jobs.items()
    )


def areas(**selected: bool) -> object:
    return module.ChangeAreas(**{
        name: selected.get(name, False)
        for name in ("macos", "web", "agent_session_web", "swift_packages", "release_build")
    })


def test_ci_workflow_job_edits_select_only_the_area_they_call() -> None:
    real = CI_WORKFLOW.read_text(encoding="utf-8")
    change_areas = module.ci_workflow_change_areas
    # Plainly Linux jobs, including the gates that decide whether macOS runs
    # without executing Mac work themselves, select nothing.
    for job in ("macos-admission-gate", "static-preflight", "linux-preflight"):
        assert change_areas(real, edit_job(real, job)) == areas(), job
    # A caller job selects the area of the reusable workflow it calls: its
    # `with:` inputs, `if:` and `needs:` all live in that block.
    assert change_areas(real, edit_job(real, "macos")) == areas(macos=True, release_build=True)
    assert change_areas(real, edit_job(real, "web")) == areas(web=True, agent_session_web=True)
    assert change_areas(
        real, edit_job(edit_job(real, "macos"), "macos-admission-gate"),
    ) == areas(macos=True, release_build=True)


def test_ci_workflow_job_edits_fail_open_when_the_area_is_unknown() -> None:
    real = CI_WORKFLOW.read_text(encoding="utf-8")
    change_areas = module.ci_workflow_change_areas
    # Routing jobs, the preamble every job inherits, callers of workflows
    # without a product area, and non-Linux jobs outside a called workflow.
    for head in (
        edit_job(real, "changes"),
        edit_job(real, "ci-status"),
        edit_job(real, "guards"),
        edit_job(real, "browser"),
        real.replace("\njobs:\n", "\n# preamble edit\njobs:\n", 1),
        "not a workflow",
        real,
    ):
        assert change_areas(real, head) is None
    # The macOS caller keeps macOS when it is renamed or removed.
    renamed = real.replace("\n  macos:\n", "\n  macos-renamed:\n", 1)
    assert change_areas(real, renamed) == areas(macos=True, release_build=True)


def test_ci_workflow_areas_route_through_classify_files() -> None:
    selected = module.classify_files(
        [module.CI_WORKFLOW_PATH], ci_workflow_areas=areas(web=True),
    )
    assert selected == areas(web=True)
    assert module.classify_files([module.CI_WORKFLOW_PATH]) == areas(
        macos=True, web=True, agent_session_web=True, release_build=True,
    )


def test_macos_workflow_job_edits_select_release_only_for_release_jobs() -> None:
    real = MACOS_WORKFLOW.read_text(encoding="utf-8")
    change_areas = module.macos_workflow_change_areas
    mac_only = areas(macos=True)
    with_release = areas(macos=True, release_build=True)
    for job in ("macos-compile-admission", "cli-product-tests"):
        assert change_areas(real, edit_macos_job(real, job)) == mac_only, job
    # swift-package-tests produces the helper release-build consumes through
    # its outputs, and macos-status reports the Release verdict.
    for job in ("release-admission", "release-build", "swift-package-tests", "macos-status"):
        assert change_areas(real, edit_macos_job(real, job)) == with_release, job
    assert change_areas(
        real, edit_macos_job(edit_macos_job(real, "cli-product-tests"), "release-build"),
    ) == with_release
    for head in (
        real.replace("\njobs:\n", "\nconcurrency: edited\njobs:\n", 1),
        "not a workflow",
        real,
    ):
        assert change_areas(real, head) is None


def edit_macos_job(workflow: str, job: str) -> str:
    """Change one ci-macos.yml job; a comment alone changes no job there."""
    return edit_job(workflow, job, marker="edited: true")


def test_macos_workflow_comment_edits_change_no_job() -> None:
    real = MACOS_WORKFLOW.read_text(encoding="utf-8")
    change_areas = module.macos_workflow_change_areas
    # The macOS area still runs the file; no job's own lane does.
    for job in ("release-build", "cli-product-tests", "macos-compile-admission"):
        assert change_areas(real, edit_job(real, job)) == areas(macos=True), job
    in_preamble = real.replace("\njobs:\n", "\n# preamble comment\njobs:\n", 1)
    assert change_areas(real, in_preamble) == areas(macos=True)


def test_macos_workflow_input_edits_reach_only_the_jobs_that_read_them() -> None:
    real = MACOS_WORKFLOW.read_text(encoding="utf-8")
    change_areas = module.macos_workflow_change_areas
    entry = "      pr_xcode_app:\n        required: false\n        default: \"\"\n        type: string\n"
    assert entry in real
    # A new input nothing reads yet reaches no job.
    added = real.replace(entry, entry + "      new_knob:\n        required: false\n        default: \"\"\n        type: string\n", 1)
    assert change_areas(real, added) == areas(macos=True)
    # A changed input reaches every job that reads it, and no other.
    changed = real.replace(entry, entry.replace('default: ""', 'default: "x"'), 1)
    jobs = module.split_workflow_jobs(real)[1]
    readers = {name for name, block in jobs.items() if "inputs.pr_xcode_app" in block}
    assert readers and readers != set(jobs)
    assert change_areas(real, changed) == areas(
        macos=True,
        release_build=bool(readers & module._release_jobs(jobs)),
    )
    # release_build itself is read by the Release jobs.
    release_entry = "      release_build:\n        required: true\n        type: string\n"
    assert release_entry in real
    retyped = real.replace(release_entry, release_entry.replace("required: true", "required: false"), 1)
    assert change_areas(real, retyped).release_build
    # An input the workflow's own env reads reaches every job through it.
    macos_entry = "      macos:\n        required: true\n        type: string\n"
    env_anchor = "\nenv:\n"
    assert macos_entry in real and real.count(env_anchor) == 1
    reads_input = real.replace(env_anchor, env_anchor + "  CMUX_ROUTING_PROBE: ${{ inputs.macos }}\n", 1)
    assert "inputs.macos" in module.split_workflow_jobs(reads_input)[0]
    assert change_areas(
        reads_input, reads_input.replace(macos_entry, macos_entry.replace("required: true", "required: false"), 1),
    ) is None
    # Anything else above `jobs:` still reaches every job.
    assert change_areas(real, real.replace("permissions:\n  contents: read", "permissions:\n  contents: write", 1)) is None


def test_macos_workflow_input_parsing_refuses_what_it_cannot_split() -> None:
    real = MACOS_WORKFLOW.read_text(encoding="utf-8")
    change_areas = module.macos_workflow_change_areas
    entry = "      pr_admission_route:\n        required: false\n        default: \"\"\n        type: string\n"
    assert entry in real
    # A trailing comment still names the input it opens.
    commented = real.replace(entry, entry.replace("pr_admission_route:", "pr_admission_route: # set by pr_runner_pool.py"), 1)
    edited = commented.replace(
        "pr_admission_route: # set by pr_runner_pool.py\n        required: false\n        default: \"\"",
        "pr_admission_route: # set by pr_runner_pool.py\n        required: false\n        default: \"true\"", 1,
    )
    assert commented != edited
    assert change_areas(commented, edited) == change_areas(real, real.replace(entry, entry.replace('default: ""', 'default: "true"'), 1))
    assert change_areas(commented, edited).macos
    # A flow-style input cannot be split, so every job runs.
    flow = real.replace(entry, entry + '      release_flavor: {type: string, required: false, default: "a"}\n', 1)
    assert change_areas(flow, flow.replace('default: "a"}', 'default: "b"}')) is None


def test_macos_workflow_release_feeders_are_derived_from_outputs() -> None:
    base = (
        "name: M\non: workflow_call\njobs:\n"
        "  compile:\n    runs-on: macos-15\n    outputs:\n      key: x\n    steps:\n      - run: a\n"
        "  helper:\n    runs-on: macos-15\n    outputs:\n      path: y\n    steps:\n      - run: b\n"
        "  shard:\n    runs-on: macos-15\n    needs: compile\n"
        "    steps:\n      - run: ${{ needs.compile.outputs.key }}\n"
        "  release:\n    needs: [compile, helper]\n"
        "    if: ${{ inputs.release_build == 'true' && needs.compile.result == 'success' }}\n"
        "    runs-on: macos-15\n    steps:\n      - run: ${{ needs.helper.outputs.path }}\n"
    )
    change_areas = module.macos_workflow_change_areas
    assert change_areas(base, base.replace("- run: a", "- run: a2")) == areas(macos=True)
    assert change_areas(base, base.replace("- run: b", "- run: b2")) == areas(macos=True, release_build=True)
    assert change_areas(base, base.replace("- run: ${{ needs.compile", "- run: x ${{ needs.compile")) == areas(macos=True)
    assert change_areas(base, base.replace("- run: ${{ needs.helper", "- run: x ${{ needs.helper")) == areas(
        macos=True, release_build=True,
    )


def test_macos_workflow_areas_route_through_classify_files() -> None:
    path = ".github/workflows/ci-macos.yml"
    assert module.classify_files([path], macos_workflow_areas=areas(macos=True)) == areas(macos=True)
    # Without a job-by-job comparison every job runs, the Release build included.
    assert module.classify_files([path]) == areas(macos=True, release_build=True)


def test_workflow_routes_macos_shard_edit_without_release_build() -> None:
    real = MACOS_WORKFLOW.read_text(encoding="utf-8")
    path = ".github/workflows/ci-macos.yml"
    shard = edit_macos_job(real, "cli-product-tests")
    release = edit_macos_job(real, "release-build")
    # The normal router, and the trusted base router a policy edit selects.
    for policy_change in ([], ["scripts/ci/detect_ci_change_areas.py"]):
        for head, release_build in ((shard, "false"), (release, "true")):
            _, outputs = run_detect_step_for_paths(
                [path, *policy_change],
                head_files={
                    path: head,
                    **{p: HELPER.read_text(encoding="utf-8") + "\n# policy edit\n" for p in policy_change},
                },
            )
            assert "macos=true" in outputs, (policy_change, outputs)
            assert f"release_build={release_build}" in outputs, (policy_change, outputs)
            assert "web=false" in outputs, (policy_change, outputs)


def run_detect_step_for_ci_workflow_edit(base: str, head: str) -> tuple[subprocess.CompletedProcess[str], list[str]]:
    script = detect_step_script()
    with tempfile.TemporaryDirectory() as temp_dir:
        repo = Path(temp_dir)
        runner_temp = Path(temp_dir) / "runner-temp"
        subprocess.run(["git", "init", "-q"], cwd=repo, check=True)
        subprocess.run(["git", "config", "user.email", "ci@example.test"], cwd=repo, check=True)
        subprocess.run(["git", "config", "user.name", "CI Test"], cwd=repo, check=True)
        write_router_helper(repo)
        workflow = repo / ".github" / "workflows" / "ci.yml"
        workflow.parent.mkdir(parents=True, exist_ok=True)
        workflow.write_text(base, encoding="utf-8")
        subprocess.run(["git", "add", "."], cwd=repo, check=True)
        subprocess.run(["git", "commit", "-q", "-m", "base"], cwd=repo, check=True)
        base_sha = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, text=True).strip()
        workflow.write_text(head, encoding="utf-8")
        subprocess.run(["git", "commit", "-q", "-am", "head"], cwd=repo, check=True)
        head_sha = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, text=True).strip()
        output_path = repo / "github-output.txt"
        env = {
            **os.environ,
            "EVENT_NAME": "pull_request",
            "BASE_SHA": base_sha,
            "HEAD_SHA": head_sha,
            "MERGE_SHA": head_sha,
            "GITHUB_OUTPUT": str(output_path),
            # The trusted base router lays its checkout out under $RUNNER_TEMP,
            # and the step runs under `set -u`. GitHub sets it; a local run
            # does not, so without this the suite only passes inside CI.
            "RUNNER_TEMP": os.environ.get("RUNNER_TEMP") or str(runner_temp),
        }
        result = subprocess.run(
            ["bash", "-c", isolate_ci_tmp(script, repo)], cwd=repo, env=env, text=True,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True,
        )
        return result, output_path.read_text(encoding="utf-8").splitlines()


def test_workflow_routes_linux_only_ci_workflow_edit_away_from_macos() -> None:
    _, outputs = run_detect_step_for_ci_workflow_edit(
        CI_DIFF_BASE, CI_DIFF_BASE.replace("- run: guard", "- run: guard\n      - run: more")
    )
    assert outputs == [
        "macos=false",
        "web=false",
        "agent_session_web=false",
        "swift_packages=false",
        "release_build=false",
    ]


def test_workflow_routes_top_level_macos_job_edit_as_control_plane_only() -> None:
    _, outputs = run_detect_step_for_ci_workflow_edit(
        CI_DIFF_BASE, CI_DIFF_BASE.replace("- run: compile", "- run: compile --faster")
    )
    assert outputs == [
        "macos=false",
        "web=false",
        "agent_session_web=false",
        "swift_packages=false",
        "release_build=false",
    ]


def test_indirect_guard_profile_references_follow_invoking_runner() -> None:
    indirect = frozenset({"tests/test_guard_profile_owned.py"})

    linux_workflow = (
        "name: Guards\njobs:\n  guard:\n"
        "    runs-on: ${{ vars.LINUX_RUNNER || 'blacksmith-4vcpu-ubuntu-2404' }}\n"
        "    steps:\n"
        "      - run: python3 scripts/ci/cmux_workload_profile.py run cmux.ci.guard\n"
    )
    references = module.macos_job_test_references(linux_workflow, indirect)
    assert module.is_guard_only_test("tests/test_guard_profile_owned.py", references)

    macos_workflow = linux_workflow.replace(
        "${{ vars.LINUX_RUNNER || 'blacksmith-4vcpu-ubuntu-2404' }}",
        "${{ vars.MACOS_RUNNER_15 || 'blacksmith-6vcpu-macos-15' }}",
    )
    references = module.macos_job_test_references(macos_workflow, indirect)
    assert not module.is_guard_only_test("tests/test_guard_profile_owned.py", references)


def test_macos_test_references_fail_open_without_ci_workflow() -> None:
    assert module.macos_job_test_references("jobs:\n") is None
    assert module.macos_job_test_references("not a workflow") is None


def ci_router_trigger_problems(workflow: str) -> list[str]:
    """Why ci.yml would not run its router on every pull request event.

    The only path filter allowed is the docs-only block scripts/ci/docs_only_paths.py writes under pull_request
    (#47195): docs-only-fallback.yml calls ci.yml when that block could have skipped it wrongly. There is no merge
    queue, so no merge_group trigger (RFD 0217 cut row R27)."""
    spec = importlib.util.spec_from_file_location("docs_only_paths_for_router", ROOT / "scripts" / "ci" / "docs_only_paths.py")
    assert spec and spec.loader
    docs = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(docs)
    problems = []
    on = yaml.load(workflow, Loader=yaml.BaseLoader)["on"]
    pull_request = on.get("pull_request") or {}
    if pull_request.get("types") != ["opened", "synchronize", "reopened", "labeled", "ready_for_review"]:
        problems.append(f"pull_request types are {pull_request.get('types')!r}")
    if set(pull_request) - {"types", "paths"}:
        problems.append(f"pull_request has other filters: {sorted(set(pull_request) - {'types', 'paths'})}")
    if "paths" in pull_request and pull_request["paths"] != list(docs.DOCS_ONLY_PATHS):
        problems.append("pull_request paths are not the synced docs-only block")
    block = "\n".join(docs.block("    "))
    if "paths" in pull_request and block not in workflow:
        problems.append("the docs-only block drifted from scripts/ci/docs_only_paths.py")
    if "merge_group" in on:
        problems.append("a merge_group trigger (RFD 0217 cut it: there is no merge queue)")
    if len(re.findall(r"(?m)^\s*paths:", workflow)) != workflow.count(docs.BEGIN):
        problems.append("a paths: filter outside the docs-only block")
    if re.search(r"(?m)^\s*paths-ignore:", workflow):
        problems.append("a paths-ignore filter")
    return problems


def test_ci_router_runs_on_every_pr() -> None:
    assert ci_router_trigger_problems(CI_WORKFLOW.read_text(encoding="utf-8")) == []


def test_ci_router_trigger_check_catches_a_merge_group_or_extra_paths() -> None:
    workflow = CI_WORKFLOW.read_text(encoding="utf-8")
    assert ci_router_trigger_problems(workflow.replace("  workflow_call:\n", "  merge_group:\n  workflow_call:\n", 1))
    assert ci_router_trigger_problems(workflow.replace("  workflow_call:\n", "  push:\n    paths: [\"x/**\"]\n  workflow_call:\n", 1))
    assert ci_router_trigger_problems(workflow.replace(", labeled, ready_for_review]", ", labeled, unlabeled, ready_for_review]", 1))
    assert ci_router_trigger_problems(workflow.replace(", ready_for_review]", "]", 1))
    assert ci_router_trigger_problems(workflow.replace('      - "!**/*.md"\n', "", 1))


def test_ci_label_only_reruns_preserve_inflight_compile() -> None:
    workflow = CI_WORKFLOW.read_text(encoding="utf-8")
    expected = (
        "cancel-in-progress: ${{ github.event_name == 'pull_request' "
        "&& github.event.action != 'labeled' && github.event.action != 'unlabeled' }}"
    )
    assert expected in workflow



def detect_step_script(workflow_path: Path = CI_WORKFLOW) -> str:
    lines = workflow_path.read_text(encoding="utf-8").splitlines()
    for index, line in enumerate(lines):
        if line == "      - name: Detect CI change areas":
            for run_index in range(index + 1, len(lines)):
                if lines[run_index] == "        run: |":
                    body: list[str] = []
                    for body_line in lines[run_index + 1 :]:
                        if body_line.startswith("          "):
                            body.append(body_line[10:])
                            continue
                        if not body_line.strip():
                            body.append("")
                            continue
                        break
                    return "\n".join(body)
            break
    raise AssertionError("Detect CI change areas run block not found")


def workflow_job_block(job_name: str, workflow_path: Path = CI_WORKFLOW) -> str:
    lines = workflow_path.read_text(encoding="utf-8").splitlines()
    marker = f"  {job_name}:"
    for index, line in enumerate(lines):
        if line == marker:
            body = [line]
            for body_line in lines[index + 1 :]:
                if body_line.startswith("  ") and not body_line.startswith("    ") and body_line.strip():
                    break
                body.append(body_line)
            return "\n".join(body)
    raise AssertionError(f"{job_name} job not found")


CI_CHANGED_FILES = "${RUNNER_TEMP}/cmux-ci-changed-files.txt"


def changed_files_from_env(script: str) -> str:
    """Make a changes-job step read its changed-file list from $CHANGED_FILES.

    Fails when the step no longer names the list's path: a replace that
    matches nothing would leave the step writing to an unset $RUNNER_TEMP
    (the 20-red class after #49195 moved the file off /tmp).
    """
    assert CI_CHANGED_FILES in script, f"step no longer names {CI_CHANGED_FILES}"
    return script.replace(CI_CHANGED_FILES, '"$CHANGED_FILES"')



def isolate_ci_tmp(script: str, directory: Path) -> str:
    """Point a workflow step's fixed /tmp/cmux-* files into `directory`.

    On a runner each job has its own /tmp. Locally, two suites on one host (a
    parallel guard sweep, or another checkout) would share and overwrite
    those files: one run then reads another's changed-file list, sees an empty
    diff, and routes nothing.
    """
    for prefix in ("/tmp/cmux-", "${RUNNER_TEMP}/cmux-", "$RUNNER_TEMP/cmux-"):
        script = script.replace(prefix, f"{directory}/cmux-")
    return script


def workflow_job_step_script(job_name: str, step_name: str, workflow_path: Path = CI_WORKFLOW) -> str:
    lines = workflow_path.read_text(encoding="utf-8").splitlines()
    job_marker = f"  {job_name}:"
    step_marker = f"      - name: {step_name}"
    in_job = False
    for index, line in enumerate(lines):
        if line == job_marker:
            in_job = True
            continue
        if in_job and line.startswith("  ") and not line.startswith("    ") and line.strip():
            break
        if in_job and line == step_marker:
            for run_index in range(index + 1, len(lines)):
                if lines[run_index] == "        run: |":
                    body: list[str] = []
                    for body_line in lines[run_index + 1 :]:
                        if body_line.startswith("          "):
                            body.append(body_line[10:])
                            continue
                        if not body_line.strip():
                            body.append("")
                            continue
                        break
                    return "\n".join(body)
            break
    raise AssertionError(f"{step_name} run block not found in {job_name}")


def run_linux_preflight(needs: dict[str, object]) -> subprocess.CompletedProcess[str]:
    script = workflow_job_step_script("linux-preflight", "Check routed Linux results")
    env = {**os.environ, "PREFLIGHT_NEEDS": json.dumps(needs)}
    return subprocess.run(
        ["bash", "-c", script],
        cwd=ROOT,
        env=env,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )


def linux_preflight_needs(
    *,
    outputs: dict[str, str] | None = None,
    results: dict[str, str] | None = None,
) -> dict[str, object]:
    route_outputs = {
        "linux_guard_tests": "true",
        "linux_guard_history": "true",
        "linux_guard_cli": "true",
        "linux_guard_source": "true",
        "ghosttykit_release": "true",
        "macos": "true",
        "web": "true",
        "agent_session_web": "true",
    }
    if outputs:
        route_outputs.update(outputs)
    job_results = {
        "changes": "success",
        "static-preflight": "success",
        "fast-guards": "success",
        "guards": "success",
        "ghosttykit-release-check": "success",
        "web": "success",
    }
    if results:
        job_results.update(results)
    return {
        name: {"result": result, "outputs": route_outputs if name == "changes" else {}}
        for name, result in job_results.items()
    }


def run_guard_status(
    *,
    inputs: dict[str, str] | None = None,
    results: dict[str, str] | None = None,
    event: str = "",
    base_ref: str = "",
) -> subprocess.CompletedProcess[str]:
    route_inputs = dict.fromkeys(GUARD_ROUTE_JOBS, "true") if inputs is None else dict(inputs)
    route_inputs.setdefault(
        "linux_guard_test_groups", json.dumps(["ci", "quality-determinism"])
    )
    job_results = {
        **dict.fromkeys(GUARD_ROUTE_JOBS.values(), "success"),
        **dict.fromkeys(GUARD_ALWAYS_JOBS, "success"),
    }
    if results:
        job_results.update(results)
    script = workflow_job_step_script(
        "guard-status", "Check routed guard jobs", GUARD_WORKFLOW
    )
    env = {
        **os.environ,
        "GUARD_INPUTS": json.dumps(route_inputs),
        "GUARD_NEEDS": json.dumps(
            {name: {"result": result} for name, result in job_results.items()}
        ),
        "GUARD_EVENT": event,
        "GUARD_BASE_REF": base_ref,
    }
    return subprocess.run(
        ["bash", "-c", script],
        cwd=ROOT,
        env=env,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )


def run_web_status(
    *,
    inputs: dict[str, str] | None = None,
    results: dict[str, str] | None = None,
    subareas: dict[str, str] | None = None,
    event: str = "",
    base_ref: str = "",
    workflow: str = "",
    land_tier: str | None = None,
) -> subprocess.CompletedProcess[str]:
    route_inputs = {
        "web": "true",
        "macos": "true",
        "agent_session_web": "true",
    } if inputs is None else dict(inputs)
    job_results = dict.fromkeys(WEB_JOBS, "success")
    if results:
        job_results.update(results)
    if subareas is None:
        scope_required = route_inputs["web"] == "true" or route_inputs["macos"] == "true"
        selected_subareas = {
            "db": "true",
            "diff_sidecar": "true",
            "instant": "true",
            "production_build": "true",
            "react_apps": "true",
            "agent_pane": "true",
            "typecheck": "true",
            "unit_tests": "true",
        } if scope_required else {
            "db": "false",
            "diff_sidecar": "false",
            "instant": "false",
            "production_build": "false",
            "react_apps": "false",
            "agent_pane": "false",
            "typecheck": "false",
            "unit_tests": "false",
        }
    else:
        selected_subareas = dict(subareas)
    needs = {name: {"result": result} for name, result in job_results.items()}
    needs["web-subarea-scope"]["outputs"] = selected_subareas
    script = workflow_job_step_script(
        "web-status", "Check routed web jobs", WEB_WORKFLOW
    )
    env = {
        **os.environ,
        "WEB_INPUTS": json.dumps(route_inputs),
        "WEB_NEEDS": json.dumps(needs),
        "WEB_EVENT": event,
        "WEB_BASE_REF": base_ref,
        "WEB_WORKFLOW": workflow,
    }
    env.pop("WEB_LAND_TIER", None)
    if land_tier is not None:
        env["WEB_LAND_TIER"] = land_tier
    return subprocess.run(
        ["bash", "-c", script],
        cwd=ROOT,
        env=env,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )


def run_macos_status(
    *,
    inputs: dict[str, str] | None = None,
    results: dict[str, str] | None = None,
) -> subprocess.CompletedProcess[str]:
    route_inputs = {
        "macos": "true",
        "full_suite": "true",
        "compile_admitted": "false",
        "release_build": "true",
        "source_parent1": "parent",
    } if inputs is None else dict(inputs)
    job_results = dict.fromkeys(MACOS_JOBS, "success")
    if results:
        job_results.update(results)
    script = workflow_job_step_script(
        "macos-status", "Check routed macOS jobs", MACOS_WORKFLOW
    )
    env = {
        **os.environ,
        "MACOS_INPUTS": json.dumps(route_inputs),
        "MACOS_NEEDS": json.dumps(
            {name: {"result": result} for name, result in job_results.items()}
        ),
    }
    return subprocess.run(
        ["bash", "-c", script],
        cwd=ROOT,
        env=env,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )


def run_detect_step_for_paths(
    paths: list[str],
    workflow_path: Path = CI_WORKFLOW,
    *,
    base_files: dict[str, str] | None = None,
    head_files: dict[str, str] | None = None,
    standalone: bool = False,
    overlay_ref: str = FIXTURE_OVERLAY_REF,
) -> tuple[subprocess.CompletedProcess[str], list[str]]:
    """Run the changes job's detect step; with `standalone`, then its standalone route."""
    script = detect_step_script(workflow_path)
    route = (
        workflow_job_step_script("changes", "Route standalone project workflows", workflow_path)
        if standalone else ""
    )
    with tempfile.TemporaryDirectory() as temp_dir:
        fixture = Path(temp_dir)
        overlay_cache = fixture / "ci-infra-cache"
        git_env = git_fixture_env.fixture_env()
        repo = git_fixture_env.init_repo(fixture / "checkout", env=git_env)
        # Parallel local checkouts must not share the workflow's fixed /tmp files.
        script = isolate_ci_tmp(script, repo)
        route = isolate_ci_tmp(route, repo)
        subprocess.run(["git", "config", "user.email", "ci@example.test"], cwd=repo, env=git_env, check=True)
        subprocess.run(["git", "config", "user.name", "CI Test"], cwd=repo, env=git_env, check=True)
        write_router_helper(repo)
        for support in (
            CI_WORKFLOW,
            GUARD_WORKFLOW,
            WEB_WORKFLOW,
            MACOS_WORKFLOW,
            ROOT / "scripts" / "ci" / "workloads" / "ci-guard.sh",
            # The package-test lane's own inputs, which the router reads to
            # decide whether that lane is worth a macOS runner.
            ROOT / "scripts" / "ci" / "select_package_tests.py",
            # The trusted base router reads the macOS package closure from these.
            ROOT / "cmux.xcodeproj" / "project.pbxproj",
            *sorted(ROOT.glob("Packages/*/*/Package.swift")),
        ):
            relative = support.relative_to(ROOT)
            target = repo / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(support.read_text(encoding="utf-8"), encoding="utf-8")
        # Snapshot the published overlay before applying edits to the fixture checkout.
        shutil.copytree(repo / "scripts/ci", overlay_cache / FIXTURE_OVERLAY_REF / "scripts/ci")
        for path, content in (base_files or {}).items():
            target = repo / path
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(content, encoding="utf-8")
        (repo / "base.txt").write_text("base\n", encoding="utf-8")
        subprocess.run(["git", "add", "."], cwd=repo, env=git_env, check=True)
        subprocess.run(["git", "commit", "-q", "-m", "base"], cwd=repo, env=git_env, check=True)
        base_sha = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, env=git_env, text=True).strip()

        if paths:
            for path in paths:
                target = repo / path
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text((head_files or {}).get(path, "changed\n"), encoding="utf-8")
            subprocess.run(["git", "add", "."], cwd=repo, env=git_env, check=True)
            subprocess.run(["git", "commit", "-q", "-m", "head"], cwd=repo, env=git_env, check=True)
            head_sha = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, env=git_env, text=True).strip()
        else:
            head_sha = base_sha

        output_path = repo / "github-output.txt"
        env = {
            **git_env,
            "EVENT_NAME": "pull_request",
            "BASE_SHA": base_sha,
            "HEAD_SHA": head_sha,
            "MERGE_SHA": head_sha,
            "GITHUB_OUTPUT": str(output_path),
            "GITHUB_WORKSPACE": str(repo),
            "RUNNER_TEMP": str(repo),
            "CMUX_CI_INFRA_CACHE": str(overlay_cache),
            "CI_ROUTER_OVERLAY_REF": overlay_ref,
        }
        result = subprocess.run(
            ["bash", "-c", script],
            cwd=repo,
            env=env,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=True,
        )
        if standalone:
            # The job's next step, reading what the detect step left behind.
            subprocess.run(["bash", "-c", route], cwd=repo, env=env, text=True,
                           capture_output=True, check=True)
        return result, output_path.read_text(encoding="utf-8").splitlines()


def test_detect_step_ignores_inherited_git_location() -> None:
    # Each Git location override must be ignored, including the custom index
    # that otherwise silently redirects writes outside the fixture repository.
    with tempfile.TemporaryDirectory() as foreign_dir:
        foreign = Path(foreign_dir)
        for variable, value in {
            "GIT_DIR": str(foreign / "not-a-repository"),
            "GIT_WORK_TREE": str(foreign / "missing-worktree"),
            "GIT_INDEX_FILE": str(foreign / "foreign-index"),
        }.items():
            with patch.dict(os.environ, {variable: value}):
                result, outputs = run_detect_step_for_paths(["Sources/AppDelegate.swift"])
            assert result.returncode == 0, result.stderr
            assert "macos=true" in outputs, outputs
            assert not Path(value).exists(), f"fixture wrote through {variable}"


def test_workflow_registry_diff_reaches_normal_and_trusted_router() -> None:
    registry = "tests/test-execution.toml"
    base = 'version = 1\n[[test]]\npath = "tests/native.py"\nlane = "macos-shell"\n'
    guard = '\n[[test]]\npath = "tests/guard.py"\nlane = "linux-guard"\n'
    for policy_change in ([], ["scripts/ci/detect_ci_change_areas.py"]):
        for candidate, expected in ((base + guard, "false"),
                                    (base.replace("native.py", "other.py"), "true")):
            result, outputs = run_detect_step_for_paths(
                [registry, *policy_change],
                base_files={registry: base}, head_files={registry: candidate},
            )
            assert f"macos={expected}" in outputs, (result.stdout, result.stderr)
            assert f"release_build={expected}" in outputs, outputs


def test_workflow_self_change_guard_runs_before_detector_imports() -> None:
    result, outputs = run_detect_step_for_paths(["scripts/ci/subprocess.py"])

    assert "Could not load trusted base router" not in result.stderr
    assert outputs == [
        "macos=true",
        "web=true",
        "agent_session_web=true",
        # The package lane is the exception to fail-open: selecting it for an
        # unrecognized path means every package, which is the sweep this
        # routing exists to avoid. Main still runs it on the merged commit.
        "swift_packages=false",
        "release_build=true",
    ]


def test_router_policy_only_change_skips_product_areas_with_trusted_base() -> None:
    result, outputs = run_detect_step_for_paths([
        "scripts/ci/detect_ci_change_areas.py",
        "tests/test_ci_change_areas.py",
    ])

    assert "CI routing-policy-only PR; skipping product-area CI." in result.stdout
    assert outputs == [
        "macos=false",
        "web=false",
        "agent_session_web=false",
        "swift_packages=false",
        "release_build=false",
    ]


def test_router_change_with_app_source_uses_trusted_base_product_routing() -> None:
    result, outputs = run_detect_step_for_paths([
        "scripts/ci/detect_ci_change_areas.py",
        "Sources/AppDelegate.swift",
    ])

    assert "classifying product inputs with the trusted base router" in result.stdout
    assert outputs == ["macos=true", "web=false", "agent_session_web=false", "swift_packages=false", "release_build=true"]


def test_router_change_with_app_source_runs_all_areas_without_overlay_ref() -> None:
    detector = "scripts/ci/detect_ci_change_areas.py"
    result, outputs = run_detect_step_for_paths(
        [detector, "Sources/AppDelegate.swift"],
        head_files={detector: HELPER.read_text(encoding="utf-8") + "\n# policy edit\n"},
        overlay_ref="",
    )

    assert outputs == [
        "macos=true",
        "web=true",
        "agent_session_web=true",
        "swift_packages=true",
        "release_build=true",
    ], (result.stdout, result.stderr)


def test_owned_control_plane_helper_reaches_detector_instead_of_fail_open_guard() -> None:
    result, outputs = run_detect_step_for_paths(["scripts/ci/download-run-artifact.py"])

    assert "CI router changed; running all CI areas." not in result.stdout
    assert outputs == [
        "macos=false",
        "web=false",
        "agent_session_web=false",
        "swift_packages=false",
        "release_build=false",
    ]

    for path in (
        "scripts/ci/build_input_fingerprint.py",
        "scripts/ci/find_admitted_build.py",
        "scripts/ci/app_host_test_products.py",
        "scripts/ci/product_input_identity.py",
        "scripts/ci/reuse_app_host_products.py",
    ):
        result, outputs = run_detect_step_for_paths([path])
        assert "CI router changed; running all CI areas." not in result.stdout, path
        assert outputs == [
            "macos=true",
            "web=false",
            "agent_session_web=false",
            "swift_packages=false",
            "release_build=false",
        ], path


def _helper_repo(files: dict[str, str]) -> Path:
    repo = Path(tempfile.mkdtemp())
    env = {k: v for k, v in os.environ.items() if k not in {"GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE"}}
    for relative, text in files.items():
        target = repo / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text, encoding="utf-8")
    subprocess.run(["git", "init", "-q"], cwd=repo, env=env, check=True)
    subprocess.run(["git", "add", "-A"], cwd=repo, env=env, check=True)
    return repo


ROUTED_TREE = {
    ".github/workflows/ci.yml": "jobs:\n  guards:\n    uses: ./.github/workflows/ci-guards.yml\n",
    ".github/workflows/ci-guards.yml": "jobs:\n  guard:\n    runs-on: ubuntu-latest\n    steps:\n      - run: python3 tests/test_helper.py\n",
    "scripts/ci/helper.py": "print('helper')\n",
    "tests/test_helper.py": "import helper\n",
}
GUARD_ONLY_REFERENCES = (frozenset(), frozenset({"tests/test_helper.py"}))


def helper_areas(files: dict[str, str], *, base: Optional[dict[str, str]] = None, references=GUARD_ONLY_REFERENCES):
    head = _helper_repo({**ROUTED_TREE, **files})
    base_root = _helper_repo(base) if base is not None else None
    return module.ci_helper_areas("scripts/ci/helper.py", head, references, base_root=base_root)


def test_helper_run_only_outside_the_routed_workflow_tree_reaches_no_lane() -> None:
    dispatch = {".github/workflows/dispatch.yml": "on: workflow_dispatch\njobs:\n  run:\n    runs-on: macos-15\n    steps:\n      - run: python3 scripts/ci/helper.py\n"}
    assert helper_areas(dispatch) == areas()
    # Its own Linux guard naming it as `test_helper` does not make it routed.
    assert helper_areas({}) == areas()


def test_helper_a_routed_linux_job_runs_selects_only_the_areas_gating_it() -> None:
    # The guards route themselves; running a helper there needs no product area.
    guard = ROUTED_TREE[".github/workflows/ci-guards.yml"] + "      - run: python3 scripts/ci/helper.py\n"
    assert helper_areas({".github/workflows/ci-guards.yml": guard}) == areas()
    # A Linux ci.yml job behind an area selects that area.
    gated = ROUTED_TREE[".github/workflows/ci.yml"] + (
        "  lint:\n    if: ${{ needs.changes.outputs.web == 'true' }}\n    runs-on: ubuntu-latest\n"
        "    steps:\n      - run: python3 scripts/ci/helper.py\n"
    )
    assert helper_areas({".github/workflows/ci.yml": gated}) == areas(web=True)


def test_helper_a_routed_mac_or_routing_job_runs_still_fails_open() -> None:
    mac_job = "  mac:\n    runs-on: macos-15\n    steps:\n      - run: scripts/ci/wrapper.sh\n"
    # Through a script a routed Mac job runs.
    assert helper_areas({
        "scripts/ci/wrapper.sh": "python3 \"$(dirname \"$0\")/helper.py\"\n",
        ".github/workflows/ci.yml": ROUTED_TREE[".github/workflows/ci.yml"] + mac_job,
    }) is None
    # Through a composite action a routed Mac job uses.
    assert helper_areas({
        ".github/actions/run-helper/action.yml": "runs:\n  using: composite\n  steps:\n    - run: python3 scripts/ci/helper.py\n      shell: bash\n",
        ".github/workflows/ci.yml": ROUTED_TREE[".github/workflows/ci.yml"] + "  mac:\n    runs-on: macos-15\n    steps:\n      - uses: ./.github/actions/run-helper\n",
    }) is None
    # The routing job decides every lane.
    assert helper_areas({
        ".github/workflows/ci.yml": ROUTED_TREE[".github/workflows/ci.yml"] + "  changes:\n    runs-on: ubuntu-latest\n    steps:\n      - run: python3 scripts/ci/helper.py\n",
    }) is None


def test_helper_ci_macos_runs_selects_the_lanes_of_its_jobs() -> None:
    macos = {
        ".github/workflows/ci.yml": ROUTED_TREE[".github/workflows/ci.yml"] + "  macos:\n    uses: ./.github/workflows/ci-macos.yml\n",
        ".github/workflows/ci-macos.yml": (
            "on: workflow_call\njobs:\n"
            "  macos-compile-admission:\n    runs-on: macos-15\n    steps:\n      - run: echo\n"
            "  app-host-unit-tests:\n    runs-on: macos-15\n    steps:\n      - run: python3 scripts/ci/helper.py\n"
            "  release-build:\n    if: ${{ inputs.release_build == 'true' }}\n    runs-on: macos-15\n    steps:\n      - run: echo\n"
        ),
    }
    assert helper_areas(macos) == areas(macos=True)
    released = dict(macos)
    released[".github/workflows/ci-macos.yml"] = macos[".github/workflows/ci-macos.yml"].replace(
        "      - run: echo\n", "      - run: echo\n      - run: python3 scripts/ci/helper.py\n",
    )
    assert helper_areas(released) == areas(macos=True, release_build=True)


def test_helper_named_only_in_comments_docstrings_or_routing_tables_is_not_run() -> None:
    mac_job = "  mac:\n    runs-on: macos-15\n    steps:\n      - run: python3 scripts/ci/caller.py\n"
    ci = ROUTED_TREE[".github/workflows/ci.yml"] + mac_job
    for caller in (
        '"""Pairs with helper.py."""\nprint(1)\n',
        "# helper.py does the rest\nprint(1)\n",
    ):
        assert helper_areas({".github/workflows/ci.yml": ci, "scripts/ci/caller.py": caller}) == areas(), caller
    # An import, or a path it runs, is a real call.
    for caller in (
        "import helper\n",
        "from . import helper\n",
        "from scripts.ci import helper\n",
        'import subprocess\nsubprocess.run(["python3", "scripts/ci/helper.py"])\n',
    ):
        assert helper_areas({".github/workflows/ci.yml": ci, "scripts/ci/caller.py": caller}) is None, caller
    # A comment in a routed Mac job names nothing either.
    commented = ROUTED_TREE[".github/workflows/ci.yml"] + "  mac:\n    runs-on: macos-15\n    steps:\n      # helper.py later\n      - run: echo\n"
    assert helper_areas({".github/workflows/ci.yml": commented}) == areas()
    # The router lists helpers as data.
    table = ROUTED_TREE[".github/workflows/ci.yml"] + "  changes:\n    runs-on: ubuntu-latest\n    steps:\n      - run: python3 scripts/ci/detect_ci_change_areas.py\n"
    assert helper_areas({
        ".github/workflows/ci.yml": table,
        "scripts/ci/detect_ci_change_areas.py": 'OWNED = {"scripts/ci/helper.py"}\n',
    }) == areas()


def test_helper_in_a_linux_job_gated_beyond_its_if_fails_open() -> None:
    ci = ROUTED_TREE[".github/workflows/ci.yml"]
    step = "    steps:\n      - run: python3 scripts/ci/helper.py\n"
    # Waits on another job, which an area may skip.
    assert helper_areas({".github/workflows/ci.yml": ci + "  late:\n    needs: [changes, linux-preflight]\n    runs-on: ubuntu-latest\n" + step}) is None
    assert helper_areas({".github/workflows/ci.yml": ci + "  late:\n    needs:\n      - changes\n      - linux-preflight\n    runs-on: ubuntu-latest\n" + step}) is None
    # A folded condition is read whole.
    folded = "  lint:\n    if: >-\n      needs.changes.outputs.web == 'true'\n    runs-on: ubuntu-latest\n" + step
    assert helper_areas({".github/workflows/ci.yml": ci + folded}) == areas(web=True)
    # A step condition counts, and so does an output derived from macOS.
    stepped = "  lint:\n    runs-on: ubuntu-latest\n    steps:\n      - if: ${{ needs.changes.outputs.web == 'true' }}\n        run: python3 scripts/ci/helper.py\n"
    assert helper_areas({".github/workflows/ci.yml": ci + stepped}) == areas(web=True)
    derived = "  pin:\n    if: ${{ needs.changes.outputs.ghosttykit_release == 'true' }}\n    runs-on: ubuntu-latest\n" + step
    assert helper_areas({".github/workflows/ci.yml": ci + derived}) == areas(macos=True)
    # An output this cannot place runs every area.
    unknown = "  other:\n    if: ${{ needs.changes.outputs.browser == 'true' }}\n    runs-on: ubuntu-latest\n" + step
    assert helper_areas({".github/workflows/ci.yml": ci + unknown}) is None


def test_helper_the_swift_package_lane_runs_fails_open() -> None:
    macos = {
        ".github/workflows/ci.yml": ROUTED_TREE[".github/workflows/ci.yml"] + "  macos:\n    uses: ./.github/workflows/ci-macos.yml\n",
        ".github/workflows/ci-macos.yml": "on: workflow_call\njobs:\n  swift-package-tests:\n    runs-on: macos-15\n    steps:\n      - run: python3 scripts/ci/helper.py\n",
    }
    assert helper_areas(macos) is None


def test_routing_tables_still_run_what_they_import() -> None:
    table = ROUTED_TREE[".github/workflows/ci.yml"] + "  mac:\n    runs-on: macos-15\n    steps:\n      - run: python3 scripts/ci/workflow_guard_groups.py\n"
    listed = {".github/workflows/ci.yml": table, "scripts/ci/workflow_guard_groups.py": 'GROUPS = {"scripts/ci/helper.py": "ci"}\n'}
    assert helper_areas(listed) == areas()
    imported = {".github/workflows/ci.yml": table, "scripts/ci/workflow_guard_groups.py": "import helper\n"}
    assert helper_areas(imported) is None


def test_a_shebang_in_a_script_is_not_a_comment() -> None:
    assert module._names("#!/usr/bin/env helper\n", "helper")
    assert not module._names("# helper later\n", "helper")
    assert module._FULL_LINE_COMMENT_RE.sub("", "#!/bin/sh\n# note\n") == "#!/bin/sh\n"


def test_a_pull_request_cannot_unroute_a_workflow_by_editing_ci_yml() -> None:
    mac_helper = {
        ".github/workflows/ci.yml": ROUTED_TREE[".github/workflows/ci.yml"] + "  mac:\n    uses: './.github/workflows/mac.yml'\n",
        ".github/workflows/mac.yml": "on: workflow_call\njobs:\n  build:\n    runs-on: macos-15\n    steps:\n      - run: python3 scripts/ci/helper.py\n",
    }
    # A quoted call is still a call.
    assert helper_areas(mac_helper) is None
    # The head drops the call; the base still has it.
    head_only = {".github/workflows/mac.yml": mac_helper[".github/workflows/mac.yml"]}
    assert helper_areas(head_only) == areas()
    assert helper_areas(head_only, base={**ROUTED_TREE, **mac_helper}) is None


def test_helper_named_by_product_source_or_a_native_test_fails_open() -> None:
    # Code that names it (a comment alone runs nothing: _SLASH_COMMENT_SUFFIXES, #64822).
    assert helper_areas({"Sources/Build.swift": 'let helper = "scripts/ci/helper.py"\n'}) is None
    assert helper_areas({"Sources/Build.swift": "// scripts/ci/helper.py\n"}) == areas()
    native = (frozenset({"tests/test_helper.py"}), frozenset({"tests/test_helper.py"}))
    assert helper_areas({}, references=native) is None


def test_the_helper_walk_searches_each_token_once_and_ends_by_its_budget() -> None:
    """cmux#62625 changed 110 scripts; the walk ran ~165 whole-tree `git grep`s, many of the same token,
    past the `changes` job's 5-minute timeout, and every CI run ended cancelled. One classification
    searches each token once, and a walk past its budget answers every area instead of running on."""
    head = _helper_repo({**ROUTED_TREE, "scripts/ci/wrapper.sh": "python3 scripts/ci/helper.py\n"})
    real_run = subprocess.run
    searched: list[str] = []

    def counting_run(cmd, *args, **kwargs):
        if isinstance(cmd, list) and "grep" in cmd and "-F" in cmd:
            searched.append(cmd[-1])
        return real_run(cmd, *args, **kwargs)

    expected = module.ci_helper_areas("scripts/ci/helper.py", head, GUARD_ONLY_REFERENCES)
    with patch_process_runs(module, counting_run), module._helper_walk_scope():
        first = module.ci_helper_areas("scripts/ci/helper.py", head, GUARD_ONLY_REFERENCES)
        once = len(searched)
        again = module.ci_helper_areas("scripts/ci/helper.py", head, GUARD_ONLY_REFERENCES)
    assert first == again == expected
    assert once > 0 and len(searched) == once, searched
    assert len(set(searched)) == len(searched), searched
    # Outside a scope nothing is kept, as before.
    assert module._naming_cache is None and module._walk_deadline is None

    previous = os.environ.get(module.HELPER_WALK_BUDGET_ENV)
    os.environ[module.HELPER_WALK_BUDGET_ENV] = "0"
    try:
        with module._helper_walk_scope():
            module._walk_deadline -= 1
            assert module.ci_helper_areas("scripts/ci/helper.py", head, GUARD_ONLY_REFERENCES) is None
    finally:
        if previous is None:
            os.environ.pop(module.HELPER_WALK_BUDGET_ENV, None)
        else:
            os.environ[module.HELPER_WALK_BUDGET_ENV] = previous


def test_the_name_index_answers_every_token_as_git_grep_does() -> None:
    """The walk answers from a name index built once per tree, not a `git grep` per walk level; for
    every token it must name the same files, in the same order: whole names only, binary files and
    links skipped, a path token matched as one string, a non-ASCII or name-less token searched."""
    head = _helper_repo({
        "scripts/ci/run-thing.sh": "bash scripts/ci/run-thing.sh\n",
        "a.txt": "my-run-thing and run-thing_x and run-things\n",
        "b.txt": "call run-thing now\n",
        "d.txt": "see scripts/ci/run-thing for it\n",
        "e.txt": "xrun-thing\nthen (run-thing)\n",
        "f.txt": "scripts and ci and run-thing, apart\n",
        "g.txt": "naïve run-thing ü.sh\n",
        "z/ü.sh": "echo\n",
    })
    (head / "c.bin").write_bytes(b"\0run-thing\n")
    (head / "link").symlink_to("b.txt")
    subprocess.run(["git", "add", "-A"], cwd=head, check=True)
    tokens = ["run-thing", "scripts/ci/run-thing", "scripts/ci", "ci", "scripts", "run-things", "ü", "ü.sh",
              "z/ü.sh", "..", "absent", "thing"]

    def answers(indexed: bool) -> dict[str, object]:
        module._name_indexes.clear()
        with patch.object(module, "NAME_INDEX_MIN_FILES", 0 if indexed else 10**9), module._helper_walk_scope():
            index = module._name_index(str(head))
            assert (index is not None) == indexed
            return {token: module._files_naming_uncached(head, token) for token in tokens}

    grepped, indexed = answers(False), answers(True)
    assert indexed == grepped, {t: (indexed[t], grepped[t]) for t in tokens if indexed[t] != grepped[t]}
    assert grepped["run-thing"] == ["b.txt", "d.txt", "e.txt", "f.txt", "g.txt", "scripts/ci/run-thing.sh"], grepped["run-thing"]


def test_a_sparse_tree_is_never_answered_from_the_name_index() -> None:
    """`git grep` reads a skip-worktree entry from its blob; the index reads only files on disk. On a
    sparse tree (ci.yml's `changes` job stays sparse after widening) the index must not be built, and
    the walk answers as `git grep` does."""
    head = _helper_repo({"scripts/ci/run-thing.sh": "echo\n", "a.txt": "run-thing\n", "b.txt": "run-thing\n"})
    subprocess.run(["git", "add", "-A"], cwd=head, check=True)
    subprocess.run(["git", "update-index", "--skip-worktree", "b.txt"], cwd=head, check=True)
    (head / "b.txt").unlink()
    module._name_indexes.clear()
    with patch.object(module, "NAME_INDEX_MIN_FILES", 0), module._helper_walk_scope():
        assert module._name_index(str(head)) is None
        grepped = subprocess.run(["git", "grep", "-I", "-l", "-F", "-e", "run-thing"], cwd=head,
                                 capture_output=True, text=True).stdout.splitlines()
        assert module._files_naming_uncached(head, "run-thing") == grepped
    subprocess.run(["git", "update-index", "--no-skip-worktree", "b.txt"], cwd=head, check=True)
    subprocess.run(["git", "checkout", "--", "b.txt"], cwd=head, check=True)
    subprocess.run(["git", "config", "core.sparseCheckout", "true"], cwd=head, check=True)
    module._name_indexes.clear()
    with patch.object(module, "NAME_INDEX_MIN_FILES", 0), patch.object(module, "_tree_is_complete", lambda root: True), \
            module._helper_walk_scope():
        assert module._name_index(str(head)) is None


def test_a_search_started_inside_the_budget_ends_at_it() -> None:
    """The deadline was checked only between searches: under the 32-worker suite one search took
    50-100 s, so a search started at 140 s ran the walk to ~300 s against its 150 s budget. Each
    search now gets what is left of the budget as its timeout, and one stopped there answers every
    area, as a walk past its budget did before."""
    head = _helper_repo({**ROUTED_TREE, "scripts/ci/wrapper.sh": "python3 scripts/ci/helper.py\n"})
    real_run = subprocess.run
    timeouts: list[float] = []

    def slow_grep(cmd, *args, **kwargs):
        if isinstance(cmd, list) and "grep" in cmd and "-F" in cmd:
            timeouts.append(kwargs.get("timeout"))
            raise subprocess.TimeoutExpired(cmd, kwargs.get("timeout") or 0)
        return real_run(cmd, *args, **kwargs)

    with patch_process_runs(module, slow_grep), module._helper_walk_scope():
        assert module.ci_helper_areas("scripts/ci/helper.py", head, GUARD_ONLY_REFERENCES) is None
    assert timeouts and all(t is not None and 0 <= t <= module._helper_walk_budget_s() for t in timeouts), timeouts


def test_helper_a_test_only_unrouted_workflows_run_names_reaches_no_lane() -> None:
    """feat-cmux-next's cmux-next.yml and nightly.yml, outside ci.yml's call tree, run tests (the
    checks-workflow test, the nightly strip test) that name ci.yml helpers. Such a test is a dead end
    like its workflow, not a native test that fails open. (Naming those tests' paths here would make
    this file a runner of them.)"""
    unrouted_test = {
        "tests/test_unrouted.py": "# runs scripts/ci/helper.py\nimport helper\n",
        ".github/workflows/next.yml": "on: pull_request\njobs:\n  checks:\n    runs-on: macos-15\n"
                                      "    steps:\n      - run: python3 tests/test_unrouted.py\n",
        # A registry lane no Mac job runs names it without running it.
        "tests/test-execution.toml": 'version = 1\n[[test]]\npath = "tests/test_unrouted.py"\nlane = "linux-guard"\n',
    }
    assert helper_areas(unrouted_test) == areas()
    # A macOS registry lane runs it (ci-macos.yml's run_python_test_lane.py), so it fails open.
    macos_lane = {
        **unrouted_test,
        "tests/test-execution.toml": 'version = 1\n[[test]]\npath = "tests/test_unrouted.py"\nlane = "macos-shell"\n',
    }
    assert helper_areas(macos_lane) is None
    # A test a routed job names, or that something else runs, still fails open. The script has a caller
    # of no known role (a Makefile): a script nothing in the tree runs is a runner people start by hand,
    # a dead end like the unrouted workflow.
    run_by_a_script = {
        **unrouted_test,
        "scripts/run-it.sh": "python3 tests/test_unrouted.py\n",
        "Makefile": "test:\n\tbash scripts/run-it.sh\n",
    }
    assert helper_areas(run_by_a_script) is None
    run_by_a_python_script = {
        **unrouted_test,
        "scripts/run_it.py": 'import subprocess\nsubprocess.run(["python3", "tests/test_unrouted.py"])\n',
        "Makefile": "test:\n\tpython3 scripts/run_it.py\n",
    }
    assert helper_areas(run_by_a_python_script) is None
    # A scripts/ Python file that names the test only in a comment or docstring
    # runs nothing (scripts/cmux-next/tests/test_build_names.py's comment, once
    # run-script-tests.py ran that file, #44759, failed a scripts/ci helper open).
    named_in_prose = {
        **unrouted_test,
        "scripts/notes_it.py": '"""See tests/test_unrouted.py."""\n# tests/test_unrouted.py shares a module\nprint(1)\n',
    }
    assert helper_areas(named_in_prose) == areas()
    # A nightly step script only an unrouted workflow runs is a dead end too.
    step_script = {
        **unrouted_test,
        ".github/workflows/next.yml": "on: pull_request\njobs:\n  checks:\n    runs-on: macos-15\n"
                                      "    steps:\n      - run: bash scripts/run-it.sh\n",
        "scripts/run-it.sh": "python3 tests/test_unrouted.py\n",
    }
    assert helper_areas(step_script) == areas()
    nothing_runs = {"tests/test_unrouted.py": unrouted_test["tests/test_unrouted.py"]}
    assert helper_areas(nothing_runs) is None


def _trusted_router_copy(directory: Path):
    """detect_ci_change_areas.py loaded from a copy of only the files ci.yml's
    trusted-ci-router step copies, so no other scripts/ci module is importable."""
    workflow = CI_WORKFLOW.read_text(encoding="utf-8")
    block = re.search(r"for trusted_path in \\\n(.*?)\n\s*do\n", workflow, re.S)
    assert block, "ci.yml's trusted router copy list moved"
    trusted = [line.strip().rstrip("\\").strip() for line in block.group(1).splitlines() if line.strip()]
    assert "scripts/ci/detect_ci_change_areas.py" in trusted, trusted
    assert "scripts/ci/test_execution_registry.py" not in trusted, trusted
    for relative in trusted:
        target = directory / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(ROOT / relative, target)
    copy_spec = importlib.util.spec_from_file_location(
        "trusted_detect_ci_change_areas", directory / "scripts/ci/detect_ci_change_areas.py"
    )
    assert copy_spec and copy_spec.loader
    trusted_module = importlib.util.module_from_spec(copy_spec)
    sys.modules[copy_spec.name] = trusted_module
    copy_spec.loader.exec_module(trusted_module)
    return trusted_module


def test_trusted_base_router_copy_applies_the_registry_lane_rule() -> None:
    """A PR that edits scripts/ci routes through the trusted base router, a copy of only a few
    files. It must read the registry itself, not import test_execution_registry.py, or a
    linux-guard test would fail open on pull requests and not on pushes."""
    unrouted_test = {
        "tests/test_unrouted.py": "# runs scripts/ci/helper.py\nimport helper\n",
        ".github/workflows/next.yml": "on: pull_request\njobs:\n  checks:\n    runs-on: macos-15\n"
                                      "    steps:\n      - run: python3 tests/test_unrouted.py\n",
        "tests/test-execution.toml": 'version = 1\n[[test]]\npath = "tests/test_unrouted.py"\nlane = "linux-guard"\n',
    }
    with tempfile.TemporaryDirectory() as directory:
        trusted_module = _trusted_router_copy(Path(directory))
        saved_path = list(sys.path)
        sys.path[:] = [entry for entry in sys.path if Path(entry or ".").resolve() != HELPER.parent]
        saved_registry = sys.modules.pop("test_execution_registry", None)
        try:
            def trusted_areas(files: dict[str, str]):
                head = _helper_repo({**ROUTED_TREE, **files})
                return trusted_module.ci_helper_areas("scripts/ci/helper.py", head, GUARD_ONLY_REFERENCES)

            assert trusted_areas(unrouted_test) == trusted_module.ChangeAreas(
                macos=False, web=False, agent_session_web=False, swift_packages=False, release_build=False
            )
            # Every fail-open case still answers every area from the copy.
            for registry in (
                'version = 1\n[[test]]\npath = "tests/test_unrouted.py"\nlane = "macos-shell"\n',
                'version = 1\n[[test]]\npath = "tests/test_unrouted.py"\n',
                'version = 1\n[[test]]\npath = "tests/other.py"\nlane = "linux-guard"\n'
                'reason = "like tests/test_unrouted.py"\n',
                'version = 1\n[[test]]\npath = "tests/test_unrouted.py"\nlane = "linux-guard"\n'
                '[[test]]\npath = "tests/test_unrouted.py"\nlane = "macos-shell"\n',
                'version = 2\n[[test]]\npath = "tests/test_unrouted.py"\nlane = "linux-guard"\n',
                # Invalid TOML (an unquoted string) that still names the test.
                'version = 1\n[[test]]\npath = "tests/test_unrouted.py"\nlane = linux-guard\n',
            ):
                assert trusted_areas({**unrouted_test, "tests/test-execution.toml": registry}) is None, registry
            assert "test_execution_registry" not in sys.modules
        finally:
            sys.path[:] = saved_path
            sys.modules.pop("trusted_detect_ci_change_areas", None)
            if saved_registry is not None:
                sys.modules["test_execution_registry"] = saved_registry


def test_helper_a_toml_or_yaml_comment_names_runs_nothing() -> None:
    # A Cargo.toml note about the release strip named its script (#42338).
    for relative in ("server/Cargo.toml", "config/settings.yml"):
        assert helper_areas({relative: "# scripts/ci/helper.py strips this later\nname = 1\n"}) == areas(), relative
        why: list[str] = []
        head = _helper_repo({**ROUTED_TREE, relative: 'run = "scripts/ci/helper.py"\n'})
        assert module.ci_helper_areas("scripts/ci/helper.py", head, GUARD_ONLY_REFERENCES, why=why) is None, relative
        assert why == [f"{relative} names helper"], why


def test_helper_nothing_names_is_unknown_and_fails_open() -> None:
    tree = {k: v for k, v in ROUTED_TREE.items() if not k.startswith("tests/")}
    why: list[str] = []
    assert module.ci_helper_areas("scripts/ci/helper.py", _helper_repo(tree), GUARD_ONLY_REFERENCES, why=why) is None
    assert why == ["nothing names helper"]


def test_repository_helpers_route_by_where_they_run() -> None:
    references = module.load_macos_job_test_references(ROOT)

    def route(path: str):
        return module.ci_helper_areas(path, ROOT, references, base_root=ROOT)

    def assert_routes(path: str, expected) -> None:
        # A file that names the helper and fails the walk open is named here,
        # so the next data file or prose mention says which file to classify.
        why: list[str] = []
        actual = module.ci_helper_areas(path, ROOT, references, base_root=ROOT, why=why)
        assert actual == expected, f"{path}: {actual} != {expected}; {'; '.join(why)}"

    # Runs only in reload-build.yml and the Iroh release gate, which no area gates.
    assert_routes("scripts/ci/xcodebuild_noninteractive.py", areas())
    # compile admission runs it: macOS.
    assert_routes("scripts/ci/owned_build_state.py", areas(macos=True))
    # job_input_fingerprint.py lists it as a Mac job input (the seed replay in
    # cmux-next.yml), and a nightly test that runs off the Linux guards names
    # that script, so the walk fails open, as for owned_spm_scratch.py.
    assert route("scripts/ci/e2e_warm_derived_data.py") is None
    # Only the Release lane runs it.
    assert_routes("scripts/ci/reuse_release_product.py", areas(macos=True, release_build=True))
    # run_python_test_lane.py imports it, and ci.yml's routing job runs that.
    assert route("scripts/ci/test_execution_registry.py") is None


def test_every_github_file_is_placed_by_the_helper_walk() -> None:
    # #40880 added .github/single-host-fallbacks.json, whose prose named
    # a scripts/ci helper. The helper walk could not place a data file, so
    # that helper routed to every area and the route test above went red on
    # the base branch, after the file had landed (#41268). Every tracked file
    # under .github/ that git can search must be one the walk places, so the
    # pull request that adds the next data file fails here instead.
    # A Windows job's PowerShell script is a script the walk follows by name (#42833's .ps1 was unplaced).
    assert module.referrer_role(".github/scripts/windows-step.ps1") == "script"
    # A captured CI log quotes the commands a run printed; it runs none of them (#41545's fixtures).
    assert module.referrer_role("tests/fixtures/base_red_excuse_step_mapping/run-head.log") == "documentation"
    # A run-request file is prose whose edit triggers a workflow; #70854 added one nobody listed.
    assert module.referrer_role(".github/some-new-sweep/request") == "data"
    assert module.referrer_role(".github/some-new-sweep/nested/request") is None
    # A table directly under .github/ is data by its suffix: six landed unlisted (ci-infra.manifest, ci-infra.pin,
    # job-size-classes.json, ...), went unplaced, and the manifest made every scripts/ci copy it lists every area.
    # (The pin itself is gone, RFD 0284; tests/test_no_pin_file_under_github.py refuses a path that names one.)
    for table in (".github/some-new-table.json", ".github/ci-infra.manifest",
                  ".github/x.toml", ".github/x.yml", ".github/x.tsv", ".github/gallery/shot.png"):
        assert module.referrer_role(table) == "data", table
    # Only directly under .github/: a nested table, or one in workflows/ or actions/, is not one by suffix.
    assert module.referrer_role(".github/some-dir/table.json") is None
    assert module.referrer_role(".github/workflows/x.yml") == "workflow"
    assert module.referrer_role(".github/actions/x/data.json") is None
    tracked = subprocess.run(
        ["git", "-C", str(ROOT), "ls-files", "--", ".github"],
        capture_output=True, text=True, check=True,
    ).stdout.splitlines()
    assert tracked, "git ls-files found nothing under .github/"
    searchable = module.searchable_files(ROOT, ".github")
    assert searchable is not None, "git grep could not search .github/"
    unplaced = sorted(
        path for path in tracked
        if path in searchable and module.referrer_role(path) is None
    )
    assert not unplaced, (
        "The CI helper walk (ci_helper_areas in scripts/ci/detect_ci_change_areas.py) "
        "cannot place these files, so any helper they name routes to every area:\n  "
        + "\n  ".join(unplaced)
        + "\nIf nothing executes what the file names (a table a script reads, a template, "
        "prose), move it directly under .github/ with a suffix in _GITHUB_TABLE_SUFFIXES there, "
        "or add it to _NON_RUNNING_FILES there. If it runs commands, make it a script "
        "(.py, .sh, ...) or move it under .github/workflows/ or .github/actions/."
    )


def test_a_script_only_unrouted_workflows_or_linux_guards_run_reaches_no_macos_lane() -> None:
    # The same walk as the scripts/ci helpers: these run only in dispatched
    # or scheduled workflows, which a pull request's CI never runs.
    for path in (
        # The cmux-tui legs restore and record their warm target with these
        # (scripts/ci/machine-channel-warm-target.sh, cmux-tui-build-package.yml) on Linux
        # runners only: the aarch64-apple-darwin leg is cross-built there.
        "scripts/blacksmith-testbox-target-prune.sh",
        "scripts/blacksmith-testbox-source-mtimes.py",
    ):
        assert module.classify_files([path]) == areas(), path


def test_a_script_a_mac_job_the_app_or_a_native_test_runs_keeps_its_macos_route() -> None:
    for path in (
        # CLI/ names it.
        "scripts/install-cmux-tui-client.sh",
        # A native shell test runs it.
        "scripts/sign-cmux-bundle.sh",
        # ci.yml's Mac jobs run it.
        "scripts/reload.sh",
        # scripts/cmux-next/swap-binary.sh and its Mac test run it (#46110).
        "scripts/strip-release-bundle.sh",
    ):
        actual = module.classify_files([path])
        assert actual.macos and actual.release_build, path


def test_workflow_diff_failure_runs_all_areas() -> None:
    script = detect_step_script()
    with tempfile.TemporaryDirectory() as temp_dir:
        repo = Path(temp_dir)
        runner_temp = Path(temp_dir) / "runner-temp"
        output_path = repo / "github-output.txt"
        env = {
            **os.environ,
            "EVENT_NAME": "pull_request",
            "BASE_SHA": "missing-base",
            "HEAD_SHA": "missing-head",
            "MERGE_SHA": "missing-merge",
            "GITHUB_OUTPUT": str(output_path),
            # The trusted base router lays its checkout out under $RUNNER_TEMP,
            # and the step runs under `set -u`. GitHub sets it; a local run
            # does not, so without this the suite only passes inside CI.
            "RUNNER_TEMP": os.environ.get("RUNNER_TEMP") or str(runner_temp),
        }
        result = subprocess.run(
            ["bash", "-c", isolate_ci_tmp(script, repo)],
            cwd=repo,
            env=env,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=True,
        )

        assert "Could not compute PR diff; running all CI areas." in result.stderr
        assert output_path.read_text(encoding="utf-8").splitlines() == [
            "macos=true",
            "web=true",
            "agent_session_web=true",
            "swift_packages=true",
            "release_build=true",
        ]


def run_detect_step_on_shallow_synthetic_merge(*, stale_event_base: bool) -> tuple[subprocess.CompletedProcess[str], list[str]]:
    script = detect_step_script()
    with tempfile.TemporaryDirectory() as temp_dir:
        root = Path(temp_dir)
        runner_temp = Path(temp_dir) / "runner-temp"
        source = root / "source"
        shallow = root / "shallow"
        source.mkdir()
        subprocess.run(["git", "init", "-q", "-b", "main"], cwd=source, check=True)
        subprocess.run(["git", "config", "user.email", "ci@example.test"], cwd=source, check=True)
        subprocess.run(["git", "config", "user.name", "CI Test"], cwd=source, check=True)

        write_router_helper(source)
        (source / "common.txt").write_text("common\n", encoding="utf-8")
        subprocess.run(["git", "add", "."], cwd=source, check=True)
        subprocess.run(["git", "commit", "-q", "-m", "common"], cwd=source, check=True)
        common_sha = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=source, text=True).strip()
        subprocess.run(["git", "branch", "feature"], cwd=source, check=True)

        (source / "base-only.txt").write_text("base\n", encoding="utf-8")
        subprocess.run(["git", "add", "."], cwd=source, check=True)
        subprocess.run(["git", "commit", "-q", "-m", "base"], cwd=source, check=True)
        base_sha = subprocess.check_output(
            ["git", "rev-parse", "HEAD"], cwd=source, text=True
        ).strip()

        subprocess.run(["git", "checkout", "-q", "feature"], cwd=source, check=True)
        web_file = source / "web" / "app" / "page.tsx"
        web_file.parent.mkdir(parents=True)
        web_file.write_text("changed\n", encoding="utf-8")
        subprocess.run(["git", "add", "."], cwd=source, check=True)
        subprocess.run(["git", "commit", "-q", "-m", "feature"], cwd=source, check=True)
        head_sha = subprocess.check_output(
            ["git", "rev-parse", "HEAD"], cwd=source, text=True
        ).strip()

        subprocess.run(["git", "checkout", "-q", "main"], cwd=source, check=True)
        subprocess.run(
            ["git", "merge", "-q", "--no-ff", "feature", "-m", "synthetic merge"],
            cwd=source,
            check=True,
        )
        merge_sha = subprocess.check_output(
            ["git", "rev-parse", "HEAD"], cwd=source, text=True
        ).strip()

        subprocess.run(
            ["git", "clone", "-q", "--depth", "2", source.resolve().as_uri(), str(shallow)],
            check=True,
        )
        assert subprocess.run(
            ["git", "merge-base", base_sha, head_sha],
            cwd=shallow,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        ).returncode != 0

        output_path = shallow / "github-output.txt"
        result = subprocess.run(
            ["bash", "-c", isolate_ci_tmp(script, root)],
            cwd=shallow,
            env={
                **os.environ,
                "EVENT_NAME": "pull_request",
                # The event payload keeps the base the pull request was last
                # synced against. Once main moves on, that commit is outside
                # the depth-2 checkout of the synthetic merge.
                "BASE_SHA": common_sha if stale_event_base else base_sha,
                "HEAD_SHA": head_sha,
                "MERGE_SHA": merge_sha,
                "GITHUB_OUTPUT": str(output_path),
                # The trusted base router lays its checkout out under $RUNNER_TEMP,
                # and the step runs under `set -u`. GitHub sets it; a local run
                # does not, so without this the suite only passes inside CI.
                "RUNNER_TEMP": os.environ.get("RUNNER_TEMP") or str(runner_temp),
            },
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=True,
        )
        return result, output_path.read_text(encoding="utf-8").splitlines()


def test_workflow_routes_from_shallow_synthetic_merge() -> None:
    result, outputs = run_detect_step_on_shallow_synthetic_merge(stale_event_base=False)

    assert "Could not compute PR diff" not in result.stderr
    assert outputs == ["macos=false", "web=true", "agent_session_web=false", "swift_packages=false", "release_build=false"]


def test_workflow_routes_when_main_moved_past_the_event_base() -> None:
    result, outputs = run_detect_step_on_shallow_synthetic_merge(stale_event_base=True)

    assert "Could not compute PR diff" not in result.stderr
    # base-only.txt landed on main after the event base. It is not part of the
    # pull request and must not route macOS.
    assert outputs == ["macos=false", "web=true", "agent_session_web=false", "swift_packages=false", "release_build=false"]


def test_workflow_empty_diff_skips_product_areas() -> None:
    result, outputs = run_detect_step_for_paths([])

    assert "PR diff is empty; skipping product-area CI." in result.stdout
    assert outputs == [
        "macos=false",
        "web=false",
        "agent_session_web=false",
        "swift_packages=false",
        "release_build=false",
    ]


def test_router_changes_run_everything() -> None:
    assert_areas(
        ["scripts/ci/detect_ci_change_areas.py"],
        macos=True,
        web=True,
        agent_session_web=True,
    )
    assert_areas(
        ["scripts/ci/subprocess.py"],
        macos=True,
        web=True,
        agent_session_web=True,
    )
    assert_areas(
        ["tests/test_ci_change_areas.py"],
        macos=False,
        web=False,
        agent_session_web=False,
    )


def test_ghosttykit_checksum_pin_runs_macos() -> None:
    assert_areas(["scripts/ghosttykit-checksums.txt"], macos=True, web=False)


def test_ghosttykit_checksum_pr_uses_release_guard_only() -> None:
    # The classifier remains macOS-aware for manual/full CI routing above, but
    # a checksum-only pull request takes the dedicated release-check path before
    # invoking the classifier so it cannot be hidden by a build cache.
    result, outputs = run_detect_step_for_paths(["scripts/ghosttykit-checksums.txt"])

    assert "GhosttyKit provenance-only PR; running the release guard." in result.stdout
    assert outputs == [
        "macos=false",
        "web=false",
        "agent_session_web=false",
        "swift_packages=false",
        "release_build=false",
    ]


def test_ghosttykit_guard_wiring_pr_stays_on_release_guard() -> None:
    result, outputs = run_detect_step_for_paths(
        [
            "ghostty",
            "scripts/download-prebuilt-ghosttykit.sh",
            "scripts/validate-xcframework-archive.py",
            "scripts/ghosttykit-checksums.txt",
            "tests/test_ci_ghosttykit_release_check.sh",
            "tests/test_ci_change_areas.py",
            ".github/workflows/ci.yml",
        ]
    )

    assert "GhosttyKit provenance-only PR; running the release guard." in result.stdout
    assert outputs == [
        "macos=false",
        "web=false",
        "agent_session_web=false",
        "swift_packages=false",
        "release_build=false",
    ]


def test_workflow_only_pr_uses_trusted_base_without_product_work() -> None:
    result, outputs = run_detect_step_for_paths([".github/workflows/ci.yml"])

    assert "CI routing-policy-only PR; skipping product-area CI." in result.stdout
    assert outputs == [
        "macos=false",
        "web=false",
        "agent_session_web=false",
        "swift_packages=false",
        "release_build=false",
    ]


# PR #14141's diff: the detector, its tests, and the detect step of ci.yml's
# `changes` job. Run 35956687867 queued the Mac standalone lanes, among them
# `remote-daemon-macos-tests`, on the Mac pool for it.
ROUTING_POLICY_PATHS = [
    ".github/workflows/ci.yml",
    "scripts/ci/detect_ci_change_areas.py",
    "tests/test_ci_change_areas.py",
]
MAC_STANDALONE_OUTPUTS = ("remote_daemon", "remote_daemon_native")


def route_ci_workflow_edit(
    head_workflow: str, extra_paths: tuple[str, ...] = (),
) -> dict[str, str]:
    """Every `changes` output for a diff that edits ci.yml to `head_workflow`."""
    head_files = {
        ".github/workflows/ci.yml": head_workflow,
        "scripts/ci/detect_ci_change_areas.py": HELPER.read_text(encoding="utf-8") + "# edited\n",
        "tests/test_ci_change_areas.py": "# edited\n",
    }
    _, outputs = run_detect_step_for_paths(
        [*ROUTING_POLICY_PATHS, *extra_paths], head_files=head_files, standalone=True,
    )
    values = dict(line.split("=", 1) for line in outputs)
    assert set(MAC_STANDALONE_OUTPUTS) <= values.keys(), outputs
    return values


def test_routing_policy_edits_skip_the_mac_standalone_lanes() -> None:
    real = CI_WORKFLOW.read_text(encoding="utf-8")
    for job in ("changes", "ci-status", "guards", "linux-preflight", "macos-admission-gate"):
        values = route_ci_workflow_edit(edit_job(real, job))
        for name in MAC_STANDALONE_OUTPUTS:
            assert values[name] == "false", (job, name, values)
        # The Linux-only browser lane keeps running for every ci.yml edit.
        assert values["browser"] == "true", (job, values)
        assert values["macos"] == "false", (job, values)


def test_ci_workflow_edits_to_a_mac_lane_caller_still_select_it() -> None:
    real = CI_WORKFLOW.read_text(encoding="utf-8")
    daemon = route_ci_workflow_edit(edit_job(real, "remote-daemon"))
    assert daemon["remote_daemon"] == "true", daemon
    assert daemon["remote_daemon_native"] == "true", daemon

    macos = route_ci_workflow_edit(edit_job(real, "macos"))
    assert macos["remote_daemon"] == "false", macos

    # Triggers, env, permissions and concurrency reach every job.
    preamble = route_ci_workflow_edit(real.replace("\njobs:\n", "\n# edited\njobs:\n", 1))
    for name in MAC_STANDALONE_OUTPUTS:
        assert preamble[name] == "true", (name, preamble)


def test_mac_standalone_lane_inputs_still_select_their_lanes_beside_routing_edits() -> None:
    real = CI_WORKFLOW.read_text(encoding="utf-8")
    edited = edit_job(real, "changes")
    daemon = route_ci_workflow_edit(edited, (".github/workflows/remote-daemon.yml",))
    assert daemon["remote_daemon"] == "true", daemon
    assert daemon["remote_daemon_native"] == "true", daemon


def test_standalone_route_fails_open_without_a_readable_ci_workflow_base() -> None:
    script = workflow_job_step_script("changes", "Route standalone project workflows")
    real = CI_WORKFLOW.read_text(encoding="utf-8")
    for base in (None, "not a workflow\n"):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            routed = isolate_ci_tmp(script, root)
            (root / "cmux-ci-changed-files.txt").write_text(".github/workflows/ci.yml\n")
            if base is not None:
                (root / "cmux-ci-base-workflow.yml").write_text(base)
            workflow = root / ".github" / "workflows" / "ci.yml"
            workflow.parent.mkdir(parents=True)
            workflow.write_text(edit_job(real, "changes"))
            output = root / "output.txt"
            subprocess.run(["bash", "-c", routed], cwd=root, check=True, capture_output=True,
                           env={**os.environ, "GITHUB_OUTPUT": str(output)})
            assert output.read_text().splitlines() == [
                "browser=true", "remote_daemon=true", "remote_daemon_native=true",
            ], base


def test_swift_warning_budget_runs_macos() -> None:
    assert_areas([".github/swift-warning-budget.tsv"], macos=True, web=False)


def test_cli_writes_github_outputs() -> None:
    with tempfile.TemporaryDirectory() as temp_dir:
        files_path = Path(temp_dir) / "files.txt"
        output_path = Path(temp_dir) / "github-output.txt"
        files_path.write_text("web/app/page.tsx\n", encoding="utf-8")

        result = subprocess.run(
            [
                sys.executable,
                str(HELPER),
                "--event-name",
                "pull_request",
                "--files-from",
                str(files_path),
                "--github-output",
                str(output_path),
            ],
            check=True,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )

        assert "Resolved areas: macos=false web=true" in result.stdout
        assert output_path.read_text(encoding="utf-8").splitlines() == [
            "macos=false",
            "web=true",
            "agent_session_web=false",
            "swift_packages=false",
            "release_build=false",
        ]


def test_cli_empty_diff_runs_all_areas() -> None:
    with tempfile.TemporaryDirectory() as temp_dir:
        files_path = Path(temp_dir) / "files.txt"
        output_path = Path(temp_dir) / "github-output.txt"
        files_path.write_text("", encoding="utf-8")

        result = subprocess.run(
            [
                sys.executable,
                str(HELPER),
                "--event-name",
                "pull_request",
                "--files-from",
                str(files_path),
                "--github-output",
                str(output_path),
            ],
            check=True,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )

        assert "PR diff is empty; running all CI areas." in result.stdout
        assert "Resolved areas: macos=true web=true agent_session_web=true" in result.stdout
        assert output_path.read_text(encoding="utf-8").splitlines() == [
            "macos=true",
            "web=true",
            "agent_session_web=true",
            "swift_packages=true",
            "release_build=true",
        ]


def test_non_pr_events_run_all_areas() -> None:
    result = subprocess.run(
        [sys.executable, str(HELPER), "--event-name", "workflow_dispatch"],
        check=True,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )

    assert "Resolved areas: macos=true web=true agent_session_web=true" in result.stdout


def _plan_lines(*args: str, env: Optional[dict] = None) -> list[str]:
    result = subprocess.run(
        [sys.executable, str(HELPER), *args],
        check=True, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        env={**os.environ, "GITHUB_ACTIONS": "", **(env or {})},
    )
    return [line for line in result.stdout.splitlines() if "ci-plan" in line]


def test_cli_names_the_plan_class_and_fallback_rule() -> None:
    # One line per run says whether the planner narrowed the run or fell
    # back to every area, and which rule forced the fallback, so a weekly
    # roll-up can report the fail-open share (cmuxterm-hq
    # docs/reading/2026-11-26-cloudflare-dns-targeted-zone-builds.md).
    with tempfile.TemporaryDirectory() as temp_dir:
        files_path = Path(temp_dir) / "files.txt"
        files_path.write_text("web/app/page.tsx\n", encoding="utf-8")
        assert _plan_lines("--event-name", "pull_request", "--files-from", str(files_path)) == [
            "ci-plan v1 class=targeted fallback=none",
        ]
        files_path.write_text("", encoding="utf-8")
        assert _plan_lines("--event-name", "pull_request", "--files-from", str(files_path)) == [
            "ci-plan v1 class=fail_open fallback=empty_diff",
        ]
        # ci.yml with no base to compare its jobs against fails open.
        files_path.write_text(".github/workflows/ci.yml\n", encoding="utf-8")
        assert _plan_lines("--event-name", "pull_request", "--files-from", str(files_path)) == [
            "ci-plan v1 class=fail_open fallback=ci_yml_jobs_unreadable:1 first=.github/workflows/ci.yml",
        ]
    assert _plan_lines("--event-name", "push") == ["ci-plan v1 class=full fallback=post_merge_event"]
    # In Actions the same line is also a notice annotation on the check run.
    assert _plan_lines("--event-name", "push", env={"GITHUB_ACTIONS": "true"}) == [
        "ci-plan v1 class=full fallback=post_merge_event",
        "::notice title=ci-plan::ci-plan v1 class=full fallback=post_merge_event",
    ]


def test_classify_files_collects_fail_open_rules() -> None:
    fallbacks: list[tuple[str, str]] = []
    module.classify_files([".github/workflows/ci.yml", "web/app/page.tsx"], fallbacks=fallbacks)
    assert fallbacks == [("ci_yml_jobs_unreadable", ".github/workflows/ci.yml")]
    fallbacks = []
    module.classify_files(["web/app/page.tsx"], fallbacks=fallbacks)
    assert fallbacks == []


def test_ci_status_job_accepts_skipped_routed_jobs() -> None:
    block = workflow_job_block("ci-status")

    for job_name in [
        "changes",
        "static-preflight",
        "guards",
        "browser",
        "remote-daemon",
        "web",
        "linux-preflight",
        "macos",
    ]:
        assert f"      - {job_name}" in block
    for job_name in MACOS_JOBS:
        assert f"      - {job_name}" not in block

    # Runs after a failure (so a red needs reports), but not on pull requests into feat-cmux-next, nor on a
    # ghosttykit-only dispatch (#74820), which runs none of the jobs it reports.
    assert ("if: ${{ !cancelled() && !(github.event_name == 'pull_request' && "
            "github.event.pull_request.base.ref == 'feat-cmux-next') && "
            "!(github.event_name == 'workflow_dispatch' && inputs.ghosttykit_only == true) }}") in block
    assert "PLATFORM_NEEDS: ${{ toJSON(needs) }}" in block
    assert 'allowed = {"success", "skipped"}' in block


# ci.yml's legacy lanes skip PRs into feat-cmux-next, which cmux-next.yml covers.
FEAT_CMUX_NEXT_PR_SKIP = "(github.event_name != 'pull_request' || !(startsWith(github.event.pull_request.base.ref, 'feat-cmux-next') || startsWith(github.event.pull_request.base.ref, 'lane/')))"


def test_feat_next_route_keeps_one_compile_for_webview_resources() -> None:
    workflow = CI_WORKFLOW.read_text(encoding="utf-8")
    start = workflow.index("      - name: Route cmux-next pull requests away from legacy product lanes")
    block = workflow[start:workflow.index("      - name: Route standalone project workflows", start)]
    assert "webview_native" not in block
    assert 'echo "macos=false"' in block
    assert 'echo "release_build=false"' in block
    assert 'echo "full_suite=false"' in block


def test_feat_next_route_preserves_focused_package_lane() -> None:
    workflow = CI_WORKFLOW.read_text(encoding="utf-8")
    start = workflow.index("      - name: Route cmux-next pull requests away from legacy product lanes")
    block = workflow[start:workflow.index("      - name: Route standalone project workflows", start)]
    assert "package_route=true" in block
    # A pull request that changes CmuxNext and another package still tests the other package (hq#11644).
    assert "!/^Packages\\/macOS\\/CmuxNext\\//" in block
    assert "cmuxnext_route" not in block
    assert 'echo "macos=false"' in block
    assert 'echo "swift_packages=true"' in block
    assert 'echo "release_build=false"' in block


def test_cmux_next_does_not_run_full_suite_for_unrelated_packages() -> None:
    # Since #21504 the pull_request paths admit every product input
    # (Packages/macOS/** included) and only decide whether the workflow
    # starts; cmux_next_route.py picks the tier. A file in a package
    # CmuxNext does not use must not reach the full suite there.
    workflow = (ROOT / ".github/workflows/cmux-next.yml").read_text(encoding="utf-8")
    pull = workflow[workflow.index("  pull_request:"):workflow.index("  push:")]
    assert "      - Packages/macOS/CmuxNext/**" in pull
    # The module every other test imports, not a second copy in sys.modules: a copy here made
    # test_cmux_next_route.py's LinuxLaneTests patch it while route() read the first one.
    if str(ROOT / "scripts/ci") not in sys.path:
        sys.path.insert(0, str(ROOT / "scripts/ci"))
    import cmux_next_route as router
    for path in (
        "Packages/macOS/CmuxPhonePush/Sources/CmuxPhonePush/PhonePushPayload.swift",
        "Packages/iOS/CmuxMobilePairedMac/Package.swift",
    ):
        assert (ROOT / path).is_file(), path
        result = router.route(ROOT, "pull_request", [path], set())
        assert not result.full, (path, result.reasons)
        assert not result.tests, (path, sorted(result.tests))


def test_ci_status_waits_for_platform_workflows() -> None:
    block = workflow_job_block("ci-status")

    assert "name: Check platform workflow routing" in block
    for job_name in ("changes", "linux-preflight", "macos", "web"):
        assert f"      - {job_name}" in block
    for job_name in MACOS_JOBS:
        assert f"      - {job_name}" not in block
    # The verdict folded in from the retired `tests` job keeps its skip of
    # cmux NEXT pull requests, stacked ones included (next_line), inside the step.
    routing = block.split("name: Check platform workflow routing", 1)[1]
    assert 'get("next_line") == "true"' in routing
    assert 'os.environ.get("GITHUB_BASE_REF") == "feat-cmux-next"' in routing
    assert 'macos_route not in {"true", "false"}' in block
    assert 'macos_result != "success"' in block
    assert 'web_result not in {"success", "skipped"}' in block


WEBVIEWS_BUN_JOBS = ("react-apps-check-shard", "diff-sidecar-check")


def _setup_bun_versions(text: str) -> list[str]:
    action = "uses: oven-sh/setup-bun@0c5077e51419868618aeaa5fe8019c62421857d6"
    versions = []
    for suffix in text.split(action)[1:]:
        setup_tail = suffix.split("\n      - name: ", 1)[0]
        match = re.search(r'^          bun-version: "(\d+\.\d+\.\d+)"$', setup_tail, re.MULTILINE)
        assert match, f"setup-bun step without an exact bun-version: {setup_tail!r}"
        versions.append(match.group(1))
    return versions


def test_web_workflow_pins_every_bun_setup_version() -> None:
    workflow = WEB_WORKFLOW.read_text(encoding="utf-8")
    versions = _setup_bun_versions(workflow)
    assert versions
    # One bun for every web job, the version webviews/package.json pins.
    package = json.loads((ROOT / "webviews" / "package.json").read_text(encoding="utf-8"))
    assert set(versions) == {package["devEngines"]["packageManager"]["version"]}


def test_webviews_bun_jobs_match_dev_engines_pin() -> None:
    package = json.loads((ROOT / "webviews" / "package.json").read_text(encoding="utf-8"))
    manager = package["devEngines"]["packageManager"]
    assert manager["name"] == "bun"
    # A mismatched bun must fail loudly, never fetch a tool at install time.
    assert manager["onFail"] == "error"
    workflow = WEB_WORKFLOW.read_text(encoding="utf-8")
    for job in WEBVIEWS_BUN_JOBS:
        assert _setup_bun_versions(workflow_job_block(job, WEB_WORKFLOW)) == [manager["version"]], job


def test_react_apps_check_keeps_a_stable_aggregate_gate() -> None:
    block = workflow_job_block("react-apps-check", WEB_WORKFLOW)
    # #24927 moved a pull request's base comparison into react-apps-base-check;
    # the gate waits on it too and requires it only on pull requests.
    assert "needs: [web-subarea-scope, react-apps-check-shard, react-apps-base-check]" in block
    assert 'required_jobs = ["react-apps-check-shard"]' in block
    assert 'required_jobs.append("react-apps-base-check")' in block
    # web / react-doctor is gone (a push-only report that could not fail); cmux-next-react-doctor.yml is the scan.
    assert "react-doctor" not in block
    # always(): a cancelled shard reports a red gate, never a skipped (passing) one. A post-merge batch probe
    # (inputs.only set) runs no aggregate: its probed shards answer for themselves.
    assert "if: ${{ always() && inputs.web == 'true' && needs.web-subarea-scope.outputs.react_apps == 'true' && inputs.only == '' }}" in block


def test_react_doctor_scan_lives_in_its_own_workflow() -> None:
    # web / react-doctor ran `--fail-on none` on pushes only and caught nothing (CI catch-value audit,
    # 2026-11-26); it and the runner map only it read are removed. The pull request scan stays.
    workflow = WEB_WORKFLOW.read_text(encoding="utf-8")
    assert "\n  react-doctor:\n" not in workflow
    assert "\n  runners:\n" not in workflow
    ratchet = (WEB_WORKFLOW.parent / "cmux-next-react-doctor.yml").read_text(encoding="utf-8")
    assert "  pull_request:\n" in ratchet and "react_doctor_gate.py --changed-from" in ratchet


def test_every_setup_bun_and_setup_node_step_follows_its_one_pin() -> None:
    # webviews/package.json devEngines is the one bun version; every setup-bun
    # step in every workflow installs exactly it, so a bump is one edit there
    # plus these copies, and a copy left behind fails here. Node has no copies
    # at all: every setup-node step reads a pin file (_assert_setup_node_reads_a_pin_file).
    package = json.loads((ROOT / "webviews" / "package.json").read_text(encoding="utf-8"))
    pin = package["devEngines"]["packageManager"]["version"]
    workflows = ROOT / ".github" / "workflows"
    action = "oven-sh/setup-bun@"
    found = 0

    for workflow_path in sorted(workflows.glob("*.yml")):
        lines = workflow_path.read_text(encoding="utf-8").splitlines()
        version_line = r'^\s+bun-version:\s*"?(\$\{\{[^}]*\}\}|[^"\s#]*)"?'
        # A step may reuse another's inputs through a YAML alias
        # (`with: *bun-with`); read the version from the anchored block.
        anchored: dict[str, list[str]] = {}
        for index, line in enumerate(lines):
            if anchor := re.match(r"^\s+with:\s*&([A-Za-z0-9_-]+)\s*$", line):
                anchored[anchor.group(1)] = [
                    match.group(1)
                    for candidate in lines[index + 1:index + 6]
                    if (match := re.match(version_line, candidate))
                ]
        for index, line in enumerate(lines):
            if action not in line:
                continue
            found += 1
            tail = lines[index + 1:index + 7]
            versions = [
                match.group(1)
                for candidate in tail
                if (match := re.match(version_line, candidate))
            ]
            for candidate in tail:
                if alias := re.match(r"^\s+with:\s*\*([A-Za-z0-9_-]+)\s*$", candidate):
                    versions += anchored.get(alias.group(1), [])
            assert versions, (
                workflow_path.relative_to(ROOT),
                index + 1,
                "setup-bun must declare an explicit bun-version",
            )
            derived = re.fullmatch(r"\$\{\{\s*steps\.([A-Za-z0-9_-]+)\.outputs\.version\s*\}\}", versions[0])
            if derived:
                # A step that reads the pin from devEngines at run time
                # (fast-checks.yml, #29757) installs exactly it too.
                step_id = derived.group(1)
                reader = "\n".join(lines[:index])
                start = reader.rfind(f"id: {step_id}")
                assert start >= 0, (workflow_path.relative_to(ROOT), index + 1, f"no step {step_id}")
                body = reader[start:]
                assert "webviews/package.json" in body and "devEngines" in body, (
                    workflow_path.relative_to(ROOT),
                    index + 1,
                    f"step {step_id} must read the bun pin from webviews/package.json devEngines",
                )
                continue
            assert versions[0] == pin, (
                workflow_path.relative_to(ROOT),
                index + 1,
                f"setup-bun installs bun {versions[0]}; webviews/package.json devEngines declares {pin}",
            )

    assert found >= 20, "setup-bun inventory unexpectedly disappeared"
    _assert_setup_node_reads_a_pin_file(workflows)


# The Node pins, one file per Node line (repo root, so every cone sparse checkout has them):
# .node-version is the default line; .node-version-22 the 22 line the Oct 2026 security pin
# kept (8b2e0183c6); .node-version-sdk-floor the oldest Node the TypeScript SDK supports
# (cmux-tui/bindings/typescript engines >=20), which cmux-tui-sdks.yml tests on.
NODE_PIN_FILES = (".node-version", ".node-version-22", ".node-version-sdk-floor")
# A job whose workspace root is another commit (or none) checks out its own commit's pins here.
NODE_PIN_CHECKOUT = ".build/node-pin"
# The Node a tree from before .node-version keys and builds its web bundles on.
PRE_NODE = re.search(r'^PRE_NODE_VERSION_FILE_NODE = "([^"]+)"$', (
    ROOT / "scripts" / "cmux-next" / "web-bundle-key.py").read_text(encoding="utf-8"), re.M).group(1)


def _pins_a_checkout_has(with_: dict) -> tuple[set[str], str]:
    # The pin files an actions/checkout step leaves at its path, and why. A cone-mode sparse
    # checkout always has the repository root's files (git sparse-checkout's cone mode), so it has
    # them; a no-cone one has those its patterns match, the last matching pattern winning.
    repository = str(with_.get("repository") or "").strip()
    if repository not in ("", "${{ github.repository }}", "manaflow-ai/cmux"):
        return set(), f"a checkout of {repository}"
    patterns = [line.strip() for line in str(with_.get("sparse-checkout") or "").splitlines() if line.strip()]
    cone = str(with_.get("sparse-checkout-cone-mode", "true")).strip().lower() != "false"
    if not patterns or cone:
        return set(NODE_PIN_FILES), "a full or cone-mode checkout"
    present = set()
    for name in NODE_PIN_FILES:
        matched = False
        for pattern in patterns:
            negated = pattern.startswith("!")
            body = pattern[1:] if negated else pattern
            if body.endswith("/"):
                continue  # a directory pattern: no root file
            if fnmatch.fnmatchcase(name, body.lstrip("/").removeprefix("**/")):
                matched = not negated
        if matched:
            present.add(name)
    return present, f"a no-cone sparse checkout of {patterns}"


STEP_SCRIPT = re.compile(r"^\s*bash\s+(?:\"?\$GITHUB_WORKSPACE\"?/)?(scripts/ci/nightly-steps/[\w.-]+\.sh)\s*$")


def _step_shell(step: dict) -> str:
    """A step's shell: its run block, or the scripts/ci/nightly-steps body it calls (#79079 moved
    nightly.yml's inline run bodies there verbatim), so the pin checks judge what the step runs."""
    run = str(step.get("run", ""))
    called = STEP_SCRIPT.match(run.strip())
    if called and (ROOT / called.group(1)).is_file():
        return (ROOT / called.group(1)).read_text(encoding="utf-8")
    return run


def _run_pin_step(script: str, pin: str, value: str | None) -> dict[str, str]:
    """Run a pin step's shell in a scratch tree, with `pin` holding `value` (or absent), and return the
    outputs it wrote. The step is judged by what it does, so any wording that reads the pin passes."""
    import subprocess
    import tempfile
    with tempfile.TemporaryDirectory() as tree:
        for name in NODE_PIN_FILES:  # a step may read every pin under set -e; only `pin` varies
            if name != pin or value is not None:
                Path(tree, name).write_text((value if name == pin else "0.0.1") + "\n", encoding="utf-8")
        out = Path(tree, "github-output")
        out.write_text("", encoding="utf-8")
        subprocess.run(["bash", "-c", script], cwd=tree,
                       env=git_fixture_env.fixture_env({"PATH": os.environ["PATH"], "GITHUB_OUTPUT": str(out)}),
                       capture_output=True, timeout=20)
        return dict(line.split("=", 1) for line in out.read_text(encoding="utf-8").splitlines() if "=" in line)


def _assert_setup_node_reads_a_pin_file(workflows: Path, minimum: int = 100) -> None:
    for name in NODE_PIN_FILES:
        value = (ROOT / name).read_text(encoding="utf-8").strip()
        assert re.fullmatch(r"\d+\.\d+\.\d+", value), f"{name} must hold one exact Node version, not {value!r}"
    allowed = set(NODE_PIN_FILES) | {f"{NODE_PIN_CHECKOUT}/{name}" for name in NODE_PIN_FILES}
    found = 0
    for workflow_path in sorted(workflows.glob("*.yml")):
        rel = workflow_path.relative_to(ROOT) if workflow_path.is_relative_to(ROOT) else workflow_path.name
        text = workflow_path.read_text(encoding="utf-8")
        jobs = yaml.safe_load(text).get("jobs") or {}
        for number, line in enumerate(text.splitlines(), 1):
            # web-bundle-key.py's toolchain_identity takes CMUX_WEB_NODE_VERSION ahead of .node-version: a
            # workflow that types it keys bundles on a second copy of the pin, stale after the next bump.
            assert not re.match(r"^\s+CMUX_WEB_NODE_VERSION:", line), (
                f"{rel}:{number} sets CMUX_WEB_NODE_VERSION; web-bundle-key.py reads the tree's .node-version, "
                "so drop the override"
            )
            literal = re.match(r"^\s+node-version:\s*(.*)$", line)
            if not literal:
                continue
            value = literal.group(1).strip()
            # A job that checks out another commit (the nightly build commit) or nothing (a token
            # job) takes the pin from a job that read it at this workflow's commit.
            # A job that switches to the PR base reads the head's pin first, in that step.
            relayed = re.fullmatch(
                r"\$\{\{ (needs|steps)\.([A-Za-z0-9_-]+)\.outputs\.(node_version(?:_22)?) \}\}", value)
            if relayed:
                kind, source_job, output = relayed.groups()
                if kind == "steps":
                    steps = [step for job in jobs.values() for step in (job.get("steps") or [])
                             if step.get("id") == source_job]
                else:
                    steps = (jobs.get(source_job) or {}).get("steps") or []
                source = "\n".join(_step_shell(step) for step in steps if f"{output}=" in _step_shell(step))
                pin = ".node-version-22" if output.endswith("_22") else ".node-version"
                assert _run_pin_step(source, pin, "1.2.3").get(output) == "1.2.3", (
                    f"{rel}:{number}: job {source_job} must read output {output} from {pin}"
                )
                continue
            raise AssertionError(
                f"{rel}:{number}: setup-node pins Node {value} by hand; use "
                "node-version-file: .node-version (the one Node pin; .node-version-22 or "
                ".node-version-sdk-floor for those lines) and bump the version there"
            )
        for job_name, job in jobs.items():
            pinned = False
            # The workspace tree the job switched to, when it is not this workflow's commit: a checkout
            # into the workspace root of another ref (cmux-next.yml's inputs.same_tree_sha, a release
            # sha), or a step that detaches onto another commit (a layer applied onto an older base).
            # That tree may predate the pin files, and setup-node fails on a missing file (#44131).
            alternate = ""
            read_here = set()  # steps that read a pin before the job left the workflow's tree
            # Checkout path -> (the pin files it holds, why). A checkout clears its directory, a
            # checkout nested in it included, so a workspace-root checkout after the pins checkout
            # leaves no pins there (#44131: a sparse checkout without the pin setup-node reads).
            trees: dict[str, tuple[set[str], str]] = {}

            def has_pin(read: str, where: str) -> None:
                tree, _, name = read.rpartition("/")
                tree = os.path.normpath(tree or ".")
                present, why = trees.get(tree, (set(), "no checkout there"))
                assert name in present, (
                    f"{rel} job {job_name}: {where} reads {read}, but the job's checkouts cannot "
                    f"contain it ({tree}: {why}); add /.node-version* to that sparse checkout or "
                    f"read {NODE_PIN_CHECKOUT}/{name} from a checkout of the pins"
                )

            for step in job.get("steps") or []:
                uses = str(step.get("uses", ""))
                with_ = step.get("with") or {}
                run = str(step.get("run", ""))
                if step.get("id") and not alternate:
                    read_here.add(step["id"])
                if uses.startswith("actions/checkout@") and with_.get("path") == NODE_PIN_CHECKOUT:
                    pinned = True
                if uses.startswith("actions/checkout@"):
                    path = os.path.normpath(str(with_.get("path") or "."))
                    for tree in list(trees):
                        if path == "." or tree == path or tree.startswith(path + "/"):
                            del trees[tree]
                    trees[path] = _pins_a_checkout_has(with_)
                # A run step that reads a pin unguarded (a job that relays it as an output).
                directory = str(step.get("working-directory")
                                or ((job.get("defaults") or {}).get("run") or {}).get("working-directory") or ".")
                for read in re.findall(r"(?:<|\bcat)\s*[\"']?(\S*?\.node-version(?:-22|-sdk-floor)?)\b", run):
                    if (f"[ -f {read} ]" in run or f"test -f {read}" in run
                            or re.search(re.escape(read) + r"\)?\s*\|\|", run)):
                        continue  # guarded: a tree without the file takes a fallback
                    where = f"step {step.get('name') or step.get('id')!r}"
                    assert not alternate or read.startswith(NODE_PIN_CHECKOUT), (
                        f"{rel} job {job_name}: {where} reads {read} unguarded from a tree that may "
                        f"predate it ({alternate}); guard it with [ -f {read} ] and fall back to "
                        f"web-bundle-key.py's PRE_NODE_VERSION_FILE_NODE ({PRE_NODE})"
                    )
                    has_pin(os.path.normpath(os.path.join(directory, read)), where)
                if uses.startswith("actions/checkout@") and str(with_.get("path") or ".") in (".", "./"):
                    ref = str(with_.get("ref") or "").strip()
                    if ref not in ("", "${{ github.sha }}"):
                        alternate = f"checkout ref {ref}"
                if re.search(r"\bgit\b[^\n]*\bcheckout\b[^\n]*--detach", run):
                    alternate = alternate or f"step {step.get('name') or step.get('id')!r} detaches"
                if not uses.startswith("actions/setup-node@"):
                    continue
                found += 1
                if "node-version" in with_:
                    relayed = re.fullmatch(r"\$\{\{ steps\.([A-Za-z0-9_-]+)\.outputs\.node_version(?:_22)? \}\}",
                                           str(with_["node-version"]).strip())
                    if alternate and relayed and relayed.group(1) not in read_here:
                        # Read from the switched tree: it must key a tree without the file the way
                        # web-bundle-key.py does, not fail on it.
                        source = "\n".join(_step_shell(s) for s in job.get("steps") or []
                                           if s.get("id") == relayed.group(1))
                        assert (_run_pin_step(source, ".node-version", "1.2.3").get("node_version") == "1.2.3"
                                and _run_pin_step(source, ".node-version", None).get("node_version") == PRE_NODE), (
                            f"{rel} job {job_name}: step {relayed.group(1)} reads .node-version from the "
                            f"tree it switched to ({alternate}) with no fallback for a tree without the "
                            f"file; fall back to web-bundle-key.py's PRE_NODE_VERSION_FILE_NODE ({PRE_NODE})"
                        )
                    continue  # a relayed pin, checked above
                source = with_.get("node-version-file")
                assert source in allowed, (
                    f"{rel} job {job_name}: setup-node must read node-version-file: .node-version "
                    f"(or another file of {NODE_PIN_FILES}), not {source!r}"
                )
                assert not source.startswith(NODE_PIN_CHECKOUT) or pinned, (
                    f"{rel} job {job_name}: setup-node reads {source} but no earlier step checks out "
                    f"the pins into {NODE_PIN_CHECKOUT}"
                )
                assert not alternate or source.startswith(NODE_PIN_CHECKOUT), (
                    f"{rel} job {job_name}: setup-node reads {source} from a tree that may predate it "
                    f"({alternate}); read {NODE_PIN_CHECKOUT}/{source} (a checkout of the pins at "
                    f"github.sha) or the tree's pin with web-bundle-key.py's fallback"
                )
                has_pin(source, "setup-node")
    assert found >= minimum, "setup-node inventory unexpectedly disappeared"


def test_a_relayed_node_pin_read_by_a_step_script_is_judged_by_the_script() -> None:
    # #79079 moved nightly.yml's inline run bodies into scripts/ci/nightly-steps/*.sh, decide's
    # "Read the Node pins" among them. The relay check then judged the step's one-line `bash` call,
    # which writes no output in a scratch tree, and failed every tree (base job
    # dc3865708042240905b28e69: "nightly.yml:1238: job decide must read output node_version").
    script = ROOT / "scripts" / "ci" / "nightly-steps" / "inline-01-read-the-node-pins.sh"
    assert script.is_file(), script
    with tempfile.TemporaryDirectory() as directory:
        workflows = Path(directory)
        (workflows / "w.yml").write_text(textwrap.dedent(f"""\
            jobs:
              decide:
                steps:
                  - id: node-pins
                    run: bash {script.relative_to(ROOT)}
              build:
                needs: decide
                steps:
                  - uses: actions/setup-node@x
                    with:
                      node-version: ${{{{ needs.decide.outputs.node_version }}}}
            """), encoding="utf-8")
        _assert_setup_node_reads_a_pin_file(workflows, minimum=1)
        # A script that writes no pin is still named.
        (workflows / "w.yml").write_text(textwrap.dedent("""\
            jobs:
              decide:
                steps:
                  - id: node-pins
                    run: bash scripts/ci/nightly-steps/no-such-step.sh
              build:
                needs: decide
                steps:
                  - uses: actions/setup-node@x
                    with:
                      node-version: ${{ needs.decide.outputs.node_version }}
            """), encoding="utf-8")
        try:
            _assert_setup_node_reads_a_pin_file(workflows, minimum=1)
        except AssertionError as error:
            assert "job decide must read output node_version" in str(error), error
        else:
            raise AssertionError("a relay step that writes no pin passed")


def test_setup_node_fails_on_a_pin_its_checkouts_cannot_have() -> None:
    # #44131 review: a job whose sparse checkout leaves out the pin setup-node reads fails before it
    # runs. Cone mode keeps the root's files (the pins too); no-cone keeps what its patterns name;
    # a workspace-root checkout clears a pins checkout made before it.
    checkout = "actions/checkout@de0fac2e4500dabe0009e67214ff5f5447ce83dd"
    setup = "actions/setup-node@48b55a011bda9f5d6aeb4c2d9c7362e8dae4041e"
    pins = {"uses": checkout, "with": {"ref": "${{ github.sha }}", "path": NODE_PIN_CHECKOUT,
                                       "sparse-checkout": "/.node-version*", "sparse-checkout-cone-mode": False}}

    def job(*steps: dict) -> dict:
        return {"jobs": {"job": {"runs-on": "ubuntu-24.04", "steps": list(steps)}}}

    def sparse(patterns: str, cone: bool) -> dict:
        return {"uses": checkout, "with": {"sparse-checkout": patterns, "sparse-checkout-cone-mode": cone}}

    def node(path: str) -> dict:
        return {"uses": setup, "with": {"node-version-file": path}}

    cases = {
        "cone": (True, job(sparse("workers/iroh-v2\nscripts/e2e\n", True), node(".node-version-22"))),
        "no-cone-without-pin": (False, job(sparse("/scripts/ci/\n", False), node(".node-version"))),
        "no-cone-with-pin": (True, job(sparse("/scripts/ci/\n/.node-version*\n", False), node(".node-version"))),
        "no-cone-other-pin": (False, job(sparse("/.node-version\n", False), node(".node-version-22"))),
        "no-cone-negated": (False, job(sparse("/*\n!/.node-version*\n", False), node(".node-version"))),
        "pins-checkout": (True, job(sparse("/scripts/ci/\n", False), pins, node(f"{NODE_PIN_CHECKOUT}/.node-version"))),
        "root-checkout-clears-pins": (False, job(pins, sparse("/scripts/ci/\n", False),
                                                 node(f"{NODE_PIN_CHECKOUT}/.node-version"))),
        "other-repository": (False, job({"uses": checkout, "with": {"repository": "manaflow-ai/cmux-platform"}},
                                        node(".node-version"))),
        "no-checkout": (False, job(node(".node-version"))),
        "no-cone-any-depth": (True, job(sparse("/scripts/ci/\n**/.node-version\n", False), node(".node-version"))),
        "run-step-read-after-switch": (False, job(sparse("/*\n", False), {"run": "git checkout --detach HEAD^1"},
                                                  {"id": "pin", "run": "v=$(cat .node-version)"})),
        "run-step-read": (False, job(sparse("/scripts/ci/\n", False),
                                     {"id": "pin", "run": "echo \"v=$(tr -d '[:space:]' < .node-version)\""})),
    }
    for name, (ok, workflow) in cases.items():
        with tempfile.TemporaryDirectory() as tmp:
            Path(tmp, f"{name}.yml").write_text(yaml.safe_dump(workflow), encoding="utf-8")
            try:
                _assert_setup_node_reads_a_pin_file(Path(tmp), minimum=0)
                passed = True
            except AssertionError as error:
                passed = False
                assert "cannot contain it" in str(error) or "may predate it" in str(error), (name, str(error))
            assert passed == ok, f"{name}: the pin check {'failed' if ok else 'passed'}"



def test_pin_check_rejects_a_typed_web_node_version() -> None:
    workflow = {"on": "push", "env": {"CMUX_WEB_NODE_VERSION": "24.22.1"},
                "jobs": {"j": {"runs-on": "ubuntu-latest", "steps": [{"run": "true"}]}}}
    with tempfile.TemporaryDirectory() as tmp:
        Path(tmp, "typed.yml").write_text(yaml.safe_dump(workflow), encoding="utf-8")
        try:
            _assert_setup_node_reads_a_pin_file(Path(tmp), minimum=0)
        except AssertionError as error:
            assert "sets CMUX_WEB_NODE_VERSION" in str(error), str(error)
        else:
            raise AssertionError("a hand-typed CMUX_WEB_NODE_VERSION passed the pin check")

def test_web_typecheck_retries_native_tsgo_abort() -> None:
    script = workflow_job_step_script("web-typecheck", "Typecheck", WEB_WORKFLOW)

    assert "bun run typecheck 2>&1 | tee \"$log\"" in script
    assert "grep -Fq 'Aborted (core dumped)' \"$log\"" in script
    assert "retrying once" in script
    assert "bun run test:instant" not in script


def test_ci_instant_navigation_owns_typecheck_once() -> None:
    config = (ROOT / "web/playwright.instant.config.ts").read_text()
    typecheck = workflow_job_block("web-typecheck", WEB_WORKFLOW)
    instant = workflow_job_block("web-instant-navigation", WEB_WORKFLOW)
    web_validation = workflow_job_block("tests", WEB_VALIDATION_WORKFLOW)
    assert "CMUX_INSTANT_SKIP_TYPECHECK" in config
    assert "process.env.CMUX_INSTANT_SKIP_TYPECHECK === \"1\"" in config
    package_json = (ROOT / "web/package.json").read_text()
    assert '"test:instant": "playwright test -c playwright.instant.config.ts"' in package_json
    assert '"test:instant:checked"' not in package_json

    # The only second invocation is the bounded retry owned by the independent
    # Typecheck job. The browser job must never own a typecheck.
    assert typecheck.count("bun run typecheck") == 2
    assert "bun run typecheck" not in instant
    assert "CMUX_INSTANT_CHECK_TYPECHECK" not in instant
    assert '          CMUX_INSTANT_SKIP_TYPECHECK: "1"' in instant
    assert "        run: bun run test:instant" in instant

    validation_typecheck = web_validation.index("        run: bun run typecheck")
    validation_instant = web_validation.index("      - run: bun run test:instant")
    assert validation_typecheck < validation_instant
    assert web_validation[validation_typecheck:validation_instant].count("bun run typecheck") == 1
    validation_instant_step = web_validation[validation_instant:]
    assert "CMUX_INSTANT_CHECK_TYPECHECK" not in validation_instant_step
    assert '        env:\n          CMUX_INSTANT_SKIP_TYPECHECK: "1"' in validation_instant_step


def test_macos_workflow_call_starts_after_cheap_static_gate() -> None:
    caller = workflow_job_block("macos")

    assert "      - changes" in caller
    assert "      - static-preflight" in caller
    assert "      - linux-preflight" not in caller
    assert "uses: ./.github/workflows/ci-macos.yml" in caller
    assert "needs.changes.outputs.macos != 'false'" in caller
    assert (
        "needs.changes.outputs.full_suite == 'true' "
        "|| needs.changes.outputs.compile_admitted != 'true'"
    ) in caller
    for route in (
        "macos",
        "full_suite",
        "compile_admitted",
        "release_build",
        "source_parent1",
    ):
        assert f"      {route}: ${{{{ needs.changes.outputs.{route} }}}}" in caller
    assert "      actions: read" in caller
    assert "      contents: read" in caller
    assert "      pull-requests: read" in caller

    assert "needs.static-preflight.result == 'success'" in caller
    assert "needs.linux-preflight.result" not in caller

    admission = workflow_job_block("macos-compile-admission", MACOS_WORKFLOW)
    assert "needs.changes" not in admission
    assert "needs.linux-preflight" not in admission
    assert "inputs.source_parent1" in admission


def _ci_jobs() -> dict:
    return read_workflow(CI_WORKFLOW)["jobs"]


def test_workflow_reads_reuse_parse_but_not_mutable_results() -> None:
    _parsed_workflow.cache_clear()
    try:
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "ci.yml"
            path.write_text("jobs:\n  a: &job\n    steps: [{run: echo first}]\n  b: *job\n")
            macos = Path(directory) / "ci-macos.yml"
            macos.write_text("jobs: {macos: {runs-on: macos}}")
            with patch.object(sys.modules[__name__], "CI_WORKFLOW", path), \
                    patch.object(sys.modules[__name__], "MACOS_WORKFLOW", macos), \
                    patch.object(yaml, "safe_load", wraps=yaml.safe_load) as load:
                _prime_workflow_cache()
                assert load.call_count == 1
                load.reset_mock()
                assert "macos" in read_workflow(macos)["jobs"]
                assert load.call_count == 0
                first = _ci_jobs()
                second = _ci_jobs()
                assert load.call_count == 1
                assert first == second
                assert first["a"] is first["b"]
                first["a"]["steps"][0]["run"] = "changed"
                assert second["a"]["steps"][0]["run"] == "echo first"
                assert _ci_jobs()["a"]["steps"][0]["run"] == "echo first"
                assert load.call_count == 1
                path.write_text(path.read_text().replace("echo first", "echo second"))
                assert _ci_jobs()["a"]["steps"][0]["run"] == "echo second"
                assert load.call_count == 2
    finally:
        _parsed_workflow.cache_clear()


def _job_needs(jobs: dict, key: str) -> list[str]:
    needs = jobs[key].get("needs", [])
    return [needs] if isinstance(needs, str) else list(needs)


def _job_runs_only_on_linux(job: dict) -> bool:
    uses = job.get("uses")
    if uses:
        called = read_workflow((ROOT / uses.removeprefix("./")))
        return all(_job_runs_only_on_linux(inner) for inner in called["jobs"].values())
    cells = workflow_jobs.runs_on_cells(job)
    if not cells:  # a matrix nothing resolves, or no runs-on: not shown to be Linux-only
        return False
    return all(_runs_on_is_linux(runs_on) for runs_on in cells)


def _runs_on_is_linux(runs_on: str) -> bool:
    # A job on the runner capability map (.github/runners.json) names its key.
    capabilities = re.findall(r"outputs\.map\)\.([a-z0-9_]+)", runs_on)
    if capabilities:
        return all(key.startswith("linux") for key in capabilities)
    return "macos" not in runs_on.lower() and ("ubuntu" in runs_on or "LINUX_RUNNER" in runs_on)


def test_macos_admission_gate_needs_every_fast_linux_only_job() -> None:
    jobs = _ci_jobs()
    entry = {"changes", "static-preflight"}
    setup: set[str] = set()
    # The gate is derived, not hand-picked: every job that starts right after
    # the entry jobs and runs only on Linux. A job with any Mac runner is
    # already billed and slow, so waiting on it would save nothing. A job
    # that cannot fail (continue-on-error at job level) can never decline
    # macOS, so the gate skips it too.
    expected = entry | {
        key
        for key in jobs
        if key not in entry | setup | {"macos-admission-gate"}
        and set(_job_needs(jobs, key)) <= entry | setup
        and _job_runs_only_on_linux(jobs[key])
        and jobs[key].get("continue-on-error") is not True
    }
    assert set(_job_needs(jobs, "macos-admission-gate")) == expected
    assert {"guards", "web", "fast-guards"} <= expected
    assert not {"remote-daemon", "linux-preflight"} & expected

    def depends_on_macos(key: str) -> bool:
        return any(need == "macos" or depends_on_macos(need) for need in _job_needs(jobs, key))

    assert not any(depends_on_macos(need) for need in expected)


def test_only_mac_work_waits_for_static_preflight() -> None:
    jobs = _ci_jobs()
    # Linux-only jobs start beside the static stage instead of queueing behind
    # it: waiting added its whole duration to every pull request's critical
    # path to save a few Linux minutes on a lint failure.
    for key in ("guards", "ghosttykit-release-check", "browser", "web"):
        assert _job_runs_only_on_linux(jobs[key]), key
        assert _job_needs(jobs, key) == ["changes"], key
    # Every job with a Mac runner still waits, so a lint failure bills no
    # Mac minutes.
    mac_jobs = {key for key in jobs if not _job_runs_only_on_linux(jobs[key])}
    assert {"remote-daemon", "macos"} <= mac_jobs
    for key in mac_jobs:
        assert "static-preflight" in _job_needs(jobs, key), key
    # A red static stage still fails the run's verdicts and declines macOS.
    for key in ("macos-admission-gate", "linux-preflight", "ci-status"):
        assert "static-preflight" in _job_needs(jobs, key), key


def test_macos_admission_gate_uses_job_results_not_polling() -> None:
    gate = workflow_job_block("macos-admission-gate")
    assert "!cancelled()" in gate
    assert "github.event_name == 'pull_request'" in gate
    assert "needs.changes.result == 'success'" in gate
    # A red static check already skips `macos`; the gate must not add a
    # second red job for it.
    assert "needs.static-preflight.result == 'success'" in gate
    assert "needs.changes.outputs.macos != 'false'" in gate
    # The CI_LINUX_SPLIT key names the job (ci/macos-admission-gate), not a Mac label.
    gate_runs_on = gate.split("runs-on:", 1)[1].split("\n", 1)[0]
    assert "macos" not in re.sub(r"\['ci/[\w-]+'\]", "", gate_runs_on), gate_runs_on
    # No API budget: GITHUB_TOKEN requests are shared by every workflow.
    assert "    permissions: {}" in gate
    step = workflow_job_step_script("macos-admission-gate", "Decline macOS after a failed Linux gate")
    for polling in ("gh api", "sleep", "curl"):
        assert polling not in step
    workflow_text = CI_WORKFLOW.read_text(encoding="utf-8")
    assert "CI_MACOS_ADMISSION_DEBOUNCE_SECONDS" not in workflow_text
    assert "macos-debounce" not in workflow_text

    caller = workflow_job_block("macos")
    # Compile admission is the run's longest path, so it starts beside the
    # fast Linux jobs; the gate holds back the product's consumers instead.
    assert "      - macos-admission-gate" not in caller
    assert "needs.macos-admission-gate" not in caller
    # `macos` keeps its own static gate: a failed static check skips the gate
    # and must still skip macOS.
    assert "needs.static-preflight.result == 'success'" in caller
    # macOS waits for no Linux verdict beyond the static stage.
    assert "needs.linux-preflight" not in caller
    assert "      - macos-admission-gate" in workflow_job_block("ci-status")


CONSUMER_GATE_STEP = "Hold consumers behind the fast Linux gate"
COMPILE_GATE_STEP = "Stop before compiling after a declined fast Linux gate"
FAST_LINUX_GATE = ROOT / "scripts" / "ci" / "fast_linux_gate.py"


def test_compile_admission_holds_every_product_consumer_behind_the_gate() -> None:
    admission = workflow_job_block("macos-compile-admission", MACOS_WORKFLOW)
    step = workflow_step_block_in(MACOS_WORKFLOW, "macos-compile-admission", CONSUMER_GATE_STEP)
    # It reads the job the caller names without polling or sleeping. Pagination
    # over the bounded Actions response is allowed so late jobs cannot be missed.
    assert 'GATE_JOB: "macOS admission gate"' in step
    assert "name: macOS admission gate" in workflow_job_block("macos-admission-gate")
    assert "python3 scripts/ci/fast_linux_gate.py consumers" in step
    script = FAST_LINUX_GATE.read_text(encoding="utf-8")
    assert "sleep" + "(" not in script
    assert "time." not in script
    # The gate only judges a pull request's first attempt; a re-run is asking
    # for the Mac results.
    assert "github.event_name == 'pull_request' && github.run_attempt == 1" in step
    # The product is published before the decision, so a declined job proves
    # what a passed one does and the reuse lookups can accept it.
    order = [line.removeprefix("      - name: ") for line in admission.splitlines() if line.startswith("      - name: ")]
    gate_at = order.index(CONSUMER_GATE_STEP)
    assert order.index("Seed node-local compiled product cache") < gate_at
    # No status function: the implicit success() is what makes a failure
    # here mean every earlier step passed.
    assert "always()" not in step and "failure()" not in step
    # Every Mac job that runs the product needs admission, so a decline
    # skips it.
    jobs = read_workflow(MACOS_WORKFLOW)["jobs"]
    for key in ("cli-product-tests", "release-admission", "release-build"):
        assert "macos-compile-admission" in _job_needs(jobs, key), key
        assert "needs.macos-compile-admission.result == 'success'" in jobs[key]["if"], key


def test_compile_admission_stops_before_compiling_after_a_declined_gate() -> None:
    admission = workflow_job_block("macos-compile-admission", MACOS_WORKFLOW)
    step = workflow_step_block_in(MACOS_WORKFLOW, "macos-compile-admission", COMPILE_GATE_STEP)
    assert 'GATE_JOB: "macOS admission gate"' in step
    assert "python3 scripts/ci/fast_linux_gate.py compile" in step
    # First attempt of a pull request only, never after a product reuse hit,
    # and canary probes compile regardless.
    for term in (
        "github.event_name == 'pull_request' && github.run_attempt == 1",
        "steps.reuse-products.outputs.hit != 'true'",
        "!startsWith(github.head_ref, 'canary/')",
    ):
        assert term in step, term
    assert "always()" not in step and "failure()" not in step
    # Before anything touches DerivedData or the owned Mac's recorded state,
    # so a stop leaves nothing for the keep steps to save.
    order = [line.removeprefix("      - name: ") for line in admission.splitlines() if line.startswith("      - name: ")]
    gate_at = order.index(COMPILE_GATE_STEP)
    assert order.index("Resolve Swift packages") < gate_at
    for later in (
        "Adopt the nightly DerivedData seed",
        "Adopt this owned Mac's DerivedData",
        "Record this owned Mac's build inputs",
        "Compile app-host test product",
    ):
        assert gate_at < order.index(later), later


def workflow_step_block_in(workflow_path: Path, job_name: str, step_name: str) -> str:
    lines = workflow_job_block(job_name, workflow_path).splitlines()
    start = lines.index(f"      - name: {step_name}")
    body = [lines[start]]
    for line in lines[start + 1 :]:
        if line.startswith("      - ") or (line.strip() and not line.startswith("        ")):
            break
        body.append(line)
    return "\n".join(body)


def run_consumer_gate(
    jobs: object,
    *,
    status: int = 200,
    step_name: str = CONSUMER_GATE_STEP,
    next_page: object | None = None,
) -> subprocess.CompletedProcess:
    import http.server
    import threading

    bodies = [json.dumps(jobs).encode()]
    if next_page is not None:
        bodies.append(json.dumps(next_page).encode())
    requests: list[str] = []

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self) -> None:  # noqa: N802
            requests.append(self.path)
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            if next_page is not None and len(requests) == 1:
                self.send_header(
                    "Link",
                    f'<http://127.0.0.1:{server.server_port}/repos/manaflow-ai/cmux/actions/runs/42/jobs?filter=latest&per_page=100&page=2>; rel="next"',
                )
            self.end_headers()
            self.wfile.write(bodies[min(len(requests) - 1, len(bodies) - 1)])

        def log_message(self, *args: object) -> None:
            pass

    server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        steps = read_workflow(MACOS_WORKFLOW)["jobs"]["macos-compile-admission"]["steps"]
        script = next(step["run"] for step in steps if step.get("name") == step_name)
        result = subprocess.run(
            ["bash", "-c", script],
            cwd=ROOT,
            env={
                **os.environ,
                "API_URL": f"http://127.0.0.1:{server.server_port}",
                "GH_TOKEN": "token",
                "REPOSITORY": "manaflow-ai/cmux",
                "RUN_ID": "42",
                "GATE_JOB": "macOS admission gate",
            },
            capture_output=True,
            text=True,
            check=False,
        )
    finally:
        server.shutdown()
        server.server_close()
    expected = ["/repos/manaflow-ai/cmux/actions/runs/42/jobs?filter=latest&per_page=100"]
    if next_page is not None:
        expected.append("/repos/manaflow-ai/cmux/actions/runs/42/jobs?filter=latest&per_page=100&page=2")
    assert requests == expected
    return result


def _gate_job(status: str, conclusion: object) -> dict:
    return {"jobs": [
        {"name": "changes", "status": "completed", "conclusion": "success"},
        {"name": "macOS admission gate", "status": status, "conclusion": conclusion},
    ]}


def test_consumer_gate_fails_admission_when_the_gate_declined() -> None:
    result = run_consumer_gate(_gate_job("completed", "failure"))
    assert result.returncode == 1
    assert "Not admitting macOS consumers" in result.stdout


def test_consumer_gate_follows_pagination_before_admitting() -> None:
    result = run_consumer_gate(
        {"jobs": [{"name": "changes", "status": "completed", "conclusion": "success"}]},
        next_page={"jobs": [{"name": "macOS admission gate", "status": "completed", "conclusion": "failure"}]},
    )
    assert result.returncode == 1
    assert "Not admitting macOS consumers" in result.stdout


def test_consumer_gate_admits_whenever_it_cannot_prove_a_decline() -> None:
    for label, jobs, status in (
        ("passed", _gate_job("completed", "success"), 200),
        ("skipped", _gate_job("completed", "skipped"), 200),
        # Still deciding: ci-status fails the run on a failed Linux job anyway.
        ("in progress", _gate_job("in_progress", None), 200),
        ("absent", {"jobs": [{"name": "changes", "status": "completed", "conclusion": "success"}]}, 200),
        ("unreadable", {"message": "Server Error"}, 500),
    ):
        result = run_consumer_gate(jobs, status=status)
        assert result.returncode == 0, f"{label}: {result.stdout}{result.stderr}"
        assert "Not admitting" not in result.stdout, label


def test_compile_gate_stops_the_compile_when_the_gate_declined() -> None:
    result = run_consumer_gate(_gate_job("completed", "failure"), step_name=COMPILE_GATE_STEP)
    assert result.returncode == 1
    assert "Not compiling" in result.stdout


def test_compile_gate_compiles_whenever_it_cannot_prove_a_decline() -> None:
    for label, jobs, status in (
        ("passed", _gate_job("completed", "success"), 200),
        ("skipped", _gate_job("completed", "skipped"), 200),
        # The usual case when setup is quick: the consumer gate decides later.
        ("in progress", _gate_job("in_progress", None), 200),
        ("absent", {"jobs": [{"name": "changes", "status": "completed", "conclusion": "success"}]}, 200),
        ("unreadable", {"message": "Server Error"}, 500),
    ):
        result = run_consumer_gate(jobs, status=status, step_name=COMPILE_GATE_STEP)
        assert result.returncode == 0, f"{label}: {result.stdout}{result.stderr}"
        assert "Not compiling" not in result.stdout, label


def run_macos_admission_gate(needs: dict, *, attempt: str = "1") -> subprocess.CompletedProcess:
    script = workflow_job_step_script("macos-admission-gate", "Decline macOS after a failed Linux gate")
    return subprocess.run(
        ["bash", "-c", script],
        env={**os.environ, "GITHUB_RUN_ATTEMPT": attempt, "GATE_NEEDS": json.dumps(needs)},
        capture_output=True,
        text=True,
        check=False,
    )


def _gate_needs(**overrides: str) -> dict:
    results = {
        "changes": "success",
        "static-preflight": "success",
        "fast-guards": "success",
        "suite-coverage": "skipped",
        "ghosttykit-release-check": "success",
        "browser": "skipped",
        "guards": "success",
        "web": "success",
    }
    results.update(overrides)
    return {name: {"result": result, "outputs": {}} for name, result in results.items()}


def test_macos_admission_gate_declines_a_failed_linux_job() -> None:
    declined = run_macos_admission_gate(_gate_needs(guards="failure"))
    # Declining by failing is load-bearing: "Re-run failed jobs" then re-runs
    # the gate and compile admission, and a re-run attempt admits macOS.
    assert declined.returncode == 1
    assert "guards already failed" in declined.stdout + declined.stderr


def test_macos_admission_gate_admits_whenever_it_cannot_prove_a_failure() -> None:
    for label, needs, attempt in (
        ("all passed or skipped", _gate_needs(), "1"),
        # A cancelled job means the run is going away; it is not a verdict.
        ("cancelled only", _gate_needs(web="cancelled"), "1"),
        # A re-run is asking for the results this would withhold.
        ("re-run attempt", _gate_needs(guards="failure"), "2"),
    ):
        result = run_macos_admission_gate(needs, attempt=attempt)
        assert result.returncode == 0, f"{label}: {result.stdout}{result.stderr}"
        assert "already failed" not in result.stdout + result.stderr, label


def run_platform_gate(needs: dict) -> subprocess.CompletedProcess:
    script = workflow_job_step_script("ci-status", "Check platform workflow routing")
    body = script.split("python3 - <<'PY'\n", 1)[1].rsplit("\nPY", 1)[0]
    return subprocess.run(
        [sys.executable, "-c", textwrap.dedent(body)],
        # The gate exits 0 early for a pull request into feat-cmux-next. Inside
        # that pull request's own CI the runner sets both variables, so they are
        # dropped here: the verdict under test must not depend on where it runs.
        env={
            **{k: v for k, v in os.environ.items() if k not in ("GITHUB_EVENT_NAME", "GITHUB_BASE_REF")},
            "PLATFORM_NEEDS": json.dumps(needs),
        },
        capture_output=True,
        text=True,
        check=False,
    )


def platform_gate_needs(
    macos: str = "true",
    macos_result: str = "success",
    web_result: str = "skipped",
    full_suite: str = "true",
    compile_admitted: str = "false",
) -> dict:
    return {
        "changes": {
            "result": "success",
            "outputs": {
                "macos": macos,
                "full_suite": full_suite,
                "compile_admitted": compile_admitted,
            },
        },
        "linux-preflight": {"result": "success"},
        "fast-guards": {"result": "success"},
        "macos": {"result": macos_result},
        "web": {"result": web_result},
    }


def test_platform_workflow_results_gate_ci_status() -> None:
    assert run_platform_gate(platform_gate_needs()).returncode == 0
    assert run_platform_gate(platform_gate_needs(macos_result="failure")).returncode == 1
    assert run_platform_gate(platform_gate_needs(macos_result="skipped")).returncode == 1
    assert run_platform_gate(platform_gate_needs(macos="false", macos_result="skipped")).returncode == 0
    assert run_platform_gate(
        platform_gate_needs(
            macos_result="skipped",
            full_suite="false",
            compile_admitted="true",
        )
    ).returncode == 0
    assert run_platform_gate(platform_gate_needs(web_result="failure")).returncode == 1


def test_linux_failure_still_blocks_ci_status_after_macos_succeeds() -> None:
    for outcome in ("failure", "cancelled", "skipped"):
        needs = platform_gate_needs(macos_result="success")
        needs["linux-preflight"]["result"] = outcome
        result = run_platform_gate(needs)
        assert result.returncode != 0, outcome
        if outcome == "cancelled":
            assert "cancelled: linux-preflight" in result.stderr
            assert "this run was stopped before it reported a test verdict" in result.stderr
        else:
            assert f"linux preflight did not pass: {outcome}" in result.stderr


def test_macos_status_accepts_compile_only_prior_admission_skip() -> None:
    inputs = {
        "macos": "true",
        "full_suite": "false",
        "compile_admitted": "true",
        "release_build": "false",
        "source_parent1": "parent",
    }
    skipped = dict.fromkeys(MACOS_JOBS, "skipped")
    assert run_macos_status(inputs=inputs, results=skipped).returncode == 0

    inputs["compile_admitted"] = "false"
    assert run_macos_status(inputs=inputs, results=skipped).returncode != 0


def test_build_input_fingerprint_tracks_product_identity_not_ci_orchestration() -> None:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
    from build_input_fingerprint import fingerprint
    import product_input_identity as product_inputs

    workflow = MACOS_WORKFLOW.read_text(encoding="utf-8")
    admission = product_inputs._job_block(
        workflow,
        product_inputs.MACOS_ADMISSION_JOB,
    )

    def tree(**files: str) -> list[str]:
        return [
            f"100644 blob {object_id}\t{path}"
            for path, object_id in files.items()
        ]

    base_tree = tree(
        **{
            "Sources/App.swift": "1" * 40,
            "scripts/ci/compile-app-host-test-product.sh": "2" * 40,
            "scripts/ci/pr_runner_pool.py": "3" * 40,
            ".github/workflows/ci.yml": "4" * 40,
            "tests/test_x.py": "5" * 40,
        }
    )
    base = fingerprint(base_tree, workflow, ["xcode=/Applications/Xcode.app"])

    # Changing CI orchestration still exercises CI, but it does not make the
    # already-compiled app-host product stale.
    orchestration_workflow = workflow
    metrics_admission = admission.replace(
        "      - name: Record compiled-product reuse metrics\n",
        "      - name: Record compiled-product reuse metrics\n"
        "        # metrics-only edit\n",
        1,
    )
    assert metrics_admission != admission
    orchestration_workflow = orchestration_workflow.replace(
        admission,
        metrics_admission,
        1,
    )
    orchestration_tree = tree(
        **{
            "Sources/App.swift": "1" * 40,
            "scripts/ci/compile-app-host-test-product.sh": "2" * 40,
            "scripts/ci/pr_runner_pool.py": "6" * 40,
            ".github/workflows/ci.yml": "7" * 40,
            "tests/test_x.py": "8" * 40,
        }
    )
    assert (
        fingerprint(
            orchestration_tree,
            orchestration_workflow,
            ["xcode=/Applications/Xcode.app"],
        )
        == base
    )

    changed_source = list(base_tree)
    changed_source[0] = (
        f"100644 blob {'9' * 40}\tSources/App.swift"
    )
    assert (
        fingerprint(
            changed_source,
            workflow,
            ["xcode=/Applications/Xcode.app"],
        )
        != base
    )

    changed_helper = list(base_tree)
    changed_helper[1] = (
        f"100644 blob {'a' * 40}\t"
        "scripts/ci/compile-app-host-test-product.sh"
    )
    assert (
        fingerprint(
            changed_helper,
            workflow,
            ["xcode=/Applications/Xcode.app"],
        )
        != base
    )

    changed_admission = admission.replace(
        '      CMUX_SKIP_ZIG_BUILD: "1"\n',
        '      CMUX_SKIP_ZIG_BUILD: "0"\n',
        1,
    )
    assert changed_admission != admission
    changed_recipe = workflow.replace(
        admission,
        changed_admission,
        1,
    )
    assert changed_recipe != workflow
    assert (
        fingerprint(
            base_tree,
            changed_recipe,
            ["xcode=/Applications/Xcode.app"],
        )
        != base
    )

    assert (
        fingerprint(
            base_tree,
            workflow,
            ["xcode=/Applications/Xcode_2.app"],
        )
        != base
    )


def admission_api(runs: list[dict], artifacts: dict[int, list[str]], jobs: dict[int, list[dict]], branch: str = "feature"):
    """Fake GitHub API: `artifacts` lists the artifact names each run holds."""
    from urllib.parse import parse_qs, urlsplit

    def api(path: str) -> dict:
        url = urlsplit(path)
        query = parse_qs(url.query, strict_parsing=True)
        if url.path.endswith("/workflows/ci.yml/runs"):
            assert query["event"] == ["pull_request"] and query["branch"] == [branch], path
            return {"workflow_runs": runs}
        run_id = int(url.path.split("/runs/")[1].split("/")[0])
        if url.path.endswith("/artifacts"):
            (name,) = query["name"]
            return {"total_count": artifacts.get(run_id, []).count(name)}
        assert query["filter"] == ["all"], path
        page = int(query.get("page", ["1"])[0])
        per_page = int(query["per_page"][0])
        run_jobs = jobs.get(run_id, [])
        return {"jobs": run_jobs[(page - 1) * per_page:page * per_page]}

    return api


def admission_run(run_id: int, owner: str = "manaflow-ai/cmux") -> dict:
    return {"id": run_id, "head_repository": {"full_name": owner}, "html_url": f"https://example/{run_id}"}


# ci.yml reaches the admission job through ci-macos.yml, so GitHub reports it
# as "<caller job> / <job name>". The fixture must use the composed name the
# API actually returns; using the bare name hid a regression in which both
# reuse lookups silently matched nothing.
ADMISSION_JOB_API_NAME = "macos / macOS compile admission"


def admission_job(conclusion: str, run_attempt: int = 1) -> dict:
    return {"name": ADMISSION_JOB_API_NAME, "conclusion": conclusion, "run_attempt": run_attempt}


def test_only_an_in_org_run_with_a_passed_admission_counts_as_admitted() -> None:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
    from find_admitted_build import admitted_run, artifact_name

    repo = "manaflow-ai/cmux"
    api_for, run = admission_api, admission_run
    inputs = [artifact_name("abc", 1)]
    passed = [admission_job("success")]
    failed = [admission_job("failure")]

    def find(api) -> str | None:
        return admitted_run(api, repo, "feature", "abc", current_run_id=9)

    assert find(api_for([run(9), run(8)], {8: inputs, 9: inputs}, {8: passed, 9: passed})) == "https://example/8"
    assert find(api_for([run(9)], {9: inputs}, {9: passed})) is None, "the current run cannot admit itself"
    assert find(api_for([run(8)], {8: [artifact_name("other", 1)]}, {8: passed})) is None, "different build inputs"
    assert find(api_for([run(8)], {8: inputs}, {8: failed})) is None, "admission did not pass"
    assert find(api_for([run(8)], {8: inputs}, {8: []})) is None, "admission was skipped or never ran"
    assert find(api_for([run(8, owner="someone/cmux")], {8: inputs}, {8: passed})) is None, "a fork's run is not trusted"

    def broken(_path: str) -> dict:
        raise subprocess.CalledProcessError(1, "gh")

    assert find(broken) is None, "an API failure means compile"
    assert find(lambda _path: []) is None, "an unexpected payload means compile"


def test_admission_counts_only_for_the_inputs_fingerprinted_in_the_same_attempt() -> None:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
    from find_admitted_build import admitted_run, artifact_name

    def find(fingerprint: str, artifacts: list[str], jobs: list[dict]) -> str | None:
        api = admission_api([admission_run(8)], {8: artifacts}, {8: jobs})
        return admitted_run(api, "manaflow-ai/cmux", "feature", fingerprint, current_run_id=9)

    # Attempt 1 compiled "old" and passed. The rerun fingerprinted "new" (the
    # selected Xcode moved) and failed, so nothing ever compiled "new".
    artifacts = [artifact_name("old", 1), artifact_name("new", 2)]
    jobs = [admission_job("success", run_attempt=1), admission_job("failure", run_attempt=2)]
    assert find("new", artifacts, jobs) is None
    assert find("old", artifacts, jobs) == "https://example/8"

    # The reverse: only the rerun passed, so only its inputs are admitted.
    jobs = [admission_job("failure", run_attempt=1), admission_job("success", run_attempt=2)]
    assert find("old", artifacts, jobs) is None
    assert find("new", artifacts, jobs) == "https://example/8"

    # A rerun of failed jobs alone reuses the first attempt's fingerprint, which
    # no longer pins the toolchain the rerun compiled with.
    assert find("old", [artifact_name("old", 1)], jobs) is None


def test_a_gate_declined_admission_still_admits_its_inputs() -> None:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
    import find_admitted_build
    import reuse_app_host_products
    from find_admitted_build import admitted_run, artifact_name

    # The fast Linux gate failed compile admission after it published, so the
    # push that fixes the Linux job reuses the product instead of compiling.
    assert find_admitted_build.GATE_DECLINE_STEP == reuse_app_host_products.GATE_DECLINE_STEP
    declined = {
        **admission_job("failure"),
        "steps": [
            {"name": "Compile app-host test product", "conclusion": "success"},
            {"name": find_admitted_build.GATE_DECLINE_STEP, "conclusion": "failure"},
        ],
    }
    api = admission_api([admission_run(8)], {8: [artifact_name("abc", 1)]}, {8: [declined]})
    assert admitted_run(api, "manaflow-ai/cmux", "feature", "abc", current_run_id=9) == "https://example/8"
    compile_failed = {**declined, "steps": [{"name": "Compile app-host test product", "conclusion": "failure"}]}
    api = admission_api([admission_run(8)], {8: [artifact_name("abc", 1)]}, {8: [compile_failed]})
    assert admitted_run(api, "manaflow-ai/cmux", "feature", "abc", current_run_id=9) is None


def test_admission_lookup_finds_matching_attempt_beyond_the_first_jobs_page() -> None:
    original_path = sys.path.copy()
    try:
        sys.path.insert(0, str(ROOT / "scripts/ci"))
        from find_admitted_build import admitted_run, artifact_name
    finally:
        sys.path[:] = original_path

    # An earlier attempt's fan-out fills the first page. Only the later
    # attempt compiled the desired inputs successfully.
    earlier_jobs = [admission_job("failure")] * 100
    jobs = earlier_jobs + [admission_job("success", run_attempt=2)]
    for fingerprint, expected in (("new", "https://example/8"), ("old", None)):
        api = admission_api(
            [admission_run(8)],
            {8: [artifact_name("old", 1), artifact_name("new", 2)]},
            {8: jobs},
        )
        assert admitted_run(api, "manaflow-ai/cmux", "feature", fingerprint, current_run_id=9) == expected


def test_admission_lookup_falls_back_when_a_later_jobs_page_fails() -> None:
    original_path = sys.path.copy()
    try:
        sys.path.insert(0, str(ROOT / "scripts/ci"))
        from find_admitted_build import admitted_run, artifact_name
        from urllib.parse import parse_qs, urlsplit
    finally:
        sys.path[:] = original_path

    base_api = admission_api(
        [admission_run(8)], {8: [artifact_name("abc", 2)]},
        {8: [admission_job("failure")] * 100 + [admission_job("success", run_attempt=2)]},
    )
    pages = []

    def api(path: str) -> dict:
        url = urlsplit(path)
        if url.path.endswith("/jobs"):
            page = int(parse_qs(url.query).get("page", ["1"])[0])
            pages.append(page)
            if page == 2:
                raise subprocess.CalledProcessError(1, "gh")
        return base_api(path)

    assert admitted_run(api, "manaflow-ai/cmux", "feature", "abc", current_run_id=9) is None
    assert pages == [1, 2], "the lookup must reach the failed page before falling back"


def test_admission_lookup_bounds_job_pages_and_stops_after_a_match() -> None:
    original_path = sys.path.copy()
    try:
        sys.path.insert(0, str(ROOT / "scripts/ci"))
        from find_admitted_build import admitted_run, artifact_name
        from urllib.parse import parse_qs, urlsplit
    finally:
        sys.path[:] = original_path

    # Cap lookup work even when a run has many attempts. Missing an old
    # admission is safe: this candidate compiles normally instead.
    for jobs, expected, expected_pages in (
        ([admission_job("failure")] * 1000, None, [1, 2, 3]),
        ([admission_job("success")] * 100, "https://example/8", [1]),
        ([], None, [1]),
    ):
        base_api = admission_api([admission_run(8)], {8: [artifact_name("abc", 1)]}, {8: jobs})
        pages = []

        def api(path: str) -> dict:
            url = urlsplit(path)
            if url.path.endswith("/jobs"):
                pages.append(int(parse_qs(url.query).get("page", ["1"])[0]))
            return base_api(path)

        assert admitted_run(api, "manaflow-ai/cmux", "feature", "abc", current_run_id=9) == expected
        assert pages == expected_pages


def test_admission_lookup_sends_reserved_branch_characters_literally() -> None:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
    from find_admitted_build import admitted_run, artifact_name

    for branch in ("feature/c++", "fix/a&b", "fix/a=b#c d", "wip/100%"):
        api = admission_api([admission_run(8)], {8: [artifact_name("abc", 1)]}, {8: [admission_job("success")]}, branch=branch)
        assert admitted_run(api, "manaflow-ai/cmux", branch, "abc", current_run_id=9) == "https://example/8", branch


def admission_helper():
    original_path = sys.path.copy()
    try:
        sys.path.insert(0, str(ROOT / "scripts/ci"))
        return importlib.import_module("find_admitted_build")
    finally:
        sys.path[:] = original_path


def test_admission_api_limits_each_request_to_the_remaining_budget() -> None:
    from unittest.mock import patch
    admission = admission_helper()

    for remaining, expected in ((30, 10), (3, 3)):
        with patch.object(admission.time, "monotonic", return_value=100), \
                fake_gh(admission) as request:
            assert admission.gh_api("example", deadline=100 + remaining) == {}
            assert request.call_args.kwargs["timeout"] == expected


def test_admission_api_never_starts_after_the_overall_deadline() -> None:
    from unittest.mock import patch
    admission = admission_helper()

    with patch.object(admission.time, "monotonic", return_value=100), \
            fake_gh(admission) as request:
        try:
            admission.gh_api("example", deadline=100)
        except TimeoutError:
            pass
        else:
            raise AssertionError("an expired lookup must stop before starting gh")
        request.assert_not_called()


def test_admission_api_discards_a_response_arriving_after_the_deadline() -> None:
    from unittest.mock import patch
    admission = admission_helper()

    with patch.object(admission.time, "monotonic", side_effect=[100, 130]), \
            fake_gh(admission):
        try:
            admission.gh_api("example", deadline=130)
        except TimeoutError:
            pass
        else:
            raise AssertionError("a late response must not admit a compile")


def test_admission_lookup_timeout_or_missing_cli_falls_back_to_compiling() -> None:
    from unittest.mock import patch
    admission = admission_helper()

    for error in (subprocess.TimeoutExpired(["gh", "api"], 10), FileNotFoundError("gh")):
        with tempfile.TemporaryDirectory() as temporary:
            output = Path(temporary) / "output"
            with fake_gh(admission, side_effect=error):
                result = admission.main([
                    "--repository", "manaflow-ai/cmux", "--branch", "feature",
                    "--fingerprint", "abc", "--current-run-id", "9",
                    "--github-output", str(output),
                ])
            assert result == 0
            assert output.read_text() == "compile_admitted=false\n"


def test_admission_lookup_shares_one_deadline_across_successive_requests() -> None:
    from unittest.mock import patch
    admission = admission_helper()

    base_api = admission_api(
        [admission_run(8)], {8: [admission.artifact_name("abc", 2)]},
        {8: [admission_job("failure")] * 100 + [admission_job("success", run_attempt=2)]},
    )
    clock = [100.0]
    budgets = []

    def request(command, timeout):
        budgets.append(timeout)
        if timeout < 9:
            clock[0] += timeout
            raise subprocess.TimeoutExpired(command, timeout)
        clock[0] += 9
        return json.dumps(base_api(command[2]))

    with tempfile.TemporaryDirectory() as temporary:
        output = Path(temporary) / "output"
        with patch.object(admission.time, "monotonic", side_effect=lambda: clock[0]), \
                fake_gh(admission, request):
            assert admission.main([
                "--repository", "manaflow-ai/cmux", "--branch", "feature",
                "--fingerprint", "abc", "--current-run-id", "9",
                "--github-output", str(output),
            ]) == 0
        assert budgets == [10, 10, 10, 3], budgets
        assert clock[0] == 130
        assert output.read_text() == "compile_admitted=false\n"


def workflow_step_block(job_name: str, step_name: str) -> str:
    lines = workflow_job_block(job_name).splitlines()
    start = lines.index(f"      - name: {step_name}")
    body = [lines[start]]
    for line in lines[start + 1 :]:
        if line.startswith("      - ") or (line.strip() and not line.startswith("        ")):
            break
        body.append(line)
    return "\n".join(body)


def test_build_input_reuse_steps_never_fail_the_changes_job() -> None:
    # Reuse is an optimization. A step that breaks leaves compile_admitted unset,
    # which compiles; it must not take routing down with it.
    for step in (
        "Fingerprint the build inputs",
        "Skip compile when build inputs are unchanged",
        "Publish the build-input fingerprint",
        "Look for an earlier run that compiled these inputs",
    ):
        assert "        continue-on-error: true" in workflow_step_block("changes", step).splitlines(), step


def test_unchanged_build_inputs_skip_mac_compile_before_runner_allocation() -> None:
    changes = workflow_job_block("changes")
    assert (
        "compile_admitted: ${{ steps.unchanged_inputs.outputs.compile_admitted == 'true' && 'true' || steps.admitted.outputs.compile_admitted }}"
        in changes
    )
    assert (
        "ghosttykit_release: ${{ (steps.unchanged_inputs.outputs.compile_admitted == 'true' || (github.event_name == 'pull_request' && (startsWith(github.event.pull_request.base.ref, 'feat-cmux-next') || startsWith(github.event.pull_request.base.ref, 'lane/')) && "
        "!(contains(github.event.pull_request.labels.*.name, 'full-ci') && (github.event.pull_request.base.ref != 'feat-cmux-next' || (github.event.action == 'labeled' && github.event.label.name == 'full-ci') || (vars.CI_FULL_CI_ONE_SHOT || '1') == '0')) && steps.ghosttykit_provenance.outputs.changed == 'false')) && 'false' || steps.linux_guards.outputs.ghosttykit_release }}"
        in changes
    )

    unchanged = workflow_step_block("changes", "Skip compile when build inputs are unchanged")
    assert "--revision 'HEAD^1'" in unchanged
    assert 'echo "compile_admitted=true" >> "$GITHUB_OUTPUT"' in unchanged
    assert "build_input_fingerprint\\.py|product_input_identity\\.py" in unchanged

    lookup = workflow_step_block("changes", "Look for an earlier run that compiled these inputs")
    assert "steps.unchanged_inputs.outputs.compile_admitted != 'true'" in lookup
    # A feat-cmux-next pull request never routes macOS (next-route), so it
    # spends no runs/jobs reads on a compile_admitted nothing consumes.
    assert "steps.next-route.outputs.macos != 'false'" in lookup


def test_pool_picker_reads_the_routes_the_job_outputs_carry() -> None:
    # With next-route's macOS lanes off, the picker plans no Mac job and makes
    # no API call; reading detect's raw route spent three per feat push.
    picker = workflow_step_block("changes", "Choose the pull request macOS pool")
    for env, step_output in (
        ("RUN_MACOS", "steps.next-route.outputs.macos || steps.detect.outputs.macos"),
        ("RUN_FULL_SUITE", "steps.next-route.outputs.full_suite || steps.suite.outputs.full_suite"),
        ("RUN_SWIFT_PACKAGES", "steps.next-route.outputs.swift_packages || steps.detect.outputs.swift_packages"),
        ("RUN_RELEASE_BUILD", "steps.next-route.outputs.release_build || steps.detect.outputs.release_build"),
    ):
        assert f"          {env}: ${{{{ {step_output} }}}}" in picker, env


def test_published_fingerprint_artifact_is_the_one_the_lookup_reads() -> None:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
    from find_admitted_build import artifact_name

    block = workflow_step_block("changes", "Publish the build-input fingerprint")
    (name,) = [line.split("name: ", 1)[1] for line in block.splitlines() if line.startswith("          name: ")]
    published = name.replace("${{ steps.inputs.outputs.fingerprint }}", "abc").replace("${{ github.run_attempt }}", "2")
    assert published == artifact_name("abc", 2)


def test_full_suite_runs_still_require_the_suite() -> None:
    assert run_platform_gate(platform_gate_needs("true", macos_result="success")).returncode == 0
    assert run_platform_gate(platform_gate_needs("true", macos_result="skipped")).returncode == 1
    # A missing route output must never relax the aggregate platform gate.
    assert run_platform_gate(platform_gate_needs(None, macos_result="skipped")).returncode == 1


def test_only_pull_requests_under_the_compile_only_policy_skip_the_suite() -> None:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
    from choose_ci_suite import wants_full_suite

    assert wants_full_suite("pull_request", "compile-only", []) is False
    assert wants_full_suite("pull_request", "compile-only", ["bug", "full-ci"]) is True
    assert wants_full_suite("pull_request", "compile-only", None) is True
    assert wants_full_suite("pull_request", "", []) is True
    assert wants_full_suite("pull_request", "full", []) is True
    for event in ("merge_group", "workflow_dispatch", "push"):
        assert wants_full_suite(event, "compile-only", []) is True


def app_host_product_consumers(workflow: dict) -> dict[str, dict]:
    """Jobs in ci-macos.yml that download compile admission's app-host product."""
    return {
        name: job
        for name, job in workflow["jobs"].items()
        if "needs.macos-compile-admission.outputs.artifact_id" in yaml.safe_dump(job, width=10**6)
    }


# On a run the picker put on an owned pool, a consumer it did not place there
# (every GUI job), and any re-run of failed jobs, takes the Blacksmith pool it
# named on the lane's Xcode, which is the Xcode the owned label names
# (pr_runner_pool.py). Each consumer tests its own owned_jobs key.
PRODUCT_RUNNER_KEYS = {
    "cli-product-tests": "' cli-product '",
}


def product_runner_output(key: str) -> str:
    # The consumer holds the mini's gui token (pr_runner_pool.gui_token_job()),
    # so it takes pr_gui_runner before the root label:
    # pr_runner_pool.gui_label() of the same owned pick, so the same Xcode.
    gui = "inputs.pr_gui_runner || "
    return ("${{ (github.run_attempt > 2 && (contains(fromJSON('[\"github-actions[bot]\",\"cmux-bot[bot]\"]'), github.triggering_actor) || github.event_name != 'pull_request') || !contains(inputs.pr_owned_jobs, " + key + ")) "
            "&& inputs.pr_retry_runner || " + gui + "needs.macos-compile-admission.outputs.runner }}")


PRODUCT_RUNNER_OUTPUT = product_runner_output(PRODUCT_RUNNER_KEYS["cli-product-tests"])
# Compile admission may take, on attempt 1, the labels pr_admission_runner
# carries (pr_runner_pool.py, warm affinity), a JSON array whose first label is
# always pr_root_runner; CMUX_PRODUCT_RUNNER restates it, the root label, which
# the consumers take. (#75170 deleted the admission-placement picker.)
WARM_ADMISSION = "github.run_attempt == 1 && inputs.pr_admission_runner && fromJSON(inputs.pr_admission_runner)"
WARM_ADMISSION_FIRST = WARM_ADMISSION + "[0]"


# An overflow run's compile alone may take a free 12vcpu slot the picker names
# (simple_pool_picker._borrow_large_for_admission); its consumers stay on
# pr_retry_runner, the same image and Xcode.
OVERFLOW_ADMISSION = ("(github.run_attempt == 1 && !contains(inputs.pr_owned_jobs, ' admission ') && "
                      "inputs.pr_admission_runner && fromJSON(inputs.pr_admission_runner) || inputs.pr_retry_runner)")
OVERFLOW_ADMISSION_FIRST = OVERFLOW_ADMISSION.replace("fromJSON(inputs.pr_admission_runner)",
                                                      "fromJSON(inputs.pr_admission_runner)[0]")
# The side lane's capability array (tests/test_ci_side_lane_capability_labels.py): runs-on reads the array,
# CMUX_PRODUCT_RUNNER its first label, the side pool label.
SIDE_LANE_LABELS = "fromJSON(vars.CI_SIDE_LANE_LABELS)"


def product_route(restated: str) -> str:
    """CMUX_PRODUCT_RUNNER read as the runs-on it restates: each array it indexes with [0], whole."""
    return (restated.replace(WARM_ADMISSION_FIRST, WARM_ADMISSION)
            .replace(OVERFLOW_ADMISSION_FIRST, OVERFLOW_ADMISSION)
            .replace(SIDE_LANE_LABELS + "[0]", SIDE_LANE_LABELS))


def admission_route(runs_on: str) -> str:
    """Compile admission's runs-on without its warm labels: the route its consumers restate."""
    return runs_on.replace(WARM_ADMISSION + " || ", "").replace(OVERFLOW_ADMISSION, "inputs.pr_retry_runner")
PRODUCT_XCODE_OUTPUT = "${{ needs.macos-compile-admission.outputs.xcode_app }}"


def product_consumer_route_violations(workflow: dict) -> list[str]:
    """Consumers of the admission product whose pool or Xcode can differ from it.

    A consumer must read the admission's `runner` / `xcode_app` outputs.
    """
    producer = workflow["jobs"]["macos-compile-admission"]
    violations = []
    restated = product_route(workflow_jobs.effective_env(workflow, producer).get("CMUX_PRODUCT_RUNNER") or "")
    if [restated] != workflow_jobs.runs_on_cells(producer):
        violations.append("macos-compile-admission: CMUX_PRODUCT_RUNNER does not restate runs-on")
    outputs = producer.get("outputs", {})
    if outputs.get("runner") != "${{ env.CMUX_PRODUCT_RUNNER }}":
        violations.append("macos-compile-admission: missing runner output")
    if outputs.get("xcode_app") != "${{ env.CMUX_CI_XCODE_APP }}":
        violations.append("macos-compile-admission: missing xcode_app output")
    for name, job in app_host_product_consumers(workflow).items():
        cells = workflow_jobs.runs_on_cells(job)
        runs_on = cells
        xcode = workflow_jobs.effective_env(workflow, job).get("CMUX_CI_XCODE_APP")
        if name in PRODUCT_RUNNER_KEYS and runs_on == [product_runner_output(PRODUCT_RUNNER_KEYS[name])] \
                and xcode == PRODUCT_XCODE_OUTPUT:
            continue
        violations.append(f"{name}: runs-on {runs_on}; CMUX_CI_XCODE_APP {xcode}")
    return violations


def test_app_host_product_consumers_run_on_the_producers_pool_and_xcode() -> None:
    # An app-host test bundle only loads under the Xcode that linked it: a
    # product compiled with Xcode 26.6 references Testing.framework symbols
    # that Xcode 26.3 does not ship, so a consumer on another pool dies in
    # dlopen ("Symbol not found ... Expected in: Xcode_26.3.app/.../Testing")
    # before running one test (run 35958884147, job 107508090815). Compile
    # admission is the single source of the pool and Xcode.
    workflow = read_workflow(MACOS_WORKFLOW)
    consumers = app_host_product_consumers(workflow)
    assert set(consumers) == {"cli-product-tests"}, sorted(consumers)
    assert product_consumer_route_violations(workflow) == []
    # The shell regressions read the outputs, so a route added to the admission moves
    # it without an edit here.
    cli = workflow["jobs"]["cli-product-tests"]
    cells = workflow_jobs.runs_on_cells(cli)
    assert cells is not None, "cli-product-tests: runs-on matrix does not resolve"
    assert cells == [PRODUCT_RUNNER_OUTPUT]
    assert workflow_jobs.effective_env(workflow, cli)["CMUX_CI_XCODE_APP"] == PRODUCT_XCODE_OUTPUT


def test_a_consumer_must_keep_the_admissions_xcode() -> None:
    # A consumer that stops reading the admission's xcode_app output could run under another Xcode than the one
    # that linked its product, and is reported. (This guarded late-placement's label until #75170 deleted that
    # picker; the consumer's own Xcode is what the guard holds now.)
    workflow = read_workflow(MACOS_WORKFLOW)
    assert product_consumer_route_violations(workflow) == []
    assert "late-placement" not in workflow["jobs"] and "admission-placement" not in workflow["jobs"]
    workflow["jobs"]["cli-product-tests"].setdefault("env", {})["CMUX_CI_XCODE_APP"] = "${{ inputs.pr_xcode_app }}"
    reported = {line.split(":", 1)[0] for line in product_consumer_route_violations(workflow)}
    assert {"cli-product-tests"} <= reported, reported


def test_product_consumer_guard_follows_a_new_admission_route() -> None:
    # Give the admission a new route, as sending merge groups to the
    # pull-request pool and Xcode would. Consumers that read the outputs stay
    # compliant; a consumer that restates the old expression is reported.
    workflow = read_workflow(MACOS_WORKFLOW)
    producer = workflow["jobs"]["macos-compile-admission"]
    pull_request = "github.event_name == 'pull_request'"
    new_route = "(github.event_name == 'pull_request' || github.event_name == 'merge_group')"
    # The jobs' own env (resolve on a plain load reads no workflow env), edited and written back.
    producer_env = workflow_jobs.resolve(producer).env
    for key in ("CMUX_PRODUCT_RUNNER", "CMUX_CI_XCODE_APP"):
        assert pull_request in producer_env[key], key
        producer_env[key] = producer_env[key].replace(pull_request, new_route, 1)
    producer["env"] = producer_env
    producer_route = product_route(producer_env["CMUX_PRODUCT_RUNNER"])
    producer["runs-on"] = producer_route
    assert product_consumer_route_violations(workflow) == []
    consumer = workflow["jobs"]["cli-product-tests"]
    consumer["runs-on"] = admission_route(producer_route)
    consumer_env = workflow_jobs.resolve(consumer).env
    consumer_env["CMUX_CI_XCODE_APP"] = producer_env["CMUX_CI_XCODE_APP"]
    consumer["env"] = consumer_env
    violations = product_consumer_route_violations(workflow)
    assert [line.split(":", 1)[0] for line in violations] == ["cli-product-tests"], violations


def test_suite_labels_are_read_from_the_run_event_snapshot() -> None:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
    from choose_ci_suite import labels_from_event

    with tempfile.TemporaryDirectory() as tmp:
        event_path = Path(tmp) / "event.json"
        event_path.write_text(
            json.dumps(
                {
                    "pull_request": {
                        "labels": [
                            {"name": "bug"},
                            {"name": "full-ci"},
                        ]
                    }
                }
            ),
            encoding="utf-8",
        )
        assert labels_from_event(event_path) == ["bug", "full-ci"]

        event_path.write_text(
            json.dumps({"pull_request": {"labels": []}}),
            encoding="utf-8",
        )
        assert labels_from_event(event_path) == []

        event_path.write_text("{}", encoding="utf-8")
        assert labels_from_event(event_path) is None


def test_full_ci_label_changes_start_a_fresh_run_instead_of_mutating_a_rerun() -> None:
    workflow = CI_WORKFLOW.read_text(encoding="utf-8")
    assert re.search(r"(?m)^  pull_request:\n(?:    #.*\n)*    types: \[opened, synchronize, reopened, labeled, ready_for_review\]$", workflow)

    suite = workflow_step_block("changes", "Choose the macOS suite for this run")
    assert "gh api" not in suite
    assert "github.event.pull_request.number" not in suite
    assert '--event-path "$GITHUB_EVENT_PATH"' in suite


def test_ci_holds_no_actions_write() -> None:
    # ci.yml holds no actions: write at all: a pull_request run takes it from
    # the pull request.
    jobs = _ci_jobs()
    writers = sorted(key for key, job in jobs.items() if (job.get("permissions") or {}).get("actions") == "write")
    assert writers == [], writers
    assert (read_workflow(CI_WORKFLOW).get("permissions") or {}).get("actions") != "write"


def test_compile_admission_retry_executes_safely() -> None:
    """Execute the admission shell with deterministic compiler and worker fixtures."""
    jobs = read_workflow(MACOS_WORKFLOW)["jobs"]
    script = next(step["run"] for step in jobs["macos-compile-admission"]["steps"]
                  if step.get("name") == "Compile app-host test product")
    for scenario, expected_status, expected_calls, expected_env in (
        ("stale-log", 65, ["canonical-build"], ["0/0"]),
        ("busy-worker", 65, ["canonical-build"], ["0/0"]),
        ("pgrep-error", 65, ["canonical-build"], ["0/0"]),
        ("recover", 0, ["canonical-build", "clear", "canonical-resolve", "canonical-build"], ["0/0", "0/0", "0/0"]),
        ("module-dependency", 0, ["canonical-build", "clear", "canonical-resolve", "canonical-build"], ["0/0", "0/0", "1/1"]),
    ):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / "scripts/ci").mkdir(parents=True)
            (root / "bin").mkdir()
            fixtures = {
                "scripts/ci/compile-app-host-test-product.sh": r'''#!/bin/bash
printf '%s\n' "$1" >> "$CALLS"
printf '%s/%s\n' "${CMUX_CI_DISABLE_EXPLICIT_MODULES:-0}" "${CMUX_CI_DISABLE_COMPILATION_CACHE:-0}" >> "$ENV_CALLS"
if [ "$1" = canonical-resolve ]; then exit 0; fi
if [ -e "$RUNNER_TEMP/attempt" ]; then exit 0; fi
touch "$RUNNER_TEMP/attempt"
if [ "$SCENARIO" = stale-log ]; then
  echo 'real compiler error' >> "$5"
else
  if [ "$SCENARIO" = module-dependency ]; then
    echo 'error: unable to resolve module dependency: CmuxControlSocketAtomicsC' >> "$5"
  else
    echo 'unable to open dependencies file' >> "$5"
  fi
fi
exit 65
''',
                "scripts/ci/clear-dirs.sh": '#!/bin/bash\necho clear >> "$CALLS"\n',
                "bin/pgrep": '#!/bin/bash\nif [ "$SCENARIO" = busy-worker ]; then echo 123; exit 0; fi\nif [ "$SCENARIO" = pgrep-error ]; then exit 2; fi\nexit 1\n',
                "bin/ps": '#!/bin/bash\nif [ "$SCENARIO" = busy-worker ]; then echo "xcodebuild $CMUX_COMPILE_ADMISSION_DERIVED_DATA"; else command ps "$@"; fi\n',
                "bin/sleep": '#!/bin/bash\nexit 0\n',
            }
            for relative, content in fixtures.items():
                fixture = root / relative
                fixture.write_text(content)
                fixture.chmod(0o755)
            (root / "cmux-compile-admission.txt").write_text("unable to open dependencies file\n")
            # The step sources the fleet-cache retry and the CAS classifier; no fleet socket here, so local cache.
            for relative in ("scripts/ci/lib/fleet-cache-fallback.sh", "scripts/ci/fleet-compilation-cache.sh",
                             "scripts/cmux-next/lib/compilation-cache.sh"):
                (root / relative).parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(ROOT / relative, root / relative)
            env = dict(os.environ, PATH=f"{root / 'bin'}:{os.environ['PATH']}",
                       CMUX_FLEET_CAS_SOCKET=str(root / "absent.sock"),
                       RUNNER_TEMP=str(root), GITHUB_OUTPUT=str(root / "outputs"),
                       CMUX_COMPILE_ADMISSION_DERIVED_DATA=str(root / "dd"),
                       CMUX_COMPILE_ADMISSION_CAS=str(root / "cas"),
                       CALLS=str(root / "calls"), ENV_CALLS=str(root / "env-calls"),
                       CMUX_CI_COMPILE_WORKER_WAIT_SECONDS="0", SCENARIO=scenario)
            result = subprocess.run(["bash", "-e", "-c", script], cwd=root, env=env,
                                    capture_output=True, text=True, timeout=15)
            calls = (root / "calls").read_text().splitlines()
            env_calls = (root / "env-calls").read_text().splitlines()
            assert (result.returncode, calls, env_calls) == (expected_status, expected_calls, expected_env), (
                scenario, result.returncode, calls, env_calls, result.stderr)


def test_macos_compile_admission_builds_the_product_once() -> None:
    workflow = MACOS_WORKFLOW.read_text(encoding="utf-8")
    caller = workflow_job_block("macos")
    admission = workflow_job_block("macos-compile-admission", MACOS_WORKFLOW)

    assert "name: macOS compile admission" in admission
    assert "      - changes" in caller
    assert "      - static-preflight" in caller
    assert "      - linux-preflight" not in caller
    assert "inputs.macos == 'true'" in admission
    # The compile lives in one script so the nightly cache seeder runs the same
    # invocation; see tests/test_ci_test_compilation_cache_seed.sh.
    assert "scripts/ci/compile-app-host-test-product.sh canonical-build" in admission
    assert 'grep -Eq "unable to open dependencies file|CAS error: No such file or directory|cannot open file .*No such file or directory|unable to write file .*No such file or directory|[Uu]nable to resolve module dependency"' in admission
    assert 'scripts/ci/clear-dirs.sh "$CMUX_COMPILE_ADMISSION_DERIVED_DATA" "$CMUX_COMPILE_ADMISSION_CAS"' in admission
    assert 'export CMUX_CI_DISABLE_EXPLICIT_MODULES=1' in admission
    assert 'export CMUX_CI_DISABLE_COMPILATION_CACHE=1' in admission
    assert 'compile admission exited $status without a compiler diagnostic' in admission
    assert "find \"$CMUX_COMPILE_ADMISSION_DERIVED_DATA\" -type f -name '*-build.log'" in admission
    assert "retrying compile from a clean tree" in admission
    assert 'tee -a "$compile_log"' not in admission
    assert "if compile_once; then" in admission
    assert 'compile_workers_running()' in admission
    assert 'for compiler in xcodebuild swift-frontend swiftc clang ld' in admission
    assert 'for compiler in xcodebuild swift-frontend swiftc clang ld' in admission
    assert "scripts/ci/compile-app-host-test-product.sh canonical-resolve" in admission
    compile_script = (ROOT / "scripts/ci/compile-app-host-test-product.sh").read_text(encoding="utf-8")
    assert 'product_input_identity.py" actions' in compile_script
    assert "SWIFT_ENABLE_EXPLICIT_MODULES=NO" in compile_script
    assert "COMPILATION_CACHE_ENABLE_CACHING=NO" in compile_script
    import product_input_identity as identity

    # The scheme list moved into PRODUCT_PROFILES so the build and the product
    # identity cannot drift; assert the real invariant rather than the literal
    # loop. A partial build under a full product's key is the failure this
    # guards against.
    assert 'product_input_identity.py" schemes' in compile_script
    assert '"${actions[$index]}"' in compile_script
    assert identity.PRODUCT_PROFILES["app-host"] == ("cmux",)
    # The app scheme has no test targets, which build-for-testing refuses.
    assert identity.scheme_action("cmux") == "build"
    # Every profile must be distinguishable in the identity, or one profile's
    # product answers another profile's cache lookup.
    seen = {
        name: identity.identity_from_tree_lines([], workflow, profile=name)
        for name in identity.PRODUCT_PROFILES
    }
    assert len({json.dumps(v, sort_keys=True) for v in seen.values()}) == len(seen)
    assert "actions/cache@27d5ce7" in admission or "uses: ./.github/actions/cache-restore" in admission
    assert "steps.upload-products.outputs.artifact-id" in admission
    assert "steps.upload-products.outputs.artifact-digest" in admission
    assert "product_contract: ${{ steps.product-key.outputs.key }}" in admission
    assert "node_product_cache.py seed" in admission
    assert "app_host_test_products.py stamp" in admission


def test_static_preflight_rejects_stale_generated_output_before_native_work() -> None:
    steps = read_workflow(CI_WORKFLOW)["jobs"]["static-preflight"]["steps"]
    # The line step routes (it writes GITHUB_OUTPUT); the validators are the rest.
    scripts = [step["run"] for step in steps if "run" in step and step.get("id") != "line"]
    with tempfile.TemporaryDirectory(prefix="cmux-generated-preflight-") as tmp:
        repo = Path(tmp)
        # Run the actual CI wrapper while isolating the launch policy checker from
        # unrelated validators. Read its declared recipe without importing it.
        import ast
        recipe_tree = ast.parse((ROOT / "scripts/verify-local.py").read_text())
        checks = next(ast.literal_eval(node.value) for node in recipe_tree.body
                      if isinstance(node, ast.Assign)
                      and any(isinstance(target, ast.Name) and target.id == "CHECKS"
                              for target in node.targets))
        for _name, category, _description, argv in checks:
            target = repo / argv[1]
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text("#!/usr/bin/env bash\nexit 0\n" if target.suffix == ".sh"
                              else 'print("Ran 1 test in 0.001s\\nOK")\n' if category == "tests"
                              else "pass\n")
            target.chmod(0o755)
        # Other static-preflight steps run their own validators; stub them too.
        for path in sorted(set(re.findall(r"scripts/[\w./-]+\.(?:py|sh)", "\n".join(scripts)))):
            target = repo / path
            if not target.exists():
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text("#!/usr/bin/env bash\nexit 0\n" if target.suffix == ".sh" else "pass\n")
                target.chmod(0o755)
        for name in ("verify-local.py", "verification_receipt.py"):
            shutil.copy2(ROOT / "scripts" / name, repo / "scripts" / name)
        generator = repo / "scripts/generate-claude-launch-environment-policy.py"
        shutil.copy2(ROOT / "scripts/generate-claude-launch-environment-policy.py", generator)
        manifest = repo / "scripts/claude-launch-environment-policy.json"
        manifest.write_text('{"inheritedSessionIdentityKeys": ["A"], "inheritedTrustBypassKeys": ["B"]}\n')
        (repo / "agent-chat/adapters").mkdir(parents=True)
        subprocess.run([sys.executable, str(generator), "--write"], cwd=repo, check=True)
        subprocess.run(["git", "init", "-q", str(repo)], check=True)
        subprocess.run(["git", "add", "."], cwd=repo, check=True)
        subprocess.run(["git", "-c", "user.name=fixture", "-c",
                        "user.email=fixture@example.invalid", "commit", "-qm", "fixture"],
                       cwd=repo, check=True)
        def run_gate():
            return subprocess.run(["bash", "-e", "-c", "\n".join(scripts)], cwd=repo,
                                  capture_output=True, text=True, env={**os.environ, "CI": "true"})
        result = run_gate()
        assert result.returncode == 0, result.stdout + result.stderr
        manifest.write_text('{"inheritedSessionIdentityKeys": ["A", "C"], "inheritedTrustBypassKeys": ["B"]}\n')
        stale = run_gate()
        assert stale.returncode != 0, "stale generated output reached native admission"
        assert "stale generated Claude launch policy" in stale.stdout + stale.stderr
        subprocess.run([sys.executable, str(generator), "--write"], cwd=repo, check=True)
        result = run_gate()
        assert result.returncode == 0, result.stdout + result.stderr


def test_guard_workflow_call_preserves_routes_and_starts_beside_static_checks() -> None:
    block = workflow_job_block("guards")

    # Guards are the last job macos-admission-gate waits for. Starting them
    # beside Fast static checks, not after, lets it decide ~25 s sooner; the
    # gate and `macos` both still require static-preflight, so macOS never
    # starts on a diff those checks reject.
    assert "    needs: [changes]" in block
    assert "static-preflight" in workflow_job_block("macos-admission-gate")
    assert "    uses: ./.github/workflows/ci-guards.yml" in block
    for route in GUARD_ROUTE_JOBS:
        assert f"      {route}: ${{{{ needs.changes.outputs.{route} }}}}" in block
        assert f"needs.changes.outputs.{route} != 'false'" in block
    assert (
        "      linux_guard_test_groups: "
        "${{ needs.changes.outputs.linux_guard_test_groups }}"
    ) in block


def test_linux_aggregate_preserves_all_routed_results() -> None:
    block = workflow_job_block("linux-preflight")

    assert "name: linux-preflight" in block
    assert "      - changes" in block
    assert "      - static-preflight" in block
    assert "      - guards" in block
    for guard_job in GUARD_JOBS:
        assert f"      - {guard_job}" not in block
    assert "      - ghosttykit-release-check" in block
    assert "      - web" in block
    for web_job in WEB_JOBS:
        assert f"      - {web_job}" not in block
    assert "!cancelled()" in block
    assert 'guard_routes = (' in block
    assert 'bad[f"guards.{route}"]' in block
    assert 'bad["guards"] = f"{guard_result} (one or more guard routes=true)"' in block
    assert 'web_routes = ("web", "agent_session_web")' in block
    assert 'bad[f"web.{route}"]' in block
    assert 'bad["web"] = f"{web_result} (one or more web routes=true)"' in block
    assert 'allowed_routed = {' in block
    assert 'routed_outputs = {' in block
    assert 'bad[name] = f"{result} (route {route}=true)"' in block


def test_linux_preflight_skips_ghosttykit_only_dispatch() -> None:
    preflight_condition = workflow_jobs.jobs(CI_WORKFLOW)["linux-preflight"]["if"]
    assert (
        "&& !(github.event_name == 'workflow_dispatch' && inputs.ghosttykit_only == true) }}"
        in preflight_condition
    )


def test_linux_preflight_requires_guard_aggregate_when_any_guard_is_routed() -> None:
    assert run_linux_preflight(linux_preflight_needs()).returncode == 0

    for outcome in ("failure", "cancelled", "skipped"):
        result = run_linux_preflight(linux_preflight_needs(results={"guards": outcome}))

        assert result.returncode != 0, outcome
        assert f"guards: {outcome} (one or more guard routes=true)" in result.stderr


def test_linux_preflight_allows_skipped_guard_call_when_all_guard_routes_are_false() -> None:
    result = run_linux_preflight(
        linux_preflight_needs(
            outputs=dict.fromkeys(GUARD_ROUTE_JOBS, "false"),
            results={"guards": "skipped"},
        )
    )

    assert result.returncode == 0, result.stderr


def test_history_guard_uses_shallow_synthetic_merge_parent() -> None:
    block = workflow_job_block("workflow-guard-history", GUARD_WORKFLOW)
    assert "fetch-depth: 2" in block
    assert "fetch-depth: 0" not in block
    assert "github.event_name == 'workflow_dispatch'" in block
    assert "Bind package policy to synthetic merge base" in block
    assert "github.event_name == 'pull_request'" in block
    assert "merge_group" not in block
    for guard_job in GUARD_JOBS:
        assert "fetch-depth: 0" not in workflow_job_block(guard_job, GUARD_WORKFLOW)

    script = workflow_job_step_script(
        "workflow-guard-history",
        "Bind package policy to synthetic merge base",
        GUARD_WORKFLOW,
    )
    with tempfile.TemporaryDirectory() as directory:
        repo = Path(directory)
        subprocess.run(["git", "init", "-q", "-b", "main"], cwd=repo, check=True)
        subprocess.run(["git", "config", "user.email", "ci@example.test"], cwd=repo, check=True)
        subprocess.run(["git", "config", "user.name", "CI Test"], cwd=repo, check=True)
        (repo / "base.txt").write_text("base\n", encoding="utf-8")
        subprocess.run(["git", "add", "."], cwd=repo, check=True)
        subprocess.run(["git", "commit", "-qm", "base"], cwd=repo, check=True)
        subprocess.run(["git", "branch", "feature"], cwd=repo, check=True)

        (repo / "main.txt").write_text("main\n", encoding="utf-8")
        subprocess.run(["git", "add", "."], cwd=repo, check=True)
        subprocess.run(["git", "commit", "-qm", "main moves"], cwd=repo, check=True)
        expected_base = subprocess.check_output(
            ["git", "rev-parse", "HEAD"], cwd=repo, text=True
        ).strip()

        subprocess.run(["git", "checkout", "-q", "feature"], cwd=repo, check=True)
        (repo / "feature.txt").write_text("feature\n", encoding="utf-8")
        subprocess.run(["git", "add", "."], cwd=repo, check=True)
        subprocess.run(["git", "commit", "-qm", "feature"], cwd=repo, check=True)
        subprocess.run(["git", "checkout", "-q", "main"], cwd=repo, check=True)
        subprocess.run(
            ["git", "merge", "-q", "--no-ff", "feature", "-m", "synthetic merge"],
            cwd=repo,
            check=True,
        )
        merge_sha = subprocess.check_output(
            ["git", "rev-parse", "HEAD"], cwd=repo, text=True
        ).strip()
        output = repo / "github-env.txt"
        result = subprocess.run(
            ["bash", "-c", script],
            cwd=repo,
            env={
                **os.environ,
                "CHECKED_OUT_SHA": merge_sha,
                "GITHUB_ENV": str(output),
            },
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        assert result.returncode == 0, result.stdout + result.stderr
        assert output.read_text(encoding="utf-8").splitlines() == [
            f"PACKAGE_RESOLVED_POLICY_BASE_REF={expected_base}"
        ]


def test_history_guard_dispatch_fetches_only_main_and_head_history() -> None:
    script = workflow_job_step_script(
        "workflow-guard-history",
        "Fetch main history for a manual dispatch",
        GUARD_WORKFLOW,
    )
    with tempfile.TemporaryDirectory() as directory:
        origin = Path(directory) / "origin"
        origin.mkdir()

        def git(*args: str, cwd: Path = origin) -> str:
            return subprocess.check_output(["git", *args], cwd=cwd, text=True).strip()

        git("init", "-q", "-b", "main")
        git("config", "user.email", "ci@example.test")
        git("config", "user.name", "CI Test")
        for index in range(4):
            (origin / "main.txt").write_text(f"{index}\n", encoding="utf-8")
            git("add", ".")
            git("commit", "-qm", f"main {index}")
        expected_base = git("rev-parse", "HEAD")
        git("checkout", "-q", "-b", "feature")
        for index in range(4):
            (origin / "feature.txt").write_text(f"{index}\n", encoding="utf-8")
            git("add", ".")
            git("commit", "-qm", f"feature {index}")
        head = git("rev-parse", "HEAD")
        git("checkout", "-q", "main")
        (origin / "main.txt").write_text("moved\n", encoding="utf-8")
        git("commit", "-qam", "main moves on")
        git("branch", "unrelated-branch")

        clone = Path(directory) / "clone"
        subprocess.run(
            ["git", "clone", "-q", "--depth", "2", "--no-tags", "--branch", "feature",
             origin.as_uri(), str(clone)],
            check=True,
        )
        result = subprocess.run(
            ["bash", "-c", script],
            cwd=clone,
            env={**os.environ, "CHECKED_OUT_SHA": head},
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        assert result.returncode == 0, result.stdout + result.stderr
        assert result.stdout.strip() == expected_base
        assert git("rev-parse", "--is-shallow-repository", cwd=clone) == "false"
        assert git("for-each-ref", "--format=%(refname)", "refs/remotes/origin/unrelated-branch",
                   cwd=clone) == ""


def test_web_workflow_call_preserves_routes_and_starts_beside_static_checks() -> None:
    block = workflow_job_block("web")
    assert "needs.changes.outputs.macos != 'false'" not in block

    # On web pull requests, web finishes after the guards; see the guards test.
    assert "    needs: [changes]" in block
    assert "    uses: ./.github/workflows/ci-web.yml" in block
    for route in ("web", "macos", "agent_session_web"):
        assert f"      {route}: ${{{{ needs.changes.outputs.{route} }}}}" in block
    for route in ("web", "agent_session_web"):
        assert f"needs.changes.outputs.{route} != 'false'" in block


def test_web_workflow_parallelizes_typecheck_tests_and_browser_checks() -> None:
    typecheck = workflow_job_block("web-typecheck", WEB_WORKFLOW)
    production = workflow_job_block("web-production-build", WEB_WORKFLOW)
    tests = workflow_job_block("web-tests", WEB_WORKFLOW)
    instant = workflow_job_block("web-instant-navigation", WEB_WORKFLOW)

    assert "bun run typecheck" in typecheck
    assert "bun run test" not in typecheck
    assert "playwright" not in typecheck
    assert "bun run vercel-build" in production

    # #66350: every event runs all four shards; a post-merge probe of one red shard (inputs.only web-tests-N) runs it alone.
    assert """|| '["1/4","2/4","3/4","4/4"]') }}""" in tests
    for n in range(1, 5):
        assert f"""inputs.only == 'web-tests-{n}' && '["{n}/4"]'""" in tests, n
    assert './scripts/run-tests.sh --shard "${{ matrix.shard }}"' in tests

    assert "actions/cache@27d5ce7f107fe9357f9df03efb73ab90386fccae" in instant
    assert "ensure-system-chrome.sh" in instant
    assert "CMUX_INSTANT_SKIP_TYPECHECK" in instant


def test_web_subarea_router_keeps_expensive_lanes_narrow() -> None:
    cases = (
        (["web/messages/fr.json"], (False, False, True, True, False, True, True)),
        (["web/app/[locale]/page.tsx"], (False, False, True, True, False, True, True)),
        (["web/services/vms/workflows.ts"], (True, False, False, True, False, True, True)),
        (["web/app/api/account/route.ts"], (True, False, True, True, False, True, True)),
        (["webviews/src/App.tsx"], (False, False, False, False, True, False, False)),
        (["webviews/src/diff/App.tsx"], (False, True, False, False, True, False, False)),
        (["Native/DiffSidecar/src/server.rs"], (False, True, False, False, False, False, False)),
        (["Resources/markdown-viewer/webviews-app/main.mjs"], (False, False, False, False, True, False, False)),
        (["config/vite-plus/check.ts"], (False, False, False, False, True, False, False)),
        (["Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane/index.html"], (False, False, False, False, True, False, False)),
        ([".gitattributes"], (False, False, False, False, True, False, False)),
        (["web/public/logo.png"], (False, False, False, True, False, False, True)),
        (["web/tests/account-route.test.ts"], (False, False, False, False, False, True, True)),
        (["web/tests/notifications-push-route.test.ts"], (True, False, False, False, False, True, True)),
        (["web/e2e/instant/locale-navigation.instant.ts"], (False, False, True, False, False, True, False)),
        (["web/playwright.instant.config.ts"], (False, False, True, False, False, True, True)),
        (["scripts/ci/web_validation.py"], (False, False, False, False, False, False, False)),
        ([".github/workflows/ci-web.yml"], (True, True, True, True, True, True, True)),
        (["scripts/ci/web_subareas.py"], (True, True, True, True, True, True, True)),
        # The webviews test runner is what react-apps-check runs, so a change to it runs that check.
        (["scripts/ci/run-webviews-tests.sh"], (False, False, False, False, True, False, False)),
    )
    assert module.is_web_change("scripts/ci/run-webviews-tests.sh")
    for paths, expected in cases:
        actual = web_subareas.classify_paths(paths)
        assert (
            actual.db,
            actual.diff_sidecar,
            actual.instant,
            actual.production_build,
            actual.react_apps,
            actual.typecheck,
            actual.unit_tests,
        ) == expected, (paths, actual)


def test_agent_pane_real_daemon_lane_is_narrower_than_react_apps() -> None:
    for path in (
        "webviews/test/agent-pane-picks-hold.test.ts",
        "webviews/test/agent-pane-new-chat-settles.test.ts",
        "webviews/test/support/realAcpmux.ts",
        "webviews/test/support/warmDevServer.ts",
        "webviews/test/support/fixture.test.ts",
        "webviews/test/preload.ts",
        "webviews/vite.config.acpmux-pane.mjs",
        "webviews/src/ui/NoticeDeck.tsx",
        "webviews/src/agent-session/acpmux/Composer.tsx",
        "cmux-tui/crates/acpmux/src/lib.rs",
        "cmux-tui/crates/acpmux-book/src/lib.rs",
        "cmux-tui/Cargo.lock",
    ):
        areas = web_subareas.classify_paths([path], ROOT)
        assert areas.react_apps is (path.startswith("webviews/"))
        assert areas.agent_pane is True, path

    for path in ("webviews/test/diff.test.ts", "webviews/test/agent-activity.test.tsx"):
        areas = web_subareas.classify_paths([path], ROOT)
        assert areas.react_apps is True, path
        assert areas.agent_pane is False, path


def test_agent_pane_scope_keeps_shared_inputs_and_mixed_changes() -> None:
    for path in web_subareas.ALL_SUBAREA_INPUTS:
        assert web_subareas.classify_paths([path], ROOT).agent_pane, path
    for paths in (
        ["webviews/test/diff.test.ts", "webviews/test/support/warmDevServer.ts"],
        ["webviews/test/diff.test.ts", "webviews/src/ui/NoticeDeck.tsx"],
        ["webviews/src/ui/NoticeDeck.tsx", "webviews/test/diff.test.ts"],
    ):
        assert web_subareas.classify_paths(paths, ROOT).agent_pane, paths


def test_docs_reference_inputs_run_web_unit_tests() -> None:
    # web/tests/next-docs.test.ts reads these outside web/; a change to them that
    # skipped Web tests left the generated palette reference stale on base (#38631).
    for path in ("plans/cmux-next/action-surfaces.json", "schemas/settings/settings-schema.json"):
        assert web_subareas.classify_paths([path]).unit_tests, path
        assert module.is_web_change(path), path

def test_web_status_allows_unselected_subarea_jobs_to_skip() -> None:
    result = run_web_status(
        results={
            "web-typecheck": "skipped",
            "webviews-typecheck": "skipped",
            "web-production-build": "skipped",
            "web-tests": "skipped",
            "web-instant-navigation": "skipped",
            "react-apps-check": "skipped",
            "agent-pane-real-acpmux": "skipped",
            "diff-sidecar-check": "skipped",
            "web-db-migrations": "skipped",
        },
        subareas={
            "db": "false",
            "diff_sidecar": "false",
            "instant": "false",
            "production_build": "false",
            "react_apps": "false",
            "agent_pane": "false",
            "typecheck": "false",
            "unit_tests": "false",
        },
    )
    assert result.returncode == 0, result.stderr


def test_web_status_rejects_selected_skip_failure_or_cancellation() -> None:
    for web_job in WEB_JOBS:
        for outcome in ("skipped", "failure", "cancelled"):
            result = run_web_status(results={web_job: outcome})
            assert result.returncode != 0, (web_job, outcome)


def test_web_status_allows_the_typecheck_skip_only_on_a_feat_cmux_next_pull_request() -> None:
    # A feat-cmux-next pull request runs web-typecheck as the ci/steps.toml step (pr-pipeline.yml): the job skips.
    result = run_web_status(results={"web-typecheck": "skipped"}, event="pull_request", base_ref="feat-cmux-next")
    assert result.returncode == 0, result.stderr
    for event, base_ref in (("pull_request", "main"), ("push", ""), ("workflow_dispatch", "")):
        result = run_web_status(results={"web-typecheck": "skipped"}, event=event, base_ref=base_ref)
        assert result.returncode != 0, (event, base_ref)
    for outcome in ("failure", "cancelled"):
        result = run_web_status(results={"web-typecheck": outcome}, event="pull_request", base_ref="feat-cmux-next")
        assert result.returncode != 0, outcome
    # A routed job that did not move (web-db-migrations needs its postgres service): its skip is still a red there.
    result = run_web_status(results={"web-db-migrations": "skipped"}, event="pull_request", base_ref="feat-cmux-next")
    assert result.returncode != 0
    block = workflow_job_block("web-typecheck", WEB_WORKFLOW)
    assert "&& (github.event_name != 'pull_request' || github.base_ref != 'feat-cmux-next') }}" in block


def test_web_status_allows_the_land_tier_skips_only_on_a_cheap_head() -> None:
    # A feat-cmux-next head not handed to land (#54886, WEB_LAND_TIER false) skips webviews-typecheck; react-apps-check
    # still runs and passes the skipped shards. Leo, 2026-11-23: "de facto, im asking for 99% fewer minutes of ci time, period."
    result = run_web_status(results={"webviews-typecheck": "skipped"}, event="pull_request", base_ref="feat-cmux-next",
                            land_tier="false")
    assert result.returncode == 0, result.stderr
    for land_tier in ("true", None, ""):
        result = run_web_status(results={"webviews-typecheck": "skipped"}, event="pull_request",
                                base_ref="feat-cmux-next", land_tier=land_tier)
        assert result.returncode != 0, land_tier
    for outcome in ("failure", "cancelled"):
        result = run_web_status(results={"webviews-typecheck": outcome}, event="pull_request",
                                base_ref="feat-cmux-next", land_tier="false")
        assert result.returncode != 0, outcome
    block = workflow_job_block("react-apps-check", WEB_WORKFLOW)
    assert 'required = required and os.environ.get("WEB_LAND_TIER") != "false"' in block


def test_web_status_allows_the_web_tests_and_production_build_skips_only_on_a_feat_cmux_next_pull_request() -> None:
    # A feat-cmux-next pull request runs them as the ci/steps.toml steps web-tests-1..4 and web-production-build
    # (pr-pipeline.yml): the jobs skip. The docs-only fallback skips them too: pr-router still routes its paths.
    for job in ("web-tests", "web-production-build"):
        for workflow in ("CI", "docs-only fallback"):
            result = run_web_status(results={job: "skipped"}, event="pull_request", base_ref="feat-cmux-next",
                                    workflow=workflow)
            assert result.returncode == 0, (job, workflow, result.stderr)
        for event, base_ref in (("pull_request", "main"), ("push", ""), ("workflow_dispatch", "")):
            result = run_web_status(results={job: "skipped"}, event=event, base_ref=base_ref)
            assert result.returncode != 0, (job, event, base_ref)
        for outcome in ("failure", "cancelled"):
            result = run_web_status(results={job: outcome}, event="pull_request", base_ref="feat-cmux-next")
            assert result.returncode != 0, (job, outcome)
        block = workflow_job_block(job, WEB_WORKFLOW)
        assert "&& (github.event_name != 'pull_request' || github.base_ref != 'feat-cmux-next') }}" in block


def test_web_status_allows_the_diff_sidecar_skip_only_on_a_feat_cmux_next_pull_request() -> None:
    result = run_web_status(results={"diff-sidecar-check": "skipped"}, event="pull_request", base_ref="feat-cmux-next")
    assert result.returncode == 0, result.stderr
    for event, base_ref in (("pull_request", "main"), ("push", ""), ("workflow_dispatch", "")):
        result = run_web_status(results={"diff-sidecar-check": "skipped"}, event=event, base_ref=base_ref)
        assert result.returncode != 0, (event, base_ref)
    result = run_web_status(results={"diff-sidecar-check": "skipped"}, event="pull_request",
                            base_ref="feat-cmux-next", workflow="docs-only fallback")
    assert result.returncode != 0
    block = workflow_job_block("diff-sidecar-check", WEB_WORKFLOW)
    assert ("&& (github.event_name != 'pull_request' || github.base_ref != 'feat-cmux-next' || "
            "github.workflow == 'docs-only fallback') }}") in block


def test_the_web_typecheck_step_keeps_the_jobs_commands() -> None:
    # The step a feat-cmux-next pull request runs instead (ci/steps.toml) keeps the job's install, catalog check,
    # retry and fixit-compile wrappers and its retry of a native tsgo abort.
    import tomllib

    step = tomllib.loads((ROOT / "ci/steps.toml").read_text())["step"]["web-typecheck"]["run"]
    script = workflow_job_step_script("web-typecheck", "Typecheck", WEB_WORKFLOW)
    for line in ("bun install --frozen-lockfile", "bun tools/generate-managed-iroh-relay-catalog.ts --check",
                 "python3 -I ../scripts/ci/oops/retry.py --job web-typecheck -- \\",
                 "python3 -I ../scripts/ci/oops/fixit_compile.py run --kind tsc -- bun run typecheck 2>&1 | tee \"$log\"",
                 "grep -Fq 'Aborted (core dumped)' \"$log\""):
        assert line in step, line
    for line in ("python3 -I ../scripts/ci/oops/fixit_compile.py run --kind tsc -- bun run typecheck",
                 "grep -Fq 'Aborted (core dumped)' \"$log\""):
        assert line in script, line


def test_web_status_checks_react_when_real_daemon_tests_are_unselected() -> None:
    # An unrelated standalone test still needs React validation even though it
    # does not need another acpmux build. The summary must distinguish the two.
    subareas = {name: "true" for name in (
        "db", "diff_sidecar", "instant", "production_build", "react_apps",
        "typecheck", "unit_tests",
    )}
    subareas["agent_pane"] = "false"
    for react_result, expected in (("success", 0), ("skipped", 3), ("failure", 1)):
        result = run_web_status(
            results={"agent-pane-real-acpmux": "skipped", "react-apps-check": react_result},
            subareas=subareas,
        )
        assert result.returncode == expected, (react_result, result.stdout, result.stderr)


def test_web_status_rejects_a_scope_that_succeeded_with_no_subareas() -> None:
    # cmux#40171 review: web=true, the scope green with outputs={} and every child skipped must stay a red, as on base.
    result = run_web_status(
        inputs={"web": "true", "macos": "false", "agent_session_web": "false"},
        results={job: "skipped" for job in WEB_JOBS if job != "web-subarea-scope"},
        subareas={},
    )
    assert result.returncode == 1, (result.returncode, result.stdout, result.stderr)
    assert "summary red: Web status:" in result.stdout, result.stdout


def test_web_status_with_partial_subarea_outputs_still_names_its_failed_child() -> None:
    # cmux#40171 review (fe389ab5): partial scope outputs ({"db": "true"}), the scope abandoned and web-tests failed
    # raised KeyError on subareas["typecheck"], so no summary red: line and no failed child came out.
    result = run_web_status(
        inputs={"web": "true", "macos": "false", "agent_session_web": "false"},
        results={**{job: "skipped" for job in WEB_JOBS}, "web-subarea-scope": "abandoned", "web-tests": "failure"},
        subareas={"db": "true"},
    )
    assert result.returncode == 1, (result.returncode, result.stdout, result.stderr)
    assert "summary red: Web status:" in result.stdout and "web-tests: failure" in result.stdout, result.stdout
    assert "Traceback" not in result.stderr, result.stderr


def test_web_status_allows_unrouted_skips() -> None:
    result = run_web_status(
        inputs={"web": "false", "macos": "false", "agent_session_web": "false"},
        results=dict.fromkeys(WEB_JOBS, "skipped"),
    )
    assert result.returncode == 0, result.stderr


def test_linux_preflight_fails_when_routed_web_workflow_skips() -> None:
    result = run_linux_preflight(linux_preflight_needs(results={"web": "skipped"}))

    assert result.returncode != 0
    assert "web: skipped (one or more web routes=true)" in result.stderr


def test_linux_preflight_allows_unrouted_web_workflow_skip() -> None:
    result = run_linux_preflight(
        linux_preflight_needs(
            outputs={"web": "false", "macos": "false", "agent_session_web": "false"},
            results={"web": "skipped"},
        )
    )

    assert result.returncode == 0, result.stderr
    assert "web: skipped" in result.stdout


def test_macos_status_rejects_required_skip_failure_or_cancellation() -> None:
    for job in MACOS_JOBS:
        for outcome in ("skipped", "failure", "cancelled"):
            result = run_macos_status(results={job: outcome})
            assert result.returncode != 0, (job, outcome)


def test_macos_status_allows_unrouted_skips() -> None:
    result = run_macos_status(
        inputs={
            "macos": "false",
            "full_suite": "false",
            "compile_admitted": "false",
            "release_build": "false",
            "source_parent1": "",
        },
        results=dict.fromkeys(MACOS_JOBS, "skipped"),
    )
    assert result.returncode == 0, result.stderr


def test_package_lane_runs_on_a_routed_pull_request_without_the_full_suite() -> None:
    # The whole point: under CI_PULL_REQUEST_SUITE=compile-only the lane must
    # still run for a pull request the router attributed to a Swift package.
    block = workflow_job_block("swift-package-tests", MACOS_WORKFLOW)
    condition = next(line for line in block.splitlines() if line.strip().startswith("if:"))
    assert "inputs.swift_packages == 'true'" in condition, condition
    assert "inputs.full_suite == 'true'" in condition, condition

    # The caller has to supply the route and has to be willing to call the
    # reusable workflow for it, including when compile admission alone would
    # otherwise have skipped the macOS call entirely.
    macos_call = workflow_job_block("macos")
    assert "swift_packages: ${{ needs.changes.outputs.swift_packages }}" in macos_call
    call_condition = next(
        line for line in macos_call.splitlines() if line.strip().startswith("if:")
    )
    assert "needs.changes.outputs.swift_packages == 'true'" in call_condition, call_condition

    # And the reusable workflow has to accept it.
    macos_workflow = read_workflow(MACOS_WORKFLOW)
    assert "swift_packages" in macos_workflow[True]["workflow_call"]["inputs"]


def test_package_lane_routing_leaves_the_full_suite_jobs_alone() -> None:
    # Leo cut how often the 30-minute suite runs on purpose. Path routing adds
    # one narrow lane; it must not become a second way to ask for the rest.
    # This also keeps the remaining full_suite-only lanes visible: a new one
    # that should be routed has to be added here deliberately.
    full_suite_only = {
        "release-admission",
        "release-build",
    }
    for job in full_suite_only:
        block = workflow_job_block(job, MACOS_WORKFLOW)
        condition = next(line for line in block.splitlines() if line.strip().startswith("if:"))
        assert "inputs.full_suite == 'true'" in condition, (job, condition)
        assert "swift_packages" not in condition, (job, condition)

    gated_jobs = {
        job
        for job in read_workflow(MACOS_WORKFLOW)["jobs"]
        if "inputs.full_suite == 'true'" in workflow_job_block(job, MACOS_WORKFLOW)
    }
    assert gated_jobs == full_suite_only | {
        "swift-package-tests", "macos-compile-admission", "cli-product-tests"
    }, gated_jobs
    # Package routing must not independently request the shell regressions.
    cli_condition = next(
        line for line in workflow_job_block("cli-product-tests", MACOS_WORKFLOW).splitlines()
        if line.strip().startswith("if:")
    )
    assert "swift_packages" not in cli_condition, cli_condition


def test_routed_package_lane_skips_the_release_helper_build() -> None:
    # release-admission and release-build only run under the full suite, so a
    # routed-only pull request must not pay for zig plus the Ghostty CLI
    # helper to produce an artifact nothing will consume.
    block = workflow_job_block("swift-package-tests", MACOS_WORKFLOW)
    for line in block.splitlines():
        stripped = line.strip()
        if stripped.startswith("if:") and "inputs.release_build == 'true'" in stripped:
            assert "inputs.full_suite == 'true'" in stripped, stripped


def test_package_lane_fleet_step_is_opt_in_and_restates_its_runner() -> None:
    # hq#794 phase 1: with CI_SWIFT_PACKAGE_TESTS_STEP_GATEWAY set to a gateway
    # label, a same-repository pull request run that builds no helper takes it,
    # which hands the lane script to the build fleet. The steps learn which
    # path they are on from PACKAGE_TESTS_VIA_STEP, so it must name exactly
    # the runs-on branch, and every runner-side step must stay off the gateway.
    block = workflow_job_block("swift-package-tests", MACOS_WORKFLOW)
    job = read_workflow(MACOS_WORKFLOW)["jobs"]["swift-package-tests"]
    via_step = (
        "github.event_name == 'pull_request' && "
        "!(inputs.full_suite == 'true' && inputs.release_build == 'true')"
    )
    cells = workflow_jobs.runs_on_cells(job)
    assert cells is not None, "swift-package-tests: runs-on matrix does not resolve"
    runs_on = "\n".join(cells)
    assert "github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name != github.repository" in runs_on
    # A fork head takes the hosted macos-15 label: blacksmith labels are retired
    # (.github/live-runner-labels.txt), and this job asserts an SDK 15 helper.
    assert "!contains(fromJSON(inputs.owned_head_repos), github.event.pull_request.head.repo.full_name) && 'macos-15'" in runs_on
    via_env = workflow_jobs.resolve(job).env["PACKAGE_TESTS_VIA_STEP"]
    if "CI_SWIFT_PACKAGE_TESTS_STEP_GATEWAY" not in runs_on:
        # #75070 folded the gateway variable, set nowhere, out of runs-on: no run takes the gateway, so the steps'
        # restatement must be the constant '0' too, or a step would think it is on the fleet path.
        assert via_env == "${{ '0' }}", via_env
    else:
        assert via_step + " && vars.CI_SWIFT_PACKAGE_TESTS_STEP_GATEWAY" in runs_on
        assert via_env == (
            "${{ github.repository_owner == 'manaflow-ai' && "
            "(github.event.pull_request.head.repo.full_name == github.repository || contains(fromJSON(inputs.owned_head_repos), github.event.pull_request.head.repo.full_name)) && "
            "vars.CI_SWIFT_PACKAGE_TESTS_STEP_GATEWAY != '' && " + via_step + " && '1' || '0' }}"
        )

    fleet = "Run Swift package tests on the build fleet"
    for step in job["steps"]:
        condition = str(step.get("if", ""))
        name = step.get("name", "")
        if name == fleet:
            assert condition == "env.PACKAGE_TESTS_VIA_STEP == '1'", condition
            run = step["run"]
            assert "run --class light" in run
            assert "--script scripts/ci/package-test-lane.sh --ref \"$GITHUB_SHA\"" in run
            for code in ("69)", "75)"):
                assert code in run, code
            # Status 124 can mean either a fleet client timeout or the lane's
            # hung-test watchdog; the streamed log distinguishes them.
            assert "124)" in run
            assert "streamed lane log" in run
            assert "no automatic fallback" in run
            assert 'exit "$status"' in run
        elif "PACKAGE_TESTS_VIA_STEP != '1'" not in condition:
            # Otherwise skipped with the steps they depend on: the checkout
            # retry, the select outputs, or the helper build the fleet path
            # never takes.
            assert (
                "steps.checkout.outcome == 'failure'" in condition
                or "steps.select.outputs." in condition
                or "inputs.release_build == 'true'" in condition
            ), name
    assert block.count(fleet) == 1


def test_package_test_crashes_preserve_a_diagnosable_report() -> None:
    # A signalled test runner prints one SwiftPM line and no frames, so the
    # only evidence a crash leaves behind is the operating system's report.
    # Without this the next one is diagnosed by guessing at the signal number.
    block = workflow_job_block("swift-package-tests", MACOS_WORKFLOW)
    assert "Collect test runner crash reports" in block
    assert "DiagnosticReports" in block
    assert "upload-artifact" in block.split("Collect test runner crash reports", 1)[1]

    # And the retry guard still refuses to retry a crash that had already
    # produced test output, for any signal. Widening it would hide exactly the
    # crash the report above exists to explain.
    # The package loop's retry guard still names only the startup-crash
    # signals. Widening the list is how a genuine crash gets retried into a
    # green check.
    lane = (ROOT / "scripts/ci/package-test-lane.sh").read_text(encoding="utf-8")
    guards = re.findall(r"Exited with unexpected signal code (\[[^']*)'", lane)
    assert guards == ["[56]([^0-9]|$)"], guards

def test_macos_status_requires_the_lane_the_router_selected() -> None:
    routed = {
        "macos": "true",
        "full_suite": "false",
        "swift_packages": "true",
        "compile_admitted": "true",
        "release_build": "false",
        "source_parent1": "parent",
    }
    results = dict.fromkeys(MACOS_JOBS, "skipped")

    # The routed lane must actually have run.
    assert run_macos_status(inputs=routed, results=results).returncode != 0
    for outcome in ("failure", "cancelled"):
        assert run_macos_status(
            inputs=routed, results={**results, "swift-package-tests": outcome}
        ).returncode != 0, outcome
    assert run_macos_status(
        inputs=routed, results={**results, "swift-package-tests": "success"}
    ).returncode == 0

    # Everything else stays allowed to skip: routing one lane does not quietly
    # require the suite it was carved out of.
    unrouted = {**routed, "swift_packages": "false"}
    assert run_macos_status(inputs=unrouted, results=results).returncode == 0


def test_macos_status_reads_a_missing_package_route_as_unrouted() -> None:
    # A caller from before this input (including the trusted base router on the
    # pull request that introduces it) supplies nothing.
    inputs = {
        "macos": "false",
        "full_suite": "false",
        "compile_admitted": "false",
        "release_build": "false",
        "source_parent1": "",
    }
    for value in ({}, {"swift_packages": ""}):
        result = run_macos_status(
            inputs={**inputs, **value}, results=dict.fromkeys(MACOS_JOBS, "skipped")
        )
        assert result.returncode == 0, (value, result.stderr)


def test_compiled_product_cache_is_opt_in_on_persistent_macos_lanes() -> None:
    for job_name in [
        "macos-compile-admission",
        "cli-product-tests",
    ]:
        block = workflow_job_block(job_name, MACOS_WORKFLOW)
        assert "CMUX_NODE_PRODUCT_CACHE_ROOT: ${{ vars.CMUX_NODE_PRODUCT_CACHE_ROOT }}" in block
        assert "CMUX_NODE_PRODUCT_CACHE_MAX_BYTES: ${{ vars.CMUX_NODE_PRODUCT_CACHE_MAX_BYTES }}" in block
        assert "CMUX_NODE_PRODUCT_CACHE_WAIT_SECONDS: ${{ vars.CMUX_NODE_PRODUCT_CACHE_WAIT_SECONDS }}" in block
        assert "CMUX_ARTIFACT_PEER_URLS: ${{ vars.CMUX_ARTIFACT_PEER_URLS }}" in block
        assert "CMUX_ARTIFACT_PEER_TOKEN_FILE: ${{ vars.CMUX_ARTIFACT_PEER_TOKEN_FILE }}" in block


def test_product_restore_receipt_binds_immutable_product_identity() -> None:
    required_env = (
        "ARTIFACT_ID: ${{ needs.macos-compile-admission.outputs.artifact_id }}",
        "ARTIFACT_PROVIDER_DIGEST: ${{ needs.macos-compile-admission.outputs.artifact_digest }}",
        "EXPECTED_SHA256: ${{ needs.macos-compile-admission.outputs.sha256 }}",
        "CMUX_PRODUCT_CONTRACT: ${{ needs.macos-compile-admission.outputs.product_contract }}",
        "CMUX_PRODUCT_SOURCE_REVISION: ${{ needs.macos-compile-admission.outputs.source_revision }}",
        "CMUX_PRODUCT_PRODUCER_RUN_ID: ${{ needs.macos-compile-admission.outputs.producer_run_id }}",
        "CMUX_PRODUCT_PRODUCER_RUN_ATTEMPT: ${{ needs.macos-compile-admission.outputs.producer_run_attempt }}",
    )
    for job_name in ("cli-product-tests",):
        block = workflow_job_block(job_name, MACOS_WORKFLOW)
        restore = block[block.index("      - name: Restore compiled test product"):]
        restore = restore[:restore.index("\n      - name:", 1)]
        for binding in required_env:
            assert binding in restore, (job_name, binding)

    script = (ROOT / "scripts/ci/restore-app-host-test-product.sh").read_text(encoding="utf-8")
    for field in (
        '"repository": os.environ["GITHUB_REPOSITORY"]',
        '"artifact_id": int(os.environ["ARTIFACT_ID"]) if os.environ.get("ARTIFACT_ID") else None',
        '"provider_digest": os.environ.get("ARTIFACT_PROVIDER_DIGEST") or None',
        '"archive_sha256": os.environ["EXPECTED_SHA256"]',
        '"product_contract": os.environ["CMUX_PRODUCT_CONTRACT"]',
        '"source_revision": os.environ["CMUX_PRODUCT_SOURCE_REVISION"]',
        '"producer_run_id": int(os.environ["CMUX_PRODUCT_PRODUCER_RUN_ID"])',
        '"producer_run_attempt": int(os.environ["CMUX_PRODUCT_PRODUCER_RUN_ATTEMPT"])',
    ):
        assert field in script


def test_compiled_product_source_order_is_local_peer_r2_parallel_github() -> None:
    for job_name in ("cli-product-tests",):
        block = workflow_job_block(job_name, MACOS_WORKFLOW)
        assert block.index("Try node-local compiled product cache") < block.index("Try trusted fleet peer artifact source")
        assert block.index("Try trusted fleet peer artifact source") < block.index("Try shared R2 artifact transport")
        assert block.index("Try shared R2 artifact transport") < block.index("Try parallel GitHub artifact transport")
        assert block.index("Try parallel GitHub artifact transport") < block.index("Download compiled test product")
        download = block[block.index("      - name: Download compiled test product"):]
        download = download[:download.index("\n      - name:", 1)]
        assert "steps.parallel-products.outputs.hit != 'true'" in download, job_name


def test_r2_transport_is_an_explicit_optional_remote_broker() -> None:
    expected_condition = (
        "if: steps.node-products.outputs.hit != 'true' && "
        "steps.peer-products.outputs.hit != 'true' && "
        "vars.CI_ARTIFACT_R2_URL != ''"
    )
    for job_name in ("cli-product-tests",):
        block = workflow_job_block(job_name, MACOS_WORKFLOW)
        start = block.index("      - name: Try shared R2 artifact transport")
        step = block[start:]
        next_step = step.index("\n      - name:", 1)
        r2_step = step[:next_step]
        assert expected_condition in r2_step, job_name
        assert "CI_ARTIFACT_R2_URL: ${{ vars.CI_ARTIFACT_R2_URL }}" in r2_step


PR_LANE_XCODE_PIN = (
    "${{ github.event_name == 'pull_request' "
    "&& (inputs.pr_xcode_app || contains(fromJSON(inputs.owned_head_repos), github.event.pull_request.head.repo.full_name) "
    "&& vars.CMUX_CI_XCODE_APP_PR || (vars.CI_PAID_MACOS_OVERFLOW != '1' && endsWith(fromJSON(vars.RUNNER_POOLS).macos_15, 'vcpu-macos-26') && vars.CMUX_CI_XCODE_APP_MACOS_26 || vars.CMUX_CI_XCODE_APP_MACOS_15)) "
    "|| (vars.CI_PAID_MACOS_OVERFLOW != '1' && endsWith(fromJSON(vars.RUNNER_POOLS).macos_15, 'vcpu-macos-26') && vars.CMUX_CI_XCODE_APP_MACOS_26 || vars.CMUX_CI_XCODE_APP_MACOS_15) }}"
)


def test_macos_jobs_use_lane_specific_xcode_pin_vars() -> None:
    # A pull-request job picks its pool through MACOS_RUNNER_PR, and the two
    # macOS images carry different Xcodes: macos-15 ships CMUX_CI_XCODE_APP_MACOS_15
    # and macos-26 ships CMUX_CI_XCODE_APP_MACOS_26. scripts/select-ci-xcode.sh
    # exits non-zero on a pinned path that is not installed, so a pin that does
    # not follow the same lane turns a routing change into a failed job rather
    # than a queued one. Require the pin to resolve through the pull-request
    # escape hatch exactly as runs-on does, with the macos-15 pin as the default
    # on both branches so an unset variable keeps today's behavior.
    # Compile admission also sends main's full-suite dispatch down the
    # pull-request lane, where
    # seed-derived-data.yml builds the seed admission adopts
    # (tests/test_seed_derived_data.py evaluates both against the seeder).
    # #67486 moved compile admission onto the macOS 26 pool for same-repo runs
    # (it requires SDK 26, and no fleet Mac runs macOS 15), so its pin takes
    # the macOS 26 Xcode unless paid overflow sends it to the hosted macos-15
    # pool; it no longer waits for the macos_15 pool to fail over.
    admission_pin = PR_LANE_XCODE_PIN.replace(
        "endsWith(fromJSON(vars.RUNNER_POOLS).macos_15, 'vcpu-macos-26') && ", ""
    ).replace(
        "github.event_name == 'pull_request'",
        "(github.event_name == 'pull_request' || github.event_name == 'workflow_dispatch')",
        1,
    ).replace(
        # A fork pull request leaves the lane's pin; manual dispatch keeps it.
        "contains(fromJSON(inputs.owned_head_repos), github.event.pull_request.head.repo.full_name)",
        "(github.event_name != 'pull_request' || contains(fromJSON(inputs.owned_head_repos), github.event.pull_request.head.repo.full_name))",
        1,
    )
    # Off the pull-request lane no Xcode is pinned: select-ci-xcode.sh takes the booted macOS's (xcode-pins.txt).
    assert admission_pin.endswith(" || (vars.CI_PAID_MACOS_OVERFLOW != '1' && vars.CMUX_CI_XCODE_APP_MACOS_26 || vars.CMUX_CI_XCODE_APP_MACOS_15) }}")
    admission_pin = admission_pin.removesuffix(" || (vars.CI_PAID_MACOS_OVERFLOW != '1' && vars.CMUX_CI_XCODE_APP_MACOS_26 || vars.CMUX_CI_XCODE_APP_MACOS_15) }}") + " || '' }}"
    for job_name, pin in [
        ("macos-compile-admission", admission_pin),
    ]:
        block = workflow_job_block(job_name, MACOS_WORKFLOW)
        assert f"CMUX_CI_XCODE_APP: {pin}" in block, job_name
        # The macOS 26 pin appears only where paid overflow is off.
        assert block.count("vars.CMUX_CI_XCODE_APP_MACOS_26") == block.count(
            "vars.CI_PAID_MACOS_OVERFLOW != '1' && vars.CMUX_CI_XCODE_APP_MACOS_26"
        ), job_name
        assert 'CMUX_CI_REQUIRED_MACOS_SDK_MAJOR: "26"' in block

    # swift-package-tests links the Release Ghostty CLI helper with Zig, which
    # Zig 0.15.2 cannot do on macOS 26, so it defaults to the macos-15 pool on
    # every event with the macos-15 pin. Moving it onto the pull-request lane
    # would hand MACOS_RUNNER_PR a job it must not move. The one exception is
    # an owned Mac the picker placed it on (no helper build in that run),
    # which takes the lane's pin.
    package_block = workflow_job_block("swift-package-tests", MACOS_WORKFLOW)
    assert "vars.MACOS_RUNNER_PR" not in package_block
    # The macos_15 pool can fail over to macOS 26 (.github/runners.json), which has no SDK 15 helper Xcode, so this
    # job names the macOS 15 label itself, never the pool (2026-11-28).
    assert "RUNNER_POOLS).macos_15" not in package_block
    # Blacksmith labels are retired (#68244, .github/live-runner-labels.txt): hosted macos-15, the last fallback
    # (#75070 folded the unset step-gateway var out of the expression, and its parentheses with it).
    assert "|| 'macos-15' }}" in package_block
    assert (
        "CMUX_CI_XCODE_APP: ${{ (github.event_name == 'pull_request' && contains(fromJSON(inputs.owned_head_repos), github.event.pull_request.head.repo.full_name) && "
        "(github.run_attempt <= 2 || !contains(fromJSON('[\"github-actions[bot]\",\"cmux-bot[bot]\"]'), github.triggering_actor)) || "
        "github.event_name == 'workflow_dispatch' && github.run_attempt <= 2) && "
        "contains(inputs.pr_owned_jobs, ' swift-package ') && (inputs.pr_side_runner || inputs.pr_runner) && "
        "(inputs.pr_xcode_app || vars.CMUX_CI_XCODE_APP_PR) || '' }}"
    ) in package_block
    assert (
        "CMUX_CI_HELPER_XCODE_APP: ${{ vars.CMUX_CI_HELPER_XCODE_APP_MACOS_15 }}"
        in package_block
    )
    assert 'CMUX_CI_REQUIRED_MACOS_SDK_MAJOR: "26"' in package_block

    release_block = workflow_job_block("release-build", MACOS_WORKFLOW)
    assert (
        "CMUX_CI_XCODE_APP: ${{ (github.event_name == 'pull_request' && contains(fromJSON(inputs.owned_head_repos), github.event.pull_request.head.repo.full_name) && (github.run_attempt <= 2 || !contains(fromJSON('[\"github-actions[bot]\",\"cmux-bot[bot]\"]'), github.triggering_actor)) || github.event_name == 'workflow_dispatch' && github.run_attempt <= 2) && contains(inputs.pr_owned_jobs, ' release-build ') && (inputs.pr_side_runner || inputs.pr_runner) "
        "&& (inputs.pr_xcode_app || vars.CMUX_CI_XCODE_APP_PR) || vars.CMUX_CI_XCODE_APP_MACOS_26 }}"
    ) in release_block
    # The required SDK major follows the selected app: the PR pin is Xcode 26.x
    # and the macOS 26 pin Xcode 27.2 while the fleet moves to 27.2.
    assert "CMUX_CI_REQUIRED_MACOS_SDK_MAJOR: ${{ contains((" in release_block
    assert "'Xcode_27') && '27' || '26' }}" in release_block


def test_required_macos_topology_collapses_display_and_release_helper_jobs() -> None:
    workflow = MACOS_WORKFLOW.read_text(encoding="utf-8")
    package_block = workflow_job_block("swift-package-tests", MACOS_WORKFLOW)
    release_block = workflow_job_block("release-build", MACOS_WORKFLOW)

    assert "vars.MACOS_RUNNER_DUAL_XCODE" in package_block
    assert "\n  ui-regressions:" not in workflow
    assert "\n  release-ghostty-cli-helper:" not in workflow
    assert "\n  tests-build-and-lag:" not in workflow
    assert "timeout-minutes: 60" in package_block
    assert "CMUX_CI_HELPER_XCODE_APP" in package_block
    assert "/Applications/Xcode_16.4.app" not in package_block
    assert "Select helper Xcode" in package_block
    assert "CMUX_CI_REQUIRED_MACOS_SDK_MAJOR=15" in package_block
    assert "Build Release Ghostty CLI helper" in package_block
    assert '[[ "$HELPER_SDK_VERSION" == 15.* ]]' in package_block
    assert "actions/upload-artifact@043fb46d1a93c77aae656e7c1c64a875d1fc6a0a" in package_block
    assert package_block.index("Select helper Xcode") < package_block.index("Build Release Ghostty CLI helper")
    assert package_block.index("Build Release Ghostty CLI helper") < package_block.index("Select Xcode")
    assert package_block.index("Upload Release Ghostty CLI helper") < package_block.index("Select Xcode")
    assert "      - swift-package-tests" in release_block
    assert "Download Release Ghostty CLI helper" in release_block
    assert "actions/download-artifact@37930b1c2abaa49bbe596cd826c3c89aef350131" in release_block
    assert "Install Release helpers" in release_block


def test_swift_package_selection_precedes_optional_tool_setup() -> None:
    block = workflow_job_block("swift-package-tests", MACOS_WORKFLOW)

    lane = (ROOT / "scripts/ci/package-test-lane.sh").read_text(encoding="utf-8")

    # The select step's outputs gate the GhosttyKit cache restore, which comes
    # before the lane runs; the lane itself downloads GhosttyKit only when its
    # own selection needs it.
    select_index = block.index("      - name: Select package tests")
    ghostty_index = block.index("      - name: Capture Ghostty revision")
    run_index = block.index("      - name: Run Swift package tests\n")
    assert select_index < ghostty_index < run_index
    assert "./scripts/ci/package-test-lane.sh select" in block
    assert "./scripts/ci/package-test-lane.sh run" in block
    assert "if: ${{ steps.select.outputs.needs_ghosttykit == 'true' }}" in block
    assert 'output "needs_ghosttykit=$needs_ghosttykit"' in lane
    run_phase = lane.split("\n  run)\n", 1)[1]
    assert run_phase.index("select_packages") < run_phase.index("ensure_ghosttykit")
    assert 'if [ "$needs_ghosttykit" = true ]; then\n      ensure_ghosttykit' in run_phase
    assert "install_rust" not in lane
    assert 'done < "$selected"' in lane
    assert lane.count("python3 scripts/ci/select_package_tests.py") == 1
    assert "select_package_tests.py" not in block


def test_determinism_workflow_runs_self_test_before_strict_scan() -> None:
    script = workflow_job_step_script(
        "workflow-guard-tests", "Validate test determinism gate", GUARD_WORKFLOW
    )

    assert "scripts/check-test-determinism.py --self-test" in script
    assert "scripts/check-test-determinism.py --strict" in script
    assert script.index("--self-test") < script.index("--strict")


def test_guard_bun_setup_runs_only_for_owned_groups() -> None:
    block = workflow_job_block("workflow-guard-tests", GUARD_WORKFLOW)
    setup = block.index("      - name: Set up Bun for guard tests")
    next_step = block.index("      - name: Run agent-chat tests", setup)
    setup_block = block[setup:next_step]
    assert "if: ${{ !cancelled() && (matrix.group == 'preflight-agent-chat' || matrix.group == 'release-ios') }}" in setup_block
    assert block.count("setup-bun@") == 1


def test_guard_python_setup_is_scoped_to_owning_groups() -> None:
    block = workflow_job_block("workflow-guard-tests", GUARD_WORKFLOW)
    setup = block.index("      - name: Set up Python 3.9 for nightly prune compatibility")
    prepare = block.index("      - name: Prepare workflow guard Python dependencies", setup)
    setup_block = block[setup:prepare]
    assert "if: ${{ !cancelled() && matrix.group == 'release-tooling' }}" in setup_block
    prepare_block = block[
        prepare:block.index("      - name: Validate Blacksmith Testbox broker trust boundary", prepare)
    ]
    # release-notary joined when test_release_homebrew_gate.py was wired there:
    # it imports yaml, and that was the one group running Python guards without
    # the venv.
    # preflight needs YAML traversal for the macOS runner identity guard.
    assert (
        "if: ${{ !cancelled() && (matrix.group == 'preflight' || matrix.group == 'ci' || matrix.group == 'app-host-execution' || "
        "matrix.group == 'app-host-cache' || "
        "matrix.group == 'release-notary' || matrix.group == 'release-tooling') }}"
    ) in prepare_block
    assert "bash scripts/ci/venv-with-packages.sh \"$RUNNER_TEMP/workflow-guard-venv\"" in prepare_block
    assert "packages=(PyYAML==6.0.3)" in prepare_block
    assert 'if [[ "${{ matrix.group }}" == "release-tooling" ]]; then' in prepare_block
    assert "packages+=(bashlex==0.18)" in prepare_block
    assert '"${packages[@]}"' in prepare_block
    assert block.count("actions/setup-python@") == 1


def test_reuse_lookups_match_the_job_name_github_actually_reports() -> None:
    """The producer lookups must survive ci.yml reaching admission indirectly.

    `.github/workflows/ci.yml` calls `ci-macos.yml`, so the admission job is
    reported as "<caller job key> / <job name>", not by its bare name. Both
    reuse paths previously compared the whole string and therefore stopped
    finding any producer the moment that indirection was introduced, with no
    failing test and no CI signal. Derive the composed name from the workflows
    themselves so a future move breaks this test instead of reuse.
    """
    ci = read_workflow(CI_WORKFLOW)
    caller = next(
        (key for key, job in ci["jobs"].items()
         if str(job.get("uses", "")).endswith("/ci-macos.yml")),
        None,
    )
    assert caller, "no ci.yml job calls ci-macos.yml"

    macos = read_workflow(MACOS_WORKFLOW)
    inner = macos["jobs"]["macos-compile-admission"]["name"]
    composed = f"{caller} / {inner}"

    sys.path.insert(0, str(ROOT / "scripts/ci"))
    from find_admitted_build import ADMISSION_JOB, admission_job_name

    assert inner == ADMISSION_JOB, f"ci-macos.yml job name {inner!r} != ADMISSION_JOB {ADMISSION_JOB!r}"
    assert admission_job_name(composed), f"find_admitted_build does not match {composed!r}"
    assert admission_job_name(inner), "the bare name must still match for inlined callers"
    assert not admission_job_name("macos / some other job")
    assert not admission_job_name(None)

    # Each trusted producer workflow names the job that has to have compiled.
    sys.path.insert(0, str(ROOT / "scripts/ci"))
    import reuse_app_host_products

    # Match the final segment of the job name, and a matrix job's
    # "<name> (<values>)", as seed-derived-data.yml's "seed (<pool>)".
    names = reuse_app_host_products.names_compile_job
    assert names(composed, ADMISSION_JOB), "reuse_app_host_products.py must match the final segment of the job name"
    assert names(inner, ADMISSION_JOB)
    assert names("seed (blacksmith-12vcpu-macos-26)", "seed")
    assert not names("macos / some other job", ADMISSION_JOB)
    assert not names("seeder", "seed")
    assert not names(None, "seed")

    assert reuse_app_host_products.COMPILE_JOBS[".github/workflows/ci.yml"][0] == ADMISSION_JOB, (
        "reuse_app_host_products.py must look for ci.yml's admission job by its real name"
    )
    # A run reports its caller as `path`, so ci.yml's producer job is defined
    # in the reusable workflow it calls rather than in ci.yml itself.
    definitions = {
        ".github/workflows/ci.yml": ".github/workflows/ci-macos.yml",
        ".github/workflows/test-e2e.yml": ".github/workflows/test-e2e.yml",
    }
    for path, (job_name, step_name) in reuse_app_host_products.COMPILE_JOBS.items():
        # The push producer runs from main (TRUSTED_BRANCHES), whose copy this
        # branch does not carry (ci-v2 step 3, R12).
        if path == reuse_app_host_products.TRUSTED_WORKFLOWS["push"]:
            continue
        workflow = read_workflow((ROOT / definitions[path]))
        producer = next(
            (job for job in workflow["jobs"].values()
             if job.get("name", "") == job_name), None,
        ) or workflow["jobs"].get(job_name)
        assert producer is not None, f"{path} has no job named {job_name!r}"
        assert any(step.get("name") == step_name for step in producer["steps"]), (
            f"{path} job {job_name!r} has no step named {step_name!r}"
        )


def test_trusted_router_reads_new_guard_tests_from_the_pr_head() -> None:
    # A routing-policy PR is classified by the base router, whose workflows
    # have never named a guard test the PR adds. Merging the head's references
    # keeps that test Linux-only; a head macOS job naming it still counts.
    def write_root(root: Path, guards_block: str, macos_block: str) -> None:
        (root / "scripts/ci/workloads").mkdir(parents=True)
        (root / "scripts/ci/workloads/ci-guard.sh").write_text(
            "python3 tests/test_existing_guard.py\n", encoding="utf-8"
        )
        (root / ".github/workflows").mkdir(parents=True)
        linux = "name: fixture\njobs:\n  guard:\n    runs-on: ubuntu-24.04\n    steps:\n      - run: python3 tests/test_existing_guard.py\n"
        for name in ("ci.yml", "ci-web.yml"):
            (root / ".github/workflows" / name).write_text(linux, encoding="utf-8")
        (root / ".github/workflows/ci-guards.yml").write_text(linux + guards_block, encoding="utf-8")
        (root / ".github/workflows/ci-macos.yml").write_text(
            "name: fixture\njobs:\n  mac:\n    runs-on: macos-15\n    steps:\n      - run: echo mac\n" + macos_block,
            encoding="utf-8",
        )

    with tempfile.TemporaryDirectory() as base_dir, tempfile.TemporaryDirectory() as head_dir:
        base, head = Path(base_dir), Path(head_dir)
        write_root(base, "", "")
        write_root(head, "      - run: python3 tests/test_new_guard.py\n", "")
        previous = os.environ.pop(module.HEAD_TEST_REFERENCE_ROOT_ENV, None)
        try:
            base_only = module.load_macos_job_test_references(base)
            assert not module.is_guard_only_test("tests/test_new_guard.py", base_only)

            os.environ[module.HEAD_TEST_REFERENCE_ROOT_ENV] = str(head)
            merged = module.load_macos_job_test_references(base)
            assert module.is_guard_only_test("tests/test_new_guard.py", merged)

            shutil.rmtree(head)
            head.mkdir()
            write_root(head, "", "      - run: python3 tests/test_new_guard.py\n")
            macos_named = module.load_macos_job_test_references(base)
            assert not module.is_guard_only_test("tests/test_new_guard.py", macos_named)
        finally:
            os.environ.pop(module.HEAD_TEST_REFERENCE_ROOT_ENV, None)
            if previous is not None:
                os.environ[module.HEAD_TEST_REFERENCE_ROOT_ENV] = previous


def _run_named_test(name: str) -> tuple[str, str | None]:
    import traceback

    try:
        globals()[name]()
    except BaseException:
        return name, traceback.format_exc()
    return name, None


def test_the_helper_walk_widens_a_narrow_sparse_checkout_before_it_searches() -> None:
    # ci.yml's `changes` job checks out fewer paths than .github/checkout-lean.json's
    # `sparse_checkout`; the walk's `git grep` sees only checked-out files, so it widens first
    # and finds a referrer outside the narrow set. Without the table it cannot widen and
    # answers None ("could not search"), which routes every area.
    env = git_fixture_env.fixture_env()

    def git(repo: Path, *args: str) -> None:
        subprocess.run(["git", "-C", str(repo), *args], env=env, check=True, capture_output=True, text=True)

    for keep_table in (True, False):
        with tempfile.TemporaryDirectory() as temp_dir:
            repo = git_fixture_env.init_repo(Path(temp_dir) / "repo", env=env)
            (repo / ".github").mkdir()
            (repo / ".github" / "checkout-lean.json").write_text(
                json.dumps({"sparse_checkout": ["/*", "!/drop/verify/"]}) if keep_table else "{}")
            (repo / "drop").mkdir()
            (repo / "drop" / "runner.sh").write_text("scripts/widen-probe.sh\n")
            git(repo, "add", "-A")
            git(repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "fixture")
            git(repo, "sparse-checkout", "set", "--no-cone", "/*", "!/drop/")
            assert not (repo / "drop" / "runner.sh").exists()
            module._tree_is_complete.cache_clear()
            found = module._files_naming(repo, "scripts/widen-probe.sh")
            if keep_table:
                assert found == ["drop/runner.sh"], found
            else:
                assert found is None, found
    module._tree_is_complete.cache_clear()


def _share_the_tree_index() -> None:
    """Builds this repository's name index once, before the tests fork, and answers every classification of
    this tree from it. The detector keeps an index only for a clean worktree; the fleet and CI lay cmux-infra's
    scripts/ci over the checkout, so the tree reads dirty and each of ~100 tests that classify real paths
    rebuilt it (661 test-seconds a run, mostly these reads, in forked workers that start cold). The tree does
    not change during the run; a test's own fixture repository still builds its own."""
    build = getattr(module, "_build_name_index", None)
    if build is None:
        return
    index = build(str(ROOT))
    if index is None:
        return
    unshared = module._name_index

    def shared(root: str):
        if root == str(ROOT) and module._naming_cache is not None:
            return index
        return unshared(root)

    module._name_index = shared


def _main() -> int:
    _share_the_tree_index()
    names = sorted(name for name, value in globals().items() if name.startswith("test_") and callable(value))
    # Most of these tests wait on git and the router in subprocesses, so they
    # overlap well. Each runs in its own forked worker: a test that patches
    # module state or the environment cannot leak into the next one.
    # CMUX_TEST_WORKERS=1 runs them in order in this process, as before.
    requested = os.environ.get("CMUX_TEST_WORKERS", "")
    if requested and not requested.isdigit():
        print(f"CMUX_TEST_WORKERS must be a whole number, got {requested!r}", file=sys.stderr)
        return 2
    workers = int(requested) if requested else len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else 1
    # Off Linux only an explicit CMUX_TEST_WORKERS forks (scripts/ci/run_ci_guards.py
    # sets it on macOS, where the serial run takes about two minutes).
    if workers <= 1 or (sys.platform != "linux" and not requested):
        for name in names:
            globals()[name]()
        return 0
    import multiprocessing

    _prime_workflow_cache()
    failures = []
    with multiprocessing.get_context("fork").Pool(workers, maxtasksperchild=1) as pool:
        results = pool.imap_unordered(_run_named_test, names)
        pending = set(names)
        while pending:
            try:
                # A worker that dies outright (a signal, os._exit) never
                # returns its test, and Pool would wait forever.
                name, error = results.next(timeout=600)
            except multiprocessing.TimeoutError:
                failures.extend(
                    (name, "no result within 600 s: the test hung or its worker died\n")
                    for name in sorted(pending)
                )
                pool.terminate()
                break
            pending.discard(name)
            if error:
                failures.append((name, error))
    for name, error in sorted(failures):
        print(f"FAIL: {name}\n{error}", file=sys.stderr)
    # One check per red test for the guard runner (scripts/ci/run_ci_guards.py), so a
    # test red on the base excuses only itself, never another red the change adds.
    # A test green here writes nothing: the base's missing entry charges a new red.
    check_results = os.environ.get("CMUX_GUARD_CHECK_RESULTS")
    if check_results and failures:
        with open(check_results, "a", encoding="utf-8") as handle:
            for name, _ in sorted(failures):
                handle.write(f"0\ttests/test_ci_change_areas.py::{name}\n")
    if failures:
        print(f"{len(failures)} of {len(names)} tests failed", file=sys.stderr)
        return 1
    return 0


def test_helper_walk_reads_asserted_paths_comments_and_same_named_functions_as_no_run() -> None:
    # tests/test_cmux_next_checks_workflow.py only asserts that ci.yml lists
    # tests/test_web_bundle_key_inputs.sh; feat-parity-check.sh names its detector
    # test in a comment; cmux-tui's git_fingerprint.rs defines its own real_git().
    # Each failed scripts/ci/owned_build_state.py or blacksmith-testbox-source-mtimes.py open.
    checked = (
        'def test_lists(self):\n'
        '    for script in ("tests/a.sh", "tests/b.sh"):\n'
        '        with self.subTest(script=script):\n'
        '            self.assertIn(script, RUNS)\n'
        '    assert "tests/c.sh" in RUNS\n'
    )
    for path in ("tests/a.sh", "tests/c.sh"):
        assert module._python_names(checked, path, runs_only=True) is False
        assert module._python_names(checked, path) is True
    runs = (
        'import subprocess\n'
        'for script in ("tests/a.sh",):\n'
        '    subprocess.run(["bash", script], check=True)\n'
        '    assert script\n'
    )
    assert module._python_names(runs, "tests/a.sh", runs_only=True) is True
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        (root / "check.sh").write_text("#!/bin/sh\n# Detector: tests/test_d.py\necho hi\n")
        assert module._shell_runner_names(root, "check.sh", "tests/test_d.py") is False
    source = (ROOT / "scripts/ci/detect_ci_change_areas.py").read_text(encoding="utf-8")
    assert "module_tokens.add(Path(referrer).stem)" in source
    assert 'if not _names(text, f"{token}.py")' in source
    # cmux-infra's copy (laid over scripts/ci in CI) moved this check into _cites_only_in_comments(root, runner, test).
    assert re.search(r"_shell_runner_names\(root, \w+, test\) is False", source)


def test_helper_walk_reads_registry_reasons_and_base_red_excuse_strings_as_prose() -> None:
    # tests/test-execution.d/ci.toml named base_red_excuse only in a manual entry's
    # `reason`; base_red_excuse.py named app-store-shelf-check only in GUARD_WORKFLOWS'
    # explanation. Both failed open every script the shelf check runs.
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        registry = "tests/test-execution.d/x.toml"
        (root / "tests/test-execution.d").mkdir(parents=True)
        (root / registry).write_text(
            'version = "1"\n[[test]]\npath = "tests/test_a.py"\nlane = "manual"\n'
            'reason = "judges helper_x results"\n'
        )
        assert module._registry_names(root, registry, "helper_x") is False
        assert module._registry_names(root, registry, "test_a") is True
        (root / registry).write_text("not = [toml\n")
        assert module._registry_names(root, registry, "helper_x") is None
        (root / registry).write_text('other = 1\n[[test]]\npath = "a"\n')
        assert module._registry_names(root, registry, "a") is None
    assert "scripts/ci/base_red_excuse.py" in module._RUNS_NO_SCRIPT_IT_NAMES
    prose = 'TABLE = {"g": "installs every listing (shelf-check.sh)"}\n'
    assert module._python_names(prose, "shelf-check", modules_only=True) is False
    assert module._python_names(prose, "shelf-check") is True
    loads = 'from pathlib import Path\nP = Path(__file__).with_name("sibling.py")\n'
    assert module._python_names(loads, "sibling", modules_only=True) is True
    assert module._python_names("import sibling\n", "sibling", modules_only=True) is True


def test_helper_walk_dead_ends_on_fixtures_docs_tables_comments_and_step_table() -> None:
    # Each of these failed every helper it names open (all areas) before the
    # walk placed it: #64464's fixture, #61514's docs table, #48644's comment.
    assert module.referrer_role("tests/fixtures/cmux-63557-acpmux.yml") == "data"
    assert module.referrer_role("docs/benches/relevance-map.toml") == "documentation"
    assert module.referrer_role("ci/steps.toml") == "workflow"
    # One step of that table per file (scripts/ci/ci_steps.py ENTRIES); only that exact shape.
    assert module.referrer_role("ci/steps.d/acpmux-skew-matrix.toml") == "workflow"
    # Any other shape is not a step. A detector that reads every other ci/ table as data
    # (ci/required-checks.toml) reads these as data too; an older one cannot place them.
    other_ci_table = module.referrer_role("ci/required-checks.toml")
    assert other_ci_table in ("data", None)
    assert module.referrer_role("ci/steps.d/nested/x.toml") == other_ci_table
    assert module.referrer_role("ci/steps.d/x.json") == other_ci_table
    text = "// runs scripts/x.sh\n/* scripts/y.sh */\nconst u = 'https://e.com/z';\n"
    stripped = module._without_slash_comments(text)
    assert "x.sh" not in stripped and "y.sh" not in stripped
    assert "https://e.com/z" in stripped
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        (root / "run.sh").write_text("#!/bin/sh\n# calls helper.py once\necho hi\n")
        (root / "real.sh").write_text("#!/bin/sh\npython3 helper.py\n")
        assert module._shell_runner_names(root, "run.sh", "helper.py") is False
        assert module._shell_runner_names(root, "real.sh", "helper.py") is True


# Last: _main() collects only the tests defined above it (two below it never ran until this moved here).
if __name__ == "__main__":
    if _main() == 0:
        print("PASS: CI change area filter")
    else:
        sys.exit(1)
