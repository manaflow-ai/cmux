#!/usr/bin/env python3
"""The one result key of a CI step (cmuxterm-hq RFD 0217 part 2): what the step reads, as one hash.

A key is (step, the object id of every input it reads at this commit, its machine kind, its toolchain), computed from
git objects with no checkout scan, and a stored green for a key is the step's verdict wherever that key comes up again:
on a pull request, on the base, in a lane. Every step's static inputs are declared once, in the step table
(`ci/steps.toml` and `ci/steps.d/NAME.toml`, scripts/ci/ci_steps.py); a step whose inputs also depend on the change
(the crates a compile selects) adds those paths at key time.

Its callers:

- scripts/ci/ci_steps.py `step_key`, the key of every `ci/run` step in the controller's step-result store;
- scripts/ci/compile_rust_inputs_key.py, the key of cmux-next-fast-gates.yml's `compile (changed cmux-tui crates)`,
  declared in ci/steps.d/compile-rust-changed.toml (`workflow`: the step still runs in that workflow's job);
- scripts/ci/crate_results.py `crate_key`, the key of each crate `cmux-next-daemon-tests` tests (`digest`, unchanged
  values: it was this encoding already);
- scripts/ci/app_input_digest.py, the app bundle's input digest (step `app-build`, RFD 0217 part 5).

`digest` is the encoding ci_steps.step_key has always used (sorted, compact JSON, sha256), so moving a caller here keeps
its stored keys. Not yet here: affected_jobs.py `result_key` (per routed job).

A new reuse (a lander reusing a head's verdict on a clean base merge, a release reusing a signed build) calls
`result_key(step, tree_files(tree, paths), version=..., extra=..., machine=...)` or `digest(doc)`: never a second
encoding.

Tests: tests/test_ci_result_key.py.
"""
from __future__ import annotations

import hashlib
import json
from collections.abc import Iterable, Mapping

# Fields of a step-table step that never change what the step does: its prose, where its inputs list was read from,
# the workflow that runs it today, the machine size it asks for, and the shadow-key and retry columns
# (ci_steps.UNKEYED_FIELDS: adding them moved no key). A caller leaves them out of the step part of its key.
UNKEYED_FIELDS = ("title", "about", "inputs_from", "workflow", "size", "key", "key_inputs", "reads_diff",
                  "contended_retry")


def digest(doc: Mapping) -> str:
    """The key of DOC: sha256 of its sorted, compact JSON (sets and tuples as lists)."""
    raw = json.dumps(doc, sort_keys=True, separators=(",", ":"), default=list)
    return hashlib.sha256(raw.encode("utf-8", "surrogateescape")).hexdigest()


def literal_paths(globs: Iterable[str]) -> list[str]:
    """The declared inputs as paths a tree can look up: a literal path as it is, `DIR/**` as DIR (a directory's tree id
    covers every file under it). Raises ValueError for any other wildcard: such an input is keyed by matching every
    tracked file (ci_steps.step_key), not by a lookup."""
    out = []
    for glob in globs:
        path = glob[:-3] if glob.endswith("/**") else glob
        if any(c in path for c in "*?[") or not path:
            raise ValueError(f"input {glob!r} is not a path or DIR/**")
        out.append(path.rstrip("/"))
    return out


def tree_files(tree, paths: Iterable[str]) -> list[list[str]]:
    """[[path, mode, oid], ...] of PATHS at TREE (a git_tree.GitTree), sorted, each once. A symlink is keyed by its
    target's content, not its text; a path the tree lacks (or a link to nothing) is keyed as absent, so adding it
    later changes the key."""
    import git_tree  # the callers already have scripts/ci on sys.path

    entries = tree.entries()
    out = []
    for path in sorted({p.rstrip("/") for p in paths}):
        found = entries.get(path)
        if found is not None and found[0] == git_tree.SYMLINK:
            resolved = tree.resolve(path)
            found = resolved[1:] if resolved is not None else None
        out.append([path, *found] if found else [path, "absent", ""])
    return out


def result_key(step: str, files: list[list[str]], *, version: str, extra: Mapping | None = None,
               machine: Mapping[str, str] | None = None) -> str:
    """The key of STEP over FILES (tree_files), its key VERSION, anything else its result depends on (EXTRA: the
    selection a compile names) and its machine kind and toolchain (MACHINE)."""
    return digest({"v": version, "step": step, "files": files, "extra": dict(extra or {}),
                   "machine": dict(machine or {})})
