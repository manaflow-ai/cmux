# Opens only .rs files, below the folder its caller names (scripts/ci/guard_step_inputs.py DECLARED):
# guard-inputs: **/*.rs
"""Which Rust files under cmux-tui/crates compile only in tests, for the ratchets that count product code.

A file is test code when its name says so (`tests.rs`, `*_tests.rs`, `*_test.rs`), when its parent
declares it with a test-only cfg (`#[cfg(test)] mod name;` or `#[cfg(all(test, unix))]`, as `name.rs`,
`name/mod.rs` or a `#[path = "..."]`), or when it sits below such a module (its own `mod x;` files).
2026-11-11: hub/mod.rs's `#[cfg(test)] mod remote_table_bench;` (cmux#41040) made check-spawn-owner.py
count a bench's `std::thread::spawn` as product code and turned feat-cmux-next red; the guards that
skipped only by file name all shared that gap. crash_ratchet.py has had the same rule since 2026-10-24.

A text scan: each file is read once as bytes, only files naming an external `mod x;` (or `#[cfg(` /
`#[path` with `mod `) are decoded, and a declaration is matched only at each marker. Rules are tested by
tests/test_spawn_owner_ratchet.py.

The guards run as `python3 -I` from a checkout or from the installed copy of scripts/cmux-next (the whole
folder is copied together), so they load this file from their own folder:
    spec = importlib.util.spec_from_file_location("rust_test_modules", os.path.join(HERE, "rust_test_modules.py"))
"""

from __future__ import annotations

import os
import re

# A test-only cfg: `cfg(test)`, or `cfg(all(...))` with `test` as one of its top-level predicates
# (`cfg(all(test, unix))`); never `any(test, ...)` or `not(test)`, which also compile outside tests.
_CFG_ITEM = r'(?:(?:any|all|not)\([^()]*\)|\w+\s*=\s*"[^"]*"|\w+)'
_TEST_CFG = (r"(?:test|all\(\s*(?:" + _CFG_ITEM + r"\s*,\s*)*test\s*(?:,\s*" + _CFG_ITEM
             + r"\s*)*,?\s*\))")
# One Rust outer attribute `#[...]`, including multi-line `#[allow(\n...\n)]` and `]` inside `"..."`.
# Unrolled so adjacent segments are separated by literal `"` / `\` tokens (linear time, no backtracking).
_OUTER_ATTR = r'#\[[^"\]]*(?:"[^"\\]*(?:\\.[^"\\]*)*"[^"\]]*)*\]'
# `#[cfg(test)] mod name;`, other attributes after the cfg; attributes before it are read back from it.
TEST_MOD_DECL = re.compile(
    r"#\[cfg\(" + _TEST_CFG + r"\)\]\s*(?P<attrs>(?:" + _OUTER_ATTR + r"\s*)*)"
    r"(?:pub(?:\([^)]*\))?\s+)?mod\s+(?P<name>\w+)\s*;"
)
# `#[path = "..."] mod name;` (with or without a `#[cfg(test)]`).
PATH_MOD_DECL = re.compile(
    r'#\[path\s*=\s*"(?P<path>[^"]+)"\s*\]\s*(?:' + _OUTER_ATTR + r"\s*)*"
    r"(?:pub(?:\([^)]*\))?\s+)?mod\s+\w+\s*;"
)
# Any external `mod name;` declaration, to detect targets that also build outside tests.
EXT_MOD_DECL = re.compile(r"(?:pub(?:\([^)]*\))?\s+)?mod\s+(?P<name>\w+)\s*;")
# Fast bytes pre-filter matching lines with an external `mod name;` declaration.
_EXT_MOD_BYTES = re.compile(rb"(?m)^[ \t]*(?:#\[[^\n]*\][ \t]*)*(?:pub(?:\([^)]*\))?[ \t]+)?mod[ \t]+\w+[ \t]*;")
RUST_PATH_ATTR = re.compile(r'#\[path\s*=\s*"(?P<path>[^"]+)"\s*\]')
SKIP_DIRS = {"target", ".build", "node_modules"}


def _is_under_tests_dir(path: str) -> bool:
    parts = os.path.normpath(path).split(os.sep)
    if "tests" not in parts:
        return False
    last_tests = len(parts) - 1 - parts[::-1].index("tests")
    return "src" not in parts[last_tests + 1:]


def _safe_test_rel_path(rel_path: str, here: str) -> str | None:
    """Resolve `#[path = REL_PATH]` from a test-named file, rejecting absolute paths and `..`
    traversals that escape outside a `tests/` directory (e.g. back into production `src/`)."""
    if not rel_path or os.path.isabs(rel_path):
        return None
    rel_parts = [p for p in rel_path.replace("\\", "/").split("/") if p and p != "."]
    target = os.path.normpath(os.path.join(here, rel_path))
    if ".." not in rel_parts:
        return target
    if "tests" not in rel_parts or not _is_under_tests_dir(target):
        return None
    return target


def is_test_name(name: str) -> bool:
    return name == "tests.rs" or name.endswith(("_tests.rs", "_test.rs"))


def module_folder(path: str) -> str:
    """The folder that holds PATH's own `mod x;` files: a mod.rs, lib.rs or main.rs owns its folder,
    any other foo.rs owns foo/."""
    here, name = os.path.split(path)
    return here if name in ("mod.rs", "lib.rs", "main.rs") else os.path.join(here, name[:-3])


def _is_item_lead(lead: str) -> bool:
    return "//" not in lead and (lead.strip() == "" or lead.lstrip().startswith("#["))


class TestModules:
    """The files and folders that hold only test code. Paths are as the caller joins them (one root)."""

    def __init__(self) -> None:
        self.files: set[str] = set()
        self.folders: set[str] = set()
        self._cfg_files: set[str] = set()
        self._cfg_folders: set[str] = set()
        self._non_test_refs: dict[str, set[str]] = {}

    def _record_target(self, target: str, *, from_cfg: bool) -> None:
        folder = (
            os.path.dirname(target)
            if os.path.basename(target) == "mod.rs"
            else (target[:-3] if target.endswith(".rs") else target)
        )
        self.files.add(target)
        self.folders.add(folder)
        if from_cfg:
            self._cfg_files.add(target)
            self._cfg_folders.add(folder)

    def _record_path(self, here: str, rel_path: str) -> None:
        self._record_target(os.path.normpath(os.path.join(here, rel_path)), from_cfg=True)

    def add_file(self, path: str, raw: bytes) -> None:
        """Notes PATH (its bytes RAW): a test-named file's own modules (including safe `#[path = "..."]`
        child modules), and a product file's `#[cfg(test)] mod x;`s and non-test `mod x;` refs."""
        if is_test_name(os.path.basename(path)):
            folder = os.path.normpath(module_folder(path))
            self.folders.add(folder)
            self._cfg_folders.add(folder)
            if b"#[path" in raw and b"mod " in raw:
                self._add_path_decls(path, raw.decode("utf-8", errors="replace"))
            return
        if b"mod " in raw and (b"#[cfg(" in raw or _EXT_MOD_BYTES.search(raw)):
            self._add_decls(path, raw.decode("utf-8", errors="replace"))

    def _add_path_decls(self, path: str, text: str) -> None:
        here = os.path.dirname(path)
        at = text.find("#[path")
        while at >= 0:
            decl = PATH_MOD_DECL.match(text, at)
            line_start = text.rfind("\n", 0, at) + 1
            at = text.find("#[path", at + 6)
            if not decl or not _is_item_lead(text[line_start:decl.start()]):
                continue
            target = _safe_test_rel_path(decl.group("path"), here)
            if target is not None:
                self._record_target(target, from_cfg=False)

    def _add_decls(self, path: str, text: str) -> None:
        here = os.path.dirname(path)
        norm_path = os.path.normpath(path)
        prod = product_text(text) if "#[cfg(" in text else text
        test_mod_ends: set[int] = set()
        at = prod.find("#[cfg(")
        while at >= 0:
            decl = TEST_MOD_DECL.match(prod, at)
            line_start = prod.rfind("\n", 0, at) + 1
            at = prod.find("#[cfg(", at + 6)
            lead = prod[line_start:decl.start()] if decl else ""
            if not decl or not _is_item_lead(lead):
                continue  # no declaration, a commented-out one, or not at an item's start
            test_mod_ends.add(decl.end())
            attrs, end = [lead, decl.group("attrs") or ""], line_start
            while end > 0:  # attributes on the lines above (a `#[path]` before the cfg)
                start = prod.rfind("\n", 0, end - 1) + 1
                line = prod[start:end].strip()
                if not line.startswith("#["):
                    break
                attrs.append(line)
                end = start
            attr = RUST_PATH_ATTR.search("\n".join(attrs))
            if attr:
                self._record_path(here, attr.group("path"))
                continue
            module = os.path.normpath(os.path.join(module_folder(path), decl.group("name")))
            targets = (module + ".rs", os.path.join(module, "mod.rs"))
            self.files.update(targets)
            self.folders.add(module)
            self._cfg_files.update(targets)
            self._cfg_folders.add(module)
        if _is_under_tests_dir(norm_path):
            return
        # Record non-test external `mod` declarations so a `#[path = "..."]` in a test-named file
        # cannot exempt a module that also compiles outside tests.
        path_by_end: dict[int, str] = {}
        pat = prod.find("#[path")
        while pat >= 0:
            pdecl = PATH_MOD_DECL.match(prod, pat)
            line_start = prod.rfind("\n", 0, pat) + 1
            pat = prod.find("#[path", pat + 6)
            if pdecl and _is_item_lead(prod[line_start:pdecl.start()]):
                path_by_end[pdecl.end()] = pdecl.group("path")
        base_folder = module_folder(path)
        for m in EXT_MOD_DECL.finditer(prod):
            if m.end() in test_mod_ends:
                continue
            line_start = prod.rfind("\n", 0, m.start()) + 1
            if not _is_item_lead(prod[line_start:m.start()]):
                continue
            rel = path_by_end.get(m.end())
            if rel is not None:
                target = os.path.normpath(os.path.join(here, rel))
                self._non_test_refs.setdefault(target, set()).add(norm_path)
            else:
                module = os.path.normpath(os.path.join(base_folder, m.group("name")))
                self._non_test_refs.setdefault(module + ".rs", set()).add(norm_path)
                self._non_test_refs.setdefault(os.path.join(module, "mod.rs"), set()).add(norm_path)

    def _has_non_test_declarer(self, target: str, seen: set[str]) -> bool:
        declarers = self._non_test_refs.get(target)
        if not declarers:
            return False
        seen.add(target)
        try:
            return any(not self._is_test_only(d, seen) for d in declarers)
        finally:
            seen.remove(target)

    def _folder_match(self, norm: str, folders: set[str]) -> str | None:
        parent = os.path.dirname(norm)
        while parent:
            if parent in folders:
                return parent
            up = os.path.dirname(parent)
            if up == parent:
                return None
            parent = up
        return None

    def _is_test_only(self, norm: str, seen: set[str]) -> bool:
        if norm in seen:
            return False
        if (
            is_test_name(os.path.basename(norm))
            or norm in self._cfg_files
            or self._folder_match(norm, self._cfg_folders) is not None
        ):
            return True
        if norm in self.files:
            return not self._has_non_test_declarer(norm, seen)
        folder = self._folder_match(norm, self.folders)
        if folder is None:
            return False
        if self._has_non_test_declarer(norm, seen):
            return False
        for owner in (folder + ".rs", os.path.join(folder, "mod.rs")):
            if self._has_non_test_declarer(owner, seen):
                return False
        return True

    def _prune_path_targets(self) -> None:
        self.files = {f for f in self.files if f in self._cfg_files or not self._has_non_test_declarer(f, set())}
        pruned_folders: set[str] = set()
        for folder in self.folders:
            if folder in self._cfg_folders:
                pruned_folders.add(folder)
                continue
            owners = (folder + ".rs", os.path.join(folder, "mod.rs"))
            if not any(self._has_non_test_declarer(owner, set()) for owner in owners):
                pruned_folders.add(folder)
        self.folders = pruned_folders

    def contains(self, path: str) -> bool:
        """True when PATH compiles only in tests (by its name, its parent's cfg, or a test module above it)."""
        return self._is_test_only(os.path.normpath(path), set())


def scan(top: str) -> TestModules:
    """Every test-only file and folder below TOP (a crate, or cmux-tui/crates), read once."""
    modules = TestModules()
    for dirpath, dirnames, filenames in os.walk(top):
        dirnames[:] = [d for d in dirnames if d not in SKIP_DIRS and not d.startswith(".")]
        for name in filenames:
            if not name.endswith(".rs"):
                continue
            path = os.path.join(dirpath, name)
            try:
                with open(path, "rb") as f:
                    raw = f.read()
            except OSError:
                if is_test_name(name):
                    modules.add_file(path, b"")
                continue
            modules.add_file(path, raw)
    modules._prune_path_targets()
    return modules


# An inline test module: a test-only cfg (`#[cfg(test)]`, `#[cfg(all(test, acpmux_tests_hub))]`), any
# further outer attributes (including multi-line `#[allow(\n...\n)]`), then `[pub[(..)]] mod name {`.
INLINE_TEST_MOD = re.compile(
    r"^[ \t]*#\[cfg\(" + _TEST_CFG + r"\)\]\s*(?:" + _OUTER_ATTR + r"\s*)*(?:pub(?:\([^)]*\))?\s+)?"
    r"mod\s+\w+\s*\{",
    re.MULTILINE,
)
_RAW_STRING = re.compile(r'b?r(#*)"')
_CHAR = re.compile(r"b?'(?:\\(?:x[0-9a-fA-F]{2}|u\{[0-9a-fA-F]+\}|.)|[^\\'\n])'")


def _block_end(text: str, open_brace: int) -> int | None:
    """The index just past the `}` closing the `{` at OPEN_BRACE, skipping comments, strings and char literals
    (None when it never closes)."""
    depth, i, n = 0, open_brace, len(text)
    while i < n:
        c = text[i]
        if c == "/" and text.startswith("//", i):
            nl = text.find("\n", i)
            i = n if nl < 0 else nl
            continue
        if c == "/" and text.startswith("/*", i):
            nested, i = 1, i + 2
            while i < n and nested:
                if text.startswith("/*", i):
                    nested, i = nested + 1, i + 2
                elif text.startswith("*/", i):
                    nested, i = nested - 1, i + 2
                else:
                    i += 1
            continue
        if c in "rb" and (i == 0 or not (text[i - 1].isalnum() or text[i - 1] == "_")):
            raw = _RAW_STRING.match(text, i)
            if raw:
                close = text.find('"' + raw.group(1), raw.end())
                if close < 0:
                    return None
                i = close + 1 + len(raw.group(1))
                continue
        if c == '"':
            i += 1
            while i < n and text[i] != '"':
                i += 2 if text[i] == "\\" else 1
            i += 1
            continue
        if c == "'" or (c == "b" and text.startswith("b'", i)):
            char = _CHAR.match(text, i)
            if char:
                i = char.end()
                continue
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                return i + 1
        i += 1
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
