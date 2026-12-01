#!/usr/bin/env python3
"""The "cmux-next checks" job's whole-tree guards, on a pull request's merge, before it lands.

Why: the checks job (cmux-next.yml, job `checks`) runs on a feat-cmux-next pull request only with the full-ci label,
and the fast gates job skips a same-repository head for the land tier, so these guards first ran after the merge. On
2026-11-29 base tier run 46286537254 had 15 of them red at once (default cursor, concurrency, string
tables, concentric containers, reduce motion, connection notices, retry prompts, layout grid, instrument tokens, ...),
each landed by a pull request no check had judged; the checks job was red on 5 of 5 base tier runs that day.

What: each guard below whose inputs the merge changes runs on the merge (HEAD). A red there is the pull request's only
when the same guard passes on the base (HEAD^1, exported to a scratch tree): a red the base already has is base debt,
named as a warning and never this gate's result. The guards run together; the slowest (concurrency, crash safety)
take about 2 minutes on the base tier's runner. The checks job itself is unchanged and still judges every tier.
Crash safety is not here: its step in the checks job is a batch cadence ratchet that skips ordinary PRs on purpose.

Usage: fast_gate_static_checks.py [--repo DIR] [--base REV] [--head REV] [--changed FILE] [--list]
"""
from __future__ import annotations

import argparse
import concurrent.futures
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

PKG = "Packages/macOS/CmuxNext/"
S = "scripts/cmux-next/"

# (the checks job's step name, argv with {root} for the tree, the path prefixes that are its inputs). The step names
# are cmux-next.yml's, so a red here names the same check a base tier run would.
GUARDS: list[tuple[str, list[str], tuple[str, ...]]] = [
    ("Default cursor (no pointing hand in app UI)",
     ["python3", "-I", S + "check-default-cursor.py", "{root}"], (PKG, "webviews/", S + "check-default-cursor.py")),
    ("Main-thread concurrency",
     ["bash", S + "check-concurrency.sh", "{root}/" + PKG.rstrip("/")], (PKG, "Packages/Shared/", S + "check-concurrency")),
    ("String tables (21 languages)",
     ["bash", S + "check-l10n.sh", "{root}"], (PKG, S + "check-l10n")),
    ("Containers concentric with their buttons",
     ["python3", "-I", S + "check-concentric-containers.py", "{root}"], (PKG, "webviews/src/", S + "check-concentric")),
    ("Reduce Motion audit",
     ["python3", "-I", S + "reduce-motion-audit.py", "--root", "{root}", "--check"],
     (PKG, "webviews/", "cmux-next-ios/", S + "reduce-motion")),
    ("Connection notices",
     ["bash", S + "check-connection-notices.sh", "{root}"],
     (PKG, "webviews/", "cmux-next-ios/", "web/", S + "check-connection-notices")),
    ("Retry prompts",
     ["python3", "-I", S + "check-retry-prompts.py", "--root", "{root}"],
     (PKG, "webviews/", "cmux-next-ios/", S + "check-retry-prompts")),
    ("Layout grid",
     ["python3", "-I", S + "gen-layout-grid.py", "--check"], (PKG, "webviews/", "schemas/", S + "gen-layout-grid")),
    ("Instrument tokens",
     ["python3", "-I", S + "gen-instrument-tokens.py", "--check"],
     (PKG, "webviews/", "schemas/", S + "gen-instrument-tokens")),
    # The nightly's static capability check, in seconds and with no app build: a capability identify_capabilities adds
    # at runtime that the app lists and RUNTIME_ONLY misses fails every nightly at "Bundle the cmux-tui client". #70486
    # added agent-session-fork-live-v1 that way (capabilities.rs, agent_session_attach.rs, daemon-capabilities.json);
    # its pull request never ran this test (the step-table copy did not start for it), and nightly runs 46544406204,
    # 46548440788 and 46555108368 failed until #70744. Inputs: any crate source (the consts live outside
    # capabilities.rs), the app's list, the RUNTIME_ONLY script, the static check and the test. Its name is
    # cmux-next-guards.yml's step.
    ("Every runtime-added app capability is skipped by the static check",
     ["python3", "-I", "tests/test_cmux_next_static_capability_runtime_only.py"],
     ("cmux-tui/crates/", "plans/cmux-next/daemon-capabilities.json", S + "daemon_capability_needs.py",
      S + "check-daemon-capabilities.sh", "tests/test_cmux_next_static_capability_runtime_only.py")),
]

TIMEOUT_S = 600


def git(repo: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, text=True).stdout


def changed_files(repo: Path, base: str, head: str) -> list[str]:
    return [p for p in git(repo, "diff", "--no-renames", "--name-only", base, head).splitlines() if p]


def selected(changed: list[str]) -> list[tuple[str, list[str], tuple[str, ...]]]:
    return [g for g in GUARDS if any(p.startswith(pre) for p in changed for pre in g[2])]


def run(argv: list[str], root: Path) -> tuple[int, str, float]:
    start = time.monotonic()
    try:
        p = subprocess.run([a.replace("{root}", str(root)) for a in argv], cwd=root, capture_output=True, text=True,
                           timeout=TIMEOUT_S, env={**os.environ, "GITHUB_WORKSPACE": str(root)})
        return p.returncode, p.stdout + p.stderr, time.monotonic() - start
    except subprocess.TimeoutExpired as e:
        return 124, f"timed out after {TIMEOUT_S} s\n{e.stdout or ''}{e.stderr or ''}", time.monotonic() - start


def export(repo: Path, rev: str, into: Path) -> None:
    archive = subprocess.run(["git", "-C", str(repo), "archive", "--format=tar", rev], check=True,
                             capture_output=True).stdout
    subprocess.run(["tar", "-x", "-C", str(into)], input=archive, check=True)


def judge(results: dict[str, tuple[int, str, float]], base_results: dict[str, tuple[int, str, float]]) -> list[str]:
    """The guards the pull request turned red: red on the merge, green on the base."""
    return [n for n, (rc, _, _) in results.items() if rc != 0 and base_results.get(n, (1,))[0] == 0]


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--repo", default=".")
    ap.add_argument("--base", default="HEAD^1")
    ap.add_argument("--head", default="HEAD")
    ap.add_argument("--changed", help="a file of changed paths, one a line (default: git diff BASE HEAD)")
    ap.add_argument("--list", action="store_true", help="print the guards the change selects and exit")
    ap.add_argument("--summary", help="append a markdown table here (GITHUB_STEP_SUMMARY)")
    args = ap.parse_args(argv)
    repo = Path(args.repo).resolve()
    changed = (Path(args.changed).read_text().splitlines() if args.changed
               else changed_files(repo, args.base, args.head))
    guards = selected(changed)
    if args.list or not guards:
        for name, _, _ in guards:
            print(name)
        if not guards:
            print("static checks: the change touches no guard's inputs")
        return 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(guards)) as pool:
        futs = {name: pool.submit(run, cmd, repo) for name, cmd, _ in guards}
        results = {n: f.result() for n, f in futs.items()}
    reds = [n for n, (rc, _, _) in results.items() if rc != 0]
    base_results: dict[str, tuple[int, str, float]] = {}
    if reds:
        with tempfile.TemporaryDirectory(prefix="static-checks-base-") as tmp:
            export(repo, args.base, Path(tmp))
            by_name = {n: c for n, c, _ in guards}
            with concurrent.futures.ThreadPoolExecutor(max_workers=len(reds)) as pool:
                futs = {n: pool.submit(run, by_name[n], Path(tmp)) for n in reds}
                base_results = {n: f.result() for n, f in futs.items()}
    new = judge(results, base_results)
    lines = ["| check | merge | base | seconds |", "|---|---|---|---|"]
    for name, (rc, out, secs) in results.items():
        base = base_results.get(name)
        verdict = "pass" if rc == 0 else "fail"
        bv = "" if base is None else ("pass" if base[0] == 0 else "fail (base debt)")
        lines.append(f"| {name} | {verdict} | {bv} | {secs:.0f} |")
        if rc != 0:
            kind = "error" if name in new else "warning"
            what = "this pull request turns it red" if name in new else "the base is red too, so it is base debt"
            print(f"::group::{name}: {what}")
            print(out.rstrip()[-20000:])
            print("::endgroup::")
            print(f"::{kind} title={name}::{what} (the checks job's step of the same name)")
    print("\n".join(lines))
    if args.summary:
        with open(args.summary, "a") as fh:
            fh.write("### cmux-next checks on the merge\n\n" + "\n".join(lines) + "\n")
    return 1 if new else 0


if __name__ == "__main__":
    sys.exit(main())
