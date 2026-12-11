#!/usr/bin/env python3
"""Guard: Packages/macOS/CmuxNext/app-ffi-pin.json never falls behind a merged FFI op the app calls.

Swift compiles cleanly against string-dispatched FFI channels (cmux_layout_reducer_json,
cmux_home_call, cmux_design_call, cmux_settings_call, cmux_updater_call, cmux_rd_screen_json, etc.)
even when the pinned CCmuxAppFFI xcframework predates a newly added op or a merged Rust fix to an
existing op. At runtime the app links the stale library and either gets ERR_UNKNOWN_OP / nil or
runs the pre-fix implementation (2026-12-01..02: #71784 added cloud_launch_fallback_op and #72273
fixed fallback_op for "unknown op cloud.machine.place", while Nightly shipped an older pin).

Two checks, sharing the same crate closure and canonical pin reader as check-app-ffi-pin.sh:
  1. Missing-in-pin (default, always on): fails if any non-test Swift file under
     Packages/macOS/CmuxNext/Sources calls a string-dispatched FFI op that exists at HEAD (or --rev)
     but is absent from the pinned CCmuxAppFFI source commit. Catches Swift PRs calling a newly
     merged Rust op before the app-ffi-repin lands (zero grace, even when --base sees base drift).
  2. Modified-since-pin (--check-modified): also fails if any FFI op the app calls has its own
     match arm or the module that arm calls changed between the pinned commit and HEAD (excluding
     NOT_BUILT tests/benches/examples). A change in some other module of a crate the dispatcher
     file merely mentions does not count: nightly-next runs 47244232364 and 47252613940
     (2026-12-03) failed every macOS Nightly that way, marking every Swift-called op stale after
     an uncalled cmux-cloud-start-core moves/ edit. Used by Nightly (app-build-release.sh) so
     Nightly never builds or publishes a DMG linking a stale FFI behind a merged op fix.

   3. Pane protocol: the pinned library must admit every contract method and parameter. In
      --check-modified mode, also require equal behavioral policy data, including gesture,
      scope and reply rules. The policy is embedded with include_str!, so neither changed C
      symbols nor a changed dispatcher arm is necessary for a protocol regression.

Usage:
    python3 -I scripts/cmux-next/check_app_ffi_ops.py [--repo DIR] [--rev REF] [--check-modified] [--report]
    python3 -I scripts/cmux-next/check_app_ffi_ops.py --inputs
"""
from __future__ import annotations

import argparse
import importlib.util
import json
import os
import re
import subprocess
import sys
from pathlib import Path

SCRIPT = "scripts/cmux-next/check_app_ffi_ops.py"
PIN_FILE = "Packages/macOS/CmuxNext/app-ffi-pin.json"
SWIFT_ROOT = "Packages/macOS/CmuxNext/Sources"
APP_FFI_CRATE = "cmux-tui/crates/cmux-app-ffi"
WORKSPACE_CARGO = "cmux-tui/Cargo.toml"
PANE_POLICY = "cmux-tui/crates/cmux-agent-pane-policy/policy.json"
PANE_CONTRACT = "schemas/agent-pane/methods.json"

INPUTS = (
    PIN_FILE,
    SWIFT_ROOT,
    PANE_CONTRACT,
    "cmux-tui/Cargo.toml",
    "cmux-tui/crates",
    "scripts/ci/app_ffi_pin.py",
    SCRIPT,
)

# Match-arm string op literals:
#   b"cloud_launch_fallback_op" => ...  or  b"cloud_launch_fallback_op" | ...
#   "inbox.sections" => ...             or  "staged_prewarm.scan" | ...
BYTE_OP_RE = re.compile(r'\bb"([a-z][a-z0-9_.-]{2,})"')
DOTTED_OP_ARM_RE = re.compile(r'"([a-z][a-z0-9_]*\.[a-z][a-z0-9_.-]+)"\s*(?:=>|\|)')
DOTTED_OP_FILE_MARKERS = (
    "OpError",
    "fn call(",
    "fn dispatch(",
    "fn respond(",
    "fn handle(",
    'extern "C" fn',
    "operation:",
    "op: &str",
)
DOTTED_OP_PATH_MARKERS = ("/ops/", "/ops.rs", "/app_ops.rs", "/ffi.rs", "/updater/", "/compose/")
# Rust `use cmux_foo_bar` or `cmux_foo_bar::` references to workspace crates.
RUST_COMMENT_RE = re.compile(r'/\*.*?\*/|//[^\n]*', re.S)
# `use crate::mod::{a, b as c};` and `use crate::mod::Item as Alias;`
USE_GROUP_RE = re.compile(r'\buse\s+((?:[A-Za-z_][A-Za-z0-9_]*::)+)\{([^{}]*)\}')
USE_SIMPLE_RE = re.compile(
    r'\buse\s+([A-Za-z_][A-Za-z0-9_]*(?:::[A-Za-z_][A-Za-z0-9_]*)+)\s*(?:as\s+([A-Za-z_][A-Za-z0-9_]*))?\s*;'
)
USE_ITEM_RE = re.compile(r'([A-Za-z_][A-Za-z0-9_]*)(?:\s+as\s+([A-Za-z_][A-Za-z0-9_]*))?')
ABS_CALL_RE = re.compile(
    r'\b(cmux_[a-z0-9_]+|acpmux|crate)((?:::[A-Za-z_][A-Za-z0-9_]*)+)'
)
ALIAS_CALL_RE = re.compile(
    r'\b([A-Za-z_][A-Za-z0-9_]*)((?:::[A-Za-z_][A-Za-z0-9_]*)+)'
)
HUNK_RE = re.compile(r'^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@')
CFG_TEST_MOD_RE = re.compile(r'#\[cfg\(test\)\]\s*(?:pub\s+)?mod\s+\w+\s*\{')

# Swift tokenizer matching ffi_caller_ratchet.py: strings kept, comments dropped.
SWIFT_TOKEN_RE = re.compile(r'"((?:[^"\\\n]|\\.)*)"|/\*.*?\*/|//[^\n]*', re.S)
SWIFT_PREFIX_CONCAT_RE = re.compile(r'"([a-z][a-z0-9_]*(?:_|\.))"\s*\+')

# Cargo path dependency parsing (matches check-app-ffi-pin.sh:ffi_crates).
WS_PATH_DEP_RE = re.compile(
    r'^\s*([A-Za-z0-9_-]+)\s*=\s*\{[^}]*path\s*=\s*"([^"]+)"',
    re.M,
)
LOCAL_PATH_DEP_RE = re.compile(r'path\s*=\s*"([^"]+)"')
USE_WS_DEP_RE = re.compile(
    r'^\s*([A-Za-z0-9_-]+)\s*(?:\.workspace\s*=\s*true|=\s*\{[^}]*workspace\s*=\s*true)',
    re.M,
)
CRATE_NAME_RE = re.compile(r'^\s*name\s*=\s*"([A-Za-z0-9_-]+)"', re.M)


def load_pin_reader(code_root: Path):
    """Load scripts/ci/app_ffi_pin.py by path (works under python3 -I)."""
    pin_reader_path = code_root / "scripts/ci/app_ffi_pin.py"
    spec = importlib.util.spec_from_file_location("app_ffi_pin_isolated", pin_reader_path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load {pin_reader_path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def git_run(repo: Path, args: list[str], *, check: bool = True) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        text=True,
        capture_output=True,
        check=check,
    )


class Tree:
    """Fast file reader for either the working tree (rev=None) or a git commit (rev=<sha>)."""

    def __init__(self, repo: Path, rev: str | None):
        self.repo = repo
        self.rev = rev
        self._blobs: dict[str, str] | None = None
        self._cache: dict[str, str | None] = {}
        self._batch: subprocess.Popen[bytes] | None = None

    def close(self) -> None:
        if self._batch is not None:
            try:
                if self._batch.stdin:
                    self._batch.stdin.close()
                self._batch.wait(timeout=5)
            except Exception:
                self._batch.kill()
            self._batch = None

    def _ensure_index(self) -> dict[str, str]:
        if self._blobs is not None:
            return self._blobs
        assert self.rev is not None
        out = subprocess.run(
            ["git", "-C", str(self.repo), "ls-tree", "-r", "-z", self.rev,
             "--", "cmux-tui/Cargo.toml", "cmux-tui/crates", SWIFT_ROOT, PIN_FILE, PANE_CONTRACT],
            capture_output=True,
            check=True,
        ).stdout
        blobs: dict[str, str] = {}
        for entry in out.split(b"\0"):
            if not entry:
                continue
            meta, path_b = entry.split(b"\t", 1)
            parts = meta.split(b" ")
            if len(parts) >= 3 and parts[1] == b"blob":
                blobs[path_b.decode("utf-8", errors="surrogateescape")] = parts[2].decode("ascii")
        self._blobs = blobs
        return blobs

    def list_prefix(self, prefix: str, suffix: str = "") -> list[str]:
        norm = prefix.rstrip("/") + "/"
        if self.rev is None:
            base = self.repo / prefix
            if not base.exists():
                return []
            found = []
            for root, dirs, files in os.walk(base):
                dirs[:] = sorted(d for d in dirs if d not in (".git", "target", ".build"))
                for name in sorted(files):
                    if suffix and not name.endswith(suffix):
                        continue
                    rel = Path(root, name).relative_to(self.repo).as_posix()
                    found.append(rel)
            return sorted(found)
        blobs = self._ensure_index()
        return sorted(
            p for p in blobs
            if p.startswith(norm) and (not suffix or p.endswith(suffix))
        )

    def read(self, rel_path: str) -> str | None:
        if rel_path in self._cache:
            return self._cache[rel_path]
        if self.rev is None:
            p = self.repo / rel_path
            text = p.read_text(encoding="utf-8", errors="replace") if p.is_file() else None
            self._cache[rel_path] = text
            return text
        blobs = self._ensure_index()
        oid = blobs.get(rel_path)
        if oid is None:
            self._cache[rel_path] = None
            return None
        if self._batch is None:
            self._batch = subprocess.Popen(
                ["git", "-C", str(self.repo), "cat-file", "--batch"],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
            )
        assert self._batch.stdin is not None and self._batch.stdout is not None
        self._batch.stdin.write(f"{oid}\n".encode("ascii"))
        self._batch.stdin.flush()
        header = self._batch.stdout.readline().decode("ascii").strip()
        parts = header.split()
        if len(parts) < 3 or parts[1] == "missing":
            self._cache[rel_path] = None
            return None
        size = int(parts[2])
        data = self._batch.stdout.read(size)
        self._batch.stdout.read(1)  # trailing newline
        text = data.decode("utf-8", errors="replace")
        self._cache[rel_path] = text
        return text


def derive_ffi_crate_graph(tree: Tree) -> tuple[dict[str, set[str]], dict[str, str]]:
    """Return (crate_dir -> direct path-dep crate_dirs, rust_ident -> crate_dir) for cmux-app-ffi closure."""
    ws_toml = tree.read(WORKSPACE_CARGO) or ""
    ws_paths: dict[str, str] = {}
    for m in WS_PATH_DEP_RE.finditer(ws_toml):
        dep_name, dep_path = m.group(1), m.group(2).rstrip("/")
        ws_paths[dep_name] = os.path.normpath(f"cmux-tui/{dep_path}")

    graph: dict[str, set[str]] = {}
    ident_to_dir: dict[str, str] = {}
    queue = [APP_FFI_CRATE]
    seen: set[str] = set()

    while queue:
        crate_dir = queue.pop(0)
        if crate_dir in seen:
            continue
        cargo = tree.read(f"{crate_dir}/Cargo.toml")
        if cargo is None:
            continue
        seen.add(crate_dir)
        deps: set[str] = set()

        name_m = CRATE_NAME_RE.search(cargo)
        if name_m:
            ident_to_dir[name_m.group(1).replace("-", "_")] = crate_dir
        ident_to_dir[Path(crate_dir).name.replace("-", "_")] = crate_dir

        for m in LOCAL_PATH_DEP_RE.finditer(cargo):
            rel = m.group(1)
            resolved = os.path.normpath(os.path.join(crate_dir, rel))
            if resolved != crate_dir and tree.read(f"{resolved}/Cargo.toml") is not None:
                deps.add(resolved)
                if resolved not in seen:
                    queue.append(resolved)

        for m in USE_WS_DEP_RE.finditer(cargo):
            ws_name = m.group(1)
            resolved = ws_paths.get(ws_name)
            if resolved and resolved != crate_dir and tree.read(f"{resolved}/Cargo.toml") is not None:
                deps.add(resolved)
                if resolved not in seen:
                    queue.append(resolved)

        graph[crate_dir] = deps

    return graph, ident_to_dir


def is_built_rust_file(rel_path: str, crate_dir: str, not_built_dirs: tuple[str, ...]) -> bool:
    if not rel_path.endswith(".rs"):
        return False
    inner = rel_path[len(crate_dir) + 1:]
    parts = inner.split("/")
    if any(p in not_built_dirs for p in parts[:-1]):
        return False
    name = parts[-1]
    if name == "tests.rs" or name.endswith("_tests.rs") or name.endswith("_test.rs"):
        return False
    return True


def _keep_newlines(text: str) -> str:
    return "".join("\n" if ch == "\n" else " " for ch in text)


def mask_rust_comments(text: str) -> str:
    return RUST_COMMENT_RE.sub(lambda m: _keep_newlines(m.group(0)), text)


def prepare_rust(text: str) -> str:
    # Drop a trailing #[cfg(test)] module, then blank comments without moving line numbers.
    m = CFG_TEST_MOD_RE.search(text)
    if m:
        text = text[:m.start()]
    return mask_rust_comments(text)


def _skip_string(code: str, i: int) -> int:
    if i >= len(code) or code[i] != '"':
        return i
    i += 1
    while i < len(code):
        if code[i] == "\\":
            i += 2
            continue
        if code[i] == '"':
            return i
        i += 1
    return i


def arm_end_offset(code: str, op_start: int, limit: int) -> int:
    """End of the match arm that starts at op_start, capped at limit (the next op)."""
    arrow = code.find("=>", op_start, limit)
    if arrow < 0:
        return limit
    i = arrow + 2
    while i < limit and code[i] in " \t\n\r":
        i += 1
    if i < limit and code[i] == "{":
        depth = 0
        while i < len(code):
            c = code[i]
            if c == '"':
                i = _skip_string(code, i)
            elif c == "{":
                depth += 1
            elif c == "}":
                depth -= 1
                if depth == 0:
                    return min(i + 1, limit)
            i += 1
        return limit
    depth = 0
    while i < limit:
        c = code[i]
        if c == '"':
            i = _skip_string(code, i)
        elif c in "([{":
            depth += 1
        elif c in ")]}":
            depth = max(0, depth - 1)
        elif c == "," and depth == 0:
            return i + 1
        i += 1
    return limit


def _resolve_path(
    parts: list[str],
    crate_dir: str,
    ident_to_dir: dict[str, str],
) -> tuple[str, list[str]] | None:
    if not parts:
        return None
    head = parts[0]
    if head in ("super", "self"):
        return None
    if head == "crate":
        return crate_dir, parts[1:]
    target = ident_to_dir.get(head)
    if target is None:
        return None
    return target, parts[1:]


def _module_files(crate_dir: str, segments: list[str], *, drop_last: bool) -> set[str]:
    """Files that implement `segments`. A call drops its last ident (the function); a `use` does not.

    `src/create_flow.rs` is the module, and `file_covers` then includes `src/create_flow/**`.
    Dropping one ident never adds a grandparent, so `moves::cli::invocation` is `src/moves/cli.rs`
    and not `src/moves.rs` (which would cover an uncalled `src/moves/target_ask.rs`).
    """
    variants = [segments]
    if drop_last and segments:
        variants.append(segments[:-1])
    files: set[str] = set()
    for segs in variants:
        if not segs:
            files.add(f"{crate_dir}/src/lib.rs")
            continue
        rel = "/".join(segs)
        files.add(f"{crate_dir}/src/{rel}.rs")
        files.add(f"{crate_dir}/src/{rel}/mod.rs")
    return files


def _parse_uses(
    code: str,
    crate_dir: str,
    ident_to_dir: dict[str, str],
) -> list[tuple[int, str, str, list[str]]]:
    """(offset, alias, crate_dir, module_segments) for FFI uses in `code`."""
    found: list[tuple[int, str, str, list[str]]] = []
    for m in USE_GROUP_RE.finditer(code):
        resolved = _resolve_path([p for p in m.group(1).split("::") if p], crate_dir, ident_to_dir)
        if resolved is None:
            continue
        target, parent = resolved
        for item in m.group(2).split(","):
            im = USE_ITEM_RE.search(item)
            if im is None or im.group(1) == "super":
                continue
            # `use path::workspaces::{self, ...}` binds the name `workspaces` to that module.
            if im.group(1) == "self":
                if not parent:
                    continue
                alias = im.group(2) or parent[-1]
                mods = parent
            else:
                alias = im.group(2) or im.group(1)
                mods = parent + [im.group(1)]
            found.append((m.start(), alias, target, mods))
    for m in USE_SIMPLE_RE.finditer(code):
        parts = m.group(1).split("::")
        resolved = _resolve_path(parts, crate_dir, ident_to_dir)
        if resolved is None:
            continue
        target, mods = resolved
        found.append((m.start(), m.group(2) or parts[-1], target, mods))
    return found


def _blank_uses(code: str) -> str:
    def repl(m: re.Match[str]) -> str:
        return _keep_newlines(m.group(0))

    return USE_SIMPLE_RE.sub(repl, USE_GROUP_RE.sub(repl, code))


def _calls_in_span(
    span: str,
    crate_dir: str,
    ident_to_dir: dict[str, str],
    aliases: dict[str, tuple[str, list[str]]],
) -> set[str]:
    files: set[str] = set()
    blank = _blank_uses(span)
    for m in ABS_CALL_RE.finditer(blank):
        parts = [m.group(1), *[p for p in m.group(2).split("::") if p]]
        resolved = _resolve_path(parts, crate_dir, ident_to_dir)
        if resolved is None:
            continue
        target, mods = resolved
        if mods:
            files.update(_module_files(target, mods, drop_last=True))
    for m in ALIAS_CALL_RE.finditer(blank):
        name = m.group(1)
        if name.startswith(("cmux_", "acpmux")) or name in ("crate", "super", "self"):
            continue
        alias = aliases.get(name)
        if alias is None:
            continue
        target, mods = alias
        extra = [p for p in m.group(2).split("::") if p]
        files.update(_module_files(target, mods + extra, drop_last=True))
    return files


def file_covers(changed: str, impl: str) -> bool:
    """True when `changed` is `impl` or a child of that module.

    `src/create_flow.rs` covers `src/create_flow/**`. `src/lib.rs` and `src/moves/cli.rs` do not
    cover sibling modules (`src/moves/target_ask.rs`).
    """
    if changed == impl:
        return True
    if impl.endswith("/lib.rs") or not impl.endswith(".rs"):
        return False
    if impl.endswith("/mod.rs"):
        directory = impl[: -len("mod.rs")]
    else:
        directory = impl[:-3] + "/"
    return changed.startswith(directory)


def extract_rust_ops(
    tree: Tree,
    graph: dict[str, set[str]],
    ident_to_dir: dict[str, str],
    not_built_dirs: tuple[str, ...],
) -> dict[str, tuple[set[str], set[str], list[tuple[str, int, int]]]]:
    """Return {op: (dispatcher_files, impl_files, arm_spans)} across FFI input crates.

    impl_files are the modules the op's own match arm calls, not every crate the dispatcher
    file mentions. arm_spans are (file, start_line, end_line) of those arms in the original file.
    """
    ops: dict[str, tuple[set[str], set[str], list[tuple[str, int, int]]]] = {}
    for crate_dir in sorted(graph):
        for rel_path in tree.list_prefix(crate_dir, ".rs"):
            if not is_built_rust_file(rel_path, crate_dir, not_built_dirs):
                continue
            raw = tree.read(rel_path)
            if not raw:
                continue
            code = prepare_rust(raw)
            matches: list[tuple[str, int]] = []
            if "operation" in code or "handles(" in code or "respond(" in code or 'b"' in code:
                for m in BYTE_OP_RE.finditer(code):
                    op = m.group(1)
                    tail = code[m.end():m.end() + 12].lstrip()
                    if "_" in op or "." in op or tail.startswith("=>") or tail.startswith("|"):
                        matches.append((op, m.start()))
            if any(marker in rel_path for marker in DOTTED_OP_PATH_MARKERS) or any(
                marker in code for marker in DOTTED_OP_FILE_MARKERS
            ):
                for m in DOTTED_OP_ARM_RE.finditer(code):
                    matches.append((m.group(1), m.start()))
            if not matches:
                continue
            matches.sort(key=lambda item: item[1])
            ranges: list[tuple[int, int]] = []
            located: list[tuple[str, int, int, int, int]] = []
            for i, (op, start) in enumerate(matches):
                nxt = matches[i + 1][1] if i + 1 < len(matches) else len(code)
                end = min(arm_end_offset(code, start, nxt), nxt)
                ranges.append((start, end))
                start_line = code.count("\n", 0, start) + 1
                end_line = code.count("\n", 0, max(start, end - 1)) + 1
                located.append((op, start, end, start_line, end_line))
            uses = _parse_uses(code, crate_dir, ident_to_dir)
            for op, start, end, start_line, end_line in located:
                span = code[start:end]
                in_scope: dict[str, tuple[str, list[str]]] = {}
                for offset, alias, target, mods in uses:
                    file_level = not any(a <= offset < b for a, b in ranges)
                    if file_level or start <= offset < end:
                        in_scope[alias] = (target, mods)
                impls = _calls_in_span(span, crate_dir, ident_to_dir, in_scope)
                for offset, _alias, target, mods in uses:
                    if start <= offset < end:
                        impls.update(_module_files(target, mods, drop_last=False))
                files_s, impl_s, arm_s = ops.setdefault(op, (set(), set(), []))
                files_s.add(rel_path)
                impl_s.update(impls)
                arm_s.append((rel_path, start_line, end_line))
    return ops


def extract_swift_called_ops(tree: Tree, known_ops: set[str]) -> dict[str, list[tuple[str, int]]]:
    """Return {op_name: [(swift_path, line_no), ...]} for non-test Swift callers under SWIFT_ROOT."""
    called: dict[str, list[tuple[str, int]]] = {}
    target_prefixes: dict[str, set[str]] = {}
    swift_files = [
        p for p in tree.list_prefix(SWIFT_ROOT, ".swift")
        if "/Tests/" not in p and not p.endswith("Tests.swift")
    ]
    file_texts: list[tuple[str, str, str]] = []
    for rel_path in swift_files:
        text = tree.read(rel_path)
        if not text:
            continue
        parts = rel_path.split("/")
        target = parts[4] if len(parts) > 4 else ""
        file_texts.append((rel_path, target, text))
        for m in SWIFT_PREFIX_CONCAT_RE.finditer(text):
            target_prefixes.setdefault(target, set()).add(m.group(1))

    for rel_path, target, text in file_texts:
        prefixes = target_prefixes.get(target, ())
        for m in SWIFT_TOKEN_RE.finditer(text):
            lit = m.group(1)
            if lit is None:
                continue
            line_no = text.count("\n", 0, m.start()) + 1
            if lit in known_ops:
                called.setdefault(lit, []).append((rel_path, line_no))
            if prefixes:
                for pref in prefixes:
                    full = pref + lit
                    if full in known_ops:
                        called.setdefault(full, []).append((rel_path, line_no))
    return called


def changed_built_ffi_files(
    repo: Path,
    pin_sha: str,
    rev: str | None,
    graph: dict[str, set[str]],
    not_built_dirs: tuple[str, ...],
) -> dict[str, list[str]]:
    """Return {crate_dir: [changed_rel_paths]} for built FFI files changed between pin_sha and rev/worktree."""
    crate_dirs = sorted(graph)
    if not crate_dirs:
        return {}
    if rev is None:
        args = ["diff", "--name-only", pin_sha, "--", *crate_dirs]
    else:
        args = ["diff", "--name-only", pin_sha, rev, "--", *crate_dirs]
    out = git_run(repo, args).stdout
    by_crate: dict[str, list[str]] = {}
    for line in out.splitlines():
        rel = line.strip()
        if not rel:
            continue
        owner = None
        for c in crate_dirs:
            if rel.startswith(c + "/") and (owner is None or len(c) > len(owner)):
                owner = c
        if owner is None:
            continue
        inner = rel[len(owner) + 1:]
        parts = inner.split("/")
        if any(p in not_built_dirs for p in parts[:-1]):
            continue
        name = parts[-1]
        if name == "tests.rs" or name.endswith("_tests.rs") or name.endswith("_test.rs"):
            continue
        by_crate.setdefault(owner, []).append(rel)
    return by_crate


def dispatcher_hunks(
    repo: Path,
    pin_sha: str,
    rev: str | None,
    paths: list[str],
) -> dict[str, list[tuple[int, int]]]:
    """Changed line ranges (1-based, inclusive) in dispatcher files between pin_sha and rev."""
    if not paths:
        return {}
    args = ["diff", "-U0", "--no-color", "--no-ext-diff", pin_sha]
    if rev is not None:
        args.append(rev)
    args.extend(["--", *paths])
    out = git_run(repo, args).stdout
    ranges: dict[str, list[tuple[int, int]]] = {}
    current: str | None = None
    for line in out.splitlines():
        if line.startswith("diff --git "):
            current = line.split(" b/", 1)[-1]
            continue
        m = HUNK_RE.match(line)
        if m is None or current is None:
            continue
        start = int(m.group(1))
        count = int(m.group(2) if m.group(2) is not None else "1")
        if count <= 0:
            ranges.setdefault(current, []).append((start, start))
        else:
            ranges.setdefault(current, []).append((start, start + count - 1))
    return ranges


def _ranges_overlap(a_start: int, a_end: int, b_start: int, b_end: int) -> bool:
    return a_start <= b_end and b_start <= a_end


def ensure_commit_available(repo: Path, sha: str) -> bool:
    if git_run(repo, ["cat-file", "-e", f"{sha}^{{commit}}"], check=False).returncode == 0:
        return True
    remote = "origin"
    if git_run(repo, ["remote", "get-url", "origin"], check=False).returncode != 0:
        remote = os.environ.get("CMUX_APP_FFI_PIN_REMOTE", "https://github.com/manaflow-ai/cmux.git")
    depth = ["--depth=1"] if git_run(repo, ["rev-parse", "--is-shallow-repository"], check=False).stdout.strip() == "true" else []
    git_run(repo, ["fetch", "--no-recurse-submodules", "--quiet", *depth, remote, sha], check=False)
    return git_run(repo, ["cat-file", "-e", f"{sha}^{{commit}}"], check=False).returncode == 0


def pane_policy_findings(head: Tree, pin: Tree, *, check_modified: bool) -> list[str]:
    """Compare the UI contract with the policy compiled into the selected FFI source.

    A new UI request can compile against an existing check_frame entry point while the
    pinned binary refuses its method or strips its parameters. Release checks also
    reject drift in the rest of the behavioral policy (including tightened permissions).
    Historical revisions without the contract still get the strict policy comparison.
    """
    contract_text = head.read(PANE_CONTRACT)
    head_text = head.read(PANE_POLICY)
    pin_text = pin.read(PANE_POLICY)
    if contract_text is None and head_text is None and pin_text is None:
        return []  # predates the pane policy (also used by isolated non-pane fixtures)
    label = f"red: pane protocol in pinned CCmuxAppFFI {str(pin.rev)[:12]}"
    if pin_text is None:
        return [f"{label}: missing {PANE_POLICY}"]
    findings: list[str] = []
    try:
        pinned = json.loads(pin_text)
        if contract_text is not None:
            contract = json.loads(contract_text)["methods"]
            allowed = set(pinned["requests"]) | set(pinned["notifications"]) | {pinned["initialize"]}
            known = pinned["known_params"]
            for method, entry in sorted(contract.items()):
                if method not in allowed:
                    findings.append(f"{label}: missing-in-pin pane method '{method}'")
                    continue
                for kind in ("params", "acpmux"):
                    missing = set(entry.get(kind, [])) - set(known.get(method, {}).get(kind, []))
                    for key in sorted(missing):
                        name = f"_meta.acpmux.{key}" if kind == "acpmux" else key
                        findings.append(f"{label}: missing-in-pin pane parameter '{method} {name}'")
        if check_modified:
            if head_text is None:
                return findings + [f"{label}: current {PANE_POLICY} is missing"]
            current = json.loads(head_text)
            # Documentation is never a runtime policy input. Everything else is conservative:
            # a grant, revocation, gesture, scope or reply change must reach the binary together.
            for key in sorted((set(current) | set(pinned)) - {"description", "notes"}):
                if current.get(key) != pinned.get(key):
                    findings.append(f"{label}: stale-in-pin pane policy field '{key}'")
    except (ValueError, TypeError, KeyError, AttributeError) as exc:
        findings.append(f"{label}: invalid pane policy or contract ({type(exc).__name__})")
    return findings


def check_repo(
    repo: Path,
    code_root: Path,
    *,
    rev: str | None = None,
    check_modified: bool = False,
) -> tuple[int, list[str], dict[str, object]]:
    pin_mod = load_pin_reader(code_root)
    not_built_dirs = tuple(getattr(pin_mod, "NOT_BUILT", ("tests", "benches", "examples")))

    head_tree = Tree(repo, rev)
    pin_tree: Tree | None = None
    try:
        pin_text = head_tree.read(PIN_FILE)
        if pin_text is None:
            return 1, [f"app-ffi-op-pin: missing {PIN_FILE}"], {}
        try:
            pin_sha, _checksum = pin_mod.read(pin_text)
        except Exception as exc:
            return 1, [f"app-ffi-op-pin: invalid {PIN_FILE}: {exc}"], {}

        if not ensure_commit_available(repo, pin_sha):
            return 1, [f"app-ffi-op-pin: pinned source commit {pin_sha} is not available in git"], {}

        head_graph, head_idents = derive_ffi_crate_graph(head_tree)
        head_ops = extract_rust_ops(head_tree, head_graph, head_idents, not_built_dirs)
        swift_called = extract_swift_called_ops(head_tree, set(head_ops))

        pin_tree = Tree(repo, pin_sha)
        pin_graph, pin_idents = derive_ffi_crate_graph(pin_tree)
        pin_ops = extract_rust_ops(pin_tree, pin_graph, pin_idents, not_built_dirs)

        findings = pane_policy_findings(head_tree, pin_tree, check_modified=check_modified)
        missing_in_pin = sorted(op for op in swift_called if op not in pin_ops)
        for op in missing_in_pin:
            swift_loc = swift_called[op][0]
            rust_file = sorted(head_ops[op][0])[0]
            findings.append(
                f"red: {swift_loc[0]}: missing-in-pin op '{op}' (line {swift_loc[1]}; "
                f"exists at {rev or 'HEAD'} in {rust_file}, missing from pinned CCmuxAppFFI {pin_sha[:12]})"
            )

        stale_modified: list[str] = []
        if check_modified:
            changed_by_crate = changed_built_ffi_files(repo, pin_sha, rev, head_graph, not_built_dirs)
            changed_files = [path for paths in changed_by_crate.values() for path in paths]
            if changed_files:
                changed_set = set(changed_files)
                dispatchers = sorted(
                    {path for facts in head_ops.values() for path in facts[0]} & changed_set
                )
                hunks = dispatcher_hunks(repo, pin_sha, rev, dispatchers)
                for op in sorted(swift_called):
                    if op in missing_in_pin:
                        continue
                    _files, impl_files, arm_spans = head_ops[op]
                    hits: list[str] = []
                    for changed in sorted(changed_set):
                        if any(file_covers(changed, impl) for impl in impl_files):
                            hits.append(changed)
                    for path, start_line, end_line in arm_spans:
                        if any(
                            _ranges_overlap(start_line, end_line, h_start, h_end)
                            for h_start, h_end in hunks.get(path, [])
                        ):
                            hits.append(path)
                    if not hits:
                        continue
                    stale_modified.append(op)
                    swift_loc = swift_called[op][0]
                    sample_files = list(dict.fromkeys(hits))[:3]
                    findings.append(
                        f"red: {swift_loc[0]}: stale-in-pin op '{op}' (line {swift_loc[1]}; "
                        f"merged Rust changes since pinned CCmuxAppFFI {pin_sha[:12]} in {', '.join(sample_files)})"
                    )

        meta = {
            "pin_sha": pin_sha,
            "head_ops": len(head_ops),
            "pin_ops": len(pin_ops),
            "swift_called": len(swift_called),
            "missing_in_pin": len(missing_in_pin),
            "stale_modified": len(stale_modified),
        }
        return (1 if findings else 0), findings, meta
    finally:
        head_tree.close()
        if pin_tree is not None:
            pin_tree.close()


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", default="", help="Repository root (default: two levels up from this script)")
    parser.add_argument("--rev", default=None, help="Git revision to check instead of the working tree")
    parser.add_argument("--check-modified", action="store_true",
                        help="Also fail when a called op's own module or match arm changed since the pinned commit")
    parser.add_argument("--report", action="store_true", help="Print counts summary")
    parser.add_argument("--max-findings", type=int, default=25, help="Max findings to print (0 = all)")
    parser.add_argument("--inputs", action="store_true", help="Print paths this check reads")
    args = parser.parse_args(argv)

    if args.inputs:
        for path in INPUTS:
            print(path)
        return 0

    code_root = Path(__file__).resolve().parents[2]
    repo = Path(args.repo).resolve() if args.repo else code_root
    rc, findings, meta = check_repo(repo, code_root, rev=args.rev, check_modified=args.check_modified)
    if args.report and meta:
        print(
            f"app-ffi-op-pin: pin={str(meta['pin_sha'])[:12]} head_ops={meta['head_ops']} "
            f"pin_ops={meta['pin_ops']} swift_called={meta['swift_called']} "
            f"missing_in_pin={meta['missing_in_pin']} stale_modified={meta['stale_modified']}"
        )
    limit = args.max_findings if args.max_findings > 0 else len(findings)
    stream = sys.stderr if rc else sys.stdout
    for line in findings[:limit]:
        print(line, file=stream)
    if len(findings) > limit:
        print(f"app-ffi-op-pin: ... and {len(findings) - limit} more", file=stream)
    if rc != 0 and findings:
        print(
            "app-ffi-op-pin: wait for app-ffi-release.yml / app-ffi-repin to pin a release "
            "carrying these ops and pane policy before merging callers or shipping Nightly (docs/ci/app-ffi-release.md).",
            file=sys.stderr,
        )
    if rc == 0 and not args.report:
        print(
            f"app-ffi-op-pin: ok: all {meta['swift_called']} Swift-called FFI ops are present in "
            f"pinned CCmuxAppFFI {str(meta['pin_sha'])[:12]}"
            + (" (and up to date)" if args.check_modified else "")
        )
    return rc


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
