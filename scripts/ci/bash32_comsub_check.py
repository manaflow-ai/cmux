#!/usr/bin/env python3
"""Find command substitutions macOS /bin/bash 3.2 cannot parse when they run, though `bash -n` passes.

bash 3.2 parses the body of a $( ... ) again when it runs it, and that second parse is not the first one: a case
pattern with no leading paren inside $( ) (`arm64|aarch64) ...`) ends the substitution early, and a heredoc whose
body has an apostrophe inside $( ) is misread. `bash -n` never runs the substitution, so it passes: cmux#78446 put
such a case in scripts/cmux-next/nightly-app-ffi-tip-pin.sh, check-bash32-parse.sh passed it, and four NIGHTLY
runs died with "command substitution: syntax error near unexpected token `newline'" (12-10,
fixed by #79549).

This finds every $( ... ) in each script (a scanner that knows quotes, comments, heredocs, $(( )), backticks and
case patterns), then has the bash under test parse each body the way it does at run time, with nothing run:

    x="$(set -n
    BODY
    )"

under `env -i`, PATH=/nonexistent, in an empty directory. A body that bash 3.2 refuses and a modern bash (--modern,
default the first bash on PATH that is 4 or newer) accepts is the bash 3.2 bug; a body both refuse is this scanner's
misread and is not reported. One bash run per script finds the scripts to look at; each of their bodies is then
parsed on its own.

    bash32_comsub_check.py --bash /bin/bash [--modern BASH] [--files-from LIST | FILE ...]
    bash32_comsub_check.py --list FILE     print each body's line and first line (no bash; the scanner only)

Exit 0: none found; 1: each found body named as FILE:LINE; 2: usage.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import multiprocessing
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
from pathlib import Path

WORD_END = set(" \t\n;&|()<>")
HEREDOC = re.compile(r"<<(-?)[ \t]*(?:'([^'\n]+)'|\"([^\"\n]+)\"|\\?([A-Za-z_][A-Za-z0-9_]*))")


class Scanner:
    """Collects (line, body) for every $( ... ) in TEXT, nested ones too."""

    def __init__(self, text: str):
        self.t = text
        self.n = len(text)
        self.bodies: list[tuple[int, str]] = []
        self.pending: list[tuple[str, bool]] = []  # heredocs whose bodies start at the next newline

    def line_of(self, i: int) -> int:
        return self.t.count("\n", 0, i) + 1

    def skip_heredocs(self, i: int) -> int:
        """At a newline (index I): skip the bodies of the heredocs opened on the line it ends."""
        i += 1
        for delim, dash in self.pending:
            while i < self.n:
                end = self.t.find("\n", i)
                end = self.n if end < 0 else end
                line = self.t[i:end]
                i = end + 1
                if (line.lstrip("\t") if dash else line) == delim:
                    break
        self.pending = []
        return i - 1  # the caller steps past the last newline

    def squote(self, i: int) -> int:
        j = self.t.find("'", i + 1)
        return self.n if j < 0 else j + 1

    def backtick(self, i: int) -> int:
        i += 1
        while i < self.n and self.t[i] != "`":
            i += 2 if self.t[i] == "\\" else 1
        return i + 1

    def dquote(self, i: int) -> int:
        i += 1
        while i < self.n:
            c = self.t[i]
            if c == "\\":
                i += 2
            elif c == '"':
                return i + 1
            elif c == "`":
                i = self.backtick(i)
            elif self.t.startswith("$((", i):
                i = self.arith(i + 3)
            elif self.t.startswith("$(", i):
                i = self.comsub(i + 2)
            else:
                i += 1
        return i

    def arith(self, i: int) -> int:
        depth = 2
        while i < self.n and depth:
            c = self.t[i]
            if c == "(":
                depth += 1
            elif c == ")":
                depth -= 1
            i += 1
        return i

    def comsub(self, i: int) -> int:
        """I is just past `$(`: record the body, return the index past its `)`."""
        start = i
        end = self.code(i, closing=True)
        self.bodies.append((self.line_of(start), self.t[start:end - 1]))
        return end

    def code(self, i: int, closing: bool) -> int:
        """Shell code from I; with CLOSING, up to and past the `)` that ends a $( ... )."""
        depth = 0
        cases: list[str] = []  # per open case: "head" (before `in`), "pattern" or "body"
        word = ""
        word_start = True  # at the start of a word (where `#` starts a comment)
        pattern_open = False  # a leading `(` of the current case pattern was seen
        while i < self.n:
            c = self.t[i]
            if c in WORD_END:
                w, word = word, ""
                if w == "case":
                    cases.append("head")
                elif w == "in" and cases and cases[-1] == "head":
                    cases[-1] = "pattern"
                    pattern_open = False
                elif w == "esac" and cases and cases[-1] in ("pattern", "body"):
                    cases.pop()
            if c == "\\":
                word += self.t[i:i + 2]
                i += 2
                word_start = False
                continue
            if c == "'":
                j = self.squote(i)
                word += "'"
                i, word_start = j, False
                continue
            if c == '"':
                word += '"'
                i, word_start = self.dquote(i), False
                continue
            if c == "`":
                word += "`"
                i, word_start = self.backtick(i), False
                continue
            if c == "#" and word_start:
                j = self.t.find("\n", i)
                i = self.n if j < 0 else j
                continue
            if self.t.startswith("$((", i):
                word += "$"
                i, word_start = self.arith(i + 3), False
                continue
            if self.t.startswith("$(", i):
                word += "$"
                i, word_start = self.comsub(i + 2), False
                continue
            if self.t.startswith("<<<", i):
                i += 3
                word_start = True
                continue
            if self.t.startswith("<<", i):
                m = HEREDOC.match(self.t, i)
                if m:
                    delim = m.group(2) or m.group(3) or m.group(4)
                    self.pending.append((delim, m.group(1) == "-"))
                    i = m.end()
                    word_start = True
                    continue
            if c == "\n":
                if self.pending:
                    i = self.skip_heredocs(i)
                i += 1
                word_start = True
                continue
            if cases and cases[-1] == "pattern":
                if c == "(" and not pattern_open:
                    pattern_open = True
                    i += 1
                    word_start = True
                    continue
                if c == ")":
                    cases[-1] = "body"
                    i += 1
                    word_start = True
                    continue
            if cases and cases[-1] == "body" and self.t.startswith(";;", i):
                cases[-1] = "pattern"
                pattern_open = False
                i += 3 if self.t.startswith(";;&", i) else 2
                word_start = True
                continue
            if cases and cases[-1] == "body" and self.t.startswith(";&", i):
                cases[-1] = "pattern"
                pattern_open = False
                i += 2
                word_start = True
                continue
            if c == "(":
                depth += 1
            elif c == ")":
                if depth == 0 and closing:
                    return i + 1
                depth = max(0, depth - 1)
            if c in WORD_END:
                word_start = True
            else:
                word += c
                word_start = False
            i += 1
        return i


def bodies(text: str) -> list[tuple[int, str]]:
    s = Scanner(text)
    s.code(0, closing=False)
    return sorted(s.bodies)


def wrap(body: str) -> str:
    return 'x="$(set -n\n' + body + '\n)"\n'


def _run_bounded(cmd: list[str], *, cwd: str | None = None, env: dict[str, str] | None = None,
                 timeout: float | None = None) -> subprocess.CompletedProcess[str]:
    """Run CMD in its own session so a timeout kills the whole process group (test_ci_timeout_kills_tree)."""
    proc = subprocess.Popen(
        cmd, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        text=True, errors="replace", start_new_session=True,
    )
    try:
        stdout, stderr = proc.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
        try:
            proc.kill()
        except OSError:
            pass
        proc.communicate()
        raise
    return subprocess.CompletedProcess(cmd, proc.returncode, stdout, stderr)


def _usable_cpus() -> int:
    try:
        _ci_dir = os.path.dirname(os.path.abspath(__file__))
        if _ci_dir not in sys.path:
            sys.path.insert(0, _ci_dir)
        from ci_process_tree import usable_cpus as _slot_usable_cpus
        cpus = _slot_usable_cpus()
    except ImportError:
        try:
            cpus = len(os.sched_getaffinity(0))
        except (AttributeError, OSError):
            cpus = os.cpu_count() or 4
    raw = (os.environ.get("CMUX_CI_CPU_BUDGET") or "").strip()
    if raw.isdigit() and int(raw) > 0:
        cpus = min(cpus, int(raw))
    return max(1, cpus)


def _worker_count(workers: int | None = None) -> int:
    if workers is not None and workers > 0:
        return workers
    raw = os.environ.get("CMUX_PARSE_JOBS", "").strip()
    if raw.isdigit() and int(raw) > 0:
        return min(32, int(raw))
    return min(16, max(1, _usable_cpus()))


def _refused_status(bash: str, script: str, cwd: str, *, warn_timeout: bool = True) -> tuple[str, bool]:
    """Return (parse_errors, timed_out) for SCRIPT run with nothing on PATH in CWD."""
    path = Path(cwd) / "wrapped.sh"
    path.write_text(script, encoding="utf-8")
    # Only a parse error is this check's red. A parse that outlives its limit (a busy or cold runner) gets one
    # retry with a longer limit, then a warning naming it, never a red (tests/test_ci_timeout_handlers.py).
    r = None
    for limit in (20, 120):
        try:
            r = _run_bounded([bash, str(path)], cwd=cwd, timeout=limit,
                             env={"PATH": "/nonexistent", "HOME": cwd, "LC_ALL": "C"})
            break
        except subprocess.TimeoutExpired:
            continue
    if r is None:
        if warn_timeout:
            sys.stderr.write(f"::warning::{bash} did not finish parsing a wrapped body within 120 s; not judged\n")
        return "", True
    lines = [l for l in r.stderr.splitlines() if "syntax error" in l or "unexpected EOF" in l or "unexpected end" in l]
    return "\n".join(lines), False


def refused(bash: str, script: str, cwd: str) -> str:
    """The parse errors BASH prints for SCRIPT run with nothing on PATH in CWD ('' when it has none)."""
    return _refused_status(bash, script, cwd)[0]


def modern_bash() -> str:
    for cand in (shutil.which("bash"), "/opt/homebrew/bin/bash", "/usr/local/bin/bash", "/bin/bash", "/usr/bin/bash"):
        if not cand or not os.path.exists(cand):
            continue
        try:
            v = _run_bounded([cand, "-c", "echo ${BASH_VERSINFO[0]}"], timeout=5).stdout
        except (OSError, subprocess.TimeoutExpired):
            continue
        if v.strip().isdigit() and int(v) >= 4:
            return cand
    return ""


def check_syntax(files: list[str], bash: str, workers: int | None = None) -> list[tuple[str, str]]:
    """Run `bash -n` on FILES in parallel, returning (file, stderr) for each failing file in input order."""
    if not files:
        return []

    def parse_one(f: str) -> tuple[str, str] | None:
        r = _run_bounded([bash, "-n", f])
        if r.returncode != 0:
            return (f, r.stderr)
        return None

    def parse_batch(batch: list[str]) -> list[tuple[str, str]]:
        if len(batch) == 1 or any(f.startswith("-") for f in batch):
            return [item for item in (parse_one(f) for f in batch) if item is not None]
        r = _run_bounded(
            [
                bash,
                "-c",
                'for f in "$@"; do "$0" -n "$f" || exit 1; done; printf __CMUX_BASH_BATCH_OK__',
                bash,
                *batch,
            ],
            timeout=120,
        )
        if r.returncode == 0 and r.stdout == "__CMUX_BASH_BATCH_OK__":
            return []
        return [item for item in (parse_one(f) for f in batch) if item is not None]

    batch_size = 24
    batches = [files[i : i + batch_size] for i in range(0, len(files), batch_size)]
    n = min(_worker_count(workers), len(batches))
    if n <= 1:
        nested = [parse_batch(b) for b in batches]
    else:
        with ThreadPoolExecutor(max_workers=n) as pool:
            nested = list(pool.map(parse_batch, batches))
    return [item for part in nested for item in part]


def _scan_bodies_chunk(files: list[str]) -> list[tuple[str, list[tuple[int, str]]]]:
    out: list[tuple[str, list[tuple[int, str]]]] = []
    for f in files:
        try:
            with open(f, "rb") as handle:
                raw = handle.read()
        except OSError:
            continue
        if b"$(" not in raw:
            continue
        text = raw.decode("utf-8", errors="replace")
        if "\r" in text:
            text = text.replace("\r\n", "\n").replace("\r", "\n")
        bs = bodies(text)
        if bs:
            out.append((f, bs))
    return out


def _collect_candidates(files: list[str], workers: int | None = None) -> list[tuple[str, list[tuple[int, str]]]]:
    n_workers = min(_worker_count(workers), 8)
    if (
        len(files) >= 128
        and n_workers >= 2
        and sys.platform != "win32"
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and getattr(sys.modules.get(__name__), "_scan_bodies_chunk", None) is _scan_bodies_chunk
    ):
        chunk_size = max(32, (len(files) + n_workers * 4 - 1) // (n_workers * 4))
        chunks = [files[i : i + chunk_size] for i in range(0, len(files), chunk_size)]
        try:
            ctx = multiprocessing.get_context("fork")
            pool = ctx.Pool(processes=n_workers)
            try:
                batches = pool.map(_scan_bodies_chunk, chunks)
                pool.close()
                pool.join()  # bounded: pool closed after all chunks finished
            except BaseException:
                pool.terminate()
                pool.join()  # bounded: pool workers terminated above
                raise
            return [item for batch in batches for item in batch]
        except (OSError, ValueError):
            return _scan_bodies_chunk(files)
    return _scan_bodies_chunk(files)


def _same_bash_binary(bash: str, modern: str) -> bool:
    if not modern:
        return False
    try:
        return os.path.realpath(bash) == os.path.realpath(modern)
    except OSError:
        return False


def check(
    files: list[str],
    bash: str,
    modern: str,
    workers: int | None = None,
    *,
    _candidates: list[tuple[str, list[tuple[int, str]]]] | None = None,
) -> list[str]:
    if _same_bash_binary(bash, modern):
        return []
    candidates = _collect_candidates(files, workers=workers) if _candidates is None else _candidates
    if not candidates:
        return []
    found: list[str] = []
    with tempfile.TemporaryDirectory() as root_cwd:
        local = threading.local()
        counter = [0]
        lock = threading.Lock()

        def worker_cwd() -> str:
            d = getattr(local, "cwd", None)
            if d is None:
                with lock:
                    idx = counter[0]
                    counter[0] += 1
                p = Path(root_cwd) / f"w-{idx}"
                p.mkdir()
                d = str(p)
                local.cwd = d
            return d

        def check_one(item: tuple[str, list[tuple[int, str]]]) -> list[str]:
            f, bs = item
            cwd = worker_cwd()
            # One run per script: most scripts have no such body.
            if not refused(bash, "".join(wrap(b) for _, b in bs), cwd):
                return []
            hits = []
            for line, body in bs:
                why = refused(bash, wrap(body), cwd)
                if not why:
                    continue
                if modern and refused(modern, wrap(body), cwd):
                    continue  # a modern bash refuses it too: the scanner misread this body
                first = why.splitlines()[0]
                first = re.sub(r"^.*?wrapped\.sh: ", "", first)
                hits.append(f"{f}:{line}: this $( ... ) does not parse when macOS /bin/bash 3.2 runs it ({first})")
            return hits

        def _needs_isolated(bs: list[tuple[int, str]]) -> bool:
            return any(("'" in b or "<<" in b or "case" in b) for _, b in bs)

        work_units: list[list[tuple[str, list[tuple[int, str]]]]] = []
        safe_buf: list[tuple[str, list[tuple[int, str]]]] = []
        for item in candidates:
            if _needs_isolated(item[1]):
                work_units.append([item])
            else:
                safe_buf.append(item)
                if len(safe_buf) >= 32:
                    work_units.append(safe_buf)
                    safe_buf = []
        if safe_buf:
            work_units.append(safe_buf)

        def check_unit(unit: list[tuple[str, list[tuple[int, str]]]]) -> list[str]:
            if len(unit) == 1:
                return check_one(unit[0])
            cwd = worker_cwd()
            combined = "".join(wrap(b) for _, bs in unit for _, b in bs)
            errs, timed_out = _refused_status(bash, combined, cwd, warn_timeout=False)
            if not errs and not timed_out:
                return []
            hits: list[str] = []
            for item in unit:
                hits.extend(check_one(item))
            return hits

        n = min(_worker_count(workers), len(work_units))
        if n <= 1:
            per_unit = [check_unit(u) for u in work_units]
        else:
            with ThreadPoolExecutor(max_workers=n) as pool:
                per_unit = list(pool.map(check_unit, work_units))
        for hits in per_unit:
            found.extend(hits)
    return found


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--bash", default=os.environ.get("CMUX_PARSE_BASH", "/bin/bash"))
    ap.add_argument("--modern", default=None, help="a bash 4+ that tells a misread body from the bash 3.2 bug")
    ap.add_argument("--files-from")
    ap.add_argument("--check-syntax", action="store_true", help="also run `bash -n` on each file in parallel")
    ap.add_argument("--jobs", type=int, default=None, help="parallel worker count (default: min(16, cpu_count))")
    ap.add_argument("--list", action="store_true")
    ap.add_argument("files", nargs="*")
    a = ap.parse_args(argv)
    files = list(a.files)
    if a.files_from:
        files += [l for l in Path(a.files_from).read_text(encoding="utf-8").splitlines() if l.strip()]
    if not files:
        ap.error("no FILE")
    if a.list:
        for f in files:
            for line, body in bodies(Path(f).read_text(encoding="utf-8", errors="replace")):
                print(f"{f}:{line}: {body.strip().splitlines()[0] if body.strip() else ''}")
        return 0
    failed = 0
    modern = modern_bash() if a.modern is None else a.modern
    if a.check_syntax:
        if _same_bash_binary(a.bash, modern):
            syntax_bad = check_syntax(files, a.bash, a.jobs)
            found = []
        else:
            # Collect $(...) candidates in a fork pool while single-threaded before launching threads.
            candidates = _collect_candidates(files, workers=a.jobs)
            with ThreadPoolExecutor(max_workers=2) as top_pool:
                syn_fut = top_pool.submit(check_syntax, files, a.bash, a.jobs)
                com_fut = top_pool.submit(check, files, a.bash, modern, a.jobs, _candidates=candidates)
                syntax_bad = syn_fut.result()
                found = com_fut.result()
        for f, stderr in syntax_bad:
            if stderr:
                sys.stderr.write(stderr)
                if not stderr.endswith("\n"):
                    sys.stderr.write("\n")
            print(f"::error file={f}::does not parse under {a.bash} ({f})", file=sys.stderr)
            failed = 1
    else:
        found = check(files, a.bash, modern, workers=a.jobs)
    for line in found:
        f, rest = line.split(":", 1)
        number, message = rest.split(": ", 1)
        print(f"::error file={f},line={number}::{message} ({f}:{number})", file=sys.stderr)
    if found:
        print("Rewrite each for bash 3.2: a case pattern inside $( ) takes a leading paren, `(arm64|aarch64)`; a heredoc"
              " inside $( ) moves to a function or a file.", file=sys.stderr)
        failed = 1
    return failed


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

