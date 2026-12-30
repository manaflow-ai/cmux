#!/usr/bin/env python3
"""Per-file digests of an unsigned Release cmux.app, and a comparison of two of them.

The golden Release compile (nightly-golden-compile.yml) and the nightly's own Release build
(nightly.yml) both compile the same commit. Before any stage reuses another's
output, this measures whether the two products are byte-identical, and which files are not:
`write` records a manifest beside the golden compile, and `compare` runs in the nightly after its
fresh build, as a shadow that changes nothing (scripts/ci/nightly-steps/shadow-compare-golden.sh).

Usage:
  release_product_manifest.py write APP OUT.json [--sha SHA] [--recipe NAME]
  release_product_manifest.py compare GOLDEN.json FRESH.json [--sha SHA] [--summary FILE] [--json FILE]
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
import subprocess
import sys
from pathlib import Path
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

SCHEMA = 1
MACHO_MAGICS = {
    b"\xcf\xfa\xed\xfe",  # MH_MAGIC_64
    b"\xce\xfa\xed\xfe",  # MH_MAGIC
    b"\xca\xfe\xba\xbe",  # FAT_MAGIC
    b"\xca\xfe\xba\xbf",  # FAT_MAGIC_64
}
LIST_LIMIT = 40


def _digest(path: Path) -> tuple[str, bool]:
    with path.open("rb") as f:
        head = f.read(4)
        macho = head in MACHO_MAGICS
        if hasattr(hashlib, "file_digest"):
            f.seek(0)
            return hashlib.file_digest(f, "sha256").hexdigest(), macho
        h = hashlib.sha256(head)
        buf = bytearray(262144)
        view = memoryview(buf)
        while True:
            n = f.readinto(buf)
            if not n:
                break
            h.update(view[:n])
    return h.hexdigest(), macho


def _toolchain() -> dict:
    commands = (
        ("xcode", ["xcodebuild", "-version"]),
        ("sdk", ["xcrun", "--sdk", "macosx", "--show-sdk-version"]),
    )

    def _probe(item: tuple[str, list[str]]) -> tuple[str, str]:
        key, cmd = item
        try:
            return key, run_bounded(cmd, capture_output=True, text=True, timeout=30).stdout.strip()
        except (OSError, subprocess.SubprocessError):
            return key, ""

    with ThreadPoolExecutor(max_workers=len(commands)) as pool:
        return dict(pool.map(_probe, commands))


def manifest(app: Path) -> dict:
    files = {}
    regular: list[tuple[str, Path, int]] = []
    stack = [(os.fspath(app), "")]
    while stack:
        cur_dir, rel_prefix = stack.pop()
        subdirs: list[tuple[str, str]] = []
        items: list[tuple[str, os.DirEntry]] = []
        try:
            with os.scandir(cur_dir) as entries:
                for entry in entries:
                    if entry.is_symlink():
                        items.append((entry.name, entry))
                    elif entry.is_dir(follow_symlinks=False):
                        subdirs.append((entry.path, f"{rel_prefix}{entry.name}/"))
                    elif entry.is_file(follow_symlinks=False):
                        items.append((entry.name, entry))
        except OSError:
            continue
        items.sort(key=lambda pair: pair[0])
        for name, entry in items:
            rel = f"{rel_prefix}{name}"
            if entry.is_symlink():
                files[rel] = {"link": os.readlink(entry.path)}
            else:
                regular.append((rel, Path(entry.path), entry.stat(follow_symlinks=False).st_size))
        subdirs.sort(key=lambda pair: pair[1], reverse=True)
        stack.extend(subdirs)

    def _hash_one(item: tuple[str, Path, int]) -> tuple[str, dict]:
        rel, path, size = item
        digest, macho = _digest(path)
        entry_doc: dict = {"sha256": digest, "size": size}
        if macho:
            entry_doc["macho"] = True
        return rel, entry_doc

    if len(regular) > 1:
        workers = min(8, max(2, os.cpu_count() or 4), len(regular))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            hashed = list(pool.map(_hash_one, regular))
    else:
        hashed = [_hash_one(item) for item in regular]
    for rel, entry_doc in hashed:
        files[rel] = entry_doc
    return files


def write(args: argparse.Namespace) -> int:
    app = Path(args.app)
    if not app.is_dir():
        print(f"release_product_manifest: no app at {app}", file=sys.stderr)
        return 1
    with ThreadPoolExecutor(max_workers=2) as pool:
        toolchain_fut = pool.submit(_toolchain)
        manifest_fut = pool.submit(manifest, app)
        toolchain = toolchain_fut.result()
        files = manifest_fut.result()
    doc = {
        "schema": SCHEMA,
        "sha": args.sha,
        "recipe": args.recipe,
        "toolchain": toolchain,
        "files": files,
    }
    Path(args.out).write_text(json.dumps(doc, indent=1, sort_keys=True) + "\n")
    return 0


def compare_docs(golden: dict, fresh: dict) -> dict:
    a, b = golden.get("files", {}), fresh.get("files", {})
    same, differ = [], []
    for rel in sorted(a.keys() & b.keys()):
        (same if a[rel] == b[rel] else differ).append(rel)
    only_golden = sorted(a.keys() - b.keys())
    only_fresh = sorted(b.keys() - a.keys())
    total = len(a.keys() | b.keys())
    macho = [r for r in sorted(a.keys() | b.keys()) if a.get(r, {}).get("macho") or b.get(r, {}).get("macho")]
    macho_same = [r for r in macho if r in a and a[r] == b.get(r)]
    same_bytes = sum(a[r].get("size", 0) for r in same)
    total_bytes = sum(e.get("size", 0) for e in b.values()) or 1
    return {
        "golden_sha": golden.get("sha"),
        "fresh_sha": fresh.get("sha"),
        "golden_recipe": golden.get("recipe"),
        "fresh_recipe": fresh.get("recipe"),
        "toolchain_equal": golden.get("toolchain") == fresh.get("toolchain"),
        "files": total,
        "same": len(same),
        "differ": differ,
        "only_golden": only_golden,
        "only_fresh": only_fresh,
        "macho": len(macho),
        "macho_same": len(macho_same),
        "same_byte_fraction": round(same_bytes / total_bytes, 4),
        "identical": not differ and not only_golden and not only_fresh and total > 0,
    }


def _summary(r: dict) -> str:
    lines = [
        "### Shadow: golden Release compile vs this fresh build",
        "",
        f"- commit: golden `{r['golden_sha']}`, fresh `{r['fresh_sha']}`; recipe: golden `{r['golden_recipe']}`, fresh `{r['fresh_recipe']}`",
        f"- toolchain equal: {r['toolchain_equal']}",
        f"- identical: {r['identical']}; files same {r['same']}/{r['files']}, Mach-O same {r['macho_same']}/{r['macho']}, bytes same {r['same_byte_fraction']:.1%}",
        f"- differ {len(r['differ'])}, only golden {len(r['only_golden'])}, only fresh {len(r['only_fresh'])}",
        "",
        "This is a measurement only: the nightly signs and ships its own fresh build either way.",
    ]
    for title, key in (("Differ", "differ"), ("Only golden", "only_golden"), ("Only fresh", "only_fresh")):
        items = r[key]
        if items:
            lines += ["", f"<details><summary>{title} ({len(items)})</summary>", ""]
            lines += [f"- `{x}`" for x in items[:LIST_LIMIT]]
            if len(items) > LIST_LIMIT:
                lines.append(f"- ... {len(items) - LIST_LIMIT} more")
            lines += ["", "</details>"]
    return "\n".join(lines) + "\n"


def compare(args: argparse.Namespace) -> int:
    golden = json.loads(Path(args.golden).read_text())
    fresh = json.loads(Path(args.fresh).read_text())
    if args.sha and any(doc.get("sha") != args.sha for doc in (golden, fresh)):
        print(f"release_product_manifest: both manifests must be for {args.sha}", file=sys.stderr)
        return 1
    r = compare_docs(golden, fresh)
    text = _summary(r)
    sys.stdout.write(text)
    if args.summary:
        with open(args.summary, "a") as f:
            f.write(text)
    if args.json:
        Path(args.json).write_text(json.dumps(r, indent=1, sort_keys=True) + "\n")
    return 0


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    w = sub.add_parser("write")
    w.add_argument("app")
    w.add_argument("out")
    w.add_argument("--sha", default="")
    w.add_argument("--recipe", default="")
    w.set_defaults(fn=write)
    c = sub.add_parser("compare")
    c.add_argument("golden")
    c.add_argument("fresh")
    c.add_argument("--sha", default="")
    c.add_argument("--summary", default="")
    c.add_argument("--json", default="")
    c.set_defaults(fn=compare)
    args = ap.parse_args(argv)
    return args.fn(args)


if __name__ == "__main__":
    sys.exit(main())
