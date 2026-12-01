#!/usr/bin/env python3
"""One variable per `@ObservationIgnored` (the Release app's compile).

`@ObservationIgnored` is an accessor macro, and it applies to a single variable. A
declaration list under it (`@ObservationIgnored var a: A?, b: B?`) compiles in the Debug
package build that PRs check, then fails the app's Release compile with "accessor macro
'ObservationIgnored()' can only apply to a single variable". Two landings did this on
2026-12-01 (CloudService, AgentPaneModel), and each left feat-cmux-next with no NIGHTLY
until it was fixed.

Scans every `Sources/` directory under the given roots (default: Packages/macOS) for a
`var`/`let` under `@ObservationIgnored` on the same line whose declaration has a comma at
bracket depth 0 before any `=` (tuple, closure, generic and collection types are nested
and do not count). Exit 1 with one line per finding.

Usage: check-observation-ignored-one-var.py [ROOT ...]
"""
import os
import re
import sys

DECL = re.compile(r"@ObservationIgnored\b.*?\b(?:var|let)\s")


def strip_line_comment(line):
    """`line` without any trailing `//` comment outside double-quoted strings."""
    in_string = escaped = False
    for i, ch in enumerate(line):
        if escaped:
            escaped = False
        elif ch == "\\":
            escaped = True
        elif ch == '"':
            in_string = not in_string
        elif not in_string and line.startswith("//", i):
            return line[:i]
    return line


def declares_several(line):
    """True when the `@ObservationIgnored` declaration on `line` lists more than one variable."""
    code = strip_line_comment(line)
    match = DECL.search(code)
    if not match:
        return False
    depth, in_string = 0, False
    for ch in code[match.end():].replace("->", "  "):
        if ch == '"':
            in_string = not in_string
        if in_string:
            continue
        if ch in "([{<":
            depth += 1
        elif ch in ")]}>":
            depth -= 1
        elif depth == 0 and ch == "=":
            return False
        elif depth == 0 and ch == ",":
            return True
    return False


def check(roots):
    findings = []
    for root in roots:
        for dirpath, _, files in os.walk(root):
            if os.sep + "Sources" + os.sep not in dirpath + os.sep:
                continue
            for filename in sorted(files):
                if not filename.endswith(".swift"):
                    continue
                path = os.path.join(dirpath, filename)
                with open(path, encoding="utf-8") as handle:
                    for index, line in enumerate(handle.read().split("\n")):
                        if declares_several(line):
                            findings.append(f"{path}:{index + 1}: several variables under one @ObservationIgnored "
                                            f"(the Release compile refuses it): one declaration per line\n    {line.strip()}")
    return findings


if __name__ == "__main__":
    found = check(sys.argv[1:] or ["Packages/macOS"])
    for finding in found:
        print(finding)
    sys.exit(1 if found else 0)
