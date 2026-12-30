#!/usr/bin/env python3
"""Does this branch push change anything the cmux-tui tree builds? If not, skip the builds.

interim-coord, 2026-11-21 21:34Z: "have the musl builds path-filtered on PRs and main, and run the full
set only on merge queue or nightly." Leo, 2026-11-21 11:10Z: "we are NOT in a position to be letting
inefficiencies pile up and procrastinating... even 300 vms every hour is a huge luxury"

A non-trunk branch push (a pull request head; lane/* never triggers the workflow) builds its own tree
whenever its tree key is unpublished. Since feat-cmux-next builds one tree per coalesce window, most
feat-cmux-next commits have no published tree, so a branch cut from one built every target (two musl
legs, the macOS legs, the daemon tests) even when it changed nothing the tree builds. Nobody reads that
tree: the pull request's route runs no daemon tier for a change that touches no tree-key input
(scripts/ci/cmux_next_route.py), and every tree reader falls back to the newest published tree.

Unchanged means the head's v2 tree key equals the key of its merge base with feat-cmux-next: the key
covers every input the build reads (scripts/cmux-next/cmux-tui-tree-inputs.txt), so the build would make
the tree of the base. A head that carries the trailer Cmux-Daemon-Tests: run is never unchanged.

Every failure answers "changed": the run builds as before. Undo: vars.CMUX_TUI_BRANCH_INPUT_GATE = '0'.

BASE-MOVED: a head that does change a tree-key input still builds nothing when feat-cmux-next has moved its
own tree key since the merge base. Leo, 2026-11-21: "even 300 vms every hour is a huge
luxury". The pull request's route reads the tree of its merge with feat-cmux-next, and reads the head's
tree only when that merge keeps the head's key (pin-cmux-tui.sh probe_checkout_tree); once the base moved
a tree-key input, the merge's key is neither the head's nor the base's, so path routing reports "own merge
of a base whose cmux-tui source moved ... Update the branch" and no route fetches the head's tree. Of 16
long branch builds on 2026-11-23 21:00-23:30Z (about 28 min on each of three legs), one tree was ever
fetched. Updating the branch (its merge then keeps its key) or the trailer Cmux-Daemon-Tests: run builds.
Undo this part alone: vars.CMUX_TUI_BRANCH_BASE_MOVED_GATE = '0' (env CMUX_TUI_BRANCH_BASE_MOVED_GATE).

Git reads, no REST: the commits since --since (default 21 days) of the head and the base with no trees
(--filter=tree:0), then the merge base's trees (--filter=blob:none --depth=1) and the one blob the key
reads (the inputs list). The checkout must be a blob:none partial clone of the repository (origin).

Both fetches pass --no-recurse-submodules. A checkout holds .gitmodules, so fetch's on-demand submodule
check read .gitmodules at each fetched commit, one lazy blob fetch at a time: every push-gate sampled on
2026-11-23 (3 of 3) hit the 60 s git timeout or died in pack-objects (BUG: should_include_obj), so the
gate answered "changed" every time. The history fetch took 2-3 s without it.

Usage: cmux_tui_branch_inputs.py --ref REF --sha SHA [--base feat-cmux-next] [--since 21.days]
Writes unchanged=true|false to $GITHUB_OUTPUT (true: build nothing, for either reason above).
"""

from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import cmux_tui_superseded_push as superseded  # noqa: E402
import cmux_tui_tree_key as tree_key  # noqa: E402
from ci_process_tree import run_bounded  # noqa: E402

DEADLINE_SECONDS = 150
GIT_TIMEOUT_SECONDS = 60


class Unknown(Exception):
    pass


def git(*args: str, lazy: bool = False, deadline: float) -> str:
    left = deadline - time.monotonic()
    if left <= 1:
        raise Unknown("deadline reached")
    env = dict(os.environ)
    if lazy:
        env.pop("GIT_NO_LAZY_FETCH", None)
    else:
        env["GIT_NO_LAZY_FETCH"] = "1"
    try:
        return run_bounded(["git", "-C", str(tree_key.ROOT), *args], capture_output=True, text=True, env=env,
                              timeout=min(GIT_TIMEOUT_SECONDS, left), check=True).stdout.strip()
    except subprocess.CalledProcessError as error:
        raise Unknown(f"git {args[0]} failed: {error.stderr.strip()[-300:]}") from error
    except (OSError, subprocess.SubprocessError) as error:
        raise Unknown(f"git {args[0]}: {error}") from error


_ORIG_GIT = git


def _prefetch_inputs_blobs(revisions: list[str], deadline: float) -> None:
    """Fetch the inputs-list blob for all unique revisions in one `git cat-file --batch` fork."""
    unique = list(dict.fromkeys(revisions))
    if not unique:
        return
    if git is not _ORIG_GIT or len(unique) == 1:
        for revision in unique:
            git("cat-file", "blob", f"{revision}:{tree_key.INPUTS_PATH}", lazy=True, deadline=deadline)
        return
    left = deadline - time.monotonic()
    if left <= 1:
        raise Unknown("deadline reached")
    env = dict(os.environ)
    env.pop("GIT_NO_LAZY_FETCH", None)
    payload = "".join(f"{rev}:{tree_key.INPUTS_PATH}\n" for rev in unique).encode("utf-8")
    try:
        proc = run_bounded(
            ["git", "-C", str(tree_key.ROOT), "cat-file", "--batch"],
            input=payload,
            capture_output=True,
            env=env,
            timeout=min(GIT_TIMEOUT_SECONDS, left),
            check=True,
        )
    except subprocess.CalledProcessError as error:
        err = error.stderr.decode("utf-8", errors="replace").strip()[-300:] if isinstance(error.stderr, bytes) else str(error.stderr).strip()[-300:]
        raise Unknown(f"git cat-file failed: {err}") from error
    except (OSError, subprocess.SubprocessError) as error:
        raise Unknown(f"git cat-file: {error}") from error
    buf = proc.stdout
    pos = 0
    n = len(buf)
    for rev in unique:
        nl = buf.find(b"\n", pos) if pos < n else -1
        if nl < 0:
            raise Unknown(f"git cat-file failed: missing {rev}:{tree_key.INPUTS_PATH}")
        parts = buf[pos:nl].split(b" ")
        pos = nl + 1
        if len(parts) == 3 and parts[1] == b"blob" and parts[2].isdigit():
            pos += int(parts[2]) + 1
        else:
            raise Unknown(f"git cat-file failed: missing {rev}:{tree_key.INPUTS_PATH}")


def verdict(ref: str, sha: str, base: str, since: str) -> tuple[bool, str]:
    # A feat-cmux-next-* head is most often a pull request branch, and the superseded check keeps it as an
    # integration ref (TRUNK_PREFIXES). It gets the unchanged-key rule only, never BASE-MOVED: a key that
    # differs from its merge base's still builds. Until 2026-11-27 such heads built every push, the slowest
    # check on 9 of 15 iOS pull requests that touched no tree-key input (darwin build 37 min on #61389).
    integration_head = ref.startswith(superseded.TRUNK_PREFIXES) and ref not in superseded.TRUNK_REFS
    if not integration_head and (not superseded.needs_open_pull_request(ref) or ref in superseded.PROTECTED):
        return False, f"{ref} is a trunk or integration ref; it builds every changed tree"
    deadline = time.monotonic() + DEADLINE_SECONDS
    # Overlap trailer read and shallow check (two independent local git forks).
    with ThreadPoolExecutor(max_workers=2) as pool:
        f_trailer = pool.submit(git, "log", "-1", "--format=%(trailers:key=Cmux-Daemon-Tests,valueonly)", sha, deadline=deadline)
        f_shallow = pool.submit(git, "rev-parse", "--is-shallow-repository", deadline=deadline)
        trailer = f_trailer.result()
        if "".join(trailer.split()).lower() == "run":
            return False, f"{sha[:12]} carries Cmux-Daemon-Tests: run"
        shallow = f_shallow.result().strip() == "true"
    base_ref = f"refs/remotes/origin/{base}"
    since_flag = [f"--shallow-since={since}"] if shallow else []
    git("fetch", "--no-tags", "--no-recurse-submodules", "--quiet", "--filter=tree:0", *since_flag, "origin",
        f"+refs/heads/{base}:{base_ref}", sha, lazy=True, deadline=deadline)
    with ThreadPoolExecutor(max_workers=2) as pool:
        f_mb = pool.submit(git, "merge-base", sha, base_ref, deadline=deadline)
        f_tip = pool.submit(git, "rev-parse", base_ref, deadline=deadline)
        try:
            merge_base = f_mb.result()
        except Unknown as error:
            raise Unknown(f"no merge base with {base} within {since}") from error
        if not re.fullmatch(r"[0-9a-f]{40}", merge_base):
            raise Unknown(f"unexpected merge base {merge_base!r}")
        base_tip = f_tip.result()
    base_moved_gate = os.environ.get("CMUX_TUI_BRANCH_BASE_MOVED_GATE", "") != "0"
    # No haves: the server sends each commit's whole tree, not just what a shallow have implies.
    wanted = [rev for rev in dict.fromkeys((merge_base, base_tip if base_moved_gate else merge_base)) if rev != sha]
    if wanted:
        depth_flag = ["--depth=1"] if shallow else []
        git("-c", "fetch.negotiationAlgorithm=noop", "fetch", "--no-tags", "--no-recurse-submodules", "--quiet", "--filter=blob:none",
            *depth_flag, "origin", *wanted, lazy=True, deadline=deadline)
    # tree_key reads the inputs list blob with lazy fetches off; bring all needed blobs in one batch.
    _prefetch_inputs_blobs([sha, merge_base, *wanted], deadline)
    need_tip = base_moved_gate and not integration_head and base_tip != merge_base
    with ThreadPoolExecutor(max_workers=3 if need_tip else 2) as pool:
        f_head = pool.submit(tree_key.tree_key, sha, "v2")
        f_base = pool.submit(tree_key.tree_key, merge_base, "v2")
        f_tip_key = pool.submit(tree_key.tree_key, base_tip, "v2") if need_tip else None
        try:
            head_key = f_head.result()
            base_key = f_base.result()
        except (OSError, RuntimeError, subprocess.SubprocessError) as error:
            raise Unknown(f"tree key: {error}") from error
        if head_key == base_key:
            return True, (f"{sha[:12]} has the tree key {head_key[:12]} of its merge base {merge_base[:12]} with {base}: "
                          "it changes no tree-key input")
        if f_tip_key is not None:
            try:
                tip_key = f_tip_key.result()
            except (OSError, RuntimeError, subprocess.SubprocessError) as error:
                raise Unknown(f"tree key of {base}: {error}") from error
            if tip_key != base_key:
                return True, (f"{base} moved its tree key since merge base {merge_base[:12]} ({base_key[:12]} -> "
                              f"{tip_key[:12]} at {base_tip[:12]}): the pull request's merge has neither key, so no "
                              f"route reads this head's tree {head_key[:12]}. Update the branch to build it")
    return False, f"tree key {head_key[:12]} differs from merge base {merge_base[:12]}'s {base_key[:12]}"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--ref", required=True)
    parser.add_argument("--sha", required=True)
    parser.add_argument("--base", default="feat-cmux-next")
    parser.add_argument("--since", default="21.days")
    args = parser.parse_args(argv)
    if not re.fullmatch(r"[0-9a-f]{40}", args.sha):
        print("error: --sha must be 40-hex", file=sys.stderr)
        return 2
    try:
        unchanged, reason = verdict(args.ref, args.sha, args.base, args.since)
    except Unknown as error:
        unchanged, reason = False, f"could not tell ({error}); building as before"
        print(f"::warning title=cmux-tui branch inputs::{reason}")
    if unchanged:
        print(f"::notice title=cmux-tui branch build skipped::{reason}. This run builds and publishes nothing; "
              "readers use the newest published tree. To build anyway add the trailer Cmux-Daemon-Tests: run.")
    else:
        print(f"Building: {reason}")
    output = os.environ.get("GITHUB_OUTPUT")
    if output:
        with open(output, "a", encoding="utf-8") as handle:
            handle.write(f"unchanged={'true' if unchanged else 'false'}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
