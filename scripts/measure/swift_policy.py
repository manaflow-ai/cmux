#!/usr/bin/env python3
"""One exclusive bench job. Without the explicit fleet argument, just print the plan."""
from __future__ import annotations

import json
import os
import platform
import plistlib
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PACKAGE = ROOT / "Packages/macOS/CmuxNext"
OUT = "artifacts/swift-policy/report.json"
ARMS = ("speed-absent", "size-absent", "size-disabled", "speed-disabled")
# Williams order balances position and first-order carryover across four rounds.
ORDER = ((0, 1, 3, 2), (1, 2, 0, 3), (2, 3, 1, 0), (3, 0, 2, 1))


def plan():
    for round_id, order in enumerate(ORDER):
        for index in order:
            arm = ARMS[index]
            compiled = arm.endswith("disabled")
            yield dict(arm=arm, round=round_id, compiled=compiled,
                       bundle="com.cmuxterm.app.rc.swift-policy." + arm,
                       flags=["-Osize" if arm.startswith("size") else "-O"] +
                             (["-DCMUX_BLOCKING_CHECKS"] if compiled else []))


def command(*args, **kwargs):
    return subprocess.check_output(args, text=True, **kwargs).strip()


def prepare(root):
    pins = json.loads((PACKAGE / "Package.resolved").read_text())["pins"]
    revision = next(p["state"]["revision"] for p in pins if p["identity"] == "swift-atomics")
    shutil.copytree(PACKAGE / "Sources/CmuxNextCompat", root / "Sources/CmuxNextCompat")
    (root / "Sources/Probe").mkdir()
    shutil.copyfile(ROOT / "scripts/measure/swift-policy.swift", root / "Sources/Probe/Probe.swift")
    (root / "Package.swift").write_text(f"""// swift-tools-version: 6.2
import PackageDescription
let package = Package(name: "PolicyFixture", platforms: [.macOS(.v14)], dependencies: [
    .package(url: "https://github.com/apple/swift-atomics.git", revision: "{revision}")
], targets: [
    .target(name: "CmuxNextCompat", dependencies: [.product(name: "Atomics", package: "swift-atomics")],
            swiftSettings: [.enableUpcomingFeature("NonisolatedNonsendingByDefault"),
                            .enableUpcomingFeature("InferIsolatedConformances"),
                            .enableUpcomingFeature("ExistentialAny"),
                            .enableUpcomingFeature("InternalImportsByDefault")]),
    .executableTarget(name: "Probe", dependencies: ["CmuxNextCompat"])
])
""")
    return revision


def verify_compilation(log, item):
    """Check the driver commands emitted by swift build -v. Fail closed on a missing clean receipt."""
    observed = set()
    for line in log.splitlines():
        tokens = line.split()
        if not tokens or tokens[0].split("/")[-1] != "swiftc" or "-module-name" not in tokens:
            continue
        module = tokens[tokens.index("-module-name") + 1]
        if module not in ("Probe", "CmuxNextCompat"):
            continue
        levels = [t for t in tokens if t in ("-O", "-Osize", "-Onone", "-Ounchecked")]
        defines = [t[2:] for t in tokens if t.startswith("-D")]
        defines += [t for previous, t in zip(tokens, tokens[1:]) if previous == "-D"]
        if (levels[-1:] != item["flags"][:1] or ("CMUX_BLOCKING_CHECKS" in defines) != item["compiled"]
                or "DEBUG" in defines or "CMUX_BENCH_HOOKS" in defines):
            raise ValueError(f"unexpected compiler configuration for {module}")
        observed.add(module)
    if observed != ({"Probe", "CmuxNextCompat"} if item["round"] == 0 else set()):
        raise ValueError(f"unexpected modules in clean or warm build: {observed}")
    return sorted(observed)


def measure(root, item):
    lane = root / item["arm"]
    lane.mkdir(exist_ok=True)
    env = dict(os.environ, SWIFTPM_MODULECACHE_OVERRIDE=str(lane / "modules"),
               CLANG_MODULE_CACHE_PATH=str(lane / "clang"), SWIFTPM_MAX_CONCURRENT_OPERATIONS="2")
    swift = ["xcrun", "swift", "build", "--package-path", root, "--scratch-path", lane / "build",
             "-v", "-c", "release", "--jobs", "2", "--product", "Probe", "--disable-automatic-resolution"]
    for flag in [*item["flags"], "-num-threads", "2"]:
        swift.extend(["-Xswiftc", flag])
    if item["round"] == 0:
        # Exclude network resolution and dependency checkout from clean timing.
        command("xcrun", "swift", "package", "--package-path", root, "--scratch-path", lane / "build",
                "resolve", env=env, timeout=90)
    start = time.monotonic()
    log = command(*swift, env=env, timeout=240, stderr=subprocess.STDOUT)
    build_ms = (time.monotonic() - start) * 1000
    modules = verify_compilation(log, item)
    app = lane / "Probe.app"
    binary = app / "Contents/MacOS/Probe"
    binary.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(lane / "build/release/Probe", binary)
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps(dict(
        CFBundleExecutable="Probe", CFBundleIdentifier=item["bundle"], CFBundlePackageType="APPL")))
    start_ns = time.monotonic_ns()
    result = json.loads(command(binary, item["bundle"], env=env, timeout=12))
    if result["bundle"] != item["bundle"] or result["compiled"] is not item["compiled"] or result["active"]:
        raise ValueError("unexpected detector or bundle identity")
    result.update(item, modules=modules, build_ms=build_ms, binary_bytes=binary.stat().st_size,
                  app_bytes=sum(f.stat().st_size for f in app.rglob("*") if f.is_file()),
                  window_ms=(result.pop("first_ns") - start_ns) / 1e6)
    return result


def main():
    if sys.argv[1:] in ([], ["--plan"]):
        print(json.dumps(list(plan()), indent=2))
        return
    job = os.environ.get("CMUX_CI_JOB_ID")
    if sys.argv[1:] != ["--fleet"] or not job or sys.platform != "darwin":
        raise SystemExit("requires the fleet bench worker")
    sha = command("git", "rev-parse", "HEAD", cwd=ROOT)
    out = ROOT / OUT
    out.parent.mkdir(parents=True, exist_ok=True)
    report = dict(sha=sha, job=job, chip=command("sysctl", "-n", "machdep.cpu.brand_string"),
                  os=platform.mac_ver()[0], swift=command("xcrun", "swift", "--version"),
                  sdk=command("xcrun", "--show-sdk-version"), samples=[])
    with tempfile.TemporaryDirectory(prefix="swift-policy-") as tmp:
        root = Path(tmp)
        if shutil.disk_usage(root).free < 8 * 1024**3 or os.getloadavg()[0] > 4:
            raise SystemExit("insufficient idle capacity")
        report["atomics"] = prepare(root)
        for item in plan():
            report["samples"].append(measure(root, item))
            print(item["arm"], item["round"], flush=True)
    out.write_text(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
