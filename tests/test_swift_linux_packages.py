#!/usr/bin/env python3
"""scripts/ci/swift-linux-packages.txt: the Swift packages whose suites run on Linux.

The fleet controller sends a `package-test-lane.sh suite` step to Linux only for a package this list
names, and the script on Linux runs only those packages and test targets, without an Xcode or a macOS
SDK. This test keeps the list honest:
  - every row names a package directory whose manifest declares each listed test target, and an ENV
    key the manifest reads, and every system library its build reaches has its module map;
  - .github/workflows/swift-linux-packages.yml (the receipt) runs every row through the script on
    Linux, on every change to a package, the list or the script;
  - the script, run as on Linux with an xcrun that fails, runs a listed package without it, and
    refuses an unlisted package and a filter outside the row's test targets.
"""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LIST = ROOT / "scripts/ci/swift-linux-packages.txt"
WORKFLOW = ROOT / ".github/workflows/swift-linux-packages.yml"

FAKE_SWIFT = """#!/bin/bash
case "$1 ${2:-}" in "package resolve"|"--version "*) echo "Swift version 6.2"; exit 0 ;; esac
echo "swift $* env=${CMUX_TERMINAL_CLIENT_MODEL_ONLY:-}" >> "$FAKE_SWIFT_LOG"
case "$1" in
  build) echo "Build complete!" ;;
  test)
    if [ "${2:-}" = list ]; then
      printf '%s\\n' 'ListedTests.Suite/test()' 'ListedTests.Other/test()' 'ListedTestsExtra.Suite/test()' 'ModelTests.Suite/test()'
      exit 0
    fi
    filter="${@: -1}"
    for id in 'ListedTests.Suite/test()' 'ListedTests.Other/test()' 'ListedTestsExtra.Suite/test()' 'ListedTestsXSuite/test()' 'ModelTests.Suite/test()'; do
      if printf '%s\n' "$id" | grep -Eq -- "$filter"; then echo "ran $id" >> "$FAKE_SWIFT_LOG"; fi
    done
    echo "✔ Test run with 2 tests in 1 suite passed after 0.001 seconds." ;;
esac
"""


def rows() -> list[tuple[str, list[str], list[str]]]:
    out = []
    for line in LIST.read_text().splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        parts = line.split()
        if len(parts) != 3:
            raise SystemExit(f"{LIST.name}: a row needs PACKAGE_DIR TEST_TARGETS ENV: {line!r}")
        dir_, targets, envs = parts
        out.append((dir_, targets.split(","), [] if envs == "-" else envs.split(",")))
    return out


def check_rows(failures: list[str]) -> None:
    seen = set()
    for dir_, targets, envs in rows():
        if dir_ in seen:
            failures.append(f"{dir_} is listed twice")
        seen.add(dir_)
        manifest = ROOT / dir_ / "Package.swift"
        if not (re.fullmatch(r"Packages/[A-Za-z0-9_]+/[A-Za-z0-9_]+", dir_) or dir_ == "cmux-next-ios/CmuxMobileKit") or not manifest.is_file():
            failures.append(f"{dir_}: not a package directory under Packages/")
            continue
        text = manifest.read_text()
        for target in targets:
            if not re.search(r'\.testTarget\(\s*name:\s*"' + re.escape(target) + '"', text):
                failures.append(f"{dir_}: its manifest declares no test target {target}")
        # Every target holds a test the lane's build compiles: package-test-lane.sh refuses the row before its
        # build otherwise (scripts/ci/swift_static_suites.py). #73277 took CmuxMobileDesignCoreTests out of the kit
        # and left CmuxMobileAuthTests with only `#if os(iOS)` suites; the row named both, and every listed run
        # failed there from 2026-12-03 until the row dropped them.
        static = subprocess.run([sys.executable, "-I", str(ROOT / "scripts/ci/swift_static_suites.py"), "check",
                                 str(ROOT / dir_), ",".join(targets)], capture_output=True, text=True, timeout=120)
        if static.returncode != 0:
            failures.append(f"{dir_}: a listed test target compiles no test: {static.stderr.strip()}")
        reach = manifest_reach(manifest)
        check_system_libraries(dir_, reach, failures)
        for pair in envs:
            key = pair.split("=", 1)[0]
            if not re.fullmatch(r"[A-Z_][A-Z0-9_]*=[A-Za-z0-9_.:/-]*", pair) or not any(key in m.read_text() for m in reach):
                failures.append(f"{dir_}: ENV {pair} is malformed or neither its manifest nor a `.package(path:)` one it reaches reads {key}")


SYSTEM_LIBRARY = re.compile(r"\.systemLibrary\(([^()]*(?:\([^()]*\)[^()]*)*)\)", re.S)


def check_system_libraries(dir_: str, reach: list[Path], failures: list[str]) -> None:
    """Every `.systemLibrary` target the row's build reaches has its module map in git: SwiftPM refuses the
    whole package without it ("Source files for target SQLite3 should be located under 'Sources/SQLite3'").
    #73277 deleted CmuxConversation's Sources/SQLite3 and #73745 restored the manifest's Linux block that
    declares it, so the row failed on Linux before it built (step 54d1b63a, 2026-12-05)."""
    tracked = set(subprocess.run(["git", "ls-files", "-z", "--", "*module.modulemap"], cwd=ROOT,
                                 capture_output=True, text=True, check=True).stdout.split("\0"))
    for manifest in reach:
        for args in SYSTEM_LIBRARY.findall(manifest.read_text()):
            name = re.search(r'name:\s*"([^"]+)"', args)
            path = re.search(r'path:\s*"([^"]+)"', args)
            if not name:
                continue
            folder = manifest.parent / (path.group(1) if path else f"Sources/{name.group(1)}")
            modulemap = (folder / "module.modulemap").resolve().relative_to(ROOT).as_posix()
            # A module map a build step writes (CmuxNext's LinuxAppFFI, scripts/ci/app_ffi_linux.py) is ignored there.
            generated = subprocess.run(["git", "check-ignore", "-q", "--no-index", "--", modulemap], cwd=ROOT).returncode == 0
            if modulemap not in tracked and not generated:
                failures.append(f"{dir_}: {manifest.relative_to(ROOT)} declares system library {name.group(1)}, "
                                f"and git tracks no {modulemap}")


def manifest_reach(manifest: Path) -> list[Path]:
    """The manifest and every manifest it reaches through `.package(path:)`: an ENV a dependency reads
    (CmuxAuthRuntime's Linux SQLite3 module) shapes the listed package's build too."""
    seen: list[Path] = []
    todo = [manifest.resolve()]
    while todo:
        m = todo.pop()
        if m in seen or not m.is_file():
            continue
        seen.append(m)
        for rel in re.findall(r'\.package\(\s*path:\s*"([^"]+)"', m.read_text()):
            todo.append((m.parent / rel / "Package.swift").resolve())
    return seen


def check_workflow(failures: list[str]) -> None:
    wf = WORKFLOW.read_text()
    # The Linux package workflow uses ensure-swift on plain cmux-linux runners since the fleet migration in #77235.
    for needed in ("shell: bash", "scripts/ci/swift-linux-packages.txt", "bash scripts/ci/package-test-lane.sh suite \"$dir\" \"$targets\"",
                   "bash scripts/ci/ensure-swift.sh", "'cmux-linux'"):
        if needed not in wf:
            failures.append(f"{WORKFLOW.name} lacks {needed!r}: it must run every listed package through the lane on Linux")
    # The listed group's fleet client reads the display list from this checkout with git; in the root container
    # git refuses the runner-owned workspace unless it is marked safe first, and the client then fetched from
    # GitHub per suite and sent nothing when GitHub refused (base run 47558305845).
    import yaml
    steps = yaml.safe_load(wf)["jobs"]["swift-linux-packages"]["steps"]
    fleet = next((st.get("run", "") for st in steps if st.get("id") == "fleet-suites"), "")
    safe = fleet.find('GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0="$GITHUB_WORKSPACE"')
    client = fleet.find("ci-client.py\" run")
    if safe < 0 or client < 0 or safe > client:
        failures.append(f"{WORKFLOW.name}: the fleet-suites step must export safe.directory via GIT_CONFIG_* before the client runs")
    if any("git config --global" in line.split("#", 1)[0] for line in fleet.splitlines()):
        failures.append(f"{WORKFLOW.name}: fleet-suites must not write shared ~/.gitconfig with git config --global")
    # Pushes start it from its own trigger; feat-cmux-next pull requests through pr-router.yml, whose
    # manifest (scripts/ci/pr_router.json) carries its former pull_request paths.
    import json
    routed = json.loads((ROOT / "scripts" / "ci" / "pr_router.json").read_text())["callees"].get(WORKFLOW.name, {})
    for path in ("Packages/**", "scripts/ci/swift-linux-packages.txt", "scripts/ci/package-test-lane.sh"):
        if f"- {path}" not in wf or path not in routed.get("paths", []):
            failures.append(f"{WORKFLOW.name} must run on pull requests (pr_router.json) and pushes that change {path}")


def check_script(failures: list[str]) -> None:
    lane_text = (ROOT / "scripts/ci/package-test-lane.sh").read_text()
    if 'git config --global --add safe.directory "$(pwd -P)"' not in lane_text:
        failures.append("package-test-lane.sh must trust its exact checkout path before running git")
    scratch = Path(tempfile.mkdtemp(prefix="swift-linux-packages-"))
    try:
        repo = scratch / "cmux"
        (repo / "scripts").mkdir(parents=True)
        shutil.copytree(ROOT / "scripts/ci", repo / "scripts/ci")
        for dir_ in ("Packages/Shared/Listed", "Packages/Shared/Model", "Packages/Shared/Other"):
            (repo / dir_).mkdir(parents=True)
            (repo / dir_ / "Package.swift").write_text("// swift-tools-version: 6.0\n")
        (repo / "scripts/ci/swift-linux-packages.txt").write_text(
            "Packages/Shared/Listed  ListedTests  -\nPackages/Shared/Model  ModelTests  CMUX_TERMINAL_CLIENT_MODEL_ONLY=1\n")
        bin_dir = scratch / "bin"
        bin_dir.mkdir()
        (bin_dir / "swift").write_text(FAKE_SWIFT)
        (bin_dir / "xcrun").write_text("#!/bin/bash\necho 'xcrun ran on Linux' >&2\nexit 1\n")
        for tool in ("swift", "xcrun"):
            (bin_dir / tool).chmod(0o755)
        log = scratch / "swift.log"
        (scratch / "tmp").mkdir()
        env = {**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}", "FAKE_SWIFT_LOG": str(log),
               "RUNNER_TEMP": str(scratch / "tmp"), "CMUX_PACKAGE_LANE_TEST_OS": "Linux"}
        for name in ("DEVELOPER_DIR", "SDKROOT", "CMUX_CI_XCODE_APP", "GITHUB_OUTPUT", "GITHUB_ACTIONS",
                     "CMUX_SWIFT_SANITIZE", "CMUX_SWIFT_SUITE_CONFIGURATION", "CMUX_TERMINAL_CLIENT_MODEL_ONLY"):
            env.pop(name, None)

        def lane(*args: str) -> subprocess.CompletedProcess:
            return subprocess.run(["bash", "scripts/ci/package-test-lane.sh", "suite", *args], cwd=repo, env=env,
                                  capture_output=True, text=True, timeout=120)

        r = lane("Packages/Shared/Listed", "ListedTests,ListedTests.Suite/test")
        calls = log.read_text() if log.exists() else ""
        if r.returncode != 0 or "xcrun ran" in r.stderr:
            failures.append(f"a listed package did not run on Linux without xcrun ({r.returncode}): {r.stdout[-800:]}{r.stderr[-800:]}")
        if "swift test" not in calls or "ran ListedTests.Suite/test()" not in calls or "ran ListedTests.Other/test()" not in calls:
            failures.append(f"a listed package's suites did not run: {calls}")
        if "ran ListedTestsExtra" in calls or "ran ListedTestsX" in calls:
            failures.append(f"a filter reached a target off the list (an unanchored or unescaped --filter): {calls}")
        log.unlink(missing_ok=True)
        r = lane("Packages/Shared/Model", "ModelTests")
        if r.returncode != 0 or "env=1" not in (log.read_text() if log.exists() else ""):
            failures.append(f"a row's ENV did not reach swift ({r.returncode}): {r.stderr[-800:]}")
        log.unlink(missing_ok=True)
        r = lane("Packages/Shared/Other", "OtherTests")
        if r.returncode != 2 or log.exists() or "is not in scripts/ci/swift-linux-packages.txt" not in r.stderr:
            failures.append(f"an unlisted package ran on Linux ({r.returncode}): {r.stderr[-800:]}")
        r = lane("Packages/Shared/Listed", "ListedTests,KitTests")
        if r.returncode != 2 or log.exists() or "names none of" not in r.stderr:
            failures.append(f"a filter outside the row's test targets ran on Linux ({r.returncode}): {r.stderr[-800:]}")
        for regex in ("ListedTests.Suite|ModelTests", "ListedTests.*", "ListedTests(Extra)?", "ListedTests\\.Suite"):
            r = lane("Packages/Shared/Listed", regex)
            if r.returncode != 2 or log.exists():
                failures.append(f"a regex filter {regex!r} ran on Linux ({r.returncode}): {r.stderr[-400:]}")
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


def check_mac_fallback_args(failures: list[str]) -> None:
    """The mac-fallback job's fleet submission, run with a stand-in client: a `whole` row with no test filter sends
    no empty --arg. The controller refuses one (HTTP 400 `arg "" is not allowed`), so before 2026-12-05 every such
    row (CmuxConnectivityTelemetry, CmuxMobileKit) failed before it was sent and the run went red on the fallback
    itself (run 47550391938).

    Every --arg also matches the controller's ci-step arg pattern (build-fleet ci_step.go ciStepArgPattern): the
    stack-auth group's filter has `|`, `[` and `*`, and the controller refused that row outright (HTTP 400 `invalid
    ci-step: arg "RefreshLifecycleTests|..."`, run 49118674528). The rerun script decodes it back to the same filter.

    A base push's rows ask the fleet's base-verdict class, a pull request's keep pr. At pr, every row of every base
    run from 2026-12-12 20:11Z on sat "still queued after 30 min" behind the fleet's ci-step backlog and ended exit
    124 having run nothing (runs 49020702995 to 49124718186)."""
    import base64
    import json
    import yaml

    workflow = yaml.safe_load(WORKFLOW.read_text())
    job = workflow["jobs"]["mac-fallback"]
    stack_filter = next((row.get("test_filter") for row in workflow["jobs"]["swift-linux-packages"]["strategy"]["matrix"]["include"]
                         if row.get("group") == "stack-auth"), None) or "RefreshLifecycleTests"
    step = next((st for st in job["steps"] if st.get("name") == "Rerun the Linux failures on a fleet Mac"), None)
    if step is None:
        failures.append(f"{WORKFLOW.name}: mac-fallback has no 'Rerun the Linux failures on a fleet Mac' step")
        return
    scratch = Path(tempfile.mkdtemp(prefix="swift-mac-fallback-"))
    try:
        (scratch / "scripts/ci").mkdir(parents=True)
        shutil.copy(ROOT / "scripts/ci/timeout.sh", scratch / "scripts/ci/timeout.sh")
        # The step judges each row with mac_fallback_row.py (passed, failed or no-runner); without it every row reads failed.
        shutil.copy(ROOT / "scripts/ci/mac_fallback_row.py", scratch / "scripts/ci/mac_fallback_row.py")
        # The fetch writes a client that records its arguments, one JSON line per submission.
        (scratch / "scripts/ci/fleet_client_fetch.py").write_text(
            "import pathlib, sys\n"
            "d = pathlib.Path(sys.argv[2]); d.mkdir(parents=True, exist_ok=True)\n"
            "(d / 'ci-client.py').write_text('import json, os, sys\\n'\n"
            "    'open(os.environ[\"FAKE_CLIENT_LOG\"], \"a\").write(json.dumps(sys.argv[1:]) + \"\\\\n\")\\n')\n")
        (scratch / "handed").mkdir()
        (scratch / "handed/linux-failed-x.tsv").write_text(
            "whole\tPackages/Shared/Nothing\t\n"
            f"whole\tvendor/stack-auth-swift-sdk-prerelease\t{stack_filter}\n"
            "suite\tPackages/Shared/Listed\tListedTests\n")
        log = scratch / "client.log"
        env = {**os.environ, "FAKE_CLIENT_LOG": str(log), "RUNNER_TEMP": str(scratch / "tmp"),
               "GITHUB_STEP_SUMMARY": str(scratch / "summary.md"), "JOB_STARTED_AT": str(int(time.time())),
               "JOB_MINUTES": "40", "HEAD_SHA": "0" * 40, "CONTROLLER": "http://controller.invalid",
               "CMUX_CI_CONTROLLER": "http://controller.invalid"}
        (scratch / "tmp").mkdir()
        sent_by_event = {}
        for event in ("push", "pull_request"):
            log.unlink(missing_ok=True)
            r = subprocess.run(["bash", "-uo", "pipefail", "-c", step["run"]], cwd=scratch,
                               env={**env, "EVENT_NAME": event}, capture_output=True, text=True, timeout=120)
            sent_by_event[event] = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
        for event, want in (("push", "base-verdict"), ("pull_request", "pr")):
            for argv in sent_by_event[event]:
                got = argv[argv.index("--priority") + 1] if "--priority" in argv else None
                if got != want:
                    failures.append(f"mac-fallback on a {event} asked --priority {got}, not {want}: {argv}")
        sent = sent_by_event["pull_request"]
        if r.returncode != 0 or len(sent) != 3:
            failures.append(f"mac-fallback sent {len(sent)} of 3 rows (exit {r.returncode}): {r.stdout[-600:]}{r.stderr[-600:]}")
        for argv in sent:
            args = [a.split("=", 1)[1] for a in argv if a.startswith("--arg=")]
            if "" in args:
                failures.append(f"mac-fallback sent an empty --arg, which the controller refuses: {argv}")
            bad = [a for a in args if not re.fullmatch(r"[A-Za-z0-9._/@+=,:-]+", a) or ".." in a.split("/")]
            if bad:
                failures.append(f"mac-fallback sent an --arg the controller refuses (ciStepArgPattern): {bad}")
            if args[1:2] == ["vendor/stack-auth-swift-sdk-prerelease"]:
                extra = args[2] if len(args) > 2 else ""
                decoded = subprocess.run(["bash", "-c", 'eval "$(sed -n "/^# decode-extra-begin/,/^# decode-extra-end/p" '
                                          '"$0")"; printf %s "$extra"', str(ROOT / "scripts/ci/swift-mac-fallback-rerun.sh")],
                                         env={**os.environ, "extra": extra}, capture_output=True, text=True).stdout
                if decoded != stack_filter:
                    failures.append(f"mac-fallback's stack-auth filter reads back as {decoded!r}, not {stack_filter!r}: {argv}")
            if args[1:2] == ["Packages/Shared/Nothing"] and args != ["whole", "Packages/Shared/Nothing"]:
                failures.append(f"mac-fallback sent a filterless row with more than its kind and package: {argv}")
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


def check_listed_fleet_priority(failures: list[str]) -> None:
    """The listed group's fleet suites, run with a stand-in client: a base push asks the fleet's base-verdict
    class, a pull request keeps pr. At pr, base runs' listed suites sat "still queued after 10/20/30 min (class
    light)" behind the pull request backlog and ended exit 124 having run nothing (run 49140765464 at ce643ef6),
    so each base run held the workflow's concurrency group for about an hour while every newer push replaced the
    one pending run, which then ended cancelled with no jobs (runs 49141611474 to 49147332816)."""
    import json
    import yaml

    job = yaml.safe_load(WORKFLOW.read_text())["jobs"]["swift-linux-packages"]
    step = next((st for st in job["steps"] if st.get("id") == "fleet-suites"), None)
    if step is None:
        failures.append(f"{WORKFLOW.name}: the listed group has no fleet-suites step")
        return
    if "EVENT_NAME" not in (step.get("env") or {}):
        failures.append(f"{WORKFLOW.name}: the fleet-suites step has no EVENT_NAME, so it cannot tell a base push")
    scratch = Path(tempfile.mkdtemp(prefix="swift-listed-fleet-"))
    try:
        (scratch / "scripts/ci").mkdir(parents=True)
        shutil.copy(ROOT / "scripts/ci/timeout.sh", scratch / "scripts/ci/timeout.sh")
        (scratch / "scripts/ci/swift-linux-packages.txt").write_text("Packages/Shared/Listed ListedTests\n")
        (scratch / "client").mkdir()
        (scratch / "client/ci-client.py").write_text(
            "import json, os, sys\n"
            "fd = os.open(os.environ['FAKE_CLIENT_LOG'], os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)\n"
            "try:\n"
            "    os.write(fd, (json.dumps(sys.argv[1:]) + '\\n').encode())\n"
            "finally:\n"
            "    os.close(fd)\n")
        (scratch / "tmp").mkdir()
        log = scratch / "client.log"
        env = {**os.environ, "FAKE_CLIENT_LOG": str(log), "RUNNER_TEMP": str(scratch / "tmp"), "HOME": str(scratch),
               "GITHUB_STEP_SUMMARY": str(scratch / "summary.md"), "GITHUB_WORKSPACE": str(scratch),
               "JOB_STARTED_AT": str(int(time.time())), "JOB_MINUTES": "45", "HEAD_SHA": "0" * 40,
               "CLIENT": str(scratch / "client"), "LISTED_ROWS": "*", "CMUX_CI_CONTROLLER": "http://controller.invalid"}
        for event, want in (("push", "base-verdict"), ("pull_request", "pr")):
            log.unlink(missing_ok=True)
            r = subprocess.run(["bash", "-uo", "pipefail", "-c", step["run"]], cwd=scratch,
                               env={**env, "EVENT_NAME": event}, capture_output=True, text=True, timeout=120)
            sent = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
            if r.returncode != 0 or len(sent) != 1:
                failures.append(f"fleet-suites on a {event} sent {len(sent)} of 1 suites (exit {r.returncode}): "
                                f"{r.stdout[-600:]}{r.stderr[-600:]}")
            for argv in sent:
                got = argv[argv.index("--priority") + 1] if "--priority" in argv else None
                if got != want:
                    failures.append(f"fleet-suites on a {event} asked --priority {got}, not {want}: {argv}")
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


def check_listed_sharding(failures: list[str]) -> None:
    """The listed group is sharded into 3 balanced matrix legs covering 100% of swift-linux-packages.txt
    with zero duplicates and zero omissions, placing CmuxNext and CmuxMobileKit in different shards, and
    preserving per-package .build cleanliness when one package in a shard hands off to the Mac fallback."""
    import json
    import yaml

    job = yaml.safe_load(WORKFLOW.read_text())["jobs"]["swift-linux-packages"]
    matrix = job["strategy"]["matrix"]["include"]
    listed_entries = [row for row in matrix if row.get("group") == "listed"]
    if [(r.get("shard"), r.get("shard_total")) for r in listed_entries] != [(1, 3), (2, 3), (3, 3)]:
        failures.append(f"{WORKFLOW.name}: listed group must declare 3 shards (1..3 of 3), got {listed_entries}")
        return
    fleet_step = next((st for st in job["steps"] if st.get("id") == "fleet-suites"), None)
    local_step = next((st for st in job["steps"] if st.get("name") == "package-test-lane.sh suite, every listed package"), None)
    if fleet_step is None or local_step is None:
        failures.append(f"{WORKFLOW.name}: missing fleet-suites or local listed step")
        return

    expected_dirs = [dir_.rstrip("/") for dir_, _, _ in rows()]
    scratch = Path(tempfile.mkdtemp(prefix="swift-listed-shards-"))
    try:
        (scratch / "scripts/ci").mkdir(parents=True)
        shutil.copy(LIST, scratch / "scripts/ci/swift-linux-packages.txt")
        (scratch / "client").mkdir()
        (scratch / "client/ci-client.py").write_text(
            "import json, os, sys\n"
            "fd = os.open(os.environ['FAKE_CLIENT_LOG'], os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)\n"
            "try:\n"
            "    os.write(fd, (json.dumps(sys.argv[1:]) + '\\n').encode())\n"
            "finally:\n"
            "    os.close(fd)\n")
        (scratch / "scripts/ci/package-test-lane.sh").write_text(
            "#!/bin/bash\n"
            "set -euo pipefail\n"
            "pkg=\"$2\"\n"
            "echo \"$pkg\" >> \"$FAKE_LANE_LOG\"\n"
            "mkdir -p \"$pkg/.build\"\n"
            "echo built > \"$pkg/.build/stamp\"\n"
            "if [ \"$pkg\" = \"${FAIL_PKG:-}\" ]; then exit 1; fi\n"
        )
        (scratch / "scripts/ci/package-test-lane.sh").chmod(0o755)
        (scratch / "tmp").mkdir()

        # 1) Fleet-suites sharding over the full list.
        fleet_by_shard: dict[int, list[str]] = {}
        for shard in (1, 2, 3):
            log = scratch / f"fleet-{shard}.log"
            tmp = scratch / f"tmp-fleet-{shard}"
            tmp.mkdir()
            env = {**os.environ, "FAKE_CLIENT_LOG": str(log), "RUNNER_TEMP": str(tmp), "HOME": str(scratch),
                   "GITHUB_STEP_SUMMARY": str(scratch / f"fleet-summary-{shard}.md"), "GITHUB_WORKSPACE": str(scratch),
                   "JOB_STARTED_AT": str(int(time.time())), "JOB_MINUTES": "45", "HEAD_SHA": "0" * 40,
                   "CLIENT": str(scratch / "client"), "LISTED_ROWS": "*", "EVENT_NAME": "push",
                   "SHARD_INDEX": str(shard), "SHARD_TOTAL": "3", "CMUX_CI_CONTROLLER": "http://controller.invalid"}
            r = subprocess.run(["bash", "-uo", "pipefail", "-c", fleet_step["run"]], cwd=scratch,
                               env=env, capture_output=True, text=True, timeout=120)
            if r.returncode != 0:
                failures.append(f"fleet-suites shard {shard}/3 failed ({r.returncode}): {r.stdout[-400:]}{r.stderr[-400:]}")
                return
            sent = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
            fleet_by_shard[shard] = [argv[argv.index("--arg=suite") + 1].split("=", 1)[1].rstrip("/") for argv in sent]

        all_fleet = [p for shard in (1, 2, 3) for p in fleet_by_shard[shard]]
        if len(all_fleet) != len(set(all_fleet)) or set(all_fleet) != set(expected_dirs):
            failures.append(f"fleet-suites shards do not cleanly partition {LIST.name}: "
                            f"missing={set(expected_dirs) - set(all_fleet)}, extra={set(all_fleet) - set(expected_dirs)}")
        counts = [len(fleet_by_shard[s]) for s in (1, 2, 3)]
        if max(counts) - min(counts) > 1:
            failures.append(f"fleet-suites shards are unbalanced: {counts}")
        cmuxnext_shard = next((s for s, ps in fleet_by_shard.items() if "Packages/macOS/CmuxNext" in ps), None)
        mobilekit_shard = next((s for s, ps in fleet_by_shard.items() if "cmux-next-ios/CmuxMobileKit" in ps), None)
        if cmuxnext_shard is not None and cmuxnext_shard == mobilekit_shard:
            failures.append(f"CmuxNext and CmuxMobileKit landed in the same shard ({cmuxnext_shard})")

        # 2) Local listed sharding + clean .build preservation when one package hands off to Mac fallback.
        local_by_shard: dict[int, list[str]] = {}
        fail_pkg = sorted(fleet_by_shard[1])[0]
        for shard in (1, 2, 3):
            log = scratch / f"local-{shard}.log"
            tmp = scratch / f"tmp-local-{shard}"
            tmp.mkdir()
            env = {**os.environ, "FAKE_LANE_LOG": str(log), "RUNNER_TEMP": str(tmp),
                   "LISTED_ROWS": "*", "MAC_FALLBACK": "1", "FAIL_PKG": fail_pkg if shard == 1 else "",
                   "SHARD_INDEX": str(shard), "SHARD_TOTAL": "3"}
            r = subprocess.run(["bash", "-euo", "pipefail", "-c", local_step["run"]], cwd=scratch,
                               env=env, capture_output=True, text=True, timeout=120)
            if r.returncode != 0:
                failures.append(f"local listed shard {shard}/3 failed ({r.returncode}): {r.stdout[-400:]}{r.stderr[-400:]}")
                return
            local_by_shard[shard] = [line.rstrip("/") for line in log.read_text().splitlines()] if log.exists() else []
            if shard == 1:
                passed = (tmp / "linux-passed.txt").read_text().splitlines() if (tmp / "linux-passed.txt").exists() else []
                failed_tsv = (tmp / "linux-failed.tsv").read_text() if (tmp / "linux-failed.tsv").exists() else ""
                if fail_pkg in passed or fail_pkg not in failed_tsv:
                    failures.append(f"failed package {fail_pkg} misclassified: passed={passed}, failed={failed_tsv!r}")
                if (scratch / fail_pkg / ".build").exists():
                    failures.append(f"failed package {fail_pkg} kept its .build directory after failing")
                for sibling in local_by_shard[1]:
                    if sibling != fail_pkg and (sibling not in passed or not (scratch / sibling / ".build/stamp").is_file()):
                        failures.append(f"passing sibling {sibling} lost its .build or passed record")

        all_local = [p for shard in (1, 2, 3) for p in local_by_shard[shard]]
        if len(all_local) != len(set(all_local)) or len(all_fleet) != len(set(all_fleet)):
            failures.append(f"duplicate packages in shard assignment: local={local_by_shard}, fleet={fleet_by_shard}")
        if {s: sorted(ps) for s, ps in local_by_shard.items()} != {s: sorted(ps) for s, ps in fleet_by_shard.items()}:
            failures.append("local listed shard assignment differs from fleet-suites shard assignment")

        # 3) Partial PR LISTED_ROWS runs only in the row's assigned shard and exits 0 in the other two.
        target_pkg = "Packages/Shared/CmuxEgress"
        pr_hits = []
        for shard in (1, 2, 3):
            log = scratch / f"pr-fleet-{shard}.log"
            tmp = scratch / f"tmp-pr-{shard}"
            tmp.mkdir()
            env = {**os.environ, "FAKE_CLIENT_LOG": str(log), "RUNNER_TEMP": str(tmp), "HOME": str(scratch),
                   "GITHUB_STEP_SUMMARY": str(scratch / f"pr-summary-{shard}.md"), "GITHUB_WORKSPACE": str(scratch),
                   "JOB_STARTED_AT": str(int(time.time())), "JOB_MINUTES": "45", "HEAD_SHA": "0" * 40,
                   "CLIENT": str(scratch / "client"), "LISTED_ROWS": target_pkg, "EVENT_NAME": "pull_request",
                   "SHARD_INDEX": str(shard), "SHARD_TOTAL": "3", "CMUX_CI_CONTROLLER": "http://controller.invalid"}
            r = subprocess.run(["bash", "-uo", "pipefail", "-c", fleet_step["run"]], cwd=scratch,
                               env=env, capture_output=True, text=True, timeout=120)
            if r.returncode != 0:
                failures.append(f"PR fleet-suites shard {shard}/3 failed ({r.returncode}): {r.stdout[-400:]}{r.stderr[-400:]}")
            elif log.exists() and log.read_text().strip():
                pr_hits.append(shard)
        if len(pr_hits) != 1:
            failures.append(f"PR LISTED_ROWS={target_pkg} should hit exactly 1 shard, hit {pr_hits}")
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


def main() -> int:
    failures: list[str] = []
    check_rows(failures)
    check_workflow(failures)
    check_script(failures)
    check_mac_fallback_args(failures)
    check_listed_fleet_priority(failures)
    check_listed_sharding(failures)
    for f in failures:
        print(f"FAIL: {f}")
    if failures:
        return 1
    print(f"swift-linux-packages: ok ({len(rows())} packages)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
