#!/usr/bin/env python3
"""Check a Gradle debug build directory before reporting an Android CI pass."""

from __future__ import annotations

import argparse
import hashlib
import xml.etree.ElementTree as ET
from pathlib import Path
from zipfile import ZipFile

MACHINES = {"arm64-v8a": 183, "x86_64": 62}
LIBRARIES = ("libcmux_mobile_ffi.so", "libcmux_mobile_link_ffi.so", "libjnidispatch.so")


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
        passed += sum(case.find("skipped") is None for case in suite.iter("testcase"))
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
    passed = tested_cases(build / "test-results/testDebugUnitTest")
    print(f"{passed} JVM tests passed. Both Rust libraries and JNA packaged for {', '.join(MACHINES)}.")
    print("Device tests compiled. Running them requires a separate emulator.")
    for artifact in (app, tests):
        with artifact.open("rb") as file:
            print(f"\n- `{artifact.name}` SHA-256 `{hashlib.file_digest(file, 'sha256').hexdigest()}`")


if __name__ == "__main__":
    main()
