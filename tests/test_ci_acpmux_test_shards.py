#!/usr/bin/env python3
"""acpmux's in-crate test modules sit in shards: no new test module or test fn joins without its shard's gate.

Leo, 2026-11-23: "always be rethinkig why things are the way they are."

One rustc compiled acpmux's lib with all ~305k lines of its #[cfg(test)] modules and peaked past a
16 GiB machine before codegen. crates/acpmux/build.rs `test_shards` turns ACPMUX_TEST_SHARD
(hub, server, cli, rest) into cfg(acpmux_tests_<shard>), and each test module's gate names its
shard. This checks that:

- every test module declaration in the crate carries a shard gate (a plain #[cfg(test)] test module
  would compile and run in every shard), or its file opens with `#![cfg(acpmux_tests_<shard>)]`, or is a seam: a test module other code reaches into (a
  hook, a test keychain, the test allocator) stays #[cfg(test)] in every shard, and each of its test
  functions carries #[cfg(acpmux_tests_<shard>)] so it still runs in one shard only;
- a module's shard is its top-level module's (hub, server, cli; everything else is rest);
- build.rs names every shard.

The modules and test fns that predate the gates are listed in tests/acpmux_test_shards_baseline.txt.
The list only shrinks: a listed module that is gated (or gone) must leave it, and a file's count of
ungated test fns may not grow. Gating them all (and emptying the list) is cmux#66007's job.
"""

from __future__ import annotations

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
SRC = ROOT / "cmux-tui/crates/acpmux/src"
SHARDS = {"hub", "server", "cli"}
BASELINE = ROOT / "tests/acpmux_test_shards_baseline.txt"
UNGATED = re.compile(r"^cmux-tui/crates/acpmux/src/(\S+):\d+: test module `(\w+)` has no shard gate")
STRAY = re.compile(r"^cmux-tui/crates/acpmux/src/(\S+):\d+: test fn outside a test module has no shard cfg")

TEST_MOD = re.compile(
    r"^\s*#\[cfg\(([^\n]*)\)\]\n((?:\s*#\[[^\]]*\]\n)*)\s*(?:pub(?:\([^)]*\))?\s+)?mod\s+(\w+)\s*(?:;|\{)",
    re.M,
)


def is_test_module(name: str, attrs: str) -> bool:
    # Every module only a test build compiles counts, whatever its name: a `bench`, `stress` or
    # `gates` module under a plain #[cfg(test)] compiled into every shard (68 tests, 2026-11-29).
    # A test-only helper with no test fn of its own passes as a seam with nothing to check.
    return True


TEST_ATTR = re.compile(r"^(\s*)#\[(?:test|tokio::test|rstest|test_case)\b", re.M)
FN_SHARD = re.compile(r"#\[cfg\((?:acpmux_tests_(\w+)|all\(test, acpmux_tests_(\w+)\b[^\n]*)\)\]")


def module_file(file: pathlib.Path, name: str, attrs: str) -> pathlib.Path | None:
    path = re.search(r'path\s*=\s*"([^"]+)"', attrs)
    if path:
        return file.parent / path.group(1)
    base = file.parent if file.name in ("mod.rs", "lib.rs") else file.parent / file.stem
    for candidate in (base / f"{name}.rs", base / name / "mod.rs"):
        if candidate.exists():
            return candidate
    return None


def inline_body(text: str, brace: int) -> tuple[int, int]:
    depth = 0
    for i in range(brace, len(text)):
        if text[i] == "{":
            depth += 1
        elif text[i] == "}":
            depth -= 1
            if depth == 0:
                return brace, i
    return brace, len(text)


def seam_failures(child: pathlib.Path, want: str, span: tuple[int, int] | None = None) -> list[str] | None:
    """None when the module (the file `child`, or `span` of it for an inline one) is no seam (a test fn
    with no shard cfg); else its fns in the wrong shard."""
    text = child.read_text(encoding="utf-8")
    lo, hi = span or (0, len(text))
    wrong = []
    for m in TEST_ATTR.finditer(text, lo, hi):
        before = text[: m.start()].rstrip().rsplit("\n", 1)[-1].strip()
        shard = re.fullmatch(r"#\[cfg\(acpmux_tests_(\w+)\)\]", before)
        if not shard:
            return None
        if shard.group(1) != want:
            wrong.append(f"{child.relative_to(ROOT)}:{text.count(chr(10), 0, m.start()) + 1}: test in shard {shard.group(1)}, its module's is {want}")
    return wrong


INNER_SHARD = re.compile(r"(?:\s*//[^\n]*\n)*\s*#!\[cfg\(acpmux_tests_(\w+)\)\]")


def inner_shard(child: pathlib.Path) -> re.Match | None:
    """A file's own gate: `#![cfg(acpmux_tests_<shard>)]` before its first item, for a `#[cfg(test)] mod x;`
    whose declaring file is over the huge-files line, where the longer outer cfg would grow it."""
    return INNER_SHARD.match(child.read_text(encoding="utf-8")) if child.exists() else None


def top_module(file: pathlib.Path) -> str:
    rel = file.relative_to(SRC)
    if len(rel.parts) > 1:
        return rel.parts[0]
    return rel.stem


def stray_test_fns(file: pathlib.Path, text: str, want: str, test_spans: list[tuple[int, int]]) -> list[str]:
    """Test fns in a production file, outside every test module, need a shard cfg of their own."""
    wrong = []
    for m in TEST_ATTR.finditer(text):
        if any(lo <= m.start() <= hi for lo, hi in test_spans):
            continue
        line_end = text.find("\n", m.start())
        if "\\n" in text[m.start() : line_end if line_end >= 0 else len(text)]:
            continue  # a `#[test]` inside a string literal (a fixture crate's source)
        before = text[: m.start()].rstrip().rsplit("\n", 1)[-1].strip()
        shard = FN_SHARD.fullmatch(before)
        where = f"{file.relative_to(ROOT)}:{text.count(chr(10), 0, m.start()) + 1}"
        if not shard:
            wrong.append(f"{where}: test fn outside a test module has no shard cfg (write #[cfg(acpmux_tests_{want})])")
        elif (shard.group(1) or shard.group(2)) != want:
            wrong.append(f"{where}: test fn in shard {shard.group(1) or shard.group(2)}, its module's is {want}")
    return wrong


def ratchet(failures: list[str]) -> tuple[list[str], int]:
    """Drop the failures the baseline lists; add one for each baseline line that no longer fails."""
    modules: set[tuple[str, str]] = set()
    strays: dict[str, int] = {}
    for line in BASELINE.read_text(encoding="utf-8").splitlines():
        if line.strip() and not line.startswith("#"):
            path, kind, value = line.split()
            if kind == "module":
                modules.add((path, value))
            else:
                strays[path] = int(value)
    kept, seen, fns = [], set(), {}
    for failure in failures:
        ungated, stray = UNGATED.match(failure), STRAY.match(failure)
        if ungated and ungated.groups() in modules:
            seen.add(ungated.groups())
        elif stray:
            fns[stray.group(1)] = fns.get(stray.group(1), 0) + 1
            if fns[stray.group(1)] > strays.get(stray.group(1), 0):
                kept.append(failure)
        else:
            kept.append(failure)
    for path, name in sorted(modules - seen):
        kept.append(f"{path}: test module `{name}` is gated or gone now: take its line out of {BASELINE.relative_to(ROOT)}")
    for path, count in sorted(strays.items()):
        if fns.get(path, 0) < count:
            kept.append(f"{path}: {fns.get(path, 0)} ungated test fns, the baseline says {count}: lower it in {BASELINE.relative_to(ROOT)}")
    return kept, len(seen)


def write_baseline() -> None:
    """`--write-baseline`: list today's ungated modules and test fns (used once, when the guard lands)."""
    BASELINE.write_text("", encoding="utf-8")
    failures = collect()[0]
    modules = sorted({m.groups() for m in map(UNGATED.match, failures) if m})
    strays: dict[str, int] = {}
    for m in filter(None, map(STRAY.match, failures)):
        strays[m.group(1)] = strays.get(m.group(1), 0) + 1
    lines = ["# acpmux test modules and test fns from before the shard gates (tests/test_ci_acpmux_test_shards.py).",
             "# Paths are under cmux-tui/crates/acpmux/src/. Shrink-only: gate one and take its line out; never add a line."]
    lines += [f"{path} module {name}" for path, name in modules]
    lines += [f"{path} fns {count}" for path, count in sorted(strays.items())]
    BASELINE.write_text("\n".join(lines) + "\n", encoding="utf-8")
    print(f"wrote {len(modules)} modules and {sum(strays.values())} test fns in {len(strays)} files")


def main() -> int:
    if sys.argv[1:] == ["--write-baseline"]:
        write_baseline()
        return 0
    failures, gated, seams = collect()
    failures, listed = ratchet(failures)
    if gated + listed < 1000:
        failures.append(f"only {gated + listed} test modules found; the scan no longer reads the crate")
    build = (ROOT / "cmux-tui/crates/acpmux/build.rs").read_text(encoding="utf-8")
    for shard in sorted(SHARDS | {"rest"}):
        if f'"{shard}"' not in build:
            failures.append(f"build.rs test_shards does not name shard {shard}")
    for failure in failures:
        print(f"FAIL: {failure}")
    if failures:
        return 1
    print(f"OK: {gated} acpmux test modules gated by shard, {seams} seams, {listed} on the baseline")
    return 0


def collect() -> tuple[list[str], int, int]:
    failures: list[str] = []
    gated = 0
    seams = 0
    test_files: set[pathlib.Path] = set()
    spans: dict[pathlib.Path, list[tuple[int, int]]] = {}
    tops: dict[pathlib.Path, str] = {}
    for file in sorted(SRC.rglob("*.rs")):
        if file.parts[len(SRC.parts)] == "bin":
            continue
        if file.name in ("lib.rs", "main.rs"):
            top = None
        else:
            top = top_module(file)
        text = file.read_text(encoding="utf-8")
        tops[file] = (top or "rest") if (top or "rest") in SHARDS else "rest"
        for m in TEST_MOD.finditer(text):
            cond, attrs, name = m.groups()
            if not re.match(r"test\b|all\(test\b", cond) or not is_test_module(name, attrs):
                continue
            if text[m.end() - 1] == ";":
                child = module_file(file, name, attrs)
                if child:
                    test_files.add(child.resolve())
            else:
                spans.setdefault(file, []).append(inline_body(text, m.end() - 1))
            line = text.count("\n", 0, m.start()) + 1
            where = f"{file.relative_to(ROOT)}:{line}"
            shard = re.match(r"all\(test, acpmux_tests_(\w+)\b", cond)
            if not shard and text[m.end() - 1] == ";":
                child = module_file(file, name, attrs)
                shard = inner_shard(child) if child else None
            want = (name if top is None else top)
            want = want if want in SHARDS else "rest"
            seam = None
            if not shard and text[m.end() - 1] == ";":
                child = module_file(file, name, attrs)
                seam = seam_failures(child, want) if child else None
            elif not shard:
                seam = seam_failures(file, want, inline_body(text, m.end() - 1))
            if seam is not None:
                failures.extend(seam)
                seams += 1
                continue
            if not shard:
                failures.append(f"{where}: test module `{name}` has no shard gate (write #[cfg(all(test, acpmux_tests_<shard>)...)])")
                continue
            gated += 1
            if shard.group(1) != want:
                failures.append(f"{where}: test module `{name}` is in shard {shard.group(1)}, its top module's is {want}")
    # Files the crate compiles: lib.rs and every `mod x;` or `include!` reached from another file.
    # One no module declares (an orphan `summary_tests.rs`) never builds, so it holds no test.
    declared: set[pathlib.Path] = set()
    for f in tops:
        body = f.read_text(encoding="utf-8")
        for d in re.finditer(r"((?:\s*#\[[^\]]*\]\n)*)\s*(?:pub(?:\([^)]*\))?\s+)?mod\s+(\w+)\s*;", body):
            child = module_file(f, d.group(2), d.group(1))
            if child:
                declared.add(child.resolve())
        for inc in re.finditer(r'include!\("([^"]+)"\)', body):
            child = (f.parent / inc.group(1)).resolve()
            declared.add(child)
            if any(lo <= inc.start() <= hi for lo, hi in spans.get(f, [])):
                test_files.add(child)
    # A module a test module declares (`#[path = "..."] mod gates;` in a tests file) is test code too.
    todo = list(test_files)
    while todo:
        f = todo.pop()
        if not f.exists():
            continue
        body = f.read_text(encoding="utf-8")
        for d in re.finditer(r"((?:\s*#\[[^\]]*\]\n)*)\s*(?:pub(?:\([^)]*\))?\s+)?mod\s+(\w+)\s*;", body):
            child = module_file(f, d.group(2), d.group(1))
            if child and child.resolve() not in test_files:
                test_files.add(child.resolve())
                todo.append(child.resolve())
    # A test file's own directory (`tests.rs` -> `tests/`, `x/mod.rs` -> `x/`) holds test code too.
    test_dirs = {t.parent if t.name == "mod.rs" else t.with_suffix("") for t in test_files}
    for file, want in tops.items():
        real = file.resolve()
        if real in test_files or any(d in test_dirs for d in real.parents):
            continue
        if real not in declared and file.name not in ("lib.rs", "main.rs"):
            continue
        failures.extend(stray_test_fns(file, file.read_text(encoding="utf-8"), want, spans.get(file, [])))
    return failures, gated, seams

if __name__ == "__main__":
    raise SystemExit(main())
