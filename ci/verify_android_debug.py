#!/usr/bin/env python3
"""Check a Gradle debug build directory before reporting an Android CI pass."""

from __future__ import annotations

import argparse
import hashlib
import re
import xml.etree.ElementTree as ET
from pathlib import Path
from zipfile import ZipFile

MACHINES = {"arm64-v8a": 183, "x86_64": 62}
LIBRARIES = ("libcmux_mobile_ffi.so", "libcmux_mobile_link_ffi.so", "libjnidispatch.so")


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
    build = parser.parse_args().build
    apks = build / "outputs/apk"
    app = apks / "debug/app-debug.apk"
    tests = apks / "androidTest/debug/app-debug-androidTest.apk"
    verify_apk(app)
    verify_apk(tests, instrumentation=True)
    project = build.resolve().parents[1]
    swift = project.parent / "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLinkFFI/CmuxMobileLinkFFI.swift"
    kotlin = project / ".generated/link-ffi/kotlin/uniffi/cmux_mobile_link_ffi/cmux_mobile_link_ffi.kt"
    matched = verify_link_contract(swift.read_text(), kotlin.read_text())
    print(f"Swift and Kotlin match on the UniFFI contract version and {matched} mobile-link API checksums.")
    passed = tested_cases(build / "test-results/testDebugUnitTest")
    print(f"{passed} JVM tests passed. Both Rust libraries and JNA packaged for {', '.join(MACHINES)}.")
    print("Device tests compiled. Running them requires a separate emulator.")
    for artifact in (app, tests):
        with artifact.open("rb") as file:
            print(f"\n- `{artifact.name}` SHA-256 `{hashlib.file_digest(file, 'sha256').hexdigest()}`")


if __name__ == "__main__":
    main()
