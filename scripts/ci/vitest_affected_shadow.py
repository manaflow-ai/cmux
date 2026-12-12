#!/usr/bin/env python3
"""Shadow mode: the Vitest test files a pull request's change can reach, against the whole suite that still runs.

CMUX-1163. Nothing here gates anything. `plan` prints the selected set for BASE...HEAD; `report` compares it with
the test files that failed in the full run and writes a job-summary table: selected against full count, and every
test file that failed in the full run but was not selected (a miss, the number that decides whether selection can
ever replace the full run).

A test's reach: its import closure (relative imports; workspace packages by their `name` in package.json, which
reach every file of that package's directory and its declared local dependency closure), plus, for a Worker test,
the project's src/ and declared local dependencies and wrangler config when
it imports cloudflare:test or cloudflare:workers (the Worker is loaded whole), plus the project's test/setup files.
A change to a project's vitest config, package.json or lockfile selects the whole project. A path no test reaches
selects nothing; that is what the shadow run measures. Compare both merge-base and head graphs so deleted
inputs retain their old reverse edges. Explicit --paths mode uses the requested head graph alone.

  vitest_affected_shadow.py plan [--base B] [--head H] [--paths FILE]      JSON plan on stdout
  vitest_affected_shadow.py report --plan FILE [--failed FILE|--log FILE...]  Markdown on stdout
"""
from __future__ import annotations

import argparse
import json
import posixpath
import re
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import web_tests_affected as wta  # noqa: E402

TEST_FILE = re.compile(r"\.(test|spec)\.(ts|tsx|mts|cts|js|mjs)$")
WORKER_IMPORT = re.compile(r"""["'](cloudflare:(?:test|workers))["']""")
BARE = re.compile(r"""(?:\bfrom\s*|\bimport\s*\(\s*|\bimport\s+|\bmock\.module\s*\(\s*)(["'])([^./"'\n][^"'\n]*)\1""")
PROJECT_FILES = ("package.json", "bun.lock", "tsconfig.json", "wrangler.jsonc", "wrangler.toml")
FAIL_LINE = re.compile(r"(?:FAIL|❯|×)\s+(?:\|[^|]*\|\s+)?([\w@./-]+\.(?:test|spec)\.(?:ts|tsx|mts|cts|js|mjs))")
ANSI = re.compile(r"\x1b\[[0-9;]*m")


def project_of(tree: wta.Tree) -> dict[str, str]:
    """Each vitest test file -> the directory of its nearest package.json."""
    pkgs = sorted({posixpath.dirname(f) for f in tree.files if posixpath.basename(f) == "package.json"}, key=len, reverse=True)
    out = {}
    for f in tree.files:
        if not TEST_FILE.search(f) or "node_modules" in f.split("/"):
            continue
        if not f.startswith(("backend/", "cmux-next-ios/backend/")):
            continue
        out[f] = next((p for p in pkgs if f.startswith(p + "/")), "")
    return out


def workspace_names(tree: wta.Tree) -> dict[str, set[str]]:
    names = {}
    for f in sorted(tree.files):
        if posixpath.basename(f) == "package.json" and f.startswith(("backend/", "clients/ts/", "workers/cmux-vm/sdk/", "cmux-next-ios/backend/")):
            try:
                name = json.loads(tree.text(f)).get("name")
            except ValueError:
                continue
            if name:
                names.setdefault(name, set()).add(posixpath.dirname(f))
    return names


def workspace_dependencies(tree: wta.Tree, names: dict[str, set[str]]) -> dict[str, set[str]]:
    """Conservative local-package edges: include all dependency kinds, even when optional."""
    packages = {d for dirs in names.values() for d in dirs}
    edges: dict[str, set[str]] = {}
    for directory in sorted(packages):
        manifest = json.loads(tree.text(directory + "/package.json"))
        deps: set[str] = set()
        for kind in ("dependencies", "devDependencies", "peerDependencies", "optionalDependencies"):
            for name, spec in (manifest.get(kind) or {}).items():
                deps.update(names.get(name, ()))
                if not isinstance(spec, str):
                    continue
                if spec.startswith(("file:", "link:", "workspace:")):
                    target = spec.split(":", 1)[1]
                    if target.startswith(("./", "../")):
                        resolved = wta.norm(posixpath.join(directory, target))
                        if resolved in packages:
                            deps.add(resolved)
                    elif spec.startswith("workspace:"):
                        # workspace:@scope/pkg@* is a package alias.
                        alias = target.rsplit("@", 1)[0] if "@" in target[1:] else target
                        deps.update(names.get(alias, ()))
        edges[directory] = deps
    return edges


def expand_workspace(dirs: set[str], edges: dict[str, set[str]]) -> set[str]:
    """Traverse reverse-impact inputs through local-package dependencies, including cycles."""
    seen = set(dirs)
    todo = list(dirs)
    while todo:
        for dependency in edges.get(todo.pop(), ()):
            if dependency not in seen:
                seen.add(dependency)
                todo.append(dependency)
    return seen


def closure(tree: wta.Tree, test: str, names: dict[str, set[str]], memo: dict) -> tuple[set[str], set[str]]:
    files: set[str] = {test}
    dirs: set[str] = set()
    todo = [test]
    while todo:
        path = todo.pop()
        if path not in memo:
            text = tree.text(path)
            here = posixpath.dirname(path)
            f: set[str] = set()
            d: set[str] = set()
            for m in wta.IMPORT_RE.finditer(text):
                spec = m.group(2)
                if spec.startswith(("./", "../")) or spec in (".", ".."):
                    base = wta.norm(posixpath.join(here, spec))
                    hit = wta.resolve_module(tree, base) if base is not None else None
                    if hit:
                        f.add(hit)
            for m in BARE.finditer(text):
                spec = m.group(2)
                parts = spec.split("/")
                pkg = "/".join(parts[:2]) if spec.startswith("@") else parts[0]
                if pkg in names:
                    d.update(names[pkg])
            memo[path] = (f, d, bool(WORKER_IMPORT.search(text)))
        f, d, worker = memo[path]
        dirs |= d
        if worker:
            dirs.add("__worker__")
        for n in f:
            if n not in files:
                files.add(n)
                if n.endswith(wta.CODE_EXTS):
                    todo.append(n)
    return files, dirs


def select(tree: wta.Tree, changed: list[str]) -> dict:
    changed = sorted({c for c in changed if c})
    projects = project_of(tree)
    names = workspace_names(tree)
    edges = workspace_dependencies(tree, names)
    memo: dict = {}
    selected: dict[str, str] = {}
    for test, proj in sorted(projects.items()):
        files, dirs = closure(tree, test, names, memo)
        worker = "__worker__" in dirs
        dirs.discard("__worker__")
        if worker:
            dirs.update(edges.get(proj, ()))
        dirs = expand_workspace(dirs, edges)
        setup = f"{proj}/test/setup/"
        for c in changed:
            why = None
            if c == test or c in files:
                why = f"imports {c}" if c != test else "changed itself"
            elif any(c == d or c.startswith(d + "/") for d in dirs):
                why = f"workspace package {next(d for d in sorted(dirs) if c == d or c.startswith(d + '/'))}"
            elif worker and c.startswith(f"{proj}/src/"):
                why = "loads the Worker whole"
            elif c.startswith(setup):
                why = "project test setup"
            elif posixpath.dirname(c) == proj and (posixpath.basename(c) in PROJECT_FILES or posixpath.basename(c).startswith("vitest.")):
                why = "project config"
            elif c.startswith(("backend/bun.lock", "backend/package.json", "bun.lock")):
                why = "root lockfile"
            if why:
                selected[test] = f"{c}: {why}"
                break
    return {"changed": changed, "total": len(projects), "all": sorted(projects), "selected": sorted(selected),
            "why": selected}


def select_pair(base: wta.Tree, head: wta.Tree, changed: list[str]) -> dict:
    """Union old and new edges, excluding test files that no longer exist."""
    old, plan = select(base, changed), select(head, changed)
    recovered = sorted((set(old["selected"]) & set(plan["all"])) - set(plan["selected"]))
    plan["why"].update({test: "merge-base: " + old["why"][test] for test in recovered})
    plan["selected"] = sorted(set(plan["selected"]) | set(recovered))
    plan["base_only"] = recovered
    return plan


def changed_paths(base: str, head: str) -> list[str]:
    out = subprocess.run(["git", "diff", "--no-renames", "--name-only", "-z", base, head], check=True,
                         capture_output=True, text=True).stdout
    return [path for path in out.split("\0") if path]


def failed_from_logs(text: str, all_tests: list[str]) -> list[str]:
    """Full-run failures: vitest's `FAIL  test/x.test.ts > case` headings, mapped to a repo path by suffix."""
    seen = set()
    for line in ANSI.sub("", text).splitlines():
        m = FAIL_LINE.search(line)
        if not m:
            continue
        name = m.group(1).lstrip("./")
        hits = [t for t in all_tests if t == name or t.endswith("/" + name)]
        seen.update(hits if len(hits) == 1 else [name])
    return sorted(seen)


def report(plan: dict, failed: list[str], ran_full: bool) -> str:
    sel, total = len(plan["selected"]), plan["total"]
    missed = [f for f in failed if f not in set(plan["selected"])]
    lines = ["## Affected Vitest tests (shadow mode, CMUX-1163)", "",
             "The full suite still gates this pull request. This is what a selected run would have been.", "",
             "| | |", "|---|---|",
             f"| changed files | {len(plan['changed'])} |",
             f"| test files selected | {sel} of {total} ({(100 * sel / total if total else 0):.0f}%) |",
             f"| tests recovered from merge-base graph | {len(plan.get('base_only', []))} |",
             f"| full run seen | {'yes' if ran_full else 'no (the Backend suite did not run on this head)'} |",
             f"| failed in the full run | {len(failed)} |",
             f"| failed and not selected (misses) | {len(missed)} |", ""]
    if missed:
        lines += ["### Misses: failed in the full run, not selected", ""] + [f"- `{m}`" for m in missed] + [""]
    if plan["selected"]:
        lines += ["<details><summary>Selected files</summary>", ""]
        lines += [f"- `{t}` ({plan['why'][t]})" for t in plan["selected"][:200]] + ["", "</details>"]
    return "\n".join(lines) + "\n"


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("plan")
    p.add_argument("--base", default="origin/feat-cmux-next")
    p.add_argument("--head", default="HEAD")
    p.add_argument("--paths")
    r = sub.add_parser("report")
    r.add_argument("--plan", required=True)
    r.add_argument("--log", nargs="*", default=[])
    r.add_argument("--no-full-run", action="store_true")
    a = ap.parse_args(argv)
    if a.cmd == "plan":
        if a.paths:
            plan = select(wta.Tree(a.head), wta.read_paths(a.paths))
        else:
            base = subprocess.check_output(["git", "merge-base", a.base, a.head], text=True).strip()
            plan = select_pair(wta.Tree(base), wta.Tree(a.head), changed_paths(base, a.head))
        print(json.dumps(plan, indent=1))
        return 0
    plan = json.loads(Path(a.plan).read_text())
    text = "\n".join(Path(x).read_text(errors="replace") for x in a.log)
    print(report(plan, failed_from_logs(text, plan["all"]), not a.no_full_run), end="")
    return 0


if __name__ == "__main__":
    sys.exit(main())
