#!/usr/bin/env python3
"""The nightly step coverage registry: one file per step (RFD 0212, conflict-free by construction).

`.github/nightly-step-coverage.json` holds only the registry's header: "roots" (the workflows the nightly
starts from) and "gates" (the publishing job, its last step, the shrink-only pr_grandfathered list). Each
step's entry is its own file, `.github/nightly-step-coverage.d/<slug>.json`:

    {"workflow": "nightly.yml", "job": "<job id>", "step": "<step name>", "pr" | "table" | "plumbing" |
     "nightly_only": ..., "note": "<optional>"}

The file name is entry_name(workflow, job, step). Two pull requests that add steps each add their own file, so
they never conflict: on 2026-12-11 two approved PRs stopped in the land queue on this map when both appended an entry
next to the same key (#77825). tests/test_nightly_step_coverage.py reads load() and refuses layout_problems():
entries in the header, misnamed files, duplicates, files that are not entries.

    nightly_step_coverage.py name WORKFLOW JOB STEP   print the entry's path
    nightly_step_coverage.py split                    move entries the header still holds (an old-layout branch)
                                                      into their files
    nightly_step_coverage.py dump                     print the merged registry (roots, gates, workflows) as JSON
"""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
HEADER = Path(".github") / "nightly-step-coverage.json"
ENTRIES = Path(".github") / "nightly-step-coverage.d"
KEY_FIELDS = ("workflow", "job", "step")
STEP_SLUG_MAX = 90


def _slug(text: str) -> str:
    return re.sub(r"[^a-z0-9]+", "-", text.lower()).strip("-")


def entry_name(workflow: str, job: str, step: str) -> str:
    """The file name of the entry for this step: <workflow stem>--<job>--<step, cut to STEP_SLUG_MAX>.json."""
    stem = workflow.rsplit(".", 1)[0]
    return f"{_slug(stem)}--{_slug(job)}--{_slug(step)[:STEP_SLUG_MAX].strip('-')}.json"


def entry_path(workflow: str, job: str, step: str) -> str:
    return str(ENTRIES / entry_name(workflow, job, step))


def _read_entries(root: Path, problems: list) -> list:
    """[(file name, key, entry)] for every file in the entry directory, sorted by name."""
    directory = root / ENTRIES
    found = []
    for path in sorted(directory.iterdir()) if directory.is_dir() else []:
        where = f"{ENTRIES / path.name}"
        if not path.is_file() or path.suffix != ".json":
            problems.append(f"{where}: not an entry; the directory holds only <slug>.json entry files")
            continue
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except ValueError as error:
            problems.append(f"{where}: not JSON ({error})")
            continue
        if not isinstance(data, dict) or not all(isinstance(data.get(field), str) and data[field]
                                                 for field in KEY_FIELDS):
            problems.append(f"{where}: needs string fields {', '.join(KEY_FIELDS)}")
            continue
        key = tuple(data[field] for field in KEY_FIELDS)
        entry = {name: value for name, value in data.items() if name not in KEY_FIELDS}
        expected = entry_name(*key)
        if path.name != expected:
            problems.append(f"{where}: names {key[0]} job {key[1]!r} step {key[2]!r}, so its file is "
                            f"{ENTRIES / expected} (nightly_step_coverage.py name)")
        found.append((path.name, key, entry))
    return found


def layout_problems(root: Path = ROOT) -> list:
    """Refusals of the layout: entries in the header, misnamed or foreign files, the same step twice."""
    problems = []
    header = json.loads((root / HEADER).read_text(encoding="utf-8"))
    extra = sorted(set(header) - {"roots", "gates", "note"})
    if extra:
        problems.append(f"{HEADER}: holds {extra}; it keeps only roots, gates and note. Each step's entry is its "
                        f"own file in {ENTRIES}/ (RFD 0212; `python3 scripts/ci/nightly_step_coverage.py split` "
                        "moves them)")
    seen = {}
    for name, key, _ in _read_entries(root, problems):
        if key in seen:
            problems.append(f"{ENTRIES / name}: {key[0]} job {key[1]!r} step {key[2]!r} already has "
                            f"{ENTRIES / seen[key]}; keep one")
        seen.setdefault(key, name)
    return problems


def load(root: Path = ROOT) -> dict:
    """The registry as one dict, {"roots", "gates", "workflows": {workflow: {job: {step: entry}}}}."""
    header = json.loads((root / HEADER).read_text(encoding="utf-8"))
    registry = {"roots": header.get("roots") or [], "gates": header.get("gates") or {}, "workflows": {}}
    for _, (workflow, job, step), entry in _read_entries(root, []):
        registry["workflows"].setdefault(workflow, {}).setdefault(job, {}).setdefault(step, entry)
    return registry


def _write_entry(root: Path, key: tuple, entry: dict) -> Path:
    path = root / ENTRIES / entry_name(*key)
    path.parent.mkdir(parents=True, exist_ok=True)
    data = dict(zip(KEY_FIELDS, key), **entry)
    path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    return path


def split(root: Path = ROOT) -> int:
    """Move each entry the header holds under "workflows" into its file; returns how many moved."""
    header_path = root / HEADER
    header = json.loads(header_path.read_text(encoding="utf-8"))
    moved = 0
    for workflow, jobs in (header.pop("workflows", None) or {}).items():
        for job, steps in jobs.items():
            for step, entry in steps.items():
                _write_entry(root, (workflow, job, step), entry)
                moved += 1
    header_path.write_text(json.dumps(header, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    return moved


def main(argv: list) -> int:
    if len(argv) == 4 and argv[0] == "name":
        print(entry_path(*argv[1:]))
        return 0
    if argv == ["split"]:
        print(f"moved {split()} entries into {ENTRIES}/")
        return 0
    if argv == ["dump"]:
        print(json.dumps(load(), indent=2, sort_keys=True, ensure_ascii=False))
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
