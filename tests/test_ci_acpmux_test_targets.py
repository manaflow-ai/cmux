#!/usr/bin/env python3
"""Every `--test NAME` cmux-tui-spec.yml's acpmux tests step passes is a test target of a package the step selects.

Cargo refuses the whole `cargo test` run on one unknown `--test`, so a stale name turns the job red on every full-ci
pull request before any test runs. #77270 folded permission_matrix and durable_watch_lifecycle into stand_in_tests and
daemon_list_order_start into deny_tests, and the step kept their old names ("no test target named
`permission_matrix`", cmux#80229 job 149806967541; `durable_watch_lifecycle`, cmux#80345 job 149856700779).

Cargo accepts a `--test` name when any `-p` package of the run has that target, and refuses it only when none does:
`--test ffi` is acpmux-client's and `--test v2_client` is acpmux-core's, so the targets are the union over the step's
`-p` packages, not acpmux's alone.
"""
from __future__ import annotations

import re
import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SPEC = ROOT / ".github" / "workflows" / "cmux-tui-spec.yml"
WORKSPACE = ROOT / "cmux-tui"


def targets(crate: Path) -> set[str]:
    """acpmux's test targets: Cargo's auto-discovered tests/*.rs and tests/*/main.rs, plus every [[test]]."""
    tests = crate / "tests"
    found = {p.stem for p in tests.glob("*.rs")} | {p.parent.name for p in tests.glob("*/main.rs")}
    manifest = tomllib.loads((crate / "Cargo.toml").read_text())
    if manifest.get("package", {}).get("autotests") is False:
        found = set()
    found |= {t["name"] for t in manifest.get("test", []) if "name" in t}
    return found


def suites(text: str) -> str:
    m = re.search(r"suites=\((.*?)\)", text, re.S)
    return m.group(1) if m else ""


def named(text: str) -> list[str]:
    """The `--test` names of the step's `suites=(...)` array."""
    return re.findall(r"--test\s+([A-Za-z0-9_-]+)", suites(text))


def packages(text: str) -> list[str]:
    """The `-p` packages of the step's `suites=(...)` array."""
    return re.findall(r"(?<!\S)-p\s+([A-Za-z0-9_-]+)", suites(text))


def crates(workspace: Path) -> dict[str, Path]:
    """Package name -> crate directory, for every workspace member."""
    members = tomllib.loads((workspace / "Cargo.toml").read_text())["workspace"]["members"]
    found = {}
    for member in members:
        manifest = workspace / member / "Cargo.toml"
        if manifest.is_file():
            found[tomllib.loads(manifest.read_text())["package"]["name"]] = manifest.parent
    return found


def main() -> int:
    failures = []
    names = named(SPEC.read_text())
    if not names:
        failures.append(f"{SPEC.name}: no `suites=(... --test NAME ...)` found: update this test")
    text = SPEC.read_text()
    selected = packages(text)
    if "acpmux" not in selected:
        failures.append(f"{SPEC.name}: no `-p acpmux` in the suites array: update this test")
    members = crates(WORKSPACE)
    failures += [f"{SPEC.name} names `-p {p}`, which is no workspace member" for p in selected if p not in members]
    have = set().union(*(targets(members[p]) for p in selected if p in members))
    failures += [f"{SPEC.name} names `--test {n}`, which no selected package has a test target for (cargo refuses the run)"
                 for n in names if n not in have]
    if named("suites=(--lib --test a --test b)") != ["a", "b"]:
        failures.append("the name reader is wrong on a fixture")
    if packages("suites=(--locked -p acpmux -p acpmux-core --lib --test a)") != ["acpmux", "acpmux-core"]:
        failures.append("the package reader is wrong on a fixture")
    for f in failures:
        print(f"FAIL: {f}")
    if not failures:
        print(f"ok: all {len(names)} --test names in the acpmux tests step are test targets of its -p packages")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
