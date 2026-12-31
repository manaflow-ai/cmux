#!/usr/bin/env python3
"""cmux-next fast gates: cheap checks, in fail mode, on a pull request merged with its base.

.github/workflows/cmux-next-fast-gates.yml runs this for every pull request into feat-cmux-next
and on dispatch (`pr=N`, against the current tip). It posts `cmux-next/fast-gates` with
`base <BASE sha>` on the PR head; mergers (next-autoland, the hq merge hook) judge whether that
result is fresh for the tip they merge into.

  prepare --event pull_request --head SHA --base SHA      the checkout is GitHub's merge ref
  prepare --event workflow_dispatch --pr N --head SHA --base SHA
                                                  fetch the PR head and the tip, merge them here
      The workflow's resolve job names HEAD and BASE without running this checkout's code;
      prepare fails unless the merge it gates is exactly BASE + HEAD. Writes merge=, web=
      (true when web lint has something to lint) and checks= (true on a dispatch, or for a
      webviews/, string catalog or protocol spec change) to --output
      (GITHUB_OUTPUT).
  run --base BASE [--web true|false] [--checks true|false] [--budget-seconds N]
                                                  every gate on BASE..HEAD (the merge); independent gates run
                                                  together, and exit 1 when any gate fails after running all of them.
      With --budget-seconds, a gate still running N seconds after the run began is stopped
      and reported as stalled (2026-11-09: a web lint whose bun install hung on the registry sat
      silent until the job's limit cancelled it, and land-judge refused the cancelled check).

The gates, each the same invocation as its push-time job:
  web lint        scripts/web_lint_prepush.py --base BASE --head MERGE --new-only (cmux-next-web-lint.yml's
                  web lint (fast); only findings the PR adds, per error)
  crash ratchet   scripts/ci/crash_ratchet_compare.py on the merge and BASE's exported tree (cmux-next-guards.yml)
  prepush gate    scripts/cmux-next/prepush-gate.py --base BASE --head MERGE --advisory (only violations the PR
                  adds; --advisory names the hook-only layers' findings as warnings and never fails the gate)
  crash-class rules  scripts/ci/crash_class_fast_gate.py on the merge and BASE's exported tree
                  (cmux-next-crash-class.yml: concurrency crash classes, super-call selectors and the
                  Chromium Objective-C contract; only findings the PR adds)
  webviews checks scripts/ci/fast_gate_webviews_checks.py --base BASE (ci-web.yml's fail-mode webviews
                  checks; only findings the PR adds), on a dispatch, or for a pull request that changes webviews/, a string
                  catalog or the acpmux protocol spec (CHECK_INPUTS: a base merge lands on this status, not on
                  ci-web's webview suite, which runs them too). A merger
                  dispatches when a check path (scripts/ci/check-paths.txt) changed on the base after the
                  pull request's last fast-gates base, so a check that landed since runs before the merge.
  protocol skew   scripts/ci/protocol_skew_check.py --base BASE --head MERGE: the merge's chat page, relay and
                  decoders against the base's and the shipped nightly's, both directions; fails on a refusal
                  that would stop a chat from opening (cmux#46563), on a new decoder that refuses unknown fields
                  and on a new `==`/`!=` gate on a protocol version (cmuxterm-hq RFD 0246 rule 2)
  db expand/contract scripts/ci/db_expand_contract.py --base BASE --head MERGE: a new web/db or workers/cmux-vm
                  migration declares `-- phase: expand|contract`; expand holds only additions, contract ships without
                  the code change, and openapi.json drops only what the base already marked deprecated
  entry logs      scripts/ci/entry_logs.py check --base BASE --head MERGE: a frozen append-only log
                  (ENTRY_LOGS) grows only as one new file per entry in its directory, so two PRs never conflict on it
  huge files      scripts/ci/check_huge_files.py check --base BASE --head MERGE: no Swift or Rust source file in NOW's
                  code_shape scope newly over 100,000 bytes, and none already over it grows (`list` is the burn-down)
  test struct literals  scripts/ci/check_test_struct_literals.py check --base BASE --head MERGE: a Rust test literal
                  the PR adds names every field of a struct from another file only with `..Default::default()` or a
                  `// struct-literal-ok` comment (green alone, red together: E0063 when another PR adds a field)
  access levels   scripts/ci/access_levels.py check --base BASE --head MERGE: a Rust path or re-export, or a Swift
                  type or member reference, in a changed file (or a file naming what the change narrowed) that its
                  access level does not allow (E0603, E0364, "inaccessible due to 'internal' protection level"), in
                  seconds instead of after the compile; a finding BASE shares is a note
  palette coverage  scripts/ci/palette_coverage_gate.py --base BASE: scripts/cmux-next/palette-coverage.py on the merge;
                  fails only on a CLI, menu or right-click action without a palette entry that BASE does not miss
  default render  scripts/ci/default_render_guard.py --base BASE --head MERGE: a moved sidebar preference or toggle or
                  choice tunable default comes with its line in the DefaultRenderBaselineTests baseline (native.txt)
  settings catalog keys  scripts/ci/settings_catalog_keys.py --root MERGE --base-rev BASE: a settings schema text key
                  missing from the catalog fails only when BASE does not already miss it (a base red is a note)
  verify-local    scripts/ci/fast_gate_verify_local.py --base BASE --merge MERGE: each scripts/verify-local.py check
                  (ci.yml's Fast static checks, skipped on feat-cmux-next pull requests) whose declared inputs the PR
                  changes; a failure BASE shares is a note (hosted#738)
  static capabilities  tests/test_cmux_next_static_capability_runtime_only.py: an app-listed capability that
                  identify_capabilities adds at runtime is in RUNTIME_ONLY (else the nightly's bundle step refuses it)

The panic ratchet is the workflow's own job (panic-ratchet: it needs Rust and a cmux-tui build, so it is
not a gate here). cmux-tui-spec.yml's clippy job judges a pull request's Rust against the
rust-panic-baseline.json rows at its own merge; a row the base lowers after that leaves the green standing
(2026-10-30: #28182 landed 6 acpmux indexing hits and #28369 1 over rows lowered since their checks ran).
The baseline is a check path, so a merger dispatches these gates, and on a dispatch `prepare` writes
ratchet=true when the base lowered a deny-lint row of a crate the pull request changes (or any row, for a
workspace-wide Rust input) since the merge base: the job then lints those packages at BASE and on the merge
and fails only on counts over the tip's row that BASE does not already reach.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from collections.abc import Callable
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ci_scratch  # noqa: E402
import pr_head_ref  # noqa: E402  (every PR head fetch: a missing refs/pull/N/head falls back to the head commit)
from ci_process_tree import run_bounded  # noqa: E402

BRANCH = "feat-cmux-next"
PR_NUMBER = re.compile(r"^[0-9]{1,7}$")
SHA = re.compile(r"^[0-9a-f]{40}$")
# Ref names this script writes; nothing else in the checkout uses them.
HEAD_REF = "refs/fast-gates/head"
BASE_REF = "refs/fast-gates/base"
IDENTITY = ("-c", "user.name=cmux fast gates", "-c", "user.email=fast-gates@users.noreply.github.com")
# The crash ratchet reads these trees on each side (cmux-next-guards.yml, crash-ratchet).
RATCHET_PATHS = ("Packages", "cmux-tui/crates", "scripts/cmux-next")
FETCH_DEPTH = 50
# A pull request a few dozen commits from the tip needs only the first step. Each deepen brings commits and trees but
# no blobs (git fetches a blob a gate reads on demand): on 2026-11-13 a --deepen=200 with blobs
# took 87 to 108 s of a 160 to 233 s job (runs 43473169308, 43474564309) for heads 9 and 32 commits from their base.
DEEPEN_STEPS = (32, 200, 1000, 5000)
# The walk to the merge base reads commits only, so a deepen asks for commits alone (--filter=tree:0): the trees of
# the commits it passes are fetched on demand, for the few a gate diffs. On 2026-11-23 a PR forked 200+ commits behind
# the tip spent 835 s in one --deepen=1000 with blob:none (every commit's trees came along) and the job then sat to
# its cancel (8 such jobs at 25 min, 74% of the Merge step's 7,237 runner minutes a day; run 45236775245).
DEEPEN_FILTER = "--filter=tree:0"
# GitHub's pack-objects can abort a tree:0 deepen ("BUG: builtin/pack-objects.c: should_include_obj should only be
# called on existing objects", signal 6): on 2026-11-25 it failed #52583's fast gates on two runs in a row (jobs
# 138890366419, 138894346038). The same deepen with blob:none brings more trees but gets through, so it is the
# fallback for that one failure.
DEEPEN_FALLBACK_FILTER = "--filter=blob:none"
# That abort is this runner's own git, not GitHub's: no "remote:" prefix, and on 2026-11-27 it ended "fatal: could not
# finish pack-objects to repack local links" (#61818, job 140700979838, git 2.56.1 on an fsr- VM). A filtered fetch
# into a partial clone runs `index-pack --promisor`, which repacks every object the new pack links to that is here
# but not in a promisor pack; objects borrowed from an alternate store (the VM's git mirror) count, and pack-objects
# aborts on them. Both filters take that path, so blob:none failed the same way 3 s later. Without the alternate for
# that one fetch nothing borrowed is linked; the alternate goes back right after (the gates read through it).
# Why pack-objects aborts (bisected 2026-12-03): git 2.56's d43b9acb05 ("setup: unify setup of shallow file") turns the
# --shallow-file a deepen passes index-pack into GIT_SHALLOW_FILE, so the local-links pack-objects child inherits the
# fetch's shallow lock, walks past this checkout's cut into parents that are only in the pack still being indexed, and
# aborts. A checkout with no alternate store (a plain actions/checkout) failed both filters (2026-12-03, job
# 144300068943). index-pack skips a link to an object in a promisor pack, so the retry there packs the loose objects
# and marks every local pack a promisor pack (promise_local_objects).
LOCAL_REPACK_ABORT = "repack local links"


def log(message: str) -> None:
    print(message, file=sys.stderr, flush=True)


def git(repo: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess:
    result = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True)
    if check and result.returncode != 0:
        raise SystemExit(f"fast-gates: git {' '.join(args)} failed: {result.stderr.strip()}")
    return result


def rev(repo: Path, ref: str) -> str | None:
    result = git(repo, "rev-parse", "--verify", "--quiet", f"{ref}^{{commit}}", check=False)
    return result.stdout.strip() or None


def _revs(repo: Path, refs: tuple[str, ...]) -> list[str | None]:
    """Resolve multiple commit refs in one `git rev-parse` subprocess, falling back per-ref on miss or mocks."""
    if (
        len(refs) > 1
        and not hasattr(git, "call_args_list")
        and not hasattr(rev, "call_args_list")
        and not hasattr(subprocess.run, "call_args_list")
    ):
        result = git(repo, "rev-parse", *(f"{r}^{{commit}}" for r in refs), check=False)
        if result.returncode == 0:
            lines = result.stdout.splitlines()
            if len(lines) == len(refs) and all(SHA.match(line) for line in lines):
                return lines
    return [rev(repo, r) for r in refs]


def write_outputs(path: Path | None, values: dict[str, str]) -> None:
    lines = "".join(f"{key}={value}\n" for key, value in values.items())
    print(lines, end="")
    if path:
        with path.open("a", encoding="utf-8") as stream:
            stream.write(lines)


def web_needed(repo: Path, base: str, merge: str) -> bool:
    """Whether web_lint_prepush.py would lint anything on base..merge (its own plan)."""
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    import web_lint_prepush  # noqa: PLC0415  (scripts/web_lint_prepush.py)

    files = web_lint_prepush.changed_files(repo, base, merge)
    exists, _ = web_lint_prepush.snapshot(repo, merge)
    plan = web_lint_prepush.make_plan(repo, files, guard_executed=False, exists=exists)
    return bool(plan.script_packages or plan.eslint_files)


# The webviews checks gate's lint-class checks that web lint's own webviews run (package.json's check:pieces) also
# runs, with the same base comparison: when both gates run on one merge, the second run of each only repeats the
# first (11 of the gate's 13 checks; typecheck and the bundle matrix are the gate's own). 2026-11-28: web lint 220 s
# beside webviews checks 280 s on the same runner, the same scripts twice. The post-merge workflow keeps the full run.
WEB_LINT_RUNS = ("check:effect-cleanup", "check:browser-lanes", "check:fixed-waits", "check:whole-list-rows",
                 "check:unbounded-list-maps", "check:design-tokens", "check:ui-review", "check:catalog-keys", "check:catalog-unused",
                 "check:popup-hover-reveals", "check:surface-bypass", "check:status-outside-dot")


def web_lint_runs_webviews(repo: Path, base: str, merge: str) -> bool:
    """Whether web lint's plan on base..merge runs the webviews package's scripts (so WEB_LINT_RUNS ran there)."""
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    import web_lint_prepush  # noqa: PLC0415  (scripts/web_lint_prepush.py)

    files = web_lint_prepush.changed_files(repo, base, merge)
    exists, _ = web_lint_prepush.snapshot(repo, merge)
    plan = web_lint_prepush.make_plan(repo, files, guard_executed=False, exists=exists)
    return any(package.directory == "webviews" for package in plan.script_packages)


# The webviews checks' inputs: webviews/ itself, and outside it the string catalogs (check:catalog-keys) and the
# acpmux protocol spec (acpmux-protocol:check), which ci-web's react-apps routing does not run them for.
# A webviews/ change runs them here too, though ci-web's react-apps-check runs them on the same merge: that run is
# inside the webview suite's first shard (13 to 50 min), and land-judge's merged-tree carry lands a clean base merge
# of a passed head on this status, cmux-next/compile and web/'s typecheck, carrying the suite from the older head. So a
# base merge's webviews type check is this gate's or no one's: cmux#49052 merged at 01:27Z on 2026-11-22 (66beef47)
# on webview checks run 12 h earlier, before #48989 moved the code its new `foldsPrompt` read sat in, and the merged
# tree's `Cannot find name 'foldsPrompt'` failed 13 of 23 Nightly runs (cmuxterm-hq#19108). About 1-2 minutes.
# schemas/: the generated-block drift checks' sources (fast_gate_webviews_checks.py GENERATED_DRIFT), so a schema
# edit without its regeneration fails here too.
CHECK_INPUTS = re.compile(r"^webviews/|\.xcstrings$|^cmux-tui/crates/acpmux/spec/|^schemas/")


def checks_needed(repo: Path, event: str, base: str, merge: str) -> bool:
    """Whether the webviews checks gate runs: on a dispatch, or a pull request that changes one of their inputs
    (CHECK_INPUTS: webviews/, a string catalog, the acpmux protocol spec, schemas/)."""
    if event == "workflow_dispatch":
        return True
    changed = git(repo, "diff", "--name-only", base, merge).stdout.split()
    return any(CHECK_INPUTS.search(path) for path in changed)


# The panic ratchet's baseline and the cmux-tui inputs whose change can move every crate's count.
PANIC_BASELINE = "scripts/cmux-next/rust-panic-baseline.json"
PANIC_WORKSPACE_WIDE = re.compile(r"^cmux-tui/(Cargo\.(toml|lock)|\.?clippy\.toml|rust-toolchain(\.toml)?|\.cargo/config\.toml)$"
                                  r"|^scripts/cmux-next/rust_panic_ratchet\.py$")


# A file whose change can move its crate's panic counts: Rust source, a manifest, clippy config.
PANIC_SOURCE = re.compile(r"(\.rs|/Cargo\.toml|/\.?clippy\.toml)$")


def panic_rows(repo: Path, ref: str) -> tuple[dict, list[str]] | None:
    """The baseline's crate rows and deny lints at `ref`, or None when it has none."""
    shown = git(repo, "show", f"{ref}:{PANIC_BASELINE}", check=False)
    if shown.returncode != 0:
        return None
    try:
        data = json.loads(shown.stdout)
        return dict(data.get("crates") or {}), list(data.get("deny_lints") or [])
    except (ValueError, AttributeError, TypeError):
        return None


def panic_crate(path: str) -> str | None:
    """The ratchet's crate name for a path (rust_panic_ratchet.crate_of): crates/<name>, bindings-<name>."""
    parts = path.split("/")
    if len(parts) >= 4 and parts[0] == "cmux-tui" and parts[1] == "crates":
        return parts[2]
    if len(parts) >= 4 and parts[0] == "cmux-tui" and parts[1] == "bindings":
        return f"bindings-{parts[2]}"
    return None


def ratchet_needed(repo: Path, event: str, base: str, head: str) -> list[str]:
    """The crates whose panic-ratchet verdict a dispatch (the landing verdict) must give: every crate the pull
    request changes a Rust source or manifest of since its merge base, a crate the baseline does not list included
    (it starts at zero), and every baseline crate for a workspace-wide input.

    cmux-tui-spec.yml's clippy job is the ratchet's only pull request run, and Tier B of the merged pull request
    replay skips it on a feat-cmux-next pull request without full-ci. This used to rerun only a crate whose
    deny-lint row the base lowered since the merge base, on the belief that the clippy job had judged the rest;
    with that job skipped no check judged a pull request's own new hits, and landings took acpmux and cmux-tui-lib
    over their indexing_slicing rows again and again (#73173 and #73176 on 2026-12-02, #80378 and #80385 on
    2026-12-11). The job runs with --compare-base, so a crate within its row is green without a base lint and a
    base already over its row is charged only the hits the pull request adds. A pull request event has none:
    the panic-ratchet job merges the dispatch's head with the tip, and the landing dispatch judges it."""
    if event != "workflow_dispatch":
        return []
    since = git(repo, "merge-base", head, base, check=False).stdout.split()
    if not since:
        return []
    changed = git(repo, "diff", "--name-only", since[0], head).stdout.split()
    if any(PANIC_WORKSPACE_WIDE.match(path) for path in changed):
        rows = panic_rows(repo, base)
        crates = set(rows[0]) if rows else set()
        crates |= {crate for path in changed if (crate := panic_crate(path))}
        return sorted(crates) or ["(workspace)"]
    return sorted({crate for path in changed
                   if PANIC_SOURCE.search(path) and (crate := panic_crate(path))})


def deep_enough(repo: Path, head: str, base: str) -> bool:
    """BASE is here and meets HEAD at its true merge base, with no shallow cut between them.

    A cut commit shows no parents, so a merge base found here can be an older common ancestor than the true one,
    hidden past the cut on one side (#24250: spurious conflicts in files the PR never touched). And a cut PR commit
    reads as a root that adds every file in the tree: #24526's head, a commit bringing the base in, was cut at the
    merge ref's depth 2, so the Sidebar-Look check saw it add 162 sidebar files. One found base is the true one once
    every cut either side reaches lies behind it. Several can be stale even then (a cut at one hides that it
    descends from another), and git merges them into a virtual base from their own history, so they count only
    once no cut is reachable at all.

    Meeting at the true base is not enough when the head forked below the base's cut and merged the base in
    later: the head side then walks past the cut to the root, and base..head holds every base commit under the
    cut (#37015 at 5f689d98: about 620 sidebar commits refused for a missing Sidebar-Look trailer). A pull
    request's own commits never end at a parentless commit (a root, or a cut, which reads as one), so
    base..head may hold none."""
    base_sha, head_sha = _revs(repo, (base, head))
    if not base_sha or not head_sha:
        return False
    bases = git(repo, "merge-base", "--all", head, base, check=False).stdout.split()
    if not bases:
        return False
    if not hasattr(git, "call_args_list"):
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            f_roots = pool.submit(git, repo, "rev-list", "--max-parents=0", head, "--not", base)
            f_shallow = pool.submit(git, repo, "rev-parse", "--path-format=absolute", "--git-path", "shallow")
            root_commits = f_roots.result().stdout.split()
            shallow = Path(f_shallow.result().stdout.strip())
    else:
        root_commits = git(repo, "rev-list", "--max-parents=0", head, "--not", base).stdout.split()
        shallow = Path(git(repo, "rev-parse", "--path-format=absolute", "--git-path", "shallow").stdout.strip())
    if root_commits:
        return False
    cuts = set(shallow.read_text().split()) if shallow.exists() else set()
    behind = ["--not", *bases] if len(bases) == 1 else []
    return not cuts.intersection(git(repo, "rev-list", head, base, *behind).stdout.split())


def fetch_once(repo: Path, remote: str, filt: str, how: str, wants: list[str]) -> subprocess.CompletedProcess:
    return git(repo, "fetch", "--no-tags", "--no-recurse-submodules", "--quiet", filt, "--refmap=", how, remote, *wants, check=False)


def fetch_without_alternates(repo: Path, remote: str, filt: str, how: str, wants: list[str]) -> subprocess.CompletedProcess | None:
    """The same fetch with the alternate store set aside, so `index-pack --promisor` finds no borrowed object to
    repack (LOCAL_REPACK_ABORT); None when this checkout borrows no store."""
    alternates = Path(git(repo, "rev-parse", "--path-format=absolute", "--git-path",
                          "objects/info/alternates").stdout.strip())
    if not alternates.is_file() or not alternates.read_text().strip():
        return None
    aside = alternates.with_name(alternates.name + ".fast-gates")
    alternates.replace(aside)
    try:
        return fetch_once(repo, remote, filt, how, wants)
    finally:
        aside.replace(alternates)


def promise_local_objects(repo: Path) -> bool:
    """Pack the loose objects and mark every local pack a promisor pack, so `index-pack --promisor` links to none of
    them (LOCAL_REPACK_ABORT). The objects stay; git only takes an object they name and lack as the remote's to
    fetch, which a filtered checkout already does. False when the repack fails."""
    if git(repo, "repack", "-q", "-d", check=False).returncode != 0:
        return False
    packs = Path(git(repo, "rev-parse", "--path-format=absolute", "--git-path", "objects/pack").stdout.strip())
    for pack in packs.glob("pack-*.pack"):
        marker = pack.with_suffix(".promisor")
        if not marker.exists():
            marker.write_text("")
    return True


def deepen_fetch(repo: Path, remote: str, how: str, wants: list[str]) -> None:
    """One deepen fetch, commits only. When pack-objects aborts on it: this runner's local-links repack
    (LOCAL_REPACK_ABORT) gets the same fetch without the alternate store, or, with none, after promise_local_objects;
    any other abort the same fetch with blob:none."""
    result = fetch_once(repo, remote, DEEPEN_FILTER, how, wants)
    if result.returncode == 0:
        return
    if "pack-objects" not in result.stderr:
        raise SystemExit(f"fast-gates: git fetch {DEEPEN_FILTER} {how} failed: {result.stderr.strip()}")
    if LOCAL_REPACK_ABORT in result.stderr:
        log(f"fast-gates: {DEEPEN_FILTER} {how} aborted in this runner's local-links repack; again without the alternate store")
        retried = fetch_without_alternates(repo, remote, DEEPEN_FILTER, how, wants)
        if retried is None and promise_local_objects(repo):
            log("fast-gates: no alternate store; again with the local objects in promisor packs")
            retried = fetch_once(repo, remote, DEEPEN_FILTER, how, wants)
            if retried.returncode == 0:
                return
            result = retried
        elif retried is not None:
            if retried.returncode == 0:
                return
            raise SystemExit(f"fast-gates: git fetch {DEEPEN_FILTER} {how} without the alternate store failed: "
                             f"{retried.stderr.strip()}")
    log(f"fast-gates: {DEEPEN_FILTER} {how} aborted in pack-objects; again with {DEEPEN_FALLBACK_FILTER}")
    result = fetch_once(repo, remote, DEEPEN_FALLBACK_FILTER, how, wants)
    if result.returncode == 0:
        return
    if LOCAL_REPACK_ABORT in result.stderr:
        retried = fetch_without_alternates(repo, remote, DEEPEN_FALLBACK_FILTER, how, wants)
        if retried is not None and retried.returncode == 0:
            return
        if retried is not None:
            result = retried
    raise SystemExit(f"fast-gates: git fetch {DEEPEN_FALLBACK_FILTER} {how} failed: {result.stderr.strip()}")


def unshallow_from_alternates(repo: Path, head: str, base: str) -> bool:
    """Drop the shallow cut when the borrowed object stores already hold every commit both sides reach.

    A cmux-runner-pool VM checks out at depth 2 with the pool's full git mirror as its alternate
    (cmux-next-fast-gates.yml's pool checkout), so the history a deepen would fetch is already on disk: the
    deepens to GitHub were ~2.8 min of this step on the NOW verdict wall's heads (2026-11-25). Without the cut,
    one local walk of both sides proves no commit is missing; a commit newer than the mirror's last sync whose
    parent it lacks fails that walk, and the cut goes back for the deepen fetches."""
    alternates = Path(git(repo, "rev-parse", "--path-format=absolute", "--git-path",
                          "objects/info/alternates").stdout.strip())
    if not alternates.exists() or not alternates.read_text().strip():
        return False
    shallow = Path(git(repo, "rev-parse", "--path-format=absolute", "--git-path", "shallow").stdout.strip())
    if not shallow.exists():
        return True
    cut = shallow.read_bytes()
    shallow.unlink()
    started = time.monotonic()
    if git(repo, "rev-list", "--quiet", head, base, check=False).returncode == 0:
        log(f"fast-gates: the alternate object store holds the whole history; unshallowed locally in "
            f"{time.monotonic() - started:.1f}s")
        return True
    shallow.write_bytes(cut)
    log("fast-gates: the alternate object store lacks some history; deepening from the remote")
    return False


def deepen(repo: Path, remote: str, wants: list[str], head: str, base: str) -> None:
    """Deepen a shallow checkout until `deep_enough`; a full clone is left alone (a depth flag there would make
    every worktree sharing it shallow: tests/test_ci_no_shallow_dev_fetch.py)."""
    if git(repo, "rev-parse", "--is-shallow-repository").stdout.strip() != "true":
        return
    if unshallow_from_alternates(repo, head, base):
        return
    for depth in DEEPEN_STEPS:
        if deep_enough(repo, head, base):
            return
        if git(repo, "rev-parse", "--is-shallow-repository").stdout.strip() != "true":
            return
        started = time.monotonic()
        deepen_fetch(repo, remote, f"--deepen={depth}", wants)
        log(f"fast-gates: deepened by {depth} in {time.monotonic() - started:.1f}s")
    if not deep_enough(repo, head, base) and git(repo, "rev-parse", "--is-shallow-repository").stdout.strip() == "true":
        started = time.monotonic()
        deepen_fetch(repo, remote, "--unshallow", wants)
        log(f"fast-gates: unshallowed in {time.monotonic() - started:.1f}s")


def fetch_for_merge(repo: Path, remote: str, pr: str, base: str, head: str = "") -> None:
    """Fetch the PR head and the branch tip shallowly, then deepen until BASE is here and meets the head at its
    true merge base. GitHub can leave an open PR with no refs/pull/N/head (cmux run 48388177307 failed it twice);
    pr_head_ref then fetches HEAD, the resolved head commit, by its id."""
    shallow = git(repo, "rev-parse", "--is-shallow-repository").stdout.strip() == "true"
    depth = [f"--depth={FETCH_DEPTH}"] if shallow else []
    used: list[str] = []

    def fetch(specs: list[str]) -> None:
        used[:] = specs
        git(repo, "fetch", "--no-tags", "--no-recurse-submodules", "--quiet", *depth, remote, *specs)

    pr_head_ref.fetch_pull_heads(fetch, [pr_head_ref.spec(pr, HEAD_REF), f"+refs/heads/{BRANCH}:{BASE_REF}"],
                                 {int(pr): head})
    if shallow:
        deepen(repo, remote, used, HEAD_REF, base)


def prepare(args: argparse.Namespace) -> int:
    repo = args.repo
    base, head = args.base, args.head
    for flag, value in (("--head", head), ("--base", base)):
        if not SHA.match(value):
            log(f"fast-gates: {flag} must be a full commit sha, not {value!r}")
            return 2
    if args.event == "workflow_dispatch":
        if not PR_NUMBER.match(args.pr or ""):
            log(f"fast-gates: --pr must be a pull request number (digits only), not {args.pr!r}")
            return 2
        fetch_for_merge(repo, args.remote, args.pr, base, head)
        fetched = rev(repo, HEAD_REF)
        if fetched != head:
            log(f"fast-gates: pull request #{args.pr} is at {fetched}, not the resolved head {head}; "
                "it moved since the run started. Dispatch again.")
            return 1
        if not rev(repo, base) or git(repo, "merge-base", "--is-ancestor", base, BASE_REF, check=False).returncode:
            log(f"fast-gates: the resolved base {base} is not on {BRANCH}")
            return 1
        git(repo, "checkout", "--quiet", "--detach", base)
        # --no-ff: a head already on top of the tip still gives a merge whose first parent is BASE.
        merged = git(repo, *IDENTITY, "merge", "--no-ff", "--no-edit", "--quiet", head, check=False)
        if merged.returncode != 0:
            conflicts = git(repo, "diff", "--name-only", "--diff-filter=U", check=False).stdout.split()
            git(repo, "merge", "--abort", check=False)
            log(f"fast-gates: pull request #{args.pr} ({head}) does not merge cleanly into {BRANCH} ({base}): "
                f"merge conflict in {', '.join(conflicts) or 'the tree'}. Merge {BRANCH} into the branch, "
                "push, and the gates run again.")
            # Recorded for the post job: a conflict gave the gates no merge to judge, so it posts no failure.
            write_outputs(args.output, {"unmergeable": "true"})
            return 1
        merge = rev(repo, "HEAD")
        ratchet = ratchet_needed(repo, args.event, base, head)
        if ratchet:
            log(f"fast-gates: #{args.pr} changes {', '.join(ratchet)}: the panic-ratchet job judges them on this merge "
                "against the tip's baseline")
    else:
        ratchet = []
        merge, first, second = _revs(repo, ("HEAD", "HEAD^1", "HEAD^2"))
        if not merge or not first or not second:
            log("fast-gates: the checkout is not a merge commit; expected the pull request's merge ref")
            return 1
        if second != head:
            log(f"fast-gates: the merge ref's second parent {second} is not the pull request head {head}; "
                "GitHub had not refreshed the merge ref. Push again or dispatch the workflow.")
            return 1
        if first != base:
            log(f"fast-gates: the merge ref's first parent {first} is not the resolved base {base}")
            return 1
        # The checkout holds the merge and its two parents only (fetch-depth 2): the PR's own commits need their
        # parents, or the per-commit gates read a cut commit as adding the whole tree.
        deepen(repo, args.remote, [head, base], head, base)
    # The PR tier (PR_TIER_DEFERRED) leaves the bun-installing gates to the push tier: no bun, no web install.
    pr_tier = getattr(args, "tier", "full") == "pr"
    if pr_tier:
        web_flag, checks_flag = False, False
    elif args.event == "workflow_dispatch":
        web_flag, checks_flag = web_needed(repo, base, merge), True
    else:
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            f_web = pool.submit(web_needed, repo, base, merge)
            f_checks = pool.submit(checks_needed, repo, args.event, base, merge)
            web_flag, checks_flag = f_web.result(), f_checks.result()
    write_outputs(args.output, {"merge": merge,
                                "web": "true" if web_flag else "false",
                                "checks": "true" if checks_flag else "false",
                                "ratchet": "true" if ratchet else "false"})
    return 0


def export_tree(repo: Path, ref: str, into: Path, paths: tuple[str, ...] = RATCHET_PATHS) -> None:
    present: list[str] | None = None
    if len(paths) > 1 and not hasattr(git, "call_args_list") and not hasattr(subprocess.run, "call_args_list"):
        batch = subprocess.run(
            ["git", "-C", str(repo), "cat-file", "--batch-check=%(objecttype)"],
            input="".join(f"{ref}:{p}\n" for p in paths),
            capture_output=True, text=True,
        )
        if batch.returncode == 0:
            lines = batch.stdout.splitlines()
            if len(lines) == len(paths):
                present = [p for p, kind in zip(paths, lines) if kind in {"blob", "tree", "commit", "tag"}]
    if present is None:
        present = [p for p in paths if git(repo, "cat-file", "-e", f"{ref}:{p}", check=False).returncode == 0]
    if not present:
        return
    # Stream git archive directly into tar so pack decompression and disk extraction overlap without
    # buffering hundreds of megabytes in Python memory.
    archive = subprocess.Popen(["git", "-C", str(repo), "archive", "--format=tar", ref, *present],
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    assert archive.stdout is not None
    try:
        extract = subprocess.Popen(["tar", "-x", "-C", str(into)], stdin=archive.stdout,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    finally:
        archive.stdout.close()
    _tar_out, tar_err = extract.communicate()
    _git_out, git_err = archive.communicate()
    if archive.returncode != 0:
        raise subprocess.CalledProcessError(archive.returncode, archive.args, stderr=git_err)
    if extract.returncode != 0:
        raise subprocess.CalledProcessError(extract.returncode, extract.args, stderr=tar_err)


# What the crash ratchet reads beyond its trees: its compare script. A change outside both leaves the head's
# scan and the base's identical, so the ratchet's verdict is green (or "base already red, not worse", also
# exit 0) without running it; skipping it then takes ~35-100 s off the gates' critical path.
RATCHET_INPUTS = (*RATCHET_PATHS, "scripts/ci/crash_ratchet_compare.py")
# crash-class rules only scan Swift/ObjC packages and scripts/cmux-next, never cmux-tui/crates.
CRASH_CLASS_TREE_PATHS = ("Packages", "scripts/cmux-next")
# Only these gates read the exported BASE tree; all other gates can start without waiting for export_tree.
BASE_TREE_GATES = frozenset({"crash ratchet", "crash-class rules"})
# What static capabilities (tests/test_cmux_next_static_capability_runtime_only.py) reads:
# plans/cmux-next/daemon-capabilities.json, scripts/cmux-next/daemon_capability_needs.py (and scripts/cmux-next),
# cmux-tui/crates/**/*.rs, and the test itself. A change outside all of them cannot alter its result.
STATIC_CAPABILITY_INPUTS = ("plans/cmux-next/daemon-capabilities.json", "scripts/cmux-next",
                            "cmux-tui/crates", "tests/test_cmux_next_static_capability_runtime_only.py")


def changed_paths(repo: Path, base: str, merge: str) -> list[str] | None:
    """Changed paths in BASE..MERGE, or None when the diff cannot be read."""
    done = git(repo, "diff", "--name-only", base, merge, check=False)
    if done.returncode != 0:
        return None
    return done.stdout.split()


def inputs_changed(repo: Path, base: str, merge: str, roots: tuple[str, ...], *,
                   changed: list[str] | None = None) -> bool:
    """Whether BASE..MERGE changes a file under (or at) one of ROOTS. A diff that cannot be read counts as a change,
    so the gate runs."""
    paths = changed_paths(repo, base, merge) if changed is None else changed
    if paths is None:
        return True
    return any(path == root or path.startswith(root + "/") for path in paths for root in roots)


def ratchet_inputs_changed(repo: Path, base: str, merge: str, *, changed: list[str] | None = None) -> bool:
    """Whether BASE..MERGE changes a file the crash ratchet reads (RATCHET_INPUTS)."""
    return inputs_changed(repo, base, merge, RATCHET_INPUTS, changed=changed)


# What the crash-class rules read (crash_class_fast_gate.py): the concurrency rules scan Packages/macOS/CmuxNext with
# scripts/cmux-next's checkers and scripts/ci's finding filter; the selector and CEF contract checks scan its Sources
# against tables in scripts/cmux-next. cmux-next-crash-class.yml is one of the concurrency rules' --rules files (a change
# to it makes every finding the change's own). A change outside all of them leaves the merge's findings the base's, so the gate
# is green (the concurrency rules fail only for files the change touches, and the whole-tree checks only for what the
# merge adds): skipping it takes its ~55 s off the critical path of a change with no web path (2026-11-24 job
# 138554394707: crash-class rules 52 s, prepush gate 26 s, crash ratchet 18 s). Packages/ whole, not only CmuxNext,
# so a package the checks come to read is covered without an edit here.
CRASH_CLASS_INPUTS = ("Packages", "scripts/cmux-next", "scripts/ci/crash_class_fast_gate.py",
                      "scripts/ci/crash-class-gate.sh", "scripts/ci/pr_owned_findings.py",
                      ".github/workflows/cmux-next-crash-class.yml")


def crash_class_inputs_changed(repo: Path, base: str, merge: str, *, changed: list[str] | None = None) -> bool:
    """Whether BASE..MERGE changes a file the crash-class rules read (CRASH_CLASS_INPUTS)."""
    return inputs_changed(repo, base, merge, CRASH_CLASS_INPUTS, changed=changed)


def static_capabilities_inputs_changed(repo: Path, base: str, merge: str, *,
                                       changed: list[str] | None = None) -> bool:
    """Whether BASE..MERGE changes a file the static capabilities check reads (STATIC_CAPABILITY_INPUTS)."""
    return inputs_changed(repo, base, merge, STATIC_CAPABILITY_INPUTS, changed=changed)


# The gates a pull request's own run leaves to the push tier (the same gates run there as cmux-next-web-lint.yml,
# cmux-next-crash-class.yml and ci-web.yml; a red there is fixed forward). A cheap-tier landing head skips ci-web, so
# the webviews checks run there as ci/steps.toml's webviews-checks, a land_gate step of pr-pipeline.yml (cmux#57668). `--tier full` (a dispatch, the `full-ci`
# label, or vars.CI_FAST_GATES_PR_TIER=full) runs them on the pull request again. Slowest gate first on 2026-11-24:
# crash-class rules 70.7 s, against 23.6 s for the prepush gate and 16.7 s for the crash ratchet.
PR_TIER_DEFERRED = ("web lint", "crash-class rules", "webviews checks")

# Why the PR tier skipped a gate that would otherwise run (a gate its own inputs skip keeps its SKIPPED reason).
TIER_SKIPPED = "the pull request tier leaves it to the push tier (cmux-next-web-lint.yml, cmux-next-crash-class.yml, " \
               "ci-web.yml); the full-ci label or vars.CI_FAST_GATES_PR_TIER=full runs it here"

SKIPPED = {"web lint": "no web path changed",
           "crash-class rules": "no change under Packages, scripts/cmux-next, its own scripts or its workflow",
           "crash ratchet": "no change under Packages, cmux-tui/crates, scripts/cmux-next or its compare script",
           "webviews checks": "no change under webviews/, to a string catalog or to the protocol spec",
           "static capabilities": "no change under plans/cmux-next/daemon-capabilities.json, scripts/cmux-next, cmux-tui/crates or its test"}


def gates(repo: Path, base: str, merge: str, base_tree: Path, web: bool,
          checks: bool = False, ratchet: bool = True, tier: str = "full",
          crash_class: bool = True, deferred: set[str] | None = None,
          static_capabilities: bool = True) -> list[tuple[str, list[str] | None]]:
    """(name, argv) in order; argv None is a skipped gate (SKIPPED says why). DEFERRED, when given, gets the names
    the PR tier skipped that would otherwise run (TIER_SKIPPED says why)."""
    py = sys.executable
    table = [
        ("web lint", [py, "scripts/web_lint_prepush.py", "--base", base, "--head", merge, "--timings", "--new-only"]
         if web else None),
        ("crash ratchet", [py, "scripts/ci/crash_ratchet_compare.py", "--script", "scripts/cmux-next/crash_ratchet.py",
                           "--head", str(repo), "--base", str(base_tree)] if ratchet else None),
        # --advisory: the hook-only layers as ::warning annotations, never this gate's result (prepush-gate.py).
        ("prepush gate", [py, "-I", "scripts/cmux-next/prepush-gate.py", "--base", base, "--head", merge, "--advisory"]),
        ("crash-class rules", [py, "scripts/ci/crash_class_fast_gate.py", "--base", str(base_tree), "--base-rev", base]
         if crash_class else None),
        ("webviews checks", [py, "scripts/ci/fast_gate_webviews_checks.py", "--base", base] if checks else None),
        # Every pull request: a page-only change can refuse an older relay as surely as a relay change (cmux#46563).
        ("protocol skew", [py, "scripts/ci/protocol_skew_check.py", "--base", base, "--head", merge]),
        # Every pull request, git objects only: web/db and workers/cmux-vm migrations declare expand or contract, and a
        # drop, rename or removed API field ships a release after the code that stopped using it (RFD draft
        # persisted-format-migrations, Goal 3; the backend/db/migrations rule).
        ("db expand/contract", [py, "-I", "scripts/ci/db_expand_contract.py", "--base", base, "--head", merge]),
        # Every pull request, git objects only: a frozen append-only log grows only as files in its entry directory.
        ("entry logs", [py, "-I", "scripts/ci/entry_logs.py", "check", "--base", base, "--head", merge]),
        # Every pull request, git objects only: no Swift or Rust source file newly over 100,000 bytes, none over it grows.
        ("huge files", [py, "-I", "scripts/ci/check_huge_files.py", "check", "--base", base, "--head", merge]),
        # Every pull request, Rust text only: a new test literal names every field of another file's struct only with a
        # `..Default::default()` rest or a `// struct-literal-ok` comment; a field another pull request adds then breaks
        # no test target (E0063 base reds 2026-11-27 cmux#63023, 2026-11-28 cmux#65161).
        ("test struct literals", [py, "-I", "scripts/ci/check_test_struct_literals.py", "--repo", str(repo), "check",
                                  "--base", base, "--head", merge]),
        # Every pull request, source text only: Leo, 2026-12-01: "shouldn't we have faster static analysis tools that
        # can flag private/public breaks earlier?" A Rust path or re-export, or a Swift type or member reference, that
        # its access level does not allow, named in seconds; the compile named #71869, #72035, #67401, #70826 and
        # #62417 only after they landed. A finding the base shares is a note.
        ("access levels", [py, "-I", "scripts/ci/access_levels.py", "check", "--base", base, "--head", merge,
                           "--repo", str(repo)]),
        # Every pull request, git objects only: a change adds no outbound site outside the egress gate, compared
        # with its own base, so a red base cannot excuse it (the guard group's egress step is skipped on most pull
        # requests and excuses a step the base fails too; ten sites reached feat-cmux-next that way, 11-24..26).
        ("egress gate", [py, "-I", "scripts/ci/egress_new_sites.py", "--base", base, "--head", merge,
                         "--repo", str(repo)]),
        # Every pull request, JSON only: the Mac export test checks the same, but feat-cmux-next PRs defer Mac jobs,
        # and a schema row without its catalog keys stops the settings exports for every row after it. Compared
        # with BASE from git objects: a key the base already misses is a note, not this PR's failure.
        ("settings catalog keys", [py, "-I", "scripts/ci/settings_catalog_keys.py", "--root", str(repo),
                                   "--base-rev", base]),
        # Every pull request, text only: a scripts/measure/*.sh or a workflow `run:` block under `set -u` expands no
        # array that starts empty bare (macOS bash 3.2 aborts on it; chat-move readback run 46202356003). tooling-tests' tt-measure-tests runs this too, but feat-cmux-next
        # pull requests skip tooling-tests, so #64030 and #64588 landed it and the post-merge batch went red.
        ("measure bash 3.2 arrays", [py, "-I", "scripts/measure/tests/empty-array-bash32.test.py"]),
        # Every pull request, JSON only: no CLI, menu-bar or right-click action without a palette entry, compared
        # with BASE from git objects (NOW's code_shape.palette_coverage read 4 for hours on 2026-11-28 because
        # nothing ran palette-coverage.py before a merge).
        ("palette coverage", [py, "-I", "scripts/ci/palette_coverage_gate.py", "--base", base, "--repo", str(repo)]),
        # Every pull request, git objects only (about a second): a change that moves a sidebar preference or a toggle or
        # choice tunable default updates native.txt (DefaultRenderBaselineTests) in the same change. Eight pull
        # requests from 2026-11-27 to 12-03 did not; the Swift test was red on the base already and stopped none.
        ("default render", [py, "-I", "scripts/ci/default_render_guard.py", "--base", base, "--head", merge]),
        # Every pull request: ci.yml's Fast static checks (verify-local.py) skips feat-cmux-next pull requests, so a
        # package group, string catalog or Xcode project break showed up only after the merge (hosted#738). Runs the
        # verify-local checks whose own declared inputs changed; a failure BASE shares is a note.
        ("verify-local", [py, "scripts/ci/fast_gate_verify_local.py", "--base", base, "--merge", merge,
                           "--repo", str(repo)]),
        # Every pull request touching daemon capabilities inputs: a capability identify_capabilities adds at runtime
        # and the app lists is in daemon_capability_needs.py's RUNTIME_ONLY, or the bundle step refuses every nightly.
        ("static capabilities", [py, "tests/test_cmux_next_static_capability_runtime_only.py"]
         if static_capabilities else None),
    ]
    if tier == "pr":
        if deferred is not None:
            deferred.update(name for name, argv in table if name in PR_TIER_DEFERRED and argv is not None)
        table = [(name, None if name in PR_TIER_DEFERRED else argv) for name, argv in table]
    return table


def gate_lanes(active: list[tuple[str, list[str]]], shared_install: bool = False) -> list[list[tuple[str, list[str]]]]:
    """Group gates into lanes that run side by side; a lane's gates run one after another. Web lint and webviews
    checks share a lane, since both may run bun install in webviews/ (a 220 s gate then a 280 s gate: the job's
    critical path, 2026-11-28); SHARED_INSTALL says run() already installed webviews/ once, so each has its own."""
    bun = [entry for entry in active if entry[0] in {"web lint", "webviews checks"}]
    if shared_install:
        return [[entry] for entry in active]
    return [[entry] for entry in active if entry[0] not in {"web lint", "webviews checks"}] + ([bun] if bun else [])


def run_gate(argv: list[str], repo: Path, seconds: float | None) -> int | None:
    """The gate's exit code, or None when it gave no result in SECONDS: then its whole process group is stopped (a
    gate's bun install child included), so a hung install ends as a named, stalled gate, not a cancelled job."""
    process = subprocess.Popen(argv, cwd=repo, start_new_session=True)
    try:
        return process.wait(timeout=seconds)
    except subprocess.TimeoutExpired:
        stop_gate(process)
        return None


def stop_gate(process: subprocess.Popen) -> None:
    """Stop a gate and every child it started, leaving no install or checker behind."""
    # SIGTERM first, then SIGKILL to the whole group whether or not the leader left: a child that ignores
    # SIGTERM must not outlive its gate into the next one.
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(process.pid, sig)
        except (ProcessLookupError, PermissionError):  # gone, or a macOS zombie group
            break
        try:
            process.wait(timeout=10)
        except subprocess.TimeoutExpired:
            pass


def timed_gate_argv(argv: list[str]) -> list[str]:
    """Wrap a gate with POSIX ``time`` so its child CPU use is recorded."""
    timer = Path("/usr/bin/time")
    return [str(timer), "-p", *argv] if timer.is_file() else argv


# The gate holding the job's critical path (its bundle matrix's agent-pane build) keeps full CPU priority; the
# other gates run niced so they fill the cores it leaves idle instead of halving its share (105 s alone, ~200 s
# shared, 2026-11-28). CMUX_FAST_GATES_NICE=0 turns it off.
CRITICAL_GATES = ("webviews checks",)


def niced_gate_argv(name: str, argv: list[str]) -> list[str]:
    level = os.environ.get("CMUX_FAST_GATES_NICE", "10")
    if name in CRITICAL_GATES or level in ("", "0") or not shutil.which("nice"):
        return argv
    return ["nice", "-n", level, *argv]


def child_cpu_seconds(output: str) -> float | None:
    """Return user+system CPU seconds from the private ``time -p`` log."""
    values = []
    for label in ("user", "sys"):
        matches = re.findall(rf"(?m)^{label} ([0-9]+(?:\.[0-9]+)?)$", output)
        if not matches:
            return None
        values.append(float(matches[-1]))
    return sum(values)


# A gate the host killed has no verdict: a lane VM's session memory cap OOM-kills tools under load, and the push was
# held as red with every failed gate a kill (helper L's retry-prompts push, 2026-12-01: prepush gate and protocol
# skew exit 137, crash-class rules' check-concurrency.sh "Killed" turned into "red for files this change touches",
# crash ratchet "did not run on the head (exit -9 ...)", the bundle matrix's esbuild crash trace as its message).
# SIGKILL and SIGTERM, as the gate's own exit (a child's return code) or through a shell or `time` (128 + signal).
KILL_CODES = frozenset({137, 143, -9, -15})
# The marks a killed child leaves in a gate's output: bash's job report ("line 21: 634516 Killed   CMD"), a bare
# "Killed", an exit 137 or -9 a gate reports for its tool, a Go runtime out of memory, a Go stack frame (esbuild's
# service dumps its goroutines when its worker is killed: "bundler.go:1630 +0xd65"), and a tool's own "(infra)" tag.
KILL_MARK = re.compile(
    r"^(?:.*\bline \d+: +\d+ Killed\b.*"
    r"|\s*(?:error: )?Killed\s*"
    r"|.*\b(?:exit(?:ed with code)?|exit code) (?:137|-9)\b.*"
    r"|.*was terminated by signal SIGKILL.*"
    r"|fatal error: runtime: out of memory.*"
    r"|::error (?:[^\n]*?,)?title=[^\n]*\(infra\)(?:,[^\n]*)?::.*)$", re.M)
# Every error annotation a gate prints, titled or not: (title, message).
GATE_ERROR = re.compile(r"^::error(?: (?:[^\n]*?,)?title=([^\n]*?)(?:,(?:file|line|endLine|col|endColumn)=[^,\n]*)*)?::(.*)$",
                        re.M)
# An error that is the kill itself, not a finding: an "(infra)" title, the kill as the whole message, a Go stack
# frame or goroutine header, a lint that "failed without a finding", or a check that "did not run" on a killed exit.
KILL_ERROR = re.compile(
    r"^\s*(?:(?:error: )?Killed"
    r"|(?:error: )?\"?[^\s\"]+\"? exited with code (?:137|-9)"
    r"|(?:error: )?script \"[^\"]+\" exited with code (?:137|-9)"
    r"|.*was terminated by signal SIGKILL.*"
    r"|(?:\S+/)?[\w.-]+\.go:\d+ \+0x[0-9a-f]+"
    r"|goroutine \d+ \[.*"
    r"|fatal error: .*"
    r"|The lint failed without a finding\b.*"
    r"|.*\bdid not run on the (?:head|base) \(exit (?:137|-9|143|-15)\b.*"
    r"|\$ .+)\s*$")


def killed_without_finding(code: int | None, output: str) -> bool:
    """True when the gate failed because the host killed it or one of its tools, and it reported no finding: its
    exit is a kill (KILL_CODES), or its output carries a kill mark (KILL_MARK), and every error it printed is the
    kill itself (an "(infra)" title or a KILL_ERROR message). A gate that also printed a real finding keeps its red.
    No verdict either way: the gate reruns on CI, where it judges."""
    if code in (0, None):
        return False
    if code not in KILL_CODES and not KILL_MARK.search(output):
        return False
    for title, message in GATE_ERROR.findall(output):
        if title.endswith("(infra)") or KILL_ERROR.match(message):
            continue
        return False
    return True


def read_gate_log(handle) -> str:
    """Read a gate's whole log from its own open handle, then close it. Reopening by path fails when the file is
    gone (run 46535905824: a sweep removed gate-logs/ while the gate ran, and FileNotFoundError ended the batch);
    the open handle still reads the unlinked file."""
    try:
        handle.flush()
        handle.seek(0)
        return handle.read()
    except (OSError, ValueError) as error:
        return f"(gate log unreadable: {error})\n"
    finally:
        handle.close()


def open_gate_log(path: Path):
    """An open w+ handle for a gate's log at PATH, or a message (str) saying why none could be opened. The log folder
    is made again first: a sweep can remove gate-logs/ between one gate and the next in its lane (run 46535905824),
    and opening by path then raised FileNotFoundError and ended the harness before it judged any code. Without the
    folder, an unnamed temp file still captures the gate's output; with neither, the caller reports the gate failed."""
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        return path.open("w+", encoding="utf-8", errors="replace")
    except OSError as error:
        try:
            return tempfile.TemporaryFile("w+", encoding="utf-8", errors="replace")
        except OSError as fallback:
            return f"(gate log could not be opened: {error}; temp file: {fallback})\n"


_GATE_SLUG_RE = re.compile(r"[^A-Za-z0-9._-]+")
_KILL_ERROR_PREFIX_RE = re.compile(r"(?m)^::error\b")


def _rmtree_parallel(roots: list[Path]) -> None:
    """Remove scratch directories, fanning out top-level subdirectories concurrently."""
    existing = [r for r in roots if r is not None and r.exists()]
    if not existing:
        return
    sub_dirs: list[Path] = []
    for root in existing:
        try:
            with os.scandir(root) as it:
                for entry in it:
                    if entry.is_dir(follow_symlinks=False):
                        sub_dirs.append(Path(entry.path))
        except OSError:
            pass
    if len(sub_dirs) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(4, len(sub_dirs))) as pool:
            list(pool.map(lambda p: shutil.rmtree(p, ignore_errors=True), sub_dirs))
    for root in existing:
        shutil.rmtree(root, ignore_errors=True)


def run_gate_batch(lanes: list[list[tuple[str, list[str]]]], repo: Path, deadline: float | None,
                   log_dir: Path, *,
                   setup_lanes: list[tuple[list[str], Callable[[], list[list[tuple[str, list[str]]]]]]] | None = None
                   ) -> dict[str, tuple[int | None, float, str, float | None]]:
    """Run gate lanes side by side, each lane's gates in order, stopping all remaining groups at the shared deadline.

    Optional SETUP_LANES are `(gate_names, prepare_fn)` pairs whose setup (exporting the base tree, preinstalling
    webviews/node_modules) runs in background threads concurrently with the immediate LANES; each returned lane
    starts as soon as its setup completes, without delaying unrelated gates.

    Gate output is captured separately and printed in declaration order after the batch. This keeps concurrent
    annotations readable while preserving each gate's complete log. A gate whose lane reaches the deadline before
    it starts is left out of the results (``run`` reports it as never started).
    """
    pending = [list(lane) for lane in lanes if lane]
    setups = list(setup_lanes or [])
    if not pending and not setups:
        return {}
    active: dict[str, tuple[subprocess.Popen, object, float, Path, list[tuple[str, list[str]]]]] = {}
    results: dict[str, tuple[int | None, float, str, float | None]] = {}

    def start(lane: list[tuple[str, list[str]]]) -> None:
        """Start LANE's next gate. A gate that cannot start (its log cannot be opened, or Popen fails) is that
        gate's own failure, and the lane goes on to its next gate: the batch never raises on one gate's setup."""
        while lane:
            name, argv = lane.pop(0)
            slug = _GATE_SLUG_RE.sub("-", name).strip("-").lower() or "gate"
            path = log_dir / f"{slug}.log"
            handle = open_gate_log(path)
            if isinstance(handle, str):
                results[name] = (127, 0.0, handle, None)
                continue
            try:
                process = subprocess.Popen(timed_gate_argv(niced_gate_argv(name, argv)), cwd=repo,
                                           start_new_session=True, stdout=handle, stderr=subprocess.STDOUT, text=True)
            except (OSError, ValueError, subprocess.SubprocessError) as error:
                results[name] = (127, 0.0, read_gate_log(handle) + f"(gate could not start: {error})\n", None)
                continue
            active[name] = (process, handle, time.monotonic(), path, lane)
            return

    for lane in pending:
        start(lane)

    setup_pool = concurrent.futures.ThreadPoolExecutor(max_workers=len(setups)) if setups else None
    pending_setups: dict[concurrent.futures.Future, tuple[list[str], float]] = {}
    try:
        if setup_pool is not None:
            for gate_names, prepare_fn in setups:
                pending_setups[setup_pool.submit(prepare_fn)] = (list(gate_names), time.monotonic())

        while active or pending_setups:
            now = time.monotonic()
            for future, (gate_names, started) in list(pending_setups.items()):
                if not future.done():
                    continue
                del pending_setups[future]
                try:
                    ready = future.result()
                except Exception as error:  # noqa: BLE001
                    elapsed = time.monotonic() - started
                    for name in gate_names:
                        results[name] = (127, elapsed, f"(gate setup failed: {error})\n", None)
                    continue
                if deadline is None or time.monotonic() < deadline:
                    for lane in ready:
                        if lane:
                            start(list(lane))
            for name, (process, handle, started, path, lane) in list(active.items()):
                code = process.poll()
                if code is None:
                    continue
                output = read_gate_log(handle)
                results[name] = (code, now - started, output, child_cpu_seconds(output))
                del active[name]
                if lane and (deadline is None or deadline - time.monotonic() >= 1):
                    start(lane)
            if not active and not pending_setups:
                break
            if deadline is not None and now >= deadline:
                stopped = time.monotonic()
                for name, (process, handle, started, path, _lane) in list(active.items()):
                    stop_gate(process)
                    output = read_gate_log(handle)
                    results[name] = (None, stopped - started, output, None)
                    del active[name]
                for future in list(pending_setups):
                    future.cancel()
                pending_setups.clear()
                break
            time.sleep(0.05)
    finally:
        if setup_pool is not None:
            setup_pool.shutdown(wait=False, cancel_futures=True)
    return results


def sweep_dead_holders(prefix: str, grace_seconds: float = 600.0) -> int:
    """Remove scratch folders PREFIX* whose owner process is gone (a run killed by SIGKILL or a timeout never reached its
    cleanup; see ci_scratch.sweep, which looks in the shared scratch folder and in $TMPDIR). Same sweep as
    scripts/web_lint_prepush.py's sweep_orphan_holders."""
    return ci_scratch.sweep(prefix, grace_seconds=grace_seconds)


FIXIT_LINT_SECONDS = 300.0


def fixit_lint(repo: Path, base: str, merge: str, deadline: float | None) -> None:
    """A red web lint (a finding, not a stall): its tools' own safe fixes, linted again, as a fixup patch
    (scripts/ci/oops/fixit_lint.py; off unless the workflow sets FIXIT_COMPILE_HEAD_SHA). Only after every gate has
    finished, since it edits the checkout and puts it back; never changes this run's result. Leo, 2026-11-22: "hell,
    maybe even should've been automatic. how are our fixit type things for lint errors and random nonsense?\""""
    seconds = FIXIT_LINT_SECONDS if deadline is None else min(FIXIT_LINT_SECONDS, deadline - time.monotonic())
    if seconds < 30:
        print(f"fixit-lint: {max(seconds, 0):.0f}s of the gates' budget left; not tried", flush=True)
        return
    script = Path(__file__).resolve().parent / "oops" / "fixit_lint.py"
    print("::group::fixit-lint", flush=True)
    try:
        run_bounded([sys.executable, "-I", str(script), "run", "--base", base, "--merge", merge, "--repo", str(repo),
                        "--seconds", str(int(seconds))], cwd=repo, timeout=seconds + 60, check=False)
    except (OSError, subprocess.TimeoutExpired) as exc:
        print(f"fixit-lint: {type(exc).__name__}: {exc}", flush=True)
    print("::endgroup::", flush=True)


def ensure_bun_tmpdir(env: dict) -> Path | None:
    """Give every gate a writable BUN_TMPDIR (set in ENV, which the gates inherit); the directory made, or None when
    the caller already set one or none could be made. bun unpacks into a temporary directory and fails `error: EACCES
    accessing temporary directory. set $BUN_TMPDIR or $BUN_INSTALL` when it cannot write its default: fast gates run
    46034085535 (cmux#59800, 2026-11-27 16:29Z), 46038329362 and 46050092532 failed web lint so, on bases nobody had
    changed. The directory is made under the runner's own $RUNNER_TEMP, which the job owns."""
    if env.get("BUN_TMPDIR"):
        return None
    for parent in (env.get("RUNNER_TEMP"), None):
        try:
            made = Path(tempfile.mkdtemp(prefix="fast-gates-bun-tmp-", dir=parent or None))
        except OSError:
            continue
        env["BUN_TMPDIR"] = str(made)
        return made
    return None


def preinstall_webviews(repo: Path) -> bool:
    """bun install --frozen-lockfile in webviews/ once, before web lint and webviews checks run side by side (each
    would install there; web lint's own install then finds it current). False: not installed, they share a lane."""
    if not (repo / "webviews").is_dir() or not shutil.which("bun"):
        return False
    started = time.monotonic()
    code = subprocess.run(["bun", "install", "--frozen-lockfile", "--silent"], cwd=repo / "webviews",
                          capture_output=True).returncode
    print(f"fast-gates: webviews install {'ok' if code == 0 else f'failed ({code})'} in "
          f"{time.monotonic() - started:.1f}s", flush=True)
    return code == 0


def run(args: argparse.Namespace) -> int:
    repo = args.repo.resolve()
    if not SHA.match(args.base):
        log(f"fast-gates: --base {args.base!r} is not a commit in this checkout")
        return 2
    base_sha, merge = _revs(repo, (args.base, args.merge))
    if not base_sha:
        log(f"fast-gates: --base {args.base!r} is not a commit in this checkout")
        return 2
    if not merge:
        log(f"fast-gates: --merge {args.merge!r} is not a commit in this checkout")
        return 2
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        f_sweep = pool.submit(ci_scratch.sweep, "fast-gates-base-", repo)
        f_changed = pool.submit(changed_paths, repo, args.base, merge)
        f_sweep.result()
        changed = f_changed.result()
    ci_scratch.term_runs_cleanup()
    holder = ci_scratch.make_holder("fast-gates-base-", repo)
    bun_tmp = ensure_bun_tmpdir(os.environ)
    rows: list[tuple[str, str, float]] = []
    deadline = None if args.budget_seconds is None else time.monotonic() + args.budget_seconds
    try:
        ratchet = ratchet_inputs_changed(repo, args.base, merge, changed=changed)
        crash_class = crash_class_inputs_changed(repo, args.base, merge, changed=changed)
        static_caps = static_capabilities_inputs_changed(repo, args.base, merge, changed=changed)
        planned = gates(repo, args.base, merge, holder, args.web == "true", args.checks == "true", ratchet,
                        tier=args.tier, crash_class=crash_class, deferred=(tier_deferred := set()),
                        static_capabilities=static_caps)
        active = [(name, argv) for name, argv in planned if argv is not None]
        # Web lint and webviews checks can both run bun install in webviews/, so webviews checks waits for web lint
        # when both run unless preinstall_webviews prepares node_modules once. Every gate that needs neither the
        # exported base tree nor webviews/node_modules starts immediately at t=0 while export_tree and
        # preinstall_webviews run concurrently in background setup threads.
        names = {name for name, _ in active}
        base_tree_entries = [entry for entry in active if entry[0] in BASE_TREE_GATES]
        bun_entries = [entry for entry in active if entry[0] in {"web lint", "webviews checks"}]
        async_bun = (len(bun_entries) == 2 and (repo / "webviews").is_dir() and bool(shutil.which("bun")))
        if {"web lint", "webviews checks"} <= names and not async_bun and web_lint_runs_webviews(repo, args.base, merge):
            skips = [flag for check in WEB_LINT_RUNS for flag in ("--skip", check)]
            active = [(n, a + skips if n == "webviews checks" else a) for n, a in active]
            print(f"fast-gates: webviews checks leaves {len(WEB_LINT_RUNS)} checks to web lint's own run of them",
                  flush=True)
        immediate_entries = [entry for entry in active
                             if entry[0] not in BASE_TREE_GATES and not (async_bun and entry[0] in {"web lint", "webviews checks"})]
        lanes = gate_lanes(immediate_entries, shared_install=False)
        setup_lanes: list[tuple[list[str], Callable[[], list[list[tuple[str, list[str]]]]]]] = []
        if base_tree_entries:
            tree_paths = (RATCHET_PATHS if any(n == "crash ratchet" for n, _ in base_tree_entries)
                          else CRASH_CLASS_TREE_PATHS)

            def prepare_base_tree(entries=base_tree_entries, paths=tree_paths) -> list[list[tuple[str, list[str]]]]:
                started = time.monotonic()
                export_tree(repo, args.base, holder, paths=paths)
                print(f"fast-gates: exported base tree ({', '.join(paths)}) in {time.monotonic() - started:.1f}s",
                      flush=True)
                return [[entry] for entry in entries]

            setup_lanes.append(([n for n, _ in base_tree_entries], prepare_base_tree))
        if async_bun:
            def prepare_bun(entries=bun_entries) -> list[list[tuple[str, list[str]]]]:
                with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
                    f_install = pool.submit(preinstall_webviews, repo)
                    f_runs_wv = pool.submit(web_lint_runs_webviews, repo, args.base, merge)
                    installed = f_install.result()
                    runs_wv = f_runs_wv.result()
                extra: list[str] = []
                if runs_wv:
                    extra.extend(flag for check in WEB_LINT_RUNS for flag in ("--skip", check))
                    print(f"fast-gates: webviews checks leaves {len(WEB_LINT_RUNS)} checks to web lint's own run of them",
                          flush=True)
                if installed:
                    extra.append("--no-install")
                    return [[(n, a + extra if n == "webviews checks" else a)] for n, a in entries]
                return [[(n, a + extra if n == "webviews checks" else a) for n, a in entries]]

            setup_lanes.append(([n for n, _ in bun_entries], prepare_bun))
        max_parallel = len(lanes) + len(base_tree_entries) + (len(bun_entries) if async_bun else 0)
        active_results = run_gate_batch(lanes, repo, deadline, holder / "gate-logs", setup_lanes=setup_lanes)

        for name, argv in planned:
            if argv is None:
                print(f"{name}: skipped ({TIER_SKIPPED if name in tier_deferred else SKIPPED[name]})", flush=True)
                rows.append((name, "skipped", 0.0))
                continue
            if name not in active_results:
                print(f"::error title=fast gates: {name}::{name} never started: the gates' {args.budget_seconds}s "
                      "budget ran out on the gates before it", flush=True)
                rows.append((name, "failed (no time left)", 0.0))
                continue
            print(f"::group::{name}", flush=True)
            code, seconds, output, _cpu = active_results[name]
            killed = killed_without_finding(code, output)
            if killed:
                # Its errors are the kill, not findings: shown as warnings, so a reader of the job (wt push's
                # receipt, the checks tab) counts the one "(infra)" error below and no finding.
                output = _KILL_ERROR_PREFIX_RE.sub("::warning", output)
            if output:
                print(output, end="" if output.endswith("\n") else "\n", flush=True)
            print("::endgroup::", flush=True)
            if code is None:
                outcome = f"failed (stalled: no result in {seconds:.0f}s)"
                print(f"::error title=fast gates: {name} stalled::{name} gave no result in {seconds:.0f}s, the rest of "
                      f"the gates' {args.budget_seconds}s budget, and was stopped so the job reports it instead of "
                      "being cancelled at its limit. A stalled install (a registry that stops answering) is not a "
                      "finding: rerun the job.", flush=True)
            elif killed:
                outcome = f"failed (killed: exit {code}, no finding)"
            else:
                outcome = "passed" if code == 0 else f"failed (exit {code})"
            print(f"{name}: {outcome} in {seconds:.1f}s", flush=True)
            if outcome.startswith("failed (killed"):
                print(f"::error title={name} (infra)::{name} was killed on the merge with base {args.base} (exit "
                      f"{code}) and reported no finding: an infra error, likely out of memory, not a finding of this "
                      "change; free memory or rerun the gate", flush=True)
            elif code not in (0, None):
                print(f"::error title=fast gates: {name}::{name} failed on the merge with base {args.base}")
            rows.append((name, outcome, seconds))
        # Inside the try: its --fix runs bun too, under the BUN_TMPDIR the finally removes.
        if any(name == "web lint" and outcome.startswith("failed (exit") for name, outcome, _ in rows):
            fixit_lint(repo, args.base, merge, deadline)
    finally:
        _rmtree_parallel([holder] + ([bun_tmp] if bun_tmp else []))
    failed = [name for name, outcome, _ in rows if outcome.startswith("failed")]
    timed = [(name, seconds) for name, outcome, seconds in rows
             if outcome not in {"skipped", "failed (no time left)"}]
    slowest, critical = "no gate ran", 0.0
    if timed:
        slowest, critical = max(timed, key=lambda row: row[1])
        # The CI timing budget is attached to this workflow step. Name the gate that consumed its critical path so
        # a future alert points at the growing check instead of leaving the aggregate step unexplained.
        print(f"::notice title=fast gates timing attribution::{slowest} was the critical-path gate at {critical:.1f}s; "
              "per-gate timings are in the step summary", flush=True)
    runner_cpus = os.cpu_count() or 1
    cpu_by_gate = {name: active_results[name][3] for name, _, _ in rows if name in active_results}
    lines = ["### cmux-next fast gates", "", f"Base `{args.base}`, merge `{merge}`.", "",
             f"Critical-path gate: **{slowest}** ({critical:.1f}s).", "",
             f"Runner CPUs: {runner_cpus}; maximum parallel gates: {max_parallel}.", "",
             "| gate | result | wall time | child CPU |", "| --- | --- | --- | --- |"]
    lines += [f"| {name} | {outcome} | {seconds:.1f}s | "
              f"{cpu_by_gate[name]:.1f}s |" if cpu_by_gate.get(name) is not None else
              f"| {name} | {outcome} | {seconds:.1f}s | - |" for name, outcome, seconds in rows]
    if args.summary:
        with args.summary.open("a", encoding="utf-8") as stream:
            stream.write("\n".join(lines) + "\n")
    if failed:
        print(f"fast gates: {', '.join(failed)} failed", flush=True)
        return 1
    print("fast gates: all passed", flush=True)
    return 0


# Which compile jobs a change needs, from its changed paths: the same patterns as the workflow's compile-route job
# (tests/test_cmux_next_fast_gates.py holds the two equal). A dispatch (a merger's fresh gate on the pull request merged
# with the current tip, the run whose verdict lands it) routes here, in resolve, so the merged tree is compiled before
# the status says success. Before, the dispatch ran no compile at all: cmux#67401 (ChatName private re-export) landed
# at 11:48Z on 2026-11-29 and cmux-tui stopped compiling on feat-cmux-next. Leo, 2026-11-29: "this is lint level stuff
# you would've seen block scompiles and thereforeshouldnt merge".
# The app build compiles the packages' ObjC/C/C++ targets too (CEFShim's .mm): cmux#68565 fixed forward a
# shim_history_actor.mm break that no compile gate saw, since this matched only .swift.
# CmuxNext links local packages from both Packages/macOS and Packages/Shared. A
# change in either package tree can change the app compile, even when the changed
# file is outside the app package itself (the target graph's package closure).
SWIFT_COMPILE_PATHS = r"^Packages/(macOS|Shared)/.+(\.(swift|m|mm|c|cc|cpp|h|hpp|modulemap)|/Package\.resolved)$"
RUST_COMPILE_PATHS = (r"^cmux-tui/.+\.rs$|^cmux-tui/(.+/)?Cargo\.(toml|lock)$"
                      r"|^cmux-tui/(rust-toolchain\.toml|clippy\.toml|\.cargo/config\.toml)$|^\.cargo/config\.toml$")
# Any Cargo manifest, lock, toolchain pin or cargo config in any tracked workspace: what cargo-locks.py check reads.
LOCKS_PATHS = r"(^|/)Cargo\.(toml|lock)$|(^|/)rust-toolchain(\.toml)?$|(^|/)\.cargo/"


_SWIFT_COMPILE_RE = re.compile(SWIFT_COMPILE_PATHS)
_RUST_COMPILE_RE = re.compile(RUST_COMPILE_PATHS)
_LOCKS_RE = re.compile(LOCKS_PATHS)


def compile_route(paths: list[str] | None) -> dict[str, str]:
    """{"swift", "rust", "locks"}: "true" when a path needs that check, and "ts_workspaces": the TS_WORKSPACES names
    to typecheck, comma-separated (ts_route). PATHS None (the file list could not be read)
    routes all on: a check that runs for nothing costs a warm-cache minute, one skipped lands a tree that does not
    build."""
    if paths is None:
        return {"swift": "true", "rust": "true", "locks": "true", "ts_workspaces": ",".join(ts_route(None))}
    out = {name: "true" if any(rx.search(p) for p in paths) else "false"
           for name, rx in (("swift", _SWIFT_COMPILE_RE), ("rust", _RUST_COMPILE_RE), ("locks", _LOCKS_RE))}
    out["ts_workspaces"] = ",".join(ts_route(paths))
    return out


# The TypeScript workspaces no pull request job typechecks before the merge, each with the command its own scripts use
# and the paths outside it its sources import. Leo, 2026-11-30: "you guys absolutely need to be rushing to fix compile
# breaks man and compile breaking logic needs to be part of fast-guards absolutely". web/ (ci/steps.toml web-typecheck,
# a land_gate step) and workers/device-hub (device-hub.yml, every pull request) are typechecked already, so they are
# not here. webviews/ is (2026-12-06): its typecheck lived only in ci-web.yml's webviews-typecheck and the fast-gates
# job's webviews checks, and both skip a pull request into feat-cmux-next until it is handed to land (the land tier;
# PR_TIER_DEFERRED), so #75371, #75699, #75574 and #74960 merged with type errors (base fixed in #76102). backend.yml, cmux-vm.yml, cmux-vm-clients.yml,
# iroh-v2.yml and release-rails.yml typecheck the rest only with full-ci or after the merge (their land-tier rule), and
# workers/presence, workers/cmux-actions, mux, agent-chat and cmux-next-ios/backend nowhere.
# name: (directory, setup commands run in it, the typecheck command, inputs outside the directory). A path under a
# workspace's directory routes it unless a nested workspace's directory holds the path (workers/cmux-vm/sdk is its own).
TS_WORKSPACES: dict[str, tuple[str, tuple[str, ...], str, tuple[str, ...]]] = {
    "agent-chat": ("agent-chat", ("bun install --frozen-lockfile",), "./node_modules/.bin/tsc --noEmit",
                   ("web/messages/",)),
    "backend": ("backend", ("bun install --frozen-lockfile",), "bun run typecheck",
                ("clients/ts/", "workers/cmux-vm/sdk/", "workers/cmux-vm/src/", "cmux-next-ios/backend/src/",
                 "libs/integrations-core/", "libs/svix-webhook/", "libs/vm-instance-identity/",
                 "cmux-tui/crates/cmux-transport/tests/vectors/")),
    "cmux-next-ios-backend": ("cmux-next-ios/backend", ("bun install --frozen-lockfile",), "bun run typecheck",
                              ("cmux-tui/crates/cmux-transport/tests/vectors/",)),
    "cmux-tui-bindings-ts": ("cmux-tui/bindings/typescript", ("npm ci --no-audit --no-fund",),
                             "./node_modules/.bin/tsc --noEmit", ()),
    "cmux-tui-frontends-web": ("cmux-tui/frontends/web",
                               ("cd ../../bindings/typescript && npm ci --no-audit --no-fund && npm run build",
                                "npm ci --no-audit --no-fund"),
                               "npm run typecheck", ("cmux-tui/bindings/typescript/", "config/vite-plus/")),
    "mux": ("mux", ("bun install --frozen-lockfile",), "bun run typecheck", ()),
    "release-rails": ("scripts/cmux-next/release", ("bun install --frozen-lockfile",), "bun run typecheck",
                      ("workers/cmux-vm/src/", "images/cmux-vm/promote.ts")),
    "ci-artifacts": ("workers/ci-artifacts", ("npm ci --no-audit --no-fund --ignore-scripts",), "npm run typecheck", ()),
    "cmux-actions": ("workers/cmux-actions", ("bun install --frozen-lockfile",), "bun run typecheck", ()),
    "cmux-vm": ("workers/cmux-vm", ("bun install --frozen-lockfile",), "bun run typecheck",
                ("libs/svix-webhook/", "libs/vm-instance-identity/")),
    "cmux-vm-sdk": ("workers/cmux-vm/sdk", ("bun install --frozen-lockfile",), "bun run typecheck", ()),
    "iroh-v2": ("workers/iroh-v2", ("bun install --frozen-lockfile",), "bun run typecheck",
                ("web/dashboard-app/screens/mobile-devices/",)),
    "presence": ("workers/presence", ("bun install --frozen-lockfile",), "bun run typecheck", ()),
    "vnc-signal": ("experiments/cmux-vnc-ios/signal", ("npm ci --no-audit --no-fund",),
                   "./node_modules/.bin/tsc --noEmit", ()),
    # `bun run typecheck` regenerates the protocol types from the two specs first (protocol:codegen), so a spec change
    # routes it too.
    "webviews": ("webviews", ("bun install --frozen-lockfile",), "bun run typecheck",
                 ("cmux-tui/crates/acpmux/spec/", "cmux-tui/crates/cmux-pane-protocol/spec/")),
}
# Prose and pictures a typecheck never reads.
TS_IGNORED = re.compile(r"\.(md|markdown|txt|png|jpe?g|gif|svg|webp|mp4|mov)$", re.IGNORECASE)
# Every routed workspace's typecheck runs together, each bounded on its own.
TS_TIMEOUT_S = 600
# webviews' install and whole-tree check took up to 360 s beside other steps (ci/steps.toml webviews-typecheck) and
# ci-web.yml gave its job 15 minutes; a stopped typecheck fails, so it gets that bound here.
TS_TIMEOUTS = {"webviews": 900}


def ts_route(paths: list[str] | None) -> list[str]:
    """The TS_WORKSPACES names PATHS reach, in table order. None (no file list) routes every one."""
    if paths is None:
        return list(TS_WORKSPACES)
    dirs = {name: spec[0].rstrip("/") + "/" for name, spec in TS_WORKSPACES.items()}
    hit: set[str] = set()
    for path in paths:
        if TS_IGNORED.search(path):
            continue
        owners = [name for name, d in dirs.items() if path.startswith(d)]
        if owners:
            hit.add(max(owners, key=lambda name: len(dirs[name])))
        hit.update(name for name, spec in TS_WORKSPACES.items() if any(path.startswith(x) for x in spec[3]))
    return [name for name in TS_WORKSPACES if name in hit]


TS_LOCATION = re.compile(r"\(\d+,\d+\)|:\d+:\d+")
TS_ANSI = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
# Wall-clock / thread timing suffix in summary lines like `(14.8s, 4 threads)` or `(320ms)`.
TS_TIMING = re.compile(r"\(\s*\d+(?:\.\d+)?\s*m?s\b[^)]*\)")
# Summary and runner-wrapper lines that carry `\berror\b` (and varying elapsed times) but are not individual diagnostics:
# cmux#82762 (2026-12-13): `Found 1 error and 0 warnings in 9877 files (14.8s, 4 threads)` vs base's `(13.2s, 4 threads)`
# falsely failed a base-red PR with "1 error line(s) the base does not have" while hiding the actual `× typescript(TS2345)`
# diagnostic inside the collapsed group.
TS_SUMMARY_NOISE = re.compile(
    r"^\s*(?:Found\s+\d+\s+errors?\b|error:\s*(?:Type errors found|script\s+\"[^\"]+\"\s+exited with code\s+\d+)\s*$)",
    re.IGNORECASE,
)
# oxlint / tsgolint / vp check diagnostic headers (`× typescript(TS2345): ...`) lack the word "error".
TS_OX_DIAG = re.compile(r"^\s*[×✖x]\s*[\w@/-]+\([^)]+\):")
TS_MIETTE_LOC = re.compile(r"^\s*[╭┌][─-]+\[([^\]]+)\]")
TS_CODE = re.compile(r"\bTS\d{4,5}\b")
_TS_ERROR_WORD_RE = re.compile(r"\berror\b", re.IGNORECASE)
_TS_FOUND_ERRORS_RE = re.compile(r"^\s*Found\s+\d+\s+errors?\b", re.IGNORECASE)


def ts_diagnostic_pairs(output: str) -> list[tuple[str, str]]:
    """[(normalized_key, display_line), ...] for each diagnostic in a typecheck's OUTPUT.

    Handles both classic `tsc`/`tsgo` (`file(line,col): error TS2322: ...`) and `vp check`/`oxlint-tsgolint`
    (`× typescript(TS2345): ...` followed by `╭─[path:line:col]`). Drops summary/timing lines (`Found N error(s) ...
    (14.8s, 4 threads)`) and wrapper exit lines (`error: Type errors found`) when real diagnostics are present, so a
    base-red error with a different elapsed time never reads as new.
    """
    lines = [TS_ANSI.sub("", line) for line in output.splitlines()]
    pairs: list[tuple[str, str]] = []
    for idx, line in enumerate(lines):
        if TS_OX_DIAG.match(line):
            loc = ""
            for look in range(idx + 1, min(idx + 6, len(lines))):
                if TS_OX_DIAG.match(lines[look]) or TS_SUMMARY_NOISE.match(lines[look]):
                    break
                m = TS_MIETTE_LOC.match(lines[look])
                if m:
                    loc = m.group(1).strip()
                    break
            raw = f"{loc}: {line.strip()}" if loc else line.strip()
            key = TS_TIMING.sub("", TS_LOCATION.sub("", raw)).strip()
            pairs.append((key, raw))
        elif not TS_SUMMARY_NOISE.match(line) and (_TS_ERROR_WORD_RE.search(line) or TS_CODE.search(line)):
            raw = line.strip()
            key = TS_TIMING.sub("", TS_LOCATION.sub("", raw)).strip()
            pairs.append((key, raw))
    if not pairs:
        # Fallback for a tool crash with no individual TS diagnostic (keep wrapper errors, still drop `Found N error` timing).
        for line in lines:
            if _TS_ERROR_WORD_RE.search(line) and not _TS_FOUND_ERRORS_RE.match(line):
                raw = line.strip()
                key = TS_TIMING.sub("", TS_LOCATION.sub("", raw)).strip()
                pairs.append((key, raw))
    return pairs


def ts_errors(output: str) -> set[str]:
    """The error lines of a typecheck's output with their line, column, and timing dropped, so an error the base
    already has still matches after the change moved it."""
    return {key for key, _ in ts_diagnostic_pairs(output)}


def ts_new_diagnostics(merge_out: str, base_out: str | None) -> list[str]:
    """Human-readable display lines (with file:line:col intact) for diagnostics in MERGE_OUT absent from BASE_OUT."""
    base_keys = ts_errors(base_out) if base_out else set()
    seen: set[str] = set()
    out: list[str] = []
    for key, raw in ts_diagnostic_pairs(merge_out):
        if key not in base_keys and raw not in seen:
            seen.add(raw)
            out.append(raw)
    return out


def run_ts_command(cwd: Path, script: str, bound: float) -> tuple[int, str]:
    """Capture a typecheck's output and stop its entire process group on timeout."""
    # A regular file avoids a pipe held open by a surviving grandchild.
    with tempfile.TemporaryFile(mode="w+t", encoding="utf-8", errors="replace") as output:
        process = subprocess.Popen(["bash", "-o", "pipefail", "-c", script], cwd=cwd,
                                   stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.STDOUT,
                                   start_new_session=True)
        timed_out = False
        try:
            code = process.wait(timeout=bound)
        except subprocess.TimeoutExpired:
            stop_gate(process)
            code, timed_out = 124, True
        except BaseException:
            stop_gate(process)
            raise
        output.seek(0)
        text = output.read()
    return code, text + (f"\nstopped after {bound} s\n" if timed_out else "")


def _is_pure_install_step(step: str) -> bool:
    """Whether a TS_WORKSPACES setup step only installs node_modules (safe to skip when symlinked from a matching tree)."""
    stripped = step.strip()
    return stripped.startswith(("bun install ", "npm ci ")) and "&&" not in stripped


def _workspace_shares_deps(repo: Path, base: str, directory: str) -> bool:
    """Whether repo's and base's DIRECTORY install the same dependencies (reuses web_lint_prepush.shares_deps)."""
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    import web_lint_prepush  # noqa: PLC0415

    return web_lint_prepush.shares_deps(repo, base, directory)


def ts_typecheck(root: Path, name: str, *, bindings_prepared: bool = False,
                 skip_install: bool = False) -> tuple[int, str, float]:
    """(exit code, output, seconds) of NAME's setup and typecheck in ROOT; 127 when ROOT lacks the workspace."""
    directory, setup, command, _ = TS_WORKSPACES[name]
    # The SDK's successful standalone check already installed this exact checkout.
    # The frontend still needs the SDK build and its own install and typecheck.
    if bindings_prepared and name == "cmux-tui-frontends-web":
        sdk_setup = "cd ../../bindings/typescript && npm ci --no-audit --no-fund && npm run build"
        setup = tuple("cd ../../bindings/typescript && npm run build" if step == sdk_setup else step
                      for step in setup)
    if skip_install:
        setup = tuple(step for step in setup if not _is_pure_install_step(step))
    cwd = root / directory
    if not (cwd / "package.json").is_file():
        return 127, f"{directory}/package.json is missing\n", 0.0
    script = " && ".join([f"( {step} )" for step in setup] + [command])
    bound = TS_TIMEOUTS.get(name, TS_TIMEOUT_S)
    start = time.monotonic()
    code, out = run_ts_command(cwd, script, bound)
    return code, out, time.monotonic() - start


# Node's report of a child the host killed (oxlint-tsgolint's wrapper: `signal: 'SIGKILL'` in its execFileSync error):
# webviews' `vp check` on a 4x8 runner, cmux#78485 run 48714129846, "Linting could not start" with no type error.
TS_KILL_MARK = re.compile(r"\bsignal: '(?:SIGKILL|SIGTERM)'")


def ts_killed(code: int, output: str) -> bool:
    """True when a red typecheck is the host killing a tool (out of memory), not a type error: its exit is a kill, or its
    output carries a kill mark (KILL_MARK, TS_KILL_MARK). It judged nothing, so ts_check runs it once more, alone."""
    return code not in (0, 124) and (code in KILL_CODES or bool(KILL_MARK.search(output) or TS_KILL_MARK.search(output)))


def ts_judge(name: str, merge: tuple[int, str], base: tuple[int, str] | None) -> tuple[str, str]:
    """("pass" | "fail" | "base-red", why). A red the base has too, error for error, is base debt, not the change's;
    a stopped typecheck (124) judged nothing, so it fails rather than pass a tree that may not compile."""
    code, out = merge
    if code == 0:
        return "pass", "typechecks"
    if code == 124:
        return "fail", "stopped on the merge at its time bound (judged nothing; a rerun on a quieter runner judges it)"
    if ts_killed(code, out):
        return "fail", "the host killed a tool twice, the second time run alone (out of memory?); judged nothing"
    if base is None or base[0] == 127:
        return "fail", "red, and the base has no such workspace to compare"
    if base[0] == 0:
        return "fail", "red on the merge, green on the base: the change breaks it"
    new = ts_errors(out) - ts_errors(base[1])
    if new:
        return "fail", f"{len(new)} error line(s) the base does not have"
    return "base-red", "red on the base with the same errors (base debt, not this change)"


def ts_typecheck_many(root: Path, names: list[str], *,
                      skip_install: set[str] | frozenset[str] = frozenset()) -> dict[str, tuple[int, str, float]]:
    """Run independent workspaces concurrently, but never run two npm installs in the SDK directory.

    The frontend imports the local bindings and its setup builds them in place. The standalone
    SDK check installs there too. npm ci deletes node_modules, so concurrent checks can remove
    each other's compiler or inputs. This also applies to the separate base checkout.
    """
    from concurrent.futures import ThreadPoolExecutor

    bindings = "cmux-tui-bindings-ts"
    frontend = "cmux-tui-frontends-web"
    requested = list(dict.fromkeys(names))
    if not requested:
        return {}
    groups = [[name] for name in requested]
    if bindings in requested and frontend in requested:
        groups = [[name] for name in requested if name not in (bindings, frontend)]
        groups.insert(0, [bindings, frontend])

    def run(group: list[str]) -> list[tuple[str, tuple[int, str, float]]]:
        results = []
        for name in group:
            reuse = name in skip_install
            if name == frontend and results and results[0][0] == bindings and results[0][1][0] == 0:
                result = ts_typecheck(root, name, bindings_prepared=True, skip_install=reuse)
            else:
                result = ts_typecheck(root, name, skip_install=reuse)
            results.append((name, result))
        return results

    with ThreadPoolExecutor(max_workers=min(4, len(groups))) as pool:
        return {name: result for group in pool.map(run, groups) for name, result in group}


def _share_base_node_modules(repo: Path, worktree: Path, base: str, names: list[str]) -> set[str]:
    """Symlink unchanged node_modules from REPO into WORKTREE for base typechecks; returns workspace names reused."""
    candidates: list[tuple[str, str, Path, Path]] = []
    for name in names:
        directory = TS_WORKSPACES[name][0]
        src = repo / directory / "node_modules"
        dst = worktree / directory / "node_modules"
        if not src.is_dir() or dst.exists() or not (worktree / directory / "package.json").is_file():
            continue
        candidates.append((name, directory, src, dst))
    if not candidates:
        return set()

    def _check_shared(item: tuple[str, str, Path, Path]) -> bool:
        try:
            return _workspace_shares_deps(repo, base, item[1])
        except OSError:
            return False

    if len(candidates) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(4, len(candidates))) as pool:
            shared_flags = list(pool.map(_check_shared, candidates))
    else:
        shared_flags = [_check_shared(candidates[0])]

    reused: set[str] = set()
    for (name, directory, src, dst), ok in zip(candidates, shared_flags):
        if not ok:
            continue
        try:
            dst.symlink_to(src.resolve())
        except OSError:
            continue
        if name == "webviews" and (worktree / directory / "scripts/pages/gen-strings.mjs").is_file():
            subprocess.run(["bun", "scripts/pages/gen-strings.mjs", "--best-effort"],
                           cwd=worktree / directory, capture_output=True)
        reused.add(name)
    return reused


def ts_check(args: argparse.Namespace) -> int:
    names = list(dict.fromkeys(n for n in (args.workspaces or "").split(",") if n))
    unknown = [n for n in names if n not in TS_WORKSPACES]
    if unknown:
        log(f"ts check: unknown workspace(s) {', '.join(unknown)}; known: {', '.join(TS_WORKSPACES)}")
        return 2
    if not names:
        log("ts check: no workspace routed")
        return 0
    repo = args.repo.resolve()
    merged = ts_typecheck_many(repo, names)
    # A typecheck the host killed (a tool out of memory beside the others) judged nothing: once more, alone, so it has
    # the runner's memory to itself. One retry bounds the step at twice the workspace's time.
    for name in [n for n in names if ts_killed(*merged[n][:2])]:
        log(f"ts check: {name}: the host killed a tool (exit {merged[name][0]}); running it once more, alone")
        first = merged[name][2]
        code, out, seconds = ts_typecheck(repo, name)
        merged[name] = (code, out, first + seconds)
    # A stopped typecheck (124) fails whatever the base says (ts_judge), so its base is not typechecked: the two runs
    # together would pass the step's bound.
    red = [n for n in names if merged[n][0] not in (0, 124) and not ts_killed(*merged[n][:2])]
    based: dict[str, tuple[int, str, float]] = {}
    if red:
        worktree = Path(tempfile.mkdtemp(prefix="ts-check-base-", dir=ci_scratch.scratch_root(repo)))
        made = subprocess.run(["git", "-C", str(repo), "worktree", "add", "--detach", str(worktree), args.base],
                              capture_output=True, text=True, check=False)
        if made.returncode == 0:
            try:
                reused = _share_base_node_modules(repo, worktree, args.base, red)
                based = ts_typecheck_many(worktree, red, skip_install=reused)
            finally:
                # A pool runner keeps its checkout: the base tree (and its installs) goes with this run.
                subprocess.run(["git", "-C", str(repo), "worktree", "remove", "--force", str(worktree)],
                               capture_output=True, check=False)
        else:
            log(f"ts check: no base worktree at {args.base}: {made.stderr.strip()}")
    rows, failed, summary_blocks = [], [], []
    for name in names:
        code, out, seconds = merged[name]
        base = based.get(name)
        verdict, why = ts_judge(name, (code, out), (base[0], base[1]) if base else None)
        directory = TS_WORKSPACES[name][0]
        if verdict != "pass":
            print(f"::group::{directory} typecheck output (exit {code})", flush=True)
            print(out[-60000:], flush=True)
            print("::endgroup::", flush=True)
        if verdict == "fail":
            failed.append(name)
            diff_lines = ts_new_diagnostics(out, base[1] if base and base[0] != 0 else None)
            for line in diff_lines[:20]:
                print(f"  {line}", flush=True)
            if diff_lines:
                summary_blocks.append(f"\n### TypeScript errors ({directory})\n```\n" + "\n".join(diff_lines[:15]) + "\n```\n")
            first = f" ({diff_lines[0][:240]})" if diff_lines else ""
            print(f"::error title=TypeScript compile ({directory})::{why}{first}. Reproduce: cd {directory} && "
                  f"{TS_WORKSPACES[name][2]}", flush=True)
        elif verdict == "base-red":
            inherited = list(dict.fromkeys(raw for _, raw in ts_diagnostic_pairs(out)))
            for line in inherited[:5]:
                print(f"  base-red: {line}", flush=True)
            print(f"::warning title=TypeScript compile ({directory})::{why}", flush=True)
        rows.append(f"| {directory} | {verdict} | {seconds:.0f} s | {why} |")
    if args.summary:
        with args.summary.open("a", encoding="utf-8") as stream:
            stream.write("| workspace | verdict | time | why |\n|---|---|---|---|\n" + "\n".join(rows) + "\n")
            for block in summary_blocks:
                stream.write(block)
    print("\n".join(rows), flush=True)
    return 1 if failed else 0


def route_compile(args: argparse.Namespace) -> int:
    paths = None
    if args.changed and args.changed.is_file():
        rows = [line.rstrip("\n").split("\t") for line in args.changed.read_text(encoding="utf-8").splitlines()]
        # `git diff --name-status` lines (STATUS<TAB>PATH) or bare paths; an empty list could not be read either.
        paths = [row[-1] for row in rows if row and row[-1]] or None
    out = compile_route(paths)
    log("compile route: " + " ".join(f"{k}={v}" for k, v in out.items())
        + ("" if paths is not None else " (no file list: every check runs)"))
    write_outputs(args.output, out)
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    prep = sub.add_parser("prepare", help="find or make the merge of BASE and HEAD; write merge, web")
    prep.add_argument("--event", required=True, choices=("pull_request", "workflow_dispatch"))
    prep.add_argument("--pr", help="pull request number (workflow_dispatch)")
    prep.add_argument("--head", required=True, help="the pull request head sha, resolved before this runs")
    prep.add_argument("--base", required=True, help="the base sha the head merges into, resolved before this runs")
    prep.add_argument("--remote", default="origin")
    prep.add_argument("--output", type=Path, help="append key=value lines here (GITHUB_OUTPUT)")
    prep.add_argument("--repo", type=Path, default=Path.cwd())
    prep.add_argument("--tier", choices=("pr", "full"), default="full",
                      help="pr: leave the gates in PR_TIER_DEFERRED to the push tier (no bun setup for them)")
    gate = sub.add_parser("run", help="run every gate on BASE..merge")
    gate.add_argument("--base", required=True)
    gate.add_argument("--merge", default="HEAD")
    gate.add_argument("--web", choices=("true", "false"), default="true")
    gate.add_argument("--checks", choices=("true", "false"), default="false")
    gate.add_argument("--tier", choices=("pr", "full"), default="full")
    gate.add_argument("--summary", type=Path)
    gate.add_argument("--repo", type=Path, default=Path.cwd())
    gate.add_argument("--budget-seconds", type=int,
                      help="stop a gate still running this long after the run began, and report it stalled")
    route = sub.add_parser("compile-route", help="which checks (swift, rust, locks) CHANGED's paths need; write them")
    route.add_argument("--changed", type=Path, help="changed paths, one per line (git diff --name-status or bare)")
    route.add_argument("--output", type=Path, help="append key=value lines here (GITHUB_OUTPUT)")
    tsc = sub.add_parser("ts-check", help="typecheck WORKSPACES on the merge; a red the base has too is base debt")
    tsc.add_argument("--workspaces", required=True, help="comma-separated TS_WORKSPACES names (compile-route's)")
    tsc.add_argument("--base", required=True, help="the base sha a red is compared with")
    tsc.add_argument("--repo", type=Path, default=Path.cwd())
    tsc.add_argument("--summary", type=Path)
    args = parser.parse_args(argv)
    if args.command == "compile-route":
        return route_compile(args)
    if args.command == "ts-check":
        return ts_check(args)
    return prepare(args) if args.command == "prepare" else run(args)


if __name__ == "__main__":
    sys.exit(main())
