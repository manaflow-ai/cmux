#!/usr/bin/env python3
"""A cmux pull request's own edit of a guarded test runs once cmux-infra holds a staged copy of the same bytes.

Leo, 2026-12-01: "you guys need to be more proactive and creative and just taking action". Since cmux#80017 every
cmux job that runs tests lays ci-infra/stable's copy of the guarded tests (cmux-infra cmux/tests) over its checkout,
so a pull request that legitimately edits one of them ran the old copy and went red. On 2026-12-10 cmux#79289 needed
cmux-infra#4979 (a hand 3-way merge into cmux/tests) and a ci-stable advance before its own test edit could run.

The rule: cmux-infra `cmux/staged/tests/X` is an infra-reviewed copy of a cmux test that a cmux pull request is about
to land. Wherever the tree a job runs holds tests/X with exactly those bytes (sha256), the job keeps its own tests/X
instead of laying ci-stable's cmux/tests/X. The staged copy reaches cmux only through ci-stable (cmux-infra main, the
guards passed, then published to cmux's ci-infra/stable by publish_stable.py), so a cmux pull request can never bless
its own test: it can only match bytes cmux-infra already merged.

  staged_tests.py keep --root DIR (--git-sha SHA [--git-dir REPO] | --tree DIR) [--changed-file F [--pr N]]
      In a ci-infra/stable checkout DIR (scripts/ci, tests, staged): drop DIR/tests/X from the copies to be laid for
      each staged/tests/X whose sha256 equals that commit's (read in REPO, default DIR) or that tree's tests/X, and
      name it. cmux's ci-infra-overlay.yml runs it before it uploads the tests artifact; a rerun's re-resolve runs it
      against the job's own checkout (--git-sha HEAD --git-dir WORKSPACE). With --changed-file (the paths the pull
      request changed, which cmux's changed-tests job already writes), the lay still happens, then exit 1 with one
      ::error:: per changed file it replaced: "staged copy stale, restage" and the one-line restage when cmux-infra
      holds other staged bytes of it. Changed-tests never runs ci-stable's copy as if it were the pull request's edit.
  staged_tests.py overlay --root DIR --tree DIR [--base REV]
      Lay a trusted ci-stable checkout's scripts and tests over a land-gate worktree. Keep staged matches (exact, or
      rebased onto --base, below) in that worktree and skip private-only paths when the source is a private
      cmux-infra checkout.
  staged_tests.py check --root DIR --tree DIR (--changed PATH... | --changed-file F) [--pr N] [--base REV]
      Exit 1, naming each changed tests/ or scripts/ci file ci-stable owns with other bytes and not staged (the
      overlay would replace it), and the exact one-line staging step. `cmux-ci test` runs it on the pull request's
      diff. --pr defaults to $CMUX_PR_NUMBER or $PR_NUMBER.
  staged_tests.py stage --pr N [--infra DIR] [--repo manaflow-ai/cmux] [--from-checkout DIR [--rev REV]
                        [--base-ref REF]] [--open]
      In a cmux-infra checkout: write the pull request's version of each guarded test it changes to cmux/staged/tests
      (only files cmux/tests carries and the PR changed to new bytes); --open commits it on a branch lane/stage-cmux-N-HEAD8,
      pushes and opens the cmux-infra pull request. That PR is the review. The version is the file in GitHub's merge
      of the head onto the base branch (what the land gate runs) when that merge is current, else the head's bytes;
      either way the commit it was made against is recorded beside it (X.base).
      --from-checkout DIR reads the versions from a local cmux checkout instead of GitHub: the tests REV (default
      HEAD) changes against its merge base with REF (default origin/feat-cmux-next), that merge base recorded as X.base.
      Why: the pre-push CI-copy guard (leo-workspace tools/git-hooks/ci_copy_guard.py) refuses a push of an unstaged
      guarded-test edit, so the pull request never carries the edit that `stage --pr N` reads from GitHub. cmux#84099
      (2026-12-15) could not push its tests/test_ci_runner_set.py edit, and its land gates ran feat-cmux-next's copy
      against its moved runs-on. Staging the local bytes is no wider: the staged copy is reviewed in the cmux-infra
      pull request either way, and the land gate keeps the tree's copy only when it is those exact bytes (RFD 0284).
  staged_tests.py promote --cmux DIR [--infra DIR] [--no-lints]
      Once cmux holds a staged copy's bytes (the cmux PR landed), move it over cmux/tests/X and drop every staged
      copy of X with those bytes; other pull requests' copies of X stay. Infra's lints (tools/ws_check_lints.py) judge
      the result: a copy that fails them is undone, stays staged and exits 1 naming it (cmux-infra#9735 promoted 58
      copies and left main's `lints 2 of 4` red).

Several cmux pull requests may edit the same guarded test: cmux/staged/tests/X is the first copy and each further one
is cmux/staged/tests/X.pr-N.staged (`stage --pr N`). A tree keeps its tests/X when it equals ANY staged copy.

Staged bytes went stale when the base moved: 2026-12-13, three times in a day (cmux#82119 after #82155 changed
tests/test_nightly_unsigned_resume.py; cmux#81951 after #81533 changed tests/test_nightly_next_one_job.py, hand-staged
again in cmux-infra#7014), each a cmux-infra PR and about 45 min of ci-stable publishing. So each staged copy S carries
S.base, the feat-cmux-next commit B0 it was made against, and with --base B (the land gate's base, trusted: the gate
chose it, the pull request did not) a tree also keeps tests/X when B0 is an ancestor of B and the clean 3-way merge of
S onto B's tests/X (`git merge-file B:X B0:X S`) equals the tree's tests/X byte for byte. That admits only reviewed
bytes: S (cmux-infra review) plus B0..B (feat-cmux-next history). A pull request whose own edit moved after staging
(cmux#82009) still fails, and check prints the one line that restages it.

Staged bytes went stale when the head moved, and changed-tests said nothing: cmux#82289 was staged or restaged four
times on 2026-12-13 (cmux-infra #7200, #7242, #7292, #7338). After each push the changed-tests `keep` matched no staged
copy, laid ci-stable's copy over the pull request's edit and ran that, as if it were the edit. `keep --changed-file`
now fails that job, naming "staged copy stale, restage" and the one line; `stage --open` opens one cmux-infra pull
request per head (lane/stage-cmux-N-HEAD8), so a restage never collides with the merged one. Not done, by design: trusting
the head's own copy of a guarded test, or staging keyed on the pull request number, would let a later unreviewed push
judge itself (RFD 0284; hq docs/handbook/overlaid-script-test-version-skew.md).

Detectors: cmux-infra cmux/test_staged_tests.py, cmux tests/test_ci_changed_tests_lay_copied_tests.py.
"""
from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
import tempfile
from pathlib import Path
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

STAGED = "staged"  # under a ci-infra/stable tree: staged/tests/X; under cmux-infra: cmux/staged/tests/X
BASE_SUFFIX = ".base"  # staged/tests/X.base: the commit staged/tests/X was made against
FULL_SHA = re.compile(r"[0-9a-f]{40}")


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


VARIANT = re.compile(r"^(?P<base>.+)\.(?P<tag>[A-Za-z0-9_-]+)\.staged$")


def variant_path(rel: str, tag: str) -> str:
    """A further staged copy of tests/X, next to the primary: tests/X.<tag>.staged (tag: pr-N)."""
    return f"{rel}.{tag}.staged"


def base_path(staged: Path) -> Path:
    return staged.with_name(staged.name + BASE_SUFFIX)


def staged_base(staged: Path) -> str | None:
    """The commit STAGED was made against (its .base file), or None."""
    companion = base_path(staged)
    if not companion.is_file() or companion.is_symlink():
        return None
    value = companion.read_text(errors="replace").strip()
    return value if FULL_SHA.fullmatch(value) else None


def _sha256_file(path: str | Path) -> str:
    with open(path, "rb") as handle:
        if hasattr(hashlib, "file_digest"):
            return hashlib.file_digest(handle, "sha256").hexdigest()
        digest = hashlib.sha256()
        buf = bytearray(262144)
        view = memoryview(buf)
        while True:
            n = handle.readinto(buf)
            if not n:
                break
            digest.update(view[:n])
        return digest.hexdigest()


def _scandir_regular_files(root: Path, *, skip_suffix: str = "") -> list[tuple[str, Path]]:
    found: list[tuple[str, Path]] = []
    if not root.is_dir():
        return found
    stack: list[tuple[str, str]] = [(os.fspath(root), "")]
    while stack:
        cur_dir, prefix = stack.pop()
        try:
            with os.scandir(cur_dir) as it:
                for entry in it:
                    name = entry.name
                    if name == "__pycache__":
                        continue
                    try:
                        if entry.is_symlink():
                            continue
                        if entry.is_dir(follow_symlinks=False):
                            stack.append((entry.path, f"{prefix}{name}/"))
                        elif entry.is_file(follow_symlinks=False):
                            if skip_suffix and name.endswith(skip_suffix):
                                continue
                            found.append((f"{prefix}{name}", Path(entry.path)))
                    except OSError:
                        continue
        except OSError:
            continue
    found.sort(key=lambda item: item[1])
    return found


def staged_copies(staged_root: Path) -> dict[str, dict[Path, str]]:
    """{"tests/X": {file: sha256}} for every staged copy of each guarded test under STAGED_ROOT/tests (STAGED_ROOT is
    a `staged` folder): the primary tests/X and any number of tests/X.<tag>.staged copies, one per cmux pull request."""
    base = staged_root / "tests"
    out: dict[str, dict[Path, str]] = {}
    if not base.is_dir():
        return out
    entries = _scandir_regular_files(base, skip_suffix=BASE_SUFFIX)
    if not entries:
        return out
    paths = [p for _, p in entries]
    workers = min(8, os.cpu_count() or 4, len(paths))
    if workers > 1 and len(paths) >= 16:
        with ThreadPoolExecutor(max_workers=workers) as pool:
            digests = list(pool.map(_sha256_file, paths))
    else:
        digests = [_sha256_file(p) for p in paths]
    for (rel_tail, p), digest in zip(entries, digests):
        rel = f"tests/{rel_tail}"
        m = VARIANT.match(rel)
        if m:
            rel = m["base"]
        out.setdefault(rel, {})[p] = digest
    return out


def staged_files(staged_root: Path) -> dict[str, set[str]]:
    """{"tests/X": every sha256 staged for it}."""
    return {rel: set(c.values()) for rel, c in staged_copies(staged_root).items()}


def tree_reader(tree: Path):
    tree = tree.resolve()
    verified_parents: dict[Path, bool] = {}

    def read(rel: str) -> bytes | None:
        p = tree / rel
        parent = p.parent
        ok = verified_parents.get(parent)
        if ok is None:
            ok = parent.resolve() == parent
            verified_parents[parent] = ok
        if not ok or p.is_symlink() or not p.is_file():
            return None
        return p.read_bytes()
    return read


def tree_read_many(tree: Path):
    """Read staged worktree files in parallel while verifying each unique parent directory once."""
    tree = tree.resolve()
    verified_parents: dict[Path, bool] = {}

    def _read_one(rel: str) -> tuple[str, bytes | None]:
        p = tree / rel
        if p.is_symlink() or not p.is_file():
            return rel, None
        try:
            return rel, p.read_bytes()
        except OSError:
            return rel, None

    def read_many(rels: list[str]):
        allowed: list[str] = []
        blocked: set[str] = set()
        for rel in rels:
            parent = (tree / rel).parent
            ok = verified_parents.get(parent)
            if ok is None:
                ok = parent.resolve() == parent
                verified_parents[parent] = ok
            if ok:
                allowed.append(rel)
            else:
                blocked.add(rel)
        results: dict[str, bytes | None] = {rel: None for rel in blocked}
        workers = min(8, os.cpu_count() or 4, len(allowed))
        if workers > 1 and len(allowed) >= 16:
            with ThreadPoolExecutor(max_workers=workers) as pool:
                for rel, data in pool.map(_read_one, allowed):
                    results[rel] = data
        else:
            for rel in allowed:
                _, data = _read_one(rel)
                results[rel] = data
        for rel in rels:
            yield rel, results[rel]

    return read_many


def git_reader(repo: Path, sha: str):
    def read(rel: str) -> bytes | None:
        p = run_bounded(["git", "-C", str(repo), "cat-file", "blob", f"{sha}:{rel}"], capture_output=True,
                           timeout=120, env={**os.environ, "GIT_TERMINAL_PROMPT": "0"})
        return p.stdout if p.returncode == 0 else None
    return read


def parse_blob_batch(output: bytes, queries: list[bytes]) -> list[bytes | None]:
    """Parse Git's ordered, length-framed response; reject a partial or malformed batch."""
    offset = 0
    blobs = []
    for query in queries:
        header_end = output.find(b"\n", offset)
        if header_end == -1:
            raise ValueError("missing batch header")
        header = output[offset:header_end]
        offset = header_end + 1
        if header == query + b" missing":
            blobs.append(None)
            continue
        oid, kind, size = header.split(b" ")
        if not re.fullmatch(rb"[0-9a-f]{40}|[0-9a-f]{64}", oid) or not size.isdigit():
            raise ValueError("invalid batch header")
        end = offset + int(size)
        if end >= len(output) or output[end:end + 1] != b"\n":
            raise ValueError("invalid batch body")
        blobs.append(output[offset:end] if kind == b"blob" else None)
        offset = end + 1
    if offset != len(output):
        raise ValueError("trailing batch output")
    return blobs


def git_read_many(repo: Path, sha: str, rels: list[str]):
    """Read the same pinned blobs in small batches, retaining the single-read fallback."""
    read = git_reader(repo, sha)
    if not FULL_SHA.fullmatch(sha):
        yield from ((rel, read(rel)) for rel in rels)
        return
    for start in range(0, len(rels), 16):
        chunk = rels[start:start + 16]
        queries = [os.fsencode(f"{sha}:{rel}") for rel in chunk]
        try:
            if any(b"\n" in q or b"\r" in q for q in queries):
                raise ValueError("path contains a batch delimiter")

            def batch(option):
                return run_bounded(["git", "-C", str(repo), "cat-file", option], capture_output=True,
                                   input=b"\n".join(queries) + b"\n", timeout=120,
                                   env={**os.environ, "GIT_TERMINAL_PROMPT": "0"})

            # Bound the in-memory reply even when a PR changed a small test into a large blob.
            check = batch("--batch-check")
            rows = check.stdout.splitlines()
            if check.returncode or len(rows) != len(queries):
                raise ValueError("batch metadata unavailable")
            total = 0
            for query, row in zip(queries, rows):
                if row == query + b" missing":
                    continue
                oid, kind, size = row.split(b" ")
                if not re.fullmatch(rb"[0-9a-f]{40}|[0-9a-f]{64}", oid) or not size.isdigit():
                    raise ValueError("invalid batch metadata")
                total += int(size)
            if total > 8 * 1024 * 1024:
                raise ValueError("batch exceeds memory budget")
            p = batch("--batch")
            if p.returncode:
                raise ValueError("batch read failed")
            blobs = parse_blob_batch(p.stdout, queries)
        except (ValueError, subprocess.TimeoutExpired):
            yield from ((rel, read(rel)) for rel in chunk)
        else:
            yield from zip(chunk, blobs)


def git_blob_sha1(data: bytes) -> str:
    """Git blob object ID (40-hex SHA-1) of DATA, computed locally without spawning git."""
    return hashlib.sha1(f"blob {len(data)}\0".encode() + data).hexdigest()


def git_tree_blob_oids(repo: Path, sha: str, prefixes: list[str]) -> dict[str, str] | None:
    """Map repo-relative path -> 40-hex git blob OID for blob entries under PREFIXES at SHA.

    Reads only tree objects (`git ls-tree -r -z`), avoiding promisor blob fetches on `--filter=blob:none` clones.
    Returns None on any git error or non-SHA-1 object format so callers fall back to full blob reads.
    """
    if not FULL_SHA.fullmatch(sha) or not prefixes:
        return None
    p = run_bounded(["git", "-C", str(repo), "ls-tree", "-r", "-z", sha, "--", *prefixes],
                    capture_output=True, timeout=120,
                    env={**os.environ, "GIT_TERMINAL_PROMPT": "0"})
    if p.returncode != 0:
        return None
    oids: dict[str, str] = {}
    for entry in p.stdout.split(b"\0"):
        if not entry:
            continue
        meta, sep, raw_path = entry.partition(b"\t")
        if not sep:
            continue
        parts = meta.split(b" ")
        if len(parts) != 3:
            return None
        _mode, kind, oid_b = parts
        if kind != b"blob":
            continue
        oid = oid_b.decode("ascii", errors="replace")
        if len(oid) != 40:
            return None
        oids[os.fsdecode(raw_path)] = oid
    return oids


def git_keep_read_many(repo: Path, sha: str, inventory: dict[str, dict[Path, str]]):
    """Read only staged paths whose git blob OID at SHA matches a staged copy's git blob OID.

    Because exact byte equality implies identical git blob SHA-1, any non-matching path cannot equal a staged copy and
    needs no blob fetch over a `--filter=blob:none` promisor remote. Matching candidates are still fetched and verified
    against their full SHA-256 in `_staged_matches`. Falls back to `git_read_many` on all paths if `ls-tree` is unavailable.
    """
    if not inventory:
        return
    prefixes = sorted({rel.split("/", 1)[0] for rel in inventory})
    tree_oids = git_tree_blob_oids(repo, sha, prefixes)
    if tree_oids is None:
        yield from git_read_many(repo, sha, list(inventory))
        return
    candidates: list[str] = []
    for rel, copies in inventory.items():
        oid = tree_oids.get(rel)
        if oid is None:
            continue
        staged_oids = set()
        for copy_path in copies:
            if copy_path.is_symlink() or not copy_path.is_file():
                continue
            try:
                staged_oids.add(git_blob_sha1(copy_path.read_bytes()))
            except OSError:
                continue
        if oid in staged_oids:
            candidates.append(rel)
    if candidates:
        yield from git_read_many(repo, sha, candidates)


def git_ok(repo: Path, *args: str) -> str | None:
    p = run_bounded(["git", "-C", str(repo), *args], capture_output=True, timeout=120,
                    env={**os.environ, "GIT_TERMINAL_PROMPT": "0"})
    return p.stdout.decode(errors="replace").strip() if p.returncode == 0 else None


def resolve_base(tree: Path, rev: str | None) -> str | None:
    """REV as a full commit sha in TREE's repository, or None."""
    sha = git_ok(tree, "rev-parse", "--verify", "--quiet", f"{rev}^{{commit}}") if rev else None
    return sha if sha and FULL_SHA.fullmatch(sha) else None


def merge_file(current: bytes, base: bytes, staged: bytes) -> bytes | None:
    """`git merge-file` of STAGED's change from BASE onto CURRENT; None on a conflict or an error."""
    with tempfile.TemporaryDirectory() as tmp:
        paths = [Path(tmp) / name for name in ("current", "base", "staged")]
        for path, data in zip(paths, (current, base, staged)):
            path.write_bytes(data)
        p = run_bounded(["git", "merge-file", "--stdout", *map(str, paths)], capture_output=True, timeout=120)
        return p.stdout if p.returncode == 0 else None


def rebased_match(staged_root: Path, rel: str, data: bytes, tree: Path, base: str) -> Path | None:
    """The staged copy of REL whose clean 3-way merge onto BASE's REL equals DATA, made against an ancestor of BASE."""
    return _rebased_match(staged_copies(staged_root).get(rel, {}), rel, data, tree, base)


def _git_read_spec_batch(repo: Path, specs: list[str]) -> dict[str, bytes | None]:
    """Batch-read arbitrary `<sha>:<rel>` specs via `git cat-file --batch`, with per-spec fallback."""
    out: dict[str, bytes | None] = {}
    unique = list(dict.fromkeys(specs))
    for start in range(0, len(unique), 256):
        chunk = unique[start:start + 256]
        queries = [os.fsencode(spec) for spec in chunk]
        try:
            if any(b"\n" in q or b"\r" in q for q in queries):
                raise ValueError("spec contains a batch delimiter")

            def batch(option):
                return run_bounded(["git", "-C", str(repo), "cat-file", option], capture_output=True,
                                   input=b"\n".join(queries) + b"\n", timeout=120,
                                   env={**os.environ, "GIT_TERMINAL_PROMPT": "0"})

            check = batch("--batch-check")
            rows = check.stdout.splitlines()
            if check.returncode or len(rows) != len(queries):
                raise ValueError("batch metadata unavailable")
            total = 0
            for query, row in zip(queries, rows):
                if row == query + b" missing":
                    continue
                oid, _kind, size = row.split(b" ")
                if not re.fullmatch(rb"[0-9a-f]{40}|[0-9a-f]{64}", oid) or not size.isdigit():
                    raise ValueError("invalid batch metadata")
                total += int(size)
            if total > 8 * 1024 * 1024:
                raise ValueError("batch exceeds memory budget")
            p = batch("--batch")
            if p.returncode:
                raise ValueError("batch read failed")
            blobs = parse_blob_batch(p.stdout, queries)
        except (ValueError, subprocess.TimeoutExpired):
            for spec in chunk:
                sha, rel = spec.split(":", 1)
                out[spec] = git_reader(repo, sha)(rel)
        else:
            for spec, blob in zip(chunk, blobs):
                out[spec] = blob
    return out


_ANCESTOR_WINDOW_MAX_COMMITS = 4000


def _resolve_ancestors(tree: Path, base: str, candidates: list[str]) -> dict[str, bool]:
    """Return {sha: is_ancestor(sha, base)} with one fast rev-list prepass + parallel merge-base fallback."""
    unique = list(dict.fromkeys(candidates))
    if not unique:
        return {}
    out: dict[str, bool] = {}
    remaining = unique
    if len(unique) >= 2:
        raw = git_ok(tree, "rev-list", f"--max-count={_ANCESTOR_WINDOW_MAX_COMMITS}", base)
        if raw is not None:
            recent = set(raw.splitlines())
            remaining = []
            for sha in unique:
                if sha in recent:
                    out[sha] = True
                else:
                    remaining.append(sha)
    if remaining:
        def _check_one(sha: str) -> tuple[str, bool]:
            return sha, git_ok(tree, "merge-base", "--is-ancestor", sha, base) is not None

        workers = min(8, os.cpu_count() or 4, len(remaining))
        if workers > 1 and len(remaining) >= 2:
            with ThreadPoolExecutor(max_workers=workers) as pool:
                for sha, ok in pool.map(_check_one, remaining):
                    out[sha] = ok
        else:
            for sha in remaining:
                _, ok = _check_one(sha)
                out[sha] = ok
    return out


def _rebased_match(
    copies: dict[Path, str],
    rel: str,
    data: bytes,
    tree: Path,
    base: str,
    *,
    ancestor_cache: dict[str, bool] | None = None,
    blob_cache: dict[str, bytes | None] | None = None,
) -> Path | None:
    def read_blob(sha: str) -> bytes | None:
        spec = f"{sha}:{rel}"
        if blob_cache is not None and spec in blob_cache:
            return blob_cache[spec]
        blob = git_reader(tree, sha)(rel)
        if blob_cache is not None:
            blob_cache[spec] = blob
        return blob

    def is_ancestor(recorded: str) -> bool:
        if ancestor_cache is not None and recorded in ancestor_cache:
            return ancestor_cache[recorded]
        ok = git_ok(tree, "merge-base", "--is-ancestor", recorded, base) is not None
        if ancestor_cache is not None:
            ancestor_cache[recorded] = ok
        return ok

    current = read_blob(base)
    if current is None:
        return None
    for staged, digest in copies.items():
        recorded = staged_base(staged)
        if recorded is None or not is_ancestor(recorded):
            continue
        old = read_blob(recorded)
        if old is None or staged.is_symlink():
            continue
        try:
            staged_bytes = staged.read_bytes()
        except OSError:
            continue
        if sha256(staged_bytes) != digest:
            continue
        # When base did not change this file since the staged copy's recorded base (current == old),
        # `git merge-file current old staged` is mathematically identical to `staged_bytes` with exit 0.
        if current == old:
            if staged_bytes == data:
                return staged
            continue
        if old == staged_bytes:
            if current == data:
                return staged
            continue
        if merge_file(current, old, staged_bytes) == data:
            return staged
    return None


def _staged_matches(inventory, read, tree=None, base=None, *, read_many=None):
    observed = read_many(list(inventory)) if read_many is not None else ((rel, read(rel)) for rel in inventory)
    pending_rebase: list[tuple[str, bytes, str, dict[Path, str]]] = []
    for rel, data in observed:
        if data is None:
            continue
        digest = sha256(data)
        copies = inventory[rel]
        if digest in copies.values():
            yield rel, digest
        elif tree is not None and base is not None:
            pending_rebase.append((rel, data, digest, copies))
    if not pending_rebase:
        return
    recorded_by_entry: list[list[str]] = []
    all_recorded: list[str] = []
    for _rel, _data, _digest, copies in pending_rebase:
        recs: list[str] = []
        for staged in copies:
            recorded = staged_base(staged)
            if recorded is not None:
                recs.append(recorded)
                all_recorded.append(recorded)
        recorded_by_entry.append(recs)
    ancestor_cache = _resolve_ancestors(tree, base, all_recorded)
    needed_specs: list[str] = []
    active_rebase: list[tuple[str, bytes, str, dict[Path, str]]] = []
    for item, recs in zip(pending_rebase, recorded_by_entry):
        rel = item[0]
        has_valid = False
        for recorded in recs:
            if ancestor_cache.get(recorded):
                has_valid = True
                needed_specs.append(f"{recorded}:{rel}")
        if has_valid:
            needed_specs.append(f"{base}:{rel}")
            active_rebase.append(item)
    if not active_rebase:
        return
    blob_cache = _git_read_spec_batch(tree, needed_specs) if needed_specs else {}

    def _eval_one(item: tuple[str, bytes, str, dict[Path, str]]) -> tuple[str, str] | None:
        rel, data, digest, copies = item
        if _rebased_match(copies, rel, data, tree, base,
                          ancestor_cache=ancestor_cache, blob_cache=blob_cache) is not None:
            return rel, digest
        return None

    workers = min(8, os.cpu_count() or 4, len(active_rebase))
    if workers > 1 and len(active_rebase) >= 4:
        with ThreadPoolExecutor(max_workers=workers) as pool:
            for matched in pool.map(_eval_one, active_rebase):
                if matched is not None:
                    yield matched
    else:
        for item in active_rebase:
            matched = _eval_one(item)
            if matched is not None:
                yield matched


def kept(staged_root: Path, read, tree: Path | None = None, base: str | None = None) -> list[str]:
    """The tests/X whose bytes (READ(rel)) equal ANY staged copy of it: the run keeps its own file for each. With
    TREE (a git worktree) and BASE (a trusted commit there, the land's base), also those equal to a staged copy
    rebased onto BASE (rebased_match)."""
    return [rel for rel, _ in _staged_matches(staged_copies(staged_root), read, tree, base)]


def keep(root: Path, read, *, inventory=None, read_many=None) -> list[str]:
    """Drop ROOT/tests/X from the copies to lay for each kept file; return them."""
    if inventory is None:
        inventory = staged_copies(root / STAGED)
    # Complete all reads before mutating the overlay, as before.
    matches = list(_staged_matches(inventory, read, read_many=read_many))
    for rel, digest in matches:
        p = root / rel
        if p.is_file() or p.is_symlink():
            p.unlink()
        print(f"::notice::{rel}: this tree's copy runs, not ci-stable's (cmux-infra staged these bytes, "
              f"sha256 {digest[:12]})")
    return [rel for rel, _ in matches]


def _excluded_paths(root: Path) -> set[str]:
    private = root / "infra-only.txt"
    return ({line for raw in private.read_text().splitlines()
             if (line := raw.strip()) and not line.startswith("#")} if private.is_file() else set())


def _lay_overlay(root: Path, tree: Path, excluded: set[str], matches: set[str]) -> None:
    counts = {}
    verified_dirs: set[Path] = set()
    copy_jobs: list[tuple[Path, Path]] = []
    for section in ("scripts/ci", "tests"):
        count = 0
        for rel_tail, src in _scandir_regular_files(root / section, skip_suffix=".pyc"):
            rel = f"{section}/{rel_tail}"
            if rel in excluded or rel in matches:
                continue
            dest = tree / rel
            parent = dest.parent
            if parent not in verified_dirs:
                if parent.resolve() != parent:
                    raise SystemExit(f"staged_tests: refusing to overlay through a symlink: {rel}")
                parent.mkdir(parents=True, exist_ok=True)
                verified_dirs.add(parent)
            copy_jobs.append((src, dest))
            count += 1
        counts[section] = count
    if copy_jobs:
        def _copy_one(pair: tuple[Path, Path]) -> None:
            src, dest = pair
            try:
                dst_st = os.lstat(dest)
                if stat.S_ISREG(dst_st.st_mode) and dst_st.st_nlink == 1:
                    src_st = os.stat(src)
                    if (
                        stat.S_IMODE(dst_st.st_mode) == stat.S_IMODE(src_st.st_mode)
                        and dst_st.st_size == src_st.st_size
                        and src.read_bytes() == dest.read_bytes()
                    ):
                        return
            except OSError:
                pass
            dest.unlink(missing_ok=True)
            shutil.copy2(src, dest)

        workers = min(8, os.cpu_count() or 4, len(copy_jobs))
        if workers > 1 and len(copy_jobs) >= 16:
            with ThreadPoolExecutor(max_workers=workers) as pool:
                for _ in pool.map(_copy_one, copy_jobs):
                    pass
        else:
            for pair in copy_jobs:
                _copy_one(pair)
    print(f"staged_tests: laid ci-stable overlay ({counts['scripts/ci']} scripts, {counts['tests']} test files); "
          f"kept {len(matches - excluded)} staged matches in the worktree")


def overlay(root: Path, tree: Path, base: str | None = None) -> None:
    """Lay ci-stable into a fresh worktree without consuming the shared staged copies."""
    if not root.is_absolute() or not all((root / rel).is_dir() for rel in ("scripts/ci", "tests")):
        raise SystemExit(f"staged_tests: expected an absolute ci-stable root with scripts/ci and tests: {root}")
    tree = tree.resolve(strict=True)
    excluded = _excluded_paths(root)
    inventory = staged_copies(root / STAGED)
    resolved_base = resolve_base(tree, base)
    matches = {rel for rel, _ in _staged_matches(inventory, tree_reader(tree), tree, resolved_base,
                                                 read_many=tree_read_many(tree))}
    _lay_overlay(root, tree, excluded, matches)


def check_and_overlay(root: Path, tree: Path, changed: list[str], pr: str = "PR", base: str | None = None) -> int:
    """Run check() then overlay() in one pass, sharing staged_copies() and kept() so land-gates
    never starts two Python processes or hashes staged copies twice. Exits 1 before copying if
    any changed path would be silently replaced by the overlay."""
    if not root.is_absolute() or not all((root / rel).is_dir() for rel in ("scripts/ci", "tests")):
        raise SystemExit(f"staged_tests: expected an absolute ci-stable root with scripts/ci and tests: {root}")
    tree = tree.resolve(strict=True)
    excluded = _excluded_paths(root)
    read = tree_reader(tree)
    inventory = staged_copies(root / STAGED)
    resolved_base = resolve_base(tree, base)
    matches = {rel for rel, _ in _staged_matches(inventory, read, tree, resolved_base,
                                                 read_many=tree_read_many(tree))}
    relevant = [rel for rel in sorted(set(changed))
                if (rel.startswith("tests/") or rel.startswith("scripts/ci/")) and rel not in excluded]
    findings = replaced(root, read, relevant, matches, copies=inventory) if relevant else []
    if findings:
        print(f"staged_tests: {len(findings)} changed file(s) the ci-stable overlay replaces with other bytes, so land gates "
              f"will not run your edit:\n{staging_steps(findings, pr)}")
        return 1
    print(f"staged_tests: none of {len(changed)} changed path(s) is replaced by the ci-stable overlay")
    _lay_overlay(root, tree, excluded, matches)
    return 0


# A base rerun judges a red by running the same file at the merge parent. The head ran with ci-stable laid over its
# tests/ and scripts/ci (cmux changed-tests.yml, "Lay ci-infra/stable on every attempt"), but the rerun's fresh
# worktree of the base held the base's own copies, so a red that ci-stable's bytes cause was failing-only-at-the-head
# and charged to the pull request: cmux#82289 (2026-12-14, job 151488307332), tests/test_ci_routers_ratchet.py
# test_no_router_grows read ci-stable's 1756-line cmux_next_route.py at the head and the base's own 1753-line copy at
# HEAD^1. lay_base lays the same ci-stable root over the rerun's tree, with the same rule (overlay). Detector:
# cmux/tests/test_changed_test_files_merge_parent.py BaseRerunLaysCiStable.
STABLE_ROOT_ENV = "CI_STABLE_ROOT"
RUNNER_STABLE_DIR = "ci-infra-stable"  # $RUNNER_TEMP/ci-infra-stable: where changed-tests.yml's lay step fetches it


def stable_root(given: Path | str | None = None) -> Path | None:
    """The ci-stable checkout this job laid over its own tree: GIVEN, $CI_STABLE_ROOT, or $RUNNER_TEMP/ci-infra-stable;
    None when none of them holds scripts/ci and tests (a fork, a local run)."""
    temp = os.environ.get("RUNNER_TEMP")
    for c in (given, os.environ.get(STABLE_ROOT_ENV), Path(temp) / RUNNER_STABLE_DIR if temp else None):
        if c:
            p = Path(c).resolve()
            if (p / "scripts" / "ci").is_dir() and (p / "tests").is_dir():
                return p
    return None


def lay_base(tree: Path, given: Path | str | None = None) -> Path | None:
    """Lay the ci-stable root the head ran with (stable_root) over a base rerun's TREE, as overlay lays it. Returns the
    root laid, or None when there is none: the rerun then runs the tree's own copies, as the head did."""
    root = stable_root(given)
    if root is not None:
        overlay(root, tree)
    return root


def owned_edits(root: Path, tree: Path, changed: list[str], base: str | None = None) -> list[tuple[str, str]]:
    """[(rel, why)] for each CHANGED path the overlay would silently replace in TREE: one ci-stable (ROOT) owns under
    tests/ or scripts/ci/, whose bytes in TREE differ from ci-stable's, unless its exact bytes are staged (the overlay
    keeps those). A path TREE deleted, or ci-stable does not carry, or infra-only.txt leaves out, is not named."""
    private = root / "infra-only.txt"
    excluded = {line for raw in private.read_text().splitlines()
                if (line := raw.strip()) and not line.startswith("#")} if private.is_file() else set()
    relevant = [rel for rel in sorted(set(changed))
                if (rel.startswith("tests/") or rel.startswith("scripts/ci/")) and rel not in excluded]
    if not relevant:
        return []
    read = tree_reader(tree)
    relevant_tests = {rel for rel in relevant if rel.startswith("tests/")}
    matches: set[str] = set()
    if relevant_tests:
        inventory = staged_copies(root / STAGED)
        subset = {rel: copies for rel, copies in inventory.items() if rel in relevant_tests}
        if subset:
            resolved_base = resolve_base(tree, base)
            matches = {rel for rel, _ in _staged_matches(subset, read, tree, resolved_base)}
    return replaced(root, read, relevant, matches)


def replaced(root: Path, read, changed: list[str], matches: set[str], *,
             copies: dict[str, dict[Path, str]] | None = None) -> list[tuple[str, str]]:
    """owned_edits for any reader (a tree or a commit), given the staged MATCHES the lay keeps."""
    excluded = _excluded_paths(root)
    out = []
    for rel in sorted(set(changed)):
        if not (rel.startswith("tests/") or rel.startswith("scripts/ci/")) or rel in excluded or rel in matches:
            continue
        src = root / rel
        mine = read(rel)
        if mine is None or not src.is_file() or src.is_symlink() or src.read_bytes() == mine:
            continue
        if rel.startswith("tests/"):
            # Only diagnostics need this inventory. Read it once per pass,
            # and skip the scan entirely when there are no rejected tests.
            if copies is None:
                copies = staged_copies(root / STAGED)
            reason = "restage" if copies.get(rel) else "stage"
        else:
            reason = "infra"
        out.append((rel, reason))
    return out


def staging_steps(findings: list[tuple[str, str]], pr: str = "PR") -> str:
    """The exact cmux-infra step for each finding of owned_edits (RFD 0284: a cmux pull request cannot bless its own
    test or script; cmux-infra holds the bytes)."""
    lines = []
    staged = [rel for rel, why in findings if why in ("stage", "restage")]
    for rel, why in findings:
        if why == "stage":
            lines.append(f"  {rel}: ci-stable's copy replaces yours at land gates and in every cmux job")
        elif why == "restage":
            lines.append(f"  {rel}: no staged copy of it is these bytes or merges onto this base to them; if you "
                         f"staged it, your edit moved after (cmux#82009): restage it")
        else:
            lines.append(f"  {rel}: cmux-infra owns it; your edit is replaced by ci-stable's copy")
    if staged:
        lines.append(f"to run your tests/ edits, stage them with this one line in a cmux-infra checkout:\n"
                     f"    python3 cmux/scripts/ci/staged_tests.py stage --pr {pr} --open\n"
                     f"  merge that cmux-infra pull request, wait for ci-stable to carry it (publish_stable), "
                     f"then rerun")
    if len(staged) != len(findings):
        lines.append("scripts/ci files: make the same edit in cmux-infra cmux/scripts/ci/ (a cmux pull request cannot change them)")
    return "\n".join(lines)


def laid_infra_sha(root: Path) -> str | None:
    """The cmux-infra commit the ci-stable checkout ROOT was published from (its .cmux-infra-sha), or None."""
    p = root / ".cmux-infra-sha"
    try:
        value = p.read_text(errors="replace").strip() if p.is_file() and not p.is_symlink() else ""
    except OSError:
        return None
    return value if FULL_SHA.fullmatch(value) else None


def stale_errors(findings: list[tuple[str, str]], pr: str = "PR", laid: str | None = None) -> list[str]:
    """One GitHub ::error:: line per finding of replaced(), for the job that runs changed tests (keep
    --changed-file): the lay put ci-stable's copy where the pull request's edit should run. The step comes first and
    the only pull request number is this one: cmux#79461's 308-character line, step last, read as "--pr 7946" when
    cut at 300, and a hardcoded cmux#82289 (the incident of the docstring above) read as the culprit.

    LAID (laid_infra_sha) names the cmux-infra commit the laid ci-stable carries: a staging merged after it is not
    in this job's tree until publish_stable moves ci-infra/stable, and the fix then is a rerun, not a restage.
    cmux#83927 run 49435893523 attempt 3 (2026-12-15 06:34Z): cmux-infra#8570 staged the head's exact bytes, but
    ci-infra/stable was still cmux-infra 4d8b62a1 (01:51Z, ci-stable frozen on base reds) until 06:41Z, and the job
    said "your edit moved after staging", which sent a restage of bytes already staged."""
    step = f"python3 cmux/scripts/ci/staged_tests.py stage --pr {pr} --open"
    lag = (f" This job laid ci-stable at cmux-infra {laid[:12]}: if your staging merged after that commit, ci-stable "
           f"has not carried it yet; rerun once ci-infra/stable moves, do not restage.") if laid else ""
    out = []
    for rel, why in findings:
        if why == "restage":
            text = (f"{rel}: staged copy stale, restage. In a cmux-infra checkout at main: {step} . cmux-infra "
                    f"staged other bytes of this test (your edit moved after staging), so this job would run "
                    f"ci-stable's copy, not your edit.{lag}")
        elif why == "stage":
            text = (f"{rel}: not staged. In a cmux-infra checkout at main: {step} . ci-stable's copy replaces your "
                    f"edit in every cmux job (RFD 0284), so this job would run that copy, not your edit.{lag}")
        else:
            text = f"{rel}: cmux-infra owns it; ci-stable's copy replaces your edit. Make it in cmux-infra cmux/scripts/ci/"
        out.append(f"::error file={rel}::{text}")
    return out


def check(root: Path, tree: Path, changed: list[str], pr: str = "PR", base: str | None = None) -> int:
    """1 and the exact steps when a changed path would be replaced (owned_edits), else 0."""
    findings = owned_edits(root, tree, changed, base)
    if not findings:
        print(f"staged_tests: none of {len(changed)} changed path(s) is replaced by the ci-stable overlay")
        return 0
    print(f"staged_tests: {len(findings)} changed file(s) the ci-stable overlay replaces with other bytes, so land gates "
          f"will not run your edit:\n{staging_steps(findings, pr)}")
    return 1


def gh_json(*args: str):
    p = run_bounded(["gh", "api", *args], capture_output=True, text=True, timeout=300)
    if p.returncode:
        raise SystemExit(f"staged_tests: gh api {' '.join(args)}: {p.stderr.strip()[-400:]}")
    return json.loads(p.stdout or "null")


def merge_parent(repo: str, details: dict) -> str | None:
    """The base commit of GitHub's merge of the head onto the base branch, when that merge is current (mergeable and
    its second parent is the head), else None."""
    merge, head = details.get("merge_commit_sha"), details["head"]["sha"]
    if details.get("mergeable") is not True or not merge:
        return None
    try:
        parents = [p["sha"] for p in gh_json(f"repos/{repo}/git/commits/{merge}").get("parents", [])]
    except SystemExit:
        return None
    return parents[0] if len(parents) == 2 and parents[1] == head and FULL_SHA.fullmatch(parents[0]) else None


def merge_blob_oid(entry: dict) -> str | None:
    """Return a contents response's blob SHA when GitHub did not inline the file."""
    encoding = entry.get("encoding")
    oid = entry.get("sha")
    return oid if encoding in {"base64", "none"} and isinstance(oid, str) and FULL_SHA.fullmatch(oid) else None


def pr_test_versions(repo: str, pr: int, infra: Path | None = None) -> tuple[str, str | None, dict[str, bytes]]:
    """(head sha, base sha, changed test bytes); with infra, read only guarded tests that differ from its copy.
    The bytes are those of GitHub's merge commit (the head merged onto the base branch, what the land gate runs) and
    the base its first parent when that merge is current; else the head's bytes and the merge base of head and base."""
    details = gh_json(f"repos/{repo}/pulls/{pr}")
    head = details["head"]["sha"]
    pages = gh_json("--paginate", "--slurp", f"repos/{repo}/pulls/{pr}/files?per_page=100")
    out = {}
    blobs = {}
    for page in pages:
        for f in page:
            name = f["filename"]
            if not name.startswith("tests/") or f.get("status") == "removed":
                continue
            if infra is not None:
                guarded = infra / "cmux" / name
                if not guarded.is_file():
                    continue
                # GitHub's changed-file sha identifies the blob, not its raw SHA-1.
                data = guarded.read_bytes()
                oid = git_blob_sha1(data)
                if oid == f["sha"]:
                    continue
            out[name] = f["sha"]
    if not out:
        return head, None, {}
    base = merge_parent(repo, details)
    if base is not None:
        merge = details["merge_commit_sha"]
        try:
            entries = {name: gh_json(f"repos/{repo}/contents/{name}?ref={merge}") for name in out}
            oids = {name: merge_blob_oid(entry) for name, entry in entries.items()}
            if all(oid is not None for oid in oids.values()):
                out = oids
            else:
                base = None
        except SystemExit:
            base = None
    if base is None:
        base_sha = (details.get("base") or {}).get("sha")
        try:
            found = (gh_json(f"repos/{repo}/compare/{base_sha}...{head}")["merge_base_commit"]["sha"]
                     if base_sha else None)
        except (SystemExit, KeyError, TypeError):
            found = None
        base = found if found and FULL_SHA.fullmatch(found) else None
    for name, oid in out.items():
        if oid not in blobs:
            blob = gh_json(f"repos/{repo}/git/blobs/{oid}")
            blobs[oid] = base64.b64decode(blob["content"])
        out[name] = blobs[oid]
    return head, base, out


def local_test_versions(cmux: Path, rev: str = "HEAD", base_ref: str = "origin/feat-cmux-next",
                        infra: Path | None = None) -> tuple[str, str, dict[str, bytes]]:
    """(rev's commit, its merge base with BASE_REF, the tests/ files rev changes against that merge base and their bytes
    at rev): pr_test_versions for a local cmux checkout whose edit is not pushed yet. With INFRA, only tests cmux/tests
    carries with other bytes."""
    def out(*args: str) -> bytes:
        p = run_bounded(["git", "-C", str(cmux), *args], capture_output=True, timeout=120,
                        env={**os.environ, "GIT_TERMINAL_PROMPT": "0"})
        if p.returncode:
            raise SystemExit(f"staged_tests: git {' '.join(args)} in {cmux}: {p.stderr.decode(errors='replace').strip()[-400:]}")
        return p.stdout
    head = out("rev-parse", "--verify", f"{rev}^{{commit}}").decode().strip()
    base = out("merge-base", base_ref, head).decode().strip()
    if not FULL_SHA.fullmatch(head) or not FULL_SHA.fullmatch(base):
        raise SystemExit(f"staged_tests: {cmux}: no commit for {rev} or no merge base with {base_ref}")
    names = out("diff", "--name-only", "--no-renames", "--diff-filter=AM", "-z", base, head, "--", "tests").decode()
    versions = {}
    for name in sorted(n for n in names.split("\0") if n):
        if "__pycache__" in name:
            continue
        data = out("cat-file", "blob", f"{head}:{name}")
        if infra is not None:
            guarded = infra / "cmux" / name
            if not guarded.is_file() or guarded.read_bytes() == data:
                continue
        versions[name] = data
    return head, base, versions


def stage(infra: Path, versions: dict[str, bytes], pr: int | None = None, base: str | None = None) -> list[str]:
    """Write each guarded test (one cmux/tests carries) whose PR bytes differ from it to cmux/staged/tests.
    Several pull requests may edit the same test: with PR, bytes already staged for it are left alone, a path with no
    staged copy gets the primary tests/X, and otherwise PR's own tests/X.pr-N.staged (replaced on a restage), so
    another pull request's copy is never overwritten. BASE, the commit the bytes were made against, goes beside each
    written copy (tests/X.base); bytes already staged with no base or another base get BASE recorded."""
    if base is not None and not FULL_SHA.fullmatch(base):
        raise ValueError(f"staged_tests: not a full commit sha: {base!r}")
    wrote = []
    for rel, data in sorted(versions.items()):
        guarded = infra / "cmux" / rel
        if not guarded.is_file() or guarded.read_bytes() == data:
            continue
        root = infra / "cmux" / STAGED
        copies = staged_copies(root).get(rel, {})
        dest = root / rel
        same = [f for f, d in copies.items() if d == sha256(data)]
        if pr is not None and same:
            if base is None or any(staged_base(f) == base for f in same):
                continue
            dest = same[0]
        elif pr is not None and copies:
            dest = root / variant_path(rel, f"pr-{pr}")
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(data)
        if base is not None:
            base_path(dest).write_text(base + "\n")
        else:
            base_path(dest).unlink(missing_ok=True)
        wrote.append(str(dest.relative_to(infra / "cmux" / STAGED)))
    return wrote


LINTS = "tools/ws_check_lints.py"  # the infra lints a promoted copy must pass: ws-check's, run on the checkout's change
LINT_BUDGET_S = 900


def infra_lints(infra: Path) -> str | None:
    """None when the infra lints (tools/ws_check_lints.py, run on INFRA's uncommitted change) pass or INFRA has none;
    else their output's tail. Any non-zero exit refuses: a run that finished nothing is not a pass."""
    script = infra / LINTS
    if not script.is_file():
        return None
    try:
        p = run_bounded([sys.executable, "-I", str(script), "--base", "origin/main"], cwd=infra, capture_output=True,
                        text=True, timeout=LINT_BUDGET_S)
    except subprocess.TimeoutExpired:
        return f"infra lints did not finish in {LINT_BUDGET_S} s"
    return None if p.returncode == 0 else ((p.stdout or "") + (p.stderr or ""))[-3000:]


def promote(infra: Path, cmux: Path, lints=None, refused: list | None = None) -> list[str]:
    """Move each staged copy whose bytes cmux now holds over cmux/tests and drop every staged copy of that test with
    those bytes; copies with other bytes stay for their pull requests (they restage after rebasing).

    cmux/tests/X is judged by infra's lints, and cmux's bytes were written for cmux's contract: cmux-infra#9735
    promoted 58 copies at once and main's `lints 2 of 4` went red on test_serve_forever_poll (four copies with a
    default serve_forever poll; cmux-infra#9758 fixed one more for test_isolated_imports). So with LINTS (a callable
    (infra) -> None or the failure text; main passes infra_lints) the promotion is written and judged; a red one is
    undone and its copy stays staged: all of it when the batch is green, else file by file, each refused one appended
    to REFUSED as (rel, why). A copy that fails infra's lints stays staged until its bytes pass them."""
    root = infra / "cmux" / STAGED
    read = tree_reader(cmux)

    def apply(rel: str):
        """Write cmux's REL over infra's and drop the landed staged copies; return the undo."""
        data = read(rel)
        digest = sha256(data)
        target = infra / "cmux" / rel
        was = target.read_bytes() if target.is_file() else None
        dropped = []
        for f, d in staged_copies(root)[rel].items():
            if d == digest:
                dropped.append((f, f.read_bytes(), base_path(f).read_bytes() if base_path(f).is_file() else None))
        target.write_bytes(data)
        for f, _, _ in dropped:
            f.unlink()
            base_path(f).unlink(missing_ok=True)

        def undo() -> None:
            if was is None:
                target.unlink(missing_ok=True)
            else:
                target.write_bytes(was)
            for f, blob, base in dropped:
                f.parent.mkdir(parents=True, exist_ok=True)
                f.write_bytes(blob)
                if base is not None:
                    base_path(f).write_bytes(base)
        return undo

    undos = {rel: apply(rel) for rel in kept(root, read)}
    done = list(undos)
    if lints is not None and done and lints(infra) is not None:
        for undo in undos.values():
            undo()
        done = []
        for rel in undos:
            undos[rel] = apply(rel)
            why = lints(infra)
            if why is None:
                done.append(rel)
            else:
                undos[rel]()
                if refused is not None:
                    refused.append((rel, why))
    for d in sorted([*(p for p in root.rglob("*") if p.is_dir()), root], reverse=True) if root.is_dir() else []:
        if not any(d.iterdir()):
            d.rmdir()
    return done


def open_branch(pr: int, head: str) -> str:
    """The branch `stage --open` pushes: one per head, under lane/, the one prefix every agent host may push (the
    lane push guard refused stage/cmux-N-HEAD8 on an agent host, 2026-12-14, cmux-infra#7945)."""
    return f"lane/stage-cmux-{pr}-{head[:8]}"


def run(cmd: list[str], cwd: Path) -> None:
    p = run_bounded(cmd, cwd=cwd, timeout=600)
    if p.returncode:
        raise SystemExit(f"staged_tests: {' '.join(cmd)} exited {p.returncode}")


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    k = sub.add_parser("keep")
    k.add_argument("--root", type=Path, required=True)
    src = k.add_mutually_exclusive_group(required=True)
    src.add_argument("--git-sha")
    src.add_argument("--tree", type=Path)
    k.add_argument("--git-dir", type=Path, help="the repository --git-sha is read in (default --root)")
    k.add_argument("--changed-file", type=Path,
                   help="the paths the pull request changed: exit 1 naming each one the lay still replaces")
    k.add_argument("--pr", default=os.environ.get("CMUX_PR_NUMBER") or os.environ.get("PR_NUMBER") or "PR")
    o = sub.add_parser("overlay")
    o.add_argument("--root", type=Path, required=True)
    o.add_argument("--tree", type=Path, required=True)
    o.add_argument("--base", help="the land's base commit (trusted): staged copies rebased onto it are kept too")
    o.add_argument("--check-changed-file", type=Path,
                   help="also check these changed paths before overlaying, exiting 1 without copying on owned edits")
    o.add_argument("--pr", default=os.environ.get("CMUX_PR_NUMBER") or os.environ.get("PR_NUMBER") or "PR")
    c = sub.add_parser("check")
    c.add_argument("--root", type=Path, required=True)
    c.add_argument("--tree", type=Path, required=True)
    c.add_argument("--changed", nargs="*", default=[], help="cmux paths the pull request changed")
    c.add_argument("--changed-file", type=Path, help="a file of changed paths, one per line")
    c.add_argument("--pr", default=os.environ.get("CMUX_PR_NUMBER") or os.environ.get("PR_NUMBER") or "PR")
    c.add_argument("--base", help="the land's base commit (trusted): staged copies rebased onto it are kept too")
    s = sub.add_parser("stage")
    s.add_argument("--pr", type=int, required=True)
    s.add_argument("--repo", default="manaflow-ai/cmux")
    s.add_argument("--infra", type=Path, default=Path("."))
    s.add_argument("--open", action="store_true")
    s.add_argument("--from-checkout", type=Path,
                   help="a local cmux checkout whose unpushed test edits to stage (the CI-copy guard refuses the push)")
    s.add_argument("--rev", default="HEAD", help="with --from-checkout: the commit to stage (default HEAD)")
    s.add_argument("--base-ref", default="origin/feat-cmux-next",
                   help="with --from-checkout: the base branch ref the merge base is taken with")
    p = sub.add_parser("promote")
    p.add_argument("--cmux", type=Path, required=True)
    p.add_argument("--infra", type=Path, default=Path("."))
    p.add_argument("--no-lints", action="store_true", help="skip infra's lints on the promoted copies (not for landing)")
    a = ap.parse_args(argv)
    if a.cmd == "overlay":
        if a.check_changed_file is not None:
            changed = [c.strip() for c in a.check_changed_file.read_text().split("\n") if c.strip()]
            return check_and_overlay(a.root, a.tree, changed, a.pr, a.base)
        overlay(a.root, a.tree, a.base)
        return 0
    if a.cmd == "check":
        changed = list(a.changed) + (a.changed_file.read_text().split("\n") if a.changed_file else [])
        return check(a.root, a.tree.resolve(), [c.strip() for c in changed if c.strip()], a.pr, a.base)
    if a.cmd == "keep":
        read = git_reader(a.git_dir or a.root, a.git_sha) if a.git_sha else tree_reader(a.tree)
        inventory = staged_copies(a.root / STAGED)
        read_many = (lambda _paths: git_keep_read_many(a.git_dir or a.root, a.git_sha, inventory)) if a.git_sha else None
        rels = keep(a.root, read, inventory=inventory, read_many=read_many)
        print(f"staged_tests: {len(rels)} staged test(s) kept as the tree has them; "
              f"{len(inventory)} staged in all")
        if a.changed_file is None:
            return 0
        # keep lays tests only; a scripts/ci edit is ci_copy_guard's and check's to name, not this job's.
        changed = [c.strip() for c in a.changed_file.read_text().split("\n") if c.strip().startswith("tests/")]
        findings = replaced(a.root, read, changed, set(rels))
        for line in stale_errors(findings, a.pr, laid_infra_sha(a.root)):
            print(line)
        return 1 if findings else 0
    infra = a.infra.resolve()
    if not (infra / "cmux" / "guards.txt").exists():
        print(f"staged_tests: {infra} is not a cmux-infra checkout (no cmux/guards.txt)", file=sys.stderr)
        return 2
    if a.cmd == "promote":
        refused: list[tuple[str, str]] = []
        done = promote(infra, a.cmux.resolve(), None if a.no_lints else infra_lints, refused)
        print(f"staged_tests: promoted {len(done)}: {done}")
        for rel, why in refused:
            print(f"::error file={rel}::not promoted: infra's lints fail on cmux's bytes of it; it stays staged. "
                  f"Make the bytes pass them (in cmux, then restage).\n{why}")
        return 1 if refused else 0
    if a.from_checkout is not None:
        head, base, versions = local_test_versions(a.from_checkout.resolve(), a.rev, a.base_ref, infra)
    else:
        head, base, versions = pr_test_versions(a.repo, a.pr, infra)
    wrote = stage(infra, versions, a.pr, base)
    if not wrote:
        print(f"staged_tests: {a.repo}#{a.pr} changes no guarded test to new bytes; nothing to stage")
        return 0
    print(f"staged_tests: staged {len(wrote)} test(s) of {a.repo}#{a.pr} at {head[:12]} "
          f"(base {base[:12] if base else 'unrecorded'}): {wrote}")
    if a.open:
        # One branch per head: a restage after a push opens a fresh pull request, never collides with a merged one.
        branch = open_branch(a.pr, head)
        run(["git", "switch", "-C", branch], infra)
        paths = [p for r in wrote for p in (f"cmux/{STAGED}/{r}", f"cmux/{STAGED}/{r}{BASE_SUFFIX}")
                 if (infra / p).is_file()]
        run(["git", "add", "--", *paths], infra)
        run(["git", "commit", "-q", "-m", f"cmux/staged: {a.repo}#{a.pr}'s guarded test edits at {head[:12]}"], infra)
        run(["git", "push", "-q", "-u", "origin", branch], infra)
        body = (f"Stages the guarded test edits of {a.repo}#{a.pr} (head {head}), so its own versions run in cmux CI "
                f"(cmux/scripts/ci/staged_tests.py). Each file is the PR's bytes merged onto base "
                f"{base or 'unrecorded'}; review it against cmux/tests:\n\n" + "".join(f"- `{r}`\n" for r in wrote))
        run(["gh", "pr", "create", "--head", branch, "--title",
             f"cmux/staged: stage {a.repo}#{a.pr}'s guarded test edits at {head[:8]}", "--body", body], infra)
    return 0


if __name__ == "__main__":
    sys.exit(main())

