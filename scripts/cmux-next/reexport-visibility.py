#!/usr/bin/env python3
"""A `use` re-export may not be wider than the item it names (rustc E0364/E0365), checked in milliseconds, no build.

Leo, 2026-11-29: "this is lint level stuff you would've seen block scompiles and thereforeshouldnt merge".
cmux#67401 added `pub(super) use chat_name::ChatName;` in cli/cloud_start_chat.rs for a `pub(super) struct ChatName`
in cli/cloud_start_chat/chat_name.rs: the re-export reaches `cli`, the struct only `cli::cloud_start_chat`. cmux-tui
stopped compiling on feat-cmux-next until #67967. The compiler names it, but only after a build; this names it from
the source text, so the pre-push gate and the guard group refuse it before anything is built.

Usage: reexport-visibility.py FILE.rs ...   (files under some crate's src/; others are skipped)
       reexport-visibility.py --tree [ROOT]   every .rs file under ROOT's Rust folders (RUST_DIRS)
Prints `PATH:LINE: re-export of NAME is pub(...) but NAME is ...` per finding and exits 1 on any.
It judges only what it can resolve: a `use` of a module file it finds and an item defined at that file's top level.
A name that file binds twice, in two namespaces (a private `mod x;` beside `pub(crate) use x::x;`), passes when
either binding is wide enough, as rustc's check does. Anything else (a glob, a macro, an item in an inline `mod`, a
path to another crate) is skipped, never guessed.
"""
from __future__ import annotations

import bisect
import re
import sys
from functools import lru_cache
from pathlib import Path

WORLD = ("<world>",)
VIS = r"(pub(?:\s*\(\s*(?:crate|self|super|in\s+[\w:]+)\s*\))?\s+)?"
PATH_MODULE = re.compile(
    r'^[ \t]*#\[\s*path\s*=\s*"(?P<path>[^"\\\n]+)"\s*\]\s*'
    r'(?:#\[[^\]]*\]\s*)*' + VIS + r'mod\s+(?P<name>\w+)\s*;', re.M,
)
USE = re.compile(r"^\s*(" + r"pub(?:\s*\(\s*(?:crate|self|super|in\s+[\w:]+)\s*\))?" + r")\s+use\s+([^;]+);", re.M)
ITEM_KINDS = r"(?:struct|enum|union|trait|type|fn|const|static|mod)"
QUALIFIERS = r"(?:(?:const|async|unsafe|extern(?:\s+\"[^\"]*\")?)\s+)*"


def crate_root(path: Path) -> Path | None:
    for parent in path.parents:
        if parent.name == "src" and (parent.parent / "Cargo.toml").exists():
            return parent
    return None


def module_of(path: Path, src: Path) -> tuple[str, ...]:
    rel = path.relative_to(src).with_suffix("")
    parts = list(rel.parts)
    if parts in (["lib"], ["main"]) or (len(parts) >= 2 and parts[0] == "bin"):
        return ("crate",)
    if parts[-1] == "mod":
        parts = parts[:-1]
    return ("crate", *parts)


@lru_cache(maxsize=8)
def path_modules(src: Path):
    """Index literal #[path] declarations once per crate for this scan, in both directions.

    The file containing the re-export can itself be a #[path] child. Its physical
    directory then says nothing about which module a pub(super) reaches.
    """
    children: dict[tuple[Path, str], Path | None] = {}
    parents: dict[Path, tuple[Path, str] | None] = {}
    for parent in src.rglob("*.rs"):
        if parent.is_symlink() or not parent.is_file():
            continue
        raw = parent.read_text(errors="replace")
        if "path" not in raw or "#[" not in raw:
            continue
        text = strip_comments(raw)
        for m in PATH_MODULE.finditer(text):
            if text.count("{", 0, m.start()) != text.count("}", 0, m.start()):
                continue  # inside an inline module or function
            key = (parent, m["name"])
            child = (parent.parent / m["path"]).resolve()
            # Never guess between conditional declarations or fall back to a namesake.
            children[key] = child if key not in children and child.is_relative_to(src) else None
            parents[child] = key if child not in parents else None
    return children, parents


def declared_module(path: Path, src: Path) -> tuple[str, ...] | None:
    children, parents = path_modules(src)
    seen = set()
    names = []
    while path in parents:
        key = parents[path]
        if key is None or children[key] is None or path in seen:
            return None
        seen.add(path)
        path, name = key
        names.append(name)
    return module_of(path, src) + tuple(reversed(names))


def file_of(module: tuple[str, ...], src: Path) -> Path | None:
    if module == ("crate",):
        for name in ("lib.rs", "main.rs"):
            if (src / name).exists():
                return src / name
        return None
    parent = file_of(module[:-1], src)
    children, _ = path_modules(src)
    if parent is not None and (parent, module[-1]) in children:
        candidate = children[parent, module[-1]]
        return candidate if candidate is not None and candidate.is_file() else None
    rel = Path(*module[1:])
    for candidate in (src / rel.with_suffix(".rs"), src / rel / "mod.rs"):
        if candidate.is_file():
            return candidate
    return None


def scope(vis: str | None, module: tuple[str, ...]) -> tuple[str, ...]:
    """The module subtree a visibility opens to; WORLD for plain `pub`."""
    if vis is None:
        return module
    vis = re.sub(r"\s+", " ", vis.strip())
    if vis == "pub":
        return WORLD
    inner = vis[vis.index("(") + 1:vis.rindex(")")].strip()
    if inner == "crate":
        return ("crate",)
    if inner == "self":
        return module
    if inner == "super":
        return module[:-1] or module
    if inner.startswith("in "):
        return resolve(inner[3:].strip().split("::"), module) or ("crate",)
    return module


def resolve(segments: list[str], module: tuple[str, ...]) -> tuple[str, ...] | None:
    out = list(module)
    for i, seg in enumerate(segments):
        if seg == "crate" and i == 0:
            out = ["crate"]
        elif seg == "self" and i == 0:
            continue
        elif seg == "super":
            if len(out) <= 1:
                return None
            out.pop()
        else:
            out.append(seg)
    return tuple(out)


def within(inner: tuple[str, ...], outer: tuple[str, ...]) -> bool:
    if outer == WORLD:
        return True
    if inner == WORLD:
        return False
    return inner[:len(outer)] == outer


def describe(sc: tuple[str, ...]) -> str:
    return "pub" if sc == WORLD else "visible in " + "::".join(sc)


def strip_comments(text: str) -> str:
    text = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group()), text, flags=re.S)
    return re.sub(r"//[^\n]*", "", text)


def top_level_items(text: str) -> dict[str, str | None]:
    """name -> visibility (None: private) of each item at brace depth 0."""
    items: dict[str, str | None] = {}
    depth = 0
    pattern = re.compile(r"^\s*(?:#\[[^\]]*\]\s*)*" + VIS + QUALIFIERS + ITEM_KINDS + r"\s+(\w+)")
    for line in text.splitlines():
        if depth == 0:
            m = pattern.match(line)
            if m:
                items.setdefault(m.group(2), m.group(1).strip() if m.group(1) else None)
        depth += line.count("{") - line.count("}")
        depth = max(depth, 0)
    return items


def bindings(text: str) -> dict[str, list[str | None]]:
    """name -> the visibility (None: private) of every binding of it at brace depth 0: each item, and each
    `pub(...) use` re-export of a name an item there also binds (its own name, or its `as` name).

    One name can have a binding in each namespace: cmux#71533 moved acpmux's hub/session.rs short_text into
    `mod short_text;` (private, the type namespace) beside `pub(crate) use short_text::short_text;` (the function,
    the value namespace), and hub/mod.rs re-exports it `pub(super)`. rustc refuses a re-export (E0364/E0365) only
    when no namespace's binding is as visible as it; the others are silently not re-exported. So check() passes a
    name when any of its bindings is wide enough. A name only a `use` binds is left out, as before: what that
    `use` names is not resolved, so it is not judged.

    A later binding counts only when its `#[cfg(...)]` attributes are the first one's: `#[cfg(test)] pub(crate) fn f()`
    after a private `fn f()` is in another build, so the first is judged alone, as before; `#[cfg(unix)] mod x;` beside
    `#[cfg(unix)] pub use x::x;` (cmux-tui-core server.rs) is one build, so both count."""
    pattern = re.compile(r"^\s*(?:#\[[^\]]*\]\s*)*" + VIS + QUALIFIERS + ITEM_KINDS + r"\s+(\w+)")
    lines = text.split("\n")
    starts, cfg_of = [], {}  # cfg_of: top-level line -> its attribute block's cfgs
    depth = offset = balance = 0
    pending = ""
    for index, line in enumerate(lines):
        starts.append(offset)
        offset += len(line) + 1
        stripped = line.strip()
        if depth == 0:
            if balance > 0 or (stripped.startswith("#[") and not pattern.match(line) and not USE.match(line)):
                # An attribute line, or the next line of one rustfmt wrapped: it belongs to the item below it.
                pending += " " + stripped
                balance = max(balance + stripped.count("[") - stripped.count("]"), 0)
            elif stripped:  # a blank line, or a comment (stripped to one), keeps the attributes for the item below
                cfg_of[index] = _cfgs(pending + " " + stripped)
                pending = ""
        depth = max(depth + line.count("{") - line.count("}"), 0)
    found: dict[str, list[tuple[str | None, str]]] = {}
    for index, line in enumerate(lines):
        m = pattern.match(line) if index in cfg_of else None
        if m:
            found.setdefault(m.group(2), []).append((m.group(1).strip() if m.group(1) else None, cfg_of[index]))
    for m in USE.finditer(text):
        index = bisect.bisect_right(starts, m.start(1)) - 1
        if index not in cfg_of:
            continue  # a `use` inside an inline `mod`, a fn or an impl binds nothing in this file's module
        for _, _, bound in _expand(m.group(2)):
            if bound in found:
                found[bound].append((m.group(1), cfg_of[index]))
    return {name: [vis for vis, cfg in seen if cfg == seen[0][1]] for name, seen in found.items()}


def _cfgs(attrs: str) -> str:
    """The `cfg(...)` attributes among ATTRS (attribute text, then the item's own line), whitespace dropped and
    sorted: "" when there are none."""
    out, depth, start = [], 0, 0
    for i, ch in enumerate(attrs):
        if ch == "[":
            start = i if depth == 0 else start
            depth += 1
        elif ch == "]" and depth:
            depth -= 1
            unit = re.sub(r"\s+", "", attrs[start + 1:i]) if depth == 0 else ""
            if unit.startswith("cfg("):
                out.append(unit)
    return "&".join(sorted(out))


def expand(tree: str) -> list[tuple[list[str], str]]:
    """`a::{b, c::D as E}` -> [(['a','b'], 'b'), (['a','c','D'], 'D')]; globs and `self` are dropped."""
    return [(parts, name) for parts, name, _ in _expand(tree)]


def _expand(tree: str) -> list[tuple[list[str], str, str]]:
    """expand(), each entry with the name it binds too: `c::D as E` -> (['c','D'], 'D', 'E')."""
    out: list[tuple[list[str], str, str]] = []

    def walk(prefix: list[str], rest: str) -> None:
        rest = rest.strip()
        if rest.endswith("}") and "{" in rest:
            head, body = rest[:rest.index("{")], rest[rest.index("{") + 1:-1]
            head_parts = [p.strip() for p in head.split("::") if p.strip()]
            depth, start = 0, 0
            for i, ch in enumerate(body + ","):
                if ch == "{":
                    depth += 1
                elif ch == "}":
                    depth -= 1
                elif ch == "," and depth == 0:
                    if body[start:i].strip():
                        walk(prefix + head_parts, body[start:i])
                    start = i + 1
            return
        path, *alias = re.split(r"\s+as\s+", rest)
        parts = prefix + [p.strip() for p in path.split("::") if p.strip()]
        if not parts or parts[-1] in ("*", "self") or not all(re.fullmatch(r"\w+", p) for p in parts):
            return
        out.append((parts, parts[-1], alias[0].strip() if alias else parts[-1]))

    walk([], tree)
    return out


def check(path: Path) -> list[str]:
    src = crate_root(path.resolve())
    if src is None:
        return []
    path = path.resolve()
    text = strip_comments(path.read_text(errors="replace"))
    if not USE.search(text):
        return []
    module = declared_module(path, src)
    if module is None:
        return []
    own = top_level_items(text)
    parsed: dict[Path, dict[str, list[str | None]]] = {}  # each target file is read once per check
    findings = []
    for m in USE.finditer(text):
        reexport_scope = scope(m.group(1), module)
        line = text.count("\n", 0, m.start()) + 1
        for segments, name in expand(m.group(2)):
            first = segments[0]
            if first not in ("crate", "self", "super") and first not in own:
                continue  # another crate, or a name this file does not declare as a module
            target_module = resolve(segments[:-1], module)
            if target_module is None:
                continue
            target = file_of(target_module, src)
            if target is None or target == path:
                continue
            if target not in parsed:
                parsed[target] = bindings(strip_comments(target.read_text(errors="replace")))
            items = parsed[target]
            if name not in items:
                continue
            scopes = [(vis, scope(vis, target_module)) for vis in items[name]]
            if not any(within(reexport_scope, item_scope) for _, item_scope in scopes):
                vis, item_scope = min(scopes, key=lambda s: (s[1] != WORLD, len(s[1])))  # the widest, to name
                rel = path.relative_to(Path.cwd()) if path.is_relative_to(Path.cwd()) else path
                findings.append(f"{rel}:{line}: re-export of {name} is {describe(reexport_scope)} but {name} is "
                                f"{vis or 'private'} in {'::'.join(target_module)} ({describe(item_scope)}): "
                                f"widen the item or narrow the `use` (rustc E0364/E0365)")
    return findings


# Every top-level folder of the repository that holds a Cargo crate (2026-11-29: 15,474 tracked .rs files, all here).
RUST_DIRS = ("cmux-tui", "Native", "cmux-next-ios", "first-party-apps", "cmux-screen", "workers", "services",
             "samples", "examples", "scripts")
SKIP_DIRS = {"target", ".git", "node_modules", ".build", "build", "DerivedData"}


def tree_files(root: Path) -> list[Path]:
    import os  # noqa: PLC0415

    found = []
    for top in RUST_DIRS:
        for folder, dirs, files in os.walk(root / top):
            dirs[:] = [d for d in dirs if d not in SKIP_DIRS]
            found.extend(Path(folder) / f for f in files if f.endswith(".rs"))
    return sorted(found)


def main(argv: list[str]) -> int:
    if argv[:1] == ["--tree"]:
        paths = tree_files(Path(argv[1]) if len(argv) > 1 else Path(__file__).resolve().parents[2])
    else:
        paths = [Path(a) for a in argv if a.endswith(".rs") and Path(a).is_file()]
    findings = [f for path in paths for f in check(path)]
    for f in findings:
        print(f)
    if findings:
        print(f"{len(findings)} re-export(s) wider than the item they name", file=sys.stderr)
    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
