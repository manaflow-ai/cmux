#!/usr/bin/env python3
"""A per-test-class coverage map for Swift, and the shadow selection a pull request would make from it (CMUX-1164).

Nightly, on feat-cmux-next, each SwiftPM test class runs alone with `swift test --enable-code-coverage --filter
CLASS`; the run's llvm-cov JSON (`swift test --show-codecov-path`, or `llvm-cov export -format=text`) records the
source files that class executed. `ingest` folds those files into one map: class -> the repo-relative .swift files
with a covered line. A pull request then maps its changed .swift files to the classes whose coverage holds them.

Shadow mode: nothing selects what runs. `select` prints the classes, `report` writes the job summary: selected
against all classes, and every class that failed in the full run but was not selected. A changed .swift file the map
has never seen (new, or covered by no class) is `unmapped`; so is any non-Swift input to a package (Package.swift,
resources): those select the whole package, because coverage cannot see them.

  swift_coverage_map.py ingest --dir DIR --out MAP        DIR/PACKAGE__CLASS.json, one per class run
  swift_coverage_map.py select --map MAP --paths FILE     JSON: classes, `-only-testing:` args, unmapped paths
  swift_coverage_map.py report --map MAP --paths FILE [--failed FILE]   Markdown for $GITHUB_STEP_SUMMARY
"""
from __future__ import annotations

import argparse
import json
import posixpath
import sys
from pathlib import Path

WHOLE_PACKAGE = ("Package.swift", "Package.resolved")


def files_with_coverage(doc: dict, root: str) -> set[str]:
    """Covered source files of one run. Reads llvm-cov export (data[].files[]) and xccov (targets[].files[])."""
    out: set[str] = set()

    def keep(path: str, covered: bool) -> None:
        if not covered or not path.endswith(".swift"):
            return
        if root and root in path:
            path = path[path.index(root):]
        if "/.build/" in path or "/Tests/" in path or path.startswith("Tests/"):
            return
        out.add(path)

    for d in doc.get("data", []):
        for f in d.get("files", []):
            keep(f.get("filename", ""), f.get("summary", {}).get("lines", {}).get("covered", 0) > 0)
    for t in doc.get("targets", []):
        for f in t.get("files", []):
            keep(f.get("path", ""), f.get("coveredLines", 0) > 0)
    return out


def ingest(directory: Path) -> dict:
    classes: dict[str, list[str]] = {}
    for f in sorted(directory.glob("*.json")):
        package, _, cls = f.stem.partition("__")
        pkg_root = package.replace("::", "/")
        classes[f"{pkg_root}::{cls}"] = sorted(files_with_coverage(json.loads(f.read_text()), pkg_root))
    return {"classes": classes}


def package_of(path: str) -> str | None:
    parts = path.split("/")
    for i, p in enumerate(parts):
        if p == "Sources" and i > 0:
            return "/".join(parts[:i])
    if posixpath.basename(path) in WHOLE_PACKAGE:
        return posixpath.dirname(path)
    return None


def select(cmap: dict, changed: list[str]) -> dict:
    classes = cmap["classes"]
    seen = {f for fs in classes.values() for f in fs}
    picked: dict[str, str] = {}
    unmapped: list[str] = []
    for c in sorted(set(changed)):
        if posixpath.basename(c) in WHOLE_PACKAGE or (not c.endswith(".swift") and "/Sources/" in c):
            pkg = package_of(c)
            hit = [k for k in classes if pkg and k.startswith(pkg + "::")]
            for k in hit:
                picked.setdefault(k, f"{c}: a non-Swift input to the package")
            if not hit:
                unmapped.append(c)
        elif c.endswith(".swift") and "/Tests/" in c:
            pkg = package_of(c.replace("/Tests/", "/Sources/", 1)) or c.split("/Tests/")[0]
            name = posixpath.basename(c)[:-len(".swift")]
            hit = [k for k in classes if k.startswith(pkg + "::") and k.split("::")[1] in (name, name.split("+")[0])]
            for k in hit:
                picked.setdefault(k, f"{c}: the test file itself")
            if not hit:
                unmapped.append(c)
        elif c.endswith(".swift"):
            hit = [k for k, fs in classes.items() if c in fs]
            for k in hit:
                picked.setdefault(k, f"{c}: covered")
            if c not in seen:
                unmapped.append(c)
    return {"classes": sorted(picked), "why": picked, "unmapped": unmapped, "of": len(classes),
            "only_testing": [f"-only-testing:{k.split('::')[0].rsplit('/', 1)[-1]}Tests/{k.split('::')[1]}" for k in sorted(picked)]}


def report(sel: dict, failed: list[str], changed: int) -> str:
    chosen = set(sel["classes"])
    missed = [f for f in failed if f not in chosen]
    swift_changed = changed
    lines = ["## Affected Swift tests (shadow mode, CMUX-1164)", "",
             "The full Swift suite still gates this pull request. This is what a coverage-map selection would have run.", "",
             "| | |", "|---|---|",
             f"| changed files | {swift_changed} |",
             f"| test classes selected | {len(chosen)} of {sel['of']} |",
             f"| changed files the map cannot place | {len(sel['unmapped'])} |",
             f"| failed in the full run | {len(failed)} |",
             f"| failed and not selected (misses) | {len(missed)} |", ""]
    if chosen:
        lines += ["<details><summary>Selected classes</summary>", ""] + [f"- `{k}` ({sel['why'][k]})" for k in sel["classes"][:200]] + ["", "</details>", ""]
    if sel["unmapped"]:
        lines += ["A selection would run the whole package for these:", ""] + [f"- `{u}`" for u in sel["unmapped"][:50]] + [""]
    if missed:
        lines += ["### Misses", ""] + [f"- `{m}`" for m in missed] + [""]
    return "\n".join(lines) + "\n"


def read_lines(path: str) -> list[str]:
    return [l.strip() for l in Path(path).read_text().splitlines() if l.strip()]


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    i = sub.add_parser("ingest")
    i.add_argument("--dir", required=True)
    i.add_argument("--out", required=True)
    for name in ("select", "report"):
        s = sub.add_parser(name)
        s.add_argument("--map", required=True)
        s.add_argument("--paths", required=True)
        if name == "report":
            s.add_argument("--failed")
    a = ap.parse_args(argv)
    if a.cmd == "ingest":
        m = ingest(Path(a.dir))
        Path(a.out).write_text(json.dumps(m))
        print(f"{len(m['classes'])} classes, {len({f for v in m['classes'].values() for f in v})} files")
        return 0
    cmap = json.loads(Path(a.map).read_text())
    changed = read_lines(a.paths)
    sel = select(cmap, changed)
    if a.cmd == "select":
        print(json.dumps(sel, indent=1))
    else:
        print(report(sel, read_lines(a.failed) if a.failed else [], len(changed)), end="")
    return 0


if __name__ == "__main__":
    sys.exit(main())
