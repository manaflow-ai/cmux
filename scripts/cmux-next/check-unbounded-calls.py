#!/usr/bin/env python3
"""check-unbounded-calls.py: refuse a new call in acpmux's daemon code that can block forever.

A watchdog finds a call with no bound only after it has hung, and the restart it does fixes nothing: the next pass
makes the same call. This finds the call at review. Every subprocess, network, lock and wait call has a bound written
at the call: every call has a deadline and an answer.

What counts as unbounded, per language:

  Python  subprocess.run/call/check_call/check_output/getoutput/getstatusoutput with no timeout=;
          Popen.communicate()/.wait() and Thread/Process .join() with no timeout; Event/Condition/Lock .wait()
          and .acquire() with no timeout (blocking=False passes); a bare queue .get() (or block=True with no
          timeout); urllib urlopen, requests.*, http.client.HTTP(S)Connection,
          socket.create_connection with no timeout; fcntl.flock/lockf without LOCK_NB; os.waitpid(pid, 0);
          select.select / selectors .select() with no timeout; time.sleep is not a hang and passes.
  Go      exec.Command (use exec.CommandContext with a deadline); http.Get/Post/Head/PostForm and
          http.DefaultClient (no Timeout); &http.Client{...} with no Timeout field; net.Dial (use
          net.DialTimeout or a Dialer with a Timeout/Context).
  Rust    std::process::Command ...output()/.status()/.wait() on a line with no timeout in reach;
          TcpStream::connect or UnixStream::connect (a full accept backlog waits on either); reqwest::get /
          reqwest::Client::new() (use a builder with .timeout(...)); ureq::get/post without .timeout.

A call that is bounded some other way says so on its line (or the line above) with `# bounded: WHY` (`// bounded:
WHY` in Go and Rust): the reason is required and is read by review. The bounded helpers themselves
(cmux-deadline in Rust; tokio::time::timeout around a child with kill_on_drop) are the route for new code.

Ratchet: RATCHET (JSON beside the caller's tree) records today's count per file and rule; a file that holds more
than its ratchet fails, naming each call with file:line. Counts only go down: `--write` lowers the ratchet to the
tree's counts and never raises one (pass --allow-raise to seed a new tree).

  python3 -I scripts/cmux-next/check-unbounded-calls.py --root . \
      --ratchet scripts/cmux-next/unbounded-calls-ratchet.json cmux-tui/crates/acpmux/src
  ... --write ...    lower the ratchet after a conversion
  ... --list ...     every finding, file:line

Exit 0: no file over its ratchet; 1: at least one; 2: usage. Standard library only, Python 3.9+.
"""
from __future__ import annotations

import argparse
import ast
import json
import os
import re
import sys
from pathlib import Path

SCHEMA = "unbounded-calls-ratchet/v1"
WAIVER = re.compile(r"(#|//)\s*bounded:\s*\S")
SKIP_PARTS = {"__pycache__", "node_modules", "vendor", "target", ".git", "testdata", "fixtures"}

# ---------------------------------------------------------------------------------------------------------- Python

SUBPROCESS_FUNCS = {"run", "call", "check_call", "check_output"}
REQUESTS_FUNCS = {"get", "post", "put", "patch", "delete", "head", "options", "request"}


def _dotted(node: ast.AST) -> str:
    parts = []
    while isinstance(node, ast.Attribute):
        parts.append(node.attr)
        node = node.value
    if isinstance(node, ast.Name):
        parts.append(node.id)
    elif isinstance(node, ast.Call):
        parts.append(_dotted(node.func) + "()")
    return ".".join(reversed(parts))


def _kw(call: ast.Call, name: str) -> ast.keyword | None:
    for k in call.keywords:
        if k.arg == name:
            return k
    return None


def _has_star_kwargs(call: ast.Call) -> bool:
    return any(k.arg is None for k in call.keywords)


def _is_none(node: ast.AST | None) -> bool:
    return isinstance(node, ast.Constant) and node.value is None


def _is_false(node: ast.AST | None) -> bool:
    return isinstance(node, ast.Constant) and node.value is False


def _timeout_given(call: ast.Call, positional_index: int | None = None) -> bool:
    """A timeout= keyword that is not None, or a positional arg at POSITIONAL_INDEX that is not None, or **kwargs."""
    k = _kw(call, "timeout")
    if k is not None:
        return not _is_none(k.value)
    if positional_index is not None and len(call.args) > positional_index:
        return not _is_none(call.args[positional_index])
    return _has_star_kwargs(call)


def python_findings(src: str) -> list[tuple[int, str, str]]:
    """(line, rule, text) for each unbounded call in SRC."""
    try:
        tree = ast.parse(src)
    except SyntaxError:
        return []
    imports: dict[str, str] = {}  # local name -> module.func for `from X import Y`
    modules: dict[str, str] = {}  # local alias -> module
    for node in ast.walk(tree):
        if isinstance(node, ast.ImportFrom) and node.module:
            for a in node.names:
                imports[a.asname or a.name] = f"{node.module}.{a.name}"
        elif isinstance(node, ast.Import):
            for a in node.names:
                # `import a.b` binds `a` (the package); `import a.b as c` binds `c` to a.b
                if a.asname:
                    modules[a.asname] = a.name
                else:
                    modules[a.name.split(".")[0]] = a.name.split(".")[0]
    out: list[tuple[int, str, str]] = []

    def add(node: ast.AST, rule: str) -> None:
        out.append((node.lineno, rule, ""))

    for node in ast.walk(tree):
        if not isinstance(node, ast.Call):
            continue
        name = _dotted(node.func)
        head, _, last = name.rpartition(".")
        resolved = imports.get(name, "")
        if head and head.split(".")[0] in modules:
            head = modules[head.split(".")[0]] + head[len(head.split(".")[0]):]
        full = f"{head}.{last}" if head else (resolved or last)
        n_args = len(node.args)
        # subprocess
        if full in {f"subprocess.{f}" for f in SUBPROCESS_FUNCS}:
            if not _timeout_given(node):
                add(node, "py-subprocess-no-timeout")
            continue
        if full in {"subprocess.getoutput", "subprocess.getstatusoutput", "os.system", "os.popen"}:
            add(node, "py-subprocess-no-timeout")
            continue
        # network
        if full in {"urllib.request.urlopen", "urllib2.urlopen"} or (last == "urlopen" and not head):
            if resolved.endswith("urlopen") or full.endswith("urlopen"):
                if not _timeout_given(node, 2):
                    add(node, "py-network-no-timeout")
                continue
        if head in {"requests", "requests.api", "httpx"} and last in REQUESTS_FUNCS:
            if not _timeout_given(node):
                add(node, "py-network-no-timeout")
            continue
        if full in {"http.client.HTTPConnection", "http.client.HTTPSConnection"} or resolved in {
                "http.client.HTTPConnection", "http.client.HTTPSConnection"}:
            if not _timeout_given(node, 2 if last == "HTTPConnection" or resolved.endswith("HTTPConnection") else 3):
                add(node, "py-network-no-timeout")
            continue
        if full == "socket.create_connection" or resolved == "socket.create_connection":
            if not _timeout_given(node, 1):
                add(node, "py-network-no-timeout")
            continue
        # locks
        if full in {"fcntl.flock", "fcntl.lockf"} or resolved in {"fcntl.flock", "fcntl.lockf"}:
            flags = ast.unparse(node.args[1]) if n_args > 1 and hasattr(ast, "unparse") else ""
            if "LOCK_UN" not in flags and "LOCK_NB" not in flags:
                add(node, "py-lock-blocking")
            continue
        if full == "os.waitpid":
            if n_args > 1 and isinstance(node.args[1], ast.Constant) and node.args[1].value == 0:
                add(node, "py-wait-no-timeout")
            continue
        if full == "select.select":
            if n_args < 4 and _kw(node, "timeout") is None:
                add(node, "py-wait-no-timeout")
            continue
        if not head:
            continue
        # methods on an object: the zero-argument blocking forms
        if last in {"communicate"}:
            if n_args < 2 and _kw(node, "timeout") is None and not _has_star_kwargs(node):
                add(node, "py-wait-no-timeout")
        elif last in {"wait", "join"}:
            # str.join(x) and os.path.join(a, b) take arguments; a bare .join()/.wait() blocks until done.
            if n_args == 0 and not node.keywords:
                add(node, "py-wait-no-timeout")
            elif last == "wait" and n_args == 0 and _is_none(getattr(_kw(node, "timeout"), "value", 0)):
                add(node, "py-wait-no-timeout")
        elif last == "acquire":
            if n_args == 0 and not node.keywords:
                add(node, "py-lock-blocking")
            elif _kw(node, "blocking") is not None and _is_false(_kw(node, "blocking").value):
                pass
            elif _kw(node, "timeout") is None and n_args < 2 and not (n_args == 1 and _is_false(node.args[0])):
                add(node, "py-lock-blocking")
        elif last == "get" and n_args == 0 and not node.keywords:
            # dict.get and os.environ.get need a key; a bare .get() is a blocking queue read.
            add(node, "py-wait-no-timeout")
        elif last in {"get", "put"} and _looks_like_queue(head) and _kw(node, "block") is not None \
                and not _is_false(_kw(node, "block").value) and _kw(node, "timeout") is None:
            add(node, "py-wait-no-timeout")
        elif last == "select" and head.split(".")[-1] in {"sel", "selector", "selectors"} and n_args == 0 \
                and _kw(node, "timeout") is None:
            add(node, "py-wait-no-timeout")
    return out


def _looks_like_queue(head: str) -> bool:
    tail = head.split(".")[-1].lower()
    return tail in {"q", "queue", "inbox", "jobs", "work", "results", "tasks"} or tail.endswith("_q") \
        or tail.endswith("_queue") or tail.endswith("queue")


# ---------------------------------------------------------------------------------------------------------- Go

GO_RULES = [
    ("go-exec-no-context", re.compile(r"\bexec\.Command\(")),
    ("go-network-no-timeout", re.compile(r"\bhttp\.(Get|Post|Head|PostForm)\(|\bhttp\.DefaultClient\b")),
    ("go-network-no-timeout", re.compile(r"\bnet\.Dial\(")),
]
GO_CLIENT = re.compile(r"&?http\.Client\{")


def go_findings(src: str) -> list[tuple[int, str, str]]:
    out = []
    lines = src.splitlines()
    for i, line in enumerate(lines, 1):
        code = line.split("//", 1)[0] if "://" not in line else line
        for rule, rx in GO_RULES:
            if rx.search(code):
                above = "\n".join(lines[max(0, i - 30):i])
                if rule == "go-network-no-timeout" and ".Do(" in code and "WithContext(" in above:
                    continue  # the request carries a context: its deadline bounds the call
                out.append((i, rule, ""))
        m = GO_CLIENT.search(code)
        if m:
            # the literal's body: up to the matching brace, at most 20 lines
            depth, body = 0, ""
            for j in range(i - 1, min(len(lines), i + 19)):
                seg = lines[j] if j != i - 1 else lines[j][m.start():]
                body += seg + "\n"
                depth += seg.count("{") - seg.count("}")
                if depth <= 0:
                    break
            if "Timeout" not in body:
                out.append((i, "go-network-no-timeout", ""))
    return out


# ---------------------------------------------------------------------------------------------------------- Rust

RUST_TIMEOUT_NEAR = re.compile(r"timeout|deadline|Deadline|wait_timeout|bounded", re.I)
RUST_RULES = [
    ("rs-network-no-timeout", re.compile(r"\bTcpStream::connect\(|\bUnixStream::connect\(")),
    ("rs-network-no-timeout", re.compile(r"\breqwest::(blocking::)?get\(|\breqwest::(blocking::)?Client::new\(\)")),
    ("rs-network-no-timeout", re.compile(r"\bureq::(get|post|put|delete|request)\(")),
]
RUST_PROC_END = re.compile(r"\.(output|status|wait|wait_with_output)\(\)")


def rust_findings(src: str) -> list[tuple[int, str, str]]:
    out = []
    lines = src.splitlines()
    in_test = False
    uses_command = "Command" in src
    for i, line in enumerate(lines, 1):
        code = line.split("//", 1)[0] if "://" not in line else line
        if re.match(r"\s*#\[cfg\(test\)\]", line):
            in_test = True  # the rest of the file is the test module, by convention
        if in_test:
            continue
        window = "\n".join(lines[max(0, i - 4):i])  # this line and the three before it
        for rule, rx in RUST_RULES:
            if rx.search(code) and not RUST_TIMEOUT_NEAR.search(window):
                out.append((i, rule, ""))
        if uses_command and RUST_PROC_END.search(code) and not RUST_TIMEOUT_NEAR.search(window):
            # only a process: the statement (this line and the 6 before) names a Command or a Child
            stmt = "\n".join(lines[max(0, i - 7):i])
            if re.search(r"Command::new|\bchild\b|\.spawn\(\)", stmt):
                out.append((i, "rs-process-no-timeout", ""))
    return out


# ---------------------------------------------------------------------------------------------------------- tree

def language(path: Path) -> str | None:
    if path.suffix == ".py":
        return "py"
    if path.suffix == ".go":
        return None if path.name.endswith("_test.go") else "go"
    if path.suffix == ".rs":
        return "rs"
    if path.suffix == "" and path.is_file():
        try:
            with path.open("rb") as f:
                first = f.readline(200)
        except OSError:
            return None
        if first.startswith(b"#!") and b"python" in first:
            return "py"
    return None


def is_test(path: Path) -> bool:
    n = path.name
    return (n.startswith("test_") or n.endswith(("_test.py", "_test.go", "_tests.rs", "_test.rs", "tests.rs"))
            or n == "conftest.py" or n.startswith("bench_")
            or "tests" in path.parts or "test" in path.parts or "benches" in path.parts)


def files_under(paths: list[Path]) -> list[Path]:
    out = []
    for p in paths:
        if p.is_file():
            out.append(p)
            continue
        if SKIP_PARTS & set(p.parts) or not p.is_dir():
            continue
        found: list[Path] = []
        stack = [os.fspath(p)]
        while stack:
            cur = stack.pop()
            try:
                with os.scandir(cur) as it:
                    for entry in it:
                        name = entry.name
                        if name in SKIP_PARTS:
                            continue
                        try:
                            if entry.is_symlink():
                                continue
                            if entry.is_dir(follow_symlinks=False):
                                stack.append(entry.path)
                            elif entry.is_file(follow_symlinks=False):
                                found.append(Path(entry.path))
                        except OSError:
                            pass
            except OSError:
                pass
        found.sort()
        out.extend(found)
    return out


def scan(root: Path, paths: list[Path]) -> dict[str, list[tuple[int, str]]]:
    """{repo-relative path: [(line, rule)]} for every non-test source file under PATHS."""
    found: dict[str, list[tuple[int, str]]] = {}
    for f in files_under(paths):
        lang = language(f)
        if lang is None or is_test(f):
            continue
        try:
            src = f.read_text(errors="replace")
        except OSError:
            continue
        hits = {"py": python_findings, "go": go_findings, "rs": rust_findings}[lang](src)
        if not hits:
            continue
        lines = src.splitlines()
        kept = []
        for line, rule, _ in hits:
            here = lines[line - 1] if 0 < line <= len(lines) else ""
            above = lines[line - 2] if line >= 2 else ""
            if WAIVER.search(here) or WAIVER.search(above):
                continue
            kept.append((line, rule))
        if kept:
            rel = f.resolve().relative_to(root.resolve()).as_posix()
            found[rel] = sorted(kept)
    return found


def counts(found: dict[str, list[tuple[int, str]]]) -> dict[str, dict[str, int]]:
    out: dict[str, dict[str, int]] = {}
    for rel, hits in found.items():
        c: dict[str, int] = {}
        for _, rule in hits:
            c[rule] = c.get(rule, 0) + 1
        out[rel] = dict(sorted(c.items()))
    return dict(sorted(out.items()))


def load_ratchet(path: Path) -> dict[str, dict[str, int]]:
    if not path.exists():
        return {}
    data = json.loads(path.read_text())
    return data.get("files", {})


def over(found: dict[str, list[tuple[int, str]]], ratchet: dict[str, dict[str, int]]) -> list[str]:
    msgs = []
    for rel, c in counts(found).items():
        allowed = ratchet.get(rel, {})
        for rule, n in c.items():
            if n > allowed.get(rule, 0):
                where = ", ".join(str(line) for line, r in found[rel] if r == rule)
                msgs.append(f"{rel}: {n} {rule}, ratchet {allowed.get(rule, 0)} (lines {where}): give the call a "
                            f"bound (bounded_run.run / timeout= / CommandContext / tokio::time::timeout) or say "
                            f"why it cannot hang with a `bounded: WHY` comment")
    return msgs


def write_ratchet(path: Path, found, old, allow_raise: bool, scope: set[str] | None = None) -> dict:
    new = counts(found)
    if not allow_raise:
        merged: dict[str, dict[str, int]] = {}
        for rel in set(new) | set(old):
            if scope is not None and rel not in scope:
                if rel in old:
                    merged[rel] = old[rel]
                continue
            rules = {r: min(n, old.get(rel, {}).get(r, 0)) for r, n in new.get(rel, {}).items()}
            rules = {r: n for r, n in rules.items() if n > 0}
            if rules:
                merged[rel] = dict(sorted(rules.items()))
        new = dict(sorted(merged.items()))
    total = sum(sum(c.values()) for c in new.values())
    by_rule: dict[str, int] = {}
    for c in new.values():
        for r, n in c.items():
            by_rule[r] = by_rule.get(r, 0) + n
    data = {"schema": SCHEMA, "total": total, "by_rule": dict(sorted(by_rule.items())), "files": new}
    path.write_text(json.dumps(data, indent=1, sort_keys=False) + "\n")
    return data


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    ap.add_argument("paths", nargs="+", type=Path)
    ap.add_argument("--root", type=Path, default=Path("."))
    ap.add_argument("--ratchet", type=Path)
    ap.add_argument("--write", action="store_true", help="lower the ratchet to the tree's counts")
    ap.add_argument("--allow-raise", action="store_true", help="with --write: seed or raise (a new tree only)")
    ap.add_argument("--list", action="store_true", help="print every finding as file:line rule")
    a = ap.parse_args(argv)
    found = scan(a.root, a.paths)
    if a.list:
        for rel, hits in found.items():
            for line, rule in hits:
                print(f"{rel}:{line}: {rule}")
        print(f"{sum(len(h) for h in found.values())} findings in {len(found)} files", file=sys.stderr)
        return 0
    if not a.ratchet:
        ap.error("--ratchet is required unless --list")
    old = load_ratchet(a.ratchet)
    if a.write:
        data = write_ratchet(a.ratchet, found, old, a.allow_raise)
        print(f"ratchet: {data['total']} unbounded calls in {len(data['files'])} files -> {a.ratchet}")
        return 0
    msgs = over(found, old)
    for m in msgs:
        print(m)
    total = sum(len(h) for h in found.values())
    print(f"unbounded calls: {total} found, ratchet {sum(sum(c.values()) for c in old.values())}; "
          f"{len(msgs)} over", file=sys.stderr)
    return 1 if msgs else 0


if __name__ == "__main__":
    sys.exit(main())
