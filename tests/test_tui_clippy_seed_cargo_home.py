#!/usr/bin/env python3
"""Every workflow job that restores the clippy base seed moves CARGO_HOME to the seed's first.

scripts/ci/clippy-base-seed.sh restore skips the seed when CARGO_HOME is not the one it was built under (Cargo
fingerprints a registry crate by its absolute source path). cmux-tui-spec.yml's pull request clippy job read the seed
without `clippy-base-seed.sh cargo-home-prepare`, so on a runner whose job sets CARGO_HOME=/opt/cargo it logged
"clippy base seed: skipped, CARGO_HOME /opt/cargo is not the seed's ..." and built the workspace cold into its 40-minute
cap with no verdict (job 146698528924, 2026-12-07). Fast gates, tip compile and base autofix already prepared it.
"""
from __future__ import annotations

import re
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
SPEC = WORKFLOWS / "cmux-tui-spec.yml"
RESTORE = "clippy-base-seed.sh restore"
PREPARE = "clippy-base-seed.sh cargo-home-prepare"
JOB = re.compile(r"^  ([A-Za-z0-9_-]+):\s*$", re.M)


def jobs(text: str) -> list[tuple[str, str]]:
    body = text[text.find("\njobs:") :] if "\njobs:" in text else text
    marks = list(JOB.finditer(body))
    return [(m.group(1), body[m.end() : marks[i + 1].start() if i + 1 < len(marks) else len(body)]) for i, m in enumerate(marks)]


def problems(workflows: Path) -> list[str]:
    out = []
    for wf in sorted(workflows.glob("*.yml")):
        for name, job in jobs(wf.read_text()):
            at = job.find(RESTORE)
            if at < 0:
                continue
            prep = job.find(PREPARE)
            if prep < 0 or prep > at:
                out.append(f"{wf.name} job {name}: restores the clippy seed without `{PREPARE}` before it")
    return out


def main() -> int:
    failures = problems(WORKFLOWS)
    if RESTORE not in SPEC.read_text():
        failures.append(f"{SPEC.name} no longer restores the clippy seed: update this test")
    # The rule itself: a job that restores before it prepares is reported.
    bad = "jobs:\n  clippy:\n    steps:\n      - run: bash scripts/ci/clippy-base-seed.sh restore t\n"
    good = "jobs:\n  clippy:\n    steps:\n      - run: bash scripts/ci/clippy-base-seed.sh cargo-home-prepare\n" \
        "      - run: bash scripts/ci/clippy-base-seed.sh restore t\n"
    with tempfile.TemporaryDirectory() as tmp:
        d = Path(tmp)
        (d / "bad.yml").write_text(bad)
        (d / "good.yml").write_text(good)
        got = problems(d)
        if len(got) != 1 or not got[0].startswith("bad.yml job clippy"):
            failures.append(f"the check itself is wrong on a fixture: {got}")
    for f in failures:
        print(f"FAIL: {f}")
    if not failures:
        print("ok: every job that restores the clippy seed prepares its CARGO_HOME first")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
