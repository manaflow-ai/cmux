#!/usr/bin/env python3
"""A Swift Testing `@Test(arguments:)` never reads a main-actor value; the macro reads it from a nonisolated context.

Leo, 2026-11-29: "a lot of these should be deterministic/should honestly block changes from going in, like this is
lint level stuff you would've seen block scompiles and thereforeshouldnt merge".

cmux#67167 added `@Test(arguments: [closed, link])` to `@MainActor struct UnpinInEveryMenuTests`, whose `closed` and
`link` were plain `static let`s, so main-actor isolated. The `@Test` macro expands the arguments into a nonisolated
function, so `CmuxNextAppTests` stopped compiling ("expression is 'async' but is not marked with 'await'") and stayed
red on feat-cmux-next from 12:24Z until cmux#67885 (16:09Z) marked the three statics `nonisolated`. The PR's own
test-target compile (fleet-test-compile.yml) runs once at the ready-to-land label, and the PR was pushed again after
its label, so nothing compiled the merged test target before it landed.

This check reads Swift source (no compiler, about a second for every package) and names that shape:

  A name in a `@Test(... arguments: ...)` expression is main-actor when it is
    - a `static` member (bare `name`, `Self.name` or `Type.name`, the type declared in the same file) of a type that
      is `@MainActor`, or of any type not marked `nonisolated` in a target built with `.defaultIsolation(MainActor.self)`;
    - or a file-scope `let`/`var`/`func` in such a target;
  and the member or global is not itself declared `nonisolated`.

Names it cannot resolve in the file (another file's type, a framework's) are not judged: no guess. The fix is
`nonisolated static let` (the value must be `Sendable`), as `AgentChatRefusalReasonTests` does.

  python3 scripts/cmux-next/check-test-arguments-isolation.py [--root REPO] [FILE ...]

Exits 1 with `path:line: ...` per hit, 0 when clean. With FILEs it reads only those (the pre-push gate's changed
files); without, every `Packages/**/Tests/**/*.swift`. Handbook: cmuxterm-hq docs/handbook/test-argument-reads-main-actor.md.
"""
from __future__ import annotations

import argparse
import bisect
import multiprocessing
import os
import re
import sys
import threading
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
INPUTS = ("Packages/**/Tests/**/*.swift", "Packages/**/Package.swift")

TYPE_DECL = re.compile(
    r"(?P<attrs>(?:@[\w.]+(?:\([^)]*\))?\s+|(?:public|internal|private|fileprivate|package|final|nonisolated|"
    r"indirect)\s+)*)(?P<kind>struct|class|enum|actor|extension)\s+(?P<name>[A-Za-z_][\w.]*)[^{;]*\{"
)
MEMBER_DECL = re.compile(
    r"(?P<mods>(?:@[\w.]+(?:\([^)]*\))?\s+|(?:public|internal|private|fileprivate|package|final|nonisolated|static|"
    r"class|lazy|override)\s+)*)(?:let|var|func)\s+(?P<name>[A-Za-z_]\w*)"
)
TEST_ATTR = re.compile(r"@Test\s*\(")
NAME_REF = re.compile(r"(?<![\w.$])(?:(?P<qual>Self|[A-Z]\w*)\s*\.\s*)?(?P<name>[a-z_]\w*)\b(?!\s*:)")


_STRIP_NEXT = re.compile(r'//|/\*|#*(?:"""|")')
_BLOCK_TOK = re.compile(r"/\*|\*/")
_NON_NL = re.compile(r"[^\n]+")
_STR_STOP_NO_HASH = {
    '"': re.compile(r'[\\"]'),
    '"""': re.compile(r'\\|"""'),
}
_PAIR_RE: dict[str, re.Pattern[str]] = {
    "{}": re.compile(r"[{}]"),
    "()": re.compile(r"[()]"),
}


def _blank_span(chunk: str) -> str:
    if "\n" not in chunk:
        return " " * len(chunk)
    return _NON_NL.sub(lambda m: " " * len(m.group(0)), chunk)


def _walk_packages(root: Path) -> tuple[list[Path], list[Path]]:
    """Walk `root/Packages` once, pruning `.build` and `.git`, returning sorted manifests and test Swift files."""
    packages_dir = root / "Packages"
    if not packages_dir.is_dir():
        return [], []
    manifests: list[Path] = []
    test_swifts: list[Path] = []
    stack = [(os.fspath(packages_dir), False)]
    while stack:
        cur, in_tests = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    name = entry.name
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            if name in (".build", ".git"):
                                continue
                            if not in_tests and name == "Sources":
                                continue
                            stack.append((entry.path, in_tests or name == "Tests"))
                            continue
                    except OSError:
                        continue
                    if name == "Package.swift":
                        manifests.append(Path(entry.path))
                    elif in_tests and name.endswith(".swift"):
                        test_swifts.append(Path(entry.path))
        except OSError:
            pass
    manifests.sort()
    test_swifts.sort()
    return manifests, test_swifts


def strip_comments_and_strings(text: str) -> str:
    """Blank comments and string literals, keeping offsets and newlines, so braces and names in them are not read."""
    out: list[str] = []
    i, last, n = 0, 0, len(text)
    while i < n:
        m = _STRIP_NEXT.search(text, i)
        if m is None:
            break
        pos = m.start()
        tok = m.group(0)
        if tok == "//":
            j = text.find("\n", pos + 2)
            j = n if j < 0 else j
            if pos > last:
                out.append(text[last:pos])
            out.append(" " * (j - pos))
            last = i = j
        elif tok == "/*":
            depth, j = 1, pos + 2
            while j < n and depth:
                bm = _BLOCK_TOK.search(text, j)
                if bm is None:
                    j = n
                    break
                depth += 1 if bm.group(0) == "/*" else -1
                j = bm.end()
            if pos > last:
                out.append(text[last:pos])
            out.append(_blank_span(text[pos:j]))
            last = i = j
        else:
            hashes_len = len(tok) - (3 if tok.endswith('"""') else 1)
            quote = '"""' if tok.endswith('"""') else '"'
            end = quote + "#" * hashes_len
            body_start = m.end()
            if hashes_len:
                found = text.find(end, body_start)
                j = n if found < 0 else found + len(end)
            else:
                stop = _STR_STOP_NO_HASH[quote]
                cur = body_start
                j = n
                while cur < n:
                    sm = stop.search(text, cur)
                    if sm is None:
                        j = n
                        break
                    if sm.group(0) == "\\":
                        cur = sm.start() + 2
                        continue
                    j = sm.end()
                    break
            blank_end = max(body_start, j - len(end))
            if body_start > last:
                out.append(text[last:body_start])
            if blank_end > body_start:
                out.append(_blank_span(text[body_start:blank_end]))
            if j > blank_end:
                out.append(text[blank_end:j])
            last = i = j
    if last == 0:
        return text
    if last < n:
        out.append(text[last:])
    return "".join(out)


def matching(text: str, open_at: int, pair: str = "{}") -> int:
    pat = _PAIR_RE.get(pair)
    if pat is None:
        pat = _PAIR_RE[pair] = re.compile("[" + re.escape(pair) + "]")
    depth = 0
    open_ch = pair[0]
    for m in pat.finditer(text, open_at):
        if m.group(0) == open_ch:
            depth += 1
        else:
            depth -= 1
            if depth == 0:
                return m.start()
    return len(text) - 1


def test_target_modes(root: Path, manifests: list[Path] | None = None) -> tuple[list[Path], list[Path]]:
    """(test dirs built with .defaultIsolation(MainActor.self), test dirs in Swift 5 language mode), per Package.swift.

    Swift 5 mode reports a nonisolated read of a main-actor value as a warning, not an error, so its targets compile
    and this check skips them (MessagesLabHomeTests builds `@Test(arguments: titles)` from main-actor statics).
    """
    dirs: list[Path] = []
    v5: list[Path] = []
    if manifests is None:
        manifests, _ = _walk_packages(root)
    for manifest in manifests:
        if ".build" in manifest.parts:
            continue
        raw = manifest.read_text(encoding="utf-8", errors="replace")
        text = strip_comments_and_strings_keep_strings(raw)
        tools = re.match(r"//\s*swift-tools-version:\s*(\d+)", raw)
        package_v5 = bool(tools and int(tools.group(1)) < 6) or bool(
            re.search(r"swiftLanguage(?:Modes|Versions)\s*:\s*\[\s*\.v5", text))
        for m in re.finditer(r"\.testTarget\s*\(", text):
            body = text[m.end(): matching(text, m.end() - 1, "()")]
            name = re.search(r'name:\s*"([^"]+)"', body)
            if not name:
                continue
            path = re.search(r'path:\s*"([^"]+)"', body)
            where = manifest.parent / (path.group(1) if path else f"Tests/{name.group(1)}")
            if ".swiftLanguageMode(.v5)" in body or (package_v5 and ".swiftLanguageMode(.v6)" not in body):
                v5.append(where)
        main_dirs = main_actor_dirs_of(manifest, text)
        dirs += main_dirs
    return dirs, v5


def main_actor_dirs_of(manifest: Path, text: str) -> list[Path]:
    dirs: list[Path] = []
    main_settings = set(re.findall(r"let\s+(\w+)\s*:\s*\[SwiftSetting\]\s*=\s*\[[^\]]*?\.defaultIsolation\(\s*MainActor",
                                   text, re.S))
    for m in re.finditer(r"\.testTarget\s*\(", text):
        body = text[m.end(): matching(text, m.end() - 1, "()")]
        name = re.search(r'name:\s*"([^"]+)"', body)
        settings = re.search(r"swiftSettings:\s*([^\n]+)", body)
        if not name or not settings:
            continue
        uses_main = "defaultIsolation(MainActor" in settings.group(1) or any(
            re.search(rf"\b{re.escape(s)}\b", settings.group(1)) for s in main_settings)
        if not uses_main:
            continue
        path = re.search(r'path:\s*"([^"]+)"', body)
        dirs.append(manifest.parent / (path.group(1) if path else f"Tests/{name.group(1)}"))
    return dirs


def strip_comments_and_strings_keep_strings(text: str) -> str:
    """Package.swift: blank comments only (target names are strings)."""
    text = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), text, flags=re.S)
    return re.sub(r"//[^\n]*", lambda m: " " * len(m.group(0)), text)


class Scope:
    def __init__(self, name: str | None, main: bool, start: int, end: int, parent: "Scope | None"):
        self.name, self.main, self.start, self.end, self.parent = name, main, start, end, parent
        self.members: dict[str, bool] = {}  # name -> declared nonisolated


def scopes_of(code: str, default_main: bool) -> tuple[Scope, list[Scope]]:
    top = Scope(None, default_main, 0, len(code), None)
    types: list[Scope] = []
    for m in TYPE_DECL.finditer(code):
        attrs = m.group("attrs")
        brace = m.end() - 1
        explicit_main = "@MainActor" in attrs
        nonisolated = "nonisolated" in attrs or m.group("kind") == "actor"
        main = explicit_main or (default_main and not nonisolated)
        if m.group("kind") == "extension":
            main = explicit_main or None  # an extension takes its type's isolation; resolved below by name
        types.append(Scope(m.group("name").split(".")[-1], main, brace, matching(code, brace), None))
    by_name = {t.name: t for t in types if t.main is not None}
    for t in types:
        if t.main is None:
            t.main = by_name[t.name].main if t.name in by_name else default_main
    for t in types:
        enclosing = [o for o in types if o is not t and o.start < t.start and t.end <= o.end]
        t.parent = max(enclosing, key=lambda o: o.start) if enclosing else top

    def innermost(pos: int) -> Scope:
        inside = [t for t in types if t.start < pos <= t.end]
        return max(inside, key=lambda t: t.start) if inside else top

    brace_pos: list[int] = []
    brace_depth: list[int] = [0]
    d = 0
    for bm in _PAIR_RE["{}"].finditer(code):
        brace_pos.append(bm.start())
        d += 1 if bm.group(0) == "{" else -1
        brace_depth.append(d)

    def depth_before(pos: int) -> int:
        return brace_depth[bisect.bisect_left(brace_pos, pos)]

    for m in MEMBER_DECL.finditer(code):
        owner = innermost(m.start())
        mods = m.group("mods")
        # Directly in the owner's body: one brace deeper than the owner's `{` (file scope: depth 0).
        want = 0 if owner is top else depth_before(owner.start) + 1
        if depth_before(m.start()) != want:
            continue  # a local inside a function body
        if owner is top or _STATIC_CLASS_RE.search(mods):
            # A member of an extension belongs to its type.
            target = owner
            if owner is not top:
                target = next((t for t in types if t.name == owner.name and t.members is not owner.members
                               and t.start < owner.start), owner)
            target.members.setdefault(m.group("name"), "nonisolated" in mods)
            owner.members.setdefault(m.group("name"), "nonisolated" in mods)
    return top, types


_STATIC_CLASS_RE = re.compile(r"\b(?:static|class)\b")
_TEST_ARGS_CODE_RE = re.compile(r"@Test\s*\([^)]*\barguments\s*:", re.S)
_ARGS_IN_INNER_RE = re.compile(r"\barguments\s*:")
ARGS_HINT = re.compile(r"@Test\s*\([^)]*?\barguments\s*:", re.S)
_ARGS_COLON_BYTES = re.compile(rb"\barguments\s*:")


def _may_have_test_args(raw_bytes: bytes) -> bool:
    return (
        b"arguments" in raw_bytes
        and b"@Test" in raw_bytes
        and (b"arguments:" in raw_bytes or bool(_ARGS_COLON_BYTES.search(raw_bytes)))
    )


def check_file(path: Path, rel: str, default_main: bool, raw_bytes: bytes | None = None) -> list[str]:
    if raw_bytes is None:
        raw_bytes = path.read_bytes()
    if not _may_have_test_args(raw_bytes):
        return []
    raw = raw_bytes.decode("utf-8", errors="replace")
    if "\r" in raw:
        raw = raw.replace("\r\n", "\n").replace("\r", "\n")
    if not ARGS_HINT.search(raw):
        return []
    code = strip_comments_and_strings(raw)
    if not _TEST_ARGS_CODE_RE.search(code):
        return []
    top, types = scopes_of(code, default_main)
    by_name: dict[str, list[Scope]] = {}
    for t in types:
        by_name.setdefault(t.name, []).append(t)
    hits: list[str] = []
    for m in TEST_ATTR.finditer(code):
        open_at = m.end() - 1
        close = matching(code, open_at, "()")
        inner = code[open_at + 1: close]
        a = _ARGS_IN_INNER_RE.search(inner)
        if not a:
            continue
        expr_start = open_at + 1 + a.end()
        expr = code[expr_start: close]
        inside = [t for t in types if t.start < m.start() <= t.end]
        owner = max(inside, key=lambda t: t.start) if inside else top
        line = code.count("\n", 0, m.start()) + 1
        seen: set[str] = set()
        # Names inside a closure body ({ $0.name ... }) are the closure's, read from the element: skip `$0.x`, labels.
        for r in NAME_REF.finditer(expr):
            qual, name = r.group("qual"), r.group("name")
            if name in seen:
                continue
            candidates: list[Scope]
            if qual in (None, "Self"):
                chain, s = [], owner
                while s is not None:
                    chain.append(s)
                    s = s.parent
                candidates = chain if qual is None else [owner]
            else:
                candidates = by_name.get(qual, [])
            for scope in candidates:
                group = [scope] + [t for t in types if t.name == scope.name and t is not scope] if scope is not top else [top]
                decl = next((g.members[name] for g in group if name in g.members), None)
                if decl is None:
                    continue
                if not decl and scope.main:
                    where = "file-scope" if scope is top else f"static member of main-actor {scope.name}"
                    hits.append(f"{rel}:{line}: @Test(arguments:) reads `{name}`, a {where}: the macro reads arguments "
                                f"from a nonisolated context, so the test target does not compile. Declare it "
                                f"`nonisolated` (its value Sendable).")
                    seen.add(name)
                break
    return hits


def _check_file_worker(item: tuple[Path, str, bool]) -> list[str]:
    f, rel, default_main = item
    try:
        raw_bytes = f.read_bytes()
    except OSError:
        return []
    if not _may_have_test_args(raw_bytes):
        return []
    return check_file(f, rel, default_main, raw_bytes=raw_bytes)


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--root", type=Path, default=ROOT)
    ap.add_argument("files", nargs="*", type=Path)
    args = ap.parse_args(argv)
    root = args.root.resolve()
    manifests, discovered_tests = _walk_packages(root)
    main_raw, v5_raw = test_target_modes(root, manifests=manifests)
    main_dirs = tuple(str(d.resolve()) + "/" for d in main_raw)
    v5_dirs = tuple(str(d.resolve()) + "/" for d in v5_raw)
    files = [f if f.is_absolute() else root / f for f in args.files] if args.files else discovered_tests
    hits: list[str] = []
    from_args = bool(args.files)
    root_str = str(root)
    root_prefix = root_str.rstrip(os.sep) + os.sep
    dir_real_cache: dict[str, str] = {}
    work: list[tuple[Path, str, bool]] = []
    for f in files:
        if from_args and (f.suffix != ".swift" or not f.is_file()):
            continue
        f_str = str(f)
        if not from_args and not os.path.islink(f_str):
            parent_str = os.path.dirname(f_str)
            real_parent = dir_real_cache.get(parent_str)
            if real_parent is None:
                real_parent = os.path.realpath(parent_str)
                dir_real_cache[parent_str] = real_parent
            rf_str = os.path.join(real_parent, os.path.basename(f_str))
        else:
            rf_str = os.path.realpath(f_str)
        if rf_str.startswith(v5_dirs):
            continue  # Swift 5 mode: a warning there, and the target compiles
        default_main = rf_str.startswith(main_dirs)
        rel = rf_str[len(root_prefix):] if rf_str.startswith(root_prefix) else f_str
        work.append((f, rel, default_main))
    if (
        len(work) >= 64
        and sys.modules.get(__name__) is not None
        and len(threading.enumerate()) == 1
    ):
        workers = min(os.cpu_count() or 1, 8)
        if workers > 1:
            try:
                ctx = multiprocessing.get_context("fork")
                chunk = max(16, min(64, len(work) // (workers * 4)))
                with ctx.Pool(processes=workers) as pool:
                    for batch in pool.map(_check_file_worker, work, chunksize=chunk):
                        if batch:
                            hits.extend(batch)
                work = []
            except (OSError, ValueError):
                pass
    for item in work:
        hits.extend(_check_file_worker(item))
    for h in hits:
        print(h)
    if hits:
        print(f"{len(hits)} @Test argument(s) read main-actor values (docs/handbook/test-argument-reads-main-actor.md "
              "in cmuxterm-hq).", file=sys.stderr)
    return 1 if hits else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
