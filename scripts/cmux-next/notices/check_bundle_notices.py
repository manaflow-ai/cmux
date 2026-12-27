#!/usr/bin/env python3
# Copyright 2026 Manaflow, Inc.
# SPDX-License-Identifier: GPL-3.0-or-later
"""Check that every Mach-O file in an app bundle has its license notices.

  check_bundle_notices.py <app> [--map bundle-map.json] [--notices FILE]

Each Mach-O file under <app>/Contents (symlinks are not followed) must match
an entry of the map, and every requirement of each matching entry must hold:
  first-party      Contents/Resources/LICENSE is a non-empty file
  section:<id>     Contents/Resources/THIRD_PARTY_LICENSES.md has the marker
                   `<!-- notices-section: <id> -->`
  file:<path>      <app>/<path> is a non-empty file (a <path> ending in .gz
                   must decompress to non-empty text)
  ghostty-license-tree:<path>
                   <app>/<path> is a Ghostty dependency license tree that
                   verify-ghostty-license-bundle.py accepts, for the Ghostty
                   revision --ghostty-revision (Contents/Resources/ghostty-licenses)
                   or --tree-revision PATH=SHA names (or, without one, the
                   revision in the tree's own SOURCE-MANIFEST.json)
  rust-std         every `/rustc/<commit>/` path inside the Mach-O names a
                   rustc that toolchains.json reviews, and that rustc's
                   COPYRIGHT-library.html is bundled unchanged (gzip-compressed,
                   compared decompressed) under
                   Contents/Resources/toolchain-licenses (toolchain_notices.py)
  zig-std          every reviewed Zig LICENSE is bundled unchanged there
An entry with `copy_of: <path>` covers binaries that may be a copy of the
Mach-O at <app>/<path> (a helper app that runs its host's own executable). A
binary is a copy when its LC_UUIDs are those of <path>: codesign and strip keep
them, so a copy signed under its own identifier still matches. A copy needs the
notices of <path>'s entries as well as its own; a binary that is no copy needs
its own. When either has no LC_UUID that cannot be told, which fails.
`resources` entries name non-Mach-O third-party data (a path relative to the
.app); when the bundle has that path, its notices must hold too. A bundle that
has a path in REQUIRED_RESOURCES needs a `resources` entry for it.
Exit 1 lists every unmapped Mach-O and every missing notice. Python 3.11+
standard library only.
"""

from __future__ import annotations

import argparse
import fnmatch
import gzip
import importlib.util
import json
import os
from pathlib import Path
import re
import struct
import sys

HERE = Path(__file__).resolve().parent
THIN_MAGICS = {0xFEEDFACE, 0xFEEDFACF, 0xCEFAEDFE, 0xCFFAEDFE}
FAT_MAGICS = {0xCAFEBABE, 0xCAFEBABF}
MARKER = re.compile(r"<!-- notices-section: ([A-Za-z0-9._-]+) -->")
GHOSTTY_VERIFIER = HERE.parents[2] / "cmux-tui/build-support/notices/ghostty/verify-ghostty-license-bundle.py"
TOOLCHAIN_NOTICES = HERE.parents[2] / "cmux-tui/build-support/notices/toolchains/toolchain_notices.py"
# Third-party data that a bundle may carry only with a bundle-map `resources`
# entry: the nightly-next Ghostty dependency license trees (nightly.yml,
# "Inject the Ghostty dependency licenses"): Ghostty's, and ghostty-next's for
# the libghostty-vt in bin/cmux.
REQUIRED_RESOURCES = ("Contents/Resources/ghostty-licenses", "Contents/Resources/ghostty-next-licenses")


def _ghostty_verifier():
    spec = importlib.util.spec_from_file_location("verify_ghostty_license_bundle", GHOSTTY_VERIFIER)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _toolchain_notices():
    spec = importlib.util.spec_from_file_location("toolchain_notices", TOOLCHAIN_NOTICES)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def ghostty_license_tree_problem(root: Path, revision: str | None) -> str | None:
    """None when the tree verifies, else the verifier's reason."""
    verifier = _ghostty_verifier()
    if revision is None:
        try:
            revision = json.loads((root / "SOURCE-MANIFEST.json").read_text(encoding="utf-8")).get("ghostty_revision")
        except (OSError, ValueError, AttributeError) as error:
            return f"unreadable SOURCE-MANIFEST.json: {error}"
        if not isinstance(revision, str):
            return "SOURCE-MANIFEST.json names no ghostty_revision"
    try:
        verifier.verify(root, revision)
    except (OSError, verifier.VerificationError) as error:
        return str(error)
    return None


def is_macho(path: Path) -> bool:
    with path.open("rb") as handle:
        head = handle.read(8)
    if len(head) < 8:
        return False
    magic, count = struct.unpack(">II", head)
    if magic in THIN_MAGICS:
        return True
    # A Java class file shares 0xCAFEBABE; its second word is a version >= 45.
    return magic in FAT_MAGICS and 0 < count < 45


LC_UUID = 0x1B


def _thin_uuid(data: bytes, offset: int) -> bytes | None:
    """The LC_UUID of the thin Mach-O at <offset>, None when it has none."""
    order = "<" if struct.unpack_from("<I", data, offset)[0] in (0xFEEDFACE, 0xFEEDFACF) else ">"
    magic = struct.unpack_from(order + "I", data, offset)[0]
    if magic not in (0xFEEDFACE, 0xFEEDFACF):
        return None
    is_64 = magic == 0xFEEDFACF
    ncmds = struct.unpack_from(order + "I", data, offset + 16)[0]
    cursor = offset + (32 if is_64 else 28)
    for _ in range(ncmds):
        if cursor + 8 > len(data):
            return None
        cmd, size = struct.unpack_from(order + "II", data, cursor)
        if cmd == LC_UUID and size >= 24 and cursor + 24 <= len(data):
            return data[cursor + 8:cursor + 24]
        if size < 8:
            return None
        cursor += size
    return None


def macho_uuids(path: Path) -> frozenset[bytes]:
    """The LC_UUID of every slice (empty when a slice has none or the file is
    not a readable Mach-O), reading only headers and load commands."""
    with open(path, "rb") as fh:
        fh.seek(0, os.SEEK_END)
        file_size = fh.tell()
        if file_size < 8:
            return frozenset()
        fh.seek(0)
        head = fh.read(8)
        if len(head) < 8:
            return frozenset()
        magic, count = struct.unpack_from(">II", head, 0)
        offsets = [0]
        if magic in FAT_MAGICS:
            width = 32 if magic == 0xCAFEBABF else 20
            table_bytes = count * width
            if 8 + table_bytes > file_size:
                return frozenset()
            table = fh.read(table_bytes)
            if len(table) < table_bytes:
                return frozenset()
            offsets = []
            for index in range(count):
                at = index * width
                if magic == 0xCAFEBABF:
                    offsets.append(struct.unpack_from(">Q", table, at + 8)[0])
                else:
                    offsets.append(struct.unpack_from(">I", table, at + 8)[0])
        uuids = []
        for offset in offsets:
            if offset + 32 > file_size:
                return frozenset()
            fh.seek(offset)
            hdr = fh.read(32)
            if len(hdr) < 32:
                return frozenset()
            order = "<" if struct.unpack_from("<I", hdr, 0)[0] in (0xFEEDFACE, 0xFEEDFACF) else ">"
            smagic = struct.unpack_from(order + "I", hdr, 0)[0]
            if smagic not in (0xFEEDFACE, 0xFEEDFACF):
                return frozenset()
            is_64 = smagic == 0xFEEDFACF
            hdr_len = 32 if is_64 else 28
            ncmds = struct.unpack_from(order + "I", hdr, 16)[0]
            sizeofcmds = struct.unpack_from(order + "I", hdr, 20)[0]
            rem = file_size - offset
            want = (hdr_len + sizeofcmds) if (sizeofcmds or ncmds == 0) else rem
            chunk_len = min(want, rem)
            if chunk_len <= 32:
                slice_head = hdr[:chunk_len]
            else:
                slice_head = hdr + fh.read(chunk_len - 32)
            uuid = _thin_uuid(slice_head, 0)
            if uuid is None:
                return frozenset()
            uuids.append(uuid)
        return frozenset(uuids)


def macho_files(app: Path) -> list[str]:
    contents = app / "Contents"
    if contents.is_symlink() or not contents.is_dir():
        return []
    found: list[str] = []
    stack: list[tuple[str, str]] = [(os.fspath(contents), "Contents/")]
    while stack:
        cur, rel_prefix = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append((entry.path, f"{rel_prefix}{entry.name}/"))
                        elif entry.is_file(follow_symlinks=False):
                            if is_macho(Path(entry.path)):
                                found.append(f"{rel_prefix}{entry.name}")
                    except OSError:
                        pass
        except OSError:
            pass
    found.sort()
    return found


def check(
    app: Path, bundle_map: dict, notices: Path | None = None, ghostty_revision: str | None = None,
    tree_revisions: dict[str, str] | None = None,
) -> list[str]:
    notices = notices or app / "Contents/Resources/THIRD_PARTY_LICENSES.md"
    sections = set(MARKER.findall(notices.read_text(encoding="utf-8"))) if notices.is_file() else set()
    errors = []
    reasons: dict[object, str] = {}
    toolchains = None

    def toolchain_manifest():
        nonlocal toolchains
        if toolchains is None:
            module = _toolchain_notices()
            toolchains = (module, module.load())
        return toolchains

    def requirement_holds(need: str, owner: str, binary: str | None = None) -> bool:
        kind, _, value = need.partition(":")
        if kind in ("rust-std", "zig-std"):
            module, manifest = toolchain_manifest()
            if kind == "rust-std":
                if binary is None:
                    raise SystemExit(f"check_bundle_notices: rust-std applies to a Mach-O entry, not {owner!r}")
                problems = module.rust_std_problems(manifest, app, binary)
            else:
                problems = module.zig_std_problems(manifest, app)
            if problems:
                reasons[(need, binary)] = "; ".join(problems)
            return not problems
        if kind == "first-party":
            return _non_empty(app / "Contents/Resources/LICENSE")
        if kind == "section":
            return value in sections
        if kind == "file":
            return _non_empty(app / value)
        if kind == "ghostty-license-tree":
            revisions = {REQUIRED_RESOURCES[0]: ghostty_revision} if ghostty_revision else {}
            revisions.update(tree_revisions or {})
            problem = ghostty_license_tree_problem(app / value, revisions.get(value))
            if problem is not None:
                reasons[need] = problem
            return problem is None
        raise SystemExit(f"check_bundle_notices: unknown requirement {need!r} in entry {owner!r}")

    def missing(owner: str, need: str) -> str:
        reason = reasons.get(need) or reasons.get((need, owner))
        return f"{owner}: missing notice {need}" + (f" ({reason})" if reason else "")

    mapped = {entry["path"] for entry in bundle_map.get("resources", [])}
    for path in REQUIRED_RESOURCES:
        if (app / path).exists() and path not in mapped:
            errors.append(f"{path}: bundled, but no bundle-map.json resources entry covers it")
    # Third-party data that is not a Mach-O (themes and similar): when the
    # bundle has the path, its notices must be there too.
    for entry in bundle_map.get("resources", []):
        if (app / entry["path"]).exists():
            for need in entry["notices"]:
                if not requirement_holds(need, entry["path"]):
                    errors.append(missing(entry["path"], need))

    def is_copy_of(rel: str, source: str) -> bool | str:
        """True when <rel> is a copy of <source>, False when it is not (or
        the bundle has no <source>), an error when that cannot be told."""
        if not (app / source).is_file():
            return False
        ours, theirs = macho_uuids(app / rel), macho_uuids(app / source)
        if not ours or not theirs:
            missing_uuid = rel if not ours else source
            return (f"{rel}: cannot tell whether it is a copy of {source} "
                    f"({missing_uuid} has no LC_UUID in some slice), so which notices it needs is unknown")
        return ours == theirs

    for rel in macho_files(app):
        entries = [e for e in bundle_map["entries"] if fnmatch.fnmatchcase(rel, e["path"])]
        if not entries:
            errors.append(f"{rel}: Mach-O that no bundle-map entry covers")
            continue
        needs: list[tuple[str, str]] = []
        for entry in entries:
            needs += [(entry["path"], need) for need in entry["notices"]]
            source = entry.get("copy_of")
            if source is None:
                continue
            copy = is_copy_of(rel, source)
            if isinstance(copy, str):
                errors.append(copy)
            elif copy:
                needs += [(e["path"], need) for e in bundle_map["entries"]
                          if fnmatch.fnmatchcase(source, e["path"]) for need in e["notices"]]
        seen = set()
        for owner, need in needs:
            if need in seen:
                continue
            seen.add(need)
            if not requirement_holds(need, owner, rel):
                errors.append(missing(rel, need))
        # Rust code can land in a binary that the map does not expect (Xcode
        # merges a framework's static code, as it once did Iroh.framework's,
        # into Contents/MacOS/cmux in Release), so every Mach-O is scanned
        # for rustc's std paths.
        if "rust-std" not in seen:
            module, _ = toolchain_manifest()
            commits = module.rustc_commits(app / rel)
            if commits:
                errors.append(f"{rel}: links the Rust standard library of rustc {', '.join(commits)}, but no bundle-map entry for it requires rust-std")
    return errors


def _non_empty(path: Path) -> bool:
    """A non-empty file; a `.gz` one (a notice shipped gzip-compressed, like
    CEF's CREDITS.html.gz) must decompress whole to non-empty text."""
    if not (path.is_file() and path.stat().st_size > 0):
        return False
    if path.suffix != ".gz":
        return True
    try:
        return len(gzip.decompress(path.read_bytes())) > 0
    except (OSError, EOFError):
        return False


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("app", type=Path)
    parser.add_argument("--map", type=Path, default=HERE / "bundle-map.json")
    parser.add_argument("--notices", type=Path, help="check this THIRD_PARTY_LICENSES.md instead of the bundled one (a candidate before a build)")
    parser.add_argument("--tree-revision", action="append", default=[], help="PATH=SHA: the Ghostty commit a bundled license tree at PATH must name (e.g. Contents/Resources/ghostty-next-licenses=<ghostty-next gitlink>)")
    parser.add_argument("--ghostty-revision", help="the Ghostty commit the app was built from; a bundled Ghostty license tree must name it")
    args = parser.parse_args(argv)
    tree_revisions = {}
    for item in args.tree_revision:
        path, sep, revision = item.partition("=")
        if not sep or not revision:
            parser.error(f"--tree-revision needs PATH=SHA, not {item!r}")
        tree_revisions[path] = revision
    errors = check(args.app, json.loads(args.map.read_text(encoding="utf-8")), args.notices, args.ghostty_revision, tree_revisions)
    for error in errors:
        print(f"error: {error}", file=sys.stderr)
    if errors:
        print(f"check_bundle_notices: {len(errors)} problem(s) in {args.app}", file=sys.stderr)
        return 1
    print(f"check_bundle_notices: every Mach-O in {args.app} has its notices")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
