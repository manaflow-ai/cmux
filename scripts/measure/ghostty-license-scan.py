#!/usr/bin/env python3
"""Measure Ghostty license discovery on a tree dominated by non-license files.

Fleet: cmux-ci run --class exclusive --measurement --os linux --ref HEAD_SHA \
    --script scripts/measure/ghostty-license-scan.py --arg BASE_SHA
Run the same comparison locally with this script and a Git base ref.
"""

import argparse
import ast
from pathlib import Path
import re
import statistics
import subprocess
import tempfile
import time


ROOT = Path(__file__).resolve().parents[2]
COLLECTOR = Path("cmux-tui/build-support/notices/ghostty/collect-ghostty-licenses.py")
PACKAGES = 90
SOURCES_PER_PACKAGE = 450


def scanner(source):
    # Exercise the production function without importing unrelated license data.
    nodes = [
        node for node in ast.parse(source).body
        if (isinstance(node, ast.FunctionDef) and node.name == "license_files")
        or (isinstance(node, ast.Assign) and any(
            isinstance(target, ast.Name) and target.id in {"LICENSE_NAME", "MAX_LICENSE_BYTES"}
            for target in node.targets
        ))
    ]
    scope = {"Path": Path, "re": re}
    exec(compile(ast.Module(nodes, []), str(COLLECTOR), "exec"), scope)
    return scope["license_files"]


def populate(root):
    wanted = []
    for index in range(PACKAGES):
        package = root / f"package-{index:03d}"
        package.mkdir()
        for source_index in range(SOURCES_PER_PACKAGE):
            (package / f"source-{source_index:03d}.zig").touch()
        license_file = package / "LICENSE"
        license_file.write_text("fixture license\n")
        wanted.append(license_file)

    (root / ".git").mkdir()
    (root / ".git" / "LICENSE").write_text("excluded\n")
    (root / "COPYING").symlink_to(wanted[0].parent, target_is_directory=True)
    (root / "license-broken").symlink_to("missing-target")
    with (root / "LICENSE-oversize").open("wb") as oversized:
        oversized.truncate(2 * 1024 * 1024 + 1)
    notice = root / "notice.txt"
    notice.symlink_to(wanted[0].relative_to(root))
    return sorted([*wanted, notice])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("base", help="trusted Git ref for the baseline collector")
    args = parser.parse_args()
    baseline = subprocess.check_output(
        ["git", "show", f"{args.base}:{COLLECTOR}"], cwd=ROOT, text=True
    )
    scans = [scanner(baseline), scanner((ROOT / COLLECTOR).read_text())]
    samples = [[], []]
    with tempfile.TemporaryDirectory(prefix="ghostty-license-scan-") as temp:
        root = Path(temp)
        expected = populate(root)
        for scan in scans:
            if scan(root) != expected:
                raise SystemExit("license discovery disagrees with the fixture")
        for pair in range(7):
            for index in (pair % 2, (pair + 1) % 2):
                started = time.perf_counter()
                result = scans[index](root)
                samples[index].append((time.perf_counter() - started) * 1000)
                if result != expected:
                    raise SystemExit("license discovery disagrees with the fixture")
    print(f"{PACKAGES * SOURCES_PER_PACKAGE:,} unrelated files, {len(expected)} expected licenses")
    for label, results in zip(("baseline", "candidate"), samples):
        print(f"{label} median {statistics.median(results):.2f} ms, samples "
              + ", ".join(f"{elapsed:.2f}" for elapsed in results))


if __name__ == "__main__":
    main()
