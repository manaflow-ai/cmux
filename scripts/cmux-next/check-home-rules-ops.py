#!/usr/bin/env python3
"""Every home rules op the macOS app calls by name is one cmux-home-rules answers.

The app calls the Rust home rules (cmux-tui/crates/cmux-home-rules) through cmux_home_call with an op
name, `AREA.NAME` (ops.rs `call`). A name the table does not list answers unknownOp, and a debug build
stops on it: #59517 (104f8860, 2026-11-28) called the Hosted Chief's ops by bare name (`chiefs_tab`),
every debug build crashed at launch, and every Mac perf bench that launches the app read 0 rows until
#64336 added the `cloud.` prefix. Nothing failed in CI: the Swift compiles, and the Rust tests call the
ops by their right names.

This reads both sides from source:
- Rust: ops.rs AREAS, and each area module's `pub const OPS` (plus `ops.list`).
- Swift: every string literal passed to HomeRules.call / HomeRules.callJSON, and to any static wrapper
  that forwards its op parameter to one of those (directly or through another wrapper), with the
  wrapper's prefix (`area + op` with `static let area = "cloud."`, `"chief_home." + name`,
  `"compose.\\(name)"`, or none).

Instance wrappers (ChiefHomeRules, HomeComposeRules) are not followed: their callers hold the wrapper
in a variable. Run: python3 scripts/cmux-next/check-home-rules-ops.py [--root DIR] [--self-test]
"""
from __future__ import annotations

import argparse
import multiprocessing
import os
import re
import sys
import tempfile
import threading

RULES = "cmux-tui/crates/cmux-home-rules/src"
SWIFT = "Packages/macOS/CmuxNext/Sources"
BASE_CALLERS = {("HomeRules", "call"): "", ("HomeRules", "callJSON"): ""}

STRING_RE = re.compile(r'"((?:[^"\\]|\\.)*)"')
LINE_COMMENT_RE = re.compile(r"//[^\n]*")


def const_strings(text: str, name: str) -> list[str]:
    """The strings of `pub const NAME: &[&str] = &[ ... ];` in text, comments dropped."""
    m = re.search(r"pub const " + name + r"\s*:\s*&\[&str\]\s*=\s*&\[(.*?)\];", text, re.S)
    if not m:
        return []
    return STRING_RE.findall(LINE_COMMENT_RE.sub("", m.group(1)))


OP_NAME_RE = re.compile(r'\bop\(\s*"((?:[^"\\]|\\.)*)"')


def op_names(text: str) -> list[str]:
    """The op names of `pub const OPS`: `&[&str]` strings, or #71195's `&[Op]` of `op("name", Cost)`."""
    m = re.search(r"pub const OPS\s*:\s*&\[Op\]\s*=\s*&\[(.*?)\];", text, re.S)
    if m:
        return OP_NAME_RE.findall(LINE_COMMENT_RE.sub("", m.group(1)))
    return const_strings(text, "OPS")


def rust_ops(root: str) -> set[str]:
    src = os.path.join(root, RULES)
    with open(os.path.join(src, "ops.rs"), encoding="utf-8") as f:
        top = f.read()
    areas = const_strings(top, "AREAS")
    if not areas:
        raise SystemExit(f"check-home-rules-ops: no AREAS in {RULES}/ops.rs")
    names = {"ops.list"} | {f"ops.{op}" for op in op_names(top)}
    for area in areas:
        for path in (os.path.join(src, area + ".rs"), os.path.join(src, area, "mod.rs")):
            if os.path.exists(path):
                with open(path, encoding="utf-8") as f:
                    ops = op_names(f.read())
                if not ops:
                    raise SystemExit(f"check-home-rules-ops: no OPS in {os.path.relpath(path, root)}")
                names.update(f"{area}.{op}" for op in ops)
                break
        else:
            raise SystemExit(f"check-home-rules-ops: area {area} has no module under {RULES}")
    return names


def _scandir_swift_files(root: str) -> list[tuple[str, str]]:
    base = os.path.join(root, SWIFT)
    if not os.path.isdir(base):
        return []
    swift_clean = SWIFT.rstrip("/")
    init_prefix = f"{swift_clean}/" if swift_clean and swift_clean != "." else ""
    work: list[tuple[str, str]] = []
    stack = [(base, init_prefix)]
    while stack:
        cur, rel_prefix = stack.pop()
        try:
            with os.scandir(cur) as it:
                for entry in it:
                    name = entry.name
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            stack.append((entry.path, f"{rel_prefix}{name}/"))
                        elif name.endswith(".swift"):
                            work.append((entry.path, f"{rel_prefix}{name}"))
                    except OSError:
                        pass
        except OSError:
            pass
    return work


def swift_files(root: str) -> dict[str, str]:
    out = {}
    for path, rel in _scandir_swift_files(root):
        with open(path, encoding="utf-8", errors="replace") as f:
            out[rel] = f.read()
    return out


TYPE_RE = re.compile(r"\b(?:enum|struct|class|actor|extension)\s+(\w+)")
STATIC_FUNC_RE = re.compile(r"\bstatic\s+func\s+(\w+)\s*(?:<[^>]*>)?\s*\(\s*_\s+(\w+)\s*:\s*String")


def enclosing_type(text: str, at: int) -> str | None:
    found = None
    for m in TYPE_RE.finditer(text, 0, at):
        found = m.group(1)
    return found


def prefix_of(expr: str, param: str, text: str) -> str | None:
    """The fixed prefix the wrapper adds to its op parameter, or None when expr is not one we read."""
    expr = expr.strip()
    if expr == param:
        return ""
    m = re.fullmatch(r'"([^"\\]*)"\s*\+\s*' + re.escape(param), expr)
    if m:
        return m.group(1)
    m = re.fullmatch(r'"([^"\\]*)\\\(\s*' + re.escape(param) + r'\s*\)"', expr)
    if m:
        return m.group(1)
    m = re.fullmatch(r"(?:Self\.)?(\w+)\s*\+\s*" + re.escape(param), expr)
    if m:
        lit = re.search(r"\bstatic\s+let\s+" + re.escape(m.group(1)) + r'\s*(?::\s*String\s*)?=\s*"([^"\\]*)"', text)
        return lit.group(1) if lit else None
    return None


def wrappers(files: dict[str, str]) -> tuple[dict[tuple[str, str], str], dict[tuple[str, str], str]]:
    """(caller -> prefix, caller -> declaring file): HomeRules' own calls and every static wrapper that
    forwards its op parameter to a known caller, to a fixed point."""
    candidates: list[tuple[str, str, str, str, str, str]] = []
    for path, text in files.items():
        if "static" not in text or "String" not in text:
            continue
        func_matches = list(STATIC_FUNC_RE.finditer(text))
        if not func_matches:
            continue
        type_matches = [(tm.start(), tm.group(1)) for tm in TYPE_RE.finditer(text)]
        t_idx = 0
        owner: str | None = None
        for m in func_matches:
            pos = m.start()
            while t_idx < len(type_matches) and type_matches[t_idx][0] < pos:
                owner = type_matches[t_idx][1]
                t_idx += 1
            if not owner:
                continue
            candidates.append((path, owner, m.group(1), m.group(2), text[m.end(): m.end() + 600], text))

    callers = dict(BASE_CALLERS)
    where: dict[tuple[str, str], str] = {}
    caller_res: dict[tuple[str, str], re.Pattern[str]] = {
        key: re.compile(r"\b" + key[0] + r"\." + key[1] + r"\(\s*([^,()]+(?:\\\([^)]*\))?[^,()]*)\s*,")
        for key in callers
    }
    changed = True
    while changed:
        changed = False
        for path, owner, func, param, body, text in candidates:
            if (owner, func) in callers:
                continue
            for key, cprefix in list(callers.items()):
                ctype, cfunc = key
                if ctype not in body or cfunc not in body:
                    continue
                call = caller_res[key].search(body)
                if not call:
                    continue
                own = prefix_of(call.group(1), param, text)
                if own is None:
                    continue
                new_key = (owner, func)
                callers[new_key] = cprefix + own
                where[new_key] = path
                caller_res[new_key] = re.compile(
                    r"\b" + owner + r"\." + func + r"\(\s*([^,()]+(?:\\\([^)]*\))?[^,()]*)\s*,"
                )
                changed = True
                break
    return callers, where


def called_ops(files: dict[str, str]) -> list[tuple[str, int, str, str]]:
    """(file, line, op as called, caller) for every literal op name passed to a known caller."""
    callers, where = wrappers(files)
    compiled = [
        (
            ctype,
            cfunc,
            prefix,
            where.get((ctype, cfunc)),
            re.compile(r"\b" + ctype + r"\." + cfunc + r'\(\s*"((?:[^"\\]|\\.)*)"\s*[,)]'),
            re.compile(r"\bSelf\." + cfunc + r'\(\s*"((?:[^"\\]|\\.)*)"\s*[,)]'),
            f"{ctype}.{cfunc}",
        )
        for (ctype, cfunc), prefix in callers.items()
    ]
    out = []
    for path, text in files.items():
        if '"' not in text:
            continue
        for ctype, cfunc, prefix, decl_path, type_re, self_re, label in compiled:
            if ctype in text and cfunc in text:
                for m in type_re.finditer(text):
                    literal = m.group(1)
                    if "\\(" in literal:
                        continue  # an interpolated name: not a fixed op
                    line = text.count("\n", 0, m.start()) + 1
                    out.append((path, line, prefix + literal, label))
            if decl_path == path and "Self." in text and cfunc in text:
                for m in self_re.finditer(text):
                    literal = m.group(1)
                    if "\\(" in literal:
                        continue  # an interpolated name: not a fixed op
                    line = text.count("\n", 0, m.start()) + 1
                    out.append((path, line, prefix + literal, label))
    return out


_BASE_COMPILED = tuple(
    (
        ctype,
        cfunc,
        prefix,
        ctype.encode("ascii"),
        cfunc.encode("ascii"),
        re.compile(r"\b" + ctype + r"\." + cfunc + r'\(\s*"((?:[^"\\]|\\.)*)"\s*[,)]'),
        f"{ctype}.{cfunc}",
    )
    for (ctype, cfunc), prefix in BASE_CALLERS.items()
)
_PASS2_SPECS: list[tuple[str, str, str, str | None, bytes, bytes, re.Pattern[str], re.Pattern[str], str]] = []


def _decode_utf8_replace(raw: bytes) -> str:
    text = raw.decode("utf-8", errors="replace")
    return text.replace("\r\n", "\n").replace("\r", "\n") if "\r" in text else text


def _home_rules_pass1_chunk(
    chunk: list[tuple[str, str]],
) -> tuple[list[tuple[str, str, str, str, str, str]], list[tuple[str, int, str, str]], list[tuple[str, str]]]:
    candidates: list[tuple[str, str, str, str, str, str]] = []
    base_calls: list[tuple[str, int, str, str]] = []
    quoted_files: list[tuple[str, str]] = []
    for full, rel in chunk:
        with open(full, "rb") as f:
            raw = f.read()
        has_quote = b'"' in raw
        if has_quote:
            quoted_files.append((full, rel))
        want_cand = b"static" in raw and b"func" in raw and b"String" in raw
        want_base = has_quote and b"HomeRules" in raw and b"call" in raw
        if not want_cand and not want_base:
            continue
        text = _decode_utf8_replace(raw)
        if want_cand:
            func_matches = list(STATIC_FUNC_RE.finditer(text))
            if func_matches:
                type_matches = [(tm.start(), tm.group(1)) for tm in TYPE_RE.finditer(text)]
                t_idx = 0
                owner: str | None = None
                for m in func_matches:
                    pos = m.start()
                    while t_idx < len(type_matches) and type_matches[t_idx][0] < pos:
                        owner = type_matches[t_idx][1]
                        t_idx += 1
                    if owner:
                        candidates.append((rel, owner, m.group(1), m.group(2), text[m.end(): m.end() + 600], text))
        if want_base:
            for ctype, cfunc, prefix, _, _, type_re, label in _BASE_COMPILED:
                if ctype in text and cfunc in text:
                    for m in type_re.finditer(text):
                        literal = m.group(1)
                        if "\\(" in literal:
                            continue
                        line = text.count("\n", 0, m.start()) + 1
                        base_calls.append((rel, line, prefix + literal, label))
    return candidates, base_calls, quoted_files


def _home_rules_pass2_chunk(chunk: list[tuple[str, str]]) -> list[tuple[str, int, str, str]]:
    out: list[tuple[str, int, str, str]] = []
    specs = _PASS2_SPECS
    for full, rel in chunk:
        with open(full, "rb") as f:
            raw = f.read()
        matched_any = False
        for _, _, _, decl_path, ctype_b, cfunc_b, _, _, _ in specs:
            if (ctype_b in raw and cfunc_b in raw) or (decl_path == rel and b"Self." in raw and cfunc_b in raw):
                matched_any = True
                break
        if not matched_any:
            continue
        text = _decode_utf8_replace(raw)
        for ctype, cfunc, prefix, decl_path, _, _, type_re, self_re, label in specs:
            if ctype in text and cfunc in text:
                for m in type_re.finditer(text):
                    literal = m.group(1)
                    if "\\(" in literal:
                        continue
                    line = text.count("\n", 0, m.start()) + 1
                    out.append((rel, line, prefix + literal, label))
            if decl_path == rel and "Self." in text and cfunc in text:
                for m in self_re.finditer(text):
                    literal = m.group(1)
                    if "\\(" in literal:
                        continue
                    line = text.count("\n", 0, m.start()) + 1
                    out.append((rel, line, prefix + literal, label))
    return out


def _fast_called_ops(root: str) -> list[tuple[str, int, str, str]]:
    global _PASS2_SPECS
    work = _scandir_swift_files(root)

    workers = min(os.cpu_count() or 1, 8)
    can_fork = (
        len(work) >= 256
        and workers >= 2
        and threading.active_count() == 1
        and getattr(sys.modules.get(__name__), "_home_rules_pass1_chunk", None) is _home_rules_pass1_chunk
    )
    candidates: list[tuple[str, str, str, str, str, str]] = []
    calls: list[tuple[str, int, str, str]] = []
    quoted_files: list[tuple[str, str]] = []
    if can_fork:
        chunk_size = max(64, (len(work) + workers * 4 - 1) // (workers * 4))
        chunks = [work[i:i + chunk_size] for i in range(0, len(work), chunk_size)]
        try:
            ctx = multiprocessing.get_context("fork")
            with ctx.Pool(processes=workers) as pool:
                for c_part, b_part, q_part in pool.map(_home_rules_pass1_chunk, chunks):
                    candidates.extend(c_part)
                    calls.extend(b_part)
                    quoted_files.extend(q_part)
        except (OSError, ValueError):
            can_fork = False
            candidates, calls, quoted_files = _home_rules_pass1_chunk(work)
    else:
        candidates, calls, quoted_files = _home_rules_pass1_chunk(work)

    callers = dict(BASE_CALLERS)
    where: dict[tuple[str, str], str] = {}
    caller_res: dict[tuple[str, str], re.Pattern[str]] = {
        key: re.compile(r"\b" + key[0] + r"\." + key[1] + r"\(\s*([^,()]+(?:\\\([^)]*\))?[^,()]*)\s*,")
        for key in callers
    }
    changed = True
    while changed:
        changed = False
        for path, owner, func, param, body, text in candidates:
            if (owner, func) in callers:
                continue
            for key, cprefix in list(callers.items()):
                ctype, cfunc = key
                if ctype not in body or cfunc not in body:
                    continue
                call = caller_res[key].search(body)
                if not call:
                    continue
                own = prefix_of(call.group(1), param, text)
                if own is None:
                    continue
                new_key = (owner, func)
                callers[new_key] = cprefix + own
                where[new_key] = path
                caller_res[new_key] = re.compile(
                    r"\b" + owner + r"\." + func + r"\(\s*([^,()]+(?:\\\([^)]*\))?[^,()]*)\s*,"
                )
                changed = True
                break

    extra_specs = [
        (
            ctype,
            cfunc,
            prefix,
            where.get((ctype, cfunc)),
            ctype.encode("utf-8"),
            cfunc.encode("utf-8"),
            re.compile(r"\b" + ctype + r"\." + cfunc + r'\(\s*"((?:[^"\\]|\\.)*)"\s*[,)]'),
            re.compile(r"\bSelf\." + cfunc + r'\(\s*"((?:[^"\\]|\\.)*)"\s*[,)]'),
            f"{ctype}.{cfunc}",
        )
        for (ctype, cfunc), prefix in callers.items()
        if (ctype, cfunc) not in BASE_CALLERS
    ]
    if extra_specs and quoted_files:
        _PASS2_SPECS = extra_specs
        try:
            if (
                can_fork
                and len(quoted_files) >= 256
                and getattr(sys.modules.get(__name__), "_home_rules_pass2_chunk", None) is _home_rules_pass2_chunk
            ):
                chunk_size = max(64, (len(quoted_files) + workers * 4 - 1) // (workers * 4))
                chunks = [quoted_files[i:i + chunk_size] for i in range(0, len(quoted_files), chunk_size)]
                try:
                    ctx = multiprocessing.get_context("fork")
                    with ctx.Pool(processes=workers) as pool:
                        for part in pool.map(_home_rules_pass2_chunk, chunks):
                            calls.extend(part)
                except (OSError, ValueError):
                    calls.extend(_home_rules_pass2_chunk(quoted_files))
            else:
                calls.extend(_home_rules_pass2_chunk(quoted_files))
        finally:
            _PASS2_SPECS = []
    return calls


def check(root: str) -> int:
    ops = rust_ops(root)
    calls = _fast_called_ops(root)
    bad = [c for c in calls if c[2] not in ops]
    for path, line, op, caller in sorted(bad):
        print(f"{path}:{line}: {caller} calls home rules op {op!r}, which cmux-home-rules does not list "
              f"(ops.rs answers unknownOp; a debug build stops at it)")
    print(f"check-home-rules-ops: {len(calls)} calls, {len(ops)} ops, {len(bad)} unknown")
    return 1 if bad else 0


def self_test() -> int:
    """The #59517 shape fails, the #64336 shape passes."""
    rust = {"ops.rs": 'pub const AREAS: &[&str] = &[\n    "cloud",\n];\n',
            # #71195's shape: each op is `op("name", Cost)` in a `&[Op]` table.
            "cloud/mod.rs": 'pub const OPS: &[Op] = &[\n    // tabs\n    op("chiefs_tab", Derived),\n    op("list", Constant),\n];\n'}
    model = ('public struct HomeRules {\n    public static func call<In, Out>(_ op: String, _ input: In) throws -> Out {}\n}\n'
             'func f() { let _: X = try HomeRules.call("cloud.chiefs_tab", 1) }\n')
    engine = 'struct HomeEngineRules {\n    static func call<In, Out>(_ op: String, _ input: In) throws -> Out {\n        try HomeRules.call(op, input)\n    }\n}\n'
    bare = ('enum ChiefRules {\n    static func rule<In, Out>(_ op: String, _ input: In, else f: Out) -> Out {\n'
            '        return try HomeEngineRules.call(op, input)\n    }\n}\n'
            'func g() { ChiefRules.rule("chiefs_tab", 1, else: 2) }\n')
    fixed = bare.replace("HomeEngineRules.call(op, input)", "HomeEngineRules.call(area + op, input)").replace(
        "enum ChiefRules {\n", 'enum ChiefRules {\n    static let area = "cloud."\n')
    results = []
    for chief, want in ((bare, 1), (fixed, 0)):
        with tempfile.TemporaryDirectory() as root:
            for rel, body in rust.items():
                path = os.path.join(root, RULES, rel)
                os.makedirs(os.path.dirname(path), exist_ok=True)
                with open(path, "w") as f:
                    f.write(body)
            for rel, body in (("A/HomeRules.swift", model), ("B/Engine.swift", engine), ("C/Chief.swift", chief)):
                path = os.path.join(root, SWIFT, rel)
                os.makedirs(os.path.dirname(path), exist_ok=True)
                with open(path, "w") as f:
                    f.write(body)
            results.append(check(root) == want)
    print("check-home-rules-ops self-test:", "ok" if all(results) else f"FAILED {results}")
    return 0 if all(results) else 1


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", default=os.path.normpath(os.path.join(os.path.dirname(__file__), "..", "..")))
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        return self_test()
    return check(args.root)


if __name__ == "__main__":
    sys.exit(main())
