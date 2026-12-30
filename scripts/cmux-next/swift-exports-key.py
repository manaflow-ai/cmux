#!/usr/bin/env python3
"""The source key and output digest of the cmux-next Swift exports.

regenerate-swift-exports.sh writes these files from Swift tests on a Mac: the
settings schema, the MDM manifests, the action surfaces, links and daemon
capabilities, and the CI target graph. A job that only reads them (the web
bundles read the settings schema) can restore them from a cache keyed by
`--source` instead of building the package.

The source key hashes every file git sees (tracked and untracked, not ignored)
under the inputs below, minus the exports and the web bundles (the app's
`.copy` resources, which no export test reads), with the CI's Xcode pin. The
output digest hashes the exports.

Usage: swift-exports-key.py ROOT [--stamp | --source | --outputs | --list]
"""
import hashlib
import os
import pathlib
import subprocess
import sys

# What the export tests compile and read: the packages (CmuxNext and the local
# packages it uses), the plans the action catalog checks, the generators and the
# Xcode the CI builds them with.
INPUTS = [
    "Packages",
    "plans/cmux-next",
    "scripts/cmux-next/regenerate-swift-exports.sh",
    "scripts/cmux-next/ci-target-graph.py",
    "scripts/cmux-next/swift-exports-key.py",
    "scripts/ci/xcode-pins.txt",
]

# What the export tests and ci-target-graph.py write. actions.md is the action
# section of a hand-written page; the whole file counts as an export.
# The settings half comes from settings-exports.txt beside this script, the one
# list of what the settings export writes, so the key cannot miss one: this list
# was already short by docs/mdm/cmux-example.mobileconfig, so a change to that
# export alone kept the key and reused a cache entry made without it (review of
# #23915).
def _settings_exports() -> list[str]:
    text = (pathlib.Path(__file__).resolve().parent / "settings-exports.txt").read_text(encoding="utf-8")
    listed = [line.split("#", 1)[0].strip() for line in text.splitlines()]
    exports = [path for path in listed if path]
    if not exports:
        raise SystemExit("scripts/cmux-next/settings-exports.txt lists no export")
    return exports


OUTPUTS = [
    "Packages/macOS/CmuxNext/ci-target-graph.json",
    "plans/cmux-next/action-surfaces.json",
    "plans/cmux-next/actions.md",
    "plans/cmux-next/daemon-capabilities.json",
    "plans/cmux-next/links.json",
    *_settings_exports(),
]

# The web bundles (scripts/cmux-next/web-bundle-key.py OUTPUTS), so a web-only
# change keeps the key.
WEB_BUNDLES = [
    "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane",
    "Packages/macOS/CmuxNext/Sources/CmuxNextPages/Resources/pages",
    "Packages/macOS/CmuxNext/Sources/CmuxNextAgentActivity/Resources/agent-activity",
]


# Packages/macOS/CmuxNext only depends on Packages/macOS/CmuxUpdater and Packages/Shared/*;
# iOS-only packages under Packages/iOS are never compiled by regenerate-swift-exports.sh.
NON_EXPORT_DIRS = [
    "Packages/iOS",
]


def file_digest(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def git_blob_oid(path):
    """Git SHA-1 blob object id of PATH on disk (matches git ls-files --stage)."""
    size = os.path.getsize(path)
    h = hashlib.sha1()
    h.update(f"blob {size}\0".encode())
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def source_key(root):
    excluded = [f":(exclude){path}" for path in OUTPUTS + WEB_BUNDLES + NON_EXPORT_DIRS]
    # Clean tracked files use git index blob OIDs directly (zero file reads); only working-tree
    # modified or untracked files are read from disk using the same git blob OID format so
    # committed, staged, and uncommitted identical bytes produce the exact same key.
    staged_raw = subprocess.run(
        ["git", "-C", root, "ls-files", "-z", "--stage", "--", *INPUTS, *excluded],
        check=True, capture_output=True).stdout.split(b"\0")
    entries = {}
    for rec in staged_raw:
        if not rec:
            continue
        meta, sep, rel_b = rec.partition(b"\t")
        if not sep:
            continue
        parts = meta.split(b" ")
        if len(parts) < 2:
            continue
        mode, oid = parts[0], parts[1]
        if mode in (b"120000", b"160000"):
            continue
        entries[rel_b] = oid

    dirty = set()
    wt_raw = subprocess.run(
        ["git", "-C", root, "status", "--porcelain=v1", "-z", "--untracked-files=all", "--", *INPUTS, *excluded],
        check=True, capture_output=True).stdout
    tokens = wt_raw.split(b"\0")
    idx = 0
    while idx < len(tokens):
        tok = tokens[idx]
        idx += 1
        if len(tok) < 4:
            continue
        x, y = tok[0:1], tok[1:2]
        rel_b = tok[3:]
        if x in (b"R", b"C") or y in (b"R", b"C"):
            idx += 1
        if y != b" " or x == b"?":
            dirty.add(rel_b)

    for rel_b in dirty:
        path = os.path.join(root, os.fsdecode(rel_b))
        if os.path.isfile(path) and not os.path.islink(path):
            entries[rel_b] = git_blob_oid(path).encode()
        else:
            entries.pop(rel_b, None)

    h = hashlib.sha256()
    for rel_b in sorted(entries):
        h.update(rel_b + b"\0" + entries[rel_b] + b"\n")
    return h.hexdigest()


def output_digest(root):
    h = hashlib.sha256()
    for rel in OUTPUTS:
        path = os.path.join(root, rel)
        digest = file_digest(path) if os.path.isfile(path) else "missing"
        h.update(f"{rel}\0{digest}\n".encode())
    return h.hexdigest()


def main(argv):
    if len(argv) < 2 or len(argv) > 3:
        print(__doc__.strip().splitlines()[-1], file=sys.stderr)
        return 2
    root, mode = argv[1], (argv[2] if len(argv) == 3 else "--stamp")
    if mode == "--source":
        print(source_key(root))
    elif mode == "--outputs":
        print(output_digest(root))
    elif mode == "--stamp":
        print(f"{source_key(root)} {output_digest(root)}")
    elif mode == "--list":
        print("\n".join(OUTPUTS))
    else:
        print(f"unknown mode {mode}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
