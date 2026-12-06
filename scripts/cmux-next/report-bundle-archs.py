#!/usr/bin/env python3
"""List every Mach-O file in an app bundle with its architectures, and the ones that lack an architecture.

    report-bundle-archs.py APP [--want x86_64] [--summary FILE] [--strict]

The on-demand Intel build (.github/workflows/cmux-next-intel-build.yml) runs it on the universal app: a
Mach-O without x86_64 is something an Intel Mac cannot run (a helper, a bundled binary, a framework). It
prints one line per file and, with --summary, appends a Markdown table of the missing ones. Exit 0
unless --strict and something lacks the wanted architecture.
"""
from __future__ import annotations

import argparse
import os
import subprocess
import sys

MACHO_MAGICS = {
    b"\xfe\xed\xfa\xce", b"\xce\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xcf\xfa\xed\xfe",
    b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca", b"\xca\xfe\xba\xbf", b"\xbf\xba\xfe\xca",
}


def is_macho(path: str) -> bool:
    try:
        with open(path, "rb") as f:
            magic = f.read(4)
    except OSError:
        return False
    if magic not in MACHO_MAGICS:
        return False
    if magic == b"\xca\xfe\xba\xbe":
        # Java class files share the fat magic; a fat Mach-O has a small arch count next.
        with open(path, "rb") as f:
            f.seek(4)
            count = int.from_bytes(f.read(4), "big")
        return 0 < count < 20
    return True


def archs(path: str) -> list[str]:
    out = subprocess.run(["lipo", "-archs", path], capture_output=True, text=True)
    return out.stdout.split() if out.returncode == 0 else []


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("app")
    ap.add_argument("--want", default="x86_64")
    ap.add_argument("--summary")
    ap.add_argument("--strict", action="store_true")
    a = ap.parse_args()
    missing: list[tuple[str, list[str]]] = []
    total = 0
    for dirpath, _dirs, files in os.walk(a.app):
        for name in files:
            p = os.path.join(dirpath, name)
            if os.path.islink(p) or not os.path.isfile(p) or not is_macho(p):
                continue
            total += 1
            rel = os.path.relpath(p, a.app)
            got = archs(p)
            print(f"{' '.join(got) or '?':<16} {rel}")
            if a.want not in got:
                missing.append((rel, got))
    print(f"\n{total} Mach-O files; {len(missing)} without {a.want}")
    for rel, got in missing:
        print(f"::warning title=no {a.want}::{rel} ({' '.join(got) or 'unreadable'})")
    if a.summary:
        with open(a.summary, "a", encoding="utf-8") as s:
            s.write(f"\n### Mach-O files without {a.want}: {len(missing)} of {total}\n\n")
            if missing:
                s.write("| file | archs |\n|---|---|\n")
                for rel, got in missing:
                    s.write(f"| `{rel}` | {' '.join(got) or '?'} |\n")
    return 1 if a.strict and missing else 0


if __name__ == "__main__":
    sys.exit(main())
