#!/usr/bin/env python3
"""Check assembled cmux APKs and the matching test results."""

from __future__ import annotations

import argparse
import hashlib
import os
import re
import shutil
import subprocess
import sys
import xml.etree.ElementTree as ET
from pathlib import Path
from zipfile import ZipFile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "cmux-next-android/scripts"))
from dev_target import ANDROID, LAUNCHERS, NAMESPACE as PACKAGE, verify_manifest  # noqa: E402,F401

MACHINES = {"arm64-v8a": 183, "x86_64": 62}
LIBRARIES = ("libcmux_mobile_ffi.so", "libcmux_mobile_link_ffi.so", "libjnidispatch.so")
DEBUG_COMMANDS = (b".DEBUG_SWITCH", b".DEBUG_REVIEW", b"cmux.switch.v1:", b"cmux.review.v1:", b"cmux-review-")
DEMO_ASSETS = {"assets/scenes.json", "assets/simulator-demo.avc"}


def link_contract(source: str) -> tuple[int, dict[str, int]]:
    """Read UniFFI's own startup checks. Kotlin stores the same u16 as a Short."""
    versions = re.findall(r"\bbindings_contract_version\s*=\s*(\d+)\s*$", source, re.M)
    checks = re.findall(
        r"\buniffi_cmux_mobile_link_ffi_checksum_(\w+)\(\)\s*!=\s*(\d+)(?:\.toShort\(\))?\s*\)", source,
    )
    if len(versions) != 1 or not checks:
        raise ValueError("Missing generated mobile-link UniFFI version or API checksums")
    apis = {name: int(value) for name, value in checks}
    if len(apis) != len(checks):
        raise ValueError("Duplicate mobile-link UniFFI checksum")
    return int(versions[0]), apis


def verify_link_contract(swift: str, kotlin: str) -> int:
    swift_version, ios = link_contract(swift)
    kotlin_version, android = link_contract(kotlin)
    if swift_version != kotlin_version:
        raise ValueError("Swift and Kotlin use different mobile-link UniFFI contract versions")
    changed = sorted(name for name in ios.keys() | android.keys() if ios.get(name) != android.get(name))
    if changed:
        raise ValueError(f"Regenerate Swift and Kotlin from the same mobile-link crate. API drift: {changed}")
    return len(ios)


def verify_apk(apk: Path, *, instrumentation: bool = False) -> None:
    with ZipFile(apk) as archive:
        files = {file.filename for file in archive.infolist() if file.file_size}
        required = {"AndroidManifest.xml", "classes.dex"}
        if not instrumentation:
            required.update({"assets/ghostty-vt.wasm", "assets/THIRD_PARTY_LICENSES.md"})
        missing = required - files
        if missing:
            raise ValueError(f"{apk} lacks {sorted(missing)}")
        if instrumentation:
            return
        for abi, machine in MACHINES.items():
            for name in LIBRARIES:
                path = f"lib/{abi}/{name}"
                if path not in files:
                    raise ValueError(f"{apk} lacks {path}")
                with archive.open(path) as lib:
                    header = lib.read(20)
                if header[:6] != b"\x7fELF\x02\x01" or header[18:20] != machine.to_bytes(2, "little"):
                    raise ValueError(f"{apk} has a wrong or invalid ABI for {path}")


def release_tour_paths(apk: Path) -> list[tuple[str, str]]:
    """AAPT2 shortens release paths to e.g. res/1N.jpg. Resolve the actual drawables."""
    aapt = Path(os.environ["ANDROID_HOME"]) / "build-tools/35.0.0/aapt2"
    table = subprocess.run([aapt, "dump", "resources", apk], capture_output=True, text=True,
                           stdin=subprocess.DEVNULL, timeout=90, check=True).stdout
    paths = []
    for resource in re.split(r"(?m)^ *resource ", table)[1:]:
        header, _, values = resource.partition("\n")
        name = re.fullmatch(r"\S+ drawable/(onboarding_\w+)", header)
        if not name:
            continue
        # A second configuration could override the verified shot on some devices.
        file = re.fullmatch(r"\(nodpi(?:-v4)?\) \(file\) (res/\S+).*", values.strip())
        if not file:
            raise ValueError(f"Unexpected Android screenshot configurations for {name[1]}")
        paths.append((name[1] + Path(file[1]).suffix, file[1]))
    return paths


def verify_tour_images(apk: Path, *, release: bool = False) -> None:
    """Verify both appearances in the built APK, including resource overlays."""
    drawables = Path(__file__).resolve().parents[1] / "cmux-next-android/app/src/main/res/drawable-nodpi"
    expected = {f"onboarding_{scene}_{theme}.jpg"
                for scene in ("terminal", "agent", "chief", "browser", "pushes")
                for theme in ("dark", "light")}
    with ZipFile(apk) as archive:
        shots = release_tour_paths(apk) if release else [
            (Path(path).name, path) for path in archive.namelist()
            if re.fullmatch(r"res/drawable[^/]*/onboarding_[^/]+", path)]
        if len(shots) != len(expected) or {name for name, _ in shots} != expected:
            raise ValueError("Missing or unexpected Android onboarding screenshots")
        for name, path in shots:
            if archive.read(path) != (drawables / name).read_bytes():
                raise ValueError(f"{name} ({path}) differs from the Android capture")


def verify_variant(apk: Path, *, release: bool) -> None:
    """Check every DEX, so moving a receiver into a secondary file cannot hide it."""
    found = set()
    with ZipFile(apk) as archive:
        assets = DEMO_ASSETS.intersection(archive.namelist())
        if (release and assets) or (not release and assets != DEMO_ASSETS):
            raise ValueError("Demo assets belong only in debug APKs")
        for file in archive.infolist():
            if re.fullmatch(r"classes(?:[0-9]+)?\.dex", file.filename):
                data = archive.read(file)
                found.update(marker for marker in DEBUG_COMMANDS if marker in data)
                if release and (b"dev:android-parity" in data or b"cmux-mobile-api-dev." in data):
                    raise ValueError("Development backend in release DEX")
    if (release and found) or (not release and found != set(DEBUG_COMMANDS)):
        raise ValueError("Developer broadcasts and review FIFO belong only in debug DEX")


def verify_release_config(config: str) -> None:
    for field, expected in (("CMUX_BUILD_SPACE", "null"), ("IDENTITY_PUBLIC_KEY", '""'),
                            ("BUILD_TYPE", '"release"'), ("DEBUG", "false")):
        if not re.search(r"\b" + field + r"\s*=\s*" + re.escape(expected) + r"\s*;", config):
            raise ValueError(f"Unexpected release BuildConfig.{field}")


def verify_isolation(build: Path, app: Path, release: Path) -> None:
    sdk = Path(os.environ["ANDROID_HOME"])
    analyzer = sdk / "cmdline-tools/latest/bin/apkanalyzer"
    if not analyzer.is_file():
        analyzer = Path(shutil.which("apkanalyzer") or analyzer)
    verify_release_config((build / "generated/source/buildConfig/release/dev/cmux/android/BuildConfig.java").read_text())
    for apk, is_release in ((app, False), (release, True)):
        manifest = subprocess.run([analyzer, "manifest", "print", apk], capture_output=True, text=True,
                                  stdin=subprocess.DEVNULL, timeout=90, check=True)
        verify_manifest(manifest.stdout, release=is_release)
        verify_variant(apk, release=is_release)


def tested_cases(results: Path) -> int:
    passed = 0
    for report in results.glob("TEST-*.xml"):
        suite = ET.parse(report).getroot()
        if (int(suite.get("failures", 0)) or int(suite.get("errors", 0))
                or suite.find(".//failure") is not None or suite.find(".//error") is not None):
            raise ValueError(f"Failed JVM tests in {report}")
        for case in suite.iter("testcase"):
            status = case.get("status", "run").lower()
            if status in ("failed", "failure", "error"):
                raise ValueError(f"Failed JVM tests in {report}")
            if status in ("run", "passed", "pass", "success") and case.find("skipped") is None:
                passed += 1
    if not passed:
        raise ValueError(f"No JVM tests ran under {results}")
    return passed


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("build", type=Path, help="cmux-next-android/app/build")
    parser.add_argument("--require-release", action="store_true", help="Also verify packaged release isolation")
    args = parser.parse_args()
    build = args.build
    apks = build / "outputs/apk"
    app = apks / "debug/app-debug.apk"
    tests = apks / "androidTest/debug/app-debug-androidTest.apk"
    verify_apk(app)
    verify_tour_images(app)
    verify_apk(tests, instrumentation=True)
    artifacts = [app, tests]
    if args.require_release:
        release = apks / "release/app-release-unsigned.apk"
        verify_apk(release)
        verify_tour_images(release, release=True)
        verify_isolation(build, app, release)
        artifacts.append(release)
        print("Debug and unsigned release APKs passed the manifest, build space and DEX isolation checks.")
    project = build.resolve().parents[1]
    swift = project.parent / "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLinkFFI/CmuxMobileLinkFFI.swift"
    kotlin = project / ".generated/link-ffi/kotlin/uniffi/cmux_mobile_link_ffi/cmux_mobile_link_ffi.kt"
    matched = verify_link_contract(swift.read_text(), kotlin.read_text())
    print(f"Swift and Kotlin match on the UniFFI contract version and {matched} mobile-link API checksums.")
    passed = tested_cases(build / "test-results/testDebugUnitTest")
    print(f"{passed} JVM tests passed. Both Rust libraries and JNA packaged for {', '.join(MACHINES)}.")
    print("Instrumentation APK compiled. A device pass requires a separate instrumentation result.")
    for artifact in artifacts:
        with artifact.open("rb") as file:
            print(f"\n- `{artifact.name}` SHA-256 `{hashlib.file_digest(file, 'sha256').hexdigest()}`")


if __name__ == "__main__":
    main()
