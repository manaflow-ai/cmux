#!/usr/bin/env python3
"""Which Swift test suites a package compiles in a configuration, read from source, before any build.

Why (2026-12-03): the omnibar revert gate (f1e8bb3a) planned filters for AddMachineShotsTests (an
`enum` of shot helpers that holds no test) and BlockingCheckCostTests (inside `#if CMUX_BLOCKING_CHECKS
&& !DEBUG`, never compiled in a CI build). package-test-lane.sh `suite` found out only after its 13-minute
CmuxNext build, when `swift test list` had no such test, and failed the whole shard: two of five shards,
twice, about 1 h 45 min of gate time. This module lets the planner (scripts/cmux-next/gate-plan.py) emit
only suites that hold a test the configuration compiles, and lets package-test-lane.sh refuse a filter
that names none in seconds, before the build.

A suite here is a type (nested ones too) that holds a test in compiled code: an `@Test` function, or an
XCTest `func test...()`, in its body or in an `extension` of it (any file of the package). A test inside a
nested type counts for every enclosing type too, as `swift test --filter Outer` runs it.

`#if` conditions are evaluated for the configuration: DEBUG is set (a CI release suite build passes
-DDEBUG as well, package-test-lane.sh), the package's own `.define("X")` settings are set (a
`.when(configuration: .debug)` one only in debug), `canImport(...)`, `os(macOS)`, `arch(arm64)`,
`swift(...)` and `compiler(...)` hold, every other name is unset. A condition this cannot read counts as
compiled, so the reader never drops a suite it is unsure about.

CLI:
  swift_static_suites.py list PACKAGE_DIR [--configuration debug|release]
      every suite, one per line, as Target.Suite
  swift_static_suites.py check PACKAGE_DIR FILTER[,FILTER...]... [--configuration debug|release]
      exit 0 when every filter can match a compiled test (or the package has no test source to read);
      exit 1 naming each one that cannot; an OldTarget.Suite whose suite moved names the target that holds it now
  swift_static_suites.py targets PACKAGE_DIR FILTER[,FILTER...]... [--configuration debug|release]
      print the sorted test targets that FILTERs can match, one per line, when they are a strict
      non-empty subset of the package's `.testTarget`s; print nothing when every test target may be
      needed or any filter is ambiguous (caller falls back to `--build-tests`)
"""
from __future__ import annotations

import argparse
import multiprocessing
import os
import re
import sys
import threading
from pathlib import Path

# The raw-string probe below looks no farther than eight characters, so
# match at most seven leading hashes (including its existing suffix behavior).
LEXICAL_START = re.compile(r'//|/\*|"|#{1,7}"')
TYPE_DECL = re.compile(r"\b(struct|class|enum|actor|extension)\s+([A-Za-z_][\w.]*)")
# Check the method modifiers only once the literal func has matched.
TEST_MARK = re.compile(r"@Test\b|\bfunc(?<!static func)(?<!class func)\s+test\w*\s*\(\s*\)")
SCAN_TOKEN = re.compile(r"[{}]|" + TYPE_DECL.pattern + "|" + TEST_MARK.pattern)
DIRECTIVE = re.compile(r"^\s*#(if|elseif|else|endif)\b(.*)$")
DEFINE = re.compile(r"\.define\(\s*\"(\w+)\"\s*(,\s*\.when\(\s*configuration:\s*\.(\w+)\s*\))?\s*\)")
_COND_CALL_RE = re.compile(r"\b(canImport|os|arch|swift|compiler|targetEnvironment|hasFeature|hasAttribute)\s*\(([^()]*)\)")
_COND_NOT_RE = re.compile(r"!(?!=)")
_COND_WORD_RE = re.compile(r"[A-Za-z_]\w*")
_COND_SAFE_RE = re.compile(r"[\sA-Za-z()]*")
_SINGLE_STR_STOP = re.compile(r'["\\\n]')
_TRIPLE_STR_STOP = re.compile(r'"""|\\')
_DIRECTIVE_ANY = re.compile(r"(?:^|\n)[^\S\n]*#(?:if|elseif|else|endif)\b")
_DEFAULT_TEST_MARK = TEST_MARK
_POOL_PKG_DIR: Path | None = None
_POOL_DEFINES: set[str] = set()
_POOL_FILES: list[Path] = []


def _available_cpus() -> int:
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        try:
            quota = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us").read_text(encoding="utf-8").strip())
            period = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text(encoding="utf-8").strip())
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
        except (OSError, ValueError):
            pass
    return max(1, cpus)


def _mask_preserving_newlines(segment: str, fill: str) -> str:
    if "\n" not in segment:
        return fill * len(segment)
    return "\n".join(fill * len(part) for part in segment.split("\n"))


def blank_comments_and_strings(text: str) -> str:
    """`text` with comments blanked and string contents replaced by `x`, same length and lines."""
    first = LEXICAL_START.search(text)
    if first is None:
        return text
    chunks: list[str] = []
    last = 0
    i = first.start()
    n = len(text)
    while i < n:
        ch = text[i]
        if ch == "/" and i + 1 < n and text[i + 1] == "/":
            end = text.find("\n", i + 2)
            if end < 0:
                end = n
            if i > last:
                chunks.append(text[last:i])
            chunks.append(" " * (end - i))
            i = last = end
        elif ch == "/" and i + 1 < n and text[i + 1] == "*":
            end = text.find("*/", i + 2)
            end = n if end < 0 else end + 2
            if i > last:
                chunks.append(text[last:i])
            chunks.append(_mask_preserving_newlines(text[i:end], " "))
            i = last = end
        elif ch == '"' or ch == "#":
            j_open = i
            while j_open < n and text[j_open] == "#":
                j_open += 1
            hashes = j_open - i
            if j_open >= n or text[j_open] != '"':
                i = j_open + 1
            else:
                is_triple = text[j_open:j_open + 3] == '"""'
                quote = ('"""' if is_triple else '"') + "#" * hashes
                body_start = j_open + (3 if is_triple else 1)
                if hashes:
                    end = text.find(quote, body_start)
                    j = n if end < 0 else end
                    if not is_triple and body_start < n:
                        nl = text.find("\n", body_start + 1)
                        if 0 <= nl < j:
                            j = nl
                elif not is_triple:
                    j = body_start
                    while j < n:
                        m = _SINGLE_STR_STOP.search(text, j)
                        if m is None:
                            j = n
                            break
                        pos = m.start()
                        hit = m.group(0)
                        if hit == '"':
                            j = pos
                            break
                        if hit == "\n":
                            if pos > body_start:
                                j = pos
                                break
                            j = pos + 1
                            if j < n and text[j] == "\n":
                                break
                            continue
                        j = pos + 2
                        if j < n and text[j] == "\n":
                            break
                else:
                    j = body_start
                    while j < n:
                        m = _TRIPLE_STR_STOP.search(text, j)
                        if m is None:
                            j = n
                            break
                        if m.group(0) == '"""':
                            j = m.start()
                            break
                        j = m.start() + 2
                if j > n:
                    j = n
                if body_start > last:
                    chunks.append(text[last:body_start])
                if j > body_start:
                    chunks.append(_mask_preserving_newlines(text[body_start:j], "x"))
                i = j + len(quote)
                last = j
        else:
            i += 1
        start = LEXICAL_START.search(text, i)
        if start is None:
            break
        i = start.start()
    if last < n:
        chunks.append(text[last:])
    return "".join(chunks)


def package_defines(package_dir: Path, configuration: str) -> set[str]:
    """The `.define(...)` names Package.swift sets for every target in this configuration (a union: a
    define names a flag that some target sets, which is enough to keep a suite that might compile)."""
    try:
        manifest = blank_comments_and_strings_keep_literals((package_dir / "Package.swift").read_text(encoding="utf-8", errors="replace"))
    except OSError:
        return set()
    found = set()
    for name, _, when in DEFINE.findall(manifest):
        if not when or when == configuration:
            found.add(name)
    return found


def blank_comments_and_strings_keep_literals(text: str) -> str:
    """Comments blanked, strings kept (the manifest's define names are string literals)."""
    return re.sub(r"//[^\n]*", "", re.sub(r"/\*.*?\*/", "", text, flags=re.S))


def condition_holds(condition: str, defines: set[str]) -> bool:
    """A `#if` condition for this configuration; True when it cannot be read (never drop on a doubt)."""
    expr = condition.split("//")[0].strip()
    if not expr:
        return True

    def call(match: re.Match) -> str:
        fn, arg = match.group(1), match.group(2).strip()
        if fn == "os":
            return "True" if arg in ("macOS", "OSX") else "False"
        if fn == "arch":
            return "True" if arg == "arm64" else "False"
        if fn == "targetEnvironment":
            return "False"
        return "True"  # canImport, swift, compiler, hasFeature, hasAttribute

    expr = _COND_CALL_RE.sub(call, expr)
    expr = expr.replace("&&", " and ").replace("||", " or ")
    expr = _COND_NOT_RE.sub(" not ", expr)

    def name(match: re.Match) -> str:
        word = match.group(0)
        if word in ("and", "or", "not", "True", "False"):
            return word
        if word == "true":
            return "True"
        if word == "false":
            return "False"
        return "True" if word == "DEBUG" or word in defines else "False"

    expr = _COND_WORD_RE.sub(name, expr)
    if not _COND_SAFE_RE.fullmatch(expr):
        return True
    try:
        return bool(eval(expr, {"__builtins__": {}}, {}))  # only and/or/not/True/False/parentheses remain
    except Exception:
        return True


def compiled_lines(text: str, defines: set[str]) -> list[str]:
    """The file's lines, those in a false `#if` branch blanked (directives too)."""
    lines = text.split("\n")
    out = []
    # Each frame: [this branch active, a branch of this #if already taken, parent active]
    stack: list[list[bool]] = []
    active = True
    for line in lines:
        directive = DIRECTIVE.match(line)
        if directive:
            kind, rest = directive.group(1), directive.group(2)
            if kind == "if":
                holds = condition_holds(rest, defines)
                stack.append([active and holds, holds, active])
            elif kind == "elseif" and stack:
                frame = stack[-1]
                holds = not frame[1] and condition_holds(rest, defines)
                frame[0] = frame[2] and holds
                frame[1] = frame[1] or holds
            elif kind == "else" and stack:
                frame = stack[-1]
                frame[0] = frame[2] and not frame[1]
                frame[1] = True
            elif kind == "endif" and stack:
                stack.pop()
            active = stack[-1][0] if stack else True
            out.append("")
            continue
        out.append(line if active else "")
    return out


def _scan_with_code(text: str, defines: set[str]) -> tuple[set[str], set[str], str]:
    masked = blank_comments_and_strings(text)
    code = masked if ("#" not in masked or _DIRECTIVE_ANY.search(masked) is None) else "\n".join(compiled_lines(masked, defines))
    declared: set[str] = set()
    holding: set[str] = set()
    # Brace scopes: each a type name or None. A declaration's name applies to the next `{`.
    scopes: list[str | None] = []
    pending: str | None = None
    for match in SCAN_TOKEN.finditer(code):
        piece = match.group(0)
        if piece == "{":
            scopes.append(pending)
            pending = None
        elif piece == "}":
            if scopes:
                scopes.pop()
            pending = None
        elif match.group(1):
            name = match.group(2).split(".")[-1]
            pending = name
            if match.group(1) != "extension":
                declared.add(name)
        else:
            for scope in scopes:
                if scope:
                    holding.add(scope)
    return declared, holding, code


def scan(text: str, defines: set[str]) -> tuple[set[str], set[str]]:
    """(type names declared in compiled code, type names that hold a compiled test). An `extension X`
    holding a test marks X."""
    declared, holding, _ = _scan_with_code(text, defines)
    return declared, holding


def package_files(package_dir: Path) -> list[Path]:
    def included(name: str) -> bool:
        return not (name.startswith(".build") or name == ".swiftpm")

    found: list[Path] = []
    stack = [os.fspath(package_dir)]
    while stack:
        current = stack.pop()
        try:
            with os.scandir(current) as it:
                for entry in it:
                    name = entry.name
                    if not included(name):
                        continue
                    if name.endswith(".swift"):
                        found.append(Path(entry.path))
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append(entry.path)
                    except OSError:
                        continue
        except OSError:
            continue
    return sorted(found)


def target_of(package_dir: Path, path: Path) -> str:
    parts = path.relative_to(package_dir).parts
    if len(parts) >= 2 and parts[0] in ("Tests", "Sources"):
        return parts[1]
    return parts[0] if parts else ""


def has_test_mark(text: str) -> bool:
    # The two TEST_MARK alternatives require literal @Test or lowercase test.
    # Most production sources contain neither, so avoid a regex walk there.
    return ("@Test" in text or "test" in text) and TEST_MARK.search(text) is not None


def _scan_suite_slice(args: tuple[int, int]) -> dict[str, set[str]]:
    offset, stride = args
    package_dir = _POOL_PKG_DIR
    defines = _POOL_DEFINES
    files = _POOL_FILES
    if package_dir is None:
        return {}
    holding_by_target: dict[str, set[str]] = {}
    for idx in range(offset, len(files), stride):
        path = files[idx]
        try:
            text = path.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        if not has_test_mark(text):
            continue
        _, holding = scan(text, defines)
        if holding:
            holding_by_target.setdefault(target_of(package_dir, path), set()).update(holding)
    return holding_by_target


def suites(package_dir: Path, configuration: str = "debug", files: list[Path] | None = None) -> dict[str, set[str]]:
    """{suite name: test targets it is in}, for every type that holds a compiled test."""
    defines = package_defines(package_dir, configuration)
    file_list = files if files is not None else package_files(package_dir)
    holding_by_target: dict[str, set[str]] = {}
    workers = min(8, _available_cpus(), len(file_list) // 32)
    if (
        workers >= 2
        and TEST_MARK is _DEFAULT_TEST_MARK
        and os.environ.get("SWIFT_STATIC_SUITES_SERIAL") != "1"
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        global _POOL_PKG_DIR, _POOL_DEFINES, _POOL_FILES
        _POOL_PKG_DIR = package_dir
        _POOL_DEFINES = defines
        _POOL_FILES = file_list
        try:
            ctx = multiprocessing.get_context("fork")
            pool = ctx.Pool(processes=workers)
            try:
                for part in pool.map(_scan_suite_slice, [(idx, workers) for idx in range(workers)]):
                    for target, names in part.items():
                        holding_by_target.setdefault(target, set()).update(names)
            except BaseException:
                pool.terminate()
                pool.join()  # bounded: fork workers scan finite slices of file_list
                raise
            else:
                pool.close()
                pool.join()  # bounded: fork workers scan finite slices of file_list
        finally:
            _POOL_PKG_DIR = None
            _POOL_DEFINES = set()
            _POOL_FILES = []
    else:
        for path in file_list:
            try:
                text = path.read_text(encoding="utf-8", errors="replace")
            except OSError:
                continue
            if not has_test_mark(text):
                continue
            _, holding = scan(text, defines)
            holding_by_target.setdefault(target_of(package_dir, path), set()).update(holding)
    found: dict[str, set[str]] = {}
    for target, names in holding_by_target.items():
        for name in names:
            found.setdefault(name, set()).add(target)
    return found


def runnable(names: list[str], files: list[Path], defines: set[str]) -> tuple[list[str], list[str]]:
    """(names that hold a compiled test in these files, names that do not), each in input order."""
    holding: set[str] = set()
    for path in files:
        text = path.read_text(encoding="utf-8", errors="replace")
        if has_test_mark(text):
            holding |= scan(text, defines)[1]
    return [n for n in names if n in holding], [n for n in names if n not in holding]


def filter_matches(flt: str, ids: list[str], joined: str | None = None) -> bool:
    """Whether `swift test --filter flt` can select one of ids (Target.Suite). each:WORD is a substring of a
    suite name; a plain name (Suite, Target.Suite) is searched as swift test does, over Target.Suite/; any
    other filter (a regular expression, a test path) is kept: the build-time guard reads it."""
    if joined is None:
        joined = "\n".join(i + "/" for i in ids)
    if flt.startswith("each:"):
        word = flt[5:]
        return any(word in i.split(".", 1)[-1] for i in ids)
    if not re.fullmatch(r"[A-Za-z_][\w.]*", flt):
        return True
    if flt in joined:
        return True
    if "." not in flt or ("." + flt.split(".")[-1] + "/") not in joined:
        return False
    # Outer.Inner names a nested suite. Any other first part is a test target, and that target holds no such suite.
    outer = flt.split(".")[0]
    return f".{outer}/" in joined or f"{outer}.{flt.split('.')[-1]}/" in joined


def moved_to(flt: str, ids: list[str]) -> list[str]:
    """Where the suite of a Target.Suite filter is now, when another target holds it (cmux#88699 moved 116 suites out
    of CmuxNextAppTests, 2026-12-25)."""
    if not re.fullmatch(r"[A-Za-z_]\w*(\.\w+)+", flt):
        return []
    return [i for i in ids if i.split(".", 1)[-1] == flt.split(".")[-1]]


FUNC_NAME = re.compile(r"\bfunc\s+([A-Za-z_]\w*)")
TEST_TARGET_CALL = re.compile(r"\.testTarget\(")
NAME_ARG = re.compile(r'name:\s*"([^"]+)"')
PATH_ARG = re.compile(r'path:\s*"([^"]+)"')


def _closing_paren(text: str, open_at: int) -> int:
    depth = 0
    in_str = False
    i = open_at
    n = len(text)
    while i < n:
        ch = text[i]
        if in_str:
            if ch == "\\":
                i += 2
                continue
            if ch == '"':
                in_str = False
        elif ch == '"':
            in_str = True
        elif ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                return i
        i += 1
    return -1


def manifest_test_targets(package_dir: Path) -> dict[str, str]:
    """{testTarget name: relative source directory} from Package.swift."""
    try:
        manifest = blank_comments_and_strings_keep_literals(
            (package_dir / "Package.swift").read_text(encoding="utf-8", errors="replace")
        )
    except OSError:
        return {}
    targets: dict[str, str] = {}
    inside = -1
    for match in TEST_TARGET_CALL.finditer(manifest):
        open_at = match.end() - 1
        if open_at < inside:
            continue
        close_at = _closing_paren(manifest, open_at)
        if close_at < 0:
            continue
        block = manifest[open_at:close_at]
        name_m = NAME_ARG.search(block)
        if not name_m:
            continue
        name = name_m.group(1)
        path_m = PATH_ARG.search(block)
        targets[name] = path_m.group(1) if path_m else f"Tests/{name}"
        inside = close_at
    return targets


def targets_for_filters(
    package_dir: Path,
    wanted: list[str],
    configuration: str = "debug",
    *,
    exact_suites: bool = False,
) -> list[str] | None:
    """Sorted test targets that `wanted` filters can match when they are a strict non-empty subset of the
    package's test targets; None when `--build-tests` should be used instead.

    With `exact_suites=True` (for `run-swift-testing-suites.sh` CMUX_SWIFT_TEST_SUITES), each entry is an
    exact `Suite`, `Target.Suite`, `Outer.Inner`, or `Target.Outer.Inner` name rather than a substring or
    bare test-method filter, avoiding spurious matches against unrelated targets and skipping the method scan."""
    test_targets = manifest_test_targets(package_dir)
    if len(test_targets) <= 1 or not wanted:
        return None
    defines = package_defines(package_dir, configuration)
    bare_wanted = (
        []
        if exact_suites
        else [flt for flt in wanted if not flt.startswith("each:") and "/" not in flt and "." not in flt]
    )
    has_each = (not exact_suites) and any(flt.startswith("each:") for flt in wanted)
    # Pre-filter needles: unless `each:` is present (which matches any suite holding `word`),
    # a file can only match a filter `flt` if either its target name already contains `head`
    # or the raw text contains `head` or its trailing `.Leaf` component.
    file_needles: list[str] = []
    target_substrings: list[str] = []
    if not has_each:
        for flt in wanted:
            head = flt if exact_suites else flt.split("/", 1)[0]
            if head:
                file_needles.append(head)
                target_substrings.append(head)
                if "." in head:
                    leaf = head.rsplit(".", 1)[-1]
                    if leaf:
                        file_needles.append(leaf)
                    if not exact_suites:
                        # A `Target.Suite` filter can match `f"{target}.{name}/"` across the dot.
                        prefix = head.split(".", 1)[0]
                        if prefix:
                            target_substrings.append(prefix)
        file_needles = sorted(set(file_needles))
    holding_by_target: dict[str, set[str]] = {}
    funcs_by_target: dict[str, set[str]] = {}
    any_holding = False
    for target, rel_dir in test_targets.items():
        root = package_dir / rel_dir
        if not root.is_dir():
            continue
        target_hit = (not has_each) and any(sub in target for sub in target_substrings)
        for path in package_files(root):
            try:
                text = path.read_text(encoding="utf-8", errors="replace")
            except OSError:
                continue
            if not has_test_mark(text):
                continue
            if not has_each and not target_hit and any_holding and not any(n in text for n in file_needles):
                continue
            _, holding, code = _scan_with_code(text, defines)
            if holding:
                any_holding = True
                holding_by_target.setdefault(target, set()).update(holding)
            if bare_wanted and any(h in text for h in bare_wanted):
                funcs_by_target.setdefault(target, set()).update(FUNC_NAME.findall(code))
    ids = sorted(f"{target}.{name}" for target, names in holding_by_target.items() for name in names)
    if not ids:
        return None
    id_set = set(ids)
    selected: set[str] = set()
    for flt in wanted:
        if exact_suites:
            if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_.]*", flt):
                return None
            matched: set[str] = set()
            if "." in flt:
                first, rest = flt.split(".", 1)
                leaf = rest.rsplit(".", 1)[-1]
                if first in test_targets:
                    if f"{first}.{leaf}" in id_set or f"{first}.{rest}" in id_set:
                        matched.add(first)
                else:
                    for t in test_targets:
                        if f"{t}.{leaf}" in id_set:
                            matched.add(t)
            else:
                for t in test_targets:
                    if f"{t}.{flt}" in id_set:
                        matched.add(t)
            if not matched:
                return None
            selected |= matched
            continue
        if flt.startswith("each:"):
            word = flt[5:]
            matched = {i.split(".", 1)[0] for i in ids if word in i.split(".", 1)[-1]}
            if not matched:
                return None
            selected |= matched
            continue
        if not re.fullmatch(r"[A-Za-z_][\w.]*(?:/[\w()]+)?", flt):
            return None
        head = flt.split("/", 1)[0]
        matched = set()
        if head in test_targets:
            matched.add(head)
        for i in ids:
            t = i.split(".", 1)[0]
            if head in (i + "/") or ("." in head and ("." + head.split(".")[-1] + "/") in (i + "/")):
                matched.add(t)
        if "/" not in flt and "." not in flt:
            for t, funcs in funcs_by_target.items():
                if any(head in fn for fn in funcs):
                    matched.add(t)
        if not matched:
            return None
        selected |= matched
    if 0 < len(selected) < len(test_targets):
        return sorted(selected)
    return None




# Substrings in Swift test sources indicating a suite needs the same-tree cmux-tui
# or acpmux binary (kept in sync with build-fleet step_tui.go stepTUISourceMarkers).
TUI_SOURCE_MARKERS = (
    b"SameTreeDaemonBinary",
    b"SameTreeAcpmuxBinary",
    b"RealBinary",
    b"pin-cmux-tui",
    b"CMUX_NEXT_TUI_TREE_PATH",
    b"CMUX_TUI_TREE_KEY",
    b"CMUX_NEXT_TUI_BIN",
    b"needs the same-tree",
    b"cmux-tui/target/hosted",
    b"acpmux-path",
    b"BranchDaemonHarness",
    b"PinnedPageTests.withApp",
    b"AppHarnessWindows.withApp",
    b"PasswordManagerRouteTests.withApp",
    b"RapidWorkspaceCreateTests.launch",
    b"AppTestDaemonOwner",
    b"ClassicUpgradeSimulator",
    b"DaemonLauncher(",
    b".liveDaemon",
)

_EXPLICIT_SUITE_PART = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*$")
_EXPLICIT_METHOD_PART = re.compile(r"^[A-Za-z0-9_()]+$")
_DECL_KEYWORDS = (b"struct", b"class", b"enum", b"actor", b"extension")


def _is_swift_ident_byte(b: int) -> bool:
    return (65 <= b <= 90) or (97 <= b <= 122) or (48 <= b <= 57) or b == 95


def _declares_or_extends_type(content: bytes, type_name: bytes) -> bool:
    if not type_name or type_name not in content:
        return False
    n = len(content)
    tlen = len(type_name)
    off = 0
    while off < n:
        idx = content.find(type_name, off)
        if idx < 0:
            return False
        end = idx + tlen
        off = end
        if end < n and _is_swift_ident_byte(content[end]):
            continue
        if idx == 0 or _is_swift_ident_byte(content[idx - 1]):
            continue
        p = idx
        while p > 0 and content[p - 1] == 46:  # '.'
            p -= 1
            while p > 0 and _is_swift_ident_byte(content[p - 1]):
                p -= 1
        dotted = p < idx
        ws_end = p
        while p > 0 and content[p - 1] in (32, 9):
            p -= 1
        if p == ws_end:
            continue
        matched_kw = None
        for kw in _DECL_KEYWORDS:
            klen = len(kw)
            if p >= klen and content[p - klen : p] == kw:
                if p == klen or not _is_swift_ident_byte(content[p - klen - 1]):
                    matched_kw = kw
                    break
        if matched_kw is None:
            continue
        if dotted and matched_kw != b"extension":
            continue
        kw_start = p - len(matched_kw)
        line_start = content.rfind(b"\n", 0, kw_start) + 1
        if b"//" in content[line_start:kw_start]:
            continue
        return True
    return False


def suites_need_same_tree_tui(package_dir: Path, filters: list[str]) -> bool:
    """Fail-closed check whether any requested suite filter can need the same-tree cmux-tui binary.

    Returns False ONLY when every filter is an explicit non-`each:` suite/target/method filter,
    every filter matches at least one Swift file under `<package>/Tests/`, and none of the
    matched files contains any token in TUI_SOURCE_MARKERS. Any ambiguity or I/O error returns True.
    """
    if not filters:
        return True
    parsed_suites: list[str] = []
    for raw in filters:
        for part in raw.split(","):
            if not part or part.startswith("each:"):
                return True
            if "/" in part:
                suite_part, method_part = part.split("/", 1)
                if not method_part or not _EXPLICIT_METHOD_PART.fullmatch(method_part):
                    return True
            else:
                suite_part = part
            if not _EXPLICIT_SUITE_PART.fullmatch(suite_part):
                return True
            parsed_suites.append(suite_part)
    if not parsed_suites:
        return True

    tests_dir = package_dir / "Tests"
    try:
        target_dirs = {
            entry.name
            for entry in os.scandir(tests_dir)
            if entry.is_dir(follow_symlinks=False)
        }
    except OSError:
        return True
    if not target_dirs:
        return True

    queries: list[tuple[str, bytes, tuple[bytes, ...], bool]] = []
    need_all_targets = False
    selected_targets: set[str] = set()
    for s in parsed_suites:
        if s in target_dirs:
            queries.append((s, b"", (), True))
            selected_targets.add(s)
            continue
        target = ""
        rest = s
        if "." in s:
            first, after = s.split(".", 1)
            if first in target_dirs:
                target = first
                rest = after
                selected_targets.add(first)
            else:
                need_all_targets = True
        else:
            need_all_targets = True
        parts = rest.split(".")
        leaf = parts[-1].encode("utf-8")
        enclosed = tuple(part.encode("utf-8") for part in parts[:-1])
        queries.append((target, leaf, enclosed, False))

    walk_roots = sorted(target_dirs) if need_all_targets else sorted(selected_targets)
    files: list[tuple[str, Path]] = []
    for target in walk_roots:
        for path in package_files(tests_dir / target):
            files.append((target, path))
    if not files:
        return True

    matched = [False] * len(queries)
    for target, path in files:
        try:
            content = path.read_bytes()
        except OSError:
            return True
        file_matched = False
        for qi, (q_target, q_leaf, q_enclosed, q_whole) in enumerate(queries):
            if q_target and q_target != target:
                continue
            if q_whole:
                matched[qi] = True
                file_matched = True
                continue
            if _declares_or_extends_type(content, q_leaf):
                matched[qi] = True
                file_matched = True
                continue
            for enc in q_enclosed:
                if _declares_or_extends_type(content, enc):
                    file_matched = True
                    break
        if file_matched and any(marker in content for marker in TUI_SOURCE_MARKERS):
            return True

    return not all(matched)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("mode", choices=("list", "check", "targets", "needs-tui", "test-targets"))
    parser.add_argument("package")
    parser.add_argument("filters", nargs="*")
    parser.add_argument("--configuration", default="debug", choices=("debug", "release"))
    parser.add_argument("--exact-suites", action="store_true",
                        help="with targets: match only exact Suite or Target.Suite names (CMUX_SWIFT_TEST_SUITES)")
    parser.add_argument("--sort", action="store_true",
                        help="with check: print `kept FILTER` or `gone FILTER` for each filter instead of failing "
                             "(suites a change picked, which this commit may not have)")
    args = parser.parse_args(argv)
    package_dir = Path(args.package)
    if not (package_dir / "Package.swift").is_file():
        print(f"swift_static_suites: {package_dir} has no Package.swift", file=sys.stderr)
        return 2
    if args.mode == "test-targets":
        declared = sorted(manifest_test_targets(package_dir))
        if declared:
            print("\n".join(declared))
        return 0
    if args.mode == "needs-tui":
        print("needs-tui" if suites_need_same_tree_tui(package_dir, args.filters) else "no-tui")
        return 0
    if args.mode == "targets":
        wanted = [f for arg in args.filters for f in arg.split(",") if f]
        picked = targets_for_filters(package_dir, wanted, args.configuration, exact_suites=args.exact_suites)
        if picked:
            print("\n".join(picked))
        return 0
    found = suites(package_dir, args.configuration)
    ids = sorted(f"{target}.{name}" for name, targets in found.items() for target in targets)
    if args.mode == "list":
        print("\n".join(ids))
        return 0
    if not ids:
        if args.sort:
            print("\n".join(f"kept {f}" for arg in args.filters for f in arg.split(",") if f))
        return 0  # no test source to read (a generated or stand-in package): the build-time guard decides
    wanted = [f for arg in args.filters for f in arg.split(",") if f]
    joined = "\n".join(i + "/" for i in ids)
    missing = [f for f in wanted if not filter_matches(f, ids, joined)]
    moved = {f: at for f in missing if (at := moved_to(f, ids))}
    for flt, at in moved.items():
        print(f"::error title=Swift suite moved::{flt} in {package_dir}: that target holds no such suite; it is"
              f" {' or '.join(at)} now. Use the suite's bare name or its new target.", file=sys.stderr)
    if moved and args.sort:  # not a suite this commit lacks: a stale name, never "nothing to run"
        return 1
    missing = [f for f in missing if f not in moved]
    if args.sort:
        print("\n".join(f"{'gone' if f in missing else 'kept'} {f}" for f in wanted))
        return 0
    for flt in missing:
        print(f"::error title=Swift suite not compiled::{flt} in {package_dir}: no type of that name holds a test"
              f" the {args.configuration} build compiles (a helper type, or a suite inside an #if this configuration"
              f" leaves out); the step would fail after its build. Drop the filter (scripts/cmux-next/gate-plan.py"
              f" plans only compiled suites).", file=sys.stderr)
    return 1 if missing or moved else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
