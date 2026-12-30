#!/usr/bin/env python3
"""Pick the iOS flows a change can affect, from flows.json and flows/<id>.json.

  select_flows.py --changed-files FILE        one repo-relative path per line
  select_flows.py --base SHA --head SHA       git diff --name-only BASE...HEAD
  select_flows.py PATH [PATH ...]

Prints {"ios": bool, "compile": bool, "flows": [...], "kit": [...], "ui": [...],
"swift": [...], "scripts": [...], "build_for_testing": bool, "reason": {...}}.
--sim-args prints the scripts/ci/cmux-next-ios-sim.sh arguments instead
(`test only=A,B ui=C,D`), one line per shard with --shards N.
--print-compile-paths prints the globs that make a change iOS-affecting.
--check validates the manifest against the tree (every suite exists, every
regression row has a flow) and exits non-zero on a problem.

The manifest is flows.json (header and its frozen "flows" array) plus one flow per file in
flows/<id>.json, appended in filename order (load_manifest).

Rules (README.md): a change is iOS-affecting iff a changed file, after
compile.ignore, matches a compile glob (compile.paths plus the Swift packages
and Rust crates the app links, derived from compile.swift_roots and
compile.cargo_roots, plus with compile.ffi_closure every crate
CmuxMobileLinkFFI compiles, read from its Cargo graph by
scripts/ci/ios_link_ffi_key.py) or any flow's paths. Selected = smoke flows + flows whose
paths match + pathless build_for_testing flows when compile matched.
"""
from __future__ import annotations

import argparse
import functools
import json
import math
import os
import re
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent.parent
MANIFEST = HERE / "flows.json"
MANIFEST_PATH = "cmux-next-ios/FlowSuite/flows.json"
FLOWS_DIR = "flows"  # beside the manifest: one flow per file, <id>.json
FLOWS_DIR_PATH = "cmux-next-ios/FlowSuite/flows"
REGRESSION_ROWS = 20
README = HERE / "README.md"
MAX_UI_PER_SHARD = 6
MAX_KIT_PER_SHARD = 25


def build_manifest(text: str, files: dict[str, str]) -> dict:
    """flows.json's text plus the flows folder's files (name -> text): the folder's flows go after the array, in
    name order. `flow_files` records [name, id] for each, so check() can name a file that is not <id>.json."""
    manifest = json.loads(text)
    flows = list(manifest.get("flows", []))
    named = []
    for name in sorted(files):
        try:
            flow = json.loads(files[name])
        except json.JSONDecodeError as e:
            raise ValueError(f"{FLOWS_DIR}/{name}: {e}") from None
        if not isinstance(flow, dict) or not isinstance(flow.get("id"), str):
            raise ValueError(f"{FLOWS_DIR}/{name}: not one flow object with an id")
        flows.append(flow)
        named.append([name, flow["id"]])
    manifest["flows"] = flows
    if named:
        manifest["flow_files"] = named
    return manifest


def load_manifest(path: Path = MANIFEST) -> dict:
    """The manifest at PATH plus every PATH's-folder/flows/*.json, in name order."""
    path = Path(path)
    folder = path.parent / FLOWS_DIR
    files = {f.name: f.read_text() for f in sorted(folder.glob("*.json"))} if folder.is_dir() else {}
    return build_manifest(path.read_text(), files)


def flow_path(manifest: dict, fid: str) -> str:
    """The repo path that holds flow FID: its flows/<name>.json, or flows.json."""
    for name, got in manifest.get("flow_files", []):
        if got == fid:
            return f"{FLOWS_DIR_PATH}/{name}"
    return MANIFEST_PATH


def readme_regression_rows(text: str) -> set[int]:
    """The numbered rows of README.md's regressions table (a `#PR` row is not numbered)."""
    rows, inside = set(), False
    for line in text.splitlines():
        if line.startswith("## "):
            inside = line.strip() == "## Regressions this suite covers"
            continue
        m = re.match(r"\|\s*(\d+)\s*\|", line) if inside else None
        if m:
            rows.add(int(m.group(1)))
    return rows


@functools.lru_cache(maxsize=None)
def glob_re(pattern: str) -> re.Pattern[str]:
    out, i = [], 0
    while i < len(pattern):
        if pattern.startswith("**/", i):
            out.append("(?:.*/)?")
            i += 3
        elif pattern.startswith("**", i):
            out.append(".*")
            i += 2
        elif pattern[i] == "*":
            out.append("[^/]*")
            i += 1
        elif pattern[i] == "?":
            out.append("[^/]")
            i += 1
        else:
            out.append(re.escape(pattern[i]))
            i += 1
    return re.compile("".join(out) + r"\Z")


def matches(path: str, patterns: list[str]) -> list[str]:
    return [p for p in patterns if glob_re(p).match(path)]


def rel(p: Path, root: Path) -> str | None:
    try:
        return p.resolve().relative_to(root.resolve()).as_posix()
    except ValueError:
        return None


SWIFT_DEP = re.compile(r'\.package\(\s*path:\s*"([^"]+)"')
YML_PATH = re.compile(r"^\s+path:\s*(\S+)\s*$", re.M)
CARGO_DEP = re.compile(r'path\s*=\s*"([^"]+)"')


def swift_closure(roots: list[str], root: Path) -> set[str]:
    """Package directories reachable from project.yml / Package.swift roots."""
    seen: set[str] = set()
    todo: list[Path] = []
    for r in roots:
        f = root / r
        if not f.is_file():
            continue
        text = f.read_text()
        deps = YML_PATH.findall(text) if f.suffix == ".yml" else SWIFT_DEP.findall(text)
        if f.name == "Package.swift":
            todo.append(f.parent)
        todo += [(f.parent / d) for d in deps]
    while todo:
        d = todo.pop()
        r = rel(d, root)
        if r is None or r in seen or not (d / "Package.swift").is_file():
            continue
        seen.add(r)
        todo += [d / x for x in SWIFT_DEP.findall((d / "Package.swift").read_text())]
    return seen


def cargo_closure(roots: list[str], root: Path) -> set[str]:
    """Crate directories reachable by path dependencies from Cargo.toml roots."""
    seen: set[str] = set()
    todo: list[Path] = []
    for r in roots:
        f = root / r
        if not f.is_file():
            continue
        todo.append(f.parent)
        todo += [m.parent for m in f.parent.glob("crates/*/Cargo.toml")]
    while todo:
        d = todo.pop()
        r = rel(d, root)
        if r is None or r in seen or not (d / "Cargo.toml").is_file():
            continue
        seen.add(r)
        todo += [d / x for x in CARGO_DEP.findall((d / "Cargo.toml").read_text()) if x != "."]
    return seen


@functools.lru_cache(maxsize=None)
def ffi_closure(root: Path) -> tuple[list[str], list[str]]:
    """(every crate directory CmuxMobileLinkFFI compiles, the workspace roots they sit in), from the Cargo
    graph at ROOT's HEAD: scripts/ci/ios_link_ffi_key.py's `closure`, the walk that keys the xcframework
    cache, so the gate and the cache can never name different crates. ([], []) outside a git checkout."""
    sys.path.insert(0, str(root / "scripts/ci"))
    try:
        import ios_link_ffi_key as key
    except ImportError:
        return [], []
    finally:
        sys.path.pop(0)
    if key.tomllib is None or not (root / ".git").exists() or not (root / key.FFI / "Cargo.toml").is_file():
        return [], []
    here = os.getcwd()
    os.chdir(root)  # the walk reads git objects from the current directory's repository
    try:
        return key.closure("HEAD")
    finally:
        os.chdir(here)


def compile_globs(manifest: dict, root: Path) -> list[str]:
    c = manifest.get("compile", {})
    globs = list(c.get("paths", []))
    crates, roots = ffi_closure(root) if c.get("ffi_closure") else ([], [])
    derived = swift_closure(c.get("swift_roots", []), root) | cargo_closure(c.get("cargo_roots", []), root) | set(crates)
    for d in sorted(derived):
        g = f"{d}/**"
        if not matches(f"{d}/x", globs):
            globs.append(g)
    for r in roots:  # a workspace root's manifest and lock, not its other members
        for name in ("Cargo.toml", "Cargo.lock"):
            g = f"{r}/{name}" if r not in ("", ".") else name
            if not matches(g, globs):
                globs.append(g)
    return globs


def select(manifest: dict, changed: list[str], root: Path = REPO, edited: list[str] = ()) -> dict:
    """`edited` names flows the change adds or edits (flows.json or flows/<id>.json): they run too, so the PR adding
    a flow proves it."""
    ignore = manifest.get("compile", {}).get("ignore", [])
    files = [f for f in changed if f and not matches(f, ignore)]
    cglobs = compile_globs(manifest, root)
    compile_hits = [f for f in files if matches(f, cglobs)]
    reason: dict[str, list[str]] = {}
    chosen = []
    for flow in manifest["flows"]:
        hits = [f for f in files if matches(f, flow.get("paths", []))]
        if flow["id"] in edited:
            hits = hits or [flow_path(manifest, flow["id"])]
        if hits:
            reason[flow["id"]] = hits
            chosen.append(flow)
    ios = bool(compile_hits or chosen)
    if compile_hits:
        reason["compile"] = compile_hits
    selected = []
    if ios:
        for flow in manifest["flows"]:
            # A flow with non-empty `paths` is path-scoped even if its only check is `build_for_testing`:
            # only pathless `build_for_testing` flows (e.g. compile-app-and-tests) run on every compile hit.
            if flow.get("smoke") or flow in chosen or (
                compile_hits and flow.get("build_for_testing") and not flow.get("paths")
            ):
                selected.append(flow)

    def union(key: str) -> list:
        out: list = []
        for f in selected:
            got = f.get(key, [])
            # `"pair_e2e": true` asks for the paired run with no extra words; a list names its words.
            for x in (got if isinstance(got, list) else []):
                if x not in out:
                    out.append(x)
        return out

    scripts = union("scripts")
    if compile_hits:
        scripts = manifest.get("compile", {}).get("scripts", []) + [s for s in scripts if s not in manifest["compile"].get("scripts", [])]
    return {
        "ios": ios,
        "compile": bool(compile_hits),
        "build_for_testing": any(f.get("build_for_testing") for f in selected),
        "flows": [f["id"] for f in selected],
        "kit": union("kit"),
        "ui": union("ui"),
        "swift": union("swift"),
        "scripts": scripts,
        "pair_e2e": union("pair_e2e"),
        "pair": any(f.get("pair_e2e") for f in selected),
        "reason": reason,
    }


def sim_args(result: dict, shards: int, *,
             max_ui_per_shard: int | None = MAX_UI_PER_SHARD,
             max_kit_per_shard: int | None = MAX_KIT_PER_SHARD) -> list[str]:
    if not result["ios"]:
        return []
    # A step accepts a single only= and ui=, each at most 2048 bytes (ciStepMaxArgLen), and
    # each simulator shard runs under an 1800 s step timeout: cap suites per shard so a
    # broad UI PR fans out across more shards instead of timing out mid-XCUITests.
    shards = max(1, shards)
    if max_ui_per_shard and max_ui_per_shard > 0 and result.get("ui"):
        shards = max(shards, math.ceil(len(result["ui"]) / max_ui_per_shard))
    if max_kit_per_shard and max_kit_per_shard > 0 and result.get("kit"):
        shards = max(shards, math.ceil(len(result["kit"]) / max_kit_per_shard))
    while True:
        kit = [result["kit"][i::shards] for i in range(shards)]
        ui = [result["ui"][i::shards] for i in range(shards)]
        if all(len((prefix + ",".join(group)).encode()) <= 2048
               for prefix, groups in (("only=", kit), ("ui=", ui)) for group in groups):
            break
        if shards >= max(len(result["kit"]), len(result["ui"])):
            raise ValueError("a single simulator test selector exceeds the 2048-byte step limit")
        shards += 1
    lines = []
    for k, u in zip(kit, ui):
        parts = ["test"]
        if k:
            parts.append("only=" + ",".join(k))
        if u:
            parts.append("ui=" + ",".join(u))
        if k or u:
            lines.append(" ".join(parts))
    if result.get("pair") or result.get("pair_e2e"):  # a paired Mac and iPhone: its own run (cmux-next-ios-sim.sh pair-e2e WORD...)
        lines.append(" ".join(["pair-e2e", *result["pair_e2e"]]))
    return lines or ["build"]


def check(manifest: dict, root: Path = REPO) -> list[str]:
    problems = []
    ids = [f["id"] for f in manifest["flows"]]
    if len(ids) != len(set(ids)):
        dupes = sorted({i for i in ids if ids.count(i) > 1})
        problems.append("duplicate flow ids: " + ", ".join(dupes))
    for name, fid in manifest.get("flow_files", []):
        if name != f"{fid}.json":
            problems.append(f"{FLOWS_DIR}/{name}: holds flow {fid}; name it {fid}.json")
    rows = {s for f in manifest["flows"] for s in f.get("source", []) if s.startswith("regression:")}
    # Rows 1-20 (some only in REGRESSIONS-2026-11.md) and every numbered row the README's table adds.
    readme = root / "cmux-next-ios/FlowSuite/README.md"
    listed = readme_regression_rows(readme.read_text()) if readme.exists() else set()
    for n in sorted(set(range(1, REGRESSION_ROWS + 1)) | listed):
        if f"regression:{n}" not in rows:
            problems.append(f"regression row {n} has no flow")
    if manifest.get("compile", {}).get("ffi_closure") and (root / ".git").exists() and not ffi_closure(root)[0]:
        problems.append("compile.ffi_closure: the CmuxMobileLinkFFI Cargo graph could not be read")
    ui_dir = root / "cmux-next-ios/UITests"
    kit_dir = root / "cmux-next-ios/CmuxMobileKit/Tests"
    for f in manifest["flows"]:
        fid = f["id"]
        for suite in f.get("ui", []):
            hit = any(re.search(rf"\bclass {re.escape(suite)}\b", p.read_text(errors="ignore"))
                      for p in ui_dir.glob("*.swift"))
            if not hit:
                problems.append(f"{fid}: UI suite {suite} not found in cmux-next-ios/UITests")
        for t in f.get("kit", []):
            target, _, suite = t.partition("/")
            d = kit_dir / target
            if not d.is_dir():
                problems.append(f"{fid}: kit target {target} not found")
                continue
            if suite and not any(re.search(rf"\b(class|struct) {re.escape(suite)}\b", p.read_text(errors="ignore"))
                                 for p in d.rglob("*.swift")):
                problems.append(f"{fid}: kit suite {t} not found")
        for s in f.get("swift", []):
            pkg = root / s["package"]
            if not (pkg / "Package.swift").is_file():
                problems.append(f"{fid}: package {s['package']} not found")
            elif not any(re.search(rf"\b(class|struct) {re.escape(s['filter'])}\b", p.read_text(errors="ignore"))
                         for p in (pkg / "Tests").rglob("*.swift")):
                problems.append(f"{fid}: {s['filter']} not found in {s['package']}/Tests")
        for p in f.get("paths", []):
            base = p.split("*", 1)[0].rstrip("/")
            if base and not (root / base).exists():
                problems.append(f"{fid}: path {p} matches nothing in the tree")
        if not (f.get("kit") or f.get("ui") or f.get("swift") or f.get("scripts") or f.get("pair_e2e")
                or f.get("build_for_testing")):
            problems.append(f"{fid}: no check")
    return problems


def changed_from_git(base: str, head: str) -> list[str]:
    out = subprocess.run(["git", "-C", str(REPO), "diff", "--name-only", f"{base}...{head}"],
                         check=True, capture_output=True, text=True).stdout
    return out.splitlines()


def touches_manifest(changed: list[str]) -> bool:
    return any(c == MANIFEST_PATH or c.startswith(FLOWS_DIR_PATH + "/") for c in changed)


def manifest_at(rev: str, repo: Path = REPO) -> dict | None:
    """The manifest as commit REV had it (flows.json plus its flows folder), or None without a flows.json there."""
    def git(*args):
        return subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True)
    old = git("show", f"{rev}:{MANIFEST_PATH}")
    if old.returncode != 0:
        return None
    files = {}
    listing = git("ls-tree", "--name-only", f"{rev}:{FLOWS_DIR_PATH}")  # fails when the folder is not there yet
    for name in listing.stdout.splitlines() if listing.returncode == 0 else []:
        if name.endswith(".json"):
            files[name] = git("show", f"{rev}:{FLOWS_DIR_PATH}/{name}").stdout
    return build_manifest(old.stdout, files)


def changed_flow_ids(manifest: dict, before: dict | None) -> list[str]:
    """The flows in `manifest` that BEFORE (the manifest at the base, None for none) lacks or has different."""
    old = {f["id"]: f for f in before["flows"]} if before else {}
    return [f["id"] for f in manifest["flows"] if old.get(f["id"]) != f]


def edited_flows(manifest: dict, base: str, head: str) -> list[str]:
    """The flows in `manifest` that are new or changed since the merge base of BASE and HEAD."""
    if not touches_manifest(changed_from_git(base, head)):
        return []
    mb = subprocess.run(["git", "-C", str(REPO), "merge-base", base, head],
                        check=True, capture_output=True, text=True).stdout.strip()
    return changed_flow_ids(manifest, manifest_at(mb))


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("paths", nargs="*")
    ap.add_argument("--changed-files")
    ap.add_argument("--base")
    ap.add_argument("--head", default="HEAD")
    ap.add_argument("--manifest", default=str(MANIFEST))
    ap.add_argument("--sim-args", action="store_true")
    ap.add_argument("--shards", type=int, default=1)
    ap.add_argument("--max-ui-per-shard", type=int, default=MAX_UI_PER_SHARD,
                    help=f"cap UI test suites per simulator shard (0 disables; default {MAX_UI_PER_SHARD})")
    ap.add_argument("--max-kit-per-shard", type=int, default=MAX_KIT_PER_SHARD,
                    help=f"cap kit test suites per simulator shard (0 disables; default {MAX_KIT_PER_SHARD})")
    ap.add_argument("--print-compile-paths", action="store_true")
    ap.add_argument("--check", action="store_true")
    a = ap.parse_args(argv)
    manifest = load_manifest(Path(a.manifest))
    if a.check:
        problems = check(manifest)
        for p in problems:
            print(p, file=sys.stderr)
        print(f"{len(manifest['flows'])} flows, {len(problems)} problems")
        return 1 if problems else 0
    if a.print_compile_paths:
        print("\n".join(compile_globs(manifest, REPO)))
        return 0
    changed = list(a.paths)
    if a.changed_files:
        changed += Path(a.changed_files).read_text().splitlines()
    edited: list[str] = []
    if a.base:
        changed += changed_from_git(a.base, a.head)
        edited = edited_flows(manifest, a.base, a.head)
    result = select(manifest, [c.strip() for c in changed], edited=edited)
    if a.sim_args:
        print("\n".join(sim_args(result, a.shards,
                                 max_ui_per_shard=a.max_ui_per_shard,
                                 max_kit_per_shard=a.max_kit_per_shard)))
    else:
        print(json.dumps(result, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
