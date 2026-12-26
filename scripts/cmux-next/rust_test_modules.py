# Opens only .rs files, below the folder its caller names (scripts/ci/guard_step_inputs.py DECLARED):
# guard-inputs: **/*.rs
"""Which Rust files under cmux-tui/crates compile only in tests, for the ratchets that count product code.

A file is test code when its name says so (`tests.rs`, `*_tests.rs`, `*_test.rs`), when its parent
declares it with a test-only cfg (`#[cfg(test)] mod name;` or `#[cfg(all(test, unix))]`, as `name.rs`,
`name/mod.rs` or a `#[path = "..."]`), or when it sits below such a module (its own `mod x;` files).
2026-11-11: hub/mod.rs's `#[cfg(test)] mod remote_table_bench;` (cmux#41040) made check-spawn-owner.py
count a bench's `std::thread::spawn` as product code and turned feat-cmux-next red; the guards that
skipped only by file name all shared that gap. crash_ratchet.py has had the same rule since 2026-10-24.

A text scan: each file is read once as bytes and only the ones naming `#[cfg(` are decoded, and a
declaration is matched only at each `#[cfg(` (about 0.15 s for every crate). Rules are tested by
tests/test_spawn_owner_ratchet.py.

The guards run as `python3 -I` from a checkout or from the installed copy of scripts/cmux-next (the whole
folder is copied together), so they load this file from their own folder:
    spec = importlib.util.spec_from_file_location("rust_test_modules", os.path.join(HERE, "rust_test_modules.py"))
"""

from __future__ import annotations

import os
import re
import sys
import threading

# A test-only cfg: `cfg(test)`, or `cfg(all(...))` with `test` as one of its top-level predicates
# (`cfg(all(test, unix))`); never `any(test, ...)` or `not(test)`, which also compile outside tests.
_CFG_ITEM = r'(?:(?:any|all|not)\([^()]*\)|\w+\s*=\s*"[^"]*"|\w+)'
_TEST_CFG = (r"(?:test|all\(\s*(?:" + _CFG_ITEM + r"\s*,\s*)*test\s*(?:,\s*" + _CFG_ITEM
             + r"\s*)*,?\s*\))")
# `#[cfg(test)] mod name;`, other attributes after the cfg; attributes before it are read back from it.
TEST_MOD_DECL = re.compile(r"#\[cfg\(" + _TEST_CFG + r"\)\]\s*(?P<attrs>(?:#\[[^\]]*\]\s*)*)"
                           r"(?:pub(?:\([^)]*\))?\s+)?mod\s+(?P<name>\w+)\s*;")
RUST_PATH_ATTR = re.compile(r'#\[path\s*=\s*"(?P<path>[^"]+)"\s*\]')
SKIP_DIRS = {"target", ".build", "node_modules"}


def is_test_name(name: str) -> bool:
    return name == "tests.rs" or name.endswith(("_tests.rs", "_test.rs"))


def module_folder(path: str) -> str:
    """The folder that holds PATH's own `mod x;` files: a mod.rs, lib.rs or main.rs owns its folder,
    any other foo.rs owns foo/."""
    here, name = os.path.split(path)
    return here if name in ("mod.rs", "lib.rs", "main.rs") else os.path.join(here, name[:-3])


class TestModules:
    """The files and folders that hold only test code. Paths are as the caller joins them (one root)."""

    def __init__(self) -> None:
        self.files: set[str] = set()
        self.folders: set[str] = set()
        self._dir_cache: dict[str, bool] = {}

    def _add_folder(self, folder: str) -> None:
        if folder not in self.folders:
            self.folders.add(folder)
            if self._dir_cache:
                self._dir_cache.clear()

    def add_file(self, path: str, raw: bytes) -> None:
        """Notes PATH (its bytes RAW): a test-named file's own modules, and its `#[cfg(test)] mod x;`s."""
        if is_test_name(os.path.basename(path)):
            self._add_folder(module_folder(path))
            return
        if b"#[cfg(" in raw and b"mod " in raw:
            self._add_decls(path, raw.decode("utf-8", errors="replace"))

    def _add_decls(self, path: str, text: str) -> None:
        here = os.path.dirname(path)
        at = text.find("#[cfg(")
        while at >= 0:
            decl = TEST_MOD_DECL.match(text, at)
            line_start = text.rfind("\n", 0, at) + 1
            at = text.find("#[cfg(", at + 6)
            lead = text[line_start:decl.start()] if decl else ""
            if not decl or "//" in lead or not (lead.strip() == "" or lead.lstrip().startswith("#[")):
                continue  # no declaration, a commented-out one, or not at an item's start
            attrs, end = [lead, decl.group("attrs") or ""], line_start
            while end > 0:  # attributes on the lines above (a `#[path]` before the cfg)
                start = text.rfind("\n", 0, end - 1) + 1
                line = text[start:end].strip()
                if not line.startswith("#["):
                    break
                attrs.append(line)
                end = start
            attr = RUST_PATH_ATTR.search("\n".join(attrs))
            if attr:
                target = os.path.normpath(os.path.join(here, attr.group("path")))
                self.files.add(target)
                self._add_folder(os.path.dirname(target) if os.path.basename(target) == "mod.rs" else target[:-3])
                continue
            module = os.path.join(module_folder(path), decl.group("name"))
            self.files.update((module + ".rs", os.path.join(module, "mod.rs")))
            self._add_folder(module)

    def contains(self, path: str) -> bool:
        """True when PATH compiles only in tests (by its name, its parent's cfg, or a test module above it)."""
        norm = os.path.normpath(path)
        parent, base = os.path.split(norm)
        if is_test_name(base) or norm in self.files:
            return True
        if not self.folders:
            return False
        cached = self._dir_cache.get(parent)
        if cached is not None:
            return cached
        cur = parent
        trail: list[str] = []
        result = False
        while cur:
            hit = self._dir_cache.get(cur)
            if hit is not None:
                result = hit
                break
            if cur in self.folders:
                result = True
                break
            trail.append(cur)
            up = os.path.dirname(cur)
            if up == cur:
                break
            cur = up
        for folder in trail:
            self._dir_cache[folder] = result
        return result


def _scan_rust_chunk(paths: list[str]) -> tuple[set[str], set[str]]:
    local = TestModules()
    for path in paths:
        try:
            with open(path, "rb") as f:
                raw = f.read()
        except OSError:
            continue
        if b"#[cfg(" in raw and b"mod " in raw:
            local._add_decls(path, raw.decode("utf-8", errors="replace"))
    return local.files, local.folders


def scan(top: str) -> TestModules:
    """Every test-only file and folder below TOP (a crate, or cmux-tui/crates), read once."""
    modules = TestModules()
    non_test: list[str] = []
    stack = [os.fspath(top)]
    while stack:
        cur = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    name = entry.name
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            if name not in SKIP_DIRS and not name.startswith("."):
                                stack.append(entry.path)
                        elif name.endswith(".rs"):
                            path = entry.path
                            if is_test_name(name):
                                modules._add_folder(module_folder(path))
                            else:
                                non_test.append(path)
                    except OSError:
                        pass
        except OSError:
            pass
    workers = min(os.cpu_count() or 1, 8)
    if (
        len(non_test) >= 512
        and workers >= 2
        and threading.active_count() == 1
        and getattr(sys.modules.get(__name__), "_scan_rust_chunk", None) is _scan_rust_chunk
    ):
        try:
            import multiprocessing
            from concurrent.futures import ProcessPoolExecutor

            chunk_size = max(128, (len(non_test) + workers * 2 - 1) // (workers * 2))
            chunks = [non_test[i:i + chunk_size] for i in range(0, len(non_test), chunk_size)]
            with ProcessPoolExecutor(workers, mp_context=multiprocessing.get_context("fork")) as pool:
                for files, folders in pool.map(_scan_rust_chunk, chunks):
                    modules.files.update(files)
                    for folder in folders:
                        modules._add_folder(folder)
            return modules
        except (OSError, ValueError):
            pass
    files, folders = _scan_rust_chunk(non_test)
    modules.files.update(files)
    for folder in folders:
        modules._add_folder(folder)
    return modules


# An inline test module: a test-only cfg (`#[cfg(test)]`, `#[cfg(all(test, acpmux_tests_hub))]`), any
# further attributes, then `[pub[(..)]] mod name {`.
INLINE_TEST_MOD = re.compile(r"^[ \t]*#\[cfg\(" + _TEST_CFG + r"\)\]\s*\n(?:[ \t]*#\[[^\n]*\]\s*\n)*[ \t]*(?:pub(?:\([^)]*\))?\s+)?"
                             r"mod\s+\w+\s*\{", re.MULTILINE)
_RAW_STRING = re.compile(r'b?r(#*)"')
_CHAR = re.compile(r"b?'(?:\\(?:x[0-9a-fA-F]{2}|u\{[0-9a-fA-F]+\}|.)|[^\\'\n])'")
_BLOCK_TOK = re.compile(r'//|/\*|b?r(#*)"|"|b?\'|[{}]')
_BLOCK_COMMENT_TOK = re.compile(r"/\*|\*/")
_STR_END_TOK = re.compile(r'\\.|"', re.S)


def _block_end(text: str, open_brace: int) -> int | None:
    """The index just past the `}` closing the `{` at OPEN_BRACE, skipping comments, strings and char literals
    (None when it never closes)."""
    depth, i, n = 0, open_brace, len(text)
    while i < n:
        m = _BLOCK_TOK.search(text, i)
        if not m:
            return None
        tok = m.group(0)
        s = m.start()
        if tok == "{":
            depth += 1
            i = m.end()
        elif tok == "}":
            depth -= 1
            if depth == 0:
                return m.end()
            i = m.end()
        elif tok == "//":
            nl = text.find("\n", s)
            i = n if nl < 0 else nl + 1
        elif tok == "/*":
            nested = 1
            pos = m.end()
            while nested:
                cm = _BLOCK_COMMENT_TOK.search(text, pos)
                if not cm:
                    return None
                nested += 1 if cm.group(0) == "/*" else -1
                pos = cm.end()
            i = pos
        elif tok == '"':
            pos = m.end()
            while True:
                sm = _STR_END_TOK.search(text, pos)
                if not sm:
                    return None
                pos = sm.end()
                if sm.group(0) == '"':
                    break
            i = pos
        elif tok[-1] == '"':  # b?r(#*)"
            if s > 0 and (text[s - 1].isalnum() or text[s - 1] == "_"):
                # Preceded by an identifier char, so not a raw string: fall through to the quote.
                i = m.end() - 1
                continue
            hashes = m.group(1)
            close = text.find('"' + hashes, m.end())
            if close < 0:
                return None
            i = close + 1 + len(hashes)
        else:  # ' or b'
            char = _CHAR.match(text, s)
            i = char.end() if char else s + 1
    return None


def product_text(text: str) -> str:
    """TEXT with each inline `#[cfg(test)] mod name { ... }` blanked (its newlines kept, so line numbers hold).
    Only the module's own block is test code: product code after a test module still counts (the old reading,
    everything after the first one, hid live code behind a mid-file test module, and a sweep that moved such a
    module out then read as adding that code). A module whose braces never close blanks the rest of the file."""
    out, pos = [], 0
    while True:
        match = INLINE_TEST_MOD.search(text, pos)
        if not match:
            out.append(text[pos:])
            return "".join(out)
        end = _block_end(text, match.end() - 1)
        out.append(text[pos:match.start()])
        if end is None:
            out.append("\n" * text.count("\n", match.start()))
            return "".join(out)
        out.append("\n" * text.count("\n", match.start(), end))
        pos = end
