#!/usr/bin/env python3
"""A cone-mode sparse checkout lists directories, never patterns.

actions/checkout runs `git sparse-checkout set` in cone mode unless `sparse-checkout-cone-mode: false`, and git refuses
a pattern there: "fatal: specify directories rather than patterns (no leading slash)" (exit 128). #79972 added
`/scripts/ci/` (a non-cone pattern) to every sparse checkout in nightly.yml, cone ones too, and wake-nightly-next-tick
failed its checkout on every NIGHTLY after it (manaflow-ai/cmux run 48709110578, job 149750998654, 2026-12-11). This
fails on any cone-mode sparse entry in any workflow that starts with "/" or "!" or holds a glob, anchors included.
"""
from __future__ import annotations

import sys
from pathlib import Path

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)

ROOT = Path(__file__).resolve().parents[1]


def cone_mode(with_: dict) -> bool:
    return str(with_.get("sparse-checkout-cone-mode", True)).strip().lower() not in ("false", "0", "no")


def pattern_entries(paths: str) -> list[str]:
    return [p for p in (line.strip() for line in str(paths).splitlines())
            if p and not p.startswith("#") and (p.startswith(("/", "!")) or any(c in p for c in "*?["))]


def bad_steps(doc: object, where: str) -> list[str]:
    found: list[str] = []

    def walk(node: object) -> None:
        if isinstance(node, dict):
            with_ = node.get("with")
            if (str(node.get("uses", "")).startswith("actions/checkout") and isinstance(with_, dict)
                    and with_.get("sparse-checkout") and cone_mode(with_)):
                if bad := pattern_entries(with_["sparse-checkout"]):
                    found.append(f"{where}: step {node.get('name') or node.get('id') or '?'}: {', '.join(bad)}")
            for value in node.values():
                walk(value)
        elif isinstance(node, list):
            for value in node:
                walk(value)

    walk(doc)
    return found


def self_test() -> None:
    cone = {"uses": "actions/checkout@v6", "with": {"sparse-checkout": "scripts/ci\n/scripts/ci/\n"}}
    assert bad_steps({"steps": [cone]}, "x"), "a leading slash in cone mode must fail"
    plain = {"uses": "actions/checkout@v6", "with": {"sparse-checkout": "scripts/ci\nscripts/cmux-next/lib\n"}}
    assert not bad_steps({"steps": [plain]}, "x")
    noncone = {"uses": "actions/checkout@v6",
               "with": {"sparse-checkout": "/scripts/ci/\n/.gitmodules\n", "sparse-checkout-cone-mode": False}}
    assert not bad_steps({"steps": [noncone]}, "x"), "non-cone patterns are allowed"


def main() -> int:
    self_test()
    failures: list[str] = []
    for path in sorted((ROOT / ".github" / "workflows").glob("*.y*ml")):
        failures += bad_steps(_safe_load_yaml(path.read_text()), path.relative_to(ROOT).as_posix())
    for path in sorted((ROOT / ".github" / "actions").glob("*/action.y*ml")):
        failures += bad_steps(_safe_load_yaml(path.read_text()), path.relative_to(ROOT).as_posix())
    for failure in failures:
        print(f"cone-mode sparse checkout lists a pattern (git refuses it): {failure}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
