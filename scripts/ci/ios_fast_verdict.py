#!/usr/bin/env python3
"""The fast iOS verdict's plan: which iOS target(s) a pull request's diff changed, so pr-pipeline.yml's
`ios-fast` job builds that target and runs only its tests, on a warm owned mini, before the full matrix.

Goal ios-ci-under-5min (cmuxterm-hq goals/ios-ci-under-5min.md): an iOS pull request's CI verdict under 5 min
p90, queue included. The full matrix (the `ios` job's ios-kit and ios-phone-cells steps, cmux-next-ios-kit.yml and
ios-reliability-matrix.yml after merge) is unchanged; this check is additive and runs beside it.

A changed path maps to:

  cmux-next-ios/CmuxMobileKit/Sources/<M>/...   the kit test target <M>Tests, when the kit has one; else a build of
                                                 the kit's test bundle (build-for-testing, no test run)
  cmux-next-ios/CmuxMobileKit/Tests/<T>/...     the kit test target <T> (not the Linux-only and benchmark targets,
                                                 which the simulator run never takes)
  cmux-next-ios/{App,NotificationContent,       the app: xcodegen, then build-for-testing of the CmuxMobileApp
    NotificationService,UITests}/, project.yml   scheme for the iOS Simulator (the app and CmuxMobileAppUITests
                                                 compiled, no UI test run: the full matrix runs them)
  any other path the ios-kit step routes         a build of the kit's test bundle (Package.swift, the Rust FFI and
    (the shared packages, the FFI, the toolchain,  the cmux-tui crates it compiles, a shared package the kit links:
    the Rust crates the FFI compiles)              compile verdict, tests after)

Every routed path but a kit test file also builds the app: a kit or shared-package API change that compiles in the
kit but not in the app or its UI tests is the break that reached feat-cmux-next (cmux#55399, cmux#55664: each PR
compiled on its own branch, the merged tree did not). The Rust crates are ios-kit's inputs, derived from the FFI's
Cargo graph (scripts/ci/ios_app_package_paths.py --check), so a new shared crate routes here once it is linked.

The `cmux/ios-fast` commit status (scripts/ci/pr_router.py posts it from the route, this script's `status` from
the jobs): success at once for a head that touches nothing iOS builds, pending until this check runs on an
iOS-affecting head handed to land, then this check's own verdict, so a ruleset can require it.

A path the ios-kit step does not route (notes, verify/ evidence, agent scripts) plans nothing, as it takes no Mac in
the full matrix either.

A Rust file the ios-kit step routes (a .rs, a Cargo.toml, the Cargo.lock, under cmux-tui/ or cmux-next-ios/rust/)
plans nothing unless it can change what Swift sees: the FFI reaches Swift only through its uniffi bindings and its C
exports, so a .rs or Cargo.toml that names neither (`uniffi`, `extern "C"`, `no_mangle`) nor an Apple target
(`target_os = "ios"`/`"macos"`, `target_vendor = "apple"`) at the head or the base compiles the same Swift surface;
the Linux Rust steps compile and test it, and the full matrix after merge builds it for the phone. A build.rs, a
file it cannot read, and any other file there still build. Before: 7 of 10 sampled Mac runs (11-27 22:00-23:30Z,
693 Mac min in 1.5 h) were a Cargo.lock bump, a crate's internals or its tests.

A head whose `cmux/ios-fast` already passed on the same iOS inputs does not take a Mac again. The plan hashes the
merge commit's routed files (every path the ios-kit step routes and this check's own files, by blob) with the plan
itself, and a pass names that digest in its description (`Passed: [inputs D] ...`). Each pull_request event on an
unchanged head (a label, a body edit, a land handoff) reruns the pipeline; when one of the head's earlier statuses is
such a pass with the same digest, the plan builds nothing and the status says it reused it. A base that moved the
iOS inputs changes the digest, so the merged tree is built again. Before: in the 4 h to 2026-11-27 23:00Z, 30 of 156
ios fast verdict jobs (405 of 2154 Mac min) rebuilt a head whose verdict had already passed.

    python3 scripts/ci/ios_fast_verdict.py plan [--paths-file FILE] [--root DIR]
    python3 scripts/ci/ios_fast_verdict.py status STATE DESCRIPTION   (env REPO, SHA, TOKENS; red only when no post landed)

prints the plan as JSON and, under GitHub Actions, writes `run`, `plan` and `summary` to $GITHUB_OUTPUT. With no
--paths-file it diffs HEAD^1..HEAD (the merge commit); no merge commit plans nothing, since the full matrix runs.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import hashlib
import json
import os
import re
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))
import ci_steps  # noqa: E402
import gh_http  # noqa: E402
from ci_process_tree import run_bounded  # noqa: E402

KIT = "cmux-next-ios/CmuxMobileKit/"
APP_PATHS = (
    "cmux-next-ios/App/",
    "cmux-next-ios/NotificationContent/",
    "cmux-next-ios/NotificationService/",
    "cmux-next-ios/UITests/",
    "cmux-next-ios/project.yml",
)
# Never run by the simulator: the Instant list bench (ios-kit skips it too) and the Linux FFI shim's tests.
SKIPPED_TESTS = frozenset({"CmuxMobileInstantPerfTests", "CmuxMobileLinkFFILinuxTests"})
# This check's own files: a change to them builds the kit, so the check runs on its own pull request.
SELF = ("scripts/ci/ios_fast_verdict.py", "scripts/ci/ios_fast_verdict.sh")
# Past this many test targets the run is most of the kit: build the bundle and leave the tests to the full matrix.
MAX_TEST_TARGETS = 6
MAX_WHY = 20
# The commit status a ruleset can require (pr-router.yml posts the route's state, pr-pipeline.yml the verdict).
STATUS_CONTEXT = "cmux/ios-fast"


# Data only kit tests read (ConnectivityMatrixTests, TickHarnessCellsTests): their test target, no build of the app.
TEST_DATA = {"cmux-next-ios/reliability-matrix/": "CmuxMobileLiveTests"}
# The Rust trees the FFI compiles. A file there reaches Swift only through what RUST_SWIFT_MARK names.
RUST_ROOTS = ("cmux-tui/", "cmux-next-ios/rust/")
RUST_SWIFT_MARK = re.compile(r'uniffi|extern\s+"C"|no_mangle|target_os\s*=\s*"(?:ios|macos)"|target_vendor\s*=\s*"apple"')
# The same pattern for `git grep -E` (POSIX ERE: no \s, no non-capturing group).
RUST_SWIFT_MARK_ERE = 'uniffi|extern[[:space:]]+"C"|no_mangle|target_os[[:space:]]*=[[:space:]]*"(ios|macos)"|target_vendor[[:space:]]*=[[:space:]]*"apple"'


def rust_inner(path: str) -> bool:
    """Whether PATH is Rust the Swift surface can only see through RUST_SWIFT_MARK: a .rs (not a build.rs), a
    Cargo.toml or a Cargo.lock under RUST_ROOTS."""
    if not path.startswith(RUST_ROOTS):
        return False
    name = path.rsplit("/", 1)[-1]
    return name in ("Cargo.toml", "Cargo.lock") or (path.endswith(".rs") and name != "build.rs")


def swift_facing(path: str, root: Path, base_marked: set[str] | frozenset[str] = frozenset(),
                 prefetched: dict[str, str | None] | None = None) -> bool:
    """Whether rust_inner PATH can change the Swift surface: it names RUST_SWIFT_MARK at the head (ROOT) or the base
    (BASE_MARKED, the paths whose base text does), or the head file is unreadable. A Cargo.lock never does: a uniffi
    or target change comes with a Cargo.toml or a .rs that names it.

    The head text is the working tree's, else the commit's (head_blob): both CI callers run in a sparse checkout that
    leaves cmux-tui/ out (pr-router.yml's route job, pr-pipeline.yml's ios-fast-runner), so a disk read failed for
    every Rust path and each one took the Mac. 2026-11-28 01:58-07:35Z: cmux#61886, a cloud server change whose only
    routed files were generated cmux-cloud-wire .rs with no FFI mark, ran the ios fast verdict on 5 heads."""
    if path.rsplit("/", 1)[-1] == "Cargo.lock":
        return False
    if path in base_marked:
        return True
    try:
        text = (root / path).read_text(encoding="utf-8", errors="replace")
    except OSError:
        if prefetched is not None and path in prefetched:
            text = prefetched[path]
        else:
            text = head_blob(path, root)
        if text is None:
            return True
    return bool(RUST_SWIFT_MARK.search(text))


# A blob:none checkout (a fork's pull request) fetches the blob from GitHub on this read.
HEAD_BLOB_S = 60.0


def head_blob(path: str, root: Path, rev: str = "HEAD") -> str | None:
    """PATH's text at REV in the git repository at ROOT (a path a sparse checkout left off disk); None when ROOT is no
    repository, REV has no such file (a deletion) or the read fails."""
    try:
        out = run_bounded(["git", "-C", str(root), "cat-file", "blob", f"{rev}:{path}"],
                             capture_output=True, timeout=HEAD_BLOB_S)
    except (OSError, subprocess.TimeoutExpired):
        return None
    if out.returncode != 0:
        return None
    return out.stdout.decode("utf-8", errors="replace")


_ORIG_HEAD_BLOB = head_blob


def head_blobs(paths: list[str], root: Path, rev: str = "HEAD") -> dict[str, str | None]:
    """Read multiple PATHS at REV in one `git cat-file --batch` invocation (one promisor fetch on blob:none clones)."""
    unique = list(dict.fromkeys(paths))
    if not unique:
        return {}
    if head_blob is not _ORIG_HEAD_BLOB or len(unique) == 1:
        return {p: head_blob(p, root, rev) for p in unique}
    payload = "".join(f"{rev}:{p}\n" for p in unique).encode("utf-8")
    try:
        out = run_bounded(["git", "-C", str(root), "cat-file", "--batch"],
                          input=payload, capture_output=True, timeout=HEAD_BLOB_S)
    except (OSError, subprocess.TimeoutExpired):
        return {p: None for p in unique}
    if out.returncode != 0:
        return {p: None for p in unique}
    data = out.stdout
    pos = 0
    found: dict[str, str | None] = {}
    for p in unique:
        nl = data.find(b"\n", pos)
        if nl < 0:
            return {k: None for k in unique}
        header = data[pos:nl]
        pos = nl + 1
        parts = header.split()
        if len(parts) == 3:
            try:
                size = int(parts[2])
            except ValueError:
                return {k: None for k in unique}
            if pos + size > len(data):
                return {k: None for k in unique}
            found[p] = data[pos:pos + size].decode("utf-8", errors="replace") if parts[1] == b"blob" else None
            pos += size + 1
        else:
            found[p] = None
    return found


def _prefetch_missing_rust_blobs(paths: list[str], root: Path, step: ci_steps.Step,
                                 base_marked: set[str] | frozenset[str] = frozenset()) -> dict[str, str | None]:
    missing = [
        p for p in paths
        if p not in SELF and p not in base_marked and routes_ios(step, p)
        and rust_inner(p) and p.rsplit("/", 1)[-1] != "Cargo.lock"
        and not (root / p).exists()
    ]
    return head_blobs(missing, root) if len(missing) > 1 else {}


def base_marked_paths(paths: list[str], base: str = "HEAD^1") -> set[str]:
    """The rust_inner PATHS whose BASE text names RUST_SWIFT_MARK (one `git grep`): a removed uniffi export changes
    the bindings though the head no longer names it. Unreadable is every one of them."""
    rust = [p for p in paths if rust_inner(p) and not p.endswith("Cargo.lock")]
    if not rust:
        return set()
    try:
        out = subprocess.run(["git", "grep", "-l", "-z", "-E", RUST_SWIFT_MARK_ERE, base, "--", *rust],
                             capture_output=True, text=True)
    except OSError:
        return set(rust)
    if out.returncode not in (0, 1):
        return set(rust)
    prefix = base + ":"
    return {p[len(prefix):] if p.startswith(prefix) else p for p in out.stdout.split("\0") if p}


def kit_step(table: ci_steps.Table | None = None) -> ci_steps.Step:
    return (table or ci_steps.load()).steps["ios-kit"]


def routes_ios(step: ci_steps.Step, path: str) -> bool:
    """Whether the ios-kit step's inputs take PATH (its globs and ignores, not the pipeline's own files)."""
    if not any(ci_steps.glob_pattern(g).match(path) for g in step.inputs):
        return False
    for glob in reversed(step.ignore):
        if ci_steps.glob_pattern(glob.lstrip("!")).match(path):
            return glob.startswith("!")
    return True


def affects(paths: list[str], step: ci_steps.Step | None = None, root: Path = ROOT) -> bool:
    """Whether any of PATHS is one this check builds (the router's instant-success test; plan()'s `run` without the
    kit's test-target listing, which the router's sparse checkout does not have). A Rust file it cannot read affects."""
    step = step or kit_step()
    # Check non-Rust triggers first to avoid any git cat-file call when a Swift/app/SELF path already matches.
    rust_candidates: list[str] = []
    for path in paths:
        if path in SELF:
            return True
        if not routes_ios(step, path):
            continue
        if not rust_inner(path):
            return True
        rust_candidates.append(path)
    if not rust_candidates:
        return False
    prefetched = _prefetch_missing_rust_blobs(rust_candidates, root, step)
    return any(swift_facing(path, root, prefetched=prefetched) for path in rust_candidates)


def test_targets(root: Path) -> set[str]:
    tests = root / KIT / "Tests"
    return {p.name for p in tests.iterdir() if p.is_dir()} if tests.is_dir() else set()


def plan(paths: list[str], root: Path = ROOT, step: ci_steps.Step | None = None,
         base_marked: set[str] | frozenset[str] = frozenset()) -> dict:
    step = step or kit_step()
    have = test_targets(root)
    prefetched = _prefetch_missing_rust_blobs(paths, root, step, base_marked)
    tests: set[str] = set()
    build = False
    app = False
    proof = False
    why: list[str] = []
    for path in paths:
        if path in SELF:
            build = True
            why.append(f"{path}: this check's own file, kit build")
            continue
        if not routes_ios(step, path):
            continue
        if rust_inner(path) and not swift_facing(path, root, base_marked, prefetched=prefetched):
            continue
        data = next((t for prefix, t in TEST_DATA.items() if path.startswith(prefix)), None)
        if data and data in have:
            proof = True
            tests.add(data)
            why.append(f"{path}: {data} reads it")
            continue
        if path.startswith(APP_PATHS):
            proof = True
            app = True
            why.append(f"{path}: app build")
            continue
        parts = path[len(KIT):].split("/") if path.startswith(KIT) else []
        if len(parts) >= 3 and parts[0] == "Tests":
            # Kit test-only changes execute directly in `ios-fast` (unless skipped or overflowing MAX_TEST_TARGETS
            # below): no app source changed, so waiting for a separate `ios-flows` simulator UI proof is redundant.
            if parts[1] in SKIPPED_TESTS:
                proof = True
                continue
            tests.add(parts[1])
            why.append(f"{path}: {parts[1]}")
            continue
        # The app and its UI tests link the kit and the shared packages: their compile is the merged-tree break.
        proof = True
        app = True
        if len(parts) >= 3 and parts[0] == "Sources":
            target = parts[1] + "Tests"
            if target in have and target not in SKIPPED_TESTS:
                tests.add(target)
                why.append(f"{path}: {target}")
            else:
                build = True
                why.append(f"{path}: {parts[1]} has no simulator test target, kit build")
            continue
        build = True
        why.append(f"{path}: kit build")
    if len(tests) > MAX_TEST_TARGETS:
        why.append(f"{len(tests)} test targets: kit build only, the full matrix runs the tests")
        tests = set()
        build = True
        proof = True
    return {
        "run": bool(tests or build or app),
        "tests": sorted(tests),
        # A test run builds the kit's bundle anyway; `build` alone is a build-for-testing with no test run.
        "build": build and not tests,
        "app": app,
        # Whether the gate needs an ios-flows proof: some path besides this check's own files changed. A head that
        # changes only SELF builds the kit to test this check, and no flow reads it, so `cmux ios verify` selects
        # nothing: requiring one held cmux#62950 pending with no way out. A head whose paths route here but
        # select no flow gets a no-flows pass from `cmux ios verify` (ios_verify.no_flows_run, cmux#58097).
        "proof": proof,
        # The first reasons only: the plan rides one $GITHUB_OUTPUT line.
        "why": why[:MAX_WHY] + ([f"... {len(why) - MAX_WHY} more"] if len(why) > MAX_WHY else []),
    }


# The tag a pass carries in its description, and the reuse's own description.
INPUTS_TAG = "[inputs {}]"
# The reuse read is optional (a failed read builds as before), so it never waits out a rate limit: the plan job's
# timeout is 5 minutes, and gh_http's default rate wait (up to 1200 s) let a 403 cancel the job, not build.
REUSE_READ_S = 30.0
REUSED = "Reused the pass at this head " + INPUTS_TAG


_GLOB_CHARS = frozenset("*?[{")


def _ls_tree_prefixes(patterns) -> list[str] | None:
    """Concrete pathspec prefixes covering every pattern, or None if any pattern starts with a wildcard."""
    raw: list[str] = []
    for pattern in patterns:
        if not pattern or pattern.startswith((":", "!")):
            return None
        parts = []
        for comp in pattern.split("/"):
            if not comp or any(c in _GLOB_CHARS for c in comp):
                break
            parts.append(comp)
        if not parts:
            return None
        raw.append("/".join(parts))
    prefixes: list[str] = []
    for p in sorted(set(raw)):
        if any(p == prev or p.startswith(prev + "/") for prev in prefixes):
            continue
        prefixes.append(p)
    return prefixes


def inputs_digest(result: dict, step: ci_steps.Step | None = None, rev: str = "HEAD") -> str | None:
    """The iOS inputs of REV (the merge commit) and the plan, as 12 hex: every path the ios-kit step routes and this
    check's own files, with mode and blob (`git ls-tree`, no blobs read). None when the tree cannot be listed."""
    step = step or kit_step()
    prefixes = _ls_tree_prefixes((*step.inputs, *SELF))
    argv = ["git", "ls-tree", "-r", "-z", "--full-tree", rev]
    if prefixes:
        argv.extend(["--", *prefixes])
    try:
        out = subprocess.run(argv, check=True, capture_output=True, text=True).stdout
    except (OSError, subprocess.CalledProcessError):
        return None
    inputs = [ci_steps.glob_pattern(g) for g in step.inputs]
    ignores = [(ci_steps.glob_pattern(g.lstrip("!")), g.startswith("!")) for g in reversed(step.ignore)]

    def routed(path: str) -> bool:  # routes_ios with the globs compiled once (77k paths)
        if not any(g.match(path) for g in inputs):
            return False
        return next((keep for g, keep in ignores if g.match(path)), True)

    digest = hashlib.sha256(json.dumps([result["tests"], result["build"], result["app"]]).encode())
    for entry in out.split("\0"):
        meta, _, path = entry.partition("\t")
        if path and (path in SELF or routed(path)):
            digest.update(f"{meta}\t{path}\0".encode())
    return digest.hexdigest()[:12]


def _fetch_statuses(repo: str, sha: str, token: str) -> list:
    req = urllib.request.Request(f"https://api.github.com/repos/{repo}/commits/{sha}/statuses?per_page=100",
                                 headers={"Accept": "application/vnd.github+json", "Authorization": f"Bearer {token}",
                                          "X-GitHub-Api-Version": "2022-11-28"})
    try:
        status, body, _ = gh_http.request(req, 20, budget_s=REUSE_READ_S, rate_budget_s=REUSE_READ_S)
        return json.loads(body) if status == 200 else []
    except Exception as e:  # noqa: BLE001 - no reuse; the Mac builds as before
        print(f"{STATUS_CONTEXT}: earlier statuses not read ({type(e).__name__}: {e}); building", file=sys.stderr)
        return []


def _has_passed_digest(rows: list, digest: str) -> bool:
    tag = INPUTS_TAG.format(digest)
    return any(r.get("context") == STATUS_CONTEXT and r.get("state") == "success"
               and str(r.get("description") or "").startswith("Passed: " + tag) for r in rows if isinstance(r, dict))


def passed_at(repo: str, sha: str, digest: str, token: str) -> bool:
    """Whether a `cmux/ios-fast` pass at SHA (the PR head) names DIGEST. Any read failure is no."""
    return _has_passed_digest(_fetch_statuses(repo, sha, token), digest)


_ORIG_PASSED_AT = passed_at


def head_sha(rev: str = "HEAD") -> str:
    """The PR head: the merge commit's second parent."""
    try:
        return subprocess.run(["git", "rev-parse", "-q", "--verify", rev + "^2"], check=True, capture_output=True,
                              text=True).stdout.strip()
    except (OSError, subprocess.CalledProcessError):
        return ""


def reuse(result: dict, env: dict | None = None) -> dict:
    """RESULT with its digest; with run false and `reused` set when the head already passed on these inputs."""
    env = os.environ if env is None else env
    if not result["run"]:
        return result
    repo, token = env.get("REPO", ""), env.get("GH_TOKEN", "")
    prefetched_rows: list | None = None
    if repo and token:
        if passed_at is _ORIG_PASSED_AT:
            def _sha_and_statuses() -> tuple[str, list]:
                resolved = head_sha()
                return (resolved, _fetch_statuses(repo, resolved, token)) if resolved else ("", [])

            with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
                f_digest = pool.submit(inputs_digest, result)
                f_remote = pool.submit(_sha_and_statuses)
                digest = f_digest.result()
                sha, prefetched_rows = f_remote.result()
        else:
            with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
                f_digest = pool.submit(inputs_digest, result)
                f_sha = pool.submit(head_sha)
                digest, sha = f_digest.result(), f_sha.result()
    else:
        digest, sha = inputs_digest(result), ""
    if not digest:
        return result
    result = {**result, "inputs": digest}
    if repo and token and sha:
        hit = (_has_passed_digest(prefetched_rows, digest) if prefetched_rows is not None
               else passed_at(repo, sha, digest, token))
        if hit:
            result.update(run=False, proof=False, reused=True,
                          why=[f"{sha[:12]} passed on the same iOS inputs ({digest}): no Mac"] + result["why"])
    return result


def summary(p: dict) -> str:
    if p.get("reused"):
        return REUSED.format(p["inputs"])
    if not p["run"]:
        return "no iOS target changed"
    parts = []
    if p["tests"]:
        parts.append("tests " + ", ".join(p["tests"]))
    if p["build"]:
        parts.append("kit build")
    if p["app"]:
        parts.append("app build")
    tag = INPUTS_TAG.format(p["inputs"]) + " " if p.get("inputs") else ""
    return tag + "; ".join(parts)


LIMIT_WAIT_S = 3900.0  # no job bound: wait out at most one hourly budget window (and a margin)
DEADLINE_MARGIN_S = 45.0  # the post itself, and the step's exit, after the last wait


def _quiet(line: str) -> None:
    # gh_http names a deadline-cut wait as an ::error; here the round that follows decides, so it is plain log.
    print(line.replace("::error title=GitHub rate limit::", ""), file=sys.stderr)


def post_status(state: str, description: str, repo: str, sha: str, tokens: list[str], target_url: str = "",
                rounds: int = 3, pause: float = 10.0, clock=time.monotonic, now=time.time) -> bool:
    """POST the STATUS_CONTEXT commit status: each token once a round. A round where every token was refused for
    its rate limit waits for the soonest reset any of them names, as long as the job's bound (gh_http.deadline_left)
    leaves room, and does not count against ROUNDS; a token answering 401 is dropped; any other refusal (a 5xx, a
    network error) is ROUNDS rounds.

    Before, each token waited out its own limit inside a 240 s bound, the pool tokens answered 401, and a reset
    5-25 min out turned the job red ("Post the verdict :: gh_http: POST ... rate-limited until HH:MMZ": 8 of the
    false reds in the 24 h to 2026-11-30 11Z, jobs 141764218409, 141701361944, 141697724686) though its rerun
    posted. GitHub refuses a description over 140 characters."""
    body = json.dumps({"state": state, "context": STATUS_CONTEXT, "description": description[:140],
                       **({"target_url": target_url} if target_url else {})}).encode()
    start, failed, waited = clock(), 0, 0.0
    tokens = list(tokens)
    while failed < rounds and tokens:
        limits: list[float] = []
        for token in list(tokens):
            req = urllib.request.Request(f"https://api.github.com/repos/{repo}/statuses/{sha}", data=body, method="POST",
                                         headers={"Accept": "application/vnd.github+json",
                                                  "Authorization": f"Bearer {token}",
                                                  "X-GitHub-Api-Version": "2022-11-28"})
            try:
                status, answer, headers = gh_http.request(req, 20, log=_quiet)
            except Exception as e:  # noqa: BLE001 - the next token, then the next round
                print(f"{STATUS_CONTEXT}: post refused ({type(e).__name__}: {e})", file=sys.stderr)
                continue
            if status == 201:
                return True
            if status == 401:
                # Bad credentials (an unset or expired pool secret) cannot change: drop it, so a round where the
                # live tokens are all rate-limited waits for their reset.
                tokens.remove(token)
            wait = gh_http.refusal_wait(status, headers, answer, 0, now()) if status in (403, 429) else None
            if wait is not None:
                limits.append(gh_http.named_wait(headers, now()) or wait)
            print(f"{STATUS_CONTEXT}: post refused (HTTP {status}"
                  + (f", rate-limited until {gh_http.limited_until(headers, now()) or 'unnamed'}" if wait is not None else "")
                  + f": {answer[:200]!r})", file=sys.stderr)
        if limits and len(limits) == len(tokens):
            left = gh_http.deadline_left(clock, now)
            budget = LIMIT_WAIT_S if left is None else left - DEADLINE_MARGIN_S
            wait = min(limits) + 2
            # The waits asked count too: a stubbed sleep that does not move the clock still ends at the bound.
            if wait > budget or max(clock() - start, waited) + wait > LIMIT_WAIT_S:
                print(f"{STATUS_CONTEXT}: every token is rate-limited for {wait:.0f} s more; the job's bound leaves "
                      f"{max(0.0, budget):.0f} s", file=sys.stderr)
                return False
            print(f"{STATUS_CONTEXT}: every token is rate-limited; posting again in {wait:.0f} s", file=sys.stderr)
            time.sleep(wait)
            waited += wait
            continue
        failed += 1
        if failed < rounds:
            time.sleep(pause * failed)
    return False


def diff_paths() -> list[str] | None:
    try:
        subprocess.run(["git", "rev-parse", "-q", "--verify", "HEAD^2"], check=True, capture_output=True)
        out = subprocess.run(["git", "diff", "--name-only", "--no-renames", "-z", "HEAD^1", "HEAD"],
                             check=True, capture_output=True, text=True).stdout
    except (OSError, subprocess.CalledProcessError):
        return None
    return [p for p in out.split("\0") if p]


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("plan")
    p.add_argument("--paths-file")
    p.add_argument("--root", default=str(ROOT))
    st = sub.add_parser("status")
    st.add_argument("state", choices=("pending", "success", "failure", "error"))
    st.add_argument("description")
    args = parser.parse_args(argv)
    if args.cmd == "status":
        repo, sha = os.environ.get("REPO", ""), os.environ.get("SHA", "")
        tokens = [t for t in os.environ.get("TOKENS", "").split() if t]
        if not (repo and sha and tokens):
            print(f"::warning::{STATUS_CONTEXT} not posted: REPO, SHA and TOKENS are needed")
            return 0
        if not post_status(args.state, args.description, repo, sha, tokens, os.environ.get("RUN_URL", "")):
            # Red, not a warning: a green job whose post was refused (a spent hourly budget on every token) left
            # no cmux/ios-fast at the head, and a passed job cannot be rerun, so its land waited for a new head
            # (cmux#64513: a passed verdict lost at 11:39Z, then an empty push that started no router run).
            # A failed job is rerun with `gh run rerun RUN --failed` once the budget refills. A rate limit alone no
            # longer lands here: post_status waits for the reset inside the job's 65 min bound.
            run = os.environ.get("GITHUB_RUN_ID", "RUN")
            print(f"::error::{STATUS_CONTEXT} ({args.state}) was not posted at {sha}: its land waits on the last "
                  f"state posted there (rerun once the rate limit lifts: gh run rerun {run} --failed)")
            return 1
        return 0
    paths = ci_steps.read_paths(args.paths_file) if args.paths_file else diff_paths()
    if paths is None:
        result = {"run": False, "tests": [], "build": False, "app": False, "proof": False,
                  "why": ["no merge commit to diff: the full matrix runs"]}
    else:
        result = plan(paths, Path(args.root), base_marked=base_marked_paths(paths) if not args.paths_file else set())
        if not args.paths_file:
            result = reuse(result)
    print(json.dumps(result, indent=2))
    out = os.environ.get("GITHUB_OUTPUT")
    if out:
        with open(out, "a", encoding="utf-8") as f:
            # unknown (no merge commit to diff): the job skips, and cmux/ios-fast reads no verdict (error), not success.
            f.write(f"run={'unknown' if paths is None else 'true' if result['run'] else 'false'}\n")
            f.write(f"proof={'true' if result['proof'] else 'false'}\n")
            f.write(f"plan={json.dumps(result, separators=(',', ':'))}\n")
            f.write(f"summary={summary(result)}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
