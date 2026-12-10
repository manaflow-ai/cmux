#!/usr/bin/env python3
"""package-test-lane.sh suite PACKAGE FILTER[,FILTER...]: focused Swift Testing filters of one package after one build.

Lanes gate a change with one focused `swift test --filter` on a fleet worker
(`cmux-ci run`, coordinator decision 2026-10-04). The lane's other phases pick
packages from the diff and run whole packages, so a lane could not ask for one
suite of Packages/macOS/CmuxNext. A fake `swift` records the calls.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]

# The binary-module guard's `swift package resolve` and `swift --version`
# (swiftpm-binary-module-guard.sh) are not builds or suites, so they are not logged.
FAKE_SWIFT = """#!/bin/bash
case "$1 ${2:-}" in "package resolve"|"--version "*) exit 0 ;; esac
echo "swift $*" >> "$FAKE_SWIFT_LOG"
case "$1" in
  build) echo "Build complete!" ;;
  test)
    if [ "${2:-}" = list ]; then
      printf '%s\\n' 'PkgTests.FooTests/testOne()' 'PkgTests.ATests/testOne()' 'PkgTests.BTests/testOne()' 'PkgTests.CTests/testOne()' 'CmuxNativeSidebarGalleryTests.NativeSidebarGalleryTests/testOne()'
      exit 0
    fi
    if [ -n "${FAKE_SWIFT_NO_TESTS:-}" ]; then echo "Build complete!"; exit 0; fi
    filter="${@: -1}"
    if [ -n "${FAKE_SWIFT_FAIL_FILTER:-}" ] && [ "$filter" = "$FAKE_SWIFT_FAIL_FILTER" ]; then
      echo "✘ Test run with 1 test failed after 0.001 seconds with 1 issue."; exit 1
    fi
    echo "✔ Test run with 2 tests in 1 suite passed after 0.001 seconds." ;;
esac
"""


def run(repo: Path, env: dict, *args: str) -> subprocess.CompletedProcess:
    return subprocess.run(["bash", "scripts/ci/package-test-lane.sh", *args], cwd=repo, env=env,
                          capture_output=True, text=True, timeout=120)


def git(repo: Path, *args: str) -> str:
    return subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "init.defaultBranch=main",
                           "-C", str(repo), *args], check=True, capture_output=True, text=True).stdout.strip()


ACTIVE_RUNS = '{"total_count":1,"workflow_runs":[{"id":14,"status":"queued","conclusion":null,"html_url":"u14"}]}'


def check_cmux_next_tree_miss_does_not_wait(failures: list) -> None:
    """A CmuxNext suite step whose own cmux-tui tree is not published, while the commit's
    cmux-tui artifacts run is still queued or running, goes on at once: its live-daemon suites
    skip (the fleet worker's skip guard names them). The lane's CMUX_TUI_TREE_WAIT_SECONDS=0 used
    to become pin-cmux-tui.sh's 7200 s active-run wait on the fleet: step 036f288649bf held its
    Mac 3065 s and ran no test until it was cancelled, step 31482fc9e743 waited 7184 s.
    The real pin-cmux-tui.sh runs against an unreachable CDN and a file:// GitHub API that lists
    one queued run; sleep and date run on a virtual clock (fake-clock.sh), so the old wait shows
    as clock time, not as wall time."""
    scratch = Path(tempfile.mkdtemp(prefix="lane-tui-wait-"))
    try:
        repo = scratch / "cmux"
        (repo / "scripts").mkdir(parents=True)
        shutil.copytree(ROOT / "scripts/ci", repo / "scripts/ci")
        (repo / "scripts/ci/ensure-web-bundles.sh").write_text("#!/bin/bash\necho web bundles stubbed\n")
        (repo / "scripts/cmux-next").mkdir()
        for name in ("pin-cmux-tui.sh", "cmux-tui-tree-inputs.txt"):
            shutil.copy2(ROOT / "scripts/cmux-next" / name, repo / "scripts/cmux-next" / name)
        (repo / "cmux-tui").mkdir()
        (repo / "cmux-tui/a").write_text("one\n")
        package = repo / "Packages/macOS/CmuxNext"
        package.mkdir(parents=True)
        (package / "Package.swift").write_text("// swift-tools-version: 6.0\n")
        subprocess.run([str(ROOT / "scripts/cmux-next/tests/lib/tree-inputs-fixture.sh"), str(repo)], check=True)
        git(repo, "init", "-q")
        git(repo, "add", "-A")
        git(repo, "commit", "-q", "-m", "one")
        git(repo, "update-index", "--add", "--cacheinfo", f"160000,{git(repo, 'rev-parse', 'HEAD')},ghostty")
        git(repo, "commit", "-q", "-m", "gitlink")
        (repo / "ghostty").mkdir()  # an uninitialized submodule, as on a fleet checkout
        runs = scratch / "api/repos/o/r/actions/workflows/cmux-tui-artifacts.yml/runs"
        runs.parent.mkdir(parents=True)
        runs.write_text(ACTIVE_RUNS + "\n")

        bin_dir = scratch / "bin"
        bin_dir.mkdir()
        (bin_dir / "swift").write_text(FAKE_SWIFT)
        sdk = scratch / "MacOSX.sdk"
        sdk.mkdir()
        (bin_dir / "xcrun").write_text(f"#!/bin/bash\necho {sdk}\n")
        for tool in ("swift", "xcrun"):
            (bin_dir / tool).chmod(0o755)
        log = scratch / "swift.log"
        (scratch / "tmp").mkdir()
        env = {**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}", "FAKE_SWIFT_LOG": str(log),
               "DEVELOPER_DIR": "/Applications/Xcode_26.6.app/Contents/Developer", "RUNNER_TEMP": str(scratch / "tmp"),
               "GITHUB_REPOSITORY": "o/r", "GITHUB_API_URL": f"file://{scratch / 'api'}",
               "CMUX_TUI_PIN_BASE": "https://127.0.0.1:9/cmux-tui",
               "CMUX_TUI_TREE_FALLBACK_REMOTE": str(scratch / "no-remote"),
               # A Mac suite on any host (the lane's Linux route reads this where it has one).
               "CMUX_PACKAGE_LANE_TEST_OS": "Darwin"}
        # A fleet step: not GitHub Actions, no token, no event, no binary from the worker.
        for name in ("GITHUB_OUTPUT", "GITHUB_ACTIONS", "GITHUB_EVENT_NAME", "GH_TOKEN", "EVENT_NAME", "FULL_SUITE",
                     "CMUX_SWIFT_TEST_DEBUG_INFO", "CMUX_SWIFT_SANITIZE", "CMUX_SWIFT_SUITE_CONFIGURATION", "CI_JOB_DIR",
                     "CMUX_NEXT_TUI_TREE_PATH", "CMUX_TUI_TREE_KEY", "CMUX_TUI_TREE_PUBLISHER_SHA", "CMUX_TUI_TREE_DISPATCH",
                     "CMUX_TUI_TREE_WAIT_SECONDS", "CMUX_TUI_TREE_ACTIVE_WAIT_SECONDS", "CMUX_TUI_TREE_POLL_SECONDS",
                     "CMUX_TUI_TREE_RUN_CHECK_SECONDS", "CMUX_NEXT_TUI_BIN", "CMUX_TUI_CLIENT_LOCAL"):
            env.pop(name, None)
        clock = scratch / "clock"
        r = subprocess.run(
            ["bash", "-c", 'source "$1"; fake_clock_install "$2"; shift 2; exec bash scripts/ci/package-test-lane.sh "$@"',
             "lane", str(ROOT / "scripts/cmux-next/tests/lib/fake-clock.sh"), str(clock),
             "suite", "Packages/macOS/CmuxNext", "FooTests"],
            cwd=repo, env=env, capture_output=True, text=True, timeout=600)
        out = r.stdout + r.stderr
        waited = float((clock / "now").read_text()) - 1700000000
        if r.returncode != 0:
            failures.append(f"CmuxNext suite with an unpublished tree failed ({r.returncode}): {out[-3000:]}")
        if waited > 0 or "waiting for the same-tree" in out or "waiting on" in out:
            failures.append(f"the lane waited {waited:.0f}s for the active artifacts run: {out[-3000:]}")
        if "fetch failed; the live-daemon suites will skip" not in out:
            failures.append(f"the lane did not say its live-daemon suites skip: {out[-3000:]}")
        if "--filter FooTests" not in (log.read_text() if log.exists() else ""):
            failures.append("the suite did not run after the tree miss")
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


def main() -> int:
    scratch = Path(tempfile.mkdtemp(prefix="lane-suite-"))
    failures = []
    try:
        repo = scratch / "cmux"
        (repo / "scripts").mkdir(parents=True)
        shutil.copytree(ROOT / "scripts/ci", repo / "scripts/ci")
        (repo / "scripts/cmux-next").mkdir()
        catalogs = repo / "scripts/cmux-next/compile-string-catalogs.sh"
        catalogs.write_text(f"#!/bin/bash\necho \"compile-string-catalogs cwd=$(pwd)\" >> {scratch / 'catalogs.log'}\n")
        catalogs.chmod(0o755)
        pkg = repo / "Packages/macOS/Pkg"
        pkg.mkdir(parents=True)
        (pkg / "Package.swift").write_text("// swift-tools-version: 6.0\n")
        bin_dir = scratch / "bin"
        bin_dir.mkdir()
        (bin_dir / "swift").write_text(FAKE_SWIFT)
        (bin_dir / "swift").chmod(0o755)
        # pin_sdkroot asks xcrun for the SDK; a fake keeps the test independent of
        # the installed Xcode versions.
        sdk = scratch / "MacOSX.sdk"
        sdk.mkdir()
        (bin_dir / "xcrun").write_text(f"#!/bin/bash\necho {sdk}\n")
        (bin_dir / "xcrun").chmod(0o755)
        log = scratch / "swift.log"
        env = {**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}", "FAKE_SWIFT_LOG": str(log),
               "DEVELOPER_DIR": "/Applications/Xcode_26.6.app/Contents/Developer", "RUNNER_TEMP": str(scratch / "tmp"),
               # The macOS path, on any host (on Linux the lane runs only swift-linux-packages.txt).
               "CMUX_PACKAGE_LANE_TEST_OS": "Darwin"}
        (scratch / "tmp").mkdir()
        for name in ("GITHUB_OUTPUT", "GITHUB_ACTIONS", "EVENT_NAME", "FULL_SUITE", "CMUX_SWIFT_TEST_DEBUG_INFO",
                     "CMUX_SWIFT_SANITIZE", "CMUX_SWIFT_SUITE_CONFIGURATION", "CMUX_CI_CPU_BUDGET"):
            env.pop(name, None)

        r = run(repo, env, "suite", "Packages/macOS/Pkg", "FooTests")
        calls = log.read_text() if log.exists() else ""
        if r.returncode != 0:
            failures.append(f"suite run failed ({r.returncode}): {r.stdout}{r.stderr}")
        if "swift build --build-tests -c debug -debug-info-format none --package-path Packages/macOS/Pkg" not in calls:
            failures.append(f"no build of the package: {calls!r}")
        if "swift test -c debug -debug-info-format none --package-path Packages/macOS/Pkg --skip-build --filter FooTests" not in calls:
            failures.append(f"no filtered test run: {calls!r}")
        # swift build copies String Catalogs uncompiled; the lane compiles them into
        # <lang>.lproj tables before the tests, as cmux-next.yml does
        # (RefusalLocalizationTests and friends failed only on fleet workers).
        catalogs = (scratch / "catalogs.log").read_text() if (scratch / "catalogs.log").exists() else ""
        if "compile-string-catalogs cwd=" + str(pkg.resolve()) not in catalogs and "compile-string-catalogs cwd=" + str(pkg) not in catalogs:
            failures.append(f"string catalogs were not compiled in the package: {catalogs!r}")
        elif calls.index("--build-tests") > calls.index("--filter FooTests"):
            failures.append("the build ran after the tests")

        # The isolated native gallery still reaches Pages resources, but needs no
        # daemon binary. Verify preparation through the real suite entrypoint.
        gallery = repo / "Packages/macOS/CmuxNativeSidebarGallery"
        gallery.mkdir(parents=True)
        (gallery / "Package.swift").write_text("// swift-tools-version: 6.2\n")
        preparation = scratch / "preparation.log"
        (repo / "scripts/ci/ensure-web-bundles.sh").write_text(
            '#!/bin/bash\nprintf "web\\n" >> "$GALLERY_PREPARATION_LOG"\n')
        daemon = repo / "scripts/cmux-next/pin-cmux-tui.sh"
        daemon.write_text('#!/bin/bash\nprintf "daemon\\n" >> "$GALLERY_PREPARATION_LOG"\nexit 1\n')
        daemon.chmod(0o755)
        log.write_text("")
        r = run(repo, {**env, "GALLERY_PREPARATION_LOG": str(preparation)},
                "suite", "Packages/macOS/CmuxNativeSidebarGallery",
                "CmuxNativeSidebarGalleryTests.NativeSidebarGalleryTests")
        if r.returncode != 0:
            failures.append(f"native gallery suite failed: {r.stdout}{r.stderr}")
        prepared = preparation.read_text().splitlines() if preparation.exists() else []
        if prepared != ["web"]:
            failures.append(f"native gallery must prepare web resources only: {prepared!r}")
        if "--package-path Packages/macOS/CmuxNativeSidebarGallery --skip-build --filter" not in log.read_text():
            failures.append("native gallery did not execute its isolated package")

        # A filter that runs no test fails: an empty match is not a pass.
        log.write_text("")
        r = run(repo, {**env, "FAKE_SWIFT_NO_TESTS": "1"}, "suite", "Packages/macOS/Pkg", "FooTests")
        if r.returncode == 0:
            failures.append("a filter that ran no tests passed")

        # Several suites in one step: one build, then one `swift test` per suite, so a
        # lane's whole gate shares one cold build (coordinator, 2026-10-04: the light
        # queue held ~67 one-suite steps, each with its own 4-5 min CmuxNext build).
        # Comma lists and repeated arguments both work.
        log.write_text("")
        (scratch / "catalogs.log").unlink(missing_ok=True)
        r = run(repo, env, "suite", "Packages/macOS/Pkg", "ATests,BTests", "CTests")
        calls = log.read_text()
        if r.returncode != 0:
            failures.append(f"multi-suite run failed ({r.returncode}): {r.stdout}{r.stderr}")
        if calls.count("swift build ") != 1:
            failures.append(f"multi-suite run did not build exactly once: {calls!r}")
        for name in ("ATests", "BTests", "CTests"):
            if f"--skip-build --filter {name}\n" not in calls:
                failures.append(f"multi-suite run did not test {name}: {calls!r}")
        catalog_runs = (scratch / "catalogs.log").read_text().count("compile-string-catalogs") if (scratch / "catalogs.log").exists() else 0
        if catalog_runs != 1:
            failures.append(f"string catalogs compiled {catalog_runs} times, want once")

        # One failing suite fails the step but does not hide the suites after it, and
        # the summary names every suite with its result.
        log.write_text("")
        r = run(repo, {**env, "FAKE_SWIFT_FAIL_FILTER": "BTests"}, "suite", "Packages/macOS/Pkg", "ATests,BTests,CTests")
        calls = log.read_text()
        if r.returncode == 0:
            failures.append("a failing suite in a multi-suite step passed")
        if "--filter CTests" not in calls:
            failures.append(f"the suite after a failure did not run: {calls!r}")
        rows = {line.split()[0]: line for line in r.stdout.splitlines()
                if line.split() and line.split()[0] in ("ATests", "BTests", "CTests")}
        for name, want in (("ATests", "passed"), ("BTests", "failed"), ("CTests", "passed")):
            if want not in rows.get(name, ""):
                failures.append(f"summary row for {name} lacks {want!r}: {r.stdout!r}")
        if "1 of 3 suites failed" not in r.stdout:
            failures.append(f"no failure count in the summary: {r.stdout!r}")

        # CMUX_SWIFT_TEST_DEBUG_INFO=none (the default): the build and every suite run
        # pass -debug-info-format none (no dsymutil of the test bundle); the same flags
        # on both, or `swift test` would not find its build. dwarf is SwiftPM's default
        # and adds no flag; a sanitizer run defaults to dwarf (its reports need lines).
        for extra, want in (({"CMUX_SWIFT_TEST_DEBUG_INFO": "none"}, " -debug-info-format none "),
                            ({}, " -debug-info-format none "),
                            ({"CMUX_SWIFT_TEST_DEBUG_INFO": "dwarf"}, None),
                            ({"CMUX_SWIFT_SANITIZE": "address"}, None),
                            ({"CMUX_SWIFT_SANITIZE": "address", "CMUX_SWIFT_TEST_DEBUG_INFO": "none"}, " -debug-info-format none ")):
            value = extra
            log.write_text("")
            r = run(repo, {**env, **extra}, "suite", "Packages/macOS/Pkg", "ATests,BTests")
            calls = log.read_text().splitlines()
            if r.returncode != 0:
                failures.append(f"debug info {value}: run failed ({r.returncode}): {r.stdout}{r.stderr}")
            configured_calls = [call for call in calls if call.startswith(("swift build ", "swift test "))]
            if len(configured_calls) != 4 or sum(call.startswith("swift test list ") for call in configured_calls) != 1:
                failures.append(f"debug info {value}: want one build, one discovery and two suites: {calls!r}")
            for call in configured_calls:
                if want is not None and want not in call + " ":
                    failures.append(f"debug info {value}: {call!r} lacks {want.strip()!r}")
                if want is None and "-debug-info-format" in call:
                    failures.append(f"debug info {value}: {call!r} passes -debug-info-format")
        log.write_text("")
        r = run(repo, {**env, "CMUX_SWIFT_TEST_DEBUG_INFO": "line-tables"}, "suite", "Packages/macOS/Pkg", "ATests")
        if r.returncode != 2 or log.read_text() or "CMUX_SWIFT_TEST_DEBUG_INFO must be" not in r.stderr:
            failures.append(f"an unknown CMUX_SWIFT_TEST_DEBUG_INFO was not refused before swift (exit {r.returncode}): {r.stderr}")

        # Bad arguments are refused before any swift call.
        for args in (("suite", "Packages/macOS/Pkg"), ("suite", "../outside", "FooTests"),
                     ("suite", "Packages/macOS/Pkg", "ATests,,BTests"), ("suite", "Packages/macOS/Pkg", "ATests,"),
                     ("suite", "Packages/macOS/Pkg", "ATests\nBTests"),
                     ("suite", "Packages/macOS/Pkg", "ATests", "--skip-build"),
                     ("suite", "Packages/macOS/Missing", "FooTests"), ("suite", "Packages/macOS/Pkg", "--skip-build")):
            log.write_text("")
            r = run(repo, env, *args)
            if r.returncode != 2 or log.read_text():
                failures.append(f"{args} was not refused before swift (exit {r.returncode}): {r.stderr}")
    finally:
        shutil.rmtree(scratch, ignore_errors=True)
    check_cmux_next_tree_miss_does_not_wait(failures)
    for failure in failures:
        print("FAIL:", failure)
    if failures:
        return 1
    print("package-test-lane suite: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
