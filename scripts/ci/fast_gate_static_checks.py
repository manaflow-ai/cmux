#!/usr/bin/env python3
"""The "cmux-next checks" job's whole-tree guards, on a pull request's merge, before it lands.

Why: the checks job (cmux-next.yml, job `checks`) runs on a feat-cmux-next pull request only with the full-ci label,
and the fast gates job skips a same-repository head for the land tier, so these guards first ran after the merge. On
2026-11-29 base tier run 46286537254 had 15 of them red at once (default cursor, concurrency, string
tables, concentric containers, reduce motion, connection notices, retry prompts, layout grid, instrument tokens, ...),
each landed by a pull request no check had judged; the checks job was red on 5 of 5 base tier runs that day.

What: each guard below whose inputs the merge changes runs on the merge (HEAD). A red there is the pull request's when
the same guard passes on the base (HEAD^1, exported to a scratch tree), or when it is red on both and the merge prints
a finding line the base does not (added_findings): a red the base already has is base debt, named as a warning, only
for the findings the base has too. Why: excusing a guard whole while the base was red let every pull request add to
it unseen, so a red guard never turned green again (2026-12-01: the checks job 0/9 on base tier runs, 15 checks red;
Leo, 2026-11-25, ask-b2be76fec0: find "the most genuinely compile/build break catching"). The guards run together; the slowest (concurrency, crash safety)
take about 2 minutes on the base tier's runner. The checks job itself is unchanged and still judges every tier.
Crash safety is not here: its step in the checks job is a batch cadence ratchet that skips ordinary PRs on purpose.

Usage: fast_gate_static_checks.py [--repo DIR] [--base REV] [--head REV] [--changed FILE] [--list]
"""
from __future__ import annotations

import argparse
import concurrent.futures
import os
import re
import signal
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
    # 2026-12-01: red on base tier run 46553278668, each landed by a pull request no check judged (#68375 added a
    # SwiftUI import). 7 to 27 s each on the tip; check-no-process-scan.py is not here (over 140 s on a checkout).
    ("UI text says only what you can act on",
     ["python3", "-I", S + "check-ui-text-budget.py", "{root}"],
     (PKG, "webviews/", "cmux-next-ios/", S + "check-ui-text-budget")),
    ("No new SwiftUI (macOS UI is AppKit)",
     ["python3", "-I", S + "check-no-swiftui.py", "{root}"], ("Packages/", S + "check-no-swiftui")),
    ("No new unbounded calls in acpmux",
     ["python3", "-I", S + "check-unbounded-calls.py", "--root", "{root}", "--ratchet",
      "{root}/" + S + "unbounded-calls-ratchet.json", "{root}/cmux-tui/crates/acpmux/src"],
     ("cmux-tui/crates/acpmux/src/", S + "check-unbounded-calls", S + "unbounded-calls-ratchet")),
    ("No literal state roots (per-build isolation S7, cx-is1kf.8)",
     ["bash", S + "check-state-roots.sh", "{root}", "--strict-rows"],
     ("Packages/", "cmux-tui/", "webviews/", "scripts/", S + "check-state-roots", S + "classic-ids-baseline")),
    ("Main-thread concurrency (main-actor work)",
     ["python3", "-I", S + "check-main-actor-work.py", "--root", "{root}"], (PKG, S + "check-main-actor-work")),
    # ci.yml's Fast static checks (scripts/verify-local.py) skips every pull request into feat-cmux-next, so these
    # three of its checks first ran after the merge: on 2026-11-27 cmux#55708 dropped a catalog's "version" key and
    # turned Fast static checks red on the base. Names and inputs are verify-local.py's CHECKS and CHECK_INPUTS.
    ("XCStrings structure",
     ["python3", "-I", "scripts/lint-xcstrings.py"], ("*.xcstrings", "scripts/lint-xcstrings.py")),
    ("Localization parity",
     ["python3", "-I", "scripts/localization_catalog.py", "check", "--root", "{root}"],
     ("*.xcstrings", "scripts/localization_catalog.py", "scripts/localization-allowed-omissions.json",
      "scripts/localization-plurals.json")),
    ("Workspace Swift package groups",
     ["python3", "-I", "scripts/check-workspace-package-groups.py", "--check"],
     ("Packages/", "cmux.xcworkspace/contents.xcworkspacedata", "scripts/check-workspace-package-groups.py")),
    # 2026-12-03: #73635 added agents.desktopSessions.enabled to the settings schema without a published-keys.txt row;
    # no check on the pull request read the registry (ci/steps.toml's persisted-formats is land-tier), so the base's
    # cmux_next_persisted_settings_keys_published_or_retired went red (fixed by #73951). Same checker as that step;
    # seconds, no cargo. A finding the base already has is base debt, a new one fails the pull request.
    ("Persisted formats ship their migration (settings keys published or retired)",
     ["python3", "-I", "scripts/ci/persisted_formats.py", "--root", "{root}"],
     ("schemas/settings/", "persisted-formats/", "cmux-tui/persisted-formats/", "cmux-tui/crates/",
      "Packages/", "cmux-next-ios/", "webviews/src/", "scripts/ci/persisted_formats.py",
      "scripts/ci/fast_gate_static_checks.py")),
]

TIMEOUT_S = 600
SPECULATION_INTERVAL_S = 0.25
PIPE_DRAIN_TIMEOUT_S = 1


def git(repo: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, text=True).stdout


def changed_files(repo: Path, base: str, head: str) -> list[str]:
    return [p for p in git(repo, "diff", "--no-renames", "--name-only", base, head).splitlines() if p]


def matches(path: str, pattern: str) -> bool:
    """A path prefix, or "*.EXT": any file with that suffix anywhere in the tree."""
    return path.endswith(pattern[1:]) if pattern.startswith("*") else path.startswith(pattern)


def selected(changed: list[str]) -> list[tuple[str, list[str], tuple[str, ...]]]:
    return [g for g in GUARDS if any(matches(p, pre) for p in changed for pre in g[2])]


def run(argv: list[str], root: Path, *,
        merge: concurrent.futures.Future[tuple[int, str, float]] | None = None) -> tuple[int, str, float]:
    """Run a guard. A speculative base copy can stop once its merge copy passes."""
    start = time.monotonic()

    def merge_passed() -> bool:
        if merge is None or not merge.done() or merge.cancelled():
            return False
        return merge.exception() is None and merge.result()[0] == 0

    if merge_passed():
        return 125, "base guard skipped after merge passed", time.monotonic() - start

    command = [a.replace("{root}", str(root)) for a in argv]
    deadline = start + TIMEOUT_S
    with subprocess.Popen(command, cwd=root, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                          start_new_session=True, env={**os.environ, "GITHUB_WORKSPACE": str(root)}) as process:
        while True:
            remaining = max(0.0, deadline - time.monotonic())
            interval = min(remaining, SPECULATION_INTERVAL_S) if merge is not None else remaining
            try:
                out, err = process.communicate(timeout=interval)
            except subprocess.TimeoutExpired:
                discard = merge_passed()
                if not discard and time.monotonic() < deadline:
                    continue
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                if discard:
                    return 125, "base guard stopped after merge passed", time.monotonic() - start
                try:
                    out, err = process.communicate(timeout=PIPE_DRAIN_TIMEOUT_S)
                except subprocess.TimeoutExpired as error:
                    # A descendant in a separate process group can keep either pipe open.
                    out = (error.stdout or b"").decode(process.stdout.encoding, errors="replace")
                    err = (error.stderr or b"").decode(process.stderr.encoding, errors="replace")
                return 124, f"timed out after {TIMEOUT_S} s\n{out}{err}", time.monotonic() - start
            return process.returncode, out + err, time.monotonic() - start


def export(repo: Path, rev: str, into: Path) -> None:
    """REV's tree into INTO, streamed from git archive into tar (the tree is about 1.6 GB: holding it in memory first
    cost a runner that much RAM and the copy's time)."""
    archive = subprocess.Popen(["git", "-C", str(repo), "archive", "--format=tar", rev], stdout=subprocess.PIPE)
    try:
        subprocess.run(["tar", "-x", "-C", str(into)], stdin=archive.stdout, check=True)
    finally:
        archive.stdout.close()
        if archive.wait() != 0:
            raise subprocess.CalledProcessError(archive.returncode, "git archive")
    give_history(repo, rev, into)


def give_history(repo: Path, rev: str, into: Path) -> None:
    """Make the export a git tree whose HEAD is REV and whose HEAD^1 resolves, reading REPO's objects (no copy).
    Why: a guard that ratchets against HEAD^1 (check-connection-notices.sh) exits 2 "cannot judge" in a tree with no
    git and prints no finding, so every finding the base has was counted as added by the pull request (run
    46573239182: 3 "added" in Swift files a gallery change never touched). Where REPO is too shallow to hold REV's
    parent, HEAD is a stand-in commit of REV's tree on a parent with the same tree: the base judged against itself."""
    tip = git(repo, "rev-parse", f"{rev}^{{commit}}").strip()
    if subprocess.run(["git", "-C", str(repo), "rev-parse", "--verify", "--quiet", f"{tip}^1^{{commit}}"],
                      capture_output=True).returncode != 0:
        who = ["-c", "user.name=static-checks", "-c", "user.email=static-checks@invalid"]
        tree = git(repo, "rev-parse", f"{tip}^{{tree}}").strip()
        parent = git(repo, *who, "commit-tree", tree, "-m", "stand-in for the base's parent").strip()
        tip = git(repo, *who, "commit-tree", tree, "-p", parent, "-m", "stand-in for the base").strip()
    objects = (repo / git(repo, "rev-parse", "--git-common-dir").strip() / "objects").resolve()
    git(into, "init", "-q")
    (into / ".git/objects/info/alternates").write_text(f"{objects}\n")
    git(into, "update-ref", "--no-deref", "HEAD", tip)
    git(into, "read-tree", "HEAD")  # the index lists the tree, so a guard's `git ls-files` sees what it sees on the merge


# What varies between two runs of one guard and is no finding: the tree's root (the merge is the checkout, the base a
# scratch export), a scratch path, a line number (an edit above a finding moves it), a duration.
_ROOTISH = re.compile(r"/tmp/[\w.-]+|/(?:home|Users|mnt|private)/\S*?/(?=(?:Packages|scripts|webviews|cmux-tui|web|"
                      r"cmux-next-ios|schemas|tests|docs|plans|\.github)/)")
_LINE_NO = re.compile(r"(:|\bline |#L)\d+")
_DURATION = re.compile(r"\b\d+(?:\.\d+)?\s?(?:ms|s)\b")
_NUMBER = re.compile(r"\d+")
# Lines a guard prints that are not findings: summaries and backlogs. An inventory tally ("N tables, M keys",
# "N catalogs, M locales: K parity errors") grows with every table a pull request adds while the finding lines above it
# stay the same; each finding is its own line. The prepush gate's INFO, kept equal to it
# by tests/test_ci_fast_gate_static_checks.py; 2026-12-01 cmux#70085 failed on check-l10n's tally, then
# on localization_catalog.py's. localization_catalog.py's "more strings await review" note is growth it reports and
# never fails (its DEBT_ENFORCED), so no pull request adding translated-by-machine strings to a catalog fails on it:
# cmux#73193 did, and the debt ratchet forbids raising the baseline to quiet it.
_INFO = re.compile(r"^(needs_review \(machine translated\)|note: more strings await review|\d+ [a-z]+, \d+ [a-z]+[,:]|::warning|.*ratchet debt|perf source guard: )")


def _finding(line: str, roots: tuple[str, ...]) -> str:
    for root in roots:
        if root:
            line = line.replace(root.rstrip("/") + "/", "{root}/").replace(root.rstrip("/"), "{root}")
    line = _ROOTISH.sub("{root}/", line)
    return _DURATION.sub("{t}", _LINE_NO.sub(r"\1N", line)).strip()


def added_findings(merge_out: str, base_out: str, roots: tuple[str, ...] = ()) -> list[str]:
    """The finding lines MERGE_OUT prints that BASE_OUT does not, once each (a line the merge prints more often than the
    base counts again): roots, scratch paths, line numbers and durations masked (_finding). A line that differs from a
    base line only in its numbers, each no higher than the base's (a count the change lowered, "2 failure(s)" against
    "3"), adds nothing; one that is higher ("13 process-scan line(s), baseline 10" against 12) is the change's."""
    base: dict[str, int] = {}
    base_numbers: dict[str, list[list[int]]] = {}
    for raw in base_out.splitlines():
        line = _finding(raw, roots)
        if line:
            base[line] = base.get(line, 0) + 1
            base_numbers.setdefault(_NUMBER.sub("#", line), []).append([int(n) for n in _NUMBER.findall(line)])
    added = []
    for raw in merge_out.splitlines():
        line = _finding(raw, roots)
        if not line or _INFO.match(line):
            continue
        if base.get(line, 0) > 0:
            base[line] -= 1
            continue
        numbers = [int(n) for n in _NUMBER.findall(line)]
        if any(len(b) == len(numbers) and all(m <= n for m, n in zip(numbers, b))
               for b in base_numbers.get(_NUMBER.sub("#", line), ())):
            continue
        added.append(raw.rstrip())
    return added


def judge(results: dict[str, tuple[int, str, float]], base_results: dict[str, tuple[int, str, float]],
          roots: tuple[str, ...] = ()) -> list[str]:
    """The guards the pull request turned red: red on the merge, and green on the base or red there without a finding
    line the merge prints (added_findings). A base that gave no result counts as green: the red is the merge's."""
    new = []
    for name, (rc, out, _) in results.items():
        if rc == 0:
            continue
        base = base_results.get(name)
        if base is None or base[0] == 0 or added_findings(out, base[1], roots):
            new.append(name)
    return new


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
    # The base runs beside the merge, not after it: the base has been red on most of these guards for days, so nearly
    # every run needed the base pass anyway, and running it second doubled the job (2026-12-01, job 142475969178: the
    # step took 178 s, its slowest merge guard 57 s). Each base copy keeps running until its own merge copy is
    # known green or the base copy finishes. Only reds use the base result. Detector:
    # test_ci_fast_gate_static_checks.BaseBesideMerge
    with tempfile.TemporaryDirectory(prefix="static-checks-base-") as tmp, \
            concurrent.futures.ThreadPoolExecutor(max_workers=2 * len(guards) + 1) as pool:
        base_root = tmp
        exported = pool.submit(export, repo, args.base, Path(tmp))
        merge_futs = {name: pool.submit(run, cmd, repo) for name, cmd, _ in guards}

        def on_base(name: str, cmd: list[str]) -> tuple[int, str, float]:
            exported.result()
            return run(cmd, Path(tmp), merge=merge_futs[name])

        base_futs = {name: pool.submit(on_base, name, cmd) for name, cmd, _ in guards}
        results = {n: f.result() for n, f in merge_futs.items()}
        reds = [n for n, (rc, _, _) in results.items() if rc != 0]
        base_results: dict[str, tuple[int, str, float]] = {n: base_futs[n].result() for n in reds}
        for n, f in base_futs.items():
            if n not in base_results:
                f.cancel()
        if not reds:
            base_root = ""
        else:
            exported.result()
    roots = (str(repo), str(base_root))
    new = judge(results, base_results, roots)
    lines = ["| check | merge | base | seconds |", "|---|---|---|---|"]
    for name, (rc, out, secs) in results.items():
        base = base_results.get(name)
        verdict = "pass" if rc == 0 else "fail"
        bv = "" if base is None else ("pass" if base[0] == 0 else "fail (base debt)")
        lines.append(f"| {name} | {verdict} | {bv} | {secs:.0f} |")
        if rc != 0:
            kind = "error" if name in new else "warning"
            base = base_results.get(name)
            added = added_findings(out, base[1], roots) if base and base[0] != 0 else []
            what = ("this pull request turns it red" if name in new and not added
                    else f"this pull request adds {len(added)} finding(s) to a guard the base has red" if added
                    else "the base is red too with every finding here, so it is base debt")
            print(f"::group::{name}: {what}")
            for line in added[:50]:
                print(f"::error title={name}: added by this pull request::{line}")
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
