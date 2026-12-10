#!/usr/bin/env python3
"""Put Xcode's test-injection library where an xctestrun manifest says the test host has it.

Xcode 27.2 writes a hosted test target's testing DYLD_INSERT_LIBRARIES as
``__TESTHOST__/Contents/Frameworks/libXCTestBundleInject.dylib``: the library is
expected inside the app. The build-for-testing product does not carry it (the app-host
products CI moves between machines hold no XCTest library at all), so the app exits in
dyld ("inserted dylib ... could not be loaded") before the test runner connects, and
every app-host test run fails without running a test. Earlier Xcodes did not name a
copy inside the host.

For each target in the manifest whose testing environment names the library inside its
host, copy the active Xcode's own copy (Platforms/MacOSX.platform/Developer/usr/lib) into
that host when it is missing. A host that already has one is left alone, and a manifest
that does not name it changes nothing.

    stage_xctest_bundle_inject.py XCTESTRUN DEVELOPER_DIR
"""

from __future__ import annotations

import plistlib
import shutil
import sys
from pathlib import Path

LIBRARY = "libXCTestBundleInject.dylib"
HOST_COPY = f"__TESTHOST__/Contents/Frameworks/{LIBRARY}"
PLATFORM_COPY = Path("Platforms/MacOSX.platform/Developer/usr/lib") / LIBRARY


def targets(value):
    """Every test target in a classic or TestConfigurations manifest."""
    if isinstance(value, dict):
        if "TestBundlePath" in value:
            yield value
        for item in value.values():
            yield from targets(item)
    elif isinstance(value, list):
        for item in value:
            yield from targets(item)


def hosts_needing_library(manifest: Path) -> list[Path]:
    """The test hosts whose testing environment inserts the library from inside the host."""
    root = manifest.parent
    hosts: list[Path] = []
    for target in targets(plistlib.loads(manifest.read_bytes())):
        inserted = (target.get("TestingEnvironmentVariables") or {}).get("DYLD_INSERT_LIBRARIES", "")
        host = target.get("TestHostPath", "")
        if HOST_COPY not in inserted.split(":") or not host.startswith("__TESTROOT__/"):
            continue
        path = root / host.removeprefix("__TESTROOT__/")
        if path not in hosts:
            hosts.append(path)
    return hosts


def stage(manifest: Path, developer: Path) -> list[Path]:
    """Copy the library into each host that needs it and lacks it; return what was written."""
    source = developer / PLATFORM_COPY
    written: list[Path] = []
    for host in hosts_needing_library(manifest):
        destination = host / "Contents" / "Frameworks" / LIBRARY
        if destination.exists() or not host.is_dir():
            continue
        if not source.is_file():
            raise FileNotFoundError(f"{manifest.name} needs {LIBRARY} in its test host, and {source} is missing")
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(source, destination)
        written.append(destination)
    return written


def main(argv: list[str]) -> int:
    if len(argv) != 3:
        print(__doc__.strip().splitlines()[-1].strip(), file=sys.stderr)
        return 2
    for path in stage(Path(argv[1]), Path(argv[2])):
        print(f"Staged {LIBRARY} into {path.parent}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
