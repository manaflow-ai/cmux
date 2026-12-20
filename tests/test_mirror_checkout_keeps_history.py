#!/usr/bin/env python3
"""A sparse mirror-served checkout keeps a .git when its github.com fallback fetches the history.

./.github/actions/mirror-checkout with `sparse` and no `keep-git` extracts the listed paths with no .git. A job
whose fallback actions/checkout sets `fetch-depth: 0` reads history later (merge-base, cat-file, rev-list), so
its mirror-checkout step must set `keep-git: true`, or every git read fails once the mirror serves it.
2026-11-30: cmux-tui tree request refused every requested commit as "not on feat-cmux-next" (runs 46430780268,
46469899109, 46471035924; commits 11-55 behind the tip) when the host mirror served its checkout with no .git.
"""
from __future__ import annotations

import functools
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
ACTION = "./.github/actions/mirror-checkout"


def truthy(v):
    return v is True or str(v).strip().lower() == "true"


_YAML_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _scan_problems(root: Path) -> list[str]:
    out = []
    for wf in sorted((root / ".github/workflows").glob("*.y*ml")):
        raw = wf.read_text(encoding="utf-8")
        if "\\" not in raw and ("mirror-checkout" not in raw or "fetch-depth" not in raw or "outputs.served" not in raw):
            continue
        doc = yaml.load(raw, Loader=_YAML_LOADER) or {}
        for job_name, job in (doc.get("jobs") or {}).items():
            steps = (job or {}).get("steps") or []
            by_id = {s.get("id"): s for s in steps if isinstance(s, dict) and s.get("id")}
            for step in steps:
                if not isinstance(step, dict) or not str(step.get("uses", "")).startswith("actions/checkout@"):
                    continue
                w = step.get("with") or {}
                if str(w.get("fetch-depth", "")).strip() != "0" or w.get("repository"):
                    continue
                cond = str(step.get("if", ""))
                if "outputs.served" not in cond:
                    continue
                mirror_id = cond.split("steps.", 1)[1].split(".outputs", 1)[0]
                m = by_id.get(mirror_id)
                if not m or m.get("uses") != ACTION:
                    continue
                mw = m.get("with") or {}
                if mw.get("sparse") and not truthy(mw.get("keep-git")):
                    out.append(f"{wf.name}:{job_name}:{mirror_id}: its fallback fetches history (fetch-depth: 0) "
                               "but the sparse mirror checkout keeps no .git; set keep-git: true")
    return out


@functools.lru_cache(maxsize=1)
def _cached_default_problems() -> tuple[str, ...]:
    return tuple(_scan_problems(ROOT))


def problems(root=ROOT):
    if root == ROOT:
        return list(_cached_default_problems())
    return _scan_problems(root)


def test_detects_sparse_without_keep_git(tmp_path):
    (tmp_path / ".github/workflows").mkdir(parents=True)
    (tmp_path / ".github/workflows/x.yml").write_text(
        "jobs:\n  j:\n    steps:\n"
        "      - id: m\n        uses: ./.github/actions/mirror-checkout\n        with:\n          sparse: scripts/ci\n"
        "      - uses: actions/checkout@abc\n        if: steps.m.outputs.served != 'true'\n"
        "        with:\n          fetch-depth: 0\n")
    assert len(problems(tmp_path)) == 1


def test_workflows_keep_history():
    assert problems() == []


def main():
    p = problems()
    for line in p:
        print(line)
    if p:
        return 1
    print("every sparse mirror checkout whose fallback fetches history keeps a .git")
    return 0


def load_tests(loader, tests, pattern):
    """unittest.main() below runs this file's test_ functions too, each its own case (a tmp_path test gets a fresh
    directory): a direct run judges every one."""
    import inspect
    import tempfile
    import unittest

    def case(f):
        if "tmp_path" not in inspect.signature(f).parameters:
            return unittest.FunctionTestCase(f)
        def run():
            with tempfile.TemporaryDirectory() as d:
                f(Path(d))
        run.__name__ = f.__name__
        return unittest.FunctionTestCase(run)
    tests.addTests(case(f) for n, f in sorted(globals().items())
                   if n.startswith("test_") and callable(f) and not isinstance(f, type))
    return tests


if __name__ == "__main__":
    import unittest

    if not unittest.main(argv=sys.argv[:1], exit=False).result.wasSuccessful():
        sys.exit(1)
    sys.exit(main())
