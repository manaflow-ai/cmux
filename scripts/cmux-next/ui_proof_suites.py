#!/usr/bin/env python3
"""Host-World Scenario-Driven PR UI-Proof Registry, Semantic Selector, and Fixture Loader.

Declarative scenario suites live under scripts/cmux-next/ui-proof-suites/*.json.
Given a PR's changed files, optional unified diff hunks, PR title/body/labels, or explicit
suite overrides, this tool decides *which* meaningful Host-World scenarios should run (and
explains *why* in --plan), skips cleanly with zero false triggers on non-visual PRs, and
materializes deterministic isolated Host-World state fixtures for replay on both native
macOS Host World (60/120 Hz virtual display) and warm webview daemons.

Usage:
  ui_proof_suites.py list [--json]
  ui_proof_suites.py validate [--suites-dir DIR] [--json]
  ui_proof_suites.py plan [--git-range A..B | --files F...] [--diff-file PATH]
                          [--pr-title TEXT] [--pr-body TEXT] [--pr-label L]...
                          [--suite NAME]... [--all-suites] [--max-suites N] [--json]
  ui_proof_suites.py materialize --suite NAME --out DIR [--json]
  ui_proof_suites.py run [--git-range A..B | --files F... | --suite NAME...]
                         --out DIR [--dry-run] [--json]

Stdlib only.
"""
from __future__ import annotations

import argparse
import fnmatch
import hashlib
import json
import re
import struct
import subprocess
import sys
import time
import zlib
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))
import ui_proof_exec  # noqa: E402

suite_to_flow = ui_proof_exec.suite_to_flow
unsupported_native_actions = ui_proof_exec.unsupported_native_actions
REPO_ROOT = HERE.parents[1]
SUITE_DIR = HERE / "ui-proof-suites"

SUITE_SCHEMA = "cmux.ui-proof-suite.v1"
PLAN_SCHEMA = "cmux.ui-proof-plan.v1"
FIXTURE_SCHEMA = "cmux.host-world-fixture.v1"

NAME_RE = re.compile(r"^[a-z][a-z0-9-]{0,47}$")
ALLOWED_BACKENDS = ("host-world-native", "warm-web-daemon", "dual")
ALLOWED_FPS = (60, 120)
ALLOWED_FORMATS = ("mp4", "webm")

SUITE_REQUIRED_KEYS = frozenset({
    "schema", "name", "title", "why", "backend", "capture", "budgets",
    "triggers", "fixture", "steps", "assertions",
})
SUITE_ALLOWED_KEYS = SUITE_REQUIRED_KEYS | frozenset({"cleanup", "web_shots"})
ALLOWED_THEMES = ("dark", "light", "tinted")
ALLOWED_WAIT_UNTIL = ("load", "domcontentloaded", "networkidle", "commit")
ALLOWED_SHOT_ACTION_TYPES = (
    "hover", "click", "fill", "type", "press", "scroll", "waitForSelector", "waitMs",
)
WEB_SHOT_ALLOWED_KEYS = frozenset({
    "name", "label", "gallery", "url", "theme", "themes", "viewport", "scale",
    "full_page", "clip_selector", "wait_until", "wait_for", "selectors",
    "hit_test_selectors", "no_overlap_selectors", "css_vars", "expected_css_vars",
    "actions", "telemetry", "telemetry_frames", "telemetry_scroll",
    "check_overflow", "check_clipped_text", "check_contrast", "min_contrast",
    "check_runtime_hygiene", "timeout_ms", "diff_threshold",
})

# Visual path rules aligned with scripts/ci/ui_proof_verdict.py.
WEB_VISUAL_PREFIXES = ("webviews/src/", "webviews/index.html")
WEB_VISUAL_GLOBS = ("webviews/*-page.html",)
APP_VISUAL_PREFIXES = (
    "Packages/macOS/",
    "Packages/Shared/",
    "Native/",
    "Resources/",
    "Assets.xcassets/",
    "AppIcon.icon/",
    "App/",
)
NOT_VISUAL_GLOBS = (
    "*/Tests/*",
    "*Tests.swift",
    "*/test/*",
    "*/tests/*",
    "*/__tests__/*",
    "*.test.*",
    "*.spec.*",
    "*/bench/*",
    "*.bench.*",
    "*/fixtures/*",
    "*.md",
    "*.xcstrings",
    "*.strings",
    "*/dev-server/*",
    "Resources/Info.plist",
    "*.entitlements",
    "Packages/macOS/CmuxNext/app-ffi-pin.json",
    "*.gallery.*",
)

VISUAL_NONE_RE = re.compile(r"^[ \t]*Visual:[ \t]*none\b", re.IGNORECASE | re.MULTILINE)
EXPLICIT_SUITES_RE = re.compile(
    r"^[ \t]*UI-Proof-Suites?:[ \t]*(?P<val>[^\r\n]+)$", re.IGNORECASE | re.MULTILINE
)
LABEL_PREFIX = "ui-proof:suite/"
IDENT_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_]{2,64}")

FIXTURE_PNG_TOKEN = "${host_world:fixture_png}"
FIXTURE_ROOT_TOKEN = "${host_world:root}"

# Scoring weights for semantic PR-diff -> suite selection.
WEIGHT_PATH = 10
WEIGHT_SYMBOL = 4
WEIGHT_INTENT = 3
WEIGHT_ROUTE = 2
DEFAULT_MAX_SUITES = 4


class SuiteError(ValueError):
    """Invalid scenario suite manifest or unknown explicit suite."""


def glob_to_regex(pattern: str) -> re.Pattern[str]:
    out = []
    i = 0
    n = len(pattern)
    while i < n:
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
    return re.compile("^" + "".join(out) + "$")


def is_visual_path(path: str) -> bool:
    """True when PATH can change desktop pixels a user sees."""
    norm = path.strip().lstrip("./")
    if not norm:
        return False
    in_root = (
        norm.startswith(WEB_VISUAL_PREFIXES)
        or norm.startswith(APP_VISUAL_PREFIXES)
        or any(fnmatch.fnmatch(norm, pat) for pat in WEB_VISUAL_GLOBS)
    )
    if not in_root:
        return False
    for pat in NOT_VISUAL_GLOBS:
        if fnmatch.fnmatch(norm, pat) or fnmatch.fnmatch("/" + norm, pat):
            return False
    return True


def is_web_visual_path(path: str) -> bool:
    """True when PATH is a webview visual file (no native macOS Swift/Resources pixels)."""
    if not is_visual_path(path):
        return False
    norm = path.strip().lstrip("./")
    return norm.startswith(WEB_VISUAL_PREFIXES) or any(fnmatch.fnmatch(norm, pat) for pat in WEB_VISUAL_GLOBS)


def web_shots_problems(web_shots: Any, *, required: bool = False) -> list[str]:
    """Validate optional (or required for warm-web-daemon) web_shots entries."""
    if web_shots is None:
        return ["warm-web-daemon suites must declare a non-empty web_shots list"] if required else []
    if not isinstance(web_shots, list) or not web_shots:
        return ["web_shots must be a non-empty list of shot objects"]
    errs: list[str] = []
    seen_names: set[str] = set()
    for idx, shot in enumerate(web_shots):
        prefix = f"web_shots[{idx}]"
        if not isinstance(shot, dict):
            errs.append(f"{prefix} must be an object")
            continue
        unknown = sorted(set(shot) - WEB_SHOT_ALLOWED_KEYS)
        if unknown:
            errs.append(f"{prefix}: unknown key(s): {', '.join(unknown)}")
        name = shot.get("name")
        if not isinstance(name, str) or not NAME_RE.fullmatch(name):
            errs.append(f"{prefix}.name must match ^[a-z][a-z0-9-]{{0,47}}$")
        elif name in seen_names:
            errs.append(f"{prefix}.name duplicate {name!r}")
        else:
            seen_names.add(name)
        gallery = shot.get("gallery")
        url = shot.get("url")
        has_gallery = isinstance(gallery, str) and bool(gallery.strip())
        has_url = isinstance(url, str) and bool(url.strip())
        if has_gallery == has_url:
            errs.append(f"{prefix} must specify exactly one non-empty string of gallery or url")
        if "label" in shot and (not isinstance(shot["label"], str) or not shot["label"].strip()):
            errs.append(f"{prefix}.label must be a non-empty string")
        if "theme" in shot and shot["theme"] not in ALLOWED_THEMES:
            errs.append(f"{prefix}.theme must be one of {', '.join(ALLOWED_THEMES)}")
        if "themes" in shot:
            themes = shot["themes"]
            if not isinstance(themes, list) or not themes or not all(t in ALLOWED_THEMES for t in themes):
                errs.append(f"{prefix}.themes must be a non-empty list of {', '.join(ALLOWED_THEMES)}")
        if "viewport" in shot:
            vp = shot["viewport"]
            if (
                not isinstance(vp, dict)
                or not isinstance(vp.get("width"), int)
                or vp["width"] <= 0
                or not isinstance(vp.get("height"), int)
                or vp["height"] <= 0
            ):
                errs.append(f"{prefix}.viewport must have positive integer width and height")
        if "scale" in shot:
            sc = shot["scale"]
            if isinstance(sc, bool) or not isinstance(sc, (int, float)) or sc <= 0:
                errs.append(f"{prefix}.scale must be a positive number")
        if "wait_until" in shot and shot["wait_until"] not in ALLOWED_WAIT_UNTIL:
            errs.append(f"{prefix}.wait_until must be one of {', '.join(ALLOWED_WAIT_UNTIL)}")
        for str_key in ("clip_selector", "wait_for", "telemetry_scroll"):
            if str_key in shot and (not isinstance(shot[str_key], str) or not shot[str_key].strip()):
                errs.append(f"{prefix}.{str_key} must be a non-empty string")
        for list_key in ("selectors", "hit_test_selectors", "no_overlap_selectors", "css_vars"):
            if list_key in shot:
                vals = shot[list_key]
                if not isinstance(vals, list) or not all(isinstance(v, str) and v.strip() for v in vals):
                    errs.append(f"{prefix}.{list_key} must be a list of non-empty strings")
        if "expected_css_vars" in shot:
            ev = shot["expected_css_vars"]
            if not isinstance(ev, dict) or not all(
                isinstance(k, str) and k.strip() and isinstance(v, str) for k, v in ev.items()
            ):
                errs.append(f"{prefix}.expected_css_vars must be a string->string object")
        if "actions" in shot:
            acts = shot["actions"]
            if not isinstance(acts, list):
                errs.append(f"{prefix}.actions must be a list")
            else:
                for aidx, act in enumerate(acts):
                    if not isinstance(act, dict) or act.get("type") not in ALLOWED_SHOT_ACTION_TYPES:
                        errs.append(
                            f"{prefix}.actions[{aidx}].type must be one of {', '.join(ALLOWED_SHOT_ACTION_TYPES)}"
                        )
        for bool_key in ("full_page", "telemetry", "check_overflow", "check_clipped_text", "check_contrast", "check_runtime_hygiene"):
            if bool_key in shot and not isinstance(shot[bool_key], bool):
                errs.append(f"{prefix}.{bool_key} must be a boolean")
        if "telemetry_frames" in shot:
            tf = shot["telemetry_frames"]
            if isinstance(tf, bool) or not isinstance(tf, int) or tf < 0:
                errs.append(f"{prefix}.telemetry_frames must be a non-negative integer")
        if "timeout_ms" in shot:
            tm = shot["timeout_ms"]
            if isinstance(tm, bool) or not isinstance(tm, int) or tm <= 0:
                errs.append(f"{prefix}.timeout_ms must be a positive integer")
        if "min_contrast" in shot:
            mc = shot["min_contrast"]
            if isinstance(mc, bool) or not isinstance(mc, (int, float)) or mc <= 0:
                errs.append(f"{prefix}.min_contrast must be a positive number")
        if "diff_threshold" in shot:
            dt = shot["diff_threshold"]
            if isinstance(dt, bool) or not isinstance(dt, (int, float)) or dt < 0:
                errs.append(f"{prefix}.diff_threshold must be a non-negative number")
    return errs


def click_readback_problems(steps: list[Any]) -> list[str]:
    """Every element click must be preceded by a look wait and followed by a look readback before the next shot."""
    errs: list[str] = []
    for idx, step in enumerate(steps):
        if not isinstance(step, dict):
            errs.append(f"steps[{idx}] must be an object")
            continue
        click = step.get("click")
        if not isinstance(click, dict):
            continue
        element = click.get("element")
        if isinstance(element, dict):
            prev = next(
                (s for s in reversed(steps[:idx]) if isinstance(s, dict) and ("look" in s or "click" in s)),
                None,
            )
            look = prev.get("look") if isinstance(prev, dict) else None
            if not (isinstance(look, dict) and look.get("element") == element and not look.get("absent")):
                errs.append(f"steps[{idx}]: click on element must be preceded by a matching look wait")
        later = [s for s in steps[idx + 1:] if isinstance(s, dict)]
        until = next((i for i, s in enumerate(later) if "shot" in s or "click" in s), len(later))
        if not any("look" in s for s in later[:until]):
            errs.append(f"steps[{idx}]: click must be verified by a look step before the next shot")
    return errs


def problems(manifest: Any) -> list[str]:
    """Return validation errors for MANIFEST; empty list means valid."""
    if not isinstance(manifest, dict):
        return ["suite manifest must be a JSON object"]
    errs: list[str] = []
    unknown = sorted(set(manifest) - SUITE_ALLOWED_KEYS)
    if unknown:
        errs.append(f"unknown key(s): {', '.join(unknown)}")
    missing = sorted(SUITE_REQUIRED_KEYS - set(manifest))
    if missing:
        errs.append(f"missing required key(s): {', '.join(missing)}")
    if manifest.get("schema") != SUITE_SCHEMA:
        errs.append(f"schema must be {SUITE_SCHEMA!r}")
    name = manifest.get("name")
    if not isinstance(name, str) or not NAME_RE.fullmatch(name):
        errs.append("name must match ^[a-z][a-z0-9-]{0,47}$")
    for field in ("title", "why"):
        if not isinstance(manifest.get(field), str) or not manifest[field].strip():
            errs.append(f"{field} must be a non-empty string")
    if manifest.get("backend") not in ALLOWED_BACKENDS:
        errs.append(f"backend must be one of {', '.join(ALLOWED_BACKENDS)}")

    capture = manifest.get("capture")
    if not isinstance(capture, dict):
        errs.append("capture must be an object")
    else:
        if capture.get("fps") not in ALLOWED_FPS:
            errs.append(f"capture.fps must be one of {ALLOWED_FPS}")
        if capture.get("format") not in ALLOWED_FORMATS:
            errs.append(f"capture.format must be one of {ALLOWED_FORMATS}")
        dur = capture.get("max_duration_s")
        if not isinstance(dur, (int, float)) or dur <= 0 or dur > 60:
            errs.append("capture.max_duration_s must be in (0, 60]")

    budgets = manifest.get("budgets")
    if not isinstance(budgets, dict):
        errs.append("budgets must be an object")
    else:
        for k in ("p95_frame_ms", "p99_frame_ms", "max_dropped_frames", "max_dropped_pct"):
            v = budgets.get(k)
            if not isinstance(v, (int, float)) or v < 0:
                errs.append(f"budgets.{k} must be a non-negative number")

    triggers = manifest.get("triggers")
    if not isinstance(triggers, dict):
        errs.append("triggers must be an object")
    else:
        paths = triggers.get("paths")
        if not isinstance(paths, list) or not paths or not all(
            isinstance(p, str) and p and not p.startswith("/") for p in paths
        ):
            errs.append("triggers.paths must be a non-empty list of relative globs")
        for list_key in ("symbols", "intent_keywords", "routes"):
            vals = triggers.get(list_key, [])
            if not isinstance(vals, list) or not all(isinstance(v, str) and v.strip() for v in vals):
                errs.append(f"triggers.{list_key} must be a list of non-empty strings")

    fixture = manifest.get("fixture")
    if not isinstance(fixture, dict):
        errs.append("fixture must be an object")
    else:
        if not isinstance(fixture.get("id"), str) or not NAME_RE.fullmatch(fixture["id"]):
            errs.append("fixture.id must match ^[a-z][a-z0-9-]{0,47}$")
        if not isinstance(fixture.get("seed"), int):
            errs.append("fixture.seed must be an integer")
        if not isinstance(fixture.get("host_world"), dict):
            errs.append("fixture.host_world must be an object")

    steps = manifest.get("steps")
    if not isinstance(steps, list) or not steps:
        errs.append("steps must be a non-empty list")
    else:
        if not any(isinstance(s, dict) and s.get("shot") for s in steps):
            errs.append("steps must include at least one shot/keyframe step")
        errs.extend(click_readback_problems(steps))

    assertions = manifest.get("assertions")
    if not isinstance(assertions, list) or not assertions or not all(
        isinstance(a, str) and a.strip() for a in assertions
    ):
        errs.append("assertions must be a non-empty list of strings")

    cleanup = manifest.get("cleanup", [])
    if not isinstance(cleanup, list) or not all(isinstance(s, dict) for s in cleanup):
        errs.append("cleanup must be a list of objects")

    errs.extend(web_shots_problems(manifest.get("web_shots"), required=manifest.get("backend") == "warm-web-daemon"))

    return errs


def load_suites(directory: Path = SUITE_DIR) -> list[dict[str, Any]]:
    """Load and validate every suite manifest in DIRECTORY sorted by name."""
    if not directory.is_dir():
        raise SuiteError(f"suites directory not found: {directory}")
    suites: list[dict[str, Any]] = []
    for path in sorted(directory.glob("*.json")):
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, ValueError) as exc:
            raise SuiteError(f"{path.name}: {exc}") from exc
        errs = problems(data)
        if errs:
            raise SuiteError(f"{path.name}: {'; '.join(errs)}")
        if data["name"] != path.stem:
            raise SuiteError(f"{path.name}: name {data['name']!r} does not match filename {path.stem!r}")
        suites.append(data)
    if not suites:
        raise SuiteError(f"no suite manifests found in {directory}")
    return suites


def parse_pr_explicit_suites(
    pr_body: str | None = None,
    pr_labels: list[str] | None = None,
    cli_suites: list[str] | None = None,
    all_suites: bool = False,
) -> tuple[list[str], bool, bool]:
    """Extract explicit suite picks from CLI, PR body (`UI-Proof-Suites:`), and labels (`ui-proof:suite/<name>`).

    Returns (requested_names, explicit_none, explicit_all).
    """
    requested: list[str] = []
    explicit_none = False
    explicit_all = bool(all_suites)

    def add_token(raw: str) -> None:
        nonlocal explicit_none, explicit_all
        tok = raw.strip("`'\" \t").lower()
        if not tok:
            return
        if tok == "none":
            explicit_none = True
            return
        if tok == "all":
            explicit_all = True
            return
        if tok not in requested:
            requested.append(tok)

    for item in cli_suites or []:
        for part in re.split(r"[,\s]+", item):
            add_token(part)

    if pr_body:
        for match in EXPLICIT_SUITES_RE.finditer(pr_body):
            for part in re.split(r"[,\s]+", match.group("val")):
                add_token(part)

    for label in pr_labels or []:
        low = label.strip().lower()
        if low.startswith(LABEL_PREFIX):
            add_token(low[len(LABEL_PREFIX):])

    return requested, explicit_none, explicit_all


def parse_diff_symbols(diff_text: str | None) -> dict[str, set[str]]:
    """Extract identifier tokens from added/removed lines of a unified diff, keyed by repo-relative path."""
    per_file: dict[str, set[str]] = {}
    if not diff_text:
        return per_file
    current_file: str | None = None
    for line in diff_text.splitlines():
        if line.startswith("+++ b/"):
            current_file = line[6:].strip()
            per_file.setdefault(current_file, set())
        elif line.startswith("--- a/") and current_file is None:
            current_file = line[6:].strip()
            per_file.setdefault(current_file, set())
        elif current_file and (line.startswith("+") or line.startswith("-")):
            if line.startswith("+++") or line.startswith("---"):
                continue
            per_file[current_file].update(IDENT_RE.findall(line[1:]))
    return per_file


def _git_info(git_range: str, repo: Path = REPO_ROOT) -> tuple[list[str], str, str]:
    """Read changed file paths, unified diff, and commit subjects for GIT_RANGE."""
    names = subprocess.run(
        ["git", "-C", str(repo), "diff", "--name-only", git_range],
        check=True, capture_output=True, text=True, timeout=15,
    ).stdout.splitlines()
    diff_text = subprocess.run(
        ["git", "-C", str(repo), "diff", "-U0", "--no-color", git_range],
        check=True, capture_output=True, text=True, timeout=20,
    ).stdout
    subjects = subprocess.run(
        ["git", "-C", str(repo), "log", "--format=%s", git_range],
        check=True, capture_output=True, text=True, timeout=15,
    ).stdout.strip()
    return [n.strip() for n in names if n.strip()], diff_text, subjects


def plan_suites(
    suites: list[dict[str, Any]],
    changed_files: list[str],
    *,
    diff_text: str | None = None,
    pr_title: str = "",
    pr_body: str = "",
    pr_labels: list[str] | None = None,
    cli_suites: list[str] | None = None,
    all_suites: bool = False,
    max_suites: int = DEFAULT_MAX_SUITES,
) -> dict[str, Any]:
    """Select relevant Host-World scenario suites for a PR diff and explain every decision."""
    t0 = time.monotonic()
    by_name = {s["name"]: s for s in suites}

    visual_files = [p.strip().lstrip("./") for p in changed_files if is_visual_path(p)]
    non_visual_files = [p.strip().lstrip("./") for p in changed_files if p.strip() and not is_visual_path(p)]

    explicit_names, explicit_none, explicit_all = parse_pr_explicit_suites(
        pr_body=pr_body, pr_labels=pr_labels, cli_suites=cli_suites, all_suites=all_suites
    )
    unknown_suites = [n for n in explicit_names if n not in by_name]
    valid_explicit = [n for n in explicit_names if n in by_name]

    visual_none_declared = bool(VISUAL_NONE_RE.search(pr_body or ""))
    has_explicit_pick = bool(valid_explicit or explicit_all)

    # Clean skip: explicit none, Visual: none without explicit override, or zero visual files changed without override.
    if explicit_none and not has_explicit_pick:
        return _plan_result(
            status="skipped",
            visual_required=False,
            skip_reason="UI-Proof-Suites: none declared",
            selection_mode="skipped",
            selected=[],
            visual_files=visual_files,
            non_visual_files=non_visual_files,
            unknown_suites=unknown_suites,
            elapsed_ms=(time.monotonic() - t0) * 1000.0,
        )
    if visual_none_declared and not has_explicit_pick:
        return _plan_result(
            status="skipped",
            visual_required=False,
            skip_reason="Visual: none declared in PR body",
            selection_mode="skipped",
            selected=[],
            visual_files=visual_files,
            non_visual_files=non_visual_files,
            unknown_suites=unknown_suites,
            elapsed_ms=(time.monotonic() - t0) * 1000.0,
        )
    if not visual_files and not has_explicit_pick:
        return _plan_result(
            status="skipped",
            visual_required=False,
            skip_reason="no desktop visual files changed",
            selection_mode="skipped",
            selected=[],
            visual_files=visual_files,
            non_visual_files=non_visual_files,
            unknown_suites=unknown_suites,
            elapsed_ms=(time.monotonic() - t0) * 1000.0,
        )

    # Extract symbols ONLY from visual files so backend diffs never false-trigger visual suites.
    diff_symbols_by_file = parse_diff_symbols(diff_text)
    visual_diff_symbols: set[str] = set()
    for fpath, syms in diff_symbols_by_file.items():
        if is_visual_path(fpath):
            visual_diff_symbols.update(syms)
    visual_diff_symbols_low = {s.lower() for s in visual_diff_symbols}

    intent_corpus = f"{pr_title}\n{pr_body}".lower()
    has_native_visual_files = any(not is_web_visual_path(p) for p in visual_files)

    scored: list[dict[str, Any]] = []
    if explicit_all:
        for suite in suites:
            scored.append(_selected_entry(
                suite,
                score=100,
                reasons=["explicitly selected via --all-suites / UI-Proof-Suites: all"],
                matched_paths=[],
                matched_symbols=[],
                matched_intents=[],
                explicit=True,
            ))
    else:
        for suite in suites:
            name = suite["name"]
            trig = suite["triggers"]
            globs = [glob_to_regex(g) for g in trig.get("paths", [])]
            matched_paths = [p for p in visual_files if any(g.fullmatch(p) for g in globs)]

            matched_symbols = [
                sym for sym in trig.get("symbols", [])
                if sym in visual_diff_symbols or sym.lower() in visual_diff_symbols_low
            ]
            # Intent keywords only contribute when visual files changed (prevents backend title false positives),
            # and native-only suites do not false-trigger on pure-webview PRs purely from title/body keywords.
            allow_intent = bool(visual_files) and (
                suite["backend"] != "host-world-native"
                or has_native_visual_files
                or bool(matched_paths)
                or bool(matched_symbols)
            )
            matched_intents = (
                [kw for kw in trig.get("intent_keywords", []) if kw.lower() in intent_corpus]
                if allow_intent
                else []
            )

            is_explicit = name in valid_explicit
            score = (
                len(matched_paths) * WEIGHT_PATH
                + len(matched_symbols) * WEIGHT_SYMBOL
                + len(matched_intents) * WEIGHT_INTENT
            )
            if not is_explicit and score == 0:
                continue

            reasons: list[str] = []
            if is_explicit:
                reasons.append("explicitly requested via CLI / PR body / label")
                score += 1000
            if matched_paths:
                sample = ", ".join(matched_paths[:3])
                more = f" (+{len(matched_paths) - 3} more)" if len(matched_paths) > 3 else ""
                reasons.append(f"matched {len(matched_paths)} visual path(s): {sample}{more}")
            if matched_symbols:
                reasons.append(f"matched diff symbol(s): {', '.join(matched_symbols[:5])}")
            if matched_intents:
                reasons.append(f"matched PR intent: {', '.join(repr(k) for k in matched_intents[:4])}")

            scored.append(_selected_entry(
                suite,
                score=score,
                reasons=reasons,
                matched_paths=matched_paths,
                matched_symbols=matched_symbols,
                matched_intents=matched_intents,
                explicit=is_explicit,
            ))

    scored.sort(key=lambda item: (-item["score"], item["name"]))
    if not explicit_all and max_suites > 0:
        explicit_items = [s for s in scored if s["explicit"]]
        semantic_items = [s for s in scored if not s["explicit"]]
        cap = max(max_suites, len(explicit_items))
        scored = explicit_items + semantic_items[: max(0, cap - len(explicit_items))]

    if valid_explicit or explicit_all:
        has_semantic = any(not s["explicit"] for s in scored)
        mode = "explicit+semantic" if has_semantic else "explicit"
    elif scored:
        mode = "semantic"
    else:
        return _plan_result(
            status="skipped",
            visual_required=bool(visual_files),
            skip_reason="visual files changed, but no registered scenario suite matched (use --suite or add a suite)",
            selection_mode="unmatched",
            selected=[],
            visual_files=visual_files,
            non_visual_files=non_visual_files,
            unknown_suites=unknown_suites,
            elapsed_ms=(time.monotonic() - t0) * 1000.0,
        )

    return _plan_result(
        status="run",
        visual_required=True,
        skip_reason=None,
        selection_mode=mode,
        selected=scored,
        visual_files=visual_files,
        non_visual_files=non_visual_files,
        unknown_suites=unknown_suites,
        elapsed_ms=(time.monotonic() - t0) * 1000.0,
    )


def _selected_entry(
    suite: dict[str, Any],
    *,
    score: int,
    reasons: list[str],
    matched_paths: list[str],
    matched_symbols: list[str],
    matched_intents: list[str],
    explicit: bool,
) -> dict[str, Any]:
    return {
        "name": suite["name"],
        "title": suite["title"],
        "why": suite["why"],
        "backend": suite["backend"],
        "fps": suite["capture"]["fps"],
        "format": suite["capture"]["format"],
        "fixture_id": suite["fixture"]["id"],
        "gallery_entry": suite["fixture"].get("gallery_entry"),
        "web_shots_count": len(suite.get("web_shots") or []),
        "budgets": suite["budgets"],
        "score": score,
        "explicit": explicit,
        "reasons": reasons,
        "matched_paths": matched_paths,
        "matched_symbols": matched_symbols,
        "matched_intents": matched_intents,
    }


def recommend_backend(selected: list[dict[str, Any]], visual_files: list[str]) -> str | None:
    """Recommend execution backend for CI/fleet routing.

    Returns warm-web-daemon when every selected suite supports warm-web-daemon AND
    all changed visual files are web-only (or explicit warm-web-daemon-only pick),
    otherwise host-world-native or dual.
    """
    if not selected:
        return None
    backends = {str(item.get("backend") or "host-world-native") for item in selected}
    all_support_web = all(b in ("warm-web-daemon", "dual") for b in backends)
    all_support_native = all(b in ("host-world-native", "dual") for b in backends)
    has_native_files = any(not is_web_visual_path(p) for p in visual_files)
    has_web_files = any(is_web_visual_path(p) for p in visual_files)

    if all_support_web and not has_native_files and (has_web_files or backends == {"warm-web-daemon"}):
        return "warm-web-daemon"
    if all_support_native and (
        not all_support_web
        or (has_native_files and not has_web_files)
        or backends == {"host-world-native"}
    ):
        return "host-world-native"
    return "dual"


def _plan_result(
    *,
    status: str,
    visual_required: bool,
    skip_reason: str | None,
    selection_mode: str,
    selected: list[dict[str, Any]],
    visual_files: list[str],
    non_visual_files: list[str],
    unknown_suites: list[str],
    elapsed_ms: float,
) -> dict[str, Any]:
    return {
        "schema": PLAN_SCHEMA,
        "status": status,
        "visual_required": visual_required,
        "skip_reason": skip_reason,
        "selection_mode": selection_mode,
        "recommended_backend": recommend_backend(selected, visual_files) if status == "run" else None,
        "selected": selected,
        "changed_visual_files": visual_files,
        "ignored_non_visual_files": non_visual_files,
        "unknown_suites": unknown_suites,
        "elapsed_ms": round(elapsed_ms, 2),
    }


def write_deterministic_png(dest: Path, seed: int, width: int = 320, height: int = 200) -> Path:
    """Write a deterministic PNG seeded by SEED using stdlib zlib (zero external deps)."""
    rows = bytearray()
    shift = (seed * 37) % 128
    for y in range(height):
        rows.append(0)
        for x in range(width):
            r = (40 + (180 * x) // width + shift) % 256
            g = (80 + (140 * y) // height) % 256
            b = (210 - (120 * x) // width) % 256
            rows += bytes((r, g, b))

    def chunk(kind: bytes, body: bytes) -> bytes:
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body) & 0xFFFFFFFF)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    data = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(bytes(rows), 9)) + chunk(b"IEND", b"")
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_bytes(data)
    return dest


def _substitute_tokens(value: Any, replacements: dict[str, str]) -> Any:
    if isinstance(value, str):
        out = value
        for k, v in replacements.items():
            out = out.replace(k, v)
        return out
    if isinstance(value, list):
        return [_substitute_tokens(v, replacements) for v in value]
    if isinstance(value, dict):
        return {k: _substitute_tokens(v, replacements) for k, v in value.items()}
    return value


def materialize_fixture(suite: dict[str, Any], out_dir: Path) -> dict[str, Any]:
    """Build an isolated, deterministic Host-World fixture state tree for SUITE under OUT_DIR."""
    t0 = time.monotonic()
    root = out_dir.resolve()
    home_dir = root / "home"
    data_dir = root / "data"
    state_dir = root / "state"
    fixtures_dir = root / "fixtures"
    for d in (home_dir, data_dir, state_dir, fixtures_dir):
        d.mkdir(parents=True, exist_ok=True)

    fixture = suite["fixture"]
    seed = int(fixture["seed"])
    fixture_png = write_deterministic_png(fixtures_dir / "fixture.png", seed=seed)

    hw_spec = fixture["host_world"]
    n_ws = int(hw_spec.get("workspaces", 2))
    n_sessions = int(hw_spec.get("sessions", 4))
    n_turns = int(hw_spec.get("transcript_turns", 12))

    # Build deterministic synthetic workspaces, sessions, and transcript summary (never touches real user files).
    workspaces = [
        {
            "id": f"ws-{seed}-{i:03d}",
            "name": f"Workspace {i + 1}",
            "status": ("active", "waiting", "done", "errored")[i % 4],
            "unread": (i % 3 == 0),
        }
        for i in range(n_ws)
    ]
    sessions = [
        {
            "id": f"sess-{seed}-{i:04d}",
            "workspace_id": workspaces[i % len(workspaces)]["id"] if workspaces else None,
            "title": f"Deterministic Scenario Session {i + 1}",
            "state": ("working", "waiting", "done", "errored")[i % 4],
        }
        for i in range(n_sessions)
    ]
    # Keep on-disk transcript bounded while preserving exact turn-count metadata for fast < 50 ms load.
    sample_turn_count = min(n_turns, 64)
    transcript_turns = [
        {
            "turn": idx + 1,
            "role": "user" if idx % 2 == 0 else "assistant",
            "text": f"Seed {seed} deterministic turn #{idx + 1} for {suite['name']}",
            "has_tool_fold": (idx % 5 == 0),
        }
        for idx in range(sample_turn_count)
    ]

    canonical_payload = {
        "schema": FIXTURE_SCHEMA,
        "suite": suite["name"],
        "fixture_id": fixture["id"],
        "seed": seed,
        "host_world": hw_spec,
        "workspaces": workspaces,
        "sessions": sessions,
        "transcript_total_turns": n_turns,
        "transcript_sample": transcript_turns,
        "fixture_png_sha256": hashlib.sha256(fixture_png.read_bytes()).hexdigest(),
    }
    canonical_bytes = json.dumps(canonical_payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
    digest = hashlib.sha256(canonical_bytes).hexdigest()

    world_state_path = state_dir / "world-state.json"
    world_state_path.write_text(json.dumps(canonical_payload, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    cmux_config = {
        "version": 1,
        "host_world_fixture": fixture["id"],
        "theme": hw_spec.get("theme", "dark"),
        "onboarding_completed": hw_spec.get("onboarding_completed", True),
        "workspace_count": n_ws,
        "digest_sha256": digest,
    }
    cmux_config_path = home_dir / "cmux.json"
    cmux_config_path.write_text(json.dumps(cmux_config, indent=2, sort_keys=True) + "\n", encoding="utf-8")

    replacements = {
        FIXTURE_PNG_TOKEN: str(fixture_png),
        FIXTURE_ROOT_TOKEN: str(root),
    }
    materialized_steps = _substitute_tokens(suite["steps"], replacements)

    manifest = {
        "schema": FIXTURE_SCHEMA,
        "suite": suite["name"],
        "fixture_id": fixture["id"],
        "seed": seed,
        "digest_sha256": digest,
        "backend": suite["backend"],
        "capture": suite["capture"],
        "budgets": suite["budgets"],
        "env": {
            "HOME": str(home_dir),
            "CMUX_DATA_DIR": str(data_dir),
            "CMUX_SOCKET_PATH": str(root / "cmux.sock"),
            "CMUX_HOST_WORLD_FIXTURE": str(world_state_path),
            "CMUX_HOST_WORLD_DIGEST": digest,
        },
        "files": {
            "world_state": str(world_state_path),
            "cmux_config": str(cmux_config_path),
            "fixture_png": str(fixture_png),
        },
        "steps": materialized_steps,
        "elapsed_ms": round((time.monotonic() - t0) * 1000.0, 2),
    }
    manifest_path = root / "host-world-fixture.json"
    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    return manifest


def format_plan_text(plan: dict[str, Any]) -> str:
    lines = [
        f"UI-Proof Plan ({plan['selection_mode']}, {plan['elapsed_ms']:.2f} ms): {plan['status'].upper()}",
    ]
    if plan["status"] != "run":
        lines.append(f"  reason: {plan['skip_reason']}")
        lines.append(
            f"  files: {len(plan['changed_visual_files'])} visual, "
            f"{len(plan['ignored_non_visual_files'])} non-visual ignored"
        )
    else:
        rec = plan.get("recommended_backend")
        rec_note = f", recommended_backend={rec}" if rec else ""
        lines.append(
            f"  selected {len(plan['selected'])} suite(s) from "
            f"{len(plan['changed_visual_files'])} visual file(s) "
            f"({len(plan['ignored_non_visual_files'])} non-visual ignored{rec_note}):"
        )
        for item in plan["selected"]:
            lines.append(
                f"  - {item['name']} [{item['backend']}, {item['fps']} Hz, fixture={item['fixture_id']}, score={item['score']}]"
            )
            for r in item["reasons"]:
                lines.append(f"      why: {r}")
    if plan["unknown_suites"]:
        lines.append(f"  warning: unknown explicit suite(s): {', '.join(plan['unknown_suites'])}")
    return "\n".join(lines)


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="Host-World scenario-driven PR UI-proof registry & selector")
    p.add_argument("--suites-dir", type=Path, default=SUITE_DIR, help="Path to suite manifests directory")
    sub = p.add_subparsers(dest="cmd", required=True)

    p_list = sub.add_parser("list", help="List registered scenario suites")
    p_list.add_argument("--json", action="store_true")

    p_val = sub.add_parser("validate", help="Validate all scenario suite manifests")
    p_val.add_argument("--json", action="store_true")

    for name in ("plan", "run"):
        sp = sub.add_parser(name, help="Select scenario suites for a PR diff" if name == "plan" else "Plan and materialize selected suites")
        sp.add_argument("--git-range", help="Git revision range, e.g. BASE..HEAD")
        sp.add_argument("--repo", type=Path, default=REPO_ROOT, help="Git repository path for --git-range")
        sp.add_argument("--files", nargs="*", default=[], help="Changed repo-relative file paths")
        sp.add_argument("--diff-file", type=Path, help="Optional unified diff file for symbol extraction")
        sp.add_argument("--pr-title", default="", help="PR title or commit subject")
        sp.add_argument("--pr-body", default="", help="PR body text (parses Visual: none and UI-Proof-Suites:)")
        sp.add_argument("--pr-label", action="append", default=[], help="PR label (parses ui-proof:suite/<name>)")
        sp.add_argument("--suite", action="append", default=[], help="Explicit suite name(s), comma-separated or repeatable")
        sp.add_argument("--all-suites", action="store_true", help="Select all registered suites")
        sp.add_argument("--max-suites", type=int, default=DEFAULT_MAX_SUITES)
        sp.add_argument("--strict-unknown", action="store_true", help="Exit 2 if an unknown explicit suite is requested")
        sp.add_argument("--json", action="store_true")
        if name == "run":
            sp.add_argument("--out", type=Path, required=True, help="Output directory for materialized fixtures and run plan")
            sp.add_argument("--dry-run", action="store_true", help="Materialize fixtures and emit execution commands without launching apps")
            sp.add_argument("--execute", action="store_true", help="Execute materialized Host-World flows via warm-web-daemon or hot-verify.py")
            sp.add_argument("--backend", choices=ui_proof_exec.ALLOWED_EXEC_BACKENDS, default="auto", help="Execution backend (auto|host-world-native|warm-web-daemon)")
            sp.add_argument("--vite-url", help="Warm Vite gallery URL for warm-web-daemon shots")
            sp.add_argument("--base-vite-url", help="Optional base Vite gallery URL for before/after pixel diffs on warm-web-daemon")
            sp.add_argument("--daemon-socket", type=Path, help="Optional Unix socket path for visual-proof-daemon.ts")
            sp.add_argument("--daemon-script", type=Path, default=ui_proof_exec.DEFAULT_VISUAL_PROOF_DAEMON, help="Path to webviews/scripts/visual-proof-daemon.ts")
            sp.add_argument("--bun", default=ui_proof_exec.DEFAULT_BUN, help="Bun executable used to invoke visual-proof-daemon.ts")
            sp.add_argument("--hot-verify", type=Path, default=ui_proof_exec.DEFAULT_HOT_VERIFY, help="Path to hot-verify.py")
            sp.add_argument("--clip-tool", type=Path, default=ui_proof_exec.DEFAULT_CLIP_TOOL, help="Path to ui_proof_clip.py")
            sp.add_argument("--source", help="Source spec (dir:PATH|pr:N|sha:SHA) forwarded to hot-verify.py look")
            sp.add_argument("--pr", help="Optional PR number forwarded to hot-verify.py look")
            sp.add_argument("--head", help="Optional PR head SHA (derives --source sha:SHA when --source omitted)")
            sp.add_argument("--app", type=Path, help="Base .app bundle forwarded as --app to hot-verify.py look")
            sp.add_argument("--head-app", type=Path, help="Optional prebuilt head .app bundle forwarded as --head-app")
            sp.add_argument("--kit", type=Path, help="Optional capture kit directory forwarded as --kit")
            sp.add_argument("--readback", action="store_true", help="Pass --readback to hot-verify.py look")
            sp.add_argument("--cmux-cli", help="Optional cmux CLI path for first-party cmux computer-use capture")
            sp.add_argument("--no-package", action="store_true", help="Skip ui_proof_clip.py packaging after execution")

    p_mat = sub.add_parser("materialize", help="Materialize a deterministic Host-World fixture for one suite")
    p_mat.add_argument("--suite", required=True, help="Scenario suite name")
    p_mat.add_argument("--out", type=Path, required=True, help="Output directory")
    p_mat.add_argument("--json", action="store_true")
    return p


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        suites = load_suites(args.suites_dir)
    except SuiteError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2

    if args.cmd == "list":
        if args.json:
            print(json.dumps(
                [
                    {
                        "name": s["name"],
                        "title": s["title"],
                        "backend": s["backend"],
                        "fps": s["capture"]["fps"],
                        "fixture_id": s["fixture"]["id"],
                    }
                    for s in suites
                ],
                indent=2,
            ))
        else:
            for s in suites:
                print(f"{s['name']:26s} {s['backend']:18s} {s['capture']['fps']:3d}Hz  {s['title']}")
        return 0

    if args.cmd == "validate":
        res = {"ok": True, "count": len(suites), "suites": [s["name"] for s in suites]}
        print(json.dumps(res, indent=2) if args.json else f"OK: {len(suites)} valid scenario suites")
        return 0

    if args.cmd == "materialize":
        by_name = {s["name"]: s for s in suites}
        if args.suite not in by_name:
            print(
                f"error: unknown suite {args.suite!r}; available: {', '.join(sorted(by_name))}",
                file=sys.stderr,
            )
            return 2
        manifest = materialize_fixture(by_name[args.suite], args.out)
        if args.json:
            print(json.dumps(manifest, indent=2))
        else:
            print(
                f"Materialized {manifest['suite']} (fixture={manifest['fixture_id']}, "
                f"digest={manifest['digest_sha256'][:12]}, {manifest['elapsed_ms']:.2f} ms) -> {args.out}"
            )
        return 0

    # plan or run
    files = list(args.files)
    diff_text = args.diff_file.read_text(encoding="utf-8") if args.diff_file else None
    pr_title = args.pr_title
    if args.git_range:
        git_files, git_diff, git_subjects = _git_info(args.git_range, repo=args.repo)
        files = list(dict.fromkeys(files + git_files))
        if diff_text is None:
            diff_text = git_diff
        if not pr_title:
            pr_title = git_subjects

    plan = plan_suites(
        suites,
        files,
        diff_text=diff_text,
        pr_title=pr_title,
        pr_body=args.pr_body,
        pr_labels=args.pr_label,
        cli_suites=args.suite,
        all_suites=args.all_suites,
        max_suites=args.max_suites,
    )
    if args.strict_unknown and plan["unknown_suites"]:
        print(
            f"error: unknown suite(s): {', '.join(plan['unknown_suites'])}; "
            f"available: {', '.join(s['name'] for s in suites)}",
            file=sys.stderr,
        )
        return 2

    if args.cmd == "plan":
        print(json.dumps(plan, indent=2) if args.json else format_plan_text(plan))
        return 0

    # run: materialize every selected suite's Host-World fixture and emit a concrete run manifest.
    out_dir = args.out.resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    by_name = {s["name"]: s for s in suites}
    runs = []
    for item in plan["selected"]:
        suite = by_name[item["name"]]
        suite_out = out_dir / suite["name"]
        fixture_manifest = materialize_fixture(suite, suite_out / "fixture")
        if args.execute and not args.dry_run:
            runs.append(
                ui_proof_exec.execute_suite(
                    suite,
                    fixture_manifest,
                    suite_out,
                    backend=args.backend,
                    hot_verify=args.hot_verify,
                    clip_tool=args.clip_tool,
                    daemon_script=args.daemon_script,
                    bun_bin=args.bun,
                    vite_url=args.vite_url,
                    base_vite_url=args.base_vite_url,
                    daemon_socket=args.daemon_socket,
                    source=args.source,
                    pr=args.pr,
                    head=args.head,
                    app_path=args.app,
                    head_app=args.head_app,
                    kit_dir=args.kit,
                    readback=args.readback,
                    cmux_cli=args.cmux_cli,
                    package_clip=not args.no_package,
                )
            )
        else:
            flow = suite_to_flow(suite, fixture_manifest)
            flow_path = suite_out / "flow.json"
            flow_path.write_text(json.dumps(flow, indent=2) + "\n", encoding="utf-8")
            runs.append({
                "suite": suite["name"],
                "backend": suite["backend"],
                "effective_backend": ui_proof_exec.resolve_execution_backend(
                    suite, backend=args.backend, app_path=args.app
                ),
                "fps": suite["capture"]["fps"],
                "fixture_digest": fixture_manifest["digest_sha256"],
                "fixture_manifest": str(suite_out / "fixture" / "host-world-fixture.json"),
                "flow_path": str(flow_path),
                "dry_run": bool(args.dry_run),
                "status": "planned" if args.dry_run else "fixture_ready",
            })
    run_report = {"plan": plan, "runs": runs}
    (out_dir / "ui-proof-run-plan.json").write_text(json.dumps(run_report, indent=2) + "\n", encoding="utf-8")
    if args.json:
        print(json.dumps(run_report, indent=2))
    else:
        print(format_plan_text(plan))
        for r in runs:
            status = r.get("status") or "unknown"
            detail = f" ({r['error']})" if r.get("error") else ""
            print(f"  -> {status}: {r['suite']} ({r['fixture_digest'][:12]}) -> {r['fixture_manifest']}{detail}")
    failed = [r for r in runs if r.get("status") not in ("planned", "fixture_ready", "executed")]
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
