#!/usr/bin/env python3
"""Check Swift namespace declarations without interpreting literal/comment braces."""

import multiprocessing
import os
import re
import subprocess
import sys
import threading
from swift_source_mask import mask_swift_source

import argparse
import bisect
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument('--baseline', required=True)
parser.add_argument('--general-baseline', required=True)
parser.add_argument('--enum-roots', nargs='+', required=True)
parser.add_argument('--type-roots', nargs='+', required=True)
# Generated, shrink-only list of namespace types that predate the rule
# covering them. --update-ratchet seeds it when absent and otherwise only
# drops entries that are fixed; it never adds to an existing file.
parser.add_argument('--ratchet')
parser.add_argument('--update-ratchet', action='store_true')
parser.add_argument('--fix', action='store_true', help='rewrite safe namespace declarations and rerun the check')
parser.add_argument('--files-from', help='only inspect the newline-delimited Swift paths in this file')
args = parser.parse_args()
if args.update_ratchet and not args.ratchet:
    parser.error('--update-ratchet needs --ratchet')
baseline_path = args.baseline
general_baseline_path = args.general_baseline
roots = args.type_roots
enum_roots = [Path(root) for root in args.enum_roots]
enum_root_prefixes = tuple(
    os.path.abspath(root).rstrip(os.sep) + os.sep for root in args.enum_roots
)
enum_root_exact = frozenset(os.path.abspath(root) for root in args.enum_roots)
requested_files = None
if args.files_from:
    requested_files = {
        os.path.normpath(line.strip())
        for line in open(args.files_from, encoding="utf-8")
        if line.strip()
    }

baseline = set()
if os.path.exists(baseline_path):
    for raw in open(baseline_path, encoding="utf-8"):
        entry = raw.strip()
        if entry and not entry.startswith("#"):
            baseline.add(entry)

ratchet = set()
if args.ratchet and os.path.exists(args.ratchet):
    for raw in open(args.ratchet, encoding="utf-8"):
        entry = raw.strip()
        if entry and not entry.startswith("#"):
            ratchet.add(entry)
ratchet_seen = set()
ratchet_new = set()
fixes = {}
fixed_declarations = set()
# (module, name) of each enum the fix turns into a struct, whose `import enum` lines must follow it.
converted_enums = set()

general_baseline = set()
if os.path.exists(general_baseline_path):
    for raw in open(general_baseline_path, encoding="utf-8"):
        entry = raw.rstrip("\n")
        if entry and not entry.startswith("#"):
            general_baseline.add(entry)

# Attributes and modifiers in any order: `public nonisolated enum`,
# `nonisolated public enum` and `@MainActor public final class` all count.
DECL = re.compile(
    r"(?m)^(?P<indent>[ \t]*)(?P<head>(?:(?:@\w+(?:\([^)]*\))?|public|package|internal|open|final|"
    r"private|fileprivate|nonisolated|indirect)[ \t]+)*"
    r"(?P<kind>struct|class|enum|actor)[ \t]+(?P<name>\w+))"
)
EXT = re.compile(r"(?m)^[ \t]*(?:@\w+(?:\([^)]*\))?[ \t]+)*"
                 r"(?:(?:public|package|internal|private|fileprivate)[ \t]+)?"
                 r"extension[ \t]+(?P<name>[\w.]+)")
MEMBER = re.compile(
    r"\b(case|init|func|var|let|subscript|struct|class|enum|actor|typealias)\b"
)
MARKER = re.compile(r"lint:allow|TRANSITIONAL|carve-out|justification|sanctioned", re.I)
# Protocols whose requirements are static by design; conformers are
# intentionally never instantiated.
STATIC_KEY_PROTOCOLS = re.compile(
    r"\b(PreferenceKey|EnvironmentKey|FocusedValueKey|LayoutValueKey|"
    r"TransactionKey|ContainerValueKey|EntryKey)\b"
)


def schedule_fix(path, original, masked, match, declares_init):
    """Convert a safe namespace declaration and add its explicit initializer.

    DECLARES_INIT: the type (its body or an extension in the file) already declares an initializer, so an added
    `init() {}` could redeclare it (2081d2319a4 added `public init() {}` next to DaemonCapabilities' `private
    init() {}` and the package stopped compiling); such a type is left for a manual conversion.
    """
    declaration = (path, match.start())
    if declaration in fixed_declarations:
        return
    brace = masked.find("{", match.end())
    if brace < 0:
        return
    kind = match.group("kind")
    line = original.count(chr(10), 0, match.start()) + 1
    if kind in ("class", "actor"):
        print(
            f"SKIP   namespace-type autofix     {path}:{line} "
            f"{kind} {match.group('name')} requires a manual conversion; --fix will not change its semantics"
        )
        return
    if declares_init:
        print(
            f"SKIP   namespace-type autofix     {path}:{line} "
            f"{kind} {match.group('name')} already declares an init: make one init visible by hand; "
            "--fix will not add a second one"
        )
        return
    visibility = "public" if "public" in match.group("head") else "package"
    isolation = "nonisolated " if "nonisolated" in match.group("head") else ""
    indent = match.group("indent")
    initializer = f"\n{indent}    {visibility} {isolation}init() {{}}"
    edits = fixes.setdefault(path, [])
    if kind == "enum":
        edits.append((match.start("kind"), match.end("kind"), "struct"))
        # Only a top-level enum is importable as `import enum Module.Name`; a nested `Owner.Name` is not, and its
        # bare name may belong to another top-level type of the module (review F1 of #45122).
        top_level = masked.count("{", 0, match.start()) == masked.count("}", 0, match.start())
        module = declaring_module(path)
        if module and top_level:
            converted_enums.add((module, match.group("name")))
    edits.append((brace + 1, brace + 1, initializer))
    fixed_declarations.add(declaration)


def declaring_module(path):
    """The Swift module a package source declares into: the directory after `Sources` (None outside a package)."""
    parts = Path(path).parts
    if "Sources" in parts:
        index = parts.index("Sources")
        if index + 1 < len(parts) - 1:
            return parts[index + 1]
    return None


# `import enum Module.Name`, with any attributes and access level before it.
KIND_IMPORT = (
    r"(?m)^(?P<lead>[ \t]*(?:@\w+(?:\([^)]*\))?[ \t]+)*"
    r"(?:(?:public|package|internal|fileprivate|private)[ \t]+)?import[ \t]+)enum"
    r"(?P<tail>[ \t]+{module}\.{name}\b)"
)


def rewrite_kind_imports():
    """An enum the fix turns into a struct can no longer be imported as `import enum M.Name`: Swift stops with
    "'Name' was imported as 'enum', but is a struct" (8f33d7030's LaunchPriorChat broke the CmuxNext compile on
    feat-cmux-next). Rewrite every such import in the checkout's Swift sources and tests to `import struct`."""
    if not converted_enums:
        return
    patterns = [
        re.compile(KIND_IMPORT.replace("{module}", re.escape(module)).replace("{name}", re.escape(name)))
        for module, name in sorted(converted_enums)
    ]
    swift_enum_paths = []
    for top in ("Packages", "ios"):
        if not os.path.isdir(top):
            continue
        stack = [top]
        while stack:
            cur = stack.pop()
            try:
                with os.scandir(cur) as it:
                    for entry in it:
                        name = entry.name
                        try:
                            if entry.is_dir(follow_symlinks=False):
                                if name not in (".build", "build", "node_modules", ".git"):
                                    stack.append(entry.path)
                            elif name.endswith(".swift"):
                                swift_enum_paths.append(entry.path)
                        except OSError:
                            pass
            except OSError:
                pass
    for path in swift_enum_paths:
        if True:
            if True:
                source = open(path, encoding="utf-8", errors="replace").read()
                if "import" not in source:
                    continue
                rewritten = source
                for pattern in patterns:
                    rewritten = pattern.sub(r"\g<lead>struct\g<tail>", rewritten)
                if rewritten != source:
                    with open(path, "w", encoding="utf-8") as out:
                        out.write(rewritten)
                    print(f"fixed enum imports of converted namespace types in {path}")


def write_fixes():
    for path, edits in fixes.items():
        source = open(path, encoding="utf-8", errors="replace").read()
        for start, end, replacement in sorted(edits, reverse=True):
            source = source[:start] + replacement + source[end:]
        with open(path, "w", encoding="utf-8") as out:
            out.write(source)
        print(f"fixed namespace declarations in {path}")
    rewrite_kind_imports()


_BRACE_RE = re.compile(r"[{}]")
_PRIV_INIT_RE = re.compile(r"\b(private|fileprivate)\b")
_STATIC_CLASS_RE = re.compile(r"\b(static|class)\b")
_ENUM_RE = re.compile(r"\benum\s+(\w+)[^{]*\{")
_CASE_LINE_RE = re.compile(r"(^|\n)\s*(indirect\s+)?case\s")
_CLASS_MEMBER_B = re.compile(rb"\bclass\b[^\n]*\b(?:func|var|let|subscript)\b")


def body_and_end(src, brace):
    depth = 1
    for m in _BRACE_RE.finditer(src, brace + 1):
        if m.group(0) == "{":
            depth += 1
        else:
            depth -= 1
            if depth == 0:
                return src[brace + 1:m.start()]
    return src[brace + 1:max(brace + 1, len(src) - 1)]


def _top_level_spaces(body):
    if "{" not in body and "}" not in body:
        return body
    out = []
    depth = 0
    pos = 0
    for m in _BRACE_RE.finditer(body):
        s = m.start()
        if depth == 0:
            out.append(body[pos:s])
        else:
            out.append(" " * (s - pos))
        ch = m.group(0)
        if depth == 0:
            out.append(ch)
        else:
            out.append(" ")
        depth += 1 if ch == "{" else -1
        pos = m.end()
    if depth == 0:
        out.append(body[pos:])
    else:
        out.append(" " * (len(body) - pos))
    return "".join(out)


def tally(body, counts):
    brace_pos = []
    depths_after = []
    if "{" in body or "}" in body:
        d = 0
        for m in _BRACE_RE.finditer(body):
            d += 1 if m.group(0) == "{" else -1
            brace_pos.append(m.start())
            depths_after.append(d)
    for mm in MEMBER.finditer(body):
        if brace_pos:
            idx = bisect.bisect_left(brace_pos, mm.start())
            if idx > 0 and depths_after[idx - 1] != 0:
                continue
        kw = mm.group(0)
        line_start = body.rfind("\n", 0, mm.start()) + 1
        prefix = body[line_start:mm.start()]
        if "//" in prefix:
            continue
        if kw in ("struct", "enum", "actor", "typealias"):
            continue
        if kw == "class":
            continue  # nested class decl; `class func/var` is seen by func/var
        if kw == "case":
            counts["cases"] += 1
        elif kw == "init":
            if _PRIV_INIT_RE.search(prefix):
                counts["private_inits"] += 1
            else:
                counts["open_inits"] += 1
        elif _STATIC_CLASS_RE.search(prefix):
            counts["statics"] += 1
        else:
            counts["instances"] += 1


_seed_ratchet = bool(args.update_ratchet and not os.path.exists(args.ratchet))


def _scan_namespace_file(path):
    with open(path, "rb") as handle:
        raw_b = handle.read()
    if b"static" not in raw_b and (b"class" not in raw_b or _CLASS_MEMBER_B.search(raw_b) is None):
        return None
    if b"struct" not in raw_b and b"class" not in raw_b and b"enum" not in raw_b and b"actor" not in raw_b:
        return None
    abs_path = os.path.abspath(path)
    in_enum_root = abs_path in enum_root_exact or abs_path.startswith(enum_root_prefixes)
    if not in_enum_root and b"public" not in raw_b and b"package" not in raw_b:
        return None
    original = raw_b.decode("utf-8", errors="replace")
    if "\r" in original:
        original = original.replace("\r\n", "\n").replace("\r", "\n")
    src = mask_swift_source(original)
    lines = original.split("\n")

    out_lines = []
    seen_keys = []
    new_keys = []
    file_fail = False

    ext_counts = {}
    if "extension" in src:
        for em in EXT.finditer(src):
            brace = src.find("{", em.end())
            if brace < 0:
                continue
            name = em.group("name").split(".")[-1]
            counts = ext_counts.setdefault(
                name,
                {"cases": 0, "private_inits": 0, "open_inits": 0,
                 "statics": 0, "instances": 0},
            )
            tally(body_and_end(src, brace), counts)

    if in_enum_root and "enum" in src and "static" in src:
        for enum in _ENUM_RE.finditer(src):
            name = enum.group(1)
            body = body_and_end(src, enum.end() - 1)
            if "static" not in body:
                continue
            top = _top_level_spaces(body)
            if _CASE_LINE_RE.search(top):
                continue
            line = src.count('\n', 0, enum.start()) + 1
            context = '\n'.join(lines[max(0, line - 3):line])
            if 'lint:allow' in context or f'namespace-enum\t{path}\t{name}' in general_baseline:
                continue
            out_lines.append(
                f'ERROR   namespace-enum               {path}:{line}  enum {name} (caseless, static members) -> scope onto the owning type'
            )
            if args.fix:
                # The matching namespace-type finding adds the same
                # initializer; this schedules the enum conversion once.
                m = re.search(
                    rf"(?m)^(?P<indent>[ \t]*)(?P<head>(?:(?:@\w+(?:\([^)]*\))?|public|package|internal|open|final|private|fileprivate|nonisolated|indirect)[ \t]+)*)(?P<kind>enum)[ \t]+(?P<name>{re.escape(name)})\b",
                    src,
                )
                if m:
                    inits = {"cases": 0, "private_inits": 0, "open_inits": 0,
                             "statics": 0, "instances": 0}
                    tally(body, inits)
                    ext = ext_counts.get(name, {})
                    declared = inits["private_inits"] + inits["open_inits"]
                    declared += ext.get("private_inits", 0) + ext.get("open_inits", 0)
                    schedule_fix(path, original, src, m, declares_init=declared > 0)
            file_fail = True

    for m in DECL.finditer(src):
        head = m.group("head")
        if "public" not in head and "package" not in head:
            continue
        brace = src.find("{", m.end())
        if brace < 0:
            continue
        conformances = src[m.end():brace]
        if STATIC_KEY_PROTOCOLS.search(conformances):
            continue
        counts = {"cases": 0, "private_inits": 0, "open_inits": 0,
                  "statics": 0, "instances": 0}
        tally(body_and_end(src, brace), counts)
        ext = ext_counts.get(m.group("name"))
        if ext:
            for key in counts:
                counts[key] += ext[key]
        if counts["statics"] == 0 or counts["instances"] > 0:
            continue
        if m.group("kind") == "enum":
            if counts["cases"] > 0:
                continue
        else:
            if counts["open_inits"] > 0:
                continue
        line = src.count("\n", 0, m.start()) + 1
        ctx = "\n".join(lines[max(0, line - 4):line])
        if MARKER.search(ctx):
            continue
        if f"{path}:{m.group('name')}" in baseline:
            continue
        if f"namespace-type\t{path}\t{m.group('name')}" in general_baseline:
            continue
        key = f"{path}:{m.group('name')}"
        if key in ratchet:
            seen_keys.append(key)
            continue
        if _seed_ratchet:
            new_keys.append(key)
            continue
        out_lines.append(
            f"ERROR   namespace-type               {path}:{line}  "
            f"{m.group('kind')} {m.group('name')} (all-static public "
            "surface, not instantiable) -> extension on the receiver "
            "type or an instantiated value with injected dependencies"
        )
        if args.fix:
            schedule_fix(path, original, src, m, declares_init=counts["private_inits"] > 0)
        file_fail = True

    if not out_lines and not seen_keys and not new_keys and not file_fail:
        return None
    return (out_lines, seen_keys, new_keys, file_fail)


candidate_paths = []
for root in roots:
    if not os.path.isdir(root):
        continue
    stack = [root]
    while stack:
        cur = stack.pop()
        subdirs = []
        swifts = []
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    name = entry.name
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            if name not in (".build", "Tests") and not name.endswith(".xcstrings.d"):
                                subdirs.append(entry.path)
                            continue
                    except OSError:
                        continue
                    if name.endswith(".swift") and not name.endswith("Tests.swift"):
                        swifts.append((name, entry.path))
        except OSError:
            continue
        if swifts:
            swifts.sort(key=lambda item: item[0])
            for _, path in swifts:
                if requested_files is not None and os.path.normpath(path) not in requested_files:
                    continue
                candidate_paths.append(path)
        for d in reversed(subdirs):
            stack.append(d)

fail = False
results = None
if (
    not args.fix
    and len(candidate_paths) >= 128
    and sys.modules.get(__name__) is not None
    and len(threading.enumerate()) == 1
):
    workers = min(os.cpu_count() or 1, 8)
    if workers > 1:
        try:
            ctx = multiprocessing.get_context("fork")
            chunk = max(16, min(128, len(candidate_paths) // (workers * 8)))
            with ctx.Pool(processes=workers) as pool:
                results = pool.map(_scan_namespace_file, candidate_paths, chunksize=chunk)
        except Exception:
            results = None

if results is None:
    results = [_scan_namespace_file(p) for p in candidate_paths]

for res in results:
    if res is None:
        continue
    out_lines, seen_keys, new_keys, file_fail = res
    for msg in out_lines:
        print(msg)
    if seen_keys:
        ratchet_seen.update(seen_keys)
    if new_keys:
        ratchet_new.update(new_keys)
    if file_fail:
        fail = True

RATCHET_HEADER = """\
# Generated by `NAMESPACE_RATCHET_UPDATE=1 scripts/lint-ios-package-conventions.sh`.
# Namespace types (all-static public surface) that predate the rule that
# flags them. This list only shrinks: new offenders fail the lint, and an
# entry whose type is fixed, renamed or deleted fails as stale until its
# line goes. Fix one when you touch its file (an extension on the receiver
# type, or a value the caller builds), then rerun the command above.
"""

if args.ratchet:
    if args.update_ratchet:
        entries = ratchet_seen | ratchet_new
        with open(args.ratchet, "w", encoding="utf-8") as out:
            out.write(RATCHET_HEADER)
            out.writelines(f"{entry}\n" for entry in sorted(entries))
        print(f"ratchet: {len(entries)} entries ({len(ratchet - ratchet_seen)} dropped, {len(ratchet_new)} seeded)")
    else:
        for entry in sorted(ratchet - ratchet_seen):
            path, _, name = entry.rpartition(":")
            if requested_files is not None and os.path.normpath(path) not in requested_files:
                continue
            print(
                f"ERROR   namespace-ratchet-stale      {path}:0  {name} is fixed or gone "
                f"-> delete its line from {args.ratchet}"
            )
            fail = True

if args.fix and fixes:
    write_fixes()
    # Re-run without --fix so the command reports any unsafe or remaining
    # findings and verifies that every mechanical edit is actually clean.
    rerun = [arg for arg in sys.argv[1:] if arg != "--fix"]
    sys.exit(subprocess.run([sys.executable, sys.argv[0], *rerun]).returncode)

sys.exit(1 if fail else 0)
