#!/usr/bin/env python3
"""Fail when a workflow job's `runs-on` can resolve to a GitHub-hosted label in manaflow-ai.

Leo, 2026-11-21 00:14Z: "the ci must flow." GitHub-hosted runners (ubuntu-*, macos-*, windows-*) start
nothing for manaflow-ai, so a job whose runs-on can pick one sits queued forever: at 01:20Z 280 cmux
runs had waited 13-15 h on `ubuntu-24.04`. A job takes an owned label instead: the persistent pool
(`cmux-fleet-linux-x64`, cmuxterm-hq runner_pool.py POOL_LABELS), a one-job JIT label
(`cmux-need-*`), a `glaeda-*` Mac, or `fromJSON(vars.RUNNER_POOLS).<key>`.

A hit is a hosted literal a same-repository run can reach:
  - a plain label, or a string literal inside `${{ }}` outside a fork-only branch
    (`github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04'` never evaluates here);
  - a hosted label inside a string literal's JSON list, as in the CI_TRUSTED_RUNNER selector
    `contains(fromJSON('["ubuntu-24.04", ...]'), vars.CI_TRUSTED_RUNNER) && vars.CI_TRUSTED_RUNNER`:
    the list admits the variable's value, so a hosted entry lets the variable route there.
A comparison operand (`vars.X == 'ubuntu-24.04'`) picks nothing and is not a hit.

The fork-branch parsing, runs-on forms and matrix expansion are check_runs_on_pools.py's.

Usage: check_no_hosted_runs_on.py [WORKFLOW_DIR_OR_FILE ...]   (default: .github/workflows)
"""

from __future__ import annotations

import json
import multiprocessing
import os
import re
import sys
import threading
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import check_runs_on_pools as pools  # noqa: E402

HOSTED = re.compile(r"^(?:ubuntu-(?:latest|slim|\d{2}\.\d{2}(?:-arm)?)|macos-(?:latest|\d+(?:-[a-z0-9]+)*)"
                    r"|windows-(?:latest|\d{4}(?:-arm)?|11-arm))$")

# (workflow file name, job id) -> why it may still reach a hosted label. Keep it empty but for reasons
# outside this repository's control.
EXCEPTIONS: dict[tuple[str, str], str] = {
    # .github/language-boundaries.toml: a PR that changes this workflow fails unless Leo labels it (the boundaries
    # are his call), so its CI_TRUSTED_RUNNER list drops ubuntu-24.04 only in a PR he approves.
    ("language-boundaries.yml", "language-boundaries"): "language-boundaries.yml is Leo's to change",
}


def _list_entries(value: str) -> list[str]:
    if not value.startswith("["):
        return []
    try:
        parsed = json.loads(value)
    except ValueError:
        return []
    return [v for v in parsed if isinstance(v, str)] if isinstance(parsed, list) else []


def hosted_labels(text: str) -> list[str]:
    """Hosted labels one runs-on value can resolve to outside a fork-only branch."""
    found: list[str] = []
    at = 0
    outside = []
    for m in pools.EXPRESSION.finditer(text):
        outside.append(text[at:m.start()])
        at = m.end()
        body = m.group(1)
        for s in pools.STRING.finditer(body):
            value = s.group()[1:-1].replace("''", "'")
            candidates = [value] if HOSTED.match(value) else [v for v in _list_entries(value) if HOSTED.match(v)]
            if not candidates or pools.literal_is_fork_only(body, s.start()):
                continue
            if HOSTED.match(value) and pools.is_comparison_operand(body, s.start(), s.end()):
                continue
            found += [c for c in candidates if c not in found]
    outside.append(text[at:])
    for chunk in outside:
        found += [w for w in re.split(r"[\s,\[\]\"']+", chunk.split("#", 1)[0]) if HOSTED.match(w) and w not in found]
    return found


def job_hits(job: dict) -> list[str]:
    import workflow_jobs  # noqa: PLC0415  (tests/ on sys.path via check_runs_on_pools)

    hits: list[str] = []
    for item in workflow_jobs.runs_on_items(job):
        if not isinstance(item, str):
            continue
        for cell in workflow_jobs.expand_matrix(job, item.strip()) or [item]:
            hits += [label for label in hosted_labels(cell) if label not in hits]
    return hits


_POOL_FILES: list[Path] = []


def _hits_one_file(path: Path, yaml_mod, loader) -> list[tuple[str, str, list[str]]]:
    text = path.read_text(encoding="utf-8")
    doc = yaml_mod.load(text, Loader=loader) or {}
    jobs = doc.get("jobs") if isinstance(doc, dict) else None
    if not jobs:
        return []
    found: list[tuple[str, str, list[str]]] = []
    hosted_required: set[str] | None = None
    one_job: set[str] | None = None
    for job_id, job in jobs.items():
        if not isinstance(job, dict) or (path.name, job_id) in EXCEPTIONS:
            continue
        raw_labels = job_hits(job)
        if not raw_labels:
            continue
        if hosted_required is None:
            # A provenance job frozen to GitHub-hosted Ubuntu (`# github-hosted-required:`): npm provenance, PyPI trusted
            # publishing and artifact attestations accept only GitHub's OIDC from a hosted runner (.github/runners.json
            # pools.provenance, hosted: true). It read the provenance pool, which held that label, before it was frozen.
            hosted_required = pools.marked_jobs(text, pools.HOSTED_MARK)
            # A root / fresh-host job marked `# ephemeral-required: why` takes a hosted one-job label (#69303).
            one_job = pools.marked_jobs(text, pools.ONE_JOB_MARK)
        assert one_job is not None
        labels = [label for label in raw_labels
                  if not (job_id in hosted_required and label.startswith("ubuntu-"))
                  and not (job_id in one_job and pools.HOSTED_ONE_JOB.match(label))]
        if labels:
            found.append((path.name, job_id, labels))
    return found


def _hits_slice(bounds: tuple[int, int]) -> list[tuple[str, str, list[str]]]:
    import yaml  # noqa: PLC0415

    loader = getattr(yaml, "CBaseLoader", yaml.BaseLoader)
    start, end = bounds
    files = _POOL_FILES
    out: list[tuple[str, str, list[str]]] = []
    for i in range(start, end):
        out.extend(_hits_one_file(files[i], yaml, loader))
    return out


def hits(files: list[Path]) -> list[tuple[str, str, list[str]]]:
    if not files:
        return []
    import yaml  # noqa: PLC0415
    import workflow_jobs  # noqa: F401, PLC0415

    global _POOL_FILES
    prev_files = _POOL_FILES
    _POOL_FILES = list(files)
    try:
        n_items = len(_POOL_FILES)
        workers = min(os.cpu_count() or 1, 8)
        if (
            n_items >= 24
            and workers >= 2
            and sys.platform != "win32"
            and threading.active_count() == 1
            and not multiprocessing.current_process().daemon
            and getattr(sys.modules.get(__name__), "_hits_slice", None) is _hits_slice
        ):
            chunk = max(4, (n_items + workers * 2 - 1) // (workers * 2))
            slices = [(i, min(i + chunk, n_items)) for i in range(0, n_items, chunk)]
            try:
                found: list[tuple[str, str, list[str]]] = []
                with pools._managed_fork_pool(workers) as pool:
                    for part in pool.map(_hits_slice, slices):
                        found.extend(part)
                return found
            except (OSError, ValueError):
                pass
        loader = getattr(yaml, "CBaseLoader", yaml.BaseLoader)
        found = []
        for path in _POOL_FILES:
            found.extend(_hits_one_file(path, yaml, loader))
        return found
    finally:
        _POOL_FILES = prev_files


def main(argv: list[str]) -> int:
    prism_sock = ""
    prism_digest = None
    prism_meta = None
    prism_cache = None
    try:
        import workflow_runs_on_prism_cache as prism_cache  # noqa: PLC0415

        prism_sock = prism_cache.resolve_prism_socket("CMUX_NO_HOSTED_RUNS_ON_NO_PRISM_CACHE")
        if prism_sock:
            targets = [Path(a) for a in argv] or [pools.ROOT / ".github" / "workflows"]
            wf_jobs = pools._workflow_jobs_path()
            script_paths = [
                Path(__file__).resolve(),
                Path(pools.__file__).resolve(),
                Path(pools.gh_expressions.__file__).resolve(),
            ]
            if wf_jobs is not None:
                script_paths.append(wf_jobs.resolve())
            prism_digest, prism_meta = prism_cache.compute_ac_key(
                scope="ci-no-hosted-runs-on",
                targets=targets,
                script_paths=script_paths,
            )
            if prism_digest and prism_meta is not None:
                if prism_cache.ac_get_verdict(prism_sock, "ci-no-hosted-runs-on", prism_digest, prism_meta) is not None:
                    return 0
    except Exception:
        prism_sock = ""
        prism_digest = None
        prism_meta = None

    found = hits(pools.workflow_files(argv))
    if not found and prism_cache is not None and prism_sock and prism_digest and prism_meta is not None:
        try:
            prism_cache.ac_put_verdict(prism_sock, "ci-no-hosted-runs-on", prism_digest, prism_meta)
        except Exception:
            pass
    for name, job_id, labels in found:
        print(f"{name} {job_id}: runs-on can resolve to GitHub-hosted {', '.join(labels)}, which never starts in "
              "manaflow-ai. Fix: an owned label (cmux-fleet-linux-x64, a cmux-need-* label, a glaeda-* Mac, "
              "or fromJSON(vars.RUNNER_POOLS).<key>); keep hosted labels only behind "
              "`github.repository_owner != 'manaflow-ai' &&`")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
