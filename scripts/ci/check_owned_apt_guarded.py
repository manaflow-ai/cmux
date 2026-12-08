#!/usr/bin/env python3
"""Fail when a workflow step that can land on an owned runner installs apt packages with sudo, unguarded.

Owned Linux runners give the runner user no sudo, by design, and carry the packages the workflows name baked into
their image instead (the owned-host manifest scrapes every `apt-get install` here). So an install step there must be
a no-op when its packages are present: `scripts/ci/apt-ensure.sh PKG...`, or a presence check (`command -v`,
`dpkg -s`, `dpkg-query`, `pkg-config --exists`, a `missing` list) before the `sudo apt-get`, or a tolerated failure
(`|| true`). An unguarded `sudo apt-get install` passes on Blacksmith and GitHub-hosted runners and fails on an owned
one at run time; this check fails it in its own pull request instead.

A job counts as owned-reachable when its runs-on is not only hosted literals (ubuntu-*, blacksmith-*, macos-*,
windows-*, namespace-*, nscloud-*): a variable, an output, an input or a cmux-*/glaeda-* label can be an owned runner.
BASELINE lists the steps that predate this check (workflow::job::step); it only shrinks.

    check_owned_apt_guarded.py [--root REPO] [--self-test]
"""
from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

BASELINE = Path(__file__).with_name("owned-apt-unguarded-baseline.txt")
INSTALL = re.compile(r"\bsudo\b[^\n]*\bapt(?:-get)?\b[^\n]*\binstall\b")
GUARD = re.compile(r"command -v|dpkg -s\b|dpkg-query|pkg-config --exists|\bmissing\b|\bwhich\b|sudo -n true|"
                   r"apt-ensure\.sh|\$\(id -u\)|EUID|\btype -p\b|\bhash\b")
TOLERATED = re.compile(r"\|\|\s*(?:true|echo|:)\b|\|\|\s*\{?\s*echo")
HOSTED = re.compile(r"^(?:ubuntu-|blacksmith-|macos-|windows-|namespace-|nscloud-)")
DYNAMIC = re.compile(r"\b(?:vars|needs|inputs|matrix|env)\.|fromJSON")


def indent(line: str) -> int:
    return len(line) - len(line.lstrip(" "))


def owned_reachable(runs_on: str) -> bool:
    if DYNAMIC.search(runs_on):
        return True
    labels = re.findall(r"'([^']+)'|\"([^\"]+)\"", runs_on)
    names = [a or b for a, b in labels]
    if not names:  # a bare label: runs-on: cmux-linux
        bare = runs_on.split(":", 1)[1].strip() if ":" in runs_on else runs_on.strip()
        names = [w.strip("[], ") for w in bare.split(",") if w.strip("[], ")]
    return any(not HOSTED.match(n) and n not in {"manaflow-ai", "true", "false", "pull_request", "push",
                                                 "self-hosted", "linux", "x64", "arm64"} for n in names)


def steps_of(text: str):
    """Yield (job, runs_on, step_name, step_if, run_text) for every step with a run block."""
    lines = text.splitlines()
    in_jobs, job, job_ind, runs_on = False, None, None, ""
    i = 0
    while i < len(lines):
        line = lines[i]
        s = line.strip()
        if re.match(r"^jobs:\s*$", line):
            in_jobs, i = True, i + 1
            continue
        if in_jobs and s and not s.startswith("#") and indent(line) == 0:
            in_jobs = False
        if in_jobs and re.match(r"^  [A-Za-z0-9_-]+:\s*$", line):
            job, job_ind, runs_on = s[:-1], 2, ""
        elif job and re.match(r"^    runs-on:", line):
            runs_on = line
            j = i + 1
            while j < len(lines) and (not lines[j].strip() or indent(lines[j]) > 4):
                runs_on += "\n" + lines[j]
                j += 1
        m = re.match(r"^(\s*)- (?:name|uses|run|id|if|shell|env|with|working-directory|timeout-minutes|"
                     r"continue-on-error):", line)
        if job and m and indent(line) >= 4:
            ind = len(m.group(1))
            block = [line]
            j = i + 1
            while j < len(lines) and (not lines[j].strip() or indent(lines[j]) > ind):
                block.append(lines[j])
                j += 1
            body = "\n".join(block)
            name = re.search(r"^\s*-?\s*name:\s*(.+)$", body, re.M)
            cond = re.search(r"^\s*-?\s*if:\s*(.+)$", body, re.M)
            run = re.search(r"^\s*-?\s*run:(.*)$", body, re.M)
            if run:
                yield (job, runs_on, (name.group(1).strip().strip("'\"") if name else f"line {i + 1}"),
                       cond.group(1) if cond else "", body[run.start():])
            i = j
            continue
        i += 1


def offenders(root: Path) -> list[str]:
    out = []
    for wf in sorted((root / ".github/workflows").glob("*.y*ml")):
        text = wf.read_text(encoding="utf-8", errors="replace")
        for job, runs_on, name, cond, run in steps_of(text):
            if not owned_reachable(runs_on) or re.search(r"github-hosted|blacksmith", cond):
                continue
            seen = ""
            for line in run.splitlines():
                code = line.split(" #", 1)[0] if not line.lstrip().startswith("#") else ""
                if INSTALL.search(code) and not GUARD.search(seen + code) and not TOLERATED.search(code):
                    out.append(f"{wf.name}::{job}::{name}")
                    break
                seen += code + "\n"
    return sorted(set(out))


def self_test() -> int:
    def check(yaml: str) -> list[str]:
        import tempfile
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / ".github/workflows").mkdir(parents=True)
            (Path(d) / ".github/workflows/w.yml").write_text(yaml)
            return offenders(Path(d))
    head = "on: push\njobs:\n  j:\n    runs-on: ${{ vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}\n    steps:\n"
    bad = head + "      - name: Deps\n        run: |\n          sudo apt-get update\n          sudo apt-get install -y cmake\n"
    good = head + ("      - name: Deps\n        run: |\n          if ! command -v cmake; then\n"
                   "            sudo apt-get install -y cmake\n          fi\n")
    ensure = head + "      - name: Deps\n        run: bash scripts/ci/apt-ensure.sh cmake\n"
    hosted = bad.replace("${{ vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}", "blacksmith-4vcpu-ubuntu-2404")
    assert check(bad) == ["w.yml::j::Deps"], check(bad)
    assert check(good) == [] and check(ensure) == [] and check(hosted) == [], (check(good), check(hosted))
    print("check_owned_apt_guarded: self-test ok")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[2])
    ap.add_argument("--self-test", action="store_true")
    ap.add_argument("--write-baseline", action="store_true")
    a = ap.parse_args()
    if a.self_test:
        return self_test()
    found = offenders(a.root)
    if a.write_baseline:
        BASELINE.write_text("# workflow::job::step with an unguarded sudo apt install on an owned-reachable job.\n"
                            "# Shrink only: scripts/ci/check_owned_apt_guarded.py\n" + "".join(f + "\n" for f in found))
        return 0
    base = {l.strip() for l in BASELINE.read_text().splitlines() if l.strip() and not l.startswith("#")} \
        if BASELINE.exists() else set()
    new = [f for f in found if f not in base]
    for f in new:
        print(f"::error::{f}: `sudo apt-get install` on a job that can land on an owned runner, which has no sudo. "
              "Use scripts/ci/apt-ensure.sh PKG..., or check the packages first (command -v / dpkg -s) so the "
              "install is skipped where they are baked in.")
    fixed = sorted(base - set(found))
    if fixed:
        print(f"check_owned_apt_guarded: {len(fixed)} baseline entries are fixed; drop them from {BASELINE.name}: "
              + ", ".join(fixed))
    print(f"check_owned_apt_guarded: {len(found)} unguarded ({len(base)} in baseline, {len(new)} new)")
    return 1 if new else 0


if __name__ == "__main__":
    sys.exit(main())
