#!/usr/bin/env python3
"""Swatinem/rust-cache saves a target only after the build that made it succeeded.

rust-cache saves in its post step, and only when its restore missed: on a full key match the post step says "Cache
up-to-date." and saves nothing. So the first save under a key is the only one until the key changes. If a job can
still succeed after its cargo build failed (continue-on-error) or after a step deleted the target (rm -rf target,
cargo clean, scripts/ci/cargo-disk-room.py), that first save can hold no target, and every later run restores it,
compiles every crate again, and never replaces it.

cloud-journey-prod.yml, 2026-12-08: run 48221338832's build failed, the fallback step ran `rm -rf cmux-tui/target`,
the job still passed and saved a 167 MB registry-only entry; every hourly run after restored it on a full match and
rebuilt all 755 crates (34-58 min; job 148047372514 timed out at 75 min).

So in a job with such a step, every saving rust-cache step (save-if not false) must come after a cargo build step
and be gated on that step's `outcome == 'success'` (restore with save-if: false first, save with a later
lookup-only step).
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
RUST_CACHE = "swatinem/rust-cache@"
CARGO = re.compile(r"(^|[\s;&|(])cargo\s+(\+\S+\s+)?(build|test|nextest|run|check|clippy|install)\b", re.M)
TARGET_DELETE = re.compile(r"rm\s+-\w*r\w*\s+[^\n;&|]*target\b|cargo\s+clean\b|cargo-disk-room\.py")


def is_rust_cache(step: object) -> bool:
    return isinstance(step, dict) and str(step.get("uses", "")).lower().startswith(RUST_CACHE)


def saves(step: dict) -> bool:
    return str((step.get("with") or {}).get("save-if", "true")).strip().lower() != "false"


def label(step: dict) -> str:
    return str(step.get("name") or step.get("id") or step.get("uses") or step.get("run", "")[:40])


def steps_failures(where: str, steps: list[object]) -> list[str]:
    steps = [s for s in steps if isinstance(s, dict)]
    risky = [s for s in steps if (CARGO.search(str(s.get("run", ""))) and s.get("continue-on-error") not in (None, False))
             or TARGET_DELETE.search(str(s.get("run", "")))]
    if not risky:
        return []
    failures = []
    for index, step in enumerate(steps):
        if not is_rust_cache(step) or not saves(step):
            continue
        gate = str(step.get("if", ""))
        builds = [s.get("id") for s in steps[:index] if s.get("id") and CARGO.search(str(s.get("run", "")))]
        if any(re.search(rf"steps\.{re.escape(b)}\.outcome\s*==\s*'success'", gate) for b in builds):
            continue
        failures.append(
            f"{where}: rust-cache '{label(step)}' can save after '{label(risky[0])}' failed or deleted the target; "
            "restore with save-if: false and save from a lookup-only rust-cache step after the build, gated on "
            "steps.<build>.outcome == 'success'"
        )
    return failures


def workflow_failures(path: Path, document: dict) -> list[str]:
    failures = []
    for name, job in (document.get("jobs") or {}).items():
        if isinstance(job, dict) and isinstance(job.get("steps"), list):
            failures += steps_failures(f"{path} {name}", job["steps"])
    return failures


def self_test() -> list[str]:
    errors = []
    cache = {"uses": "Swatinem/rust-cache@abc"}
    restore = {"uses": "Swatinem/rust-cache@abc", "id": "rc", "with": {"save-if": False}}
    build = {"id": "b", "run": "cargo build --locked"}
    coe_build = dict(build, **{"continue-on-error": True})
    gated = {"uses": "Swatinem/rust-cache@abc", "if": "steps.b.outcome == 'success'", "with": {"lookup-only": True}}
    for name, steps, want in [
        ("plain build", [cache, build], 0),
        ("continue-on-error build", [cache, coe_build], 1),
        ("rm -rf target after the build", [cache, build, {"run": "rm -rf cmux-tui/target"}], 1),
        ("cargo-disk-room before the build", [cache, {"run": "python3 scripts/ci/cargo-disk-room.py"}, build], 1),
        ("restore only, then a gated save", [restore, coe_build, gated, {"run": "rm -rf target"}], 0),
        ("gated save before the build", [restore, gated, coe_build], 1),
    ]:
        got = len(steps_failures("self-test", steps))
        if got != want:
            errors.append(f"self-test: {name}: {got} failures, expected {want}")
    return errors


def main() -> int:
    failures = self_test()
    for path in sorted((ROOT / ".github/workflows").glob("*.y*ml")):
        failures += workflow_failures(path.relative_to(ROOT), yaml.safe_load(path.read_text(encoding="utf-8")) or {})
    if failures:
        print("\n".join(failures), file=sys.stderr)
        return 1
    print("ok: every rust-cache save that a failed build or a target delete could empty waits for a good build")
    return 0


if __name__ == "__main__":
    sys.exit(main())
