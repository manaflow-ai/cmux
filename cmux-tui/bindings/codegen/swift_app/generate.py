#!/usr/bin/env python3
"""Generate the CmuxNextDaemon request types that swift_app/bindings.json lists, or check that they generate.

    python3 cmux-tui/bindings/codegen/swift_app/generate.py --out DIR
    python3 cmux-tui/bindings/codegen/swift_app/generate.py --check

The files are build output, never committed (scripts/ci/generated_files_guard.py). The SwiftPM build tool
plugin Packages/macOS/CmuxNext/Plugins/DaemonWireTypesPlugin runs `--out <its work folder>` before every build of
the CmuxNextDaemon target, and SwiftPM compiles what it writes there. It is the only writer: SwiftPM compiles
every .swift file under a target's folder, so a second copy there would fail with "invalid redeclaration".
`--out` therefore refuses a folder inside `sources_root` (the target's folder) or anywhere under a package's
`Sources`.

--out DIR  write every generated file directly in DIR (flat: SwiftPM compiles only the top level of a prebuild
           command's output folder, so a Layout/ subfolder would never build) and delete the files in DIR an earlier run wrote that are no
           longer generated (a file is ours when its first line is emit.HEADER_MARK).
--check    render every family in a temporary folder (so a schema or bindings change that cannot generate
           fails here, not in the build), and refuse a generated type that a hand-written file under
           sources_root still declares. Agents run it before a push; codegen/generate.py runs it with the SDKs.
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

from codegen.ir import load_ir  # noqa: E402
from codegen.swift_app.emit import HEADER_MARK, BindingError, render  # noqa: E402
from codegen.validate import ValidationError  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parents[4]
DEFAULT_SCHEMA = REPO_ROOT / "cmux-tui" / "spec" / "sdk-schema.json"
DEFAULT_BINDINGS = Path(__file__).resolve().with_name("bindings.json")
SUFFIX = ".generated.swift"
_DECLARATION = re.compile(
    r"^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|package|internal|fileprivate|private|nonisolated|final|indirect)\s+)*"
    r"(?:struct|enum|class|actor|protocol|typealias)\s+(\w+)",
    re.M,
)


def _unique_keys(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    """A JSON object whose keys are distinct: json.loads keeps only the last of two equal keys, which dropped a whole
    family's `enums` block once (#63368 added a second `enums` to Creation, and ColumnSide stopped generating)."""
    keys = [key for key, _ in pairs]
    repeated = sorted({key for key in keys if keys.count(key) > 1})
    if repeated:
        raise BindingError(f"an object repeats the key(s) {', '.join(repeated)}; merge them into one")
    return dict(pairs)


def load_bindings(path: Path) -> dict[str, Any]:
    try:
        value = json.loads(Path(path).read_text(encoding="utf-8"), object_pairs_hook=_unique_keys)
    except (OSError, json.JSONDecodeError) as error:
        raise BindingError(f"cannot read {path}: {error}") from error
    if not isinstance(value, dict):
        raise BindingError(f"{path} must be an object")
    return value


def sources_root(repo_root: Path, bindings: dict[str, Any]) -> Path:
    """The target folder whose hand-written Swift the generated types join (the redeclaration check reads it)."""
    raw = bindings.get("sources_root")
    if not isinstance(raw, str) or not raw:
        raise BindingError("bindings need sources_root, the repository-relative folder of the target")
    relative = PurePosixPath(raw)
    if relative.is_absolute() or ".." in relative.parts:
        raise BindingError(f"sources_root {raw!r} must stay inside the repository")
    return repo_root.joinpath(*relative.parts)


def _inside(path: Path, root: Path) -> bool:
    try:
        path.resolve().relative_to(root.resolve())
    except ValueError:
        return False
    return True


def check_out_folder(out: Path, repo_root: Path, bindings: dict[str, Any]) -> None:
    """Refuse an --out that SwiftPM would compile a second time (a target's folder or any package Sources)."""
    if _inside(out, sources_root(repo_root, bindings)):
        raise BindingError(f"--out {out} is inside sources_root; generated files there would be compiled twice")
    resolved = out.resolve()
    if _inside(resolved, repo_root) and "Sources" in resolved.relative_to(repo_root.resolve()).parts:
        raise BindingError(f"--out {out} is inside a package's Sources folder")


def owned_files(root: Path) -> set[str]:
    if not root.is_dir():
        return set()
    owned = set()
    for path in root.rglob("*" + SUFFIX):
        try:
            with path.open(encoding="utf-8") as handle:
                if handle.readline().rstrip("\n") == HEADER_MARK:
                    owned.add(path.relative_to(root).as_posix())
        except (OSError, UnicodeError):
            continue
    return owned


def hand_written_declarations(root: Path) -> dict[str, str]:
    """{type name: repository-relative file} of the top-level types the hand-written Swift under ROOT declares."""
    found: dict[str, str] = {}
    if not root.is_dir():
        return found
    for path in sorted(root.rglob("*.swift")):
        if path.name.endswith(SUFFIX):
            continue
        for name in _DECLARATION.findall(path.read_text(encoding="utf-8")):
            found.setdefault(name, path.as_posix())
    return found


def write(files: dict[str, str], out: Path) -> None:
    owned = owned_files(out)
    for relative, content in files.items():
        target = out / relative
        if target.exists() and relative not in owned:
            raise BindingError(f"{target} exists and is not generated by this emitter; refusing to replace it")
        if not target.exists() or target.read_text(encoding="utf-8") != content:
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(content, encoding="utf-8")
    for relative in sorted(owned - set(files)):
        stale = out / relative
        stale.unlink()
        parent = stale.parent
        while parent != out and parent.is_dir() and not any(parent.iterdir()):
            parent.rmdir()
            parent = parent.parent


def flat(files: dict[str, str]) -> dict[str, str]:
    """FILES keyed by file name alone: a prebuild command's output folder is read one level deep by SwiftPM."""
    named: dict[str, str] = {}
    for relative, content in files.items():
        name = PurePosixPath(relative).name
        if name in named:
            raise BindingError(f"two families generate {name}; type names must be unique across families")
        named[name] = content
    return named


def _stat_line(label: str, path: Path) -> tuple[str, int] | None:
    try:
        st = os.stat(path)
    except OSError:
        return None
    return f"{label}|{st.st_ino}|{st.st_size}|{st.st_mtime_ns}|{st.st_ctime_ns}", max(st.st_mtime_ns, st.st_ctime_ns)


def _input_fingerprint(schema: Path, bindings: Path, repo_root: Path, out: Path) -> tuple[str, int] | None:
    here = Path(__file__).resolve().parent
    codegen_dir = here.parent
    tracked = [
        ("schema", schema),
        ("bindings", bindings),
        ("code:ir.py", codegen_dir / "ir.py"),
        ("code:validate.py", codegen_dir / "validate.py"),
        ("code:naming.py", codegen_dir / "naming.py"),
        ("code:writer.py", codegen_dir / "writer.py"),
    ]
    parent_init = codegen_dir / "__init__.py"
    if parent_init.is_file():
        tracked.append(("code:__init__.py", parent_init))
    for py_file in sorted(here.glob("*.py")):
        tracked.append((f"code:swift_app/{py_file.name}", py_file))
    lines = [
        "v2",
        f"repo:{Path(repo_root).resolve().as_posix()}",
        f"out:{out.resolve().as_posix()}",
    ]
    max_input_ns = 0
    for label, path in tracked:
        res = _stat_line(label, path)
        if res is None:
            return None
        line, ts = res
        if ts > max_input_ns:
            max_input_ns = ts
        lines.append(line)
    return hashlib.sha256("\n".join(lines).encode("utf-8")).hexdigest(), max_input_ns


def _output_fingerprint(out: Path) -> str | None:
    if not out.is_dir():
        return None
    entries: list[str] = []
    try:
        with os.scandir(out) as it:
            scanned = sorted(it, key=lambda e: e.name)
            for entry in scanned:
                st = entry.stat(follow_symlinks=True)
                entries.append(f"out:{entry.name}|{st.st_ino}|{st.st_size}|{st.st_mtime_ns}|{st.st_ctime_ns}")
    except OSError:
        return None
    if not entries:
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


def run(*, mode: str, schema: Path, bindings: Path, repo_root: Path, out: Path | None = None,
        stamp: Path | None = None) -> list[str]:
    """--out writes and returns []; --check returns the problems (empty when the families generate cleanly)."""
    pre_input: tuple[str, int] | None = None
    if mode == "out" and stamp is not None:
        if out is None:
            raise ValueError("--out needs a folder")
        pre_input = _input_fingerprint(schema, bindings, repo_root, out)
        if pre_input is not None:
            in_digest, max_input_ns = pre_input
            out_digest = _output_fingerprint(out)
            if out_digest is not None:
                combined = f"{in_digest}:{out_digest}"
                try:
                    stamp_st = os.stat(stamp)
                    if max_input_ns < stamp_st.st_mtime_ns and stamp.read_text(encoding="utf-8").strip() == combined:
                        return []
                except OSError:
                    pass
        stamp.unlink(missing_ok=True)

    loaded = load_bindings(bindings)
    files = render(load_ir(schema), loaded)
    if mode == "out":
        if out is None:
            raise ValueError("--out needs a folder")
        check_out_folder(out, Path(repo_root), loaded)
        write(flat(files), out)
        if stamp is not None:
            fp = pre_input if pre_input is not None else _input_fingerprint(schema, bindings, repo_root, out)
            out_digest = _output_fingerprint(out)
            if fp is not None and out_digest is not None:
                _write_stamp_atomic(stamp, f"{fp[0]}:{out_digest}")
        return []
    if mode != "check":
        raise ValueError(f"unknown mode {mode!r}")
    with tempfile.TemporaryDirectory(prefix="cmux-swift-app-") as temporary:
        write(files, Path(temporary))
    declared = hand_written_declarations(sources_root(Path(repo_root), loaded))
    problems = []
    for relative in sorted(files):
        name = PurePosixPath(relative).name.removesuffix(SUFFIX)
        if name in declared:
            problems.append(f"{name} is generated ({relative}) and still declared by hand in {declared[name]}")
    return problems


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--out", type=Path, metavar="DIR", help="write the generated Swift files under DIR")
    mode.add_argument("--check", action="store_true", help="check that every family generates and is not also hand-written")
    parser.add_argument("--schema", type=Path, default=DEFAULT_SCHEMA)
    parser.add_argument("--bindings", type=Path, default=DEFAULT_BINDINGS)
    parser.add_argument("--repo-root", type=Path, default=REPO_ROOT)
    parser.add_argument("--stamp", type=Path, default=None,
                        help="optional warm-build stamp file outside --out to skip unchanged prebuild runs")
    arguments = parser.parse_args(argv)
    chosen = "check" if arguments.check else "out"
    try:
        problems = run(mode=chosen, schema=arguments.schema, bindings=arguments.bindings,
                       repo_root=arguments.repo_root, out=arguments.out, stamp=arguments.stamp)
    except (BindingError, ValidationError, ValueError, OSError) as error:
        print(f"Swift app codegen failed: {error}", file=sys.stderr)
        return 1
    if problems:
        print("Swift app codegen check failed:\n" + "\n".join(f"- {problem}" for problem in problems), file=sys.stderr)
        return 1
    print(f"{'checked' if chosen == 'check' else 'wrote'} swift-app")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
