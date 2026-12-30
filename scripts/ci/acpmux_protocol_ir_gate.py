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
SPEC = "cmux-tui/crates/acpmux/spec/"
PROTOCOL_DIR = "cmux-tui/crates/acpmux/src/protocol/"
# Crates whose types reach the IR: acpmux and its own acpmux-* crates, and cmux-wallpaper-signature (feature "schema").
SCHEMA_CRATES = re.compile(r"^cmux-tui/crates/(acpmux|acpmux-[a-z0-9-]+|cmux-wallpaper|cmux-wallpaper-signature)/src/.+\.rs$", re.DOTALL)
SCHEMA_TEXT = re.compile(r"\bJsonSchema\b|\bschemars\b")
ALWAYS = (
    "scripts/ci/acpmux_protocol_ir_gate.py",
    "cmux-tui/crates/acpmux/src/bin/protocol_ir.rs",
    "ci/steps.d/acpmux-protocol-ir-landing.toml",
)


def schema_paths(rev: str, paths: list[str]) -> set[str]:
    """Only read named blobs. A path can be absent on one side, but a failed read must stop the gate."""
    hits = set()
    git = ["git", "-C", str(ROOT)]
    for start in range(0, len(paths), 128):
        batch = paths[start:start + 128]
        listing = subprocess.run([*git, "--literal-pathspecs", "ls-tree", "-z", "--full-tree", rev, "--", *batch],
                                 capture_output=True, check=True).stdout
        blobs = []
        for entry in listing.split(b"\0"):
            if entry:
                meta, name = entry.split(b"\t", 1)
                _, kind, oid = meta.split()
                if kind == b"blob":
                    blobs.append((oid, name.decode("utf-8", "surrogateescape")))
        if not blobs:
            continue
        # Use object IDs, not rev:path lines. A filename can itself contain a newline.
        data = subprocess.run([*git, "cat-file", "--batch"], input=b"".join(oid + b"\n" for oid, _ in blobs),
                              capture_output=True, check=True).stdout
        pos = 0
        for oid, path in blobs:
            end = data.index(b"\n", pos)
            header = data[pos:end].split()
            if len(header) != 3 or header[:2] != [oid, b"blob"]:
                raise ValueError(f"cannot read {rev}:{path}")
            pos = end + 1
            end = pos + int(header[2])
            if data[end:end + 1] != b"\n":
                raise ValueError(f"short read for {rev}:{path}")
            if SCHEMA_TEXT.search(data[pos:end].decode("utf-8")):
                hits.add(path)
            pos = end + 1
    return hits


def changed_ir_inputs(paths: list[str], base: str) -> list[str]:
    candidates = list(dict.fromkeys(p for p in paths if SCHEMA_CRATES.match(p) and not unconditional(p)))
    hits = schema_paths("HEAD", candidates)
    hits.update(schema_paths(base, [p for p in candidates if p not in hits]))
    return [p for p in paths if unconditional(p) or p in hits]


def unconditional(path: str) -> bool:
    return path in ALWAYS or path.startswith((SPEC, PROTOCOL_DIR))


def ir_inputs(paths: list[str], read_head, read_base) -> list[str]:
    """The changed paths that can change the IR. A Rust file counts when its head or its base text names a
    schema (a deleted or a newly schema-free file changes the IR as much as an added one)."""
    hits = []
    for path in paths:
        if unconditional(path):
            hits.append(path)
        elif SCHEMA_CRATES.match(path) and (SCHEMA_TEXT.search(read_head(path)) or SCHEMA_TEXT.search(read_base(path))):
            hits.append(path)
    return hits


def _load_prism_cache():
    script_dir = str(Path(__file__).resolve().parent)
    if script_dir not in sys.path:
        sys.path.insert(0, script_dir)
    try:
        import acpmux_protocol_ir_prism_cache  # noqa: E402
        return acpmux_protocol_ir_prism_cache
    except Exception:
        return None


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--base", default="HEAD^1")
    ap.add_argument("--changed", help="a file of changed paths, one a line (default: git diff BASE HEAD)")
    ap.add_argument("--list", action="store_true")
    args = ap.parse_args(argv)
    if args.changed:
        paths = [line.strip() for line in Path(args.changed).read_text().splitlines() if line.strip()]
    else:
        out = subprocess.run(["git", "-C", str(ROOT), "diff", "--no-renames", "--name-only", "-z", args.base, "HEAD", "--"],
                             capture_output=True, check=True).stdout
        paths = [p.decode("utf-8", "surrogateescape") for p in out.split(b"\0") if p]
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

    prism = _load_prism_cache()
    prism_probe: dict | None = None
    if prism is not None:
        try:
            prism_probe = prism.check_cached_pass(ROOT)
            if prism_probe.get("hit"):
                print(
                    f"acpmux protocol IR: reused verified pass from prismd L1 AC "
                    f"(key={prism_probe['input_key'][:12]}, {prism_probe.get('elapsed_ms', 0.0):.1f}ms)",
                    flush=True,
                )
                return 0
        except Exception:
            prism_probe = None

    cmd = ["cargo", "run", "--locked", "-q", "-p", "acpmux", "--features", "protocol-ir",
           "--bin", "acpmux-protocol-ir", "--", "--check"]
    rc = subprocess.call(cmd, cwd=ROOT / "cmux-tui")
    if rc == 0 and prism is not None and prism_probe and prism_probe.get("input_key") and prism_probe.get("socket"):
        try:
            prism.record_pass(
                ROOT,
                expected_input_key=prism_probe["input_key"],
                expected_spec_sha=prism_probe["spec_sha256"],
                sock_path=prism_probe["socket"],
            )
        except Exception:
            pass
    if rc == 1:  # the bin's own verdict; cargo's build failure exits 101
        print(f"red: {SPEC}acpmux-protocol.json: stale", flush=True)
    return rc


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
