#!/usr/bin/env python3
"""Paths only the nightly's Xcode build compiles, and whether a pull request compile producer covers each.

cmux-next/compile is a Linux SwiftPM build. It never runs the Xcode project's script phases (pbxproj shellScript),
which compile Objective-C++ (the CEF shim, build-cef-shim.sh), so a change under such a path went red first in the
nightly signer (#66874) and later left land-judge on compile_missing forever, because the one check it accepts
("cef shim compile", cmux-next-cef-shim-compile.yml) was not started for the head (cmux#72697, 2026-12-10).

This is the detector for that class (cmuxterm-hq docs/handbook/compile-missing-no-producer.md, cause 7):
  nightly_only_compile_paths.py            print the nightly-only set, the producers, and every uncovered path
  nightly_only_compile_paths.py --check    exit 1 when a nightly-only path is outside a producer's `affects`

The set is what the producer's own step reads (PRODUCER_ROOTS and every script they name, followed through the
scripts directory by file name) plus the compiled source directories (COMPILED_DIRS). The producer is the router
callee marked `gate_producer` in scripts/ci/pr_router.json. The phase scripts the project runs (PHASES) that no
producer covers are listed as information: they run in the nightly's Xcode build and in the fleet's Release
compile (check-release-compile.sh, unsigned), whose pass land-judge also accepts.
"""
from __future__ import annotations

import fnmatch
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PROJECT = ROOT / "cmux.xcodeproj/project.pbxproj"
ROUTER = ROOT / "scripts/ci/pr_router.json"
SCRIPTS = ROOT / "scripts/cmux-next"
# What the shim producer's step runs: the Embed CEF phase's two compile inputs and the step itself.
PRODUCER_ROOTS = ("scripts/cmux-next/ensure-cef.sh", "scripts/cmux-next/build-cef-shim.sh",
                  "scripts/cmux-next/cef-shim-compile-step.sh")
# Source directories those scripts compile (the shim, and its C ABI header the Swift side imports).
COMPILED_DIRS = ("Packages/macOS/CmuxNext/CEFShim/**",
                 "Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/CEF/Shim/cmux_cef_shim.h")
EXTRA_INPUTS = ("scripts/cmux-next/cef-manifest.json",)  # the engine pin ensure-cef.sh reads
# A script run or sourced by name: "$SCRIPT_DIR/x.sh", "$REPO_ROOT/scripts/cmux-next/x.sh", scripts/cmux-next/x.sh.
NAMED = re.compile(r"(?:\$\{?(?:SCRIPT_DIR|script_dir|here|HERE)\}?|scripts/cmux-next)/((?:lib/)?[\w.-]+\.(?:sh|py))")


def phase_scripts() -> list[str]:
    """The scripts/ files the project's shell script phases run, sorted."""
    text = PROJECT.read_text(encoding="utf-8")
    found: set[str] = set()
    for line in text.splitlines():
        if "shellScript = " not in line:
            continue
        for name in re.findall(r"scripts/[\w./-]+\.(?:sh|py)", line):
            found.add(name)
    return sorted(found)


def closure(roots: tuple[str, ...]) -> list[str]:
    """ROOTS and every script in scripts/cmux-next they name, through the files they name in turn."""
    seen: dict[str, None] = {}
    todo = list(roots)
    while todo:
        rel = todo.pop()
        if rel in seen or not (ROOT / rel).is_file():
            continue
        seen[rel] = None
        code = "\n".join(l for l in (ROOT / rel).read_text(encoding="utf-8", errors="replace").splitlines()
                         if not l.lstrip().startswith("#"))
        for name in NAMED.findall(code):
            candidate = f"scripts/cmux-next/{name}"
            if (ROOT / candidate).is_file():
                todo.append(candidate)
    return sorted(seen)


def nightly_only() -> list[str]:
    """The paths only the nightly's Xcode build compiles, as files and globs."""
    return sorted({*closure(PRODUCER_ROOTS), *COMPILED_DIRS, *EXTRA_INPUTS})


def producers() -> dict[str, dict]:
    config = json.loads(ROUTER.read_text(encoding="utf-8"))["callees"]
    return {name: cfg for name, cfg in config.items() if cfg.get("gate_producer")}


def covered(path: str, globs: list[str]) -> bool:
    """Whether PATH (a file or a glob of the set) is inside GLOBS."""
    probe = path.replace("**", "x")
    return any(fnmatch.fnmatch(probe, g.replace("**", "*")) or probe == g for g in globs)


def uncovered() -> list[str]:
    """Nightly-only paths outside the `affects` of every gate producer; all of them when there is none."""
    globs: list[str] = []
    for cfg in producers().values():
        globs.extend(cfg.get("affects") or [])
    return [p for p in nightly_only() if not covered(p, globs)]


def main(argv: list[str]) -> int:
    only = nightly_only()
    prods = producers()
    gaps = uncovered()
    print(f"nightly-only compile paths: {len(only)}")
    for p in only:
        print(f"  {'GAP ' if p in gaps else 'ok  '}{p}")
    print(f"gate producers: {', '.join(prods) or 'NONE'}")
    globs = [g for cfg in prods.values() for g in cfg.get("affects") or []]
    loose = [p for p in phase_scripts() if not covered(p, globs) and p not in only]
    print(f"project phase scripts no producer covers (the Release compile's, not a gate): {len(loose)}")
    for p in loose:
        print(f"  info {p}")
    if "--check" in argv and gaps:
        print(f"FAIL: {len(gaps)} nightly-only path(s) no PR-time producer starts for", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
