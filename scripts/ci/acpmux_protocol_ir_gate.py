#!/usr/bin/env python3
"""acpmux protocol IR on a landing head: red when the change edits a protocol type and leaves
cmux-tui/crates/acpmux/spec/acpmux-protocol.json stale.

The IR is what acpmux's protocol registry emits through schemars, so only a file that derives or
implements a schema (or the protocol module, the spec, this gate) can change it. A change that touches
none of those exits 0 at once ("no IR input changed"); one that does builds acpmux's dev bin
acpmux-protocol-ir (the lib, not its test target) and compares its output with the committed file.

Why: below full-ci a pull request into feat-cmux-next skips cmux-tui-spec's acpmux-protocol-ir job, and
the post-merge batch found the stale IR instead, at least 8 times since 2026-11-22 (#58406, #58762,
#82120, #82303; reverts #70374, #78948, #82131). #77179 changed store/session_meta.rs's createdBy and
merged with that job and acpmux's lib tests both skipped; #82303 regenerated the IR after it.

Usage: acpmux_protocol_ir_gate.py [--base REV] [--changed FILE] [--list]
  --list  print the IR inputs the change touches and exit 0 (1 when none), building nothing.
"""

from __future__ import annotations

import argparse
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
# Python -I does not put repository helpers on sys.path.
sys.path.insert(0, str(ROOT / "scripts" / "cmux-next"))
import git_batch

SPEC = "cmux-tui/crates/acpmux/spec/"
PROTOCOL_DIR = "cmux-tui/crates/acpmux/src/protocol/"
# Crates whose types reach the IR: acpmux and its own acpmux-* crates, and cmux-wallpaper (feature "schema").
SCHEMA_CRATES = re.compile(r"^cmux-tui/crates/(acpmux|acpmux-[a-z0-9-]+|cmux-wallpaper)/src/.+\.rs$")
SCHEMA_TEXT = re.compile(r"\bJsonSchema\b|\bschemars\b")
ALWAYS = (
    "scripts/ci/acpmux_protocol_ir_gate.py",
    "cmux-tui/crates/acpmux/src/bin/protocol_ir.rs",
    "ci/steps.d/acpmux-protocol-ir-landing.toml",
)


def changed_ir_inputs(paths: list[str], base: str) -> list[str]:
    """Read candidate schemas at both revisions in a batch, including deleted schemas."""
    candidates = [path for path in paths if SCHEMA_CRATES.match(path)
                  and path not in ALWAYS and not path.startswith(PROTOCOL_DIR)]
    blobs = git_batch.cat_file(ROOT, [f"{rev}:{path}" for rev in ("HEAD", base) for path in candidates])

    def read(rev: str, path: str) -> str:
        return (blobs[f"{rev}:{path}"] or b"").decode("utf-8", errors="replace")

    return ir_inputs(paths, lambda path: read("HEAD", path), lambda path: read(base, path))


def ir_inputs(paths: list[str], read_head, read_base) -> list[str]:
    """The changed paths that can change the IR. A Rust file counts when its head or its base text names a
    schema (a deleted or a newly schema-free file changes the IR as much as an added one)."""
    hits = []
    for path in paths:
        if path in ALWAYS or path.startswith(SPEC) or path.startswith(PROTOCOL_DIR):
            hits.append(path)
        elif SCHEMA_CRATES.match(path) and (SCHEMA_TEXT.search(read_head(path)) or SCHEMA_TEXT.search(read_base(path))):
            hits.append(path)
    return hits


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--base", default="HEAD^1")
    ap.add_argument("--changed", help="a file of changed paths, one a line (default: git diff BASE HEAD)")
    ap.add_argument("--list", action="store_true")
    args = ap.parse_args(argv)
    if args.changed:
        paths = [line.strip() for line in Path(args.changed).read_text().splitlines() if line.strip()]
    else:
        out = subprocess.run(["git", "-C", str(ROOT), "diff", "--no-renames", "--name-only", args.base, "HEAD"],
                             capture_output=True, text=True, check=True).stdout
        paths = [line for line in out.splitlines() if line]
    hits = changed_ir_inputs(paths, args.base)
    if not hits:
        print("acpmux protocol IR: no IR input changed (no schema type, protocol module or spec file); nothing to build")
        return 1 if args.list else 0
    print("acpmux protocol IR inputs this change touches:")
    for path in hits:
        print(f"  {path}")
    if args.list:
        return 0
    sys.stdout.flush()
    cmd = ["cargo", "run", "--locked", "-q", "-p", "acpmux", "--features", "protocol-ir",
           "--bin", "acpmux-protocol-ir", "--", "--check"]
    rc = subprocess.call(cmd, cwd=ROOT / "cmux-tui")
    if rc == 1:  # the bin's own verdict; cargo's build failure exits 101
        print(f"red: {SPEC}acpmux-protocol.json: stale", flush=True)
    return rc


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
