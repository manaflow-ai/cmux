#!/usr/bin/env python3
"""No `withLock` on a lock whose value is a closure (issue #40144).

`Mutex.withLock` (CmuxNextCompat's, CmuxDeviceHub's, `Synchronization.Mutex`) and
`OSAllocatedUnfairLock.withLock` hand their body the value `inout` at the generic
abstraction. When the value is a function type, an optional one, or a tuple holding
one, Swift converts the stored closure to the body's form and writes the converted
closure back: every `withLock` wraps the stored handler in two more reabstraction
thunks, in Debug and Release alike. The main-thread watchdog read its `onStall`
handler that way once per stall; after ~37,000 stalls one call recursed 74,661
frames deep and overflowed the main thread's stack (cmux-next nightly 85b0999).

A struct or an array holding the closure is a nominal type and is not converted, so
it does not grow. Read a closure with `load()` and write it with `store(_:)`
(CmuxNextCompat's Mutex), or keep it in a small struct.

Scans every `Sources/` directory under the given roots (default: Packages/). A
reviewed exception carries `// closure-mutex-allow: <reason>` on the line or the
comment line directly above. Exit 1 with one line per finding.

Usage: check-closure-mutex.py [ROOT ...]
"""
import multiprocessing
import os
import re
import sys
import threading

LOCKS = r"(?:(?:\w+\.)?(?:Mutex|OSAllocatedUnfairLock))"
ALLOW = re.compile(r"//\s*closure-mutex-allow:\s*\S")
COMMENT_ONLY = re.compile(r"^\s*(//|\*|/\*)")
# `typealias Sink = @Sendable (Int) -> Void` (may wrap across lines).
TYPEALIAS_DECL = re.compile(r"\btypealias\s+(\w+)(?:<[^>]*>)?\s*=")
SCOPE_DECL = re.compile(r"\b(?:struct|class|enum|actor|extension)\s+([A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*)")
NOMINAL = re.compile(r"\b(?:struct|class|enum|actor|protocol)\s+(\w+)")


def strip_line_comment(line):
    """`line` without any trailing `//` comment outside double-quoted strings."""
    in_string = False
    escaped = False
    i = 0
    while i < len(line):
        ch = line[i]
        if escaped:
            escaped = False
        elif ch == "\\" and in_string:
            escaped = True
        elif ch == '"':
            in_string = not in_string
        elif not in_string and ch == "/" and line.startswith("//", i):
            return line[:i]
        i += 1
    return line


def balanced_argument(text, start, open_ch, close_ch):
    """The text between `open_ch` at `start` and its matching `close_ch` (a `->` is not a closer)."""
    depth = 0
    i = start
    while i < len(text):
        ch = text[i]
        if ch == "-" and text.startswith("->", i):
            i += 2
            continue
        if ch == "/" and text.startswith("//", i):
            nl = text.find("\n", i)
            i = len(text) if nl < 0 else nl + 1
            continue
        if ch in "<([":
            depth += 1
        elif ch in ">)]":
            depth -= 1
            if depth == 0 and ch == close_ch:
                return text[start + 1:i]
        i += 1
    return None


def generic_argument(text, start):
    """The text between the `<` at `start` and its matching `>` (a `->` is not a closer)."""
    return balanced_argument(text, start, "<", ">")


def strip_outer(type_text):
    """`type_text` without attributes, a trailing `?`/`!`, `Optional<...>`, and redundant outer parentheses."""
    t = type_text.strip()
    while True:
        before = t
        t = re.sub(r"^(?:@\w+(?:\([^)]*\))?\s+)+", "", t).strip()
        if t.endswith("?") or t.endswith("!"):
            t = t[:-1].strip()
        if t.startswith("Optional<") and t.endswith(">"):
            inner = generic_argument(t, len("Optional"))
            if inner is not None and len("Optional<") + len(inner) + 1 == len(t):
                t = inner.strip()
        if t.startswith("(") and t.endswith(")") and matching_paren(t, 0) == len(t) - 1:
            inner = t[1:-1]
            if top_level_split(inner, ",") == [inner] and not re.match(r"^\s*\w+\s*:", inner):
                t = inner.strip()
        if t == before:
            return t


def matching_paren(text, start):
    depth = 0
    for i in range(start, len(text)):
        if text[i] in "([<":
            depth += 1
        elif text[i] in ")]>" and not (text[i] == ">" and i > 0 and text[i - 1] == "-"):
            depth -= 1
            if depth == 0:
                return i
    return -1


def top_level_split(text, sep):
    parts, depth, last = [], 0, 0
    i = 0
    while i < len(text):
        ch = text[i]
        if ch == "-" and text.startswith("->", i):
            i += 2
            continue
        if ch in "([<":
            depth += 1
        elif ch in ")]>":
            depth -= 1
        elif ch == sep and depth == 0:
            parts.append(text[last:i])
            last = i + 1
        i += 1
    parts.append(text[last:])
    return parts


def is_top_level_function(t):
    """True when `t` (stripped) is a function type: a `(...)` parameter list followed by `->`."""
    if not t.startswith("("):
        return False
    close = matching_paren(t, 0)
    if close < 0:
        return False
    rest = t[close + 1:].strip()
    rest = re.sub(r"^(?:async\s+)?(?:throws(?:\([^)]*\))?\s+)?(?:rethrows\s+)?", "", rest)
    return rest.startswith("->")


def converts(type_text, aliases, qualified_aliases=frozenset(), local_aliases=frozenset()):
    """True when a lock holding `type_text` re-wraps it on every `withLock`: a function type, an optional
    one, a function typealias (qualified or unqualified), or a tuple with such an element."""
    t = strip_outer(type_text)
    if t in aliases or t in qualified_aliases:
        return True
    if t.startswith("Self.") and t[5:] in local_aliases:
        return True
    if "." in t:
        tail = t.rsplit(".", 1)[-1]
        if tail in aliases:
            return True
    if is_top_level_function(t):
        return True
    if t.startswith("(") and matching_paren(t, 0) == len(t) - 1:
        elements = top_level_split(t[1:-1], ",")
        if len(elements) > 1:
            for element in elements:
                element = re.sub(r"^\s*\w+\s*:", "", element)
                if converts(element, aliases, qualified_aliases, local_aliases):
                    return True
    return False


def inferred_converts(init_text, aliases, qualified_aliases=frozenset(), local_aliases=frozenset()):
    """True when a lock's initializer without `<...>` infers a closure or tuple-with-closure state."""
    t = init_text.strip()
    t = re.sub(r"^(?:initialState|uncheckedState)\s*:\s*", "", t).strip()
    if t.startswith("{"):
        return True
    # `nil as EventHandler?` or `({ ... } as @Sendable () -> Void)`
    as_match = re.search(r"\bas\s+(.+)$", t, re.DOTALL)
    if as_match and converts(as_match.group(1), aliases, qualified_aliases, local_aliases):
        return True
    if t.startswith("(") and matching_paren(t, 0) == len(t) - 1:
        elements = top_level_split(t[1:-1], ",")
        if len(elements) > 1:
            for element in elements:
                element = re.sub(r"^\s*\w+\s*:", "", element)
                if inferred_converts(element, aliases, qualified_aliases, local_aliases):
                    return True
    return False


def file_typealiases(text):
    """List of `(enclosing_types_tuple, alias_name, rhs_text)` declared in `text`."""
    if "typealias" not in text:
        return []
    results = []
    lines = text.split("\n")
    brace_depth = 0
    scope_stack = []  # list of (brace_depth_entered, type_name)
    pending_scope = None
    i = 0
    while i < len(lines):
        code = strip_line_comment(lines[i])
        scope_match = SCOPE_DECL.search(code)
        if scope_match:
            pending_scope = scope_match.group(1)
        decl = TYPEALIAS_DECL.search(code)
        if decl:
            name = decl.group(1)
            rhs_parts = [code[decl.end():].strip()]
            j = i
            # Join continuation lines while parens/angles are unclosed or RHS is empty.
            while j + 1 < len(lines):
                joined = " ".join(rhs_parts).strip()
                depth = 0
                k = 0
                while k < len(joined):
                    if joined[k] == "-" and joined.startswith("->", k):
                        k += 2
                        continue
                    if joined[k] in "([<":
                        depth += 1
                    elif joined[k] in ")]>":
                        depth -= 1
                    k += 1
                if joined and depth <= 0 and not joined.endswith(("->", ",")):
                    break
                j += 1
                rhs_parts.append(strip_line_comment(lines[j]).strip())
            rhs = " ".join(rhs_parts).strip()
            enclosing = tuple(part for _, scope in scope_stack for part in scope.split("."))
            results.append((enclosing, name, rhs))
        for ch in code:
            if ch == "{":
                brace_depth += 1
                if pending_scope is not None:
                    scope_stack.append((brace_depth, pending_scope))
                    pending_scope = None
            elif ch == "}":
                while scope_stack and scope_stack[-1][0] >= brace_depth:
                    scope_stack.pop()
                brace_depth = max(0, brace_depth - 1)
        if "{" not in code and scope_match is None and code.strip():
            pending_scope = None
        i += 1
    return results


def resolve_aliases(texts, extra_nominal=frozenset()):
    """Returns `(shared_unqualified, qualified, per_file_local)` function typealias sets."""
    per_file_decls = {path: (file_typealiases(text) if "typealias" in text else []) for path, text in texts.items()}
    nominal = set(extra_nominal)
    for text in texts.values():
        nominal.update(NOMINAL.findall(text))
    per_file_local = {path: set() for path in texts}
    qualified = set()
    unqualified_declared = set()
    for _ in range(6):
        changed = False
        shared = unqualified_declared - nominal
        for path, decls in per_file_decls.items():
            local = per_file_local[path]
            for enclosing, name, rhs in decls:
                if converts(rhs, shared | local, qualified, local):
                    if name not in local:
                        local.add(name)
                        changed = True
                    if name not in unqualified_declared:
                        unqualified_declared.add(name)
                        changed = True
                    for idx in range(len(enclosing)):
                        qname = ".".join(enclosing[idx:] + (name,))
                        if qname not in qualified:
                            qualified.add(qname)
                            changed = True
        if not changed:
            break
    non_function_aliases = set()
    per_file_non_function = {path: set() for path in texts}
    for path, decls in per_file_decls.items():
        local = per_file_local[path]
        for _, name, _ in decls:
            if name not in local:
                non_function_aliases.add(name)
                per_file_non_function[path].add(name)
    return unqualified_declared - nominal - non_function_aliases, qualified, per_file_local, per_file_non_function


_LOCK_DECL = re.compile(r"\b(?:let|var)\s+(\w+)\s*(?::\s*" + LOCKS + r"\s*(?=<)|=\s*" + LOCKS + r"\s*(?=[<(]))")


def closure_locks(text, aliases, qualified_aliases=frozenset(), local_aliases=frozenset()):
    """{property name: declaration line number} of the locks in `text` that hold a closure."""
    if "Mutex" not in text and "OSAllocatedUnfairLock" not in text:
        return {}
    found = {}
    for match in _LOCK_DECL.finditer(text):
        delim = text[match.end()]
        if delim == "<":
            argument = generic_argument(text, match.end())
            if argument is not None and converts(argument, aliases, qualified_aliases, local_aliases):
                found[match.group(1)] = text.count("\n", 0, match.start()) + 1
        elif delim == "(":
            argument = balanced_argument(text, match.end(), "(", ")")
            if argument is not None and inferred_converts(argument, aliases, qualified_aliases, local_aliases):
                found[match.group(1)] = text.count("\n", 0, match.start()) + 1
    return found


def allowed(lines, index):
    if ALLOW.search(lines[index]):
        return True
    j = index - 1
    while j >= 0 and COMMENT_ONLY.match(lines[j]):
        if ALLOW.search(lines[j]):
            return True
        j -= 1
    return False


_NOMINAL_B = re.compile(rb"\b(?:struct|class|enum|actor|protocol)\s+(\w+)")


def _scan_closure_chunk(paths):
    decls_map = {}
    nominals = set()
    lock_texts = {}
    for path in paths:
        with open(path, "rb") as handle:
            raw_b = handle.read()
        has_alias = b"typealias" in raw_b
        has_lock = b"Mutex" in raw_b or b"OSAllocatedUnfairLock" in raw_b
        if has_alias or has_lock:
            text = raw_b.decode("utf-8")
            if "\r" in text:
                text = text.replace("\r\n", "\n").replace("\r", "\n")
            if has_alias:
                decls_map[path] = file_typealiases(text)
            nominals.update(NOMINAL.findall(text))
            if has_lock:
                lock_texts[path] = text
        else:
            if (
                b"struct" in raw_b
                or b"class" in raw_b
                or b"enum" in raw_b
                or b"actor" in raw_b
                or b"protocol" in raw_b
            ):
                if raw_b.isascii():
                    for m in _NOMINAL_B.findall(raw_b):
                        nominals.add(m.decode("ascii"))
                else:
                    nominals.update(NOMINAL.findall(raw_b.decode("utf-8")))
    return decls_map, nominals, lock_texts


def _resolve_from_decls(per_file_decls, nominal, all_paths):
    per_file_local = {path: set() for path in all_paths}
    qualified = set()
    unqualified_declared = set()
    for _ in range(6):
        changed = False
        shared = unqualified_declared - nominal
        for path, decls in per_file_decls.items():
            local = per_file_local[path]
            for enclosing, name, rhs in decls:
                if converts(rhs, shared | local, qualified, local):
                    if name not in local:
                        local.add(name)
                        changed = True
                    if name not in unqualified_declared:
                        unqualified_declared.add(name)
                        changed = True
                    for idx in range(len(enclosing)):
                        qname = ".".join(enclosing[idx:] + (name,))
                        if qname not in qualified:
                            qualified.add(qname)
                            changed = True
        if not changed:
            break
    non_function_aliases = set()
    per_file_non_function = {path: set() for path in all_paths}
    for path, decls in per_file_decls.items():
        local = per_file_local[path]
        for _, name, _ in decls:
            if name not in local:
                non_function_aliases.add(name)
                per_file_non_function[path].add(name)
    return unqualified_declared - nominal - non_function_aliases, qualified, per_file_local, per_file_non_function


def check(roots):
    paths = []
    skip_dirs = frozenset({".build", ".git", "Tests", "UITests"})
    for root in roots:
        if not os.path.isdir(root):
            continue
        root_norm = os.fspath(root)
        init_in_sources = (os.sep + "Sources" + os.sep in root_norm + os.sep) and (os.sep + ".build" not in root_norm)
        stack = [(root_norm, init_in_sources)]
        while stack:
            cur, in_sources = stack.pop()
            try:
                with os.scandir(cur) as it:
                    entries = list(it)
            except OSError:
                continue
            subdirs, swifts = [], []
            for entry in entries:
                name = entry.name
                try:
                    if entry.is_dir(follow_symlinks=False):
                        if name not in skip_dirs:
                            subdirs.append((entry.path, in_sources or name == "Sources"))
                    elif in_sources and name.endswith(".swift"):
                        swifts.append(entry.path)
                except OSError:
                    pass
            if swifts:
                swifts.sort()
                paths.extend(swifts)
            stack.extend(reversed(subdirs))
    per_file_decls = {}
    nominal = set()
    lock_texts = {}
    if (
        len(paths) >= 256
        and sys.modules.get(__name__) is not None
        and len(threading.enumerate()) == 1
    ):
        workers = min(os.cpu_count() or 1, 8)
        if workers > 1:
            try:
                ctx = multiprocessing.get_context("fork")
                batch = max(64, len(paths) // (workers * 4))
                chunks = [paths[i:i + batch] for i in range(0, len(paths), batch)]
                with ctx.Pool(processes=workers) as pool:
                    parts = pool.map(_scan_closure_chunk, chunks)
                    pool.close()
                    pool.join()
                for d_map, noms, l_texts in parts:
                    per_file_decls.update(d_map)
                    nominal.update(noms)
                    lock_texts.update(l_texts)
            except (OSError, ValueError):
                per_file_decls, nominal, lock_texts = _scan_closure_chunk(paths)
        else:
            per_file_decls, nominal, lock_texts = _scan_closure_chunk(paths)
    else:
        per_file_decls, nominal, lock_texts = _scan_closure_chunk(paths)
    shared_aliases, qualified_aliases, per_file_local, per_file_non_function = _resolve_from_decls(
        per_file_decls, nominal, lock_texts.keys() | per_file_decls.keys()
    )
    findings = []
    for path in paths:
        text = lock_texts.get(path)
        if text is None:
            continue
        local = per_file_local[path]
        aliases = (shared_aliases - set(NOMINAL.findall(text)) - per_file_non_function[path]) | local
        locks = closure_locks(text, aliases, qualified_aliases, local)
        if not locks:
            continue
        lines = text.split("\n")
        use = re.compile(r"\b(" + "|".join(map(re.escape, locks)) + r")\s*\.\s*withLock(?:IfAvailable)?(?:Unchecked)?\b")
        for index, line in enumerate(lines):
            if COMMENT_ONLY.match(line):
                continue
            match = use.search(line)
            if match and not allowed(lines, index):
                findings.append(f"{path}:{index + 1}: `{match.group(1)}.withLock` on a lock holding a closure re-wraps "
                                f"it on every call (#40144); use `{match.group(1)}.load()` / `.store(_:)`, or keep the "
                                "closure in a struct")
    return findings


def main(argv):
    here = os.path.dirname(os.path.abspath(__file__))
    repo = os.path.normpath(os.path.join(here, "..", ".."))
    default_roots = [p for p in (os.path.join(repo, "Packages"), os.path.join(repo, "cmux-next-ios")) if os.path.isdir(p)]
    roots = argv[1:] or default_roots
    findings = check(roots)
    for line in findings:
        print(f"closure-mutex: {line}")
    if findings:
        print(f"check-closure-mutex: {len(findings)} violation(s).")
        return 1
    print("check-closure-mutex: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
