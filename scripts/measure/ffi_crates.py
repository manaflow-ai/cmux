#!/usr/bin/env python3
"""Code bytes per Rust crate in a linked, unstripped .so (app-ffi-size-linux.sh --crates).

Reads `nm -S --defined-only` lines on stdin and sums text symbols by the crate that
names them: legacy (_ZN) and v0 (_R) mangling, an impl's self type for `<T as X>`
paths. A generic is charged to the crate that defines it (core, alloc, serde), not
the one that instantiates it. Aliases with identical address and size count
once, using the strong symbol if there is one. Prints `ffi-crate MB NAME`,
largest first.
"""
import collections
import re
import sys


def crate(name: str) -> str:
    if name.startswith("_ZN"):
        rest = name[3:]
        m = re.match(r"(\d+)", rest)
        if not m:
            return "?"
        seg = rest[m.end():m.end() + int(m.group(1))]
        if seg.startswith("_$LT$"):
            inner = re.match(r"_\$LT\$(?:\$RF\$|mut\$u20\$|\$u5b\$)*([A-Za-z_][A-Za-z0-9_]*)", seg)
            if inner:
                return inner.group(1)
        return seg
    if name.startswith("_R"):
        m = re.search(r"C(?:s[0-9A-Za-z]*_)?(\d+)", name)
        if m:
            s = m.end()
            s += name[s:s + 1] == "_"
            return name[s:s + int(m.group(1))]
    if name.startswith("cmux_"):
        return "(cmux_ C ABI)"
    if name.startswith("sqlite3"):
        return "(sqlite C)"
    return "(C and other)"


def path(name: str, depth: int) -> str:
    """The first `depth` segments of a legacy (_ZN) path, `<T as X>` kept whole; else the crate."""
    if not name.startswith("_ZN"):
        return crate(name)
    segs, i = [], 3
    while len(segs) < depth:
        m = re.match(r"(\d+)", name[i:])
        if not m:
            break
        i += m.end()
        segs.append(name[i:i + int(m.group(1))])
        i += int(m.group(1))
    return "::".join(segs) or crate(name)


def main() -> int:
    top = int(sys.argv[1]) if len(sys.argv) > 1 else 60
    out: collections.Counter = collections.Counter()
    sub: collections.Counter = collections.Counter()
    ranges: dict[tuple[int, int], tuple[bool, str]] = {}
    for line in sys.stdin:
        fields = line.split()
        if len(fields) < 4 or fields[2] not in ("t", "T", "w", "W"):
            continue
        address, size = (int(field, 16) for field in fields[:2])
        if not size:
            continue
        span = (address, size)
        candidate = (fields[2].lower() == "w", fields[3])
        if span not in ranges or candidate < ranges[span]:
            ranges[span] = candidate

    syms: list[tuple[int, str]] = []
    total = 0
    for (_, size), (_, name) in ranges.items():
        total += size
        out[crate(name)] += size
        sub[path(name, 2)] += size
        syms.append((size, name))
    print(f"ffi-crate-total {total / 1e6:.3f} MB in sized text symbols")
    for k, v in out.most_common(top):
        print(f"ffi-crate {v / 1e6:8.3f} {k}")
    for k, v in sub.most_common(top):
        print(f"ffi-module {v / 1e6:8.3f} {k}")
    for n, name in sorted(syms, reverse=True)[:top]:
        print(f"ffi-symbol {n / 1e6:8.3f} {name[:300]}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
