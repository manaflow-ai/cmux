#!/usr/bin/env python3
"""Generate the Swift wire types of the app's in-process FFI ops from the Rust rule crates, or check that they generate.

    python3 cmux-tui/bindings/codegen/swift_ffi/generate.py --out DIR [--bindings window_rules.json]
    python3 cmux-tui/bindings/codegen/swift_ffi/generate.py --check

Rust is the single source: the generator reads the serde types in the crate's source (rust_types.py) and renders
the ones a bindings file names (emit.py). Every `*.json` beside this file is one bindings file: the crate's
`rust_src`, the Swift target's `sources_root`, the `output` file name, and its `types`.

The files are build output, never committed (scripts/ci/generated_files_guard.py). A SwiftPM build tool plugin
(Packages/macOS/CmuxNext/Plugins/WindowRulesWireTypesPlugin) runs `--out <its work folder> --bindings FILE`
before every build of its target. `--out` refuses a folder SwiftPM would compile a second time.

--check  renders every bindings file (so a Rust change the emitter cannot express fails here, not in the build)
         and refuses a generated type that a hand-written file under sources_root still declares in the same
         namespace. Agents run it before a push; codegen/generate.py runs it with the SDKs.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sys
import tempfile
from pathlib import Path, PurePosixPath
from typing import Any

if __package__ in {None, ""}:
    sys.path.insert(0, str(Path(__file__).resolve().parents[2]))

from codegen.swift_ffi.codable import CodableEmitter  # noqa: E402
from codegen.swift_ffi.emit import HEADER_MARK, BindingError, Emitter, MethodEmitter, MethodSource  # noqa: E402
from codegen.swift_ffi.rust_types import (  # noqa: E402
    RustReadError, read_crate, read_file, read_function, read_ops, stripped_crate_files,
)

REPO_ROOT = Path(__file__).resolve().parents[4]
HERE = Path(__file__).resolve().parent
SUFFIX = ".generated.swift"
_DECLARATION = re.compile(
    r"^(\s*)(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|package|internal|fileprivate|private|nonisolated|final|indirect)\s+)*"
    r"(?:struct|enum|class|actor|protocol|typealias)\s+(\w+)",
    re.M,
)
_EXTENSION = re.compile(r"^(\s*)(?:(?:public|nonisolated)\s+)*extension\s+([\w.]+)", re.M)


def bindings_files() -> list[Path]:
    return sorted(HERE.glob("*.json"))


def load_bindings(path: Path) -> dict[str, Any]:
    try:
        value = json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise BindingError(f"cannot read {path}: {error}") from error
    for key in ("rust_src", "sources_root", "output", "types"):
        if key not in value:
            raise BindingError(f"{path}: needs {key!r}")
    if not str(value["output"]).endswith(SUFFIX) or "/" in str(value["output"]):
        raise BindingError(f"{path}: output must be a file name ending in {SUFFIX}")
    return value


def repo_path(repo_root: Path, raw: str) -> Path:
    relative = PurePosixPath(raw)
    if relative.is_absolute() or ".." in relative.parts:
        raise BindingError(f"{raw!r} must stay inside the repository")
    return repo_root.joinpath(*relative.parts)


def render(bindings: dict[str, Any], repo_root: Path) -> str:
    src = repo_path(repo_root, bindings["rust_src"])
    items = read_crate(src)
    emitter = Emitter(items, bindings)
    methods = MethodEmitter(emitter, bindings.get("methods", {}), method_sources(bindings, repo_root, src, items))
    rendered = emitter.render(list(bindings["types"]), methods.render())
    codable = CodableEmitter(items, bindings, emitter.swift_type).render()
    return rendered + "".join(f"\n{body}\n" for body in codable)


def _module_files(path: Path) -> list[Path]:
    """The files a dispatch file's arms can read: its own, its `#[path]` submodules' (`<stem>/*.rs`)
    and, for a submodule, its parent's and siblings' (a request struct split out of a long dispatch file)."""
    parent = path.parent.with_suffix(".rs")
    root = parent if parent.is_file() else path
    return [file for file in [root, *sorted((root.parent / root.stem).glob("*.rs"))] if file.is_file()]


def _module_items(path: Path) -> dict:
    """The structs and enums a dispatch file's arms can read: its own, its `#[path]` submodules' (`<stem>/*.rs`)
    and, for a submodule, its parent's and siblings' (a request struct split out of a long dispatch file)."""
    items: dict = {}
    for file in _module_files(path):
        for item in read_file(file, file.parent):
            items.setdefault(item.name, item)
    return items


def method_sources(bindings: dict[str, Any], repo_root: Path, src: Path, items: dict) -> dict[str, MethodSource]:
    """Each bound method's op as the FFI's dispatch (`ffi_src` globs) matches it, and what Rust says it reads."""
    methods = bindings.get("methods", {})
    if not methods:
        return {}
    paths = sorted({path for pattern in bindings.get("ffi_src", []) for path in repo_root.glob(pattern)})
    ops = read_ops(paths)
    local = {path: _module_items(path) for path in paths}
    by_name: dict[str, list] = {}
    for item in items.values():
        by_name.setdefault(item.name, []).append(item)
    stripped_files: list[tuple[str, str]] | None = None
    sources: dict[str, MethodSource] = {}
    for name, spec in methods.items():
        op = ops.get(spec.get("op", ""))
        if op is None:
            raise BindingError(f"method {name}: the FFI dispatch ({bindings.get('ffi_src')}) matches no op {spec.get('op')!r}")
        if op.function:
            if stripped_files is None:
                stripped_files = stripped_crate_files(src)
            function = read_function(src, *op.function, stripped_files=stripped_files)
        else:
            function = None
        request = None
        if op.request:
            bare = op.request.split("::")[-1]
            request = local[op.path].get(bare) or (by_name.get(bare, [None])[0] if len(by_name.get(bare, [])) == 1 else None)
        sources[name] = MethodSource(op, function, request)
    return sources


def check_out_folder(out: Path, repo_root: Path) -> None:
    resolved = out.resolve()
    if resolved.is_relative_to(repo_root.resolve()) and "Sources" in resolved.relative_to(repo_root.resolve()).parts:
        raise BindingError(f"--out {out} is inside a package's Sources folder; SwiftPM would compile it twice")


def write(name: str, content: str, out: Path) -> None:
    target = out / name
    if target.exists():
        with target.open(encoding="utf-8") as handle:
            if handle.readline().rstrip("\n") != HEADER_MARK:
                raise BindingError(f"{target} exists and is not generated by this emitter; refusing to replace it")
        if target.read_text(encoding="utf-8") == content:
            return
    out.mkdir(parents=True, exist_ok=True)
    target.write_text(content, encoding="utf-8")


def hand_written_declarations(root: Path) -> dict[str, str]:
    """{full Swift name: file} of the types hand-written Swift under ROOT declares, nested by braces and extensions."""
    found: dict[str, str] = {}
    for path in sorted(root.rglob("*.swift")):
        if path.name.endswith(SUFFIX):
            continue
        text = re.sub(r"//[^\n]*", "", path.read_text(encoding="utf-8"))
        events = [(m.start(), "decl", m.group(2)) for m in _DECLARATION.finditer(text)]
        events += [(m.start(), "ext", m.group(2)) for m in _EXTENSION.finditer(text)]
        events.sort()
        stack: list[tuple[int, str]] = []  # (brace depth it opened at, name)
        depth = 0
        cursor = 0
        for start, kind, name in events:
            for char in text[cursor:start]:
                if char == "{":
                    depth += 1
                elif char == "}":
                    depth -= 1
                    while stack and stack[-1][0] > depth:
                        stack.pop()
            cursor = start
            if depth != (stack[-1][0] if stack else 0):
                continue  # inside a function body
            full = ".".join([part for _, part in stack] + [name])
            if kind == "decl":
                found.setdefault(full, path.as_posix())
            if "typealias" not in text[start : text.find("\n", start + 1)]:
                stack.append((depth + 1, name))
    return found


_FUNC = re.compile(r"^\s*(?:@\w+\s+)*(?:(?:public|package|internal|fileprivate|private|nonisolated)\s+)*func\s+(\w+)", re.M)


def hand_written_functions(root: Path) -> dict[str, str]:
    """{method name: file} of the methods hand-written `extension WindowRules` blocks under ROOT declare."""
    found: dict[str, str] = {}
    for path in sorted(root.rglob("*.swift")):
        if path.name.endswith(SUFFIX):
            continue
        text = re.sub(r"//[^\n]*", "", path.read_text(encoding="utf-8"))
        for block in re.finditer(r"^(?:(?:public|nonisolated)\s+)*extension\s+WindowRules\s*\{", text, re.M):
            depth = 0
            body_start = block.end()
            for index in range(block.end() - 1, len(text)):
                if text[index] == "{":
                    depth += 1
                elif text[index] == "}":
                    depth -= 1
                    if depth == 0:
                        break
            body = text[body_start:index]
            level = 0
            cursor = 0
            for match in _FUNC.finditer(body):
                level += body.count("{", cursor, match.start()) - body.count("}", cursor, match.start())
                cursor = match.start()
                if level == 0:
                    found.setdefault(match.group(1), path.as_posix())
    return found


def _stat_line(label: str, path: Path) -> tuple[str, int] | None:
    try:
        st = os.stat(path)
    except OSError:
        return None
    return f"{label}|{st.st_ino}|{st.st_size}|{st.st_mtime_ns}|{st.st_ctime_ns}", max(st.st_mtime_ns, st.st_ctime_ns)


def _input_fingerprint(repo_root: Path, files: list[Path], out: Path) -> tuple[str, list[str], int] | None:
    lines: list[str] = [
        "v2",
        f"repo:{repo_root.resolve().as_posix()}",
        f"out:{out.resolve().as_posix()}",
    ]
    max_input_ns = 0
    expected_outputs: list[str] = []

    def track(label: str, path: Path) -> bool:
        nonlocal max_input_ns
        res = _stat_line(label, path)
        if res is None:
            return False
        line, ts = res
        if ts > max_input_ns:
            max_input_ns = ts
        lines.append(line)
        return True

    # Generator implementation files (this directory + transitive parent codegen modules).
    code_files = sorted(HERE.glob("*.py"))
    for name in ("__init__.py", "ir.py", "validate.py", "naming.py", "writer.py"):
        candidate = HERE.parent / name
        if candidate.is_file():
            code_files.append(candidate)
    for code_file in code_files:
        if not track(f"code:{code_file.as_posix()}", code_file):
            return None
    for bindings_path in files:
        if not track(f"bindings:{bindings_path.as_posix()}", bindings_path):
            return None
        bindings = load_bindings(bindings_path)
        expected_outputs.append(bindings["output"])
        rust_src = repo_path(repo_root, bindings["rust_src"])
        if not rust_src.is_dir():
            return None
        for dirpath, dirnames, filenames in os.walk(rust_src):
            dirnames.sort()
            for filename in sorted(filenames):
                if not filename.endswith(".rs"):
                    continue
                fp = Path(dirpath) / filename
                rel = fp.relative_to(rust_src).as_posix()
                if not track(f"rs:{bindings['rust_src']}/{rel}", fp):
                    return None
        ffi_paths = sorted({
            mod_file
            for pattern in bindings.get("ffi_src", [])
            for path in repo_root.glob(pattern)
            for mod_file in (path, *_module_files(path))
            if mod_file.is_file()
        })
        for fp in ffi_paths:
            try:
                rel = fp.relative_to(repo_root).as_posix()
            except ValueError:
                rel = fp.as_posix()
            if not track(f"ffi:{rel}", fp):
                return None
    digest = hashlib.sha256("\n".join(lines).encode("utf-8")).hexdigest()
    return digest, sorted(set(expected_outputs)), max_input_ns


def _output_fingerprint(out: Path, expected_outputs: list[str]) -> str | None:
    if not out.is_dir():
        return None
    entries: list[str] = []
    names: list[str] = []
    try:
        with os.scandir(out) as it:
            scanned = sorted(it, key=lambda e: e.name)
            for entry in scanned:
                st = entry.stat(follow_symlinks=True)
                names.append(entry.name)
                entries.append(f"out:{entry.name}|{st.st_ino}|{st.st_size}|{st.st_mtime_ns}|{st.st_ctime_ns}")
    except OSError:
        return None
    if not all(name in names for name in expected_outputs):
        return None
    return hashlib.sha256("\n".join(entries).encode("utf-8")).hexdigest()


def _write_stamp_atomic(stamp: Path, value: str) -> None:
    stamp.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=stamp.parent, prefix="." + stamp.name, suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(value + "\n")
        os.replace(tmp, stamp)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


def run(*, mode: str, repo_root: Path, files: list[Path], out: Path | None = None,
        stamp: Path | None = None) -> list[str]:
    if mode == "out" and stamp is not None:
        if out is None:
            raise ValueError("--out needs a folder")
        check_out_folder(out, repo_root)
        pre = _input_fingerprint(repo_root, files, out)
        if pre is not None:
            in_digest, expected_outputs, max_input_ns = pre
            out_digest = _output_fingerprint(out, expected_outputs)
            if out_digest is not None:
                combined = f"{in_digest}:{out_digest}"
                try:
                    stamp_st = os.stat(stamp)
                    if max_input_ns < stamp_st.st_mtime_ns and stamp.read_text(encoding="utf-8").strip() == combined:
                        return []
                except OSError:
                    pass
        stamp.unlink(missing_ok=True)
    else:
        pre = None

    problems: list[str] = []
    for path in files:
        bindings = load_bindings(path)
        content = render(bindings, repo_root)
        if mode == "out":
            if out is None:
                raise ValueError("--out needs a folder")
            check_out_folder(out, repo_root)
            write(bindings["output"], content, out)
            continue
        with tempfile.TemporaryDirectory(prefix="cmux-swift-ffi-") as temporary:
            write(bindings["output"], content, Path(temporary))
        declared = hand_written_declarations(repo_path(repo_root, bindings["sources_root"]))
        functions = hand_written_functions(repo_path(repo_root, bindings["sources_root"]))
        for name, spec in bindings.get("methods", {}).items():
            if name in functions:
                problems.append(f"WindowRules.{name} is generated from {spec['op']} and still declared by hand in {functions[name]}")
        for key, options in bindings["types"].items():
            if options["swift"] in declared:
                problems.append(f"{options['swift']} is generated from {key} and still declared by hand in {declared[options['swift']]}")

    if mode == "out" and stamp is not None and out is not None:
        fp = pre if pre is not None else _input_fingerprint(repo_root, files, out)
        if fp is not None:
            in_digest, expected_outputs, _ = fp
            out_digest = _output_fingerprint(out, expected_outputs)
            if out_digest is not None:
                _write_stamp_atomic(stamp, f"{in_digest}:{out_digest}")
    return problems


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--out", type=Path, metavar="DIR", help="write the generated Swift file under DIR")
    mode.add_argument("--check", action="store_true", help="check that every bindings file generates and is not hand-written")
    parser.add_argument("--bindings", type=Path, action="append", help="one bindings file (default: every *.json here)")
    parser.add_argument("--repo-root", type=Path, default=REPO_ROOT)
    parser.add_argument("--stamp", type=Path, default=None,
                        help="optional warm-build stamp file outside --out to skip unchanged prebuild runs")
    arguments = parser.parse_args(argv)
    chosen = "check" if arguments.check else "out"
    try:
        problems = run(mode=chosen, repo_root=arguments.repo_root, files=arguments.bindings or bindings_files(),
                       out=arguments.out, stamp=arguments.stamp)
    except (BindingError, RustReadError, ValueError, OSError) as error:
        print(f"Swift FFI codegen failed: {error}", file=sys.stderr)
        return 1
    if problems:
        print("Swift FFI codegen check failed:\n" + "\n".join(f"- {problem}" for problem in problems), file=sys.stderr)
        return 1
    print(f"{'checked' if chosen == 'check' else 'wrote'} swift-ffi")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
