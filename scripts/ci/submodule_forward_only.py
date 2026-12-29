#!/usr/bin/env python3
"""Reject submodule gitlinks that move backwards from the merge base."""
from __future__ import annotations

import argparse
import concurrent.futures
import configparser
import os
import re
import subprocess
import sys
import time
from pathlib import Path
import urllib.request
from urllib.error import HTTPError, URLError
from urllib.request import Request

_STDLIB_URLOPEN = urllib.request.urlopen
urlopen = _STDLIB_URLOPEN
_HTTP_POOL = None


def _http_pool():
    global _HTTP_POOL
    if _HTTP_POOL is None:
        try:
            ci_dir = os.path.dirname(os.path.abspath(__file__))
            if ci_dir not in sys.path:
                sys.path.insert(0, ci_dir)
            import deadline_http  # noqa: PLC0415
            _HTTP_POOL = deadline_http.ConnectionPool(max_per_host=4)
        except ImportError:
            return None
    return _HTTP_POOL

# Run as a script, this directory is already first on sys.path; under `python3 -I` or imported, it is not.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from ci_process_tree import run_bounded  # noqa: E402
import git_fetch_retry  # noqa: E402

MARKER_PREFIX = "submodule-forward-only: allow "
FETCH_TIMEOUT_SECONDS = 15
INIT_TIMEOUT_SECONDS = 60
# A clone that timed out runs once more with this limit: a busy runner makes the guard slower, never red.
RETRY_INIT_TIMEOUT_SECONDS = 180
DEEPEN_CHUNK = 256
MAX_DEEPEN_ROUNDS = 8


def run(*args: str, cwd: str | None = None, timeout: float = FETCH_TIMEOUT_SECONDS) -> subprocess.CompletedProcess[str]:
    """ARGS' result; exit 124 past TIMEOUT, once the command and everything it started (a clone under
    `git submodule update`, its transport) are stopped and reaped (cmux#41752 review F1)."""
    try:
        return run_bounded(list(args), cwd=cwd, text=True, capture_output=True, timeout=timeout)
    except subprocess.TimeoutExpired as exc:
        def text(value: str | bytes | None, fallback: str) -> str:
            if isinstance(value, bytes):
                return value.decode(errors="replace")
            return value or fallback

        return subprocess.CompletedProcess(
            args, 124, stdout=text(exc.stdout, ""), stderr=text(exc.stderr, "command timed out"),
        )


def clear_stale_shallow_lock(path: str) -> None:
    """Remove a shallow.lock left by a timed-out fetch when no fetch remains."""
    git_dir = run("git", "-C", path, "rev-parse", "--git-dir", timeout=5)
    if git_dir.returncode:
        return
    lock = Path(git_dir.stdout.strip())
    if not lock.is_absolute():
        lock = Path(path) / lock
    lock /= "shallow.lock"
    if not lock.exists():
        return
    active = run("pgrep", "-af", f"git.*{re.escape(path)}.*fetch", timeout=2)
    if active.returncode == 0:
        return
    try:
        lock.unlink()
        print(f"submodule-forward-only: removed stale {lock}", file=sys.stderr)
    except FileNotFoundError:
        pass


def gitlink(ref: str, path: str) -> str | None:
    result = run("git", "rev-parse", f"{ref}:{path}")
    if result.returncode:
        ref_exists = run("git", "rev-parse", f"{ref}^{{commit}}")
        if ref_exists.returncode:
            raise RuntimeError(result.stderr.strip() or f"gitlink {ref}:{path} is unavailable")
        return None
    return result.stdout.strip()


_ORIG_GITLINK = gitlink


def gitlinks(ref: str, paths: list[str]) -> dict[str, str | None]:
    """Resolve all submodule gitlink SHAs at REF in a single `git ls-tree` call."""
    if not paths:
        return {}
    if gitlink is not _ORIG_GITLINK:
        return {p: gitlink(ref, p) for p in paths}
    result = run("git", "ls-tree", "-z", ref, "--", *paths)
    if result.returncode:
        ref_exists = run("git", "rev-parse", f"{ref}^{{commit}}")
        if ref_exists.returncode:
            raise RuntimeError(result.stderr.strip() or f"gitlink {ref} is unavailable")
        return {p: None for p in paths}
    found: dict[str, str | None] = {p: None for p in paths}
    for entry in result.stdout.split("\0"):
        if not entry or "\t" not in entry:
            continue
        meta, path = entry.split("\t", 1)
        parts = meta.split()
        if len(parts) == 3 and path in found:
            found[path] = parts[2]
    return found


def submodule_paths() -> list[tuple[str, str]]:
    parser = configparser.ConfigParser()
    parser.read(".gitmodules")
    return [(parser[section]["path"], parser[section]["url"])
            for section in parser.sections() if parser.has_option(section, "path")]


def initialize_changed_submodule(path: str) -> bool:
    """Materialize one changed gitlink for the local ancestry check.

    CI intentionally checks out the parent repository without submodules. A
    changed gitlink is the only case that needs a local repository, and a
    shallow recursive update keeps this fallback bounded. The caller treats
    an update failure as a guard failure instead of silently falling back to a
    less authoritative result.

    Only a gitlink the change moves gets here, so the change touched what is
    cloned: a clone that times out is retried once with a longer limit, then
    fails, saying it timed out (cmux#41742's class: a busy runner makes a check
    slower; it fails only on what the change touched).
    """
    limits = (INIT_TIMEOUT_SECONDS, RETRY_INIT_TIMEOUT_SECONDS)
    repo = Path(".")
    for limit in limits:
        started = time.time()
        modules_before = git_fetch_retry.module_dirs(repo)
        result = run(
            "git", "submodule", "update", "--init", "--depth", "1", "--recursive", "--", path,
            timeout=limit,
        )
        if result.returncode == 0:
            return True
        if result.returncode != 124:
            break
        print(f"submodule-forward-only: {path}: git submodule update timed out after {limit:g} s", file=sys.stderr)
        # What the stopped clone half made would fail the retry at once ("Unable to find current revision in
        # submodule path"): its new git dir and checkout, partial packs and locks go first.
        log = lambda line: print(line, file=sys.stderr)  # noqa: E731
        git_fetch_retry.clean_partial(repo, started - 1, log)
        git_fetch_retry.clean_new_modules(repo, modules_before, log)
        git_fetch_retry.drop_dangling_submodules(repo, log, only=[path])
    if result.returncode == 124:
        print(f"FAIL {path}: could not initialize changed submodule: git submodule update timed out after "
              f"{limits[0]:g} s and again after {limits[1]:g} s. This change moves the gitlink, so the guard "
              "cannot pass it unchecked; rerun the job.", file=sys.stderr)
        return False
    detail = result.stderr.strip() or result.stdout.strip() or "git submodule update failed"
    print(f"FAIL {path}: could not initialize changed submodule: {detail}", file=sys.stderr)
    return False


def merge_base(base: str, head: str) -> str:
    result = run("git", "merge-base", base, head)
    if result.returncode or not result.stdout.strip():
        raise RuntimeError(
            f"cannot compute merge base of {base} and {head}: "
            f"{result.stderr.strip() or 'git merge-base returned no result'}"
        )
    return result.stdout.strip()


def local_relation(path: str, base: str, new: str, *, fetch_remote: bool = True) -> str | None:
    if fetch_remote:
        fetch = run("git", "-C", path, "fetch", "origin", base, new)
        # Fetch failure is expected in partial or shallow clones. Try the checks
        # anyway because the objects may already be present locally.
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        f_fwd = pool.submit(run, "git", "-C", path, "merge-base", "--is-ancestor", base, new)
        f_bwd = pool.submit(run, "git", "-C", path, "merge-base", "--is-ancestor", new, base)
        forward, backward = f_fwd.result(), f_bwd.result()
    if forward.returncode == 0:
        return "forward"
    if backward.returncode == 0:
        return "backward"
    # A shallow clone lacks the shared history, so two present commits look
    # unrelated. Let the GitHub compare decide instead of reporting divergence.
    shallow = run("git", "-C", path, "rev-parse", "--is-shallow-repository")
    if shallow.stdout.strip() == "true":
        return None
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        f_base = pool.submit(run, "git", "-C", path, "cat-file", "-e", f"{base}^{{commit}}")
        f_new = pool.submit(run, "git", "-C", path, "cat-file", "-e", f"{new}^{{commit}}")
        base_exists, new_exists = f_base.result(), f_new.result()
    if base_exists.returncode == 0 and new_exists.returncode == 0:
        # A shallow clone cuts the history between the two commits, so a
        # failed ancestry check there proves nothing; let GitHub decide.
        shallow = run("git", "-C", path, "rev-parse", "--is-shallow-repository")
        if shallow.stdout.strip() == "true":
            return None
        return "diverged"
    return None


def deepened_relation(path: str, base: str, new: str) -> str | None:
    """Fetches the history a shallow clone lacks, then decides locally.

    The last resort after the GitHub compare, which fails whenever the
    repository's shared Actions token is out of API quota. Without it, a
    forward bump whose old pin sits deeper than the clone reads as
    undecidable. Ancestry needs only commits, so blobs are skipped.
    """
    shallow = run("git", "-C", path, "rev-parse", "--is-shallow-repository")
    if shallow.returncode != 0 or shallow.stdout.strip() != "true":
        return None
    for round_number in range(1, MAX_DEEPEN_ROUNDS + 1):
        clear_stale_shallow_lock(path)
        fetched = run(
            "git", "-C", path, "fetch", "--quiet", "--filter=blob:none",
            f"--deepen={DEEPEN_CHUNK}", "origin", base, new,
        )
        if fetched.returncode:
            detail = fetched.stderr.strip() or "git fetch failed"
            print(
                f"submodule-forward-only: bounded history fetch failed for {path} "
                f"(round {round_number}/{MAX_DEEPEN_ROUNDS}): {detail}",
                file=sys.stderr,
            )
            return None
        relation = local_relation(path, base, new, fetch_remote=False)
        if relation:
            return relation
        state = run("git", "-C", path, "rev-parse", "--is-shallow-repository")
        if state.returncode == 0 and state.stdout.strip() != "true":
            return local_relation(path, base, new, fetch_remote=False)
    print(
        f"submodule-forward-only: bounded history fetch reached {MAX_DEEPEN_ROUNDS * DEEPEN_CHUNK} "
        f"commits for {path} without resolving {base} -> {new}",
        file=sys.stderr,
    )
    return None


def github_relation(url: str, new: str, base: str) -> str | None:
    match = re.search(r"github\.com[:/]([^/]+)/([^/#]+?)(?:\.git)?$", url)
    if not match:
        return None
    owner, repo = match.groups()
    endpoint = f"https://api.github.com/repos/{owner}/{repo}/compare/{new}...{base}"
    request = Request(endpoint, headers={"Accept": "application/vnd.github+json"})
    token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN")
    if token:
        request.add_header("Authorization", f"Bearer {token}")
    try:
        import json
        opener = urlopen if urlopen is not _STDLIB_URLOPEN else urllib.request.urlopen
        pool = _http_pool() if opener is _STDLIB_URLOPEN else None
        if pool is not None:
            _, raw, _ = pool.request(request, 15, raise_errors=True)
            data = json.loads(raw)
        else:
            with opener(request, timeout=15) as response:
                data = json.load(response)
    except (HTTPError, URLError, OSError, ValueError):
        return None
    status = data.get("status")
    ahead = data.get("ahead_by")
    behind = data.get("behind_by")
    # The API compares new...base. Thus base ahead means new is backward.
    if status == "identical" or (ahead == 0 and behind == 0):
        return "unchanged"
    if status == "diverged" or (
        isinstance(ahead, int) and ahead > 0 and isinstance(behind, int) and behind > 0
    ):
        return "diverged"
    if status == "behind" or (isinstance(behind, int) and behind > 0):
        return "forward"
    if status == "ahead" or (isinstance(ahead, int) and ahead > 0):
        return "backward"
    return None


def dropped(path: str, new: str, base: str) -> list[str]:
    result = run("git", "-C", path, "log", "--format=%s", f"{new}..{base}")
    return result.stdout.splitlines() if result.returncode == 0 else []


def rollback_declared(base: str, head: str) -> set[str]:
    result = run("git", "log", "--format=%B", f"{base}..{head}")
    if result.returncode:
        return set()
    return {
        line.strip()[len(MARKER_PREFIX):].strip()
        for line in result.stdout.splitlines()
        if line.strip().lower().startswith(MARKER_PREFIX)
        and line.strip()[len(MARKER_PREFIX):].strip()
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", default=os.environ.get("GITHUB_BASE_SHA") or "origin/main")
    parser.add_argument("--head", default=os.environ.get("GITHUB_HEAD_SHA") or "HEAD")
    args = parser.parse_args()
    try:
        modules = submodule_paths()
    except (configparser.Error, KeyError) as exc:
        print(f"submodule-forward-only: cannot read .gitmodules: {exc}", file=sys.stderr)
        return 1
    try:
        comparison = merge_base(args.base, args.head)
    except RuntimeError as exc:
        print(f"submodule-forward-only: {exc}", file=sys.stderr)
        return 1
    paths = [path for path, _ in modules]
    try:
        with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
            f_decl = pool.submit(rollback_declared, comparison, args.head)
            f_base_links = pool.submit(gitlinks, comparison, paths)
            f_head_links = pool.submit(gitlinks, args.head, paths)
            declared = f_decl.result()
            base_links = f_base_links.result()
            head_links = f_head_links.result()
    except RuntimeError as exc:
        print(f"submodule-forward-only: cannot read gitlink: {exc}", file=sys.stderr)
        return 1
    failures = 0
    for path, url in modules:
        base_sha = base_links.get(path)
        new_sha = head_links.get(path)
        if base_sha is None and new_sha is not None:
            print(f"PASS {path}: submodule added at {new_sha}")
            continue
        if new_sha is None:
            print(f"FAIL {path}: gitlink is absent at {args.head} but present at merge base {base_sha}", file=sys.stderr)
            failures += 1
            continue
        if base_sha == new_sha:
            print(f"PASS {path}: unchanged at {new_sha}")
            continue
        if not initialize_changed_submodule(path):
            failures += 1
            continue
        relation = (
            local_relation(path, base_sha, new_sha)
            or github_relation(url, new_sha, base_sha)
            or deepened_relation(path, base_sha, new_sha)
        )
        if relation == "forward":
            print(f"PASS {path}: {base_sha} -> {new_sha} (forward)")
            continue
        if relation == "unchanged":
            print(f"PASS {path}: unchanged at {new_sha}")
            continue
        if relation in {"backward", "diverged"} and path in declared:
            print(f"PASS {path}: {base_sha} -> {new_sha} ({relation}; {MARKER_PREFIX}{path} declared)")
            continue
        if relation is None:
            print(f"FAIL {path}: could not determine ancestry for {base_sha} -> {new_sha}; local git and GitHub compare both failed. Add '{MARKER_PREFIX}{path}' to a branch commit only for a deliberate rollback.", file=sys.stderr)
            failures += 1
            continue
        subjects = dropped(path, new_sha, base_sha)
        count = len(subjects)
        detail = "; ".join(subjects[:8]) if subjects else "subjects unavailable"
        if count > 8:
            detail += f"; ... ({count - 8} more)"
        print(f"FAIL {path}: {base_sha} -> {new_sha} ({relation}); drops {count} commit(s): {detail}. Usual cause: branch cut before a submodule bump followed by a squash merge. Remedy: merge main into the branch. For a deliberate rollback, add a commit containing '{MARKER_PREFIX}{path}'.", file=sys.stderr)
        failures += 1
    if failures:
        return 1
    print("submodule-forward-only: all submodule gitlinks are unchanged or forward")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
