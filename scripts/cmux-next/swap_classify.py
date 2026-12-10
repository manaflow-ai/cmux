#!/usr/bin/env python3
"""swap_classify: what a "build" of a cmux change needs, for the swap build service (cmuxterm-hq build-for).

Leo, 2026-11-29: "and just have stuff that can serve out fast builds etc and 'builds' which are de facto builds but
just swap in whatever behaviour you want all taht".

A build of HEAD is answered by a warm prebuilt app at BASE with only the changed parts swapped in, unless the change
needs a full build. This script says which, in the shape cmuxterm-hq docs/findings/2026-11-29-swap-build-service.md
names, so the controller and `cmux-ci build-for` read one answer:

    {"schema": 1, "head": SHA, "base": SHA,
     "verdict": "none | swap | build",            # the service's verdict (build-for reads only this and swap)
     "swap": ["web", "rust"],                     # the live layers that go onto the base bundle
     "build": {"<why>": ["path", ...]},           # why a build is needed (empty unless verdict is build)
     "tier": "no-rebuild | swap-only | swap-partial-compile | full-build",
     "classes": {"webviews|daemon|resources|app_target|project": ["path", ...]},
     "plan": {...}}                               # the engine plan it was read from

The rules are not copied: a commit pair is planned by hot-verify.py's own plan() (the engine behind `cmux app try`
and `cmux-ci hot-verify`, which reads hot-apply.py and live_apply.py), so this answer and a look never disagree.
`--paths` (or paths on stdin) has no diff to read: it runs live_apply's path rules (classify_paths: Swift counts as a
rebuild) and hot-apply's linked/helper Rust rules, without the FFI pin and ABI checks a commit pair gets.

Tiers:
  no-rebuild            nothing in the app changes: the base bundle is the answer.
  swap-only             the base bundle plus live layers (web bundle, daemon): no compile.
  swap-partial-compile  the head's Swift (and its package resources, manifests, strings) compiled and swapped into
                        the base bundle (look --head-app, swap-binary.sh), then the layers: hot-verify's swap_carries.
  full-build            helpers, the app FFI, the web ABI, Info.plist, entitlements, unrelated history: a full app.

`verdict` keeps the service's meaning (build-for has no partial-compile path yet): swap-partial-compile reads as
`build`, and `tier` says a Swift-only swap would carry it.

Usage:
  swap_classify.py --head SHA [--base SHA] [--repo DIR]      plan a commit pair (base: HEAD's first parent)
  swap_classify.py --paths a/b.swift webviews/x.tsx ...      path-only
  git diff --name-only A B | swap_classify.py --paths -
  swap_classify.py --shares N [--repo DIR]                   verdict and tier shares of the last N merges on
                                                             origin/feat-cmux-next (each against its first parent)
Exit 0 with JSON on stdout; 2 on a usage error.
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import re
import subprocess
import sys
import time
from collections import Counter
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
SCHEMA = 1
CLASSES = ("webviews", "daemon", "resources", "app_target", "project")
TIERS = ("no-rebuild", "swap-only", "swap-partial-compile", "full-build")
SWAPPABLE_LAYERS = ("web", "rust")
PROJECT = re.compile(r"\.(pbxproj|xcconfig)$|\.xcodeproj/|(^|/)Package\.(swift|resolved)$")
RESOURCE = re.compile(r"/Resources/|\.(xcassets|png|pdf|car|icns|storyboard|xib|metal|strings|xcstrings)(/|$)"
                      r"|Contents\.json$")


def _load(name: str, file: str):
    if name in sys.modules:
        return sys.modules[name]
    spec = importlib.util.spec_from_file_location(name, HERE / file)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


def engine():
    """hot-verify.py beside this file (its plan, swap_carries, REASONS)."""
    return _load("hot_verify", "hot-verify.py")


def live_apply():
    return _load("live_apply", "live_apply.py")


def path_class(path: str, kind: str | None = None) -> str | None:
    """The class of one changed PATH (None: not in the app). KIND is live_apply's path kind when known."""
    la = live_apply()
    if kind is None:
        rule = next((r for r in la.PATH_RULES if r[0].search(path)), None)
        kind = rule[1] if rule else ("swift-live" if path.endswith(".swift") else "rebuild")
    if kind in ("ios-only", "no-app"):
        return None
    if kind == "web-live":
        return "webviews"
    if kind == "daemon":
        return "daemon"
    if kind == "strings":
        return "resources"
    if PROJECT.search(path):
        return "project"
    if RESOURCE.search(path):
        return "resources"
    return "app_target"


def classes_of(paths: list[str], web_routed: list[str] = ()) -> dict[str, list[str]]:
    out: dict[str, list[str]] = {}
    for path in paths:
        cls = "webviews" if path in web_routed else path_class(path)
        if cls:
            out.setdefault(cls, []).append(path)
    return {c: sorted(set(out[c])) for c in CLASSES if c in out}


def tier_of(planned: dict) -> str:
    if not planned.get("needs_build"):
        return "swap-only" if planned.get("layers") else "no-rebuild"
    h = engine()
    if not h.swap_carries(planned):
        return "full-build"
    # swap_carries reads the reasons only; a project file, Info.plist or entitlements under "Swift, resources or
    # manifests" change what the app is (can_build_swift_app's rule, cmux#63968): no Swift-only swap carries them.
    def carried(reason: str, path: str) -> bool:
        if reason == "strings":
            return path.endswith((".xcstrings", ".strings"))
        return ((path.endswith(".swift") and not path.endswith("Package.swift")) or h.bundled_resource(path)
                or path.rsplit("/", 1)[-1] in h.PACKAGE_MANIFESTS)
    build = planned.get("build") or {}
    return ("swap-partial-compile" if all(carried(r, p) for r, paths in build.items() for p in paths)
            else "full-build")


def answer(planned: dict, paths: list[str], web_routed: list[str] = ()) -> dict:
    tier = tier_of(planned)
    verdict = {"no-rebuild": "none", "swap-only": "swap"}.get(tier, "build")
    swap = [layer for layer in SWAPPABLE_LAYERS if layer in planned.get("layers", [])]
    return {"schema": SCHEMA, "head": planned.get("head"), "base": planned.get("base"), "verdict": verdict,
            "swap": swap if verdict == "swap" else [], "build": dict(planned.get("build") or {}) if verdict == "build"
            else {}, "tier": tier, "classes": classes_of(paths, web_routed), "plan": planned}


def git(repo: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, text=True,
                          errors="replace").stdout.strip()


def classify_commits(repo: Path, head: str, base: str | None = None) -> dict:
    h = engine()
    head = git(repo, "rev-parse", "--verify", f"{head}^{{commit}}")
    base = git(repo, "rev-parse", "--verify", f"{base or head + '^1'}^{{commit}}")
    planned = h.plan(repo, f"sha:{head}", base=base)
    fork = planned.get("fork") or base
    paths = git(repo, "diff", "--name-only", "--no-renames", fork, head).splitlines() if fork != head else []
    routed = h.webview_routed(h.rules_for(repo), paths)
    return answer(planned, paths, routed)


def classify_paths(paths: list[str], repo: Path | None = None) -> dict:
    """Path-only: live_apply's rules (Swift without a diff is a rebuild) and hot-apply's Rust rules."""
    h = engine()
    la = live_apply()
    result = la.classify_paths([("M", p) for p in paths])
    files = result["files"]
    planned = {"head": None, "base": None, "layers": [], "build": {}, "notes": ["paths only: no FFI pin, web ABI or "
                                                                                "Swift diff checks"]}
    for kind, reason in (("rebuild", h.REASONS["rebuild"]), ("strings", "strings")):
        if files.get(kind):
            planned["build"][reason] = files[kind]
    if files.get("web-live"):
        if h.WEB_ABI in files["web-live"]:
            planned["build"]["web ABI"] = [h.WEB_ABI]
        else:
            planned["layers"].append("web")
    rust = files.get("daemon", [])
    if rust:
        hot = h.hot()
        root = repo or HERE.parent.parent
        try:
            if str(root / "scripts/ci") not in sys.path:
                sys.path.insert(0, str(root / "scripts/ci"))
            linked, helpers = hot.linked_rust(root, rust), hot.helper_rust(root, rust)
        except Exception as why:  # noqa: BLE001 - no route rules here: say so, take the daemon as swappable
            linked, helpers = [], []
            planned["notes"].append(f"Rust rules unreadable ({type(why).__name__}): daemon taken as swappable")
        if linked:
            planned["build"]["Rust the app links (FFI)"] = linked
        else:
            planned["layers"].append("rust")
        if helpers:
            planned["build"][h.HELPERS_REASON] = helpers
    planned["needs_build"] = bool(planned["build"])
    return answer(planned, paths)


def _share_row(job: tuple[str, str]) -> tuple[str, str, dict | None, str]:
    repo, sha = Path(job[0]), job[1]
    subject = git(repo, "show", "-s", "--format=%s", sha)
    try:
        return sha, subject, classify_commits(repo, sha), ""
    except BaseException as why:  # noqa: BLE001 - counted, not fatal: one odd commit must not end the sample
        return sha, subject, None, f"{type(why).__name__}: {why}"


def shares(repo: Path, count: int, ref: str = "origin/feat-cmux-next", jobs: int = 16) -> dict:
    """Verdict and tier shares over the last COUNT first-parent commits of REF, each against its first parent."""
    commits = git(repo, "rev-list", "--first-parent", f"--max-count={count}", ref).splitlines()
    rows, verdicts, tiers, errors = [], Counter(), Counter(), 0
    started = time.monotonic()
    with ProcessPoolExecutor(max_workers=jobs) as pool:
        results = list(pool.map(_share_row, [(str(repo), sha) for sha in commits]))
    for sha, subject, got, why in results:
        pr = re.search(r"\(#(\d+)\)\s*$", subject)
        if got is None:
            errors += 1
            rows.append({"sha": sha, "pr": int(pr.group(1)) if pr else None, "error": why[:200]})
            continue
        verdicts[got["verdict"]] += 1
        tiers[got["tier"]] += 1
        rows.append({"sha": sha, "pr": int(pr.group(1)) if pr else None, "verdict": got["verdict"],
                     "tier": got["tier"], "swap": got["swap"], "classes": sorted(got["classes"]),
                     "build": sorted(got["build"])})
    done = sum(verdicts.values())
    pct = (lambda c: {k: {"n": v, "pct": round(100 * v / done, 1)} for k, v in c.most_common()}) if done else dict
    return {"ref": ref, "tip": commits[0] if commits else None, "commits": len(commits), "classified": done,
            "errors": errors, "seconds": round(time.monotonic() - started, 1), "verdict": pct(verdicts),
            "tier": pct(tiers), "rows": rows}


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    ap.add_argument("--repo", type=Path, default=None, help="cmux checkout (default: this script's)")
    ap.add_argument("--head")
    ap.add_argument("--base")
    ap.add_argument("--paths", nargs="*")
    ap.add_argument("--shares", type=int)
    ap.add_argument("--ref", default="origin/feat-cmux-next")
    ap.add_argument("--jobs", type=int, default=16, help="--shares: commits planned at once")
    ap.add_argument("--rows", action="store_true", help="--shares: print each commit's row too")
    args = ap.parse_args(argv)
    repo = (args.repo or HERE.parent.parent).resolve()
    modes = [args.head is not None, args.paths is not None, args.shares is not None]
    if sum(modes) != 1:
        ap.print_usage(sys.stderr)
        print("swap_classify: give exactly one of --head, --paths, --shares", file=sys.stderr)
        return 2
    if args.paths is not None:
        paths = args.paths if args.paths not in ([], ["-"]) else [p.strip() for p in sys.stdin if p.strip()]
        out = classify_paths(paths, repo)
    elif args.shares is not None:
        out = shares(repo, args.shares, args.ref, args.jobs)
        if not args.rows:
            out.pop("rows")
    else:
        out = classify_commits(repo, args.head, args.base)
    json.dump(out, sys.stdout, indent=2, sort_keys=False)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
