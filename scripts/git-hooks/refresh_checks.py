#!/usr/bin/env python3
"""Refresh the clone's installed cmux-next checks from the fetched feat-cmux-next before a push to manaflow-ai/cmux.

The pre-push gate runs the copy of scripts/cmux-next that install-git-hooks.sh put in the clone's hook folder
(cmux-next-checks, a link to a versioned copy). post-merge reinstalls it only in a checkout fast-forwarded to
exactly feat-cmux-next, and agents fetch and rebase in worktrees, so their copy stayed at the last pull: the
per-symbol compile trailer rule (2026-10-28) landed and no agent's push ran it. So pre-push runs this first.

It refreshes on a push of any ref (a branch or a tag), not only of feat-cmux-next: agents push feature branches and
almost never feat-cmux-next, so a refresh tied to that branch never reached their pushes. On 2026-12-02 the gate fix
#72925 (SwiftLint run with Xcode's DEVELOPER_DIR when xcode-select names the Command Line Tools) landed, and
feature-branch pushes from a clone whose copy predated it went on passing with SwiftLint crashed and unjudged. The
pushed commits are never where a copy comes from: only the fetched feat-cmux-next is.

On a push of any ref to the canonical manaflow-ai/cmux remote, when what the copy is made from (every path
scripts/git-hooks/checks-copy-inputs lists, read at the fetched refs/remotes/<remote>/feat-cmux-next of a remote
with the canonical URL) differs from what the installed copy was made from (its .source stamp), and the stamp's
commit does not already contain that commit, this writes a new copy from that commit's blobs, never from the
working tree, and points the link at it with one rename (the installer's scheme: a running gate holds its copy
through a shared flock on .in-use). It also refreshes the gate entry point and its git helper in the hook folder.
It never refuses a push: on any error the push runs the copy it has.

The stamp is "<commit> <digest>", the digest a hash of the (source, destination) pairs the copy was made of, each
with the blob it copies (stamp_of). The installer copies through this file too (--install-copy): one function
(copy_pairs) turns the list into the pairs, both copy exactly those pairs, and each stamps from the pairs it copied
and writes them into the copy as .pairs, so a file can never be copied without being stamped. It used to be the
scripts/cmux-next tree alone, so a feat-cmux-next that changed only tests/workflow_jobs.py, which the copy also
carries, never reached an installed hook (Codex on #40894).

An install stamps its HEAD only when the fetched feat-cmux-next contains it (reviewed); any other install, from a
dirty tree or from a commit of a branch's own, is stamped "worktree", which the next push replaces. It used to stamp
any clean HEAD, and a copy whose commit contains the fetched feat-cmux-next is kept (never back to an older rule), so
setup.sh in a worktree whose branch changed a check on top of feat-cmux-next kept that branch's own checks judging its
pushes until feat-cmux-next moved (review of #73074).

Every entry is confined (Codex on #40894, F1): a source must stay in the repository and a destination in the copy.
parse_inputs refuses an empty, absolute or `..` path in the list itself, and confine_pairs, which the install, a
refresh and post-merge (--sources) all go through before they write anything, resolves each through its symlinks
(realpath) and refuses one that lands outside. A refusal names the entry and the rule it broke and writes nothing.
"""
from __future__ import annotations

import argparse
import ctypes
import fcntl
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from collections.abc import Iterable
from pathlib import Path

CANONICAL = (
    "git@github.com:manaflow-ai/cmux.git",
    "ssh://git@github.com/manaflow-ai/cmux.git",
    "https://github.com/manaflow-ai/cmux.git",
    "https://github.com/manaflow-ai/cmux",
)
BRANCH = "feat-cmux-next"
OVERLAY_MARKER = "scripts/ci-infra-overlay"
OVERLAY_BRANCH = "ci-infra/stable"
OVERLAY_REF = "refs/cmux/ci-infra/stable"
CHECKS = "cmux-next-checks"
INPUTS = "scripts/git-hooks/checks-copy-inputs"  # what the copy is made from: the installer's list and this one's
STAMP = ".source"  # "<commit> <digest of the copied pairs>" of the copy, or "worktree" for an unreviewed install
PAIRS = ".pairs"  # the copy's (source, destination) pairs, as the install or refresh copied them
ENTRY_POINTS = {"prepush-gate.py": "cmux_next_prepush_gate.py", "git_batch.py": "git_batch.py",
                "github_release_download.py": "github_release_download.py", "deadline_http.py": "deadline_http.py"}


def git(repo: Path, *args: str, check: bool = True, data: bytes | None = None) -> bytes:
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    # DATA goes through a file, never `input=`: on a Mac short of pipe memory a write into a pipe blocks in the
    # kernel, where `timeout` never runs; pushes hung here for up to an hour on 2026-10-28 (git_batch.py).
    with tempfile.TemporaryFile() as stdin:
        if data is not None:
            stdin.write(data)
            stdin.seek(0)
        result = subprocess.run(["git", "-C", str(repo), *args], stdin=stdin, capture_output=True, env=env, timeout=60)
    if check and result.returncode != 0:
        raise RuntimeError(f"git {' '.join(args[:2])} failed: {result.stderr.decode(errors='replace').strip()[:200]}")
    return result.stdout if result.returncode == 0 else b""


def trusted_commit(repo: Path) -> str | None:
    """The fetched feat-cmux-next of the first remote with the canonical URL, or None."""
    for remote in git(repo, "remote").decode().split():
        url = git(repo, "remote", "get-url", remote, check=False).decode().strip()
        if url in CANONICAL:
            sha = git(repo, "rev-parse", "--verify", "-q", f"refs/remotes/{remote}/{BRANCH}^{{commit}}",
                      check=False).decode().strip()
            if sha:
                return sha
    return None


def reviewed(repo: Path, commit: str) -> bool:
    """True when a fetched feat-cmux-next of a remote with the canonical URL contains COMMIT: a commit of the reviewed
    branch, not one of a branch's own on top of it or beside it, nor one of a clone with no canonical remote. Any such
    remote, as post-merge accepts, not only the first (trusted_commit): of two fetched at different times, an install at
    the newer one's is kept, never sent back to the older one. A git error is False: the install is then stamped
    "worktree", and the next push replaces it, which never fails an install."""
    try:
        for remote in git(repo, "remote").decode().split():
            url = git(repo, "remote", "get-url", remote, check=False).decode().strip()
            if url in CANONICAL and ok(repo, "merge-base", "--is-ancestor", commit, f"refs/remotes/{remote}/{BRANCH}"):
                return True
        return False
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError):
        return False


class UnsafeCopyInput(ValueError):
    """An INPUTS entry whose source would leave the repository or whose destination would leave the checks copy."""


ARROW = re.compile(r"(?:^|\s)->(?:\s|$)")  # `source -> destination`; a bare `-> x` or `x ->` has an empty side


def unsafe_relative(value: str) -> str | None:
    """Why VALUE is not a plain relative path below its root, or None: it is empty, absolute, or has a `..`, `.` or
    empty component (a folder's one trailing / aside)."""
    if not value:
        return "is empty"
    if value.startswith("/") or os.path.isabs(value):
        return "is an absolute path"
    parts = value[:-1].split("/") if value.endswith("/") else value.split("/")
    if ".." in parts:
        return "has a .. component"
    if any(part in ("", ".") for part in parts):
        return "has an empty or . component"
    return None


def entry_text(source: str, destination: str | None) -> str:
    return source if destination is None else f"{source} -> {destination}"


def refuse(entry: str, role: str, value: str, rule: str) -> UnsafeCopyInput:
    return UnsafeCopyInput(f'{INPUTS} entry "{entry}": its {role} {value!r} {rule}; nothing was copied')


def parse_inputs(text: str) -> list[tuple[str, str | None]]:
    """The entries of a checks-copy-inputs file: (source, destination), destination None for "its own name" (a file)
    or "its path under the folder" (a folder, ending in /). `source -> destination` installs under another name.
    An empty, absolute or `..` source or destination is refused (UnsafeCopyInput), whoever reads the list."""
    out = []
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        sides = ARROW.split(line, maxsplit=1)
        source, destination = sides[0].strip(), (sides[1].strip() if len(sides) == 2 else None)
        for role, value in (("source", source), ("destination", destination)):
            rule = None if value is None else unsafe_relative(value)
            if rule:
                raise refuse(line, role, value, rule)
        out.append((source, destination))
    return out


def confined(root: Path, relative: str, entry: str, role: str) -> Path:
    """ROOT/RELATIVE with every symlink resolved (realpath), refused (UnsafeCopyInput) unless it stays under ROOT."""
    rule = unsafe_relative(relative)
    if rule:
        raise refuse(entry, role, relative, rule)
    base = Path(os.path.realpath(root))
    resolved = Path(os.path.realpath(base / relative))
    if resolved != base and base not in resolved.parents:
        where = "the repository" if role == "source" else "the checks copy"
        raise refuse(entry, role, relative, f"resolves outside {where} through a symlink (to {resolved})")
    return resolved


def confine_sources(repo: Path, inputs: list[tuple[str, str | None]]) -> None:
    """Refuse an entry whose source, resolved in the checkout, leaves REPO (a symlinked folder or file out of it)."""
    for source, destination in inputs:
        confined(repo, source, entry_text(source, destination), "source")


def confine_pairs(repo: Path, stage: Path, inputs: list[tuple[str, str | None]],
                  pairs: list[tuple[str, str]]) -> list[tuple[Path, Path]]:
    """The one gate every copy through INPUTS passes before it writes: each entry's source and each pair's source
    resolved under REPO, each pair's destination resolved under STAGE (which need not exist yet), or UnsafeCopyInput
    naming the entry and the rule. Returns (source path, destination path) per pair, both resolved."""
    confine_sources(repo, inputs)
    out = []
    for source, destination in pairs:
        owner = next((entry_text(s, d) for s, d in inputs
                      if (s == source and (d or Path(s).name) == destination)
                      or (s.endswith("/") and source.startswith(s))), source)
        entry = f"{owner} (copies {source} -> {destination})"
        out.append((confined(repo, source, entry, "source"), confined(stage, destination, entry, "destination")))
    return out


def read_inputs(text: bytes | str | None) -> list[tuple[str, str | None]] | None:
    if not text:
        return None
    return parse_inputs(text.decode() if isinstance(text, bytes) else text)


def inputs_at(repo: Path, commit: str) -> list[tuple[str, str | None]] | None:
    """The INPUTS entries at COMMIT, or None for a commit from before the list."""
    return read_inputs(git(repo, "cat-file", "blob", f"{commit}:{INPUTS}", check=False))


def wanted(relative: str) -> bool:
    """The selection in a listed folder: its own files, and lint/ and arch_rules/ below it."""
    return "/" not in relative or relative.startswith(("lint/", "arch_rules/"))


def copy_pairs(inputs: list[tuple[str, str | None]], present: Iterable[str]) -> list[tuple[str, str]]:
    """(source, destination in the copy) of every file the copy is made from, given the PRESENT repository paths: a
    folder entry's selected files at their path under it (or under its destination folder), a file entry under its
    destination (its own name by default) when present. The installer copies exactly these pairs, a refresh copies
    exactly these pairs at its commit, and the stamp is a digest of them (stamp_of)."""
    present = sorted(set(present))
    out: list[tuple[str, str]] = []
    for source, destination in inputs:
        if source.endswith("/"):
            prefix = (destination or "").strip("/")
            for path in present:
                relative = path[len(source):]
                if path.startswith(source) and relative and wanted(relative):
                    out.append((path, f"{prefix}/{relative}" if prefix else relative))
        elif source in present:
            out.append((source, destination or Path(source).name))
    return out


def tree_entries(repo: Path, commit: str, inputs: list[tuple[str, str | None]]) -> dict[str, tuple[str, str]]:
    """path -> (mode, blob id) of every blob under the INPUTS sources at COMMIT."""
    out = {}
    listing = git(repo, "ls-tree", "-r", "-z", "--full-tree", commit, "--",
                  *(source.rstrip("/") for source, _ in inputs))
    for row in listing.split(b"\0"):
        if not row:
            continue
        meta, _, path = row.decode().partition("\t")
        mode, kind, oid = meta.split(" ")
        if kind == "blob" and mode in ("100644", "100755"):
            out[path] = (mode, oid)
    return out


def overlay_entries(repo: Path, sources: list[str], *, update: bool = False) -> dict[str, tuple[str, str]]:
    """Read regular files from the canonical overlay. Keep fetched objects outside the checkout."""
    if not sources:
        return {}
    ref = git(repo, "rev-parse", "--verify", "-q", f"{OVERLAY_REF}^{{commit}}", check=False).decode().strip()
    if not ref and not update:
        for remote in git(repo, "remote").decode().split():
            if git(repo, "remote", "get-url", remote, check=False).decode().strip() not in CANONICAL:
                continue
            ref = git(repo, "rev-parse", "--verify", "-q", f"refs/remotes/{remote}/{OVERLAY_BRANCH}^{{commit}}",
                      check=False).decode().strip()
            if ref:
                break
    if not ref or update:
        git(repo, "fetch", "--no-tags", "--no-recurse-submodules", "--no-write-fetch-head", CANONICAL[2],
            f"+refs/heads/{OVERLAY_BRANCH}:{OVERLAY_REF}")
        ref = git(repo, "rev-parse", "--verify", f"{OVERLAY_REF}^{{commit}}").decode().strip()
    entries = tree_entries(repo, ref, [(source, None) for source in sources])
    missing = sorted(set(sources) - entries.keys())
    if missing:
        raise RuntimeError(f"{OVERLAY_BRANCH} {ref[:12]} is missing: {', '.join(missing)}")
    return entries


def checks_overlay_sources(inputs: list[tuple[str, str | None]]) -> list[str]:
    return [source for source, _ in inputs if source.startswith("scripts/ci/")]


def checks_entries(repo: Path, commit: str, inputs: list[tuple[str, str | None]]) -> dict[str, tuple[str, str]]:
    entries = tree_entries(repo, commit, inputs)
    if ok(repo, "cat-file", "-e", f"{commit}:{OVERLAY_MARKER}"):
        entries.update(overlay_entries(repo, checks_overlay_sources(inputs)))
    return entries


def stamp_of(commit: str, pairs: list[tuple[str, str]], entries: dict[str, tuple[str, str]]) -> str:
    """The .source stamp of a copy of PAIRS made from COMMIT: the commit and a digest of each pair with the blob it
    copies, so a change to any copied file, a new file, a removed one or a new destination changes it."""
    lines = sorted(f"{destination}\t{source}\t{' '.join(entries.get(source, ('-', '-')))}\n"
                   for source, destination in pairs)
    return f"{commit} {hashlib.sha256(''.join(lines).encode()).hexdigest()}"


def pairs_text(pairs: list[tuple[str, str]]) -> str:
    """The copy's .pairs file: what it was made from, `source<TAB>destination` per line, for any check or repair."""
    return "".join(f"{source}\t{destination}\n" for source, destination in pairs)


_CLONEFILE = None  # libc clonefile(2) on macOS, looked up once (False: none)
FICLONE = 0x40049409  # Linux ioctl: share the source's extents (btrfs, xfs)


def clone_file(source: Path, destination: Path) -> None:
    """Copy SOURCE to DESTINATION as shutil.copy2 does, sharing SOURCE's disk blocks where the file system can: an
    APFS clone (clonefile) on macOS, a reflink (FICLONE) on Linux, a plain copy elsewhere. Every install wrote a full
    copy of the checks (1,274 files, 23 MB) into each clone's hook folder, and every prepush-gate test fixture installs
    one, so a test run wrote hundreds of them and filled a Mac's disk (2026-12-11). A clone is
    copy-on-write, never a hardlink: a later edit of the checkout's file never reaches the trusted copy."""
    global _CLONEFILE
    if sys.platform == "darwin":
        if _CLONEFILE is None:
            try:
                _CLONEFILE = ctypes.CDLL(None, use_errno=True).clonefile
                _CLONEFILE.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint32]
            except (AttributeError, OSError):
                _CLONEFILE = False
        if _CLONEFILE and _CLONEFILE(os.fsencode(source), os.fsencode(destination), 0) == 0:  # follows links, as copy2
            return  # a clone keeps the mode and times, as copy2 does
    elif sys.platform.startswith("linux"):
        with open(source, "rb") as src, open(destination, "xb") as dst:
            try:
                fcntl.ioctl(dst.fileno(), FICLONE, src.fileno())
                cloned = True
            except OSError:
                cloned = False  # no reflinks here: copy2 below writes into the file this made
        if cloned:
            shutil.copystat(source, destination)
            return
    shutil.copy2(source, destination)


def install_copy(repo: Path, stage: Path) -> list[tuple[str, str]]:
    """install-git-hooks.sh's copy: every pair of the working tree's INPUTS into STAGE, then its .pairs and its
    .source stamp from exactly those pairs ("worktree" unless every copied file and the list match HEAD and the
    fetched feat-cmux-next contains HEAD: a branch's own commit is not a reviewed rule, module docstring). Folder
    entries read tracked files only; a file entry is copied when it exists. Directories are made only below the
    open STAGE, so a stage removed meanwhile fails the install instead of coming back without its .in-use; a
    tracked file missing from the checkout fails it too. An entry that leaves the repository or the copy is refused
    (confine_pairs) before anything is copied."""
    inputs = read_inputs((repo / INPUTS).read_bytes()) or []
    confine_sources(repo, inputs)  # before git reads them: a source through a symlink out never reaches ls-files
    # `git ls-files` run in the checkout, as the installer ran it: with core.fsmonitor=true this index read starts
    # the fsmonitor daemon, which must not inherit the install lock (test_cmux_next_guardrails stands in for it).
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    listed = subprocess.run(["git", "ls-files", "-z", "--", *(source for source, _ in inputs)], cwd=repo,
                            capture_output=True, env=env, timeout=60, check=True, stdin=subprocess.DEVNULL)
    tracked = listed.stdout.decode().split("\0")
    overlay = (overlay_entries(repo, checks_overlay_sources(inputs))
               if ok(repo, "ls-files", "--error-unmatch", OVERLAY_MARKER) else {})
    present = [path for path in tracked if path] + [source for source, _ in inputs
                                                  if not source.endswith("/") and (repo / source).is_file()]
    pairs = copy_pairs(inputs, [*present, *overlay])
    paths = confine_pairs(repo, stage, inputs, pairs)
    overlay_contents = dict(zip(overlay, blobs(repo, [oid for _, oid in overlay.values()]))) if overlay else {}
    stage_fd = os.open(stage, os.O_RDONLY | os.O_DIRECTORY)
    try:
        for (source, destination), (source_path, destination_path) in zip(pairs, paths):
            parts = destination.split("/")[:-1]
            for depth in range(1, len(parts) + 1):
                try:
                    os.mkdir("/".join(parts[:depth]), dir_fd=stage_fd)
                except FileExistsError:
                    pass
            if source in overlay_contents:
                destination_path.write_bytes(overlay_contents[source])
                destination_path.chmod(0o755 if overlay[source][0] == "100755" else 0o644)
            else:
                clone_file(source_path, destination_path)  # shares the checkout's blocks: no 23 MB per install
    finally:
        os.close(stage_fd)
    (stage / PAIRS).write_text(pairs_text(pairs))
    stamp = "worktree"
    if ok(repo, "rev-parse", "-q", "--verify", "HEAD^{commit}"):
        head = git(repo, "rev-parse", "HEAD").decode().strip()
        entries = tree_entries(repo, head, inputs)
        entries.update(overlay)
        sources = [source for source, _ in pairs]
        clean = (inputs_at(repo, head) == inputs and all(source in entries for source in sources)
                 and ok(repo, "diff", "--quiet", "HEAD", "--", INPUTS, OVERLAY_MARKER, *(s for s, _ in inputs)))
        if clean and reviewed(repo, head):
            stamp = stamp_of(head, pairs, entries)
    (stage / STAMP).write_text(f"{stamp}\n")
    return pairs


def stamp_for(repo: Path, commit: str) -> str:
    """The .source stamp a refresh gives a copy made from COMMIT ("worktree" when COMMIT has no INPUTS list)."""
    sha = git(repo, "rev-parse", "--verify", f"{commit}^{{commit}}").decode().strip()
    inputs = inputs_at(repo, sha)
    if inputs is None:
        return "worktree"
    entries = checks_entries(repo, sha, inputs)
    return stamp_of(sha, copy_pairs(inputs, entries), entries)


def blobs(repo: Path, specs: list[str]) -> list[bytes]:
    data = git(repo, "cat-file", "--batch", data="\n".join(specs).encode() + b"\n")
    out, at = [], 0
    for spec in specs:
        end = data.index(b"\n", at)
        header = data[at:end].decode()
        if header.endswith(" missing"):
            raise RuntimeError(f"{spec} is missing")
        size = int(header.rsplit(" ", 1)[1])
        out.append(data[end + 1:end + 1 + size])
        at = end + 1 + size + 1
    return out


def stale(repo: Path, hook_dir: Path, commit: str, tree: str) -> bool:
    """True when the installed copy is not made from TREE (the digest of its copied pairs) and does not already
    contain COMMIT (made from it or a
    descendant). A copy made from a commit feat-cmux-next never got (an agent's unpushed or rebased-away commit) is
    stale: keeping it until it became an ancestor kept its unreviewed checks forever."""
    try:
        stamp = (hook_dir / CHECKS / STAMP).read_text().split()
    except OSError:
        return True  # an install from before the stamp
    if len(stamp) != 2:
        return True  # an unreviewed install (dirty, or a branch's own commit): the fetched feat-cmux-next is the rule
    if stamp[1] == tree:
        return False
    if stamp[0] == commit:
        return True  # the overlay can change independently of feat-cmux-next
    if not ok(repo, "cat-file", "-e", f"{stamp[0]}^{{commit}}"):
        return True  # made from a commit this clone does not have
    return not ok(repo, "merge-base", "--is-ancestor", commit, stamp[0])  # never back to an older rule


def ok(repo: Path, *args: str) -> bool:
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    return subprocess.run(["git", "-C", str(repo), *args], capture_output=True, env=env, timeout=60).returncode == 0


def write_atomic(path: Path, data: bytes, mode: int) -> None:
    tmp = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    tmp.write_bytes(data)
    os.chmod(tmp, mode)
    os.replace(tmp, path)


def install_overlay_files(repo: Path, target: Path, names: list[str], *, update: bool) -> None:
    if any(not name or Path(name).name != name or name in (".", "..") for name in names):
        raise ValueError("overlay helper names must be plain filenames")
    sources = [f"scripts/ci/{name}" for name in names]
    entries = overlay_entries(repo, sources, update=update)
    contents = blobs(repo, [entries[source][1] for source in sources])
    for name, data in zip(names, contents):
        write_atomic(target / name, data, 0o644)


def remove_unused(hook_dir: Path) -> None:
    """Remove versioned copies no gate holds (an exclusive flock on .in-use succeeds), except the current one.
    Copies without .in-use, `.partial` stages and `.deleting.` trees are the installer's cleanup."""
    current = os.readlink(hook_dir / CHECKS) if (hook_dir / CHECKS).is_symlink() else None
    for path in sorted(hook_dir.glob(f"{CHECKS}.v*")):
        if path.name == current or path.name.endswith(".partial") or not path.is_dir() or path.is_symlink():
            continue
        try:
            lock = os.open(path / ".in-use", os.O_RDONLY)
        except OSError:
            continue
        try:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                continue  # a push runs it
            claimed = path.with_name(f"{CHECKS}.deleting.{os.getpid()}.{path.name}")
            os.rename(path, claimed)
            shutil.rmtree(claimed, ignore_errors=True)
        finally:
            os.close(lock)


def refresh(repo: Path, hook_dir: Path, commit: str) -> str | None:
    """Write the copy of COMMIT and link it; the line to print, or None when the copy was already current."""
    inputs = inputs_at(repo, commit)
    if inputs is None:
        return None  # a feat-cmux-next from before the list: keep the copy this clone has
    entries = checks_entries(repo, commit, inputs)
    pairs = copy_pairs(inputs, entries)
    stamp = stamp_of(commit, pairs, entries)
    tree = stamp.split()[1]
    if not stale(repo, hook_dir, commit, tree):
        return None
    version = f"{CHECKS}.v{int(time.time())}.{os.getpid()}"
    stage = hook_dir / f"{version}.partial"
    paths = confine_pairs(repo, stage, inputs, pairs)  # before the lock, the stage or any file is written
    lock = os.open(hook_dir / "install.lock", os.O_RDWR | os.O_CREAT, 0o644)
    try:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return "pre-push: an install of the hooks is running; this push runs the checks copy it has."
        if ok(repo, "cat-file", "-e", f"{commit}:{OVERLAY_MARKER}"):
            # A reinstall can move the overlay ref without moving the base commit. Read it again while the
            # install lock is held so this refresh cannot replace a newer installed copy with its old snapshot.
            entries = checks_entries(repo, commit, inputs)
            pairs = copy_pairs(inputs, entries)
            stamp = stamp_of(commit, pairs, entries)
            tree = stamp.split()[1]
            paths = confine_pairs(repo, stage, inputs, pairs)
        if not stale(repo, hook_dir, commit, tree):
            return None
        # Exactly the pairs the stamp is made from (INPUTS says why each file is there).
        modes = [entries[source][0] for source, _ in pairs]
        contents = blobs(repo, [entries[source][1] for source, _ in pairs]) if pairs else []
        shutil.rmtree(stage, ignore_errors=True)
        stage.mkdir()
        (stage / ".in-use").write_bytes(b"")
        for mode, (_, target), data in zip(modes, paths, contents):
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(data)
            os.chmod(target, 0o755 if mode == "100755" else 0o644)
        (stage / PAIRS).write_text(pairs_text(pairs))
        (stage / STAMP).write_text(f"{stamp}\n")
        os.rename(stage, hook_dir / version)
        for source, name in ENTRY_POINTS.items():
            if (hook_dir / version / source).is_file():
                write_atomic(hook_dir / name, (hook_dir / version / source).read_bytes(), 0o644)
        link = hook_dir / f"{CHECKS}.link.{os.getpid()}"
        if link.is_symlink() or link.exists():
            link.unlink()
        os.symlink(version, link)
        os.replace(link, hook_dir / CHECKS)
        remove_unused(hook_dir)
        return f"pre-push: refreshed the cmux-next checks to {BRANCH} {commit[:12]} (they were older)."
    finally:
        os.close(lock)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--hook-dir", type=Path)
    parser.add_argument("--repo", required=True, type=Path)
    parser.add_argument("--remote-url", default="")
    parser.add_argument("--stamp", metavar="COMMIT", help="print the .source stamp of a copy made from COMMIT and exit")
    parser.add_argument("--install-copy", metavar="STAGE", type=Path,
                        help="install-git-hooks.sh: copy the working tree's pairs into STAGE, stamp it, print the pairs")
    parser.add_argument("--install-overlay-files", nargs="+", metavar="PATH",
                        help="install-git-hooks.sh: install named overlay helpers into an existing directory")
    parser.add_argument("--update-overlay", action="store_true", help="fetch the current overlay before copying helpers")
    parser.add_argument("--sources", action="store_true",
                        help="post-merge: print the source of every entry of the working tree's list, each confined")
    args = parser.parse_args()
    try:
        if args.stamp:
            print(stamp_for(args.repo, args.stamp))
            return 0
        if args.install_copy:
            sys.stdout.write(pairs_text(install_copy(args.repo, args.install_copy)))
            return 0
        if args.install_overlay_files:
            target, *names = args.install_overlay_files
            if not names:
                parser.error("--install-overlay-files requires a directory followed by filenames")
            install_overlay_files(args.repo, Path(target), names, update=args.update_overlay)
            return 0
        if args.sources:
            inputs = read_inputs((args.repo / INPUTS).read_bytes()) or []
            confine_sources(args.repo, inputs)
            sys.stdout.write("".join(f"{source}\n" for source, _ in inputs))
            return 0
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    if args.hook_dir is None:
        parser.error("--hook-dir is required")
    lines = sys.stdin.read().splitlines()
    try:
        if args.remote_url not in CANONICAL:
            return 0
        # Any pushed ref, not only feat-cmux-next: agents push feature branches (docstring), and the copy is always
        # the fetched feat-cmux-next's, whichever ref the push sends.
        if not any(len(row.split()) == 4 for row in lines):
            return 0
        commit = trusted_commit(args.repo)
        if commit is None:
            return 0
        message = refresh(args.repo, args.hook_dir, commit)
        if message:
            print(message, file=sys.stderr)
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
        print(f"pre-push: could not refresh the cmux-next checks ({type(error).__name__}: {error}); this push runs "
              "the copy it has.", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
