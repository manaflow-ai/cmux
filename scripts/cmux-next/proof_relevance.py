#!/usr/bin/env python3
"""Proof relevance & targeted surface planning for cmux UI proofs.

Answers two questions for a PR and its hot-verify look:
  1. What fast, targeted surfaces (look-flows, `cmux ui goto` routes, or `*.gallery.ts(x)` entries)
     actually mount and exercise the PR's changed visual files?
  2. Did the executed proof actually test what the PR changed, or did it fall back to an unrelated
     generic smoke screen with 0 changed pixels (`unchanged-generic-smoke`)?

Zero external dependencies (stdlib Python 3.9+ only) so it runs cleanly in both full checkouts and
sparse CI publish jobs (where `webviews/src/` is absent and pre-planned `plan.galleries` are read
from `receipt.json`).

    proof_relevance.py plan [--repo PATH] [--json] PATH...
    proof_relevance.py analyze --out DIR [--repo PATH] [--json]
"""

from __future__ import annotations

import argparse
import importlib.util
import json
import os
import posixpath
import re
import struct
import sys
import zlib
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
REPO_ROOT = HERE.parents[1]

# Visual UI source roots (kept aligned with scripts/ci/ui_proof_verdict.py).
WEB_VISUAL_PREFIXES = ("webviews/src/",)
APP_VISUAL_PREFIXES = (
    "Packages/macOS/CmuxNext/Sources/",
    "Packages/Shared/",
    "Sources/",
    "cmux-next-ios/Sources/",
    "ios/Sources/",
)
SETTINGS_SCHEMA_PREFIX = "schemas/settings/"

# Non-visual file patterns under UI roots.
NON_VISUAL_RE = re.compile(
    r"(?:^|/)(?:__tests__|__mocks__|fixtures|test|tests|testdata)/"
    r"|\.(?:test|spec|stories)\.[^/]+$"
    r"|\.(?:md|txt|xcstrings|d\.ts|snap|lock)$"
    r"|Tests\.swift$"
    r"|Package\.swift$",
    re.IGNORECASE,
)

# Relative ES module import / dynamic import / re-export specifiers.
IMPORT_RE = re.compile(
    r"""(?:from\s+|import\s*\(\s*|import\s+)['"](\.[^'"]+)['"]"""
)
CSS_IMPORT_RE = re.compile(r"""@import\s+(?:url\()?['"](\.[^'"]+)['"]\)?""")

# Routes whose `paths` cover a large multi-component tree rather than a single screen/component.
# When a coarse route lands with 0 pixels changed and dedicated component galleries exist, the
# proof likely did not mount or interact with the changed sub-component.
COARSE_ROUTES = frozenset({"agent-chat"})

# Caps to keep proof-record JSON compact (well inside proof_record.COMMENT_BUDGET).
MAX_FILES_LISTED = 10
MAX_GALLERIES_LISTED = 8
MAX_SURFACES_LISTED = 6

# Mega shell/barrel modules skipped during reverse-import expansion so one shared app shell
# does not pull in every unrelated gallery in the repo.
REVERSE_IMPORT_SKIP_BASENAMES = frozenset({
    "App.tsx",
    "App.ts",
    "main.tsx",
    "main.ts",
    "index.ts",
    "index.tsx",
})


def _norm(path: str) -> str:
    return path.replace("\\", "/").lstrip("./")


def is_visual_file(path: str) -> bool:
    """Whether PATH is a UI source file whose change should be visually verified."""
    p = _norm(path)
    if not p:
        return False
    if p.startswith(SETTINGS_SCHEMA_PREFIX) and p.endswith(".json"):
        return True
    if not (p.startswith(WEB_VISUAL_PREFIXES) or p.startswith(APP_VISUAL_PREFIXES)):
        return False
    if "/Tests/" in p or p.endswith("Tests.swift"):
        return False
    if NON_VISUAL_RE.search(p):
        return False
    return True


def is_gallery_file(path: str) -> bool:
    p = _norm(path)
    return p.startswith("webviews/src/") and (
        p.endswith(".gallery.ts") or p.endswith(".gallery.tsx")
    )


def _strip_query(spec: str) -> str:
    return spec.split("?", 1)[0].split("#", 1)[0]


def _resolve_relative(from_rel: str, spec: str, existing: set[str] | None = None) -> list[str]:
    """Resolve a relative ES/CSS import specifier from FROM_REL into repo-relative candidate paths."""
    clean = _strip_query(spec.strip())
    if not clean.startswith("."):
        return []
    base_dir = posixpath.dirname(from_rel)
    joined = posixpath.normpath(posixpath.join(base_dir, clean))
    if joined.startswith(".."):
        return []
    _, ext = posixpath.splitext(joined)
    if ext in (".ts", ".tsx", ".js", ".jsx", ".css", ".json", ".svg"):
        if existing is None or joined in existing:
            return [joined]
        if ext in (".js", ".jsx"):
            stem = joined[: -len(ext)]
            for alt in (stem + ".tsx", stem + ".ts", stem + ".jsx", stem + ".js"):
                if alt in existing:
                    return [alt]
        return []
    candidates = [
        joined + ".tsx",
        joined + ".ts",
        joined + ".jsx",
        joined + ".js",
        joined + "/index.tsx",
        joined + "/index.ts",
        joined + ".css",
    ]
    if existing is None:
        return candidates
    return [c for c in candidates if c in existing]


def _extract_imports(text: str, from_rel: str, existing: set[str] | None = None) -> set[str]:
    out: set[str] = set()
    for match in IMPORT_RE.finditer(text):
        out.update(_resolve_relative(from_rel, match.group(1), existing))
    if from_rel.endswith(".css"):
        for match in CSS_IMPORT_RE.finditer(text):
            out.update(_resolve_relative(from_rel, match.group(1), existing))
    return out


def _stem_tokens(path: str) -> set[str]:
    name = posixpath.basename(path)
    for suffix in (".gallery.tsx", ".gallery.ts", ".gallery.css", ".tsx", ".ts", ".css", ".jsx", ".js"):
        if name.endswith(suffix):
            name = name[: -len(suffix)]
            break
    # Split CamelCase and kebab/snake boundaries into lowercase tokens >= 3 chars.
    parts = re.sub(r"([a-z0-9])([A-Z])", r"\1 \2", name)
    return {tok for tok in re.split(r"[^a-zA-Z0-9]+", parts.lower()) if len(tok) >= 3}


def _stem_overlap(gallery_path: str, covered_files: list[str]) -> int:
    g_tokens = _stem_tokens(gallery_path)
    if not g_tokens:
        return 0
    best = 0
    for f in covered_files:
        overlap = len(g_tokens & _stem_tokens(f))
        if overlap > best:
            best = overlap
    return best


def _stem_key(path: str) -> str:
    name = posixpath.basename(path)
    for suffix in (".gallery.tsx", ".gallery.ts", ".gallery.css", ".tsx", ".ts", ".css", ".jsx", ".js"):
        if name.endswith(suffix):
            name = name[: -len(suffix)]
            break
    return re.sub(r"[^a-z0-9]", "", name.lower())


def discover_galleries(
    changed: list[str],
    repo_root: Path = REPO_ROOT,
    max_results: int = MAX_GALLERIES_LISTED,
) -> list[dict[str, Any]]:
    """Find `webviews/src/**/*.gallery.{ts,tsx}` entries that mount or exercise CHANGED files.

    Uses a fast static scan (stdlib only, no Vite/Node):
      - tier 0 (`self`, `direct-import`, `companion-style`): gallery is the file or directly imports it
      - tier 1 (`transitive-import`): gallery imports a local module (1-2 hops) that imports the file
      - tier 2 (`page-gallery`): changed file lives under `webviews/src/pages/<page>/` with a page gallery
      - tier 3 (`stem-match`): sibling/parent gallery whose filename stem contains the component name
    """
    web_changed = [_norm(p) for p in changed if _norm(p).startswith("webviews/src/") and is_visual_file(p)]
    if not web_changed:
        return []
    src_root = Path(repo_root) / "webviews/src"
    if not src_root.is_dir():
        return []

    gallery_paths: list[str] = []
    stack: list[tuple[str, str]] = [(os.fspath(src_root), "webviews/src/")]
    while stack:
        cur, rel_prefix = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    name = entry.name
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            if name not in ("node_modules", ".git", "dist"):
                                stack.append((entry.path, f"{rel_prefix}{name}/"))
                        elif name.endswith((".gallery.ts", ".gallery.tsx")) and entry.is_file(follow_symlinks=True):
                            gallery_paths.append(_norm(f"{rel_prefix}{name}"))
                    except OSError:
                        pass
        except OSError:
            pass
    gallery_paths.sort(key=lambda p: p.split("/"))
    if not gallery_paths:
        return []

    touched_dirs: set[str] = set()
    for p in web_changed:
        d = posixpath.dirname(p)
        touched_dirs.add(d)
        parent = posixpath.dirname(d)
        if parent.startswith("webviews/src"):
            touched_dirs.add(parent)

    existing_files: set[str] = set(web_changed) | set(gallery_paths)
    local_sources: dict[str, set[str]] = {}

    for rel_dir in touched_dirs:
        abs_dir = Path(repo_root) / rel_dir
        if not abs_dir.is_dir():
            continue
        try:
            entries = list(abs_dir.iterdir())
        except OSError:
            continue
        for entry in entries:
            if not entry.is_file() or entry.suffix not in (".ts", ".tsx", ".js", ".jsx", ".css"):
                continue
            existing_files.add(_norm(entry.relative_to(repo_root).as_posix()))

    # Parse direct imports of every gallery file (~40 ms across the full repo).
    gallery_imports: dict[str, set[str]] = {}
    for g in gallery_paths:
        try:
            text = (Path(repo_root) / g).read_text(encoding="utf-8", errors="ignore")
        except OSError:
            continue
        gallery_imports[g] = _extract_imports(text, g, existing=None)

    # Parse local non-test modules in touched_dirs to discover 1-hop reverse importers (e.g.
    # DiagramBlock.tsx <- Markdown.tsx <- CodeBlockDiagram.gallery.tsx,
    # RowFrame.tsx <- rowFrames.tsx / VirtualTranscript.tsx,
    # NextStepCard.css <- NextStepCard.tsx <- NextStepCard.gallery.tsx).
    reverse_importers: dict[str, set[str]] = {}
    changed_set = set(web_changed)
    for rel_dir in sorted(touched_dirs):
        abs_dir = Path(repo_root) / rel_dir
        if not abs_dir.is_dir():
            continue
        for entry in sorted(abs_dir.iterdir()):
            if not entry.is_file() or entry.suffix not in (".ts", ".tsx", ".css"):
                continue
            rel = _norm(entry.relative_to(repo_root).as_posix())
            if is_gallery_file(rel) or NON_VISUAL_RE.search(rel):
                continue
            try:
                text = entry.read_text(encoding="utf-8", errors="ignore")
            except OSError:
                continue
            imps = _extract_imports(text, rel, existing=existing_files)
            local_sources[rel] = imps
            for target in imps:
                if target in changed_set:
                    reverse_importers.setdefault(target, set()).add(rel)

    # Second hop within touched_dirs (e.g. X.css -> X.tsx -> Parent.tsx -> Gallery.tsx).
    hop2_importers: dict[str, set[str]] = {}
    for changed_file, hop1_mods in reverse_importers.items():
        filtered_hop1 = {m for m in hop1_mods if posixpath.basename(m) not in REVERSE_IMPORT_SKIP_BASENAMES}
        for mod, imps in local_sources.items():
            if posixpath.basename(mod) in REVERSE_IMPORT_SKIP_BASENAMES:
                continue
            if imps & filtered_hop1:
                hop2_importers.setdefault(changed_file, set()).add(mod)

    hits: dict[str, dict[str, Any]] = {}

    def _record(gpath: str, tier: int, distance: int, reason: str, covered_file: str) -> None:
        entry = hits.get(gpath)
        if entry is None:
            hits[gpath] = {
                "path": gpath,
                "tier": tier,
                "distance": distance,
                "reason": reason,
                "covers": [covered_file],
            }
            return
        if covered_file not in entry["covers"]:
            entry["covers"].append(covered_file)
        if (tier, distance) < (entry["tier"], entry["distance"]):
            entry["tier"] = tier
            entry["distance"] = distance
            entry["reason"] = reason

    gallery_set = set(gallery_paths)
    for target in web_changed:
        target_dir = posixpath.dirname(target)
        target_parent = posixpath.dirname(target_dir)
        target_stem = _stem_key(target)

        # Tier 0a: changed file itself is a gallery file or its companion .gallery.css.
        if target in gallery_set:
            _record(target, 0, 0, "self", target)
        elif target.endswith(".gallery.css"):
            base = target[: -len(".gallery.css")]
            for ext in (".gallery.tsx", ".gallery.ts"):
                if base + ext in gallery_set:
                    _record(base + ext, 0, 0, "companion-style", target)

        # Tier 0b: gallery directly imports the changed file.
        for g, imps in gallery_imports.items():
            if target in imps:
                _record(g, 0, 0, "direct-import", target)

        # Tier 1a: gallery imports a 1-hop importer of the changed file.
        hop1 = {
            m for m in reverse_importers.get(target, set())
            if posixpath.basename(m) not in REVERSE_IMPORT_SKIP_BASENAMES
        }
        if hop1:
            for g, imps in gallery_imports.items():
                if imps & hop1:
                    _record(g, 1, 1, "transitive-import", target)

        # Tier 1b: gallery imports a 2-hop importer of the changed file.
        hop2 = hop2_importers.get(target, set())
        if hop2:
            for g, imps in gallery_imports.items():
                if imps & hop2:
                    _record(g, 1, 2, "transitive-import", target)

        # Tier 2: page-level gallery under webviews/src/pages/<page>/.
        if target.startswith("webviews/src/pages/"):
            parts = target.split("/")
            if len(parts) >= 4:
                page_name = parts[3]
                page_prefix = f"webviews/src/pages/{page_name}/"
                page_key = re.sub(r"[^a-z0-9]", "", page_name.lower())
                for g in gallery_paths:
                    if g.startswith(page_prefix):
                        g_stem = _stem_key(g)
                        dist = 0 if g_stem == page_key else 1
                        _record(g, 2, dist, "page-gallery", target)

        # Tier 3: filename stem match in same folder or immediate parent folder.
        if len(target_stem) >= 5:
            for g in gallery_paths:
                g_dir = posixpath.dirname(g)
                if g_dir not in (target_dir, target_parent):
                    continue
                g_stem = _stem_key(g)
                if g_stem == target_stem:
                    _record(g, 3, 0, "stem-match", target)
                elif target_stem in g_stem:
                    _record(g, 3, 1, "stem-match", target)

    ranked = sorted(
        hits.values(),
        key=lambda item: (
            item["tier"],
            item["distance"],
            -len(item["covers"]),
            -_stem_overlap(item["path"], item["covers"]),
            item["path"],
        ),
    )
    for item in ranked:
        item["covers"] = sorted(item["covers"])
    return ranked[:max_results]


def _load_sibling_module(name: str, path: Path):
    if not path.is_file():
        return None
    cached = sys.modules.get(name)
    if cached is not None and Path(getattr(cached, "__file__", "")) == path:
        return cached
    try:
        spec = importlib.util.spec_from_file_location(name, path)
        if spec is None or spec.loader is None:
            return None
        mod = importlib.util.module_from_spec(spec)
        sys.modules[name] = mod
        spec.loader.exec_module(mod)
        return mod
    except Exception:  # noqa: BLE001 - optional sibling helper in sparse checkouts
        return None


def _select_look_flow(changed: list[str], repo_root: Path) -> tuple[str | None, list[str]]:
    lf = _load_sibling_module("proof_relevance_look_flow", repo_root / "scripts/cmux-next/look_flow.py")
    if lf is None:
        return None, []
    try:
        flows = lf.load_flows(repo_root / "scripts/cmux-next/look-flows")
        flow, paths = lf.select(flows, changed)
    except Exception:  # noqa: BLE001
        return None, []
    return (flow["name"], list(paths)) if flow else (None, [])


def _select_ui_route(changed: list[str], repo_root: Path) -> tuple[str | None, list[str]]:
    ur = _load_sibling_module("proof_relevance_ui_routes", repo_root / "scripts/cmux-next/ui_routes.py")
    routes_file = repo_root / "cmux-tui/crates/cmux-tui/src/cli/app/ui_goto/routes.json"
    if ur is None or not routes_file.is_file():
        return None, []
    try:
        table = ur.load(routes_file)
        entry, target, paths = ur.pick_target(table, changed)
    except Exception:  # noqa: BLE001
        return None, []
    return (target or (entry["id"] if entry else None), list(paths)) if entry else (None, [])


def _flow_covers(flow_name: str, changed: list[str], repo_root: Path) -> list[str] | None:
    """Which paths in CHANGED are covered by FLOW_NAME's current manifest, or None if unavailable."""
    lf = _load_sibling_module("proof_relevance_look_flow", repo_root / "scripts/cmux-next/look_flow.py")
    manifest_path = repo_root / "scripts/cmux-next/look-flows" / f"{flow_name}.json"
    if lf is None or not manifest_path.is_file():
        return None
    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        return list(lf.matched(manifest, changed))
    except Exception:  # noqa: BLE001
        return None


def plan_targets(changed: list[str], repo_root: Path = REPO_ROOT) -> dict[str, Any]:
    """Recommend the fastest targeted proof surface(s) for CHANGED files."""
    normalized = [_norm(p) for p in changed if p]
    visual = [p for p in normalized if is_visual_file(p)]
    if not visual:
        return {
            "visual_files": [],
            "flow": None,
            "flow_matched_paths": [],
            "route": None,
            "route_matched_paths": [],
            "galleries": [],
            "recommended_mode": "none",
            "reason": "no visual UI files changed",
        }
    flow_name, flow_paths = _select_look_flow(normalized, repo_root)
    route_target, route_paths = _select_ui_route(normalized, repo_root)
    galleries = discover_galleries(normalized, repo_root)
    route_base = (route_target or "").split("/", 1)[0]

    if flow_name and any(p in visual for p in flow_paths):
        mode = "flow"
        reason = f"matched dedicated look flow {flow_name!r}"
    elif galleries and (not route_target or route_base in COARSE_ROUTES):
        mode = "gallery"
        reason = (
            f"matched {len(galleries)} targeted gallery entr{'y' if len(galleries) == 1 else 'ies'} "
            f"(avoids slow generic flow on coarse/unmapped route)"
        )
    elif route_target:
        mode = "route"
        reason = f"matched ui goto route {route_target!r}"
    elif galleries:
        mode = "gallery"
        reason = f"matched {len(galleries)} targeted gallery entr{'y' if len(galleries) == 1 else 'ies'}"
    else:
        mode = "generic-walk"
        reason = "no dedicated look flow, ui route, or gallery matched changed visual files"

    return {
        "visual_files": visual,
        "flow": flow_name,
        "flow_matched_paths": flow_paths,
        "route": route_target,
        "route_matched_paths": route_paths,
        "galleries": galleries,
        "recommended_mode": mode,
        "reason": reason,
    }


def _short_name(path: str) -> str:
    return posixpath.basename(path)


def _extract_preplanned_galleries(receipt: dict[str, Any]) -> list[str]:
    plan = receipt.get("plan")
    if not isinstance(plan, dict):
        return []
    raw = plan.get("galleries")
    if not isinstance(raw, list):
        return []
    out: list[str] = []
    for item in raw:
        if isinstance(item, str) and item:
            out.append(_norm(item))
        elif isinstance(item, dict) and isinstance(item.get("path"), str):
            out.append(_norm(item["path"]))
    return out[:MAX_GALLERIES_LISTED]


def _flow_succeeded(
    receipt: dict[str, Any],
    flow_info: dict[str, Any],
    runs: list[dict[str, Any]],
) -> bool:
    """Whether an executed flow completed without errors or failed steps."""
    if flow_info.get("errors"):
        return False
    steps = receipt.get("steps")
    if isinstance(steps, dict):
        steps = steps.get("steps")
    if isinstance(steps, list):
        for step in steps:
            if isinstance(step, dict) and (step.get("ok") is False or step.get("error")):
                return False
    for run in runs:
        name = str(run.get("name") or "")
        if (name == "look" or name.startswith("step ")) and run.get("result") in ("fail", "error"):
            return False
    return True


def analyze_proof(
    changed: list[str] | None,
    receipt: dict[str, Any] | None,
    captures: list[dict[str, Any]] | None,
    runs: list[dict[str, Any]] | None = None,
    repo_root: Path | None = REPO_ROOT,
) -> dict[str, Any]:
    """Determine whether an executed proof actually tested the PR's changed visual surfaces.

    Returns a compact JSON-serializable dict suitable for inclusion in a proof record (`coverage`)
    and rendering into a PR comment. Never mutates `verdict`.
    """
    receipt = receipt if isinstance(receipt, dict) else {}
    captures = [c for c in (captures or []) if isinstance(c, dict)]
    runs = [r for r in (runs or []) if isinstance(r, dict)]

    plan = receipt.get("plan") if isinstance(receipt.get("plan"), dict) else {}
    if changed is None:
        raw_changed = plan.get("changed")
        changed_list = [_norm(str(p)) for p in raw_changed] if isinstance(raw_changed, list) else None
    else:
        changed_list = [_norm(str(p)) for p in changed if p]

    baselined = sum(1 for c in captures if c.get("verdict") in ("same", "changed"))
    captures_changed = sum(1 for c in captures if c.get("verdict") == "changed")

    flow_info = receipt.get("flow") if isinstance(receipt.get("flow"), dict) else {}
    route_info = receipt.get("route") if isinstance(receipt.get("route"), dict) else {}
    steps_source = str(flow_info.get("steps_source") or "")
    executed_flow = flow_info.get("name") if isinstance(flow_info.get("name"), str) and flow_info.get("name") else None
    executed_route = route_info.get("id") if isinstance(route_info.get("id"), str) and route_info.get("id") else None
    route_arrived = bool(route_info.get("arrived"))

    if steps_source.startswith("--state"):
        mode = "state"
    elif steps_source.startswith("look-flows/") or (executed_flow and not steps_source.startswith("generic walk")):
        mode = "flow"
    elif executed_route and executed_route != "look-start":
        mode = "route"
    else:
        mode = "generic-walk"

    if changed_list is None:
        return {
            "status": "unknown",
            "mode": mode,
            "flow": executed_flow,
            "route": executed_route,
            "visual_files": 0,
            "covered_files": [],
            "uncovered_files": [],
            "matched_surfaces": [],
            "suggested_galleries": [],
            "suggested_flows": [],
            "captures_changed": captures_changed,
            "captures_baselined": baselined,
            "flags": [],
            "summary": "changed file list not recorded in receipt",
        }

    visual_files = [p for p in dict.fromkeys(changed_list) if is_visual_file(p)]
    if not visual_files:
        return {
            "status": "no-visual-changes",
            "mode": mode,
            "flow": executed_flow,
            "route": executed_route,
            "visual_files": 0,
            "covered_files": [],
            "uncovered_files": [],
            "matched_surfaces": [],
            "suggested_galleries": [],
            "suggested_flows": [],
            "captures_changed": captures_changed,
            "captures_baselined": baselined,
            "flags": [],
            "summary": "no visual UI files in diff",
        }

    visual_set = set(visual_files)
    covered: set[str] = set()
    matched_surfaces: list[str] = []
    flags: set[str] = set()

    if mode == "state":
        raw_state_targets = flow_info.get("matched_paths") or route_info.get("matched_paths")
        state_targets = (
            [_norm(p) for p in raw_state_targets if _norm(p) in visual_set]
            if isinstance(raw_state_targets, list)
            else []
        )
        if state_targets:
            covered.update(state_targets)
            matched_surfaces.append("state:--state")
        else:
            flags.add("state-targets-undeclared")
    elif mode == "flow" and executed_flow:
        # Prefer the current manifest globs when available so an older over-broad flow run
        # (like blanket transcript-streaming on NextStepCard.tsx) is accurately scored.
        manifest_matched = _flow_covers(executed_flow, visual_files, Path(repo_root)) if repo_root else None
        if manifest_matched is not None:
            flow_covered = [p for p in manifest_matched if p in visual_set]
        else:
            raw_matched = flow_info.get("matched_paths")
            flow_covered = [_norm(p) for p in raw_matched if _norm(p) in visual_set] if isinstance(raw_matched, list) else []
        if not _flow_succeeded(receipt, flow_info, runs):
            flags.add("flow-failed")
        elif flow_covered:
            covered.update(flow_covered)
            matched_surfaces.append(f"flow:{executed_flow}")
    elif mode == "route" and executed_route:
        raw_matched = route_info.get("matched_paths")
        route_matched = [_norm(p) for p in raw_matched if _norm(p) in visual_set] if isinstance(raw_matched, list) else []
        if not route_matched and repo_root is not None:
            _, inferred_paths = _select_ui_route(visual_files, Path(repo_root))
            route_matched = [p for p in inferred_paths if p in visual_set]
        if route_arrived:
            covered.update(route_matched)
            if route_matched:
                matched_surfaces.append(f"route:{executed_route}")
        else:
            flags.add("route-not-arrived")
    else:
        flags.add("generic-fallback")

    uncovered = [p for p in visual_files if p not in covered]
    covered_list = [p for p in visual_files if p in covered]

    # Prioritize galleries & flows for uncovered visual files so covered components do not crowd them out.
    gallery_targets = uncovered if uncovered else visual_files
    discovered_galleries: list[str] = []
    suggested_flows: list[str] = []
    if repo_root is not None and Path(repo_root).is_dir():
        discovered_galleries = [g["path"] for g in discover_galleries(gallery_targets, Path(repo_root))]
        best_flow, best_flow_paths = _select_look_flow(gallery_targets, Path(repo_root))
        if best_flow and any(p in visual_set for p in best_flow_paths) and best_flow != executed_flow:
            suggested_flows.append(best_flow)
    if not discovered_galleries:
        discovered_galleries = _extract_preplanned_galleries(receipt)

    if uncovered:
        flags.add("uncovered-visual-files")
    if discovered_galleries and (uncovered or mode == "generic-walk" or (baselined > 0 and captures_changed == 0)):
        flags.add("dedicated-gallery-available")
    if baselined > 0 and captures_changed == 0:
        flags.add("captures-unchanged")

    route_base = (executed_route or "").split("/", 1)[0]
    coarse_unchanged = (
        mode == "route"
        and route_base in COARSE_ROUTES
        and baselined > 0
        and captures_changed == 0
        and bool(discovered_galleries or suggested_flows)
    )
    if coarse_unchanged:
        flags.add("coarse-route-unchanged")

    unchanged_all = baselined > 0 and captures_changed == 0
    if "state-targets-undeclared" in flags:
        status = "unknown"
    elif unchanged_all and (mode == "generic-walk" or not covered_list or coarse_unchanged):
        status = "unchanged-generic-smoke"
        flags.add("unchanged-generic-smoke")
    elif mode == "generic-walk" or (not covered_list and uncovered):
        status = "generic-fallback"
        flags.add("generic-fallback")
    elif uncovered:
        status = "partial"
    else:
        status = "targeted"

    summary = _build_summary(
        status=status,
        mode=mode,
        executed_flow=executed_flow,
        executed_route=executed_route,
        visual_count=len(visual_files),
        covered=covered_list,
        uncovered=uncovered,
        baselined=baselined,
        captures_changed=captures_changed,
        suggested_galleries=discovered_galleries,
        suggested_flows=suggested_flows,
        flags=flags,
    )

    return {
        "status": status,
        "mode": mode,
        "flow": executed_flow,
        "route": executed_route,
        "visual_files": len(visual_files),
        "covered_files": covered_list[:MAX_FILES_LISTED],
        "uncovered_files": uncovered[:MAX_FILES_LISTED],
        "matched_surfaces": matched_surfaces[:MAX_SURFACES_LISTED],
        "suggested_galleries": discovered_galleries[:MAX_GALLERIES_LISTED],
        "suggested_flows": suggested_flows[:MAX_SURFACES_LISTED],
        "captures_changed": captures_changed,
        "captures_baselined": baselined,
        "flags": sorted(flags),
        "summary": summary,
    }


def _build_summary(
    *,
    status: str,
    mode: str,
    executed_flow: str | None,
    executed_route: str | None,
    visual_count: int,
    covered: list[str],
    uncovered: list[str],
    baselined: int,
    captures_changed: int,
    suggested_galleries: list[str],
    suggested_flows: list[str],
    flags: set[str],
) -> str:
    surface_label = (
        f"flow `{executed_flow}`"
        if mode == "flow" and executed_flow
        else f"route `{executed_route}`"
        if mode == "route" and executed_route
        else "`--state`"
        if mode == "state"
        else "generic walk"
    )
    uncovered_preview = ", ".join(f"`{_short_name(p)}`" for p in uncovered[:3])
    if len(uncovered) > 3:
        uncovered_preview += f" (+{len(uncovered) - 3} more)"

    if "state-targets-undeclared" in flags:
        msg = (
            f"`--state` ran without declared target paths "
            f"(cannot verify coverage of {visual_count} visual file{'s' if visual_count != 1 else ''})"
        )
        if baselined > 0 and captures_changed == 0:
            msg += f"; 0/{baselined} captures changed pixels"
    elif "flow-failed" in flags:
        msg = (
            f"{surface_label} failed before completing "
            f"(0/{visual_count} visual files verified: {uncovered_preview})"
        )
    elif status == "unchanged-generic-smoke":
        if "coarse-route-unchanged" in flags:
            msg = (
                f"0/{baselined} captures changed on coarse {surface_label}; "
                f"changed component may not have been mounted"
            )
        elif not covered and mode == "flow" and executed_flow:
            msg = (
                f"0/{baselined} captures changed on unrelated {surface_label} "
                f"(0/{visual_count} visual files covered: {uncovered_preview})"
            )
        else:
            msg = (
                f"0/{baselined} captures changed on {surface_label} "
                f"({len(covered)}/{visual_count} visual files covered"
                + (f"; uncovered: {uncovered_preview}" if uncovered_preview else "")
                + ")"
            )
    elif status == "generic-fallback":
        msg = (
            f"{surface_label} did not target changed visual files "
            f"({len(covered)}/{visual_count} covered; uncovered: {uncovered_preview})"
        )
    elif status == "partial":
        msg = (
            f"{surface_label} covered {len(covered)}/{visual_count} visual files "
            f"(uncovered: {uncovered_preview})"
        )
    else:
        msg = f"{surface_label} covered {len(covered)}/{visual_count} visual files"
        if baselined > 0 and captures_changed == 0:
            msg += f" (0/{baselined} captures changed pixels)"

    hints: list[str] = []
    if suggested_flows:
        hints.append("suggested flows: " + ", ".join(f"`{f}`" for f in suggested_flows[:2]))
    if suggested_galleries and status != "targeted":
        g_preview = ", ".join(f"`{_short_name(g)}`" for g in suggested_galleries[:3])
        if len(suggested_galleries) > 3:
            g_preview += f" (+{len(suggested_galleries) - 3} more)"
        hints.append("targeted galleries: " + g_preview)
    if hints:
        msg += " — " + "; ".join(hints)
    return msg


def format_coverage_markdown(coverage: dict[str, Any] | None) -> str:
    """Format COVERAGE as a concise markdown line for PR comments (empty when unknown/non-visual)."""
    if not isinstance(coverage, dict):
        return ""
    status = str(coverage.get("status") or "")
    flags = set(coverage.get("flags") or [])
    if status in ("", "no-visual-changes") or (status == "unknown" and "state-targets-undeclared" not in flags):
        return ""
    summary = str(coverage.get("summary") or "").strip()
    if status == "unchanged-generic-smoke":
        badge = "**unchanged-generic-smoke**"
    elif status == "generic-fallback":
        badge = "**generic-fallback**"
    else:
        badge = f"`{status}`"
    return f"Proof coverage: {badge} — {summary}" if summary else f"Proof coverage: {badge}"


def _decode_png_payload(data: bytes) -> tuple[bytes, bytes] | None:
    """Decode PNG IHDR metadata and decompressed IDAT scanlines (ignoring non-pixel chunks & zlib level)."""
    if len(data) < 8 or data[:8] != b"\x89PNG\r\n\x1a\n":
        return None
    ihdr = None
    idat = bytearray()
    pos = 8
    while pos + 12 <= len(data):
        length = struct.unpack(">I", data[pos : pos + 4])[0]
        kind = data[pos + 4 : pos + 8]
        end = pos + 8 + length
        if end + 4 > len(data):
            return None
        chunk_data = data[pos + 8 : end]
        if kind == b"IHDR":
            ihdr = chunk_data
        elif kind == b"IDAT":
            idat.extend(chunk_data)
        elif kind == b"IEND":
            break
        pos = end + 4
    if ihdr is None or not idat:
        return None
    try:
        raw = zlib.decompress(bytes(idat))
    except zlib.error:
        return None
    return (ihdr, raw)


def _compare_images(before_bytes: bytes, after_bytes: bytes) -> tuple[bool, float | None]:
    """Compare two PNG images by pixel content using ui_proof_verdict.diff_ratio when available,
    falling back to PNG IHDR+IDAT decoded scanline comparison so encoding/metadata differences
    never falsely report unchanged pixels as changed."""
    verdict_mod = _load_sibling_module("proof_relevance_ui_proof_verdict", REPO_ROOT / "scripts/ci/ui_proof_verdict.py")
    if verdict_mod is not None and hasattr(verdict_mod, "diff_ratio"):
        try:
            ratio = verdict_mod.diff_ratio(before_bytes, after_bytes)
            if ratio is not None:
                return (ratio == 0.0, ratio)
        except Exception:  # noqa: BLE001
            pass
    before_dec = _decode_png_payload(before_bytes)
    after_dec = _decode_png_payload(after_bytes)
    if before_dec is not None and after_dec is not None:
        same = before_dec == after_dec
        return (same, 0.0 if same else None)
    same = before_bytes == after_bytes
    return (same, 0.0 if same else None)


def _captures_from_out(out: Path) -> list[dict[str, Any]]:
    """Best-effort capture list directly from a look output directory (for CLI analyze / hot-verify-ci)."""
    captures: list[dict[str, Any]] = []
    after_dir = out / "after"
    before_dir = out / "before"
    if after_dir.is_dir():
        for png in sorted(after_dir.glob("*.png")):
            before = before_dir / png.name
            if before.is_file():
                same, ratio = _compare_images(before.read_bytes(), png.read_bytes())
                captures.append({
                    "name": f"after/{png.name}",
                    "verdict": "same" if same else "changed",
                    "diff_ratio": ratio,
                })
            else:
                captures.append({"name": f"after/{png.name}", "verdict": "new", "diff_ratio": None})
    flow_dir = out / "flow"
    if flow_dir.is_dir():
        for png in sorted(flow_dir.glob("after-*.png")):
            stem = png.name[len("after-"):]
            before = flow_dir / f"before-{stem}"
            if before.is_file():
                same, ratio = _compare_images(before.read_bytes(), png.read_bytes())
                captures.append({
                    "name": f"flow/{png.name}",
                    "verdict": "same" if same else "changed",
                    "diff_ratio": ratio,
                })
            else:
                captures.append({"name": f"flow/{png.name}", "verdict": "unbaselined", "diff_ratio": None})
    return captures


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Plan targeted UI proof surfaces and score proof relevance.")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_plan = sub.add_parser("plan", help="Plan targeted flows, routes, and galleries for changed paths.")
    p_plan.add_argument("--repo", default=str(REPO_ROOT), help="Repository root (default: this repo)")
    p_plan.add_argument("--json", action="store_true", help="Emit JSON output")
    p_plan.add_argument("paths", nargs="+", help="Changed file paths")

    p_analyze = sub.add_parser("analyze", help="Analyze a hot-verify look directory for proof relevance.")
    p_analyze.add_argument("--out", required=True, help="hot-verify look output directory")
    p_analyze.add_argument("--repo", default=str(REPO_ROOT), help="Repository root (default: this repo)")
    p_analyze.add_argument("--changed", nargs="*", default=None, help="Override changed paths")
    p_analyze.add_argument("--json", action="store_true", help="Emit JSON output")

    args = parser.parse_args(argv)
    repo = Path(args.repo).resolve()

    if args.cmd == "plan":
        result = plan_targets(args.paths, repo_root=repo)
        if args.json:
            print(json.dumps(result, indent=2))
        else:
            print(f"recommended_mode: {result['recommended_mode']} ({result['reason']})")
            if result["flow"]:
                print(f"flow: {result['flow']} ({len(result['flow_matched_paths'])} paths)")
            if result["route"]:
                print(f"route: {result['route']} ({len(result['route_matched_paths'])} paths)")
            if result["galleries"]:
                print("galleries:")
                for g in result["galleries"]:
                    print(f"  - {g['path']} (tier {g['tier']}, {g['reason']})")
        return 0

    if args.cmd == "analyze":
        out = Path(args.out).resolve()
        receipt_path = out / "receipt.json"
        receipt = json.loads(receipt_path.read_text(encoding="utf-8")) if receipt_path.is_file() else {}
        captures = _captures_from_out(out)
        cov = analyze_proof(args.changed, receipt, captures, repo_root=repo)
        if args.json:
            print(json.dumps(cov, indent=2))
        else:
            print(format_coverage_markdown(cov) or cov["summary"])
        return 0

    return 2


if __name__ == "__main__":
    sys.exit(main())
