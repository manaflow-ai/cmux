#!/usr/bin/env python3
"""Every OS symbol an app bundle binds at launch must exist on the macOS this host runs.

usage: floor_symbols.py APP_OR_DMG [--json PATH]

Run it on the oldest macOS the app supports (the macos_26 runner pool). For every Mach-O in the bundle it lists the
strong imports (`dyld_info -imports`, `[weak-import]` lines left out) whose dylib is an OS one (/usr/lib or
/System), opens that dylib here and looks each symbol up (`dlsym`). A symbol this OS does not have is the crash
dyld gives at launch ("Symbol not found ... Expected in: /usr/lib/swift/libswiftos.dylib"), so any such symbol fails
the check, and the check names every one of them, in every binary, where dyld stops at the first.

Why (cmux#72783): NIGHTLY 4683992994101 and 4684397173601 died at launch on macOS 26.3. ResizeStepLog (#66627)
called `Logger.isEnabled(type:)`, which the SDK compiles at the macOS 14 floor with no availability warning (the
Swift overlay's declaration carries no `@available` newer than Logger's own), but only a newer libswiftos exports.
Neither the compiler nor a launch on the macOS 27 build hosts can see that; a lookup on the old OS can.

Exit 0: every strong OS import resolves. Exit 1: some do not (listed). Exit 2: the check could not run.
"""
from __future__ import annotations

import argparse
import ctypes
import json
import os
import re
import subprocess
import sys
import tempfile

IMPORT = re.compile(r"^\s*0x[0-9A-Fa-f]+\s+(\S+)\s+(\[weak-import\]\s+)?\(from ([^)]+)\)\s*$")
OS_PREFIXES = ("/usr/lib/", "/System/")
RTLD_LAZY = 0x1
MACHO_MAGICS = {b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca"}


def leaf(path: str) -> str:
    """The name `dyld_info -imports` gives a dylib: its file name, no `.dylib`, no trailing version (`libz.1` -> `libz`)."""
    name = os.path.basename(path)
    if name.endswith(".dylib"):
        name = name[: -len(".dylib")]
        name = re.sub(r"(\.[0-9]+)+$", "", name)
    return name


def parse_imports(text: str) -> list[tuple[str, str]]:
    """(symbol, from-leaf) of every strong import in `dyld_info -imports` output."""
    out = []
    for line in text.splitlines():
        m = IMPORT.match(line)
        if m and not m.group(2):
            out.append((m.group(1), m.group(3)))
    return out


def parse_linked(text: str) -> list[str]:
    """Load paths in `dyld_info -linked_dylibs` output (the attributes column, weak-link and the like, dropped)."""
    out = []
    for line in text.splitlines():
        line = line.strip()
        if not line or line.endswith(":") or line.startswith("attributes"):
            continue
        out.append(line.split()[-1])
    return out


def is_macho(path: str) -> bool:
    try:
        if os.path.islink(path) or not os.path.isfile(path):
            return False
        with open(path, "rb") as f:
            return f.read(4) in MACHO_MAGICS
    except OSError:
        return False


def machos(app: str) -> list[str]:
    found = []
    for root, _dirs, files in os.walk(app):
        for name in files:
            path = os.path.join(root, name)
            if is_macho(path):
                found.append(path)
    return sorted(found)


def dyld_info(flag: str, path: str) -> str:
    r = subprocess.run(["dyld_info", "-arch", "arm64", flag, path], capture_output=True, text=True, timeout=600)
    if r.returncode != 0:
        # A binary without an arm64 slice (an x86_64-only helper) is not one this Mac loads.
        if "arm64" in r.stderr:
            return ""
        raise RuntimeError(f"dyld_info {flag} {path}: {r.stderr.strip()}")
    return r.stdout


class Resolver:
    def __init__(self) -> None:
        self.libc = ctypes.CDLL(None)
        self.libc.dlopen.restype = ctypes.c_void_p
        self.libc.dlopen.argtypes = [ctypes.c_char_p, ctypes.c_int]
        self.libc.dlsym.restype = ctypes.c_void_p
        self.libc.dlsym.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
        self.handles: dict[str, int | None] = {}

    def handle(self, path: str) -> int | None:
        if path not in self.handles:
            self.handles[path] = self.libc.dlopen(path.encode(), RTLD_LAZY) or None
        return self.handles[path]

    def has(self, dylib: str, symbol: str) -> bool:
        h = self.handle(dylib)
        if h is None:
            return False
        # dlsym takes the C name: the Mach-O symbol without its leading underscore.
        name = symbol[1:] if symbol.startswith("_") else symbol
        return bool(self.libc.dlsym(h, name.encode()))


def check_binary(path: str, resolver: Resolver) -> tuple[int, list[dict]]:
    linked = parse_linked(dyld_info("-linked_dylibs", path))
    by_leaf = {leaf(p): p for p in linked if p.startswith(OS_PREFIXES)}
    checked, missing = 0, []
    for symbol, source in parse_imports(dyld_info("-imports", path)):
        dylib = by_leaf.get(source)
        if dylib is None:
            continue  # the app's own frameworks (@rpath), or a flat lookup
        checked += 1
        if resolver.handle(dylib) is None:
            missing.append({"binary": path, "symbol": symbol, "dylib": dylib, "why": "dylib not on this OS"})
        elif not resolver.has(dylib, symbol):
            missing.append({"binary": path, "symbol": symbol, "dylib": dylib, "why": "symbol not found"})
    return checked, missing


def demangle(symbols: list[str]) -> dict[str, str]:
    try:
        r = subprocess.run(["xcrun", "swift-demangle", "--simplified"], input="\n".join(symbols), capture_output=True,
                           text=True, timeout=60)
        lines = r.stdout.splitlines()
        return dict(zip(symbols, lines)) if r.returncode == 0 and len(lines) == len(symbols) else {}
    except (OSError, subprocess.SubprocessError):
        return {}


def mount_dmg(dmg: str, into: str) -> str:
    mount = os.path.join(into, "mnt")
    os.makedirs(mount)
    r = subprocess.run(["hdiutil", "attach", "-nobrowse", "-readonly", "-noverify", "-mountpoint", mount, dmg],
                       capture_output=True, text=True, timeout=600)
    if r.returncode != 0:
        raise RuntimeError(f"hdiutil attach {dmg}: {r.stderr.strip()}")
    apps = [n for n in os.listdir(mount) if n.endswith(".app")]
    if not apps:
        raise RuntimeError(f"{dmg}: no .app inside")
    return os.path.join(mount, apps[0])


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("bundle", help="an .app, or a .dmg with one")
    ap.add_argument("--json", help="write the result here")
    args = ap.parse_args(argv)
    os_version = subprocess.run(["sw_vers", "-productVersion"], capture_output=True, text=True).stdout.strip()
    with tempfile.TemporaryDirectory() as tmp:
        mounted = None
        try:
            app = args.bundle
            if app.endswith(".dmg"):
                app = mount_dmg(app, tmp)
                mounted = os.path.dirname(app)
            resolver, checked, missing = Resolver(), 0, []
            binaries = machos(app)
            for path in binaries:
                n, m = check_binary(path, resolver)
                checked += n
                missing += m
        except (OSError, RuntimeError, subprocess.SubprocessError) as e:
            print(f"floor symbols: cannot-run: {e}", file=sys.stderr)
            return 2
        finally:
            if mounted:
                subprocess.run(["hdiutil", "detach", "-force", mounted], capture_output=True, timeout=120)
    names = demangle(sorted({m["symbol"] for m in missing}))
    for m in missing:
        m["demangled"] = names.get(m["symbol"], "")
        m["binary"] = os.path.relpath(m["binary"], app)
    result = {"os": os_version, "binaries": len(binaries), "imports_checked": checked, "missing": missing}
    if args.json:
        with open(args.json, "w") as f:
            json.dump(result, f, indent=2)
    print(f"floor symbols on macOS {os_version}: {len(binaries)} binaries, {checked} strong OS imports checked, "
          f"{len(missing)} missing")
    for m in missing:
        print(f"  MISSING {m['symbol']} {m['demangled'] and '(' + m['demangled'] + ') '}in {m['dylib']} "
              f"({m['why']}), imported by {m['binary']}")
    if missing:
        print("A strong import this macOS lacks: the app dies at launch here (dyld: Symbol not found). Guard the call "
              "with `if #available` when the SDK marks it, or use an API this macOS has (cmux#72783).")
    return 1 if missing else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
