#!/usr/bin/env python3
"""Compile-free catch for the Swift error "method cannot be declared public because its parameter/result uses an
internal type" (and the same for var/subscript/init/typealias), the class that kept failing the Release nightly
build after a debug build or a package test passed it.

Leo, 2026-12-05: "we should be able to, based off our stuff, make/get a linter of sorts that can catch-all on these
without even needing to compile".

Per SwiftPM target (a directory under a Sources/ root), collect the top-level type names declared at a lower access level
(no modifier = internal, private, fileprivate) and not also declared public/open in the same target, then flag every
public/open declaration whose signature (the text up to its `{`, `=` or end of line) names one of them. A name that
is also declared elsewhere in the target at public level, or is a generic parameter of the signature, is skipped.
The scan is textual: it can miss (a typealias chain) but a hit is a compile error unless the file has an
`// access-lint: ignore` comment on the declaration line.

usage: lint-swift-public-api-access.py [ROOT ...]   (default: the repo's Packages/ and Sources/)
exit 1 with one `path:line: message` per finding.
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

TYPE_DECL = re.compile(
    r"^\s*(?P<mods>(?:(?:@\w+(?:\([^)]*\))?|public|open|internal|private|fileprivate|final|indirect|package)\s+)*)"
    r"(?:struct|class|enum|protocol|actor|typealias)\s+(?P<name>[A-Za-z_]\w*)")
PUB_DECL = re.compile(
    r"^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:public|open)\s+(?!import\b)(?:(?:final|static|class|override|mutating|nonisolated|"
    r"convenience|required|indirect|lazy|weak|unowned|dynamic|nonmutating|distributed|@\w+)\s+)*"
    r"(?P<kind>func|var|let|init|subscript|typealias|struct|class|enum|protocol|actor)\b(?P<rest>.*)$")
IGNORE = "access-lint: ignore"


def strip(line: str) -> str:
    line = re.sub(r"//.*", "", line)
    return re.sub(r'"(?:\\.|[^"\\])*"', '""', line)


def target_of(path: Path) -> Path:
    parts = path.parts
    for i in range(len(parts) - 1, -1, -1):
        if parts[i] == "Sources" and i + 1 < len(parts) - 1:
            return Path(*parts[: i + 2])
    return path.parent


def level(mods: str) -> str:
    m = set(mods.split())
    if m & {"public", "open"}:
        return "public"
    return "low"


def scan_decls(text: str):
    """Yield (lineno, level, name) for each type declared at file top level or nested in a type (not in a func)."""
    for n, raw in enumerate(text.splitlines(), 1):
        line = strip(raw)
        m = TYPE_DECL.match(line)
        if m:
            yield n, level(m.group("mods")), m.group("name"), len(raw) - len(raw.lstrip())
        # a type declared after a `{` on the same line (`enum Outer { struct State {} }`) is nested
        for k in [k for k, ch in enumerate(line) if ch == "{"]:
            inner = TYPE_DECL.match(line[k + 1:])
            if inner:
                yield n, level(inner.group("mods")), inner.group("name"), 1


def signature(lines: list[str], i: int, kind: str) -> str:
    """The declaration's own text: its first line for a stored property or typealias, and for a func, init or
    subscript every line up to the one that closes its parameter list (its result type follows on that line)."""
    out, depth = [], 0
    for j in range(i, min(i + 40, len(lines))):
        s = strip(lines[j])
        for k, ch in enumerate(s):
            if ch in "([":
                depth += 1
            elif ch in ")]":
                depth -= 1
            elif ch in "{=" and depth <= 0 and not (ch == "=" and s[k - 1:k + 1] in ("==", "!=", "<=", ">=")):
                out.append(s[:k])
                return " ".join(out)
        out.append(s)
        if kind in ("var", "let", "typealias") or (depth <= 0 and "(" in " ".join(out)):
            break
    return " ".join(out)


EXT_DECL = re.compile(r"^\s*(?:(?:@\w+(?:\([^)]*\))?|public|open|internal|private|fileprivate)\s+)*extension\s+(?P<name>[A-Za-z_][\w.]*)")


def enclosing_is_low(lines: list[str], i: int, low_names: set[str]) -> bool:
    """A member of a type that is not public itself: Swift caps its effective access at the type's, so a `public`
    on it never makes the error (cmux#74798's CI fast guards: public lets inside internal WebAuthn structs). The
    enclosing declaration is the nearest line above at a smaller indent; an extension counts as its extended type."""
    indent = len(lines[i]) - len(lines[i].lstrip())
    if indent == 0:
        return False
    for j in range(i - 1, -1, -1):
        raw = strip(lines[j])
        if not raw.strip():
            continue
        if len(raw) - len(raw.lstrip()) >= indent:
            continue
        m = TYPE_DECL.match(raw)
        if m:
            return level(m.group("mods")) != "public"
        e = EXT_DECL.match(raw)
        if e:
            return e.group("name").split(".")[-1] in low_names
        if raw.strip().startswith("}"):
            continue
        return False
    return False


def enclosing_generics(lines: list[str], i: int) -> set[str]:
    """Generic parameters of every type declaration enclosing line i (`class C<Hidden>`): in scope in its members."""
    out: set[str] = set()
    indent = len(lines[i]) - len(lines[i].lstrip())
    for j in range(i - 1, -1, -1):
        if indent == 0:
            break
        raw = strip(lines[j])
        if not raw.strip() or len(raw) - len(raw.lstrip()) >= indent:
            continue
        indent = len(raw) - len(raw.lstrip())
        m = TYPE_DECL.match(raw)
        if m:
            g = re.match(r"\s*<([^>]*)>", raw[m.end():])
            if g:
                out |= {x.strip().split(":")[0].strip() for x in g.group(1).split(",")}
    return out


def lint(roots: list[Path]) -> list[str]:
    files = [p for r in roots for p in (r.rglob("*.swift") if r.is_dir() else [r])
             if "/Tests/" not in str(p) and "/.build/" not in str(p) and "/checkouts/" not in str(p)]
    by_target: dict[Path, list[Path]] = {}
    for p in files:
        by_target.setdefault(target_of(p), []).append(p)
    findings = []
    for target, paths in sorted(by_target.items()):
        texts = {p: p.read_text(encoding="utf-8", errors="replace") for p in paths}
        low: dict[str, tuple[Path, int]] = {}
        pub: set[str] = set()
        for p, t in texts.items():
            for n, lv, name, indent in scan_decls(t):
                if lv == "public" or indent > 0:
                    # a nested type's name is scoped by its parent (many types nest a `State`): skip the name
                    pub.add(name)
                else:
                    low.setdefault(name, (p, n))
        # a same-named public type anywhere in the target, or a name declared at both levels, is ambiguous: skip it
        names = {k for k in low if k not in pub}
        if not names:
            continue
        # a module-qualified name (`CmuxHomeCore.Message`) is another module's type, not this target's
        pat = re.compile(r"(?<![\w.])(" + "|".join(sorted(map(re.escape, names), key=len, reverse=True)) + r")\b")
        for p, t in texts.items():
            lines = t.splitlines()
            for i, raw in enumerate(lines):
                if IGNORE in raw:
                    continue
                m = PUB_DECL.match(strip(raw))
                if not m or m.group("kind") in ("struct", "class", "enum", "protocol", "actor"):
                    continue
                if enclosing_is_low(lines, i, set(low)):
                    continue
                sig = signature(lines, i, m.group('kind'))
                sig_head = re.sub(r"^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:\w+\s+)*?(?:func|var|let|init|subscript|typealias)\s+\w*", "", sig)
                generics = set(re.findall(r"<([^>]*)>", sig_head.split("(")[0]))
                gp = {g.strip().split(":")[0].strip() for gs in generics for g in gs.split(",")}
                gp |= enclosing_generics(lines, i)
                for hit in sorted(set(pat.findall(sig_head)) - gp):
                    where, line = low[hit]
                    findings.append(f"{p}:{i + 1}: public {m.group('kind')} uses the non-public type {hit} "
                                    f"(declared {where}:{line}); Swift: \"cannot be declared public because its "
                                    f"parameter/result uses an internal type\". Make {hit} public or this declaration "
                                    f"internal, or add `// {IGNORE}`.")
    return findings


def main(argv: list[str]) -> int:
    roots = [Path(a) for a in argv] or [Path(r) for r in ("Packages", "Sources") if Path(r).exists()]
    found = lint(roots)
    for f in found:
        print(f)
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
