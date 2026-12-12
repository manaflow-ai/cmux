#!/usr/bin/env python3
"""A nightly job that reads its scripts from the host's git mirror gets every repository script it runs.

The `mirror-scripts` step (`&nightly-scripts-mirror-run`) lays a `git archive` of the build commit and sets
`ok=true`, which skips the job's fallback `actions/checkout`. Whatever the archive leaves out is then missing.
On 2026-12-11 (#77941) `admit-nightly-next-source` began reading its scripts from the mirror, but the archive
packed only `scripts/ci` and `scripts/prune_nightly_release_assets.py`, while the job runs
`bash .github/scripts/nightly/admit-nightly-next-source.sh`. On every self-hosted runner with a ready mirror the
step exited 127 (run 48823672534, 16:2xZ), so no Nightly NEXT build could be admitted or published.

Rule: in a job whose mirror step lays the archive at the workspace root (no SCRIPTS_DIR), every repository
script a later step runs before an unconditional checkout must sit under a path the archive packs.
"""
from __future__ import annotations

import re
import shlex
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
NIGHTLY = ROOT / ".github/workflows/nightly.yml"
# A repository path a step runs: `bash .github/scripts/x.sh`, `python3 -I scripts/ci/x.py`, `./scripts/x.sh`.
REPO_SCRIPT = re.compile(
    r"(?:^|[\s;&|(])(?:\./)?((?:\.github/scripts|scripts|tools)/[A-Za-z0-9_./-]+\.(?:sh|py|mjs|cjs|js|ts))\b"
)
ARCHIVE = re.compile(r"\bgit\b[^\n|;&]*\sarchive\s+(\"\$GITHUB_SHA\"|\$GITHUB_SHA|\S+)\s+([^\n|;&]*)")


def archive_paths(run: str) -> list[str]:
    match = ARCHIVE.search(run)
    if not match:
        return []
    return [p.strip("/") for p in shlex.split(match.group(2)) if not p.startswith("-")]


def covered(path: str, packed: list[str]) -> bool:
    return any(path == p or path.startswith(p + "/") for p in packed)


def is_unconditional_checkout(step: dict) -> bool:
    return str(step.get("uses") or "").startswith("actions/checkout@") and not step.get("if")


def job_failures(name: str, job: dict) -> list[str]:
    steps = [s for s in job.get("steps") or [] if isinstance(s, dict)]
    failures = []
    for index, step in enumerate(steps):
        if step.get("id") != "mirror-scripts" or (step.get("env") or {}).get("SCRIPTS_DIR"):
            continue
        packed = archive_paths(str(step.get("run") or ""))
        if not packed:
            continue
        for later in steps[index + 1:]:
            if is_unconditional_checkout(later):
                break
            run = "\n".join(line.split(" #", 1)[0] for line in str(later.get("run") or "").splitlines()
                            if not line.lstrip().startswith("#"))
            for hit in REPO_SCRIPT.finditer(ARCHIVE.sub("", run)):
                if not covered(hit.group(1), packed):
                    failures.append(
                        f"nightly.yml:{name}: step {later.get('name') or later.get('id')!r} runs {hit.group(1)!r}, "
                        f"but the mirror-scripts archive packs only {packed}; on a runner with a ready mirror the "
                        f"fallback checkout is skipped and bash exits 127. Add the path to the archive."
                    )
    return failures


class MirrorScriptsCoverJobScripts(unittest.TestCase):
    def test_every_mirror_job_gets_the_scripts_it_runs(self) -> None:
        document = yaml.safe_load(NIGHTLY.read_text(encoding="utf-8")) or {}
        found = [f for name, job in (document.get("jobs") or {}).items() if isinstance(job, dict)
                 for f in job_failures(name, job)]
        self.assertEqual(found, [], "\n".join(found))

    def test_the_admission_job_that_exited_127_is_caught(self) -> None:
        job = {"steps": [
            {"id": "mirror-scripts", "if": "runner.environment == 'self-hosted'",
             "run": 'git --git-dir="$m" archive "$GITHUB_SHA" scripts/ci scripts/prune_nightly_release_assets.py'
                    ' | tar -x -C "$d"'},
            {"if": "steps.mirror-scripts.outputs.ok != 'true'", "uses": "actions/checkout@v4"},
            {"name": "Reserve", "run": "bash .github/scripts/nightly/admit-nightly-next-source.sh"},
        ]}
        self.assertEqual(len(job_failures("admit", job)), 1)
        job["steps"][0]["run"] = job["steps"][0]["run"].replace(
            "scripts/prune_nightly_release_assets.py", "scripts/prune_nightly_release_assets.py .github/scripts/nightly")
        self.assertEqual(job_failures("admit", job), [])

    def test_an_unconditional_checkout_ends_the_check(self) -> None:
        job = {"steps": [
            {"id": "mirror-scripts", "run": 'git --git-dir="$m" archive "$GITHUB_SHA" scripts/ci | tar -x'},
            {"uses": "actions/checkout@v4"},
            {"run": "bash .github/scripts/nightly/x.sh"},
        ]}
        self.assertEqual(job_failures("j", job), [])


if __name__ == "__main__":
    unittest.main()
