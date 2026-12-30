#!/usr/bin/env python3
"""Access-level breaks (private/public) named from the source text in seconds, before anything is built.

Leo, 2026-12-01: "shouldn't we have faster static analysis tools that can flag private/public breaks earlier?"

On 2026-11-25..12-01 these reached feat-cmux-next and turned every compile of the crate or package red until a fix
landed: `super::pool::end_pooled` called from `hub::lifecycle` while the item was `pub(super)` one module lower
(E0603, #71869), a CmuxNextAppTests test calling `AgentPaneLaunchImages.unchanged`, internal in CmuxNextAgentPane
(#70826), a `private` nested `@Observable` class whose macro expansion cannot see it (#62417), a `pub(super) use`
wider than its item (E0364, #67401). The compiler names each, but only in a build: the slow, routed, sometimes
skipped part of pull request CI. This reads the text of the files a change touches and of the files they name.

What it judges (and only what it can resolve; anything else is skipped, never guessed):

- Rust: every path in a changed file that starts at `crate`, `self`, `super`, a child `mod`, a name the file's own
  `use` binds, or another workspace crate's name, resolved through module files to a top-level item (or `use`
  re-export) and its `pub`, `pub(crate)`, `pub(super)`, `pub(in ..)` or private scope, and every `mod` on the way.
  A path that leaves its scope is E0603. A `use` re-export wider than its item is E0364/E0365
  (scripts/cmux-next/reexport-visibility.py, reused).
- Swift: every `Type.member` in a changed file whose type is one of our package's types the file can see, with
  every declaration of the member (type body and extensions) and its effective access: `open`/`public` anywhere,
  `package` in the same package, `internal` in the same module or through `@testable import`, `private` and
  `fileprivate` in the same file. When none is visible: "is inaccessible due to its protection level". A type our
  file reaches only through a plain `import` of a module where it is internal is the same break.
- Swift: a `private` type nested in another type with `@Observable` attached (the macro's expansion cannot see it;
  `fileprivate` works).
- A change that narrows a Rust item or a Swift member also checks the files elsewhere that name it.

`check --base B --head H` reports only findings the head adds: the base tree is the head's working tree with the
changed files put back to B (exact, since those are the only differences), so a break the base already has is a
note. Usage:
  access_levels.py check --base SHA [--head SHA] [--repo DIR]
  access_levels.py scan FILE ...        every finding in these working-tree files
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import importlib.util
import os
import re
import signal
import subprocess
import sys
import time
from dataclasses import dataclass
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def _load_reexport():
    spec = importlib.util.spec_from_file_location("reexport_visibility", ROOT / "scripts/cmux-next/reexport-visibility.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


rv = _load_reexport()

# Extra files a narrowing change sends through the check, at most (a name used in thousands of files is not worth the
# time: the compile names those).
MAX_REFERENCERS = 600


@dataclass(frozen=True)
class Finding:
    path: str
    line: int
    rule: str
    symbol: str
    message: str

    @property
    def key(self) -> tuple[str, str, str, str]:
        return (self.path, self.rule, self.symbol, self.message)

    def render(self) -> str:
        return f"{self.path}:{self.line}: {self.message}"


class Tree:
    """The working tree under ROOT, with OVERLAY (repo-relative path -> text, or None for absent) on top."""

    def __init__(self, root: Path, overlay: dict[str, str | None] | None = None):
        self.root = root
        self.overlay = overlay or {}
        self._cache: dict[str, str | None] = {}

    def read(self, rel: str) -> str | None:
        if rel in self.overlay:
            return self.overlay[rel]
        if rel not in self._cache:
            try:
                self._cache[rel] = (self.root / rel).read_text(errors="replace")
            except (FileNotFoundError, IsADirectoryError, NotADirectoryError):
                self._cache[rel] = None
        return self._cache[rel]

    def exists(self, rel: str) -> bool:
        if rel in self.overlay:
            return self.overlay[rel] is not None
        if rel in self._cache:
            return self._cache[rel] is not None
        return (self.root / rel).is_file()

    def grep_rev(self) -> list[str]:
        """What `git grep` searches: the working tree."""
        return []

    def close(self) -> None:
        return None

    def __enter__(self) -> Tree:
        return self

    def __exit__(self, *_exc) -> None:
        self.close()


class GitTree(Tree):
    """The tree of commit REV read from git objects (no checkout), with OVERLAY on top: for a commit that is not
    checked out (an old break, replayed), and for `--from-git`."""

    def __init__(self, root: Path, rev: str, overlay: dict[str, str | None] | None = None,
                 *, paths: set[str] | None = None):
        super().__init__(root, overlay)
        self.rev = rev
        if paths is not None:
            self.paths = paths
        else:
            listed = subprocess.run(["git", "-C", str(root), "ls-tree", "-r", "--name-only", rev],
                                    capture_output=True, text=True, check=True).stdout
            self.paths = set(listed.splitlines())
        self._batch: subprocess.Popen | None = None

    def exists(self, rel: str) -> bool:
        if rel in self.overlay:
            return self.overlay[rel] is not None
        return rel in self.paths

    def read(self, rel: str) -> str | None:
        if rel in self.overlay:
            return self.overlay[rel]
        if rel not in self._cache:
            if rel not in self.paths:
                self._cache[rel] = None
            else:
                if self._batch is None:
                    self._batch = subprocess.Popen(["git", "-C", str(self.root), "cat-file", "--batch"],
                                                   stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                                   start_new_session=True)
                self._batch.stdin.write(f"{self.rev}:{rel}\n".encode())
                self._batch.stdin.flush()
                header = self._batch.stdout.readline().split()
                if len(header) < 3 or header[1] != b"blob":
                    self._cache[rel] = None
                else:
                    data = self._batch.stdout.read(int(header[2]))
                    self._batch.stdout.read(1)
                    self._cache[rel] = data.decode(errors="replace")
        return self._cache[rel]

    def grep_rev(self) -> list[str]:
        return [self.rev]

    def close(self) -> None:
        batch = getattr(self, "_batch", None)
        if batch is None:
            return
        self._batch = None
        for stream in (batch.stdin, batch.stdout):
            if stream is not None:
                try:
                    stream.close()
                except OSError:
                    pass
        try:
            batch.wait(timeout=5)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(batch.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                batch.kill()
            batch.wait()


# ---------------------------------------------------------------------------------------------------------------
# Rust

def strip_rust(text: str) -> str:
    """Comments and string/char literal bodies blanked (newlines kept), so a path inside either is never read."""
    out = []
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if c == "/" and text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
        elif c == "/" and text.startswith("/*", i):
            depth, j = 1, i + 2
            while j < n and depth:
                if text.startswith("/*", j):
                    depth, j = depth + 1, j + 2
                elif text.startswith("*/", j):
                    depth, j = depth - 1, j + 2
                else:
                    j += 1
            out.append(re.sub(r"[^\n]", " ", text[i:j]))
            i = j
        elif c == "r" and re.match(r'r#*"', text[i:i + 8]) and (i == 0 or not (text[i - 1].isalnum() or text[i - 1] == "_")):
            m = re.match(r'r(#*)"', text[i:])
            end = text.find('"' + m.group(1), i + len(m.group(0)))
            end = n if end < 0 else end + 1 + len(m.group(1))
            out.append(re.sub(r"[^\n]", " ", text[i:end]))
            i = end
        elif c == '"':
            j = i + 1
            while j < n and text[j] != '"':
                j += 2 if text[j] == "\\" else 1
            out.append(re.sub(r"[^\n]", " ", text[i:j + 1]))
            i = j + 1
        elif c == "'":
            m = re.match(r"'(?:\\(?:x[0-9a-fA-F]{2}|u\{[0-9a-fA-F]+\}|.)|[^\\'\n])'", text[i:i + 14])
            if m:
                out.append(" " * len(m.group(0)))
                i += len(m.group(0))
            else:  # a lifetime
                out.append(c)
                i += 1
        else:
            out.append(c)
            i += 1
    return "".join(out)


RS_VIS = r"(pub(?:\s*\(\s*(?:crate|self|super|in\s+[\w:]+)\s*\))?\s+)?"
RS_ITEM = re.compile(r"^\s*(?:#\[[^\]]*\]\s*)*" + RS_VIS + r"(?:(?:const|async|unsafe|extern(?:\s+\"[^\"]*\")?)\s+)*"
                     r"(struct|enum|union|trait|type|fn|const|static|mod|macro_rules!)\s+(\w+)")
RS_USE = re.compile(r"(?m)^\s*(?:#\[[^\]]*\]\s*)*(" + r"pub(?:\s*\(\s*(?:crate|self|super|in\s+[\w:]+)\s*\))?\s+" +
                    r")?use\s+([^;]+);")
RS_PATH = re.compile(r"(?<![\w:])((?:[A-Za-z_]\w*\s*::\s*)+[A-Za-z_]\w*)")
RS_INLINE_MOD = re.compile(r"^\s*(?:#\[[^\]]*\]\s*)*" + RS_VIS + r"mod\s+(\w+)\s*\{")


@dataclass
class RsFile:
    rel: str
    src: str              # repo-relative src dir of the crate ("" for a file outside any crate src)
    module: tuple[str, ...]
    text: str             # stripped
    items: dict[str, list[tuple[str | None, str]]]   # name -> [(vis, kind)] at depth 0; kind "use": a re-export
    inline_mods: set[str]


class RustIndex:
    def __init__(self, tree: Tree):
        self.tree = tree
        self.files: dict[str, RsFile | None] = {}
        self._crates: dict[str, str] | None = None
        self._path_targets: dict[str, set[str]] = {}
        self._globs: dict[str, bool] = {}

    def crates(self) -> dict[str, str]:
        """Crate name (underscored) -> repo-relative src dir, for every tracked Cargo.toml with a lib."""
        if self._crates is None:
            found: dict[str, str | None] = {}
            if isinstance(self.tree, GitTree):
                listed = [p for p in self.tree.paths if p.endswith("Cargo.toml")]
            else:
                listed = subprocess.run(["git", "-C", str(self.tree.root), "ls-files", "--", "*Cargo.toml"],
                                        capture_output=True, text=True).stdout.split()
            for manifest in listed:
                text = self.tree.read(manifest)
                if not text:
                    continue
                pkg = re.search(r'(?ms)^\[package\][^\[]*?^name\s*=\s*"([^"]+)"', text)
                lib = re.search(r'(?ms)^\[lib\][^\[]*?^name\s*=\s*"([^"]+)"', text)
                if not pkg:
                    continue
                name = (lib.group(1) if lib else pkg.group(1)).replace("-", "_")
                src = str(Path(manifest).parent / "src") if Path(manifest).parent != Path(".") else "src"
                if not self.tree.exists(f"{src}/lib.rs"):
                    continue
                found[name] = None if name in found else src
            self._crates = {k: v for k, v in found.items() if v}
        return self._crates

    @staticmethod
    def crate_src(rel: str, tree: Tree) -> str | None:
        parts = Path(rel).parts
        for i in range(len(parts) - 1, 0, -1):
            if parts[i] == "src" and tree.exists(str(Path(*parts[:i], "Cargo.toml"))):
                return str(Path(*parts[:i + 1]))
        return None

    def path_targets(self, src: str) -> set[str]:
        """Files of the crate at SRC that a `#[path = ".."] mod` names: their module is not their file name, so
        they are never judged as the place a path is written from."""
        if src not in self._path_targets:
            revs = self.tree.grep_rev()
            done = subprocess.run(["git", "-C", str(self.tree.root), "grep", "-n", "-E",
                                   r'#\[path[[:space:]]*=[[:space:]]*"[^"]+"', *revs, "--", f"{src}/"],
                                  capture_output=True, text=True)
            out: set[str] = set()
            for row in done.stdout.splitlines():
                parts = row.split(":", 3 if revs else 2)
                path, hit = (parts[1], parts[3]) if revs else (parts[0], parts[2])
                for target in re.findall(r'#\[path\s*=\s*"([^"]+)"', hit):
                    folder = Path(path).parent
                    out.add(os.path.normpath(str(folder / target)))
                    out.add(os.path.normpath(str(folder / Path(path).stem / target)))
            self._path_targets[src] = out
        return self._path_targets[src]

    def load(self, rel: str) -> RsFile | None:
        if rel in self.files:
            return self.files[rel]
        raw = self.tree.read(rel)
        src = self.crate_src(rel, self.tree) if raw is not None else None
        if raw is None or src is None or rel in self.path_targets(src):
            self.files[rel] = None
            return None
        module = rv.module_of(Path(rel), Path(src))
        text = strip_rust(raw)
        items: dict[str, list[tuple[str | None, str]]] = {}
        inline: set[str] = set()
        depth = 0
        for line in text.splitlines():
            if depth == 0:
                m = RS_ITEM.match(line)
                if m:
                    items.setdefault(m.group(3), []).append((m.group(1).strip() if m.group(1) else None, m.group(2)))
                im = RS_INLINE_MOD.match(line)
                if im:
                    inline.add(im.group(2))
            depth = max(depth + line.count("{") - line.count("}"), 0)
        for m in RS_USE.finditer(text):
            if text.count("{", 0, m.start()) - text.count("}", 0, m.start()) != 0:
                continue
            for segments, name in rv.expand(m.group(2)):
                alias = re.search(r"\bas\s+(\w+)\s*$", m.group(2))
                bound = alias.group(1) if alias and len(rv.expand(m.group(2))) == 1 else name
                items.setdefault(bound, []).append((m.group(1).strip() if m.group(1) else None, "use"))
        self.files[rel] = RsFile(rel, src, module, text, items, inline)
        return self.files[rel]

    def module_file(self, src: str, module: tuple[str, ...]) -> str | None:
        if module == ("crate",):
            for name in ("lib.rs", "main.rs"):
                if self.tree.exists(f"{src}/{name}"):
                    return f"{src}/{name}"
            return None
        rel = "/".join(module[1:])
        for candidate in (f"{src}/{rel}.rs", f"{src}/{rel}/mod.rs"):
            if self.tree.exists(candidate):
                return candidate
        return None

    @staticmethod
    def inline_ranges(f: RsFile) -> list[tuple[int, int, str]]:
        """(start, end, name) of each inline `mod name { ... }` body in F, nested ones included."""
        out = []
        for m in re.finditer(r"(?m)^[ \t]*(?:#\[[^\]]*\]\s*)*(?:pub(?:\s*\([^)]*\))?\s+)?mod\s+(\w+)\s*\{", f.text):
            depth, j = 1, m.end()
            while j < len(f.text) and depth:
                depth += {"{": 1, "}": -1}.get(f.text[j], 0)
                j += 1
            out.append((m.end(), j, m.group(1)))
        return out

    def check_file(self, rel: str) -> list[Finding]:
        f = self.load(rel)
        if f is None:
            return []
        findings: list[Finding] = []
        seen: set[tuple[int, str]] = set()
        crates: dict[str, str] | None = None
        inline = self.inline_ranges(f)

        def module_at(offset: int) -> tuple[str, ...]:
            chain = sorted((s, name) for s, e, name in inline if s <= offset < e)
            return (*f.module, *(name for _, name in chain))

        def local_mods(module: tuple[str, ...]) -> set[str]:
            if module == f.module:
                return {n for n, binds in f.items.items() if any(kind == "mod" for _, kind in binds)}
            return set()  # inside an inline module: its own child modules are not resolved

        # Names each `use` binds, with the module it was written in (an inline `mod tests` has its own `super`).
        bindings: dict[tuple[tuple[str, ...], str], list[str]] = {}
        for m in RS_USE.finditer(f.text):
            here = module_at(m.start())
            expanded = rv.expand(m.group(2))
            alias = re.search(r"\bas\s+(\w+)\s*$", m.group(2))
            for segments, name in expanded:
                bound = alias.group(1) if alias and len(expanded) == 1 else name
                bindings.setdefault((here, bound), segments)

        def resolve_target(segments: list[str], here: tuple[str, ...]):
            """(found item: (module, vis, kind, name, src, outsider, shown) or None, the first finding or None)."""
            nonlocal crates
            first = segments[0]
            mods = local_mods(here)
            if (here, first) in bindings and first not in ("crate", "self", "super") and first not in mods:
                bound = bindings[(here, first)]
                if bound[-1] != first or len(bound) > 1:
                    segments = bound + segments[1:]
                    first = segments[0]
            if first in ("crate", "self", "super") or first in mods:
                if first in mods:
                    segments = ["self", *segments]
                k = 1
                if segments[0] == "super":
                    while k < len(segments) and segments[k] == "super":
                        k += 1
                start = ("crate",) if segments[0] == "crate" else rv.resolve(segments[:k], here)
                if start is None:
                    return None
                src, rest, ref, outsider = f.src, segments[k:], here, False
            else:
                if crates is None:
                    crates = self.crates()
                if first not in crates or crates[first] == f.src or first in f.items or first in mods:
                    return None
                src, start, rest, ref, outsider = crates[first], ("crate",), segments[1:], ("<other crate>",), True
            module = start
            for i, seg in enumerate(rest):
                mf = self.module_file(src, module)
                if mf is None:
                    return None
                target = self.load(mf)
                if target is None or seg in target.inline_mods or seg not in target.items:
                    return None  # a glob, a macro, an inline item: not judged
                # Modules and values are separate namespaces (`mod fault;` beside `pub use fault::fault;`): a
                # segment with more after it is a module if one is bound, the last one an item if one is.
                binds = target.items[seg]
                last = i == len(rest) - 1
                if last and all(b[1] == "mod" for b in binds) and re.search(r"\buse\s+[^;]*\*", target.text):
                    return None  # a function a glob brings in may share the module's name (`report::*`)
                preferred = [b for b in binds if (b[1] == "mod") != last] or binds
                if not last and any(b[1] == "use" for b in binds) and not any(b[1] == "mod" for b in binds):
                    return None  # a re-exported module or type path: not followed
                shown = "::".join(segments[:len(segments) - len(rest) + i + 1])

                def sees(b):
                    sc = rv.scope(b[0], module)
                    return sc == rv.WORLD if outsider else rv.within(ref, sc)
                open_binds = [b for b in preferred if sees(b)]
                vis, kind = (open_binds or preferred)[0]
                visible = bool(open_binds)
                if not visible:
                    return ("blocked", module, vis, kind, seg, outsider, shown, segments[0])
                if kind != "mod":
                    return ("item", module, vis, kind, seg, outsider, shown, segments[0])
                module = (*module, seg)
            return None

        def report(result, offset: int, here: tuple[str, ...]) -> None:
            _, module, vis, kind, seg, outsider, shown, first = result
            line = f.text.count("\n", 0, offset) + 1
            if (line, shown) in seen:
                return
            seen.add((line, shown))
            where = f"{first}::" + "::".join(module[1:]) if outsider else "::".join(module)
            what = "re-export" if kind == "use" else ("module" if kind == "mod" else kind)
            findings.append(Finding(
                rel, line, "rust-private-path", f"{seg}@{where}",
                f"`{shown}` names {what} `{seg}`, which is {vis or 'private'} in {where.rstrip(':')} "
                f"({rv.describe(rv.scope(vis, module))}), from {'another crate' if outsider else '::'.join(here)}: "
                f"widen it or name it through a path in scope (rustc E0603)"))

        use_spans = []
        for m in RS_USE.finditer(f.text):
            here = module_at(m.start())
            use_spans.append((m.start(), m.end()))
            reexport = rv.scope(m.group(1), here) if m.group(1) else None
            for segments, name in rv.expand(m.group(2)):
                result = resolve_target(segments, here)
                if result is None:
                    continue
                if result[0] == "blocked":
                    report(result, m.start(), here)
                    continue
                _, module, vis, kind, seg, outsider, shown, _first = result
                item_scope = rv.scope(vis, module)
                if reexport is not None and not outsider and kind != "mod" and not rv.within(reexport, item_scope):
                    line = f.text.count("\n", 0, m.start()) + 1
                    findings.append(Finding(
                        rel, line, "rust-reexport", f"{seg}@{'::'.join(module)}",
                        f"re-export of {seg} is {rv.describe(reexport)} but {seg} is {vis or 'private'} in "
                        f"{'::'.join(module)} ({rv.describe(item_scope)}): widen the item or narrow the `use` "
                        f"(rustc E0364/E0365)"))
        for m in RS_PATH.finditer(f.text):
            if any(s <= m.start() < e for s, e in use_spans):
                continue
            segments = [s.strip() for s in m.group(1).split("::")]
            here = module_at(m.start())
            result = resolve_target(segments, here)
            if result is not None and result[0] == "blocked":
                report(result, m.start(), here)
        return findings

    def narrowed(self, rel: str, base_text: str | None) -> set[str]:
        """Item names of REL whose scope at the head is narrower than at the base, or that the head no longer has."""
        if base_text is None:
            return set()
        head = self.load(rel)
        src = self.crate_src(rel, self.tree)
        if src is None:
            return set()
        module = rv.module_of(Path(rel), Path(src))
        base_index = RustIndex(Tree(self.tree.root, {rel: base_text}))
        if not self.tree.grep_rev():
            base_index._path_targets = self._path_targets
        base = base_index.load(rel)
        if base is None:
            return set()
        out = set()
        for name, binds in base.items.items():
            if head is None or name not in head.items:
                out.add(name)
                continue
            for vis, kind in binds:
                before = rv.scope(vis, module)
                after = [rv.scope(v, module) for v, k in head.items[name] if k == kind]
                if not any(rv.within(before, a) for a in after):
                    out.add(name)
        return out


# ---------------------------------------------------------------------------------------------------------------
# Swift

ACCESS = {"private": 0, "fileprivate": 1, "internal": 2, "package": 3, "public": 4, "open": 5}


def strip_swift(text: str) -> str:
    """Comments and string literals blanked (newlines kept); interpolated code inside a string is blanked too."""
    out = []
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if c == "/" and text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
        elif c == "/" and text.startswith("/*", i):
            depth, j = 1, i + 2
            while j < n and depth:
                if text.startswith("/*", j):
                    depth, j = depth + 1, j + 2
                elif text.startswith("*/", j):
                    depth, j = depth - 1, j + 2
                else:
                    j += 1
            out.append(re.sub(r"[^\n]", " ", text[i:j]))
            i = j
        elif c == '"' or (c == "#" and re.match(r'#+"', text[i:i + 8])):
            j = skip_swift_string(text, i)
            out.append(re.sub(r"[^\n]", " ", text[i:j]))
            i = j
        else:
            out.append(c)
            i += 1
    return "".join(out)


def skip_swift_string(text: str, i: int) -> int:
    """Index just past the string literal starting at I (raw `#"..."#`, multi-line `\"\"\"`, interpolations)."""
    n = len(text)
    hashes = 0
    while i < n and text[i] == "#":
        hashes, i = hashes + 1, i + 1
    multi = text.startswith('"""', i)
    quote = '"""' if multi else '"'
    i += len(quote)
    close = quote + "#" * hashes
    escape = "\\" + "#" * hashes
    while i < n:
        if text.startswith(escape, i):
            k = i + len(escape)
            if k < n and text[k] == "(":
                depth, k = 1, k + 1
                while k < n and depth:
                    if text[k] == '"' or (text[k] == "#" and re.match(r'#+"', text[k:k + 8])):
                        k = skip_swift_string(text, k)
                        continue
                    depth += {"(": 1, ")": -1}.get(text[k], 0)
                    k += 1
                i = k
            else:
                i = k + 1
            continue
        if text.startswith(close, i):
            return i + len(close)
        if not multi and text[i] == "\n":
            return i
        i += 1
    return n


SW_MOD_WORDS = (r"(?:static|class(?=\s+(?:func|var|let|subscript|override|final|private|fileprivate|internal|public|"
                r"open|package|nonisolated))|final|override|mutating|nonmutating|nonisolated(?:\(unsafe\))?|lazy|weak|"
                r"unowned(?:\([a-z]+\))?|dynamic|convenience|required|indirect|distributed|consuming|borrowing|"
                r"optional|prefix|postfix|infix|isolated|sending)")
SW_DECL = re.compile(
    r"(?P<mods>(?:@[\w.]+(?:\((?:[^()]|\([^()]*\))*\))?\s+"
    r"|(?:private|fileprivate|internal|public|open|package)(?:\s*\(\s*set\s*\))?\s+"
    r"|" + SW_MOD_WORDS + r"\s+)*)"
    r"(?P<kind>class|struct|enum|actor|protocol|extension|func|var|let|case|typealias|init|subscript|associatedtype)"
    r"(?![\w])\s*(?P<name>`?[A-Za-z_]\w*`?|[?!])?")
SW_TYPE_KINDS = {"class", "struct", "enum", "actor", "protocol", "extension"}
SW_REF_TYPE = re.compile(r"(?<![\w.$])([A-Z]\w*)\s*\.\s*`?[A-Za-z_]")
SW_IMPORT = re.compile(r"(?m)^\s*((?:@[\w]+(?:\([^)]*\))?\s+)*)import\s+(?:(?:typealias|struct|class|enum|protocol|"
                       r"let|var|func|actor)\s+)?([A-Za-z_]\w*)")


def access_of(mods: str) -> str | None:
    for word in re.findall(r"\b(private|fileprivate|internal|public|open|package)\b(\s*\(\s*set\s*\))?", mods):
        if not word[1]:
            return word[0]
    return None


@dataclass
class SwiftDecl:
    path: str
    line: int
    kind: str
    name: str
    access: str          # effective (capped by enclosing type)
    explicit: str | None
    owner: str | None    # enclosing type or extended type's simple name, None at top level
    nested: bool         # inside a type body (for type decls)
    attrs: str


@dataclass
class SwiftFile:
    rel: str
    text: str
    module: str | None
    package: str | None
    imports: dict[str, bool]   # module -> testable
    decls: list[SwiftDecl]


_DECLARING: dict[tuple[str, tuple[str, ...], str], set[str]] = {}


def declaring_files(tree: Tree, names: set[str]) -> set[str]:
    """Swift files (in git grep's view of TREE, before its overlay) that declare or extend one of NAMES: one
    git grep for every name not asked before, shared by the head and base analyses."""
    revs = tuple(tree.grep_rev())
    todo = sorted(n for n in names if (str(tree.root), revs, n) not in _DECLARING)
    chunks = [todo[i:i + 400] for i in range(0, len(todo), 400)]

    def run_chunk(chunk: list[str]) -> tuple[list[str], str]:
        pattern = (r"(^|[^[:alnum:]_])(class|struct|enum|actor|protocol|extension|typealias)[[:space:]]+("
                   + "|".join(chunk) + r")([^[:alnum:]_]|$)")
        done = subprocess.run(["git", "-C", str(tree.root), "grep", "-n", "-o", "-E", pattern, *revs, "--",
                               "*.swift"], capture_output=True, text=True)
        return chunk, done.stdout

    if len(chunks) > 1 and not hasattr(subprocess.run, "call_args_list"):
        with ThreadPoolExecutor(max_workers=min(4, len(chunks))) as pool:
            chunk_results = list(pool.map(run_chunk, chunks))
    else:
        chunk_results = [run_chunk(chunk) for chunk in chunks]
    for chunk, stdout in chunk_results:
        for n in chunk:
            _DECLARING[(str(tree.root), revs, n)] = set()
        for row in stdout.splitlines():
            parts = row.split(":", 3 if revs else 2)
            path, hit = (parts[1], parts[3]) if revs else (parts[0], parts[2])
            word = re.search(r"(?:class|struct|enum|actor|protocol|extension|typealias)\s+(\w+)", hit)
            if word and (str(tree.root), revs, word.group(1)) in _DECLARING:
                _DECLARING[(str(tree.root), revs, word.group(1))].add(path)
    out: set[str] = set()
    for n in names:
        out |= _DECLARING.get((str(tree.root), revs, n), set())
    return out


class SwiftIndex:
    def __init__(self, tree: Tree):
        self.tree = tree
        self.files: dict[str, SwiftFile | None] = {}
        self._package_dirs: dict[str, bool] = {}
        self.types: dict[str, list[SwiftDecl]] = {}      # name -> type decls (any nesting)
        self.members: dict[tuple[str, str], list[SwiftDecl]] = {}
        self.extensions: dict[str, list[SwiftDecl]] = {}
        self.indexed: set[str] = set()

    def module_of(self, rel: str) -> tuple[str | None, str | None]:
        parts = Path(rel).parts
        for i in range(len(parts) - 2, 0, -1):
            if parts[i] in ("Sources", "Tests"):
                pkg = str(Path(*parts[:i]))
                if pkg not in self._package_dirs:
                    self._package_dirs[pkg] = self.tree.exists(f"{pkg}/Package.swift")
                if self._package_dirs[pkg]:
                    return parts[i + 1], pkg
        return None, None

    def load(self, rel: str) -> SwiftFile | None:
        if rel in self.files:
            return self.files[rel]
        raw = self.tree.read(rel)
        if raw is None:
            self.files[rel] = None
            return None
        text = strip_swift(raw)
        module, package = self.module_of(rel)
        imports: dict[str, bool] = {}
        for m in SW_IMPORT.finditer(text):
            imports[m.group(2)] = imports.get(m.group(2), False) or "@testable" in m.group(1)
        decls = self.parse(rel, text)
        f = SwiftFile(rel, text, module, package, imports, decls)
        self.files[rel] = f
        return f

    def parse(self, rel: str, text: str) -> list[SwiftDecl]:
        decls: list[SwiftDecl] = []
        # Scope stack: ("type", name, access, is_protocol, is_enum) or ("ext", name, default_access) or ("other",).
        stack: list[tuple] = []
        pending: tuple | None = None
        token = re.compile(r"[{}]|" + SW_DECL.pattern)
        line_starts = [0]
        for m in re.finditer(r"\n", text):
            line_starts.append(m.end())

        def line_of(pos: int) -> int:
            lo, hi = 0, len(line_starts)
            while lo + 1 < hi:
                mid = (lo + hi) // 2
                if line_starts[mid] <= pos:
                    lo = mid
                else:
                    hi = mid
            return lo + 1

        for m in token.finditer(text):
            g = m.group(0)
            if g == "{":
                stack.append(pending or ("other",))
                pending = None
                continue
            if g == "}":
                if stack:
                    stack.pop()
                pending = None
                continue
            start = m.start()
            if start > 0 and (text[start - 1].isalnum() or text[start - 1] in "_.$"):
                continue
            kind, name = m.group("kind"), (m.group("name") or "").strip("`")
            mods = m.group("mods") or ""
            if kind is None:
                continue
            top = stack[-1] if stack else None
            in_type = top is not None and top[0] in ("type", "ext")
            if top is not None and not in_type:
                if kind in SW_TYPE_KINDS and kind != "extension" and name:
                    pending = ("other",)  # a local type: its members are never named from outside
                continue
            explicit = access_of(mods)
            owner = top[1] if in_type else None
            if kind in SW_TYPE_KINDS:
                if not name:
                    continue
                if kind == "extension":
                    default = {"private": "fileprivate"}.get(explicit or "", explicit) or "internal"
                    decl = SwiftDecl(rel, line_of(start), kind, name, default, explicit, owner, in_type, mods)
                    pending = ("ext", name, default)
                    decls.append(decl)
                    continue
                access = self.effective(explicit, top)
                decl = SwiftDecl(rel, line_of(start), kind, name, access, explicit, owner, in_type, mods)
                decls.append(decl)
                pending = ("type", name, access, kind == "protocol", kind == "enum")
                continue
            if not in_type:
                pending = None
                continue
            if kind == "func" and name in ("", "?", "!"):
                continue
            if kind == "init" or kind == "subscript":
                name = kind
            if kind == "case":
                if not (top[0] == "type" and top[4]):
                    continue
                # enum cases take the enum's access
                rest = text[m.start("name") if m.group("name") else m.end():text.find("\n", m.end())]
                rest = re.sub(r"\((?:[^()]|\([^()]*\))*\)", "", rest)
                for case_name in re.findall(r"(?:^|,)\s*`?([A-Za-z_]\w*)`?", rest):
                    decls.append(SwiftDecl(rel, line_of(start), "case", case_name, top[2], None, owner, True, mods))
                continue
            if not name or not re.fullmatch(r"[A-Za-z_]\w*", name):
                continue
            access = self.effective(explicit, top)
            decls.append(SwiftDecl(rel, line_of(start), kind, name, access, explicit, owner, True, mods))
            if kind in ("var", "let"):
                # `let a = 1, b = 2` binds more than one name
                tail = text[m.end():text.find("\n", m.end())]
                for extra in re.findall(r",\s*([a-z_]\w*)\s*[:=]", tail):
                    decls.append(SwiftDecl(rel, line_of(start), kind, extra, access, explicit, owner, True, mods))
            pending = ("other",) if kind in ("func", "init", "subscript", "var", "let") else pending
        return decls

    @staticmethod
    def effective(explicit: str | None, top: tuple | None) -> str:
        if top is None:
            return explicit or "internal"
        if top[0] == "type":
            if top[3]:  # protocol requirement
                return top[2]
            access = explicit or "internal"
            return min(access, top[2], key=ACCESS.__getitem__) if access not in ("private", "fileprivate") else access
        # extension member: its own word, else the extension's
        access = explicit or top[2]
        return access

    def index_names(self, names: set[str]) -> None:
        names = {n for n in names if n not in self.indexed}
        if not names:
            return
        self.indexed |= names
        files = declaring_files(self.tree, names)
        files |= {p for p, t in self.tree.overlay.items() if p.endswith(".swift") and t is not None}
        files -= {p for p, t in self.tree.overlay.items() if t is None}
        for rel in sorted(files):
            f = self.load(rel)
            if f is None:
                continue
            for d in f.decls:
                if d.kind in SW_TYPE_KINDS and d.kind != "extension" and d.name in names:
                    self.types.setdefault(d.name, []).append(d)
                if d.kind == "extension" and d.name in names:
                    self.extensions.setdefault(d.name, []).append(d)
                if d.owner in names and d.kind not in ("extension",):
                    self.members.setdefault((d.owner, d.name), []).append(d)

    def visible(self, d: SwiftDecl, ref: SwiftFile) -> bool:
        if d.access in ("public", "open"):
            return True
        owner = self.files.get(d.path)
        if owner is None or owner.module is None:
            return True  # not an SPM module we can place: never judged
        if d.access == "package":
            return owner.package == ref.package
        if d.access == "internal":
            return owner.module == ref.module or ref.imports.get(owner.module, False)
        return d.path == ref.rel

    def reachable(self, d: SwiftDecl, ref: SwiftFile) -> bool:
        """Whether REF's module could name D's module at all (same module, or an import of it)."""
        owner = self.files.get(d.path)
        if owner is None or owner.module is None:
            return False
        return owner.module == ref.module or owner.module in ref.imports

    def check_file(self, rel: str, only: set[str] | None = None) -> list[Finding]:
        f = self.load(rel)
        if f is None or f.module is None:
            return []
        findings: list[Finding] = []
        # A private type nested in a type, with @Observable attached.
        for d in f.decls:
            if d.kind in ("class", "struct", "actor") and d.nested and d.explicit == "private" and \
                    re.search(r"@Observable\b", d.attrs):
                findings.append(Finding(rel, d.line, "swift-private-observable", d.name,
                                        f"`@Observable private {d.kind} {d.name}` nested in {d.owner}: the macro's "
                                        f"expansion cannot see a private nested type ('{d.name}' is inaccessible due "
                                        f"to 'private' protection level); make it fileprivate"))
        refs = [(m.group(1), m.group(2), m.start()) for m in
                re.finditer(r"(?<![\w.$])([A-Z]\w*)\s*\.\s*`?([A-Za-z_]\w*)`?", f.text)
                if m.group(2) not in ("self", "Type", "Protocol", "init")]
        if only is not None:
            refs = [r for r in refs if r[0] in only or f"{r[0]}.{r[1]}" in only]
        if not refs:
            return findings
        self.index_names({r[0] for r in refs})
        seen: set[tuple[int, str]] = set()
        line_starts = [0] + [m.end() for m in re.finditer(r"\n", f.text)]

        def line_of(pos: int) -> int:
            import bisect  # noqa: PLC0415
            return bisect.bisect_right(line_starts, pos)

        own_names = {d.name for d in f.decls}
        for type_name, member, pos in refs:
            decls = self.types.get(type_name, [])
            if not decls:
                continue
            same = [d for d in decls if self.files[d.path].module == f.module]
            candidates = same or [d for d in decls if self.reachable(d, f)]
            if not candidates:
                continue
            line = line_of(pos)
            # The type itself, reached only through a plain import of a module where it is internal.
            top_level = [d for d in candidates if not d.nested]
            if not same and top_level and not any(self.visible(d, f) for d in top_level) and type_name not in own_names:
                key = (line, type_name)
                if key not in seen:
                    seen.add(key)
                    d = top_level[0]
                    findings.append(Finding(
                        rel, line, "swift-inaccessible-type", type_name,
                        f"`{type_name}` is {d.access} in {self.files[d.path].module} ({d.path}:{d.line}), and "
                        f"{f.module} imports it without @testable: '{type_name}' is inaccessible due to "
                        f"'{d.access}' protection level; make it public"))
                continue
            member_decls = self.members.get((type_name, member), [])
            member_decls = [d for d in member_decls if d.kind not in SW_TYPE_KINDS or d.nested]
            if not member_decls:
                continue
            if any(self.visible(d, f) for d in member_decls):
                continue
            # A member of the same name on a type of another module F cannot see is not this type's.
            relevant = [d for d in member_decls if self.reachable(d, f) or d.path == rel]
            if not relevant:
                continue
            key = (line, f"{type_name}.{member}")
            if key in seen:
                continue
            seen.add(key)
            d = relevant[0]
            where = self.files[d.path].module
            how = "imports it without @testable" if d.access == "internal" else "is another file"
            findings.append(Finding(
                rel, line, "swift-inaccessible-member", f"{type_name}.{member}",
                f"`{type_name}.{member}` is {d.access} ({d.path}:{d.line}, module {where}), and {f.module} {how}: "
                f"'{member}' is inaccessible due to '{d.access}' protection level"))
        return findings

    def narrowed(self, rel: str, base_text: str | None) -> set[str]:
        """`Type.member` and type names of REL whose access at the head is lower than at the base, or gone."""
        if base_text is None:
            return set()
        head = self.load(rel)
        base = SwiftIndex(Tree(self.tree.root, {rel: base_text})).load(rel)
        if base is None:
            return set()

        def table(f: SwiftFile | None) -> dict[str, int]:
            out: dict[str, int] = {}
            for d in (f.decls if f else []):
                if d.kind == "extension":
                    continue
                key = f"{d.owner}.{d.name}" if d.owner else d.name
                out[key] = max(out.get(key, -1), ACCESS[d.access])
            return out

        before, after = table(base), table(head)
        return {k for k, v in before.items() if after.get(k, -1) < v and v >= ACCESS["internal"]}


# ---------------------------------------------------------------------------------------------------------------

SCOPE_DIRS = ("Packages/", "cmux-next-ios/", "cmux-tui/", "Native/", "first-party-apps/", "ios/", "workers/",
              "services/", "cmux-screen/")


def in_scope(rel: str) -> bool:
    return rel.endswith((".rs", ".swift")) and rel.startswith(SCOPE_DIRS)


def git(repo: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(repo), *args], capture_output=True, text=True, check=True).stdout


def read_blobs(repo: Path, rev: str, paths: list[str]) -> dict[str, str | None]:
    """REV's text of each of PATHS (None where it has none), in one `git cat-file --batch`."""
    done = subprocess.run(["git", "-C", str(repo), "cat-file", "--batch"], capture_output=True, check=True,
                          input="".join(f"{rev}:{p}\n" for p in paths).encode())
    out: dict[str, str | None] = {}
    data, at = done.stdout, 0
    for rel in paths:
        end = data.index(b"\n", at)
        header = data[at:end].split()
        at = end + 1
        if len(header) == 3 and header[1] == b"blob":
            size = int(header[2])
            out[rel] = data[at:at + size].decode(errors="replace")
            at += size + 1
        else:
            out[rel] = None
    return out


def referencers(repo: Path, names: set[str], suffix: str, dirs: list[str], revs: list[str]) -> list[str]:
    if not names or not dirs:
        return []
    args = ["grep", "-l", "-w"]
    for name in sorted(names):
        args += ["-e", name.split(".")[-1]]
    done = subprocess.run(["git", "-C", str(repo), *args, *revs, "--", *[f"{d}*{suffix}" for d in dirs]],
                          capture_output=True, text=True)
    return [line.split(":", 1)[1] if revs else line for line in done.stdout.split()]


def analyze(tree: Tree, files: list[str], swift_only: dict[str, set[str]] | None = None,
            *, rust: RustIndex | None = None, swift: SwiftIndex | None = None) -> list[Finding]:
    rust = rust if rust is not None else RustIndex(tree)
    swift = swift if swift is not None else SwiftIndex(tree)
    out: list[Finding] = []
    wanted: set[str] = set()
    for rel in files:
        f = swift.load(rel) if rel.endswith(".swift") else None
        if f is not None and f.module is not None:
            wanted |= set(SW_REF_TYPE.findall(f.text))
    swift.index_names(wanted)
    for rel in files:
        if rel.endswith(".rs"):
            out += rust.check_file(rel)
        elif rel.endswith(".swift"):
            out += swift.check_file(rel, (swift_only or {}).get(rel))
    return out


def check(args: argparse.Namespace) -> int:
    started = time.monotonic()
    repo = Path(args.repo).resolve()
    head = args.head or "HEAD"
    changed_rows = git(repo, "diff", "--name-status", "--no-renames", args.base, head).splitlines()
    changed = [row.split("\t", 1)[1] for row in changed_rows if "\t" in row]
    changed = [p for p in changed if in_scope(p)]
    if not changed:
        print("access levels: no Rust or Swift source changed")
        return 0
    base_text = read_blobs(repo, args.base, changed)
    head_tree: Tree = GitTree(repo, head) if args.from_git else Tree(repo)
    head_paths: set[str] | None = head_tree.paths if isinstance(head_tree, GitTree) else None
    with head_tree:
        revs = head_tree.grep_rev()
        targets = [p for p in changed if head_tree.exists(p)]
        # A narrowing change: send the files that name what it narrowed through the check too.
        rust_head, swift_head = RustIndex(head_tree), SwiftIndex(head_tree)
        rs_names: set[str] = set()
        rs_dirs: set[str] = set()
        sw_names: set[str] = set()
        for rel in changed:
            if rel.endswith(".rs"):
                names = rust_head.narrowed(rel, base_text[rel])
                if names:
                    rs_names |= names
                    src = RustIndex.crate_src(rel, head_tree)
                    rs_dirs.add(str(Path(src).parent) + "/" if src else "cmux-tui/")
            elif rel.endswith(".swift"):
                sw_names |= swift_head.narrowed(rel, base_text[rel])
        swift_only: dict[str, set[str]] = {}
        extra: list[str] = []
        if rs_names and sw_names and not hasattr(referencers, "call_args_list"):
            with ThreadPoolExecutor(max_workers=2) as pool:
                f_rs = pool.submit(referencers, repo, rs_names, ".rs",
                                   sorted({"cmux-tui/", "cmux-next-ios/", *rs_dirs}), revs)
                f_sw = pool.submit(referencers, repo, sw_names, ".swift", ["Packages/", "cmux-next-ios/"], revs)
                rs_refs, sw_refs = f_rs.result(), f_sw.result()
        else:
            rs_refs = (referencers(repo, rs_names, ".rs",
                                   sorted({"cmux-tui/", "cmux-next-ios/", *rs_dirs}), revs)
                       if rs_names else [])
            sw_refs = (referencers(repo, sw_names, ".swift", ["Packages/", "cmux-next-ios/"], revs)
                       if sw_names else [])
        extra += rs_refs
        if sw_refs:
            sw_filter = {n for n in sw_names} | {n.split(".")[0] for n in sw_names}
            for rel in sw_refs:
                swift_only[rel] = sw_filter
                extra.append(rel)
        extra = [p for p in dict.fromkeys(extra) if p not in targets and in_scope(p)][:MAX_REFERENCERS]
        files = targets + extra
        head_findings = analyze(head_tree, files, swift_only, rust=rust_head, swift=swift_head)
    base_findings: set[tuple[str, str, str, str]] = set()
    if head_findings:
        base_tree: Tree = (GitTree(repo, head, dict(base_text), paths=head_paths)
                           if head_paths is not None else Tree(repo, dict(base_text)))
        with base_tree:
            finding_files = [p for p in dict.fromkeys(f.path for f in head_findings) if base_tree.exists(p)]
            if finding_files:
                base_findings = {f.key for f in analyze(base_tree, finding_files, swift_only)}
    new = [f for f in head_findings if f.key not in base_findings]
    shared = [f for f in head_findings if f.key in base_findings]
    for f in shared:
        print(f"note (the base has it too): {f.render()}")
    for f in new:
        print(f"::error file={f.path},line={f.line},title=access levels::{f.message}")
        print(f.render())
    seconds = time.monotonic() - started
    print(f"access levels: {len(new)} new, {len(shared)} on the base too; {len(targets)} changed and {len(extra)} "
          f"referencing files read in {seconds:.1f} s")
    return 1 if new else 0


def scan(args: argparse.Namespace) -> int:
    repo = Path(args.repo).resolve()
    files = []
    for a in args.files:
        p = Path(a).resolve()
        files.append(str(p.relative_to(repo)) if p.is_relative_to(repo) else a)
    findings = analyze(Tree(repo), files)
    for f in findings:
        print(f.render())
    return 1 if findings else 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = parser.add_subparsers(dest="command", required=True)
    c = sub.add_parser("check")
    c.add_argument("--base", required=True)
    c.add_argument("--head")
    c.add_argument("--repo", default=str(ROOT))
    c.add_argument("--from-git", action="store_true",
                   help="read the head from git objects, not the working tree (a commit that is not checked out)")
    s = sub.add_parser("scan")
    s.add_argument("files", nargs="+")
    s.add_argument("--repo", default=str(ROOT))
    args = parser.parse_args(argv)
    return check(args) if args.command == "check" else scan(args)


if __name__ == "__main__":
    sys.exit(main())
