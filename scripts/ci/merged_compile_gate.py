#!/usr/bin/env python3
"""Compile a pull request's merge commit with the current feat-cmux-next tip before a lander merges it.

Each pull request's compile gates run on its own head merged with the base it last saw. Two pull requests that are
each green that way can still break the base together: cmux#73209 and cmux#73303 (2026-12-03) both changed
CloudMoveCore, each compiled alone, and the merge of #73303 after #73209 left two `pick` parameters, so
feat-cmux-next did not compile until cmux#73355. The same class: cmux#73001 and #73024 (a removed property one still
read), cmux#72870 (a test target).

feat-cmux-next has no required checks (ruleset 26534979 is off; that choice is Lawrence's), so this check runs in the
lander: scripts/gh-merge-green calls it right before `gh pr merge` (tests/test_merged_compile_gate.py,
tests/test_gh_merge_green.py). It:

1. Skips (exit 0) when no compile input changed (cmux_next_fast_gates' SWIFT_COMPILE_PATHS, RUST_COMPILE_PATHS).
2. Takes GitHub's merge commit for the pull request (`pulls/N` merge_commit_sha) when it merges the exact head and
   its first parent is the tip, or the tip's commits since then touch no compile input. GitHub remakes it lazily
   (#73676's was 22 commits behind the tip, 2026-12-03), so otherwise the build VM merges the head onto the live tip
   itself: `cmux-ci compile-check --ref HEAD --merge-onto BASE` (the recipe's merge_live_base, the words the
   controller's own pull request checks send), with a local `git merge-tree` first when there is a checkout, so a
   conflict is exit 1 before any compile. Nothing is pushed. Before that (a client with no --merge-onto still takes
   this route) the gate made the merge commit in a checkout and pushed it to refs/cmux-ci/merge-check/N/SHA, which a
   lane host cannot push (lane-gh pushes branches only): cmux#79929's gate exited 75 after three tries on 2026-12-13
   (GitHub's merge commit 1884fd62b189 on 7f910789bde9, the tip 1a0e51633c64). A push the remote refuses is not
   retried: it answers the same every time.
3. Compiles that commit on the build fleet: `cmux-ci compile-check --ref MERGE --app --recipe-version 2` (the app
   and every target it links, Debug, plus the cmux-tui crates it bundles), with `--package CmuxNext` for a Swift
   change (the test targets) in the same job: on 2026-12-03 #73676's gate sent `--app --release` and
   `--package CmuxNext` as two jobs, and the package job waited 1121 s for a second pool VM, then ran 1070 s cold
   (36.5 min); the pool image keeps the Debug app build warm, so the package leg rides with it on one VM (1180 s wall
   at d6b080b3). A Swift change also sends `--app --release --recipe-version 2` at the same moment, to a second
   Mac: Release is what the Nightly ships, and a `#if DEBUG`-only read compiles in Debug only. It ran 575-796 s, so
   beside the Debug job it adds no wall time; the verdict waits for both, and either one failing refuses the merge.
   A Rust-only change sends the Release job too (its crates' `cfg(debug_assertions)` code; fleet_calls).
4. Reads the tip again. A change to one of this pull request's files that landed during the compile makes the
   verdict stale (exit 3); other changes do not (the compile takes minutes, and the branch takes several Swift
   merges an hour).

Exit 0 pass or skip, 1 the merge commit does not compile or the head does not merge, 3 stale (the head moved, or
the tip changed this pull request's files during the compile: run it again), 4 an unreviewed fork's compile inputs (the
lander refuses until the head is reviewed: compiling runs its code), 75 no verdict (GitHub or the fleet did not
answer, after the gate's own retries: the lander does not merge). The last stdout line is the verdict as JSON; the
errors also go to stderr.

No verdict for an infra reason is retried here, never handed to the lander as a choice. On 2026-12-07 the gate gave
no verdict on cmux#76452, #76597 and #76603 (the fleet job's push of the merge commit failed; fixed in the fleet's
client), and each lander merged past exit 75 with LAND_JUDGE_OVERRIDE. Now a fleet job with no verdict
runs again (only that job: a leg that passed is kept; a job that timed out is not sent again, since it may still
run on the fleet), a merge commit that could not be made or pushed, or a
GitHub read before the compile that failed, runs the whole check again on a fresh read, and a read of the tip after
the compile is read again (the compile's verdict stands): NO_VERDICT_ATTEMPTS tries in all with backoff
(NO_VERDICT_BACKOFF_S), and only a retry that ends inside NO_VERDICT_BUDGET_S starts (a compiling one counts
COMPILE_TIMEOUT_S). Exit 75 comes only after that, and it means "not merged".

What is left: a pull request that merges during the compile and breaks this one without sharing a file with it, or
in the seconds between this check and `gh pr merge`. The post-merge `cmux-next/compile` status and
merged_before_compile.py catch those; a merge queue or the required-checks ruleset would close them, and both are
Lawrence's choice.
"""

from __future__ import annotations

import argparse
import json
import math
import os
import re
import shutil
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any, Callable, Iterable, Mapping, Sequence

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gh_pages  # noqa: E402
import pr_head_ref  # noqa: E402  (a missing refs/pull/N/head falls back to the head commit)
from cmux_next_fast_gates import RUST_COMPILE_PATHS, SWIFT_COMPILE_PATHS  # noqa: E402
from ci_process_tree import run_bounded  # noqa: E402

SWIFT = re.compile(SWIFT_COMPILE_PATHS)
RUST = re.compile(RUST_COMPILE_PATHS)
EXIT = {"pass": 0, "skip": 0, "fail": 1, "conflict": 1, "stale": 3, "untrusted": 4, "unknown": 75}
# GitHub's compare lists at most 300 files: a full list may hide a compile input.
COMPARE_FILE_CAP = 300
FAILED_LINE = re.compile(r"^compile check \S+: failed\b", re.M)
PASSED_LINE = re.compile(r"^compile check \S+: passed\b", re.M)
ERROR_LINE = re.compile(r"^\s*\[[^\]]+\] .*\berror\b.*$", re.M)
COMPILE_TIMEOUT_S = 40 * 60
# A fleet job that timed out may still be queued or running on the fleet: sending it again adds load when the fleet
# has none to spare, so only a job that never got a verdict for another reason (its push, the controller) runs again.
TIMED_OUT = re.compile(r"\btime[ds]? ?out\b", re.I)
# The gate's own retries of an infra no-verdict (module docstring): attempts in all, the wait before each retry, and the
# wall time a retry is planned to end in: one that compiles starts only when its wait and COMPILE_TIMEOUT_S still fit.
# The fetch, push and GitHub reads around a compile are not counted, so the bound is close, not exact.
NO_VERDICT_ATTEMPTS = 3
NO_VERDICT_BACKOFF_S = (60.0, 180.0)
NO_VERDICT_BUDGET_S = 80 * 60

Api = Callable[[str], Any]
Compile = Callable[[Sequence[str]], "tuple[int, str]"]
Sleep = Callable[[float], None]
Clock = Callable[[], float]


class Retry:
    """The retry budget of one gate run: NO_VERDICT_ATTEMPTS tries, NO_VERDICT_BACKOFF_S between them, and no retry
    that could run past NO_VERDICT_BUDGET_S. SLEEP and CLOCK are injected (tests pass a fake clock)."""

    def __init__(self, attempts: int = NO_VERDICT_ATTEMPTS, backoff: Sequence[float] = NO_VERDICT_BACKOFF_S,
                 budget: float = NO_VERDICT_BUDGET_S, sleep: Sleep = time.sleep, clock: Clock = time.monotonic):
        self.attempts, self.budget, self.sleep, self.clock = max(1, attempts), budget, sleep, clock
        # A negative or non-finite wait would raise in sleep or never end: 0 s and dropped.
        self.backoff = [max(0.0, float(x)) for x in backoff if math.isfinite(float(x))]
        self.start = clock()
        self.tries: list[str] = []  # why each retry ran, for the verdict's record

    def again(self, why: str, takes: float = COMPILE_TIMEOUT_S) -> bool:
        """Whether one more try may start, counting every try of this run (a whole check, one fleet job or one GitHub
        read); waits its backoff first when it may. TAKES is the longest the try can run: it must end in the budget."""
        n = 1 + len(self.tries)
        if n >= self.attempts:
            return False
        wait = self.backoff[min(n - 1, len(self.backoff) - 1)] if self.backoff else 0.0
        if self.clock() - self.start + wait + takes > self.budget:
            return False
        print(f"merged compile: no verdict ({why}); try {n + 1} of {self.attempts} in {wait:.0f} s", file=sys.stderr)
        self.tries.append(why)
        self.sleep(wait)
        return True


def compile_inputs(paths: Iterable[str]) -> dict[str, bool]:
    paths = list(paths)
    return {"swift": any(SWIFT.match(p) for p in paths), "rust": any(RUST.match(p) for p in paths)}


Local = Callable[[str, str], "list[str] | None"]


def touches_compile(api: Api, repo: str, old: str, new: str, only: Iterable[str] | None = None,
                    local: Local | None = None) -> str:
    """Why OLD...NEW may change what compiles ("" when it does not): a compile input changed (one of ONLY, when
    given), or NEW does not descend from OLD. The paths come from the clone (LOCAL: `git diff --name-only`, every
    path) when it answers, else from GitHub's compare, which lists at most 300 files: a full list counts as a change
    (#73676's tip moved by 300+ files in the 27 min its compile took, 2026-12-03)."""
    files = local(old, new) if local is not None else None
    if files is None:
        diff = api(f"repos/{repo}/compare/{old}...{new}") or {}
        if diff.get("status") not in ("ahead", "identical"):
            return f"{new[:12]} does not descend from {old[:12]} ({diff.get('status')})"
        files = [str(f.get("filename") or "") for f in diff.get("files") or []]
        if len(files) >= COMPARE_FILE_CAP:
            return f"{old[:12]}...{new[:12]} changes {len(files)}+ files"
    hit = [f for f in files if SWIFT.match(f) or RUST.match(f)]
    if only is not None:
        hit = [f for f in hit if f in set(only)]
        return f"{old[:12]}...{new[:12]} changes files this pull request changes ({', '.join(hit[:3])})" if hit else ""
    return f"{old[:12]}...{new[:12]} changes compile inputs ({', '.join(hit[:3])})" if hit else ""


def tip_of(api: Api, repo: str, base: str) -> str:
    return str(((api(f"repos/{repo}/branches/{base}") or {}).get("commit") or {}).get("sha") or "")


def parse_fleet(code: int, output: str) -> tuple[str, list[str]]:
    """("pass" | "fail" | "unknown", error lines) from one `cmux-ci compile-check` run."""
    if code == 0 and not FAILED_LINE.search(output):
        return "pass", []
    if code == 1 and FAILED_LINE.search(output):
        errors = [line.strip() for line in ERROR_LINE.findall(output)]
        return "fail", errors or [line.strip() for line in FAILED_LINE.findall(output)]
    return "unknown", [line.strip() for line in output.strip().splitlines()[-3:]]


def fleet_calls(merge: str, routes: Mapping[str, bool], onto: str = "") -> list[list[str]]:
    """The fleet jobs of step 3, run at once: the Debug app with the cmux-tui crates (recipe 2), and CmuxNext's test
    targets for a Swift change; and for any compile change the Release app (recipe 2), the configuration the Nightly
    ships and the post-merge cmux-next/compile reads. A Rust-only change gets the Release job too: the Debug job builds
    the crates the app links with debug assertions on, and 109 cmux-tui source files have `cfg(debug_assertions)` code
    (2026-12-04), so a release-only break of a crate reached the Nightly first, the way a `#if DEBUG`-only read did in
    Swift. The Release job runs beside the Debug one, so it adds no wall time."""
    # ONTO: MERGE is the head, and the build VM merges it onto ONTO's live tip (cmux-ci compile-check --merge-onto).
    tail = ["--recipe-version", "2", "--priority", "agent"] + (["--merge-onto", onto] if onto else [])
    debug = ["compile-check", "--ref", merge, "--app"]
    release = ["compile-check", "--ref", merge, "--app", "--release"] + tail
    if not routes["swift"]:
        return [debug + tail, release]
    return [debug + ["--package", "CmuxNext"] + tail, release]


class Conflict(Exception):
    """The head does not merge cleanly with the tip."""


class NoCheckout(RuntimeError):
    """There is no clone to make the merge commit in: a new try cannot change that, so it is not retried."""


class PushRefused(NoCheckout):
    """The remote refused the merge-check ref (a lane host's broker pushes branches only; a read-only credential): the
    same push is refused on every try, so it is not retried (cmux#79929, 2026-12-13: three tries, then exit 75)."""


PUSH_REFUSED = re.compile(r"only branches|not granted|permission|denied|\b403\b|remote rejected|refus", re.I)
MERGE_ONTO_TIP = re.compile(r"^==> --merge-onto tip: ([0-9a-f]{40})\s*$", re.M)


class Merger:
    """Makes the merge commit of a head with the tip when GitHub's is old, and shares it with the build fleet: a
    custom ref (MERGE_REF, one per commit), which starts no workflow (workflows run on branch and tag pushes) and
    needs no force push; `drop` deletes it after the compile. Fixed dates let reruns with the same Git identity,
    tip and head reuse the stored compile result."""

    def __init__(self, repo_dir: str, remote: str = "origin"):
        self.repo_dir, self.remote = repo_dir, remote

    def git(self, *args: str, timeout: int = 300, env: Mapping[str, str] | None = None,
            input: str | None = None) -> subprocess.CompletedProcess:
        kw: dict[str, Any] = {"capture_output": True, "text": True, "timeout": timeout, "env": env}
        if input is not None:
            kw["input"] = input
        else:
            kw["stdin"] = subprocess.DEVNULL
        return run_bounded(["git", "-C", self.repo_dir, *args], **kw)

    def make(self, number: int, base: str, tip: str, head: str) -> str:
        tree = self.merge_tree(number, base, tip, head)
        env = {**os.environ, "GIT_AUTHOR_DATE": "1700000000 +0000", "GIT_COMMITTER_DATE": "1700000000 +0000"}
        for key in ("GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL"):
            env.pop(key, None)
        made = self.git("commit-tree", tree, "-p", tip, "-p", head, "-m",
                        f"merge check: #{number} head {head[:12]} on {base} {tip[:12]}", env=env)
        commit = made.stdout.strip()
        if made.returncode or not re.fullmatch(r"[0-9a-f]{40}", commit):
            raise RuntimeError(f"git commit-tree: {made.stderr.strip()[:300]}")
        pushed = self.git("push", "-q", self.remote, f"{commit}:{MERGE_REF.format(n=number, sha=commit)}")
        if pushed.returncode:
            error = pushed.stderr.strip()[:300]
            raise (PushRefused if PUSH_REFUSED.search(error) else RuntimeError)(
                f"git push of the merge commit: {error}")
        return commit

    def conflicts(self, number: int, base: str, tip: str, head: str) -> None:
        """Raises Conflict when HEAD does not merge cleanly with TIP; pushes nothing (the --merge-onto route)."""
        self.merge_tree(number, base, tip, head)

    def _has_unobstructed_merge_base(self, tip: str, head: str) -> bool:
        mb = self.git("merge-base", "--all", tip, head)
        bases = mb.stdout.split()
        if mb.returncode != 0 or not bases:
            return False
        shallow_out = self.git("rev-parse", "--path-format=absolute", "--git-path", "shallow")
        shallow_file = Path(shallow_out.stdout.strip()) if shallow_out.returncode == 0 and shallow_out.stdout.strip() else None
        if not shallow_file or not shallow_file.is_file():
            return True
        cuts = set(shallow_file.read_text().split())
        if not cuts:
            return True
        behind = ["--not", *bases] if len(bases) == 1 else []
        rev_list = self.git("rev-list", tip, head, *behind)
        return rev_list.returncode == 0 and not cuts.intersection(rev_list.stdout.split())

    def _ensure_merge_base(self, number: int, base: str, tip: str, head: str) -> None:
        """Progressively deepen a shallow clone until TIP and HEAD share an unobstructed merge base."""
        if self.git("rev-parse", "--is-shallow-repository").stdout.strip() != "true":
            return
        if self._has_unobstructed_merge_base(tip, head):
            return
        for flag in ("--deepen=200", "--deepen=1000", "--unshallow"):
            if self.git("rev-parse", "--is-shallow-repository").stdout.strip() != "true":
                break
            pr_head_ref.fetch_pull_heads(
                lambda specs, f=flag: self.git(
                    "fetch", "--no-tags", "--no-recurse-submodules", "--no-write-fetch-head", "-q",
                    f, self.remote, *specs,
                ),
                [f"refs/heads/{base}", pr_head_ref.spec(number)],
                {int(number): head},
            )
            if self._has_unobstructed_merge_base(tip, head):
                return

    def merge_tree(self, number: int, base: str, tip: str, head: str) -> str:
        """The tree of TIP merged with HEAD, made in the clone after fetching both; Conflict when it does not merge."""
        if not self.repo_dir:
            raise NoCheckout("no cmux checkout to make the merge commit in (--repo-dir)")
        # Objects only: no ref or FETCH_HEAD is written, so landers in other worktrees of the same clone never race.
        fetched = pr_head_ref.fetch_pull_heads(
            lambda specs: self.git("fetch", "--no-tags", "--no-recurse-submodules", "--no-write-fetch-head", "-q",
                                   self.remote, *specs),
            [f"refs/heads/{base}", pr_head_ref.spec(number)], {int(number): head})
        if fetched.returncode:
            raise RuntimeError(f"git fetch {base} and #{number}: {fetched.stderr.strip()[:300]}")
        def _check_present(shas: tuple[str, str]) -> str | None:
            checked = self.git("cat-file", "--batch-check", input="".join(f"{sha}^{{commit}}\n" for sha in shas))
            if checked.returncode != 0:
                return shas[0]
            lines = checked.stdout.splitlines()
            if len(lines) != len(shas):
                return shas[0]
            for sha, line in zip(shas, lines):
                if line.endswith(" missing"):
                    return sha
            return None

        missing_sha = _check_present((tip, head))
        if missing_sha is not None:
            raise RuntimeError(f"{missing_sha[:12]} is not in {self.repo_dir} after the fetch")
        self._ensure_merge_base(number, base, tip, head)
        tree = self.git("merge-tree", "--write-tree", tip, head)
        if tree.returncode == 1:
            raise Conflict(tree.stdout.strip().splitlines()[1:4] if tree.stdout else [])
        if tree.returncode:
            raise RuntimeError(f"git merge-tree: {tree.stderr.strip()[:300]}")
        return tree.stdout.split()[0]

    def files_between(self, base: str, old: str, new: str) -> list[str] | None:
        """Every path NEW changes since OLD, when NEW descends from OLD; None when the clone cannot tell."""
        if not self.repo_dir:
            return None
        try:
            if self.git("cat-file", "-e", f"{new}^{{commit}}").returncode:
                self.git("fetch", "--no-tags", "--no-recurse-submodules", "--no-write-fetch-head", "-q", self.remote,
                         f"refs/heads/{base}")
            if self.git("merge-base", "--is-ancestor", old, new).returncode:
                return None
            diff = self.git("diff", "--name-only", "--no-renames", old, new)
        except (OSError, subprocess.SubprocessError):
            return None
        return diff.stdout.splitlines() if diff.returncode == 0 else None

    def drop(self, number: int, commit: str) -> None:
        self.git("push", "-q", self.remote, f":{MERGE_REF.format(n=number, sha=commit)}", timeout=120)


MERGE_REF = "refs/cmux-ci/merge-check/{n}/{sha}"


def check(repo: str, number: int, head: str, base: str, changed: Iterable[str], *, api: Api,
          compile_check: Compile, merger: Any = None, retry: Retry | None = None,
          onto: Callable[[], bool] | None = None) -> dict[str, Any]:
    """The verdict for merging HEAD of pull request NUMBER into BASE now. An infra no-verdict (a GitHub read or the
    merge commit's making or push failed) runs the check again on a fresh read, within RETRY's budget; a fleet job
    with no verdict is run again inside finish."""
    retry = retry or Retry()
    while True:
        verdict = check_once(repo, number, head, base, changed, api=api, compile_check=compile_check, merger=merger,
                             retry=retry, onto=onto)
        if not verdict.pop("transient", False) or not retry.again(verdict["why"]):
            break
    if retry.tries:
        verdict["retried"] = list(retry.tries)
    return verdict


def check_once(repo: str, number: int, head: str, base: str, changed: Iterable[str], *, api: Api,
               compile_check: Compile, merger: Any = None, retry: Retry | None = None,
               onto: Callable[[], bool] | None = None) -> dict[str, Any]:
    """One try of check. A verdict whose "transient" is true is an infra no-verdict that a new try may settle. ONTO
    answers whether the fleet client takes --merge-onto (asked only when GitHub's merge commit is old)."""
    changed = [p for p in changed if p]
    between = getattr(merger, "files_between", None)
    local: Local | None = (lambda old, new: between(base, old, new)) if between else None
    routes = compile_inputs(changed)
    out: dict[str, Any] = {"pr": number, "head": head, "base": base, "merge": "", "tip": "", "errors": [],
                           "made": False, "compiled": {}}
    if not (routes["swift"] or routes["rust"]):
        return {**out, "verdict": "skip", "why": "no compile input changed"}
    try:
        with ThreadPoolExecutor(max_workers=2) as pool:
            pr_fut = pool.submit(api, f"repos/{repo}/pulls/{number}")
            tip_fut = pool.submit(tip_of, api, repo, base)
            pr = pr_fut.result() or {}
            if str((pr.get("head") or {}).get("sha") or "") != head:
                return {**out, "verdict": "stale", "why": f"the head moved from {head[:12]}"}
            tip = tip_fut.result()
        out["tip"] = tip
        merge, old = str(pr.get("merge_commit_sha") or ""), ""
        if not merge or pr.get("mergeable") is not True:
            old = "GitHub has no clean merge commit for this head now"
        else:
            parents = [str(p.get("sha") or "") for p in (api(f"repos/{repo}/commits/{merge}") or {}).get("parents")
                       or []]
            if len(parents) != 2 or parents[1] != head:
                old = f"GitHub's merge commit {merge[:12]} does not merge head {head[:12]}"
            elif parents[0] != tip:
                why = touches_compile(api, repo, parents[0], tip, local=local)
                if why:
                    old = f"GitHub's merge commit {merge[:12]} was made on {parents[0][:12]}, and {why}"
    except (RuntimeError, ValueError, TypeError, KeyError, AttributeError, OSError,
            subprocess.SubprocessError) as error:
        # A 404 (a wrong repository or pull request) answers the same on every try.
        return {**out, "verdict": "unknown", "why": f"cannot read GitHub: {error}",
                "transient": "HTTP 404" not in str(error)}
    if old and onto is not None and onto():
        # GitHub remakes a pull request's merge commit lazily: #73676's was 22 commits behind the tip (2026-12-03).
        # The build VM merges the head onto the live tip itself: nothing to push or delete (module docstring, 2).
        conflicts = getattr(merger, "conflicts", None)
        if conflicts is not None:
            try:
                conflicts(number, base, tip, head)
            except Conflict as conflict:
                return {**out, "verdict": "conflict", "errors": [str(x) for x in (conflict.args[0] if conflict.args
                                                                                    else [])],
                        "why": f"head {head[:12]} does not merge cleanly with {base} {tip[:12]}"}
            except (RuntimeError, ValueError, OSError, subprocess.SubprocessError) as error:
                # The recipe merges and fails on a conflict too: the local look is only the early answer.
                print(f"merged compile: no local merge look ({error}); the build VM merges", file=sys.stderr)
        out["merge"], out["onto"] = head, base
        return finish(repo, base, head, changed, routes, head, tip, out, api=api, compile_check=compile_check,
                      local=local, retry=retry, onto=base)
    if old:
        if merger is None:
            return {**out, "verdict": "unknown", "why": f"{old}, and no checkout to make one in"}
        try:
            merge = merger.make(number, base, tip, head)
        except Conflict as conflict:
            return {**out, "verdict": "conflict", "errors": [str(x) for x in (conflict.args[0] if conflict.args
                                                                                else [])],
                    "why": f"head {head[:12]} does not merge cleanly with {base} {tip[:12]}"}
        except (RuntimeError, ValueError, OSError, subprocess.SubprocessError) as error:
            return {**out, "verdict": "unknown", "why": f"{old}, and making one failed: {error}",
                    "transient": not isinstance(error, NoCheckout)}
        out["made"] = True
    out["merge"] = merge
    try:
        return finish(repo, base, head, changed, routes, merge, tip, out, api=api, compile_check=compile_check,
                      local=local, retry=retry)
    finally:
        if out["made"]:
            # A slow or failed delete of the merge-check ref must not replace the verdict with a traceback (exit 1).
            try:
                merger.drop(number, merge)
            except (RuntimeError, OSError, subprocess.SubprocessError) as error:
                print(f"merged compile: could not delete the merge-check ref of {merge[:12]}: {error}",
                      file=sys.stderr)


def finish(repo: str, base: str, head: str, changed: list[str], routes: Mapping[str, bool], merge: str, tip: str,
           out: dict[str, Any], *, api: Api, compile_check: Compile, local: Local | None = None,
           retry: Retry | None = None, onto: str = "") -> dict[str, Any]:
    calls = fleet_calls(merge, routes, onto)
    with ThreadPoolExecutor(max_workers=len(calls)) as pool:
        results = list(pool.map(compile_check, calls))
    verdicts = [parse_fleet(code, text) for code, text in results]

    def again_() -> list[int]:
        """The legs to send again: no verdict, and not a timeout (TIMED_OUT)."""
        return [i for i, (what, _) in enumerate(verdicts) if what == "unknown"
                and results[i][0] != 124 and not TIMED_OUT.search(results[i][1])]
    # A job with no verdict (the fleet unreachable, its push failed) runs again, alone: a leg that passed keeps its
    # pass, and a red leg refuses at once.
    retry = retry or Retry(attempts=1)
    while (not any(what == "fail" for what, _ in verdicts)
           and len(again_()) == sum(what == "unknown" for what, _ in verdicts) > 0
           and retry.again("the build fleet gave no verdict: " + "; ".join(
               e for what, errors in verdicts if what == "unknown" for e in errors[-1:]))):
        again = again_()
        with ThreadPoolExecutor(max_workers=len(again)) as pool:
            for i, result in zip(again, pool.map(compile_check, [calls[i] for i in again])):
                results[i], verdicts[i] = result, parse_fleet(*result)
    out["compiled"] = {" ".join(c[3:c.index("--recipe-version")]): what for c, (what, _) in zip(calls, verdicts)}
    if onto:
        # The tip the VM merged onto, when the client printed the recipe's line: the read after the compile starts there.
        named = {m for _, text in results for m in MERGE_ONTO_TIP.findall(text)}
        if len(named) == 1:
            tip = out["tip"] = named.pop()
    failed = [errors for what, errors in verdicts if what == "fail"]
    if failed:
        return {**out, "verdict": "fail", "errors": [e for errors in failed for e in errors],
                "why": (f"head {head[:12]} merged onto {base} {tip[:12]} does not compile" if onto else
                        f"merge commit {merge[:12]} (head {head[:12]} on {base} {tip[:12]}) does not compile")}
    unknown = [errors for what, errors in verdicts if what == "unknown"]
    if unknown:
        return {**out, "verdict": "unknown", "errors": [e for errors in unknown for e in errors],
                "why": "the build fleet gave no verdict"}
    # The compile takes minutes (CmuxNext's test targets: 758 s on cmux#73355), and feat-cmux-next takes several
    # Swift merges an hour: refusing on any compile input that lands meanwhile could refuse forever. A tip that
    # changed a file this pull request changes (cmux#73209 and cmux#73303 both changed CloudMoveCore.swift) is
    # stale; other moves pass, and the post-merge compile of the merge commit covers them.
    # A failed read here reads the tip again; the compile's verdict stands (a whole new try would compile again).
    while True:
        try:
            now = tip_of(api, repo, base)
            if now != tip:
                why = touches_compile(api, repo, tip, now, only=changed, local=local)
                if why:
                    return {**out, "verdict": "stale", "tip": now,
                            "why": f"{base} moved to {now} during the compile, and {why}"}
            break
        except (RuntimeError, ValueError, TypeError, KeyError, AttributeError, OSError,
                subprocess.SubprocessError) as error:
            why = f"cannot read GitHub after the compile: {error}"
            if not retry.again(why, takes=120):
                return {**out, "verdict": "unknown", "why": why}
    if onto:
        return {**out, "verdict": "pass", "why": f"head {head[:12]} merged onto {onto} {tip[:12]} compiles"}
    return {**out, "verdict": "pass", "why": f"merge commit {merge[:12]} compiles"}


def gh_api(route: str) -> Any:
    done = run_bounded(["gh", "api", route], capture_output=True, text=True, timeout=60)
    if done.returncode != 0:
        raise RuntimeError(f"gh api {route}: {done.stderr.strip()[:300]}")
    return json.loads(done.stdout or "null")


def fleet_runner(cmux_ci: str) -> Compile:
    def run(args: Sequence[str]) -> tuple[int, str]:
        try:
            done = run_bounded([cmux_ci, *args], capture_output=True, text=True, timeout=COMPILE_TIMEOUT_S)
        except (OSError, subprocess.SubprocessError) as error:
            return 124, f"{cmux_ci} {' '.join(args)}: {error}"
        return done.returncode, done.stdout + done.stderr
    return run


def takes_merge_onto(cmux_ci: str) -> Callable[[], bool]:
    """Whether CMUX_CI's compile-check takes --merge-onto (cmuxterm-hq ci-client.py, 2026-12-13), asked once, lazily:
    an older client takes the push route."""
    seen: list[bool] = []

    def ask() -> bool:
        if not seen:
            try:
                done = subprocess.run([cmux_ci, "compile-check", "--help"], capture_output=True, text=True, timeout=60,
                                      stdin=subprocess.DEVNULL)
                seen.append("--merge-onto" in done.stdout + done.stderr)
            except (OSError, subprocess.SubprocessError):
                seen.append(False)
        return seen[0]
    return ask


def retry_from_env(env: Mapping[str, str]) -> Retry:
    """The run's retry budget; MERGED_COMPILE_NO_VERDICT_BACKOFF_S ("60,180") and MERGED_COMPILE_NO_VERDICT_ATTEMPTS
    change it (tests set the backoff to 0)."""
    backoff, attempts = list(NO_VERDICT_BACKOFF_S), NO_VERDICT_ATTEMPTS
    try:
        if env.get("MERGED_COMPILE_NO_VERDICT_BACKOFF_S"):
            backoff = [float(x) for x in env["MERGED_COMPILE_NO_VERDICT_BACKOFF_S"].split(",") if x.strip()]
        if env.get("MERGED_COMPILE_NO_VERDICT_ATTEMPTS"):
            attempts = int(env["MERGED_COMPILE_NO_VERDICT_ATTEMPTS"])
    except ValueError:
        pass
    return Retry(attempts=attempts, backoff=backoff)


def checkout(given: str | None) -> str:
    """The clone to make merge commits in: GIVEN, else the checkout this script is in ("" when there is none)."""
    if given is not None:
        return given
    top = run_bounded(["git", "-C", str(Path(__file__).resolve().parent), "rev-parse", "--show-toplevel"],
                         capture_output=True, text=True, timeout=30)
    return top.stdout.strip() if top.returncode == 0 else ""


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--repo", required=True)
    ap.add_argument("--pr", type=int, required=True)
    ap.add_argument("--head", required=True, help="the exact head SHA the lander merges")
    ap.add_argument("--base", required=True)
    ap.add_argument("--changed-files", default="",
                    help="the pull request's changed paths, one per line (- stdin; default: read from GitHub)")
    ap.add_argument("--cmux-ci", default="", help="the cmux-ci client (default: cmux-ci on PATH)")
    ap.add_argument("--repo-dir", default=None,
                    help="a cmux clone whose origin is REPO, to make the merge commit in when GitHub's is old "
                         "(default: this script's checkout)")
    ap.add_argument("--untrusted-fork", action="store_true",
                    help="the head is an unreviewed fork's: refuse (exit 4) rather than compile its code on the fleet")
    a = ap.parse_args(argv)
    empty = {"pr": a.pr, "head": a.head, "base": a.base, "merge": "", "tip": "", "errors": [], "made": False,
             "compiled": {}}
    changed, unread = [], ""
    if a.changed_files:
        text = sys.stdin.read() if a.changed_files == "-" else Path(a.changed_files).read_text()
        changed = [line.strip() for line in text.splitlines()]
    else:
        try:
            changed = [str(f.get("filename") or "") for f in gh_pages.items(gh_api, f"repos/{a.repo}/pulls/{a.pr}/files")]
        except (RuntimeError, ValueError, TypeError, AttributeError, OSError, subprocess.SubprocessError) as error:
            unread = f"cannot read the changed files: {error}"
    # A named client that is not there is no client: compiling with it would only fail after reading GitHub.
    cmux_ci = shutil.which(a.cmux_ci or "cmux-ci") or ""
    needed = any(compile_inputs(changed).values())
    if unread:
        verdict = {**empty, "verdict": "unknown", "why": unread}
    elif needed and a.untrusted_fork:
        verdict = {**empty, "verdict": "untrusted", "why": "an unreviewed fork's compile inputs changed"}
    elif needed and not cmux_ci:
        verdict = {**empty, "verdict": "unknown", "why": "no cmux-ci client on PATH"}
    else:
        verdict = check(a.repo, a.pr, a.head, a.base, changed, api=gh_api, compile_check=fleet_runner(cmux_ci),
                        merger=Merger(checkout(a.repo_dir)), retry=retry_from_env(os.environ),
                        onto=takes_merge_onto(cmux_ci))
    if verdict["verdict"] == "unknown" and verdict.get("retried"):
        verdict["why"] += f" (after {1 + len(verdict['retried'])} tries)"
    print(f"merged compile: {verdict['verdict']}: {verdict['why']}", file=sys.stderr)
    for line in verdict["errors"]:
        print(f"  {line}", file=sys.stderr)
    print(json.dumps(verdict, sort_keys=True), flush=True)
    return EXIT[verdict["verdict"]]


if __name__ == "__main__":
    sys.exit(main())
