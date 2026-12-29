#!/usr/bin/env python3
"""Run one test filter against an already built SwiftPM test bundle, as `swift test` does.

`swift test --skip-build --filter F` on macOS (SwiftPM 6.3, Xcode 26.6) loads
the package graph, opens .build/build.db, and then runs two processes in the
package directory:

1. XCTest: `xctest -XCTest <every XCTest case matching F, comma-joined> <bundle>`
   with SWIFT_TESTING_ENABLED=0;
2. Swift Testing: `swiftpm-testing-helper --test-bundle-path <binary> --filter F
   <binary> --testing-library swift-testing`, which filters by itself.

Both get DYLD_FRAMEWORK_PATH and DYLD_LIBRARY_PATH for the macOS platform's
developer frameworks (Testing.framework and XCTest live there), and the
`swift` shim's SDKROOT. This script runs the same two processes with the same
environment, without the SwiftPM process, so parallel suites never contend for
build.db. It skips a phase that matches no test: SwiftPM would run it with no
test (the helper then exits 69).

SwiftPM 6.3 links every test target into one bundle (<Package>PackageTests.xctest).
SwiftPM 6.4 (Xcode 27) builds one bundle per test target, named after it
(CmuxNextActionsTests.xctest). Pass every bundle with --bundle; with more than
one, each selected test runs from the bundle named after its module (the part
of `Module.Suite/test` before the first dot), one phase pair per bundle.

Both phases also load Xcode's Main Thread Checker (libMainThreadChecker.dylib through
DYLD_INSERT_LIBRARIES, as Xcode's scheme diagnostics do): an AppKit or UIKit call off the main
thread prints "Main Thread Checker: UI API called on a background thread" with its backtrace.
CMUX_MAIN_THREAD_CHECKER picks the mode: "crash" (default) also sets MTC_CRASH_ON_REPORT=1 so
the test process stops at the call and its suite fails, "report" prints only, "off" loads
nothing. Crash is the default since the first full report-mode run (tip bc010d814e4, 8 shards,
2026-10-25) logged 0 reports: a new report now fails its suite at the line that made it. AppKit off the main thread is a crash class in cmux-next (#24760: an NSAlert built off
main); the checker names the call in the suite that makes it.

Exit status follows `swift test`: 0 when every phase passed, 1 when a phase
failed or crashed ("Exited with unexpected signal code N", as SwiftPM prints),
1 when the filter matches no test.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import json
import os
import plistlib
import re
import signal
import subprocess
import sys
import tempfile
from pathlib import Path


def read_tests(path: Path) -> list[str]:
    return [line.strip() for line in path.read_text(encoding="utf-8").splitlines() if line.strip()]


def prepend(value: str, existing: str | None) -> str:
    return f"{value}:{existing}" if existing else value


MAIN_THREAD_CHECKER_MODES = ("report", "crash", "off")


def main_thread_checker(platform: str) -> Path | None:
    """Xcode's libMainThreadChecker.dylib for the platform path's Xcode, or None when it has none."""
    dylib = Path(platform).parents[1] / "usr" / "lib" / "libMainThreadChecker.dylib"
    return dylib if dylib.is_file() else None


def _scratch_roots_for_bundles(bundles: list[Path]) -> list[Path]:
    """Locate SwiftPM scratch dirs (containing `artifacts/`) above built `.xctest` bundles."""
    roots: list[Path] = []
    seen: set[Path] = set()
    for bundle in bundles:
        for parent in bundle.parents:
            if (parent / "artifacts").is_dir():
                if parent not in seen:
                    seen.add(parent)
                    roots.append(parent)
                break
            if parent.name == ".build":
                break
    return roots


def _iter_xcframework_info_plists(artifacts: Path) -> list[Path]:
    """Find `*.xcframework/Info.plist` under `artifacts` without descending into `.xcframework`
    or `.framework`/`.dSYM` bundle interiors (avoids thousands of stat/readdir syscalls per suite)."""
    found: list[Path] = []
    stack: list[Path] = [artifacts]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as entries:
                for entry in entries:
                    if not entry.is_dir(follow_symlinks=True):
                        continue
                    name = entry.name
                    if name.endswith(".xcframework"):
                        plist = Path(entry.path) / "Info.plist"
                        if plist.is_file():
                            found.append(plist)
                        continue
                    if name.endswith((".framework", ".dSYM", ".app", ".xctest")):
                        continue
                    stack.append(Path(entry.path))
        except OSError:
            continue
    found.sort()
    return found


def _xcframework_macos_framework_dirs(bundles: list[Path]) -> list[str]:
    """Return macOS `.framework` slice parent dirs from `<scratch>/artifacts/**/*.xcframework`."""
    dirs: list[str] = []
    seen: set[str] = set()
    for scratch in _scratch_roots_for_bundles(bundles):
        artifacts = scratch / "artifacts"
        for info_plist in _iter_xcframework_info_plists(artifacts):
            try:
                data = plistlib.loads(info_plist.read_bytes())
            except (OSError, plistlib.InvalidFileException, ValueError):
                continue
            libs = data.get("AvailableLibraries")
            if not isinstance(libs, list):
                continue
            xcf_dir = info_plist.parent
            for lib in libs:
                if not isinstance(lib, dict):
                    continue
                if lib.get("SupportedPlatform") != "macos":
                    continue
                if lib.get("SupportedPlatformVariant"):
                    continue
                lib_id = lib.get("LibraryIdentifier")
                lib_path = lib.get("LibraryPath")
                if not isinstance(lib_id, str) or not isinstance(lib_path, str):
                    continue
                if not lib_path.endswith(".framework"):
                    continue
                slice_dir = xcf_dir / lib_id
                if (slice_dir / lib_path).is_dir():
                    s = str(slice_dir)
                    if s not in seen:
                        seen.add(s)
                        dirs.append(s)
    return dirs


def _bundle_framework_dirs(bundles: list[Path]) -> list[str]:
    """Return built product directories (`bin_path` and `PackageFrameworks`) for `--bundle`s."""
    dirs: list[str] = []
    seen: set[str] = set()
    for bundle in bundles:
        for candidate in (bundle.parent, bundle.parent / "PackageFrameworks"):
            if candidate.is_dir():
                s = str(candidate)
                if s not in seen:
                    seen.add(s)
                    dirs.append(s)
    return dirs


def phase_environment(args: argparse.Namespace, xctest: bool, include_checker: bool = True) -> dict[str, str]:
    env = os.environ.copy()
    mode = env.get("CMUX_MAIN_THREAD_CHECKER") or "crash"
    checker = main_thread_checker(args.platform) if (include_checker and mode != "off") else None
    if checker:
        env["DYLD_INSERT_LIBRARIES"] = prepend(str(checker), env.get("DYLD_INSERT_LIBRARIES"))
        # MainThreadCheckerLoadedTests checks the checker is in the test process when this is set.
        env["CMUX_MAIN_THREAD_CHECKER_EXPECTED"] = "1"
        if mode == "crash":
            env["MTC_CRASH_ON_REPORT"] = "1"
    developer = Path(args.platform) / "Developer"
    bundle_paths = [Path(p) for p in (getattr(args, "bundle", None) or ())]
    fw_parts = [
        *_bundle_framework_dirs(bundle_paths),
        f"{developer}/Library/Frameworks",
        f"{developer}/Library/PrivateFrameworks",
        *_xcframework_macos_framework_dirs(bundle_paths),
    ]
    env["DYLD_FRAMEWORK_PATH"] = prepend(
        ":".join(fw_parts),
        env.get("DYLD_FRAMEWORK_PATH"),
    )
    env["DYLD_LIBRARY_PATH"] = prepend(f"{developer}/usr/lib", env.get("DYLD_LIBRARY_PATH"))
    if args.sdk:
        env.setdefault("SDKROOT", args.sdk)
    if xctest:
        env["SWIFT_TESTING_ENABLED"] = "0"
    else:
        env.pop("SWIFT_TESTING_ENABLED", None)
    return env


def _collect_xctest_cases(node: dict, out: list[str]) -> None:
    children = node.get("tests")
    if not isinstance(children, list):
        return
    suite_name = node.get("name", "")
    for child in children:
        if not isinstance(child, dict):
            continue
        if isinstance(child.get("tests"), list):
            _collect_xctest_cases(child, out)
        elif suite_name and child.get("name"):
            out.append(f"{suite_name}/{child['name']}")


def _list_bundle_workers(bundle_count: int) -> int:
    if bundle_count <= 1:
        return 1
    budget = os.environ.get("CMUX_CI_CPU_BUDGET", "")
    if budget.isdigit() and int(budget) > 0:
        cap = int(budget)
    else:
        cap = os.cpu_count() or 4
    return max(1, min(bundle_count, cap, 8))


def _list_bundle_xctest(
    idx: int,
    bundle: Path,
    xctest_helper: str,
    env: dict[str, str],
    tmp: str,
) -> tuple[int, str, list[str], int, str]:
    json_out = Path(tmp) / f"xctest-{idx}.json"
    xc = subprocess.run(
        [xctest_helper, str(bundle), str(json_out)],
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    if xc.returncode != 0:
        return idx, "xctest", [], xc.returncode, (xc.stdout or "") + (xc.stderr or "")
    xc_cases: list[str] = []
    if json_out.is_file():
        _collect_xctest_cases(json.loads(json_out.read_text(encoding="utf-8")), xc_cases)
    return idx, "xctest", xc_cases, 0, ""


def _list_bundle_swift_testing(
    idx: int,
    binary: Path,
    helper: str,
    env: dict[str, str],
) -> tuple[int, str, list[str], int, str]:
    st = subprocess.run(
        [
            helper,
            "--test-bundle-path",
            str(binary),
            "--list-tests",
            str(binary),
            "--testing-library",
            "swift-testing",
        ],
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    # Swift Testing exits 69 (EX_UNAVAILABLE) when a bundle holds only XCTest cases.
    if st.returncode == 0:
        st_cases = [line.strip() for line in st.stdout.splitlines() if line.strip()]
        return idx, "swift-testing", st_cases, 0, ""
    if st.returncode == 69:
        return idx, "swift-testing", [], 0, ""
    return idx, "swift-testing", [], st.returncode, (st.stdout or "") + (st.stderr or "")


def list_bundles(args: argparse.Namespace) -> int:
    """Discover XCTest and Swift Testing cases in the built --bundle(s) without loading unbuilt targets."""
    bundles = [Path(path) for path in args.bundle]
    binaries: list[Path] = []
    for bundle in bundles:
        if not bundle.is_dir():
            print(f"error: built .xctest bundle not found: {bundle}", file=sys.stderr, flush=True)
            return 1
        binary = bundle / "Contents" / "MacOS" / bundle.stem
        if not binary.is_file():
            print(f"error: test bundle binary not found: {binary}", file=sys.stderr, flush=True)
            return 1
        binaries.append(binary)
    env = phase_environment(args, xctest=False, include_checker=False)
    xctest_cases: list[str] = []
    swift_cases: list[str] = []
    # Run xctest-helper and swiftpm-testing-helper concurrently across all bundles
    # (capped by CMUX_CI_CPU_BUDGET / 8) so even 1-2 bundle runs overlap both dyld loads.
    task_count = len(bundles) * (2 if args.xctest_helper else 1)
    workers = _list_bundle_workers(task_count)
    with tempfile.TemporaryDirectory(prefix="swift-bundle-list-") as tmp:
        if workers == 1:
            results = []
            for idx, (bundle, binary) in enumerate(zip(bundles, binaries)):
                if args.xctest_helper:
                    results.append(_list_bundle_xctest(idx, bundle, args.xctest_helper, env, tmp))
                results.append(_list_bundle_swift_testing(idx, binary, args.helper, env))
        else:
            with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
                futures = []
                for idx, (bundle, binary) in enumerate(zip(bundles, binaries)):
                    if args.xctest_helper:
                        futures.append(pool.submit(_list_bundle_xctest, idx, bundle, args.xctest_helper, env, tmp))
                    futures.append(pool.submit(_list_bundle_swift_testing, idx, binary, args.helper, env))
                results = [fut.result() for fut in futures]
    # Report errors deterministically in bundle order (xctest before swift-testing per bundle).
    by_bundle: dict[int, dict[str, tuple[list[str], int, str]]] = {i: {} for i in range(len(bundles))}
    for idx, kind, cases, rc, err_text in results:
        by_bundle[idx][kind] = (cases, rc, err_text)
    for idx in range(len(bundles)):
        for kind in ("xctest", "swift-testing"):
            entry = by_bundle[idx].get(kind)
            if entry is None:
                continue
            cases, rc, err_text = entry
            if rc != 0:
                if err_text:
                    sys.stderr.write(err_text)
                    sys.stderr.flush()
                return rc
            if kind == "xctest":
                xctest_cases.extend(cases)
            else:
                swift_cases.extend(cases)
    all_cases = xctest_cases + swift_cases
    if args.xctest_out:
        args.xctest_out.write_text(("\n".join(xctest_cases) + "\n") if xctest_cases else "", encoding="utf-8")
    if args.out:
        args.out.write_text(("\n".join(all_cases) + "\n") if all_cases else "", encoding="utf-8")
    else:
        for line in all_cases:
            print(line)
    return 0


def _list_linux_xctest(binary: Path, env: dict[str, str]) -> tuple[list[str], int, str]:
    xc = subprocess.run(
        [str(binary), "--dump-tests-json"],
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    if xc.returncode != 0:
        return [], xc.returncode, (xc.stdout or "") + (xc.stderr or "")
    raw = (xc.stdout or "").strip()
    if not raw:
        return [], 0, ""
    try:
        data = json.loads(raw)
    except ValueError as err:
        return [], 1, f"error: invalid --dump-tests-json output from {binary}: {err}\n"
    xc_cases: list[str] = []
    _collect_xctest_cases(data, xc_cases)
    return xc_cases, 0, ""


def _list_linux_swift_testing(binary: Path, env: dict[str, str]) -> tuple[list[str], int, str]:
    st = subprocess.run(
        [str(binary), "--testing-library", "swift-testing", "--list-tests"],
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    if st.returncode == 0:
        return [line.strip() for line in st.stdout.splitlines() if line.strip()], 0, ""
    if st.returncode == 69:
        return [], 0, ""
    return [], st.returncode, (st.stdout or "") + (st.stderr or "")


def list_linux_binary(args: argparse.Namespace) -> int:
    """Discover XCTest and Swift Testing cases directly from a built Linux *PackageTests.xctest binary."""
    binary = Path(args.linux_binary).resolve()
    if not binary.is_file():
        print(f"error: Linux test binary not found: {binary}", file=sys.stderr, flush=True)
        return 1
    env = os.environ.copy()
    env.pop("SWIFT_TESTING_ENABLED", None)
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        f_xc = pool.submit(_list_linux_xctest, binary, env)
        f_st = pool.submit(_list_linux_swift_testing, binary, env)
        xc_cases, xc_rc, xc_err = f_xc.result()
        st_cases, st_rc, st_err = f_st.result()
    for rc, err_text in ((xc_rc, xc_err), (st_rc, st_err)):
        if rc != 0:
            if err_text:
                sys.stderr.write(err_text)
                sys.stderr.flush()
            return rc
    all_cases = xc_cases + st_cases
    if args.xctest_out:
        args.xctest_out.write_text(("\n".join(xc_cases) + "\n") if xc_cases else "", encoding="utf-8")
    if args.out:
        args.out.write_text(("\n".join(all_cases) + "\n") if all_cases else "", encoding="utf-8")
    else:
        for line in all_cases:
            print(line)
    return 0


def run_linux_binary(args: argparse.Namespace) -> int:
    """Run one test filter directly against a built Linux *PackageTests.xctest binary without SwiftPM planning."""
    binary = Path(args.linux_binary).resolve()
    if not binary.is_file():
        print(f"error: Linux test binary not found: {binary}", file=sys.stderr, flush=True)
        return 1
    pattern = re.compile(args.filter)
    xctest_names = read_tests(args.xctest_tests)
    xctest_set = set(xctest_names)
    xctest_selected = [name for name in xctest_names if pattern.search(name)]
    swift_selected = [
        name for name in read_tests(args.tests) if name not in xctest_set and pattern.search(name)
    ]
    if not xctest_selected and not swift_selected:
        print(f"error: no test matches --filter {args.filter}", flush=True)
        return 1
    status = 0
    if xctest_selected:
        xc_env = os.environ.copy()
        xc_env["SWIFT_TESTING_ENABLED"] = "0"
        status |= run_phase([str(binary), ",".join(xctest_selected)], xc_env, args.cwd)
    if swift_selected:
        st_env = os.environ.copy()
        st_env.pop("SWIFT_TESTING_ENABLED", None)
        status |= run_phase(
            [str(binary), "--testing-library", "swift-testing", "--filter", args.filter],
            st_env,
            args.cwd,
        )
    return status


def run_phase(command: list[str], env: dict[str, str], cwd: str) -> int:
    sys.stdout.flush()
    status = subprocess.run(command, env=env, cwd=cwd, stdin=subprocess.DEVNULL, check=False).returncode
    if status < 0:
        print(f"error: Exited with unexpected signal code {-status}", flush=True)
        return 1
    return 0 if status == 0 else 1


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n", 1)[0])
    parser.add_argument(
        "--bundle",
        default=[],
        action="append",
        help="a built .xctest bundle (repeat for one bundle per test target)",
    )
    parser.add_argument(
        "--linux-binary",
        default="",
        help="built Linux *PackageTests.xctest ELF binary (bypasses SwiftPM planning on Linux)",
    )
    parser.add_argument("--list", action="store_true", help="discover tests in --bundle(s) instead of running them")
    parser.add_argument("--xctest-helper", default="", help="path of swiftpm-xctest-helper (with --list)")
    parser.add_argument("--out", type=Path, default=None, help="write all discovered tests here (with --list)")
    parser.add_argument("--xctest-out", type=Path, default=None, help="write discovered XCTest tests here (with --list)")
    parser.add_argument("--xctest", default="", help="path of xctest (xcrun --find xctest)")
    parser.add_argument("--helper", default="", help="path of swiftpm-testing-helper")
    parser.add_argument("--platform", default="", help="xcrun --sdk macosx --show-sdk-platform-path")
    parser.add_argument("--sdk", default="", help="xcrun --sdk macosx --show-sdk-path (SDKROOT default)")
    parser.add_argument("--tests", type=Path, default=None, help="`swift test list` output")
    parser.add_argument(
        "--xctest-tests", type=Path, default=None, help="`swift test list --disable-swift-testing` output"
    )
    parser.add_argument("--cwd", default="", help="the package directory")
    parser.add_argument("--filter", default="")
    args = parser.parse_args(argv)
    if args.linux_binary:
        if args.list:
            return list_linux_binary(args)
        for flag, val in (("--tests", args.tests), ("--xctest-tests", args.xctest_tests),
                          ("--cwd", args.cwd), ("--filter", args.filter)):
            if not val:
                parser.error(f"{flag} is required with --linux-binary unless --list is set")
        return run_linux_binary(args)
    for flag, val in (("--bundle", args.bundle), ("--helper", args.helper), ("--platform", args.platform)):
        if not val:
            parser.error(f"{flag} is required unless --linux-binary is set")
    if args.list:
        return list_bundles(args)
    for flag, val in (("--xctest", args.xctest), ("--tests", args.tests), ("--xctest-tests", args.xctest_tests),
                      ("--cwd", args.cwd), ("--filter", args.filter)):
        if not val:
            parser.error(f"{flag} is required unless --list is set")
    mode = os.environ.get("CMUX_MAIN_THREAD_CHECKER") or "crash"
    if mode not in MAIN_THREAD_CHECKER_MODES:
        print(f"error: CMUX_MAIN_THREAD_CHECKER must be one of {', '.join(MAIN_THREAD_CHECKER_MODES)} (got {mode!r})",
              flush=True)
        return 2
    if mode != "off" and main_thread_checker(args.platform) is None:
        print(f"warning: no libMainThreadChecker.dylib under {args.platform}; suites run without the Main Thread Checker",
              flush=True)

    pattern = re.compile(args.filter)
    xctest_names = read_tests(args.xctest_tests)
    xctest_set = set(xctest_names)
    xctest_selected = [name for name in xctest_names if pattern.search(name)]
    swift_selected = [
        name for name in read_tests(args.tests) if name not in xctest_set and pattern.search(name)
    ]
    if not xctest_selected and not swift_selected:
        print(f"error: no test matches --filter {args.filter}", flush=True)
        return 1

    bundles = [Path(path) for path in args.bundle]
    by_module = {bundle.stem: bundle for bundle in bundles}

    def bundle_for(name: str) -> Path | None:
        if len(bundles) == 1:
            return bundles[0]
        return by_module.get(name.split(".", 1)[0])

    # Bundle order follows --bundle, so the phases run in a stable order.
    groups: dict[Path, tuple[list[str], list[str]]] = {bundle: ([], []) for bundle in bundles}
    for kind, names in ((0, xctest_selected), (1, swift_selected)):
        for name in names:
            bundle = bundle_for(name)
            if bundle is None:
                print(f"error: no built .xctest bundle for test {name}", flush=True)
                return 1
            groups[bundle][kind].append(name)

    status = 0
    for bundle, (xctests, swift_tests) in groups.items():
        binary = bundle / "Contents" / "MacOS" / bundle.stem
        if xctests:
            status |= run_phase(
                [args.xctest, "-XCTest", ",".join(xctests), str(bundle)],
                phase_environment(args, xctest=True),
                args.cwd,
            )
        if swift_tests:
            status |= run_phase(
                [
                    args.helper,
                    "--test-bundle-path",
                    str(binary),
                    "--filter",
                    args.filter,
                    str(binary),
                    "--testing-library",
                    "swift-testing",
                ],
                phase_environment(args, xctest=False),
                args.cwd,
            )
    return status


if __name__ == "__main__":
    signal.signal(signal.SIGPIPE, signal.SIG_DFL)
    raise SystemExit(main())
