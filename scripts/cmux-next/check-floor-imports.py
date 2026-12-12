#!/usr/bin/env python3
"""Every system symbol a built cmux binary imports strongly must exist on the oldest macOS it is checked against.

Why: the macOS 27.2 SDK declares `os.Logger.isEnabled(type:)` as macOS 11 API, so a macOS 14 target compiles it with no
availability warning, but the symbol (`_$s2os6LoggerV9isEnabled4type...`) is missing from macOS 26.3's libswiftos. The
DEV app died at launch there ("dyld: Symbol not found", cmux screen-share-remote-commands-timing run 46815048731). The
compiler cannot see this class; the link step can. This reads each Mach-O's strong imports and linked libraries
(`dyld_info -imports -dependents`: the bind table `nm -m -u` prints, in 0.2 s instead of minutes for the 137 MB
CmuxNextApp), keeps the ones bound to a system library (/usr/lib, /System) that is not weak-linked, and looks each up
in that library's exports, following re-exported libraries:

- `--floor-sdk SDK`: the exports an SDK's .tbd stubs list (any Mac; use the oldest SDK at hand, e.g. Xcode 26.6's
  MacOSX26.sdk). An SDK's stubs list its newest point release, so this catches what is newer than that SDK.
- default: the running OS's own libraries (`dyld_info -exports`, the shared cache included). Run it on the oldest macOS
  a runner has (a macOS 26 VM): exact for that OS.

    scripts/cmux-next/check-floor-imports.py [--floor-sdk SDK] [--json] PATH...   (a .app, a directory or a binary)

Exit 0: nothing missing; 1: missing symbols, one `MISSING <symbol> from <library> in <binary>` line each; 2: misuse.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from pathlib import Path
from typing import Callable, Iterable

MACHO_MAGICS = {b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca"}
DYLD_IMPORT = re.compile(r"^\s+0x[0-9A-Fa-f]+\s+(\S+)\s+(\[weak-import\]\s+)?\(from\s+([^)]+)\)\s*$")
DYLD_DEPENDENT = re.compile(r"^\s+((?:[a-z-]+,)*[a-z-]+\s+)?(/\S.*|@\S.*)$")
SYSTEM_PREFIXES = ("/usr/lib/", "/System/")


def short_name(install_name: str) -> str:
    """The name `nm -m` prints for a library: `libswiftos` for /usr/lib/swift/libswiftos.dylib, `Foundation` for
    /System/Library/Frameworks/Foundation.framework/Versions/C/Foundation."""
    base = install_name.rsplit("/", 1)[-1]
    if ".framework/" in install_name:
        return base
    return base.split(".", 1)[0]


def parse_dyld_imports(text: str) -> tuple[list[tuple[str, str]], dict[str, tuple[str, bool]]]:
    """`dyld_info -imports -dependents` output -> ([(symbol, library short name)] of the strong imports,
    {short name: (install name, weak-linked)})."""
    imports: list[tuple[str, str]] = []
    libs: dict[str, tuple[str, bool]] = {}
    section = ""
    for line in text.splitlines():
        stripped = line.strip()
        if stripped.startswith("-") and stripped.endswith(":"):
            section = stripped
            continue
        if section == "-imports:":
            m = DYLD_IMPORT.match(line)
            if m and not m.group(2):
                imports.append((m.group(1), m.group(3)))
        elif section == "-linked_dylibs:":
            m = DYLD_DEPENDENT.match(line)
            if m:
                attributes = (m.group(1) or "").strip().split(",")
                libs[short_name(m.group(2).strip())] = (m.group(2).strip(), "weak-link" in attributes)
    return sorted(set(imports)), libs


def parse_dyld_exports(text: str) -> tuple[set[str], list[str]]:
    """`dyld_info -exports -dependents` output -> (exported symbols, re-exported libraries)."""
    symbols: set[str] = set()
    reexports: list[str] = []
    for line in text.splitlines():
        parts = line.split()
        # `0x... _sym`, or `[re-export] _sym (_other from libfoo)` for one symbol another library defines.
        if len(parts) >= 2 and (parts[0].startswith("0x") or parts[0] == "[re-export]") and parts[1].startswith("_"):
            symbols.add(parts[1])
        elif len(parts) == 2 and parts[0] == "re-export":
            reexports.append(parts[1])
    return symbols, reexports


TBD_KEY = re.compile(r"^\s*(?:-\s+)?([a-z-]+):\s*(.*)$")
TBD_TOKEN = re.compile(r"'([^']*)'|([^\s,\[\]']+)")
OBJC_PREFIXES = {
    "objc-classes": ("_OBJC_CLASS_$_", "_OBJC_METACLASS_$_"),
    "objc-eh-types": ("_OBJC_EHTYPE_$_",),
    "objc-ivars": ("_OBJC_IVAR_$_",),
}
SYMBOL_KEYS = {"symbols", "weak-symbols", "thread-local-symbols", *OBJC_PREFIXES}


def parse_tbd(text: str) -> dict[str, tuple[set[str], list[str]]]:
    """A .tbd (v4, one or more documents) -> {install name: (exported symbols, re-exported libraries)}. Every target is
    read: an export for any architecture counts. `undefineds` sections are skipped."""
    docs: dict[str, tuple[set[str], list[str]]] = {}
    for doc in re.split(r"^--- !tapi-tbd", text, flags=re.M):
        name_m = re.search(r"^install-name:\s*'?([^'\n]+)'?", doc, flags=re.M)
        if not name_m:
            continue
        symbols: set[str] = set()
        reexports: list[str] = []
        section = ""
        key = ""
        for line in doc.splitlines():
            if line.strip() == "...":
                break
            if re.match(r"^[a-z-]+:", line):
                section = line.split(":", 1)[0]
            m = TBD_KEY.match(line)
            rest = line
            if m:
                key = m.group(1)
                rest = m.group(2)
            if section not in ("exports", "reexports", "reexported-libraries") or key == "targets":
                continue
            tokens = [a or b for a, b in TBD_TOKEN.findall(rest)]
            if section == "reexported-libraries" and key == "libraries":
                reexports.extend(t for t in tokens if t.startswith("/"))
            elif key in SYMBOL_KEYS:
                for token in tokens:
                    if key in OBJC_PREFIXES:
                        symbols.update(p + token for p in OBJC_PREFIXES[key])
                    else:
                        symbols.add(token)
        name = name_m.group(1).strip()
        # `$ld$previous$OLD$$1$FROM$TO$SYM$`: a symbol that moved here; a binary for an OS in [FROM, TO) binds it
        # to OLD (a Swift overlay folded into its framework, e.g. /usr/lib/swift/libswiftWebKit.dylib). OLD exports it.
        for symbol in list(symbols):
            if symbol.startswith("$ld$previous$"):
                parts = symbol.split("$")
                # The symbol may hold `$` itself (Swift's `_$s...`): everything between the OS range and the last `$`.
                if len(parts) >= 10 and parts[3].startswith("/"):
                    prior = docs.setdefault(parts[3], (set(), []))
                    prior[0].add("$".join(parts[8:-1]))
        merged = docs.setdefault(name, (set(), []))
        merged[0].update(symbols)
        merged[1].extend(reexports)
    return docs


def missing(imports: list[tuple[str, str]], libs: dict[str, tuple[str, bool]],
            exports_of: Callable[[str], set[str] | None]) -> list[tuple[str, str]]:
    """The strong imports from non-weak system libraries that the library (with its re-exports) does not export:
    [(symbol, install name)]. A library `exports_of` cannot read (None) is reported once as missing itself."""
    out = []
    for symbol, lib in imports:
        install, weak = libs.get(lib, ("", False))
        if not install or weak or not install.startswith(SYSTEM_PREFIXES):
            continue
        exported = exports_of(install)
        if exported is None:
            out.append(("<library>", install))
        elif symbol not in exported:
            out.append((symbol, install))
    return sorted(set(out))


def closure(read: Callable[[str], tuple[set[str], list[str]] | None]) -> Callable[[str], set[str] | None]:
    """Exports of a library and every library it re-exports, recursively, cached."""
    cache: dict[str, set[str] | None] = {}

    def exports(install: str, seen: frozenset[str] = frozenset()) -> set[str] | None:
        if install in cache:
            return cache[install]
        got = read(install)
        if got is None:
            cache[install] = None
            return None
        symbols, reexports = got
        total = set(symbols)
        for sub in reexports:
            if sub not in seen:
                total |= exports(sub, seen | {install}) or set()
        cache[install] = total
        return total

    return exports


def run(argv: list[str]) -> str:
    return subprocess.run(argv, capture_output=True, text=True, check=False).stdout


def os_reader(install: str) -> tuple[set[str], list[str]] | None:
    text = run(["xcrun", "dyld_info", "-exports", "-dependents", install])
    if "-exports:" not in text:
        return None
    return parse_dyld_exports(text)


def sdk_reader(sdk: Path) -> Callable[[str], tuple[set[str], list[str]] | None]:
    docs: dict[str, tuple[set[str], list[str]]] = {}
    loaded: set[Path] = set()

    def read(install: str) -> tuple[set[str], list[str]] | None:
        # No early return on `docs`: another stub's `$ld$previous` lines may have named this library already, and
        # its own stub still has to be read.
        stub = sdk / install.lstrip("/")
        candidates = [stub.with_suffix(".tbd"), Path(str(stub) + ".tbd")]
        if ".framework/" in install:
            fw = install.split(".framework/", 1)[0] + ".framework"
            name = fw.rsplit("/", 1)[-1][: -len(".framework")]
            candidates.append(sdk / fw.lstrip("/") / f"{name}.tbd")
        if install.startswith("/usr/lib/system/"):
            candidates.append(sdk / "usr/lib/libSystem.B.tbd")
        overlay = re.fullmatch(r"/usr/lib/swift/libswift(\w+)\.dylib", install)
        if overlay:
            # A Swift overlay folded into its framework: the framework's stub lists it as `$ld$previous`.
            name = overlay.group(1)
            candidates.append(sdk / f"System/Library/Frameworks/{name}.framework/{name}.tbd")
        for path in candidates:
            if path.is_file() and path not in loaded:
                loaded.add(path)
                parsed = parse_tbd(path.read_text(errors="replace"))
                for doc_name, (doc_symbols, doc_reexports) in parsed.items():
                    merged = docs.setdefault(doc_name, (set(), []))
                    merged[0].update(doc_symbols)
                    merged[1].extend(doc_reexports)
                if path == candidates[0] and install not in parsed and parsed:
                    # The stub at the library's own path names another install name (an overlay whose stub is its
                    # framework's): the library at this path forwards to it.
                    docs.setdefault(install, (set(), []))[1].append(next(iter(parsed)))
        return docs.get(install)

    return read


def macho_files(paths: Iterable[Path]) -> list[Path]:
    found = []
    for root in paths:
        walk = [root] if root.is_file() else [Path(d) / f for d, _, fs in os.walk(root) for f in fs]
        for path in walk:
            try:
                if path.is_symlink() or not path.is_file():
                    continue
                with path.open("rb") as handle:
                    if handle.read(4) in MACHO_MAGICS:
                        found.append(path)
            except OSError:
                continue
    return sorted(set(found))


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("paths", nargs="+", type=Path)
    ap.add_argument("--floor-sdk", type=Path, help="check against this SDK's .tbd stubs instead of the running OS")
    ap.add_argument("--json", action="store_true")
    args = ap.parse_args(argv)
    if args.floor_sdk and not args.floor_sdk.is_dir():
        print(f"no SDK at {args.floor_sdk}", file=sys.stderr)
        return 2
    exports_of = closure(sdk_reader(args.floor_sdk) if args.floor_sdk else os_reader)
    binaries = macho_files(args.paths)
    if not binaries:
        print("no Mach-O file under " + ", ".join(map(str, args.paths)), file=sys.stderr)
        return 2
    problems = []
    for binary in binaries:
        # arm64 only: a universal framework's x86_64 slice imports names arm64 never had (`_objc_msgSend_stret`,
        # `_opendir$INODE64`), which no arm64 OS exports. A binary with no arm64 slice prints nothing and is skipped.
        imports, libs = parse_dyld_imports(run(["xcrun", "dyld_info", "-arch", "arm64", "-imports", "-dependents",
                                                str(binary)]))
        for symbol, install in missing(imports, libs, exports_of):
            problems.append({"binary": str(binary), "symbol": symbol, "library": install})
    against = f"SDK {args.floor_sdk}" if args.floor_sdk else "this OS (" + run(["sw_vers", "-productVersion"]).strip() + ")"
    if args.json:
        print(json.dumps({"against": against, "binaries": len(binaries), "missing": problems}, indent=2))
    else:
        for p in problems:
            print(f"MISSING {p['symbol']} from {p['library']} in {p['binary']}")
        print(f"check-floor-imports: {len(binaries)} binaries against {against}: {len(problems)} missing")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
