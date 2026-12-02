#!/usr/bin/env python3
"""The build identity a published cmux-tui client for CLIENT_COMMIT may report, for tree TREE_REV.

The commit path files.cmux.com/cmux-tui/<client_commit>/ is an alias of a tree-addressed build: the client
under it may have been built at another commit with the same cmux-tui and Ghostty trees, and it reports that
commit (run 43685975924: 1c111e8b439's client is 45ad74a874d's build). Such a build is this tree's client;
any other identity is refused. reload-build.yml had this rule inline; cloud-chat-proof.yml did not, so its
staging proof refused 610214205f's client built at 36ea0e907aa9 (run 46857805735, 2026-12-02). Both now
call this one script.

Usage: cmux_tui_client_identity.py PROBE_JSON CLIENT_COMMIT [TREE_REV]
Prints the identity to expect. Exit 0 when PROBE_JSON's build_identity is CLIENT_COMMIT or a same-tree build,
1 (with the reason on stderr) otherwise.
"""
from __future__ import annotations

import json
import re
import subprocess
import sys

TREE_PATHS = ("cmux-tui", "ghostty", "ghostty-next")
SHA = re.compile(r"^[0-9a-f]{40}$")


def _git(*args: str) -> int:
    return subprocess.run(["git", *args], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode


def _has_commit(sha: str) -> bool:
    return _git("cat-file", "-e", f"{sha}^{{commit}}") == 0


def same_tree(identity: str, tree_rev: str) -> bool:
    """Whether commit IDENTITY has TREE_REV's cmux-tui and Ghostty trees (fetching it shallowly when missing)."""
    if not SHA.match(identity):
        return False
    if not _has_commit(identity):
        _git("fetch", "--no-recurse-submodules", "-q", "--depth=1", "origin", identity)
    if not _has_commit(identity):
        return False
    return _git("diff", "--quiet", identity, tree_rev, "--", *TREE_PATHS) == 0


def expected_identity(identity: str, client_commit: str, tree_rev: str = "HEAD") -> str | None:
    """The identity to accept: CLIENT_COMMIT, or IDENTITY when it is a same-tree build; None to refuse."""
    if identity == client_commit:
        return client_commit
    return identity if same_tree(identity, tree_rev) else None


def main(argv: list[str]) -> int:
    if len(argv) not in (3, 4):
        print(__doc__.strip().splitlines()[-4], file=sys.stderr)
        return 2
    probe, client_commit = argv[1], argv[2]
    tree_rev = argv[3] if len(argv) == 4 else "HEAD"
    identity = str(json.loads(probe).get("build_identity") or "")
    want = expected_identity(identity, client_commit, tree_rev)
    if want is None:
        print(f"published cmux-tui client has the wrong build identity: {identity or '(none)'} is neither "
              f"{client_commit} nor a build with {tree_rev}'s cmux-tui and Ghostty trees", file=sys.stderr)
        return 1
    if want != client_commit:
        print(f"The cmux-tui client published for {client_commit} was built at {want}, with the same cmux-tui "
              "and Ghostty trees.", file=sys.stderr)
    print(want)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
