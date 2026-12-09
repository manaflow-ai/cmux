#!/usr/bin/env python3
"""A CI cache saves a build's output only when nothing could have failed or deleted it first.

Save-once caches (Swatinem/rust-cache, actions/cache, actions/cache/save gated on a restore miss) keep the first save
under a key until the key changes: a later hit never saves. If a job still passes after its build failed
(continue-on-error) or after a step deleted the cached output (rm -rf target, cargo clean, a disk pruner), that first
save can hold nothing, and every later run restores it, rebuilds from scratch and never replaces it.

cloud-journey-prod.yml, 2026-12-08: run 48221338832's cmux-tui build failed, the fallback step ran
`rm -rf cmux-tui/target`, the job still passed and rust-cache saved a 167 MB registry-only entry; every hourly run
after restored it on a full match and rebuilt all 755 crates (34-58 min; job 148047372514 timed out at 75 min).

Rule, for every job in .github/workflows and every composite action in .github/actions, for each cache step that
saves (rust-cache with save-if not false; actions/cache, whose post step saves; actions/cache/save, WarpBuilds save,
./.github/actions/cache-save; ./.github/actions/zig-global-cache, which wraps actions/cache):
- a build step (cargo, xcodebuild, swift, zig build, go, a package build script) with continue-on-error that can run
  before the save is not allowed unless the saving step's `if` holds that build's `outcome == 'success'`;
- a step that deletes the cached path before the save is not allowed unless a build without continue-on-error runs
  after it and the save needs success (no always(), failure() or cancelled() in its `if`), or the save is gated on
  such a build's success.
The fix: restore without saving, then save from a step after the build gated on its outcome.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
BUILD = re.compile(
    r"(^|[\s;&|(/])(cargo\s+(\+\S+\s+)?(build|test|nextest|run|check|clippy|install)\b"
    r"|xcodebuild\b(?!\s+-(version|showsdks|showBuildSettings|list|find))"
    r"|swift\s+(build|test)\b|zig\s+build\b|go\s+(build|test)\b|(bun|npm|pnpm|yarn)\s+run\s+build\b)",
    re.M,
)
DELETE = re.compile(r"\brm\s+(-[A-Za-z]*[rR][A-Za-z]*\s+)+(--\s+)?([^\n;&|]+)|\bcargo\s+clean\b|cargo-disk-room\.py")
NOT_ONLY_SUCCESS = re.compile(r"\b(always|failure|cancelled)\(\)")
# A cache keyed on one commit lives for that commit only, so a partial save cannot stick; each entry says why.
ALLOWED: dict[str, str] = {
    ".github/workflows/test-e2e.yml build 'Save E2E compilation cache'": (
        "keyed on the tested commit (TEST_REF), so a save lives for that commit's reruns only, and it saves on a "
        "failed build on purpose: a compilation cache's partial entries are valid and speed the next attempt"
    ),
}


def uses(step: dict) -> str:
    return str(step.get("uses", "")).lower()


def saver(step: dict) -> tuple[str, list[str] | None] | None:
    """(kind, paths) for a step that saves a cache: kind post saves at the job's end, step saves where it runs.

    paths None: the step's paths are unknown here; ["<rust-target>"]: rust-cache's workspace targets."""
    u, w = uses(step), step.get("with") or {}
    paths = [p for p in str(w.get("path", "")).splitlines() if p.strip()]
    if u.startswith("swatinem/rust-cache@"):
        return None if str(w.get("save-if", "true")).strip().lower() == "false" else ("post", ["<rust-target>"])
    if u.startswith("actions/cache@"):
        return ("post", paths)
    if u.startswith(("actions/cache/save@", "warpbuilds/cache/save@")) or u == "./.github/actions/cache-save":
        return ("step", paths)
    if u == "./.github/actions/zig-global-cache":
        return None if str(w.get("save", "true")).strip().lower() == "false" else ("post", None)
    return None


def run_text(step: dict) -> str:
    """The step's run without comment lines, so a comment that names a build is not one."""
    return "\n".join(l for l in str(step.get("run", "")).splitlines() if not l.lstrip().startswith("#"))


def label(step: dict) -> str:
    return str(step.get("name") or step.get("id") or step.get("uses") or str(step.get("run", ""))[:40])


def is_coe(step: dict) -> bool:
    return step.get("continue-on-error") not in (None, False, "false")


def needles(path: str) -> list[re.Pattern[str]]:
    if path == "<rust-target>":
        return [re.compile(r"(^|[/\s\"'])target\b"), re.compile(r"cargo\s+clean|cargo-disk-room")]
    path = path.strip().strip("'\"")
    expr = re.fullmatch(r"\$\{\{\s*(?:env\.)?([A-Za-z0-9_.-]+)\s*\}\}", path)
    if expr:
        return [re.compile(re.escape(expr.group(1).split(".")[-1]))]
    path = re.sub(r"^\$\{\{[^}]*\}\}/?", "", path)
    parts = [p for p in re.sub(r"[*?]+$", "", path).rstrip("/").split("/") if p and p not in ("~", ".")]
    if not parts:
        return []
    tail = "/".join(parts[-2:]).replace("*", "")
    return [re.compile(re.escape(tail))]


def deletes(step: dict, paths: list[str]) -> int | None:
    """Offset in the step's run where it deletes one of PATHS, else None."""
    run = str(step.get("run", ""))
    for m in DELETE.finditer(run):
        target = m.group(0)
        if any(n.search(target) for p in paths for n in needles(p)):
            return m.start()
    return None


def steps_failures(where: str, steps: list[object]) -> list[str]:
    steps = [s for s in steps if isinstance(s, dict)]
    failures = []
    for index, step in enumerate(steps):
        found = saver(step)
        if not found:
            continue
        kind, paths = found
        gate = str(step.get("if", ""))
        needs_success = kind == "post" or not NOT_ONLY_SUCCESS.search(gate)
        window = steps[index + 1:] if kind == "post" else steps[:index]
        before = steps[:index]

        def gated_on(build: dict) -> bool:
            sid = build.get("id")
            return bool(sid) and build in before and bool(
                re.search(rf"steps\.{re.escape(str(sid))}\.(outcome|conclusion)\s*==\s*'success'", gate))

        name = f"{where} '{label(step)}'"
        if name in ALLOWED:
            continue
        builds = [s for s in window if BUILD.search(run_text(s))]
        for b in builds:
            if is_coe(b) and not gated_on(b):
                failures.append(f"{name}: can save after '{label(b)}' failed (continue-on-error)")
                break
        if paths is None:
            continue
        for d_index, d in enumerate(window):
            at = deletes(d, paths)
            if at is None:
                continue
            run = str(d.get("run", ""))
            # A delete that branches on a gated build's result runs only when that build failed and the save did not.
            if any(gated_on(b) and f"steps.{b.get('id')}.outcome" in str(d) for b in before):
                continue
            rebuilt_here = not is_coe(d) and BUILD.search(run, at) is not None
            later = [s for s in window[d_index + 1:] if BUILD.search(run_text(s))]
            healed = needs_success and (rebuilt_here or any(not is_coe(s) for s in later))
            if healed or any(gated_on(s) for s in later):
                continue
            failures.append(f"{name}: can save after '{label(d)}' deleted its path and nothing that must succeed rebuilt it")
            break
    return [f + "; restore without saving and save from a step after the build, gated on "
            "steps.<build>.outcome == 'success'" for f in failures]


def document_failures(path: Path, document: dict) -> list[str]:
    failures = []
    for name, job in (document.get("jobs") or {}).items():
        if isinstance(job, dict) and isinstance(job.get("steps"), list):
            failures += steps_failures(f"{path} {name}", job["steps"])
    runs = document.get("runs")
    if isinstance(runs, dict) and isinstance(runs.get("steps"), list):
        failures += steps_failures(str(path), runs["steps"])
    return failures


def self_test() -> list[str]:
    errors = []
    rust = {"uses": "Swatinem/rust-cache@abc"}
    rust_restore = {"uses": "Swatinem/rust-cache@abc", "id": "rc", "with": {"save-if": False}}
    build = {"id": "b", "run": "cargo build --locked"}
    coe_build = dict(build, **{"continue-on-error": True})
    gated = {"uses": "Swatinem/rust-cache@abc", "if": "steps.b.outcome == 'success'", "with": {"lookup-only": True}}
    dd = {"uses": "actions/cache@v5", "with": {"path": "~/Library/Developer/Xcode/DerivedData/cmux-*"}}
    xb = {"id": "x", "run": "xcodebuild -scheme cmux build"}
    save = {"uses": "actions/cache/save@v5", "with": {"path": "${{ env.OUT }}"}}
    for name, steps, want in [
        ("rust: plain build", [rust, build], 0),
        ("rust: continue-on-error build", [rust, coe_build], 1),
        ("rust: rm -rf target after the build", [rust, build, {"run": "rm -rf cmux-tui/target"}], 1),
        ("rust: cargo-disk-room then a build that must pass", [rust, {"run": "python3 scripts/ci/cargo-disk-room.py"}, build], 0),
        ("rust: cargo-disk-room then a continue-on-error build", [rust, {"run": "python3 cargo-disk-room.py"}, coe_build], 2),
        ("rust: restore only, then a gated save; the delete runs on failure",
         [rust_restore, coe_build, gated, {"env": {"OK": "${{ steps.b.outcome }}"}, "run": "rm -rf target"}], 0),
        ("rust: a gated save, then a delete regardless", [rust_restore, coe_build, gated, {"run": "rm -rf target"}], 1),
        ("a comment naming a build", [rust, {"continue-on-error": True, "run": "# every cargo build\ntrue"}], 0),
        ("xcodebuild -version", [rust, {"continue-on-error": True, "run": "xcodebuild -version"}], 0),
        ("rust: gated save before the build", [rust_restore, gated, coe_build], 1),
        ("actions/cache: clean then rebuild in one step", [dd, {"run": "rm -rf ~/Library/Developer/Xcode/DerivedData/cmux-*\nxcodebuild test"}], 0),
        ("actions/cache: delete after the build", [dd, xb, {"run": "rm -rf ~/Library/Developer/Xcode/DerivedData/cmux-x"}], 1),
        ("actions/cache: an unrelated delete", [dd, xb, {"run": "rm -rf build/tmp"}], 0),
        ("cache/save after a delete and an always() save", [{"run": 'rm -rf -- "$OUT"'}, xb, dict(save, **{"if": "always()"})], 1),
        ("cache/save after a delete and a rebuild", [{"run": 'rm -rf -- "$OUT"'}, xb, save], 0),
        ("cache/save after a continue-on-error build", [dict(xb, **{"continue-on-error": True}), save], 1),
        ("cache/save gated on the build", [dict(xb, **{"continue-on-error": True}), dict(save, **{"if": "steps.x.outcome == 'success'"})], 0),
        ("zig-global-cache before a continue-on-error build", [{"uses": "./.github/actions/zig-global-cache"}, coe_build], 1),
        ("zig-global-cache restore only", [{"uses": "./.github/actions/zig-global-cache", "with": {"save": "false"}}, coe_build], 0),
    ]:
        got = len(steps_failures("self-test", steps))
        if got != want:
            errors.append(f"self-test: {name}: {got} failures, expected {want}")
    return errors


def main() -> int:
    failures = self_test()
    files = sorted((ROOT / ".github/workflows").glob("*.y*ml")) + sorted((ROOT / ".github/actions").rglob("action.y*ml"))
    for path in files:
        failures += document_failures(path.relative_to(ROOT), yaml.safe_load(path.read_text(encoding="utf-8")) or {})
    if failures:
        print("\n".join(failures), file=sys.stderr)
        return 1
    print(f"ok: {len(files)} workflows and actions save a cache only after the build that fills it succeeded")
    return 0


if __name__ == "__main__":
    sys.exit(main())
