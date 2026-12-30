#!/usr/bin/env python3
"""Make DESTINATION an exact copy of SOURCE in place, copying only what changed.

canonical-build-root.sh copies the checkout to a fixed build root. Where the two sit on one APFS volume a
clonefile(2) of the whole tree costs about a second (apfs_clone.py); across volumes the clone cannot work, and
the copy fell back to `cp -cpR` of the whole checkout after an `rm -rf` of the last one. On the NIGHTLY publisher
the job's workspace lives on its own volume and the kept host build root on the data volume: the copy of a
197,000-file checkout took 110 s and the removal 12 s, every run, for a tree that changed in a few hundred files.

This walks both trees once (os.scandir, no per-file process), and per entry:
- a file whose size, mtime (nanoseconds) and mode match is kept;
- a changed or new file is copied beside its target and renamed over it (shutil.copy2: data, mode, ns times);
- a symlink is compared by its target text and remade when different;
- a path whose type changed is removed first; an entry absent in SOURCE is removed.
Entries named by --keep (top-level names) are neither copied nor removed: the caller owns them (the host build
root links .spm-cache to its kept packages and drops build-universal itself).

The quick check is the one rsync and make use, at nanosecond precision (openrsync truncates to seconds). The kept
checkout's files change through git and the build steps, which both write a new mtime.

The quick check is a heuristic. For timestamp-preserving checkouts or sampled verification, --verify-content
also reads both files on a quick-check hit. Identical files are still kept in place.

--keep-identical-times is for a tree a build keeps incremental state against (the nightly host build root,
app-host-build-root.sh). Every checkout gives every file its own time, so a tree copied from a new checkout looks
entirely edited to anything that compares times: clang's module validation rebuilt the C modules and their pcms
every nightly, and swift-driver's explicit-module planning found every dependency module older than its inputs.
With the flag, a file whose time differs but whose bytes match is kept as it is, old time included, and a file
that really changed is written with the current time, so it is newer than any earlier build of the tree.

Usage: sync_tree.py SOURCE DESTINATION [--keep NAME]... [--exclude RELPATH]... [--verify-content] [--keep-identical-times]
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import os
import shutil
import stat
import sys
import threading
import time
from pathlib import Path


class Counts:
    def __init__(self) -> None:
        self.seen = 0
        self.copied = 0
        self.copied_bytes = 0
        self.removed = 0
        self.links = 0
        self.identical = 0
        self.vanished = 0

    def merge(self, other: "Counts") -> None:
        self.seen += other.seen
        self.copied += other.copied
        self.copied_bytes += other.copied_bytes
        self.removed += other.removed
        self.links += other.links
        self.identical += other.identical
        self.vanished += other.vanished


def _sync_workers() -> int:
    raw = os.environ.get("CMUX_SYNC_TREE_JOBS", "").strip()
    if raw.isdigit() and int(raw) > 0:
        return int(raw)
    return min(16, max(4, (os.cpu_count() or 4) * 2))


def remove(path: str) -> None:
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return
    if stat.S_ISDIR(st.st_mode):
        shutil.rmtree(path)
    else:
        os.unlink(path)


def copy_file(src: str, dst: str, entry_stat: os.stat_result, counts: Counts, now: bool = False) -> None:
    tmp = f"{dst}.sync-tree.{os.getpid()}.{threading.get_ident()}"
    try:
        shutil.copyfile(src, tmp, follow_symlinks=False)
        if now:
            os.utime(tmp, follow_symlinks=False)
        else:
            os.utime(tmp, ns=(entry_stat.st_atime_ns, entry_stat.st_mtime_ns), follow_symlinks=False)
        os.chmod(tmp, stat.S_IMODE(entry_stat.st_mode))
        os.replace(tmp, dst)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    counts.copied += 1
    counts.copied_bytes += entry_stat.st_size


def same_content(source: str, destination: str, size: int | None = None) -> bool:
    if size == 0:
        return True
    chunk_size = 256 * 1024 if size is None else max(1, min(size, 256 * 1024))
    with open(source, "rb") as left, open(destination, "rb") as right:
        while True:
            chunk = left.read(chunk_size)
            if chunk != right.read(chunk_size):
                return False
            if not chunk:
                return True


def normalize_exclude(paths: list[str] | frozenset[str]) -> frozenset[str]:
    normalized: set[str] = set()
    for raw in paths:
        parts = [part for part in raw.replace("\\", "/").split("/") if part and part != "."]
        if parts:
            normalized.add("/".join(parts))
    return frozenset(normalized)


def _exclude_ancestors(exclude: frozenset[str]) -> frozenset[str]:
    if not exclude:
        return frozenset()
    ancestors: set[str] = {""}
    for path in exclude:
        parent = path.rpartition("/")[0]
        while parent:
            ancestors.add(parent)
            parent = parent.rpartition("/")[0]
    return frozenset(ancestors)


def sync_dir(src: str, dst: str, keep: frozenset[str], counts: Counts, verify_content: bool,
             identical_times: bool = False, exclude: frozenset[str] = frozenset(), rel: str = "",
             exclude_ancestors: frozenset[str] | None = None,
             split_depth: int = -1,
             deferred: list[tuple[str, str, str, frozenset[str], frozenset[str]]] | None = None) -> None:
    if exclude_ancestors is None:
        exclude_ancestors = _exclude_ancestors(exclude)
    try:
        dst_entries = {entry.name: entry for entry in os.scandir(dst)}
    except FileNotFoundError:
        dst_entries = {}
    seen: set[str] = set()
    try:
        src_iter = list(os.scandir(src))
    except FileNotFoundError:
        if rel:
            counts.vanished += 1
            return
        raise
    for entry in src_iter:
        name = entry.name
        if name in keep:
            seen.add(name)
            continue
        child_rel = f"{rel}/{name}" if rel else name
        if exclude and child_rel in exclude:
            # Excluded subtrees are neither walked in SOURCE nor retained in DESTINATION.
            continue
        counts.seen += 1
        target = os.path.join(dst, name)
        try:
            st = entry.stat(follow_symlinks=False)
        except FileNotFoundError:
            counts.vanished += 1
            continue
        seen.add(name)
        have = dst_entries.get(name)
        have_st = have.stat(follow_symlinks=False) if have is not None else None
        if stat.S_ISLNK(st.st_mode):
            try:
                link = os.readlink(entry.path)
            except FileNotFoundError:
                seen.discard(name)
                counts.vanished += 1
                continue
            if have_st is not None and stat.S_ISLNK(have_st.st_mode) and os.readlink(target) == link:
                continue
            if have_st is not None:
                remove(target)
                counts.removed += 1
            os.symlink(link, target)
            counts.links += 1
        elif stat.S_ISDIR(st.st_mode):
            if have_st is not None and not stat.S_ISDIR(have_st.st_mode):
                remove(target)
                counts.removed += 1
                have_st = None
            if have_st is None:
                os.mkdir(target)
            if have_st is None or stat.S_IMODE(have_st.st_mode) != stat.S_IMODE(st.st_mode):
                os.chmod(target, stat.S_IMODE(st.st_mode))
            child_excl = exclude if child_rel in exclude_ancestors else frozenset()
            child_anc = exclude_ancestors if child_excl else frozenset()
            if split_depth == 0 and deferred is not None:
                deferred.append((entry.path, target, child_rel, child_excl, child_anc))
            else:
                next_depth = split_depth - 1 if split_depth > 0 else -1
                sync_dir(
                    entry.path, target, frozenset(), counts, verify_content, identical_times,
                    child_excl, child_rel, child_anc, next_depth, deferred,
                )
        elif stat.S_ISREG(st.st_mode):
            try:
                if have_st is not None:
                    if (stat.S_ISREG(have_st.st_mode) and have_st.st_size == st.st_size
                            and have_st.st_mtime_ns == st.st_mtime_ns
                            and (not verify_content or same_content(entry.path, target, st.st_size))):
                        if stat.S_IMODE(have_st.st_mode) != stat.S_IMODE(st.st_mode):
                            os.chmod(target, stat.S_IMODE(st.st_mode))
                        continue
                    if (identical_times and stat.S_ISREG(have_st.st_mode) and have_st.st_size == st.st_size
                            and same_content(entry.path, target, st.st_size)):
                        if stat.S_IMODE(have_st.st_mode) != stat.S_IMODE(st.st_mode):
                            os.chmod(target, stat.S_IMODE(st.st_mode))
                        counts.identical += 1
                        continue
                    if not stat.S_ISREG(have_st.st_mode):
                        remove(target)
                        counts.removed += 1
                copy_file(entry.path, target, st, counts, now=identical_times)
            except FileNotFoundError:
                if not os.path.lexists(entry.path):
                    seen.discard(name)
                    counts.vanished += 1
                    continue
                raise
        # Sockets, fifos and devices are not part of a checkout: skipped, as cp -R would fail on them.
    for name in dst_entries.keys() - seen:
        if name in keep:
            continue
        remove(os.path.join(dst, name))
        counts.removed += 1


def _sync_subtree(task: tuple[str, str, str, frozenset[str], frozenset[str], bool, bool]) -> Counts:
    src_dir, dst_dir, rel, child_excl, child_anc, verify_content, identical_times = task
    local = Counts()
    sync_dir(
        src_dir, dst_dir, frozenset(), local, verify_content, identical_times,
        child_excl, rel, child_anc,
    )
    return local


def sync_tree(source: Path, destination: Path, keep: frozenset[str] = frozenset(), *,
              verify_content: bool = False, identical_times: bool = False,
              exclude: frozenset[str] = frozenset()) -> Counts:
    if not source.is_dir() or source.is_symlink():
        raise NotADirectoryError(f"{source} is not a directory")
    if destination.is_symlink() or (destination.exists() and not destination.is_dir()):
        destination.unlink()
    destination.mkdir(parents=True, exist_ok=True)
    counts = Counts()
    norm_excl = normalize_exclude(exclude)
    ancestors = _exclude_ancestors(norm_excl)
    workers = _sync_workers()
    if workers <= 1:
        sync_dir(str(source), str(destination), keep, counts, verify_content, identical_times,
                 norm_excl, "", ancestors)
        return counts
    deferred: list[tuple[str, str, str, frozenset[str], frozenset[str]]] = []
    # Split at depth 2 (third-level subtrees such as Packages/macOS/*, Packages/Shared/*,
    # cmux-tui/crates/*, .git/objects/*) so workers balance evenly across hundreds of
    # disjoint subtrees with zero straggler tail and zero lock contention.
    sync_dir(str(source), str(destination), keep, counts, verify_content, identical_times,
             norm_excl, "", ancestors, split_depth=2, deferred=deferred)
    if len(deferred) == 1:
        s_dir, d_dir, rel, c_excl, c_anc = deferred[0]
        sync_dir(s_dir, d_dir, frozenset(), counts, verify_content, identical_times, c_excl, rel, c_anc)
    elif len(deferred) > 1:
        tasks = [
            (s_dir, d_dir, rel, c_excl, c_anc, verify_content, identical_times)
            for s_dir, d_dir, rel, c_excl, c_anc in deferred
        ]
        with ThreadPoolExecutor(max_workers=min(workers, len(tasks))) as pool:
            for sub_counts in pool.map(_sync_subtree, tasks):
                counts.merge(sub_counts)
    return counts


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.strip().splitlines()[0])
    parser.add_argument("source", type=Path)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--keep", action="append", default=[], help="top-level name the sync leaves alone")
    parser.add_argument("--exclude", action="append", default=[],
                        help="relative path skipped in SOURCE and removed from DESTINATION (e.g. cmux-tui/target)")
    parser.add_argument("--verify-content", action="store_true", help="compare bytes when size and mtime match")
    parser.add_argument("--keep-identical-times", action="store_true",
                        help="keep a file whose bytes match whatever its time; write changed files with the current time")
    args = parser.parse_args(argv[1:])
    started = time.monotonic()
    try:
        counts = sync_tree(args.source, args.destination, frozenset(args.keep), verify_content=args.verify_content,
                           identical_times=args.keep_identical_times, exclude=frozenset(args.exclude))
    except OSError as error:
        print(f"sync_tree: {error}", file=sys.stderr)
        return 1
    vanished = f", {counts.vanished} vanished skipped" if counts.vanished else ""
    print(f"sync_tree: {counts.seen} entries checked, {counts.copied} files copied "
          f"({counts.copied_bytes / 2**20:.1f} MiB), {counts.identical} identical kept with their times"
          f"{vanished}, {counts.links} links made, {counts.removed} removed "
          f"in {time.monotonic() - started:.1f} s", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
