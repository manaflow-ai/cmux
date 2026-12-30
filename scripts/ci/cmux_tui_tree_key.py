#!/usr/bin/env python3
"""Compute the immutable key for a cmux-next cmux-tui publication."""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import hashlib
import os
import subprocess
import sys
import threading
from pathlib import Path
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402
from ci_process_tree import terminate as terminate_tree  # noqa: E402


REPAIR = "cmuxterm-hq REPAIR.md#cmux-tui-tree-publication"
ROOT = Path(__file__).resolve().parents[2]
INPUTS_PATH = "scripts/cmux-next/cmux-tui-tree-inputs.txt"
INPUTS = ROOT / INPUTS_PATH
# v2 excludes the classic ghostty gitlink and non-runtime cmux-tui/docs.
# v2-legacy preserves the pre-docs v2 algorithm; v1 also hashes ghostty.
# Consumers read v2, v2-legacy, then v1 so immutable old artifacts stay valid.
KEY_VERSIONS = ("v1", "v2", "v2-legacy")
# RFD 0275 (CI as a pure function of declared inputs plus the step definition): a pull request head's dispatch
# builds the darwin targets only, a different step definition, so its tree has its own key. The key is a hash of
# the full key and the variant, 40 hex like every key, so a full-key lookup can never reach a darwin-only tree.
VARIANTS = ("full", "darwin-only")


def variant_key(key: str, variant: str = "full") -> str:
    if variant not in VARIANTS:
        raise RuntimeError(f"unknown cmux-tui tree variant {variant!r}")
    if variant == "full":
        return key
    return hashlib.sha1(f"cmux-tui-tree-variant-v1\n{variant}\n{key}\n".encode()).hexdigest()
V1_ONLY_INPUTS = frozenset({("gitlink", "ghostty")})
# In a partial clone a missing object is fetched from the promisor remote, one
# fetch per lookup; a revision the checkout lacks pegged a Mac for 19 minutes
# (2026-10-20). Every object read stays local and bounded.
GIT_ENV = {**os.environ, "GIT_NO_LAZY_FETCH": "1"}
GIT_TIMEOUT_SECONDS = 60


def git(*args: str) -> str:
    # stderr stays quiet: an absent optional input is an expected miss, and any
    # other failure is raised as CalledProcessError and reported by main().
    return run_bounded(
        ["git", "-C", str(ROOT), *args],
        text=True,
        stderr=subprocess.DEVNULL,
        env=GIT_ENV,
        timeout=GIT_TIMEOUT_SECONDS,
     stdout=subprocess.PIPE, check=True).stdout.strip()


def promisor_remote() -> str:
    """The remote a partial clone fetches missing objects from (remote.NAME.promisor), else origin."""
    try:
        found = run_bounded(["git", "-C", str(ROOT), "config", "--get-regexp", r"^remote\..*\.promisor$"],
                                        text=True, stderr=subprocess.DEVNULL, env=GIT_ENV,
                                        timeout=GIT_TIMEOUT_SECONDS, stdout=subprocess.PIPE, check=True).stdout
    except subprocess.SubprocessError:
        return "origin"
    for line in found.splitlines():
        name, _, value = line.partition(" ")
        if value.strip().lower() == "true":
            return name[len("remote."):-len(".promisor")]
    return "origin"


def inputs_text(revision: str) -> str:
    """The inputs list a revision is keyed by: the revision's own, as CI keys it (cmux-tui-artifacts.yml runs
    this script in a checkout of the commit it publishes). A checkout's newer list gave every older commit
    another key, one nothing was published under: #43477 added an input, and hot-apply then found no
    build for any commit before it. A revision without the file, or an INPUTS a caller set (a test's
    fixture), reads INPUTS.

    In a blob-less clone the revision's list is often not local (lazy fetch is off here). Reading the checkout's
    list then keyed an older revision by inputs it never had: after #56351 named the
    Localizable.xcstrings.d tree, every commit before it failed with "has no tree input ...xcstrings.d" (15
    hot-verify looks in 24 h, 2026-11-25, holding display Macs for 1,661 s). So when the revision's tree names
    the list, its one blob is fetched (bounded), and a list that still cannot be read is an error, never
    another revision's list."""
    if INPUTS == ROOT / INPUTS_PATH:
        try:
            return run_bounded(["git", "-C", str(ROOT), "show", f"{revision}:{INPUTS_PATH}"], text=True,
                                           stderr=subprocess.DEVNULL, env=GIT_ENV, timeout=GIT_TIMEOUT_SECONDS, stdout=subprocess.PIPE, check=True).stdout
        except subprocess.CalledProcessError:
            pass
        try:
            listed = run_bounded(["git", "-C", str(ROOT), "ls-tree", revision, "--", INPUTS_PATH],
                                             text=True, stderr=subprocess.DEVNULL, env=GIT_ENV,
                                             timeout=GIT_TIMEOUT_SECONDS, stdout=subprocess.PIPE, check=True).stdout.split()
        except subprocess.SubprocessError as error:
            raise RuntimeError(f"cannot determine whether {revision} has its own {INPUTS_PATH}: {error}") from None
        if listed and (len(listed) < 3 or listed[1] != "blob"):
            raise RuntimeError(f"{revision}'s {INPUTS_PATH} is not a blob")
        if listed[1:2] == ["blob"]:
            # Fetch only this one inputs-list blob: `git fetch <remote> <blob>` fails against GitHub
            # (`fatal: bad revision <blob_oid>`), while `git cat-file blob <oid>` with lazy fetch allowed
            # for this single bounded read fetches just that one blob via git's promisor protocol.
            try:
                lazy_env = {k: v for k, v in GIT_ENV.items() if k != "GIT_NO_LAZY_FETCH"}
                return run_bounded(["git", "-C", str(ROOT), "cat-file", "blob", listed[2]], text=True,
                                   stderr=subprocess.DEVNULL, env=lazy_env,
                                   timeout=GIT_TIMEOUT_SECONDS, stdout=subprocess.PIPE, check=True).stdout
            except subprocess.SubprocessError:
                pass
            try:
                run_bounded(["git", "-C", str(ROOT), "fetch", "-q", "--no-tags", "--no-write-fetch-head",
                                "--recurse-submodules=no", "--filter=blob:none", promisor_remote(), listed[2]],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=GIT_ENV,
                               timeout=GIT_TIMEOUT_SECONDS, check=True)
                return run_bounded(["git", "-C", str(ROOT), "cat-file", "blob", listed[2]], text=True,
                                               stderr=subprocess.DEVNULL, env=GIT_ENV,
                                               timeout=GIT_TIMEOUT_SECONDS, stdout=subprocess.PIPE, check=True).stdout
            except subprocess.SubprocessError:
                raise RuntimeError(f"{revision}'s own {INPUTS_PATH} ({listed[2][:12]}) is not local and could "
                                   "not be fetched") from None
    return INPUTS.read_text(encoding="utf-8")


def tree_objects(revision: str, paths: list[str]) -> dict[str, tuple[str, str, str]] | None:
    """Resolve exact Git objects in up to two path-limited listings.

    A listing can omit a directory when another requested path is inside it.
    Retry only the unresolved paths: the directory can then be named directly,
    without traversing it or falling back to a separate rev-parse per parent.
    If all names were found, a second Git process is unnecessary. Unresolved
    entries and listing failures retain tree_key's original per-path fallback.
    """
    wanted = set(paths)
    env = {**GIT_ENV, "GIT_LITERAL_PATHSPECS": "1"}
    resolved: dict[str, tuple[str, str, str]] = {}

    def list_paths(remaining: set[str]) -> None:
        if not remaining:
            return
        listing = run_bounded(
            ["git", "-C", str(ROOT), "ls-tree", "-z", "--full-tree", revision, "--", *sorted(remaining)],
            env=env, timeout=GIT_TIMEOUT_SECONDS, stdout=subprocess.PIPE, check=True,
        ).stdout
        for record in listing.split(b"\0"):
            if not record:
                continue
            header, raw_path = record.split(b"\t", 1)
            path = raw_path.decode("utf-8")
            if path not in wanted:
                continue
            mode, object_type, object_id = header.decode("ascii").split()
            resolved[path] = (mode, object_type, object_id)

    try:
        list_paths(wanted)
        list_paths(wanted - resolved.keys())
    except subprocess.SubprocessError:
        return None
    return resolved


def tree_key(revision: str, version: str = "v2") -> str:
    if version not in KEY_VERSIONS:
        raise RuntimeError(f"unknown cmux-tui tree key version {version!r}")
    try:
        git("cat-file", "-e", f"{revision}^{{commit}}")
    except subprocess.CalledProcessError:
        raise RuntimeError(f"{revision} is not a commit in this checkout; fetch it first") from None
    entries: dict[tuple[str, ...], tuple[str, str, str]] = {}
    inputs = [tuple(line.split(maxsplit=1)) for line in (raw.strip() for raw in inputs_text(revision).splitlines())
              if line and not line.startswith("#")]
    need_cmux_tui_v2 = version == "v2" and any(kind == "tree" and path == "cmux-tui" for kind, path in inputs)
    if need_cmux_tui_v2:
        with ThreadPoolExecutor(max_workers=2) as pool:
            f_objects = pool.submit(tree_objects, revision, [path for _, path in inputs])
            f_tui = pool.submit(
                run_bounded,
                ["git", "-C", str(ROOT), "ls-tree", "-z", f"{revision}:cmux-tui"],
                env=GIT_ENV, timeout=GIT_TIMEOUT_SECONDS, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=False,
            )
            resolved_objects = f_objects.result()
            tui_res = f_tui.result()
            cmux_tui_raw = tui_res.stdout if tui_res.returncode == 0 else None
    else:
        resolved_objects = tree_objects(revision, [path for _, path in inputs])
        cmux_tui_raw = None
    cmux_tui_runtime_lines: list[str] | None = None
    for kind, path in inputs:
        if version != "v1" and (kind, path) in V1_ONLY_INPUTS:
            continue
        parts = tuple(path.split("/"))
        resolved = resolved_objects.get(path) if resolved_objects is not None else None
        if resolved is not None:
            object_id = resolved[2]
        else:
            try:
                object_id = git("rev-parse", f"{revision}:{path}")
            except subprocess.CalledProcessError:
                # Embedded-file blobs (cx-t3e5) and ghostty-next may be absent at a
                # revision; an absent input is left out of that revision's key.
                if (kind == "gitlink" and path == "ghostty-next") or (kind == "blob" and path != "scripts/cmux-next/build-layout-reducer-ffi.sh"):
                    continue
                raise RuntimeError(f"{revision} has no {kind} input {path}") from None
        expected_mode = {"tree": "040000", "gitlink": "160000", "blob": "100755"}.get(kind)
        if expected_mode is None:
            raise RuntimeError(f"unknown cmux-tui tree input type {kind!r} for {path}")
        if version == "v2" and kind == "tree" and path == "cmux-tui":
            # Remove only the docs entry from the immediate workspace tree.
            # This needs no parent history and keeps all other subtrees opaque.
            raw_entries = cmux_tui_raw if cmux_tui_raw is not None else run_bounded(
                ["git", "-C", str(ROOT), "ls-tree", "-z", f"{revision}:{path}"],
                env=GIT_ENV, timeout=GIT_TIMEOUT_SECONDS,
             stdout=subprocess.PIPE, check=True).stdout
            runtime_entries = [entry for entry in raw_entries.split(b"\0")
                               if entry and entry.split(b"\t", 1)[1] != b"docs"]
            if all(b"\n" not in entry for entry in runtime_entries):
                # Fold into the single `git mktree --batch --missing` process below.
                cmux_tui_runtime_lines = [entry.decode("utf-8") for entry in runtime_entries]
                entries[parts] = ("040000", "tree", "")
                continue
            object_id = run_bounded(
                ["git", "-C", str(ROOT), "mktree", "-z", "--missing"],
                input=b"".join(entry + b"\0" for entry in runtime_entries),
                env=GIT_ENV, timeout=GIT_TIMEOUT_SECONDS,
             stdout=subprocess.PIPE, check=True).stdout.decode().strip()
            entries[parts] = ("040000", "tree", object_id)
            continue
        entries[parts] = (expected_mode, {"tree": "tree", "gitlink": "commit", "blob": "blob"}[kind], object_id)

    # One `git mktree --batch` writes every directory of the key, children first: a
    # `git mktree` process per directory was about 90 spawns and 1 s per key, and the
    # nightly's fallback search keys each of up to 300 commits three ways (run
    # 45243747211 spent 296 s there, on the path to the signer).
    mktree = subprocess.Popen(
        ["git", "-C", str(ROOT), "mktree", "--batch", "--missing"],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=GIT_ENV,
     start_new_session=True)
    # Its reads block on git's answer, so one deadline bounds the whole batch: a git that never
    # answers (a fake reading stdin to its end hung tests 60 s each) is killed, readline then
    # returns nothing and the key fails fast instead of waiting.
    watchdog = threading.Timer(GIT_TIMEOUT_SECONDS, mktree.kill)
    watchdog.daemon = True
    watchdog.start()
    try:
        if cmux_tui_runtime_lines is not None:
            entries[("cmux-tui",)] = ("040000", "tree", _write_tree(mktree, cmux_tui_runtime_lines))
        return _make_tree((), entries, mktree)
    finally:
        watchdog.cancel()
        if mktree.stdin is not None:
            mktree.stdin.close()
        try:
            mktree.wait(timeout=GIT_TIMEOUT_SECONDS)
        except subprocess.TimeoutExpired:
            terminate_tree(mktree)
            mktree.wait()


def _write_tree(mktree: subprocess.Popen[bytes], lines: list[str]) -> str:
    assert mktree.stdin is not None and mktree.stdout is not None
    mktree.stdin.write(("\n".join(lines) + "\n\n").encode())
    mktree.stdin.flush()
    object_id = mktree.stdout.readline().decode().strip()
    if len(object_id) != 40 or mktree.poll() is not None:
        raise RuntimeError(f"git mktree --batch wrote no tree (exit {mktree.poll()})")
    return object_id


def _make_tree(
    prefix: tuple[str, ...], entries: dict[tuple[str, ...], tuple[str, str, str]], mktree: subprocess.Popen[bytes]
) -> str:
    children: dict[str, tuple[str, str, str] | None] = {}
    for path, value in entries.items():
        if path[: len(prefix)] != prefix or len(path) <= len(prefix):
            continue
        name = path[len(prefix)]
        remainder = path[len(prefix) + 1 :]
        if remainder:
            children[name] = None
        else:
            children[name] = value
    lines: list[str] = []
    for name in sorted(children):
        value = children[name]
        if value is None:
            object_id = _make_tree(prefix + (name,), entries, mktree)
            mode = "040000"
            object_type = "tree"
        else:
            mode, object_type, object_id = value
        lines.append(f"{mode} {object_type} {object_id}\t{name}")
    if not lines:
        raise RuntimeError(f"empty cmux-tui tree input directory {prefix!r}")
    return _write_tree(mktree, lines)


def main() -> int:
    args = sys.argv[1:]
    # `key` is the verb its callers name (cmux-machine-channel.yml, cmux_machine_channel_pr_head.py,
    # cmux-machine-channel-point.sh). Before this it was a usage error (exit 2): every caller read an empty
    # key, so PR_HEAD_FAST_LANE built both thin musl targets on every land-tier pull request head (about
    # 90k runner-min/day from 2026-11-26 01Z) and the merge never found the head build it had paid for.
    if args[:1] == ["key"]:
        args = args[1:]
    version = "v2"
    if args[:1] == ["--version"]:
        if len(args) < 2 or args[1] not in KEY_VERSIONS:
            print(f"error: --version takes one of {', '.join(KEY_VERSIONS)}; see {REPAIR}", file=sys.stderr)
            return 2
        version, args = args[1], args[2:]
    variant = "full"
    if args[:1] == ["--variant"]:
        if len(args) < 2 or args[1] not in VARIANTS:
            print(f"error: --variant takes one of {', '.join(VARIANTS)}; see {REPAIR}", file=sys.stderr)
            return 2
        variant, args = args[1], args[2:]
    if len(args) > 1:
        print(f"error: usage: {Path(sys.argv[0]).name} [key] [--version v1|v2|v2-legacy] [--variant full|darwin-only] [REV]; see {REPAIR}", file=sys.stderr)
        return 2
    revision = args[0] if args else "HEAD"
    try:
        print(variant_key(tree_key(revision, version), variant))
    except (OSError, RuntimeError, subprocess.SubprocessError) as error:
        print(f"error: could not compute cmux-tui tree key: {error}; see {REPAIR}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
