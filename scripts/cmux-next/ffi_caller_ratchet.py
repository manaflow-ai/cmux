#!/usr/bin/env python3
"""Port-drift ratchet: every function a cmux-tui crate exports in its C header has a Swift caller.

A Rust port lands in two steps: step A adds the crate and its C ABI, step B switches Swift to it and deletes
the Swift copy. A port that stops after step A ships the Rust unused and keeps the Swift (cmuxterm-hq
docs/architecture/consolidation-2026-11-12.md: cmux-daemon-conn-core 0 of 28 functions called,
cmux-sdk-ffi 0 of 11, hover 16 with no caller). This check reads each function declared in
cmux-tui/crates/*/include/*.h and looks for its name in Packages/**/*.swift outside test targets and
comments. The functions with no caller are listed in scripts/cmux-next/ffi-caller-baseline.txt, a list that
may only shrink.

It fails, naming the function, when:
  - an exported function has no Swift caller and is not in the baseline (a new export, or one that lost its
    last caller);
  - a baseline entry now has a caller or is no longer exported (the list shrinks with it: rerun with
    --update, which only removes entries);
  - an export the pinned app library lacks (step A, below) is not in the baseline yet: --update adds it.

    python3 scripts/cmux-next/ffi_caller_ratchet.py               # the working tree; exit 1 on a finding
    python3 scripts/cmux-next/ffi_caller_ratchet.py --rev HEAD    # a commit, read from git
    python3 scripts/cmux-next/ffi_caller_ratchet.py --update      # drop entries that gained a caller
    python3 scripts/cmux-next/ffi_caller_ratchet.py --report      # called/exported per header
    python3 scripts/cmux-next/ffi_caller_ratchet.py --inputs      # the paths it reads, one per line
    --repo DIR reads another checkout (the tests' fixtures).

An export the app's pinned library does not have yet is not port drift: the app links the release that
Packages/macOS/CmuxNext/app-ffi-pin.json names (cmux-app-ffi-<sha>), so no Swift can call a function that release
lacks, and a Rust-only step A that adds a header (docs/ci/app-ffi-release.md) is not refused for it. It records
the debt instead: step A lists the export in the baseline (`--update` writes the line), so the re-pin that later
brings it into the app library is never refused. A re-pin is the release bot's pull request and cannot write the
Swift caller; when step A left no line, the re-pin went red here and the pin stayed hours behind main (#65686,
2026-11-29: 7 exports owed step B, the app's pin 143 min behind). Step B then calls it, and the line goes with
--update like any other. When the pin cannot be read (no file, no tag in its url, a source git cannot read), every
export is judged as before.

A Swift test target (a path under Packages with a Tests/ folder in it) is not a caller: a function only a test
reaches is still unadopted. A name inside a string literal counts (a dlsym lookup is a real caller).
prepush-gate.py runs it on every push that changes one of its inputs ("Port drift"), and refuses only what the
push adds over its base.
"""
from __future__ import annotations

import argparse
import contextlib
import multiprocessing
import fnmatch
import json
import os
import re
import subprocess
import sys
import tempfile
import threading
from pathlib import Path

BASELINE = "scripts/cmux-next/ffi-caller-baseline.txt"
SCRIPT = "scripts/cmux-next/ffi_caller_ratchet.py"
HEADER_GLOB = "cmux-tui/crates/*/include/*.h"
HEADER_ROOT = "cmux-tui/crates"
SWIFT_ROOT = "Packages"
# The app's pinned cmux-app-ffi release: its tag names the commit the library was built from.
PIN = "Packages/macOS/CmuxNext/app-ffi-pin.json"
PIN_TAG = re.compile(r"cmux-app-ffi-([0-9a-f]{40})(?![0-9a-f])")
# Not a finding: prepush-gate.py counts every line that starts with "ffi-caller-ratchet: " (but "ok:") as one.
NOTE = "ffi-caller-ratchet-note: "
# Every path this check reads. prepush-gate.py runs it on a push that changes a header, the baseline, the checker or a
# Swift line naming a cmux_/acpmux_ function, and not on a push that only moves the pin (a re-pin is never refused).
INPUTS = (HEADER_ROOT, SWIFT_ROOT, BASELINE, SCRIPT, PIN)
BASELINE_HEAD = (
    "# Port-drift ratchet (scripts/cmux-next/ffi_caller_ratchet.py): functions exported in\n"
    "# cmux-tui/crates/*/include/*.h with no caller in Packages/**/*.swift (test targets excluded).\n"
    "# header<TAB>function. This list only shrinks: `--update` removes entries that gained a caller.\n"
    "# Never add a line by hand: a new export ships with its Swift caller. The one exception, which --update\n"
    "# writes: an export the pinned app library lacks yet (step A), so its re-pin is never refused.\n"
)

C_BLOCK_COMMENT = re.compile(r"/\*.*?\*/", re.S)
C_LINE_COMMENT = re.compile(r"//[^\n]*")
PREPROCESSOR = re.compile(r"^[ \t]*#(?:[^\n]*\\\n)*[^\n]*", re.M)
EXTERN_C = re.compile(r'extern\s+"C"\s*\{')
DECL_NAME = re.compile(r"([A-Za-z_]\w*)\s*\($")
# A Swift string (kept: a dlsym name is a caller) or a comment (dropped). Strings first, so "https://" is a string.
SWIFT_TOKEN = re.compile(r'"(?:[^"\\\n]|\\.)*"|/\*.*?\*/|//[^\n]*', re.S)
_IDENT_RE = re.compile(r"\w+")


def _keep_strings(match: re.Match) -> str:
    token = match.group(0)
    return token if token.startswith('"') else " "


class Tree:
    """The files of the working tree under --repo, or of a commit (--rev) read with git."""

    def __init__(self, repo: Path, rev: str | None):
        self.repo, self.rev = repo, rev
        # path -> blob id, from files()' listing: read() asks cat-file by id. Asked `<rev>:<path>`, git resolves each
        # path from the root tree again, about 4 ms a file on a Linux workstation's cmux mirror (2026-11-21: this check's two
        # passes over every Packages Swift file took 118 s of a merge push's pre-push gate).
        self.ids: dict[str, str] = {}

    def git(self, *args: str) -> bytes:
        result = subprocess.run(["git", "-C", str(self.repo), *args], capture_output=True)
        if result.returncode != 0:
            raise SystemExit(f"ffi-caller-ratchet: git {' '.join(args[:3])} failed: "
                             f"{result.stderr.decode(errors='replace').strip()}")
        return result.stdout

    def files(self, prefix: str) -> list[str]:
        if self.rev is None:
            base = self.repo / prefix
            if base.is_file():
                return [prefix]
            if not base.is_dir():
                return []
            found: list[str] = []
            rel_base = prefix.strip("/")
            prefix_str = f"{rel_base}/" if rel_base else ""
            stack: list[tuple[str, str]] = [(os.fspath(base), prefix_str)]
            while stack:
                cur, cur_rel = stack.pop()
                try:
                    with os.scandir(cur) as it:
                        for entry in it:
                            rel = f"{cur_rel}{entry.name}"
                            try:
                                if entry.is_dir(follow_symlinks=False):
                                    stack.append((entry.path, f"{rel}/"))
                                elif entry.is_file(follow_symlinks=True):
                                    found.append(rel)
                            except OSError:
                                pass
                except OSError:
                    pass
            found.sort()
            return found
        out = self.git("ls-tree", "-r", "-z", self.rev, "--", prefix)
        names = []
        for entry in out.split(b"\0"):
            meta, _, name = entry.partition(b"\t")
            fields = meta.split()
            if len(fields) != 3 or not name:
                continue
            path = name.decode("utf-8", "surrogateescape")
            names.append(path)
            if fields[1] == b"blob":
                self.ids[path] = fields[2].decode()
        return sorted(names)

    def read(self, paths: list[str]) -> dict[str, str]:
        """path -> text; a missing path is left out."""
        if self.rev is None:
            texts = {}
            for path in paths:
                file = self.repo / path
                if file.is_file():
                    texts[path] = file.read_text(encoding="utf-8", errors="replace")
            return texts
        if not paths:
            return {}
        # Through a file, never a pipe: a big answer over a pipe can deadlock (arch_counts.py, check-ui-font.py).
        with tempfile.TemporaryFile() as stdin:
            stdin.write("".join(f"{self.ids.get(p) or f'{self.rev}:{p}'}\n" for p in paths).encode())
            stdin.seek(0)
            result = subprocess.run(["git", "-C", str(self.repo), "cat-file", "--batch"], stdin=stdin,
                                    capture_output=True)
        if result.returncode != 0:
            raise SystemExit(f"ffi-caller-ratchet: git cat-file failed: {result.stderr.decode(errors='replace')}")
        out = result.stdout
        texts, pos = {}, 0
        for path in paths:
            end = out.index(b"\n", pos)
            header = out[pos:end].split()
            pos = end + 1
            if len(header) < 3 or header[1] != b"blob":
                continue  # "<rev>:<path> missing" (or "<id> missing")
            size = int(header[2])
            texts[path] = out[pos:pos + size].decode("utf-8", errors="replace")
            pos += size + 1
        return texts


def collapse_braces(text: str) -> str:
    """Drop every {...} body (struct, enum, union): their fields are not exported functions."""
    out, depth = [], 0
    for ch in text:
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth = max(0, depth - 1)
        elif depth == 0:
            out.append(ch)
    return "".join(out)


def header_functions(text: str) -> list[str]:
    """Function names declared at the top level of a C header, in order (typedefs and macros excluded)."""
    text = C_BLOCK_COMMENT.sub(" ", text)
    text = C_LINE_COMMENT.sub(" ", text)
    text = PREPROCESSOR.sub(" ", text)
    if EXTERN_C.search(text):
        # The __cplusplus wrapper: its `{` opens the whole header and its `}` is the last brace.
        text = EXTERN_C.sub(" ", text, count=1)
        last = text.rfind("}")
        text = text[:last] + text[last + 1:]
    text = collapse_braces(text)
    names: list[str] = []
    for stmt in text.split(";"):
        stmt = " ".join(stmt.split())
        if not stmt or stmt.startswith("typedef ") or "(" not in stmt:
            continue
        match = DECL_NAME.search(stmt[: stmt.index("(") + 1])
        if match and match.group(1) not in names:
            names.append(match.group(1))
    return names


def exported(tree: Tree) -> dict[str, str]:
    """function -> repo-relative header path."""
    if tree.rev is None and type(tree) is Tree:
        base = tree.repo / HEADER_ROOT
        headers = []
        if base.is_dir():
            with os.scandir(base) as crates:
                for crate in crates:
                    try:
                        if not crate.is_dir(follow_symlinks=True) or crate.is_symlink():
                            continue
                    except OSError:
                        continue
                    inc = os.path.join(crate.path, "include")
                    if not os.path.isdir(inc):
                        continue
                    with os.scandir(inc) as entries:
                        for entry in entries:
                            try:
                                if entry.name.endswith(".h") and entry.is_file(follow_symlinks=True):
                                    headers.append(f"{HEADER_ROOT}/{crate.name}/include/{entry.name}")
                            except OSError:
                                continue
        headers.sort()
    else:
        headers = [p for p in tree.files(HEADER_ROOT) if fnmatch.fnmatchcase(p, HEADER_GLOB) and p.count("/") == 4]
    found: dict[str, str] = {}
    for path, text in sorted(tree.read(headers).items()):
        for name in header_functions(text):
            found.setdefault(name, path)
    return found


def pinned_exports(tree: Tree) -> tuple[str, dict[str, str] | None]:
    """(tag, the functions exported at the pinned source), or (why not, None) when the pin cannot be read."""
    text = tree.read([PIN]).get(PIN)
    if text is None:
        return f"{PIN} is missing", None
    try:
        url = json.loads(text).get("url")
    except (ValueError, AttributeError):
        return f"{PIN} is not a JSON object", None
    match = PIN_TAG.search(url) if isinstance(url, str) else None
    if not match:
        return f"the url in {PIN} names no cmux-app-ffi-<40 hex sha> release tag", None
    tag, sha = match.group(0), match.group(1)
    try:
        found = exported(Tree(tree.repo, sha))
    except SystemExit:  # Tree.git: the commit is not here, or --repo is no git repo
        # A shallow checkout (CI's push run, fetch-depth 2) often lacks the pinned commit; judging without it made
        # the baseline test skip on feat-cmux-next while every PR failed it (#43920, 2026-11-15). Fetch it once:
        # --depth=1 only into a clone that is already shallow (a depth fetch would make a full clone shallow and
        # break its merge-base reads); never prompt for credentials, and give up after 30 s.
        repo = str(tree.repo)
        env = {**os.environ, "GIT_TERMINAL_PROMPT": "0", "GIT_SSH_COMMAND": "ssh -o BatchMode=yes"}
        try:
            shallow = subprocess.run(["git", "-C", repo, "rev-parse", "--is-shallow-repository"], capture_output=True,
                                     text=True, timeout=30).stdout.strip() == "true"
            fetched = subprocess.run(["git", "-C", repo, "fetch", "-q", "--no-tags", *(["--depth=1"] if shallow else []),
                                      "origin", sha], capture_output=True, stdin=subprocess.DEVNULL, env=env,
                                     timeout=30)
            found = exported(Tree(tree.repo, sha)) if fetched.returncode == 0 else None
        except (SystemExit, subprocess.TimeoutExpired, OSError):
            found = None
        if found is None:
            return f"git cannot read the pinned source of {tag}", None
    if not found:
        return f"the pinned source of {tag} exports no function", None
    return tag, found


def is_test_source(path: str) -> bool:
    return "Tests" in path.split("/")[1:-1] or any(part.endswith("Tests") for part in path.split("/")[1:-1])


@contextlib.contextmanager
def _managed_fork_pool(workers: int):
    """Yield a bounded fork pool, closing/joining on normal exit and terminating/joining on BaseException."""
    if workers < 2 or not hasattr(os, "fork"):
        yield None
        return
    try:
        pool = multiprocessing.get_context("fork").Pool(processes=workers)
    except (OSError, ValueError):
        yield None
        return
    try:
        yield pool
    except BaseException:
        pool.terminate()
        pool.join()
        raise
    else:
        pool.close()
        pool.join()


_FFI_WORK: list[str] | None = None
_FFI_WANTED: set[str] | None = None
_FFI_PREFIX_B: tuple[bytes, ...] = ()
_FFI_USE_PREFIX: bool = False
_FFI_ALL_IDENT: bool = True
_FFI_NAMES_RE: re.Pattern[str] | None = None


def _scan_ffi_swift_paths(
    paths: list[str],
    wanted: set[str],
    prefix_bytes: tuple[bytes, ...],
    use_prefix: bool,
    all_ident: bool,
    names: re.Pattern[str] | None,
) -> set[str]:
    seen: set[str] = set()
    ident_findall = _IDENT_RE.findall
    token_sub = SWIFT_TOKEN.sub
    for full in paths:
        try:
            with open(full, "rb") as handle:
                raw = handle.read()
        except OSError:
            continue
        if use_prefix and not any(pb in raw for pb in prefix_bytes):
            continue
        text = raw.decode("utf-8", errors="replace")
        if all_ident:
            hits = set(ident_findall(text)) & wanted
            if not hits or hits <= seen:
                continue
            if "//" not in text and "/*" not in text:
                seen.update(hits)
            else:
                code = token_sub(_keep_strings, text)
                seen.update(set(ident_findall(code)) & wanted)
        else:
            assert names is not None
            if not names.search(text):
                continue
            if "//" not in text and "/*" not in text:
                seen.update(names.findall(text))
            else:
                code = token_sub(_keep_strings, text)
                seen.update(names.findall(code))
    return seen


def _scan_ffi_slice(bounds: tuple[int, int]) -> set[str]:
    assert _FFI_WORK is not None and _FFI_WANTED is not None
    return _scan_ffi_swift_paths(
        _FFI_WORK[bounds[0]:bounds[1]],
        _FFI_WANTED,
        _FFI_PREFIX_B,
        _FFI_USE_PREFIX,
        _FFI_ALL_IDENT,
        _FFI_NAMES_RE,
    )


def swift_callers(tree: Tree, wanted: set[str]) -> set[str]:
    """The wanted names that appear in a non-test Swift file under Packages/, outside comments."""
    global _FFI_WORK, _FFI_WANTED, _FFI_PREFIX_B, _FFI_USE_PREFIX, _FFI_ALL_IDENT, _FFI_NAMES_RE
    if not wanted:
        return set()
    all_ident = all(_IDENT_RE.fullmatch(w) for w in wanted)
    names = None if all_ident else re.compile(
        r"\b(?:" + "|".join(sorted(map(re.escape, wanted), key=len, reverse=True)) + r")\b"
    )
    prefixes = {w[:w.index("_") + 1] if "_" in w else w for w in wanted}
    use_prefix = len(prefixes) <= 16
    seen: set[str] = set()

    def scan_text(text: str) -> None:
        if all_ident:
            if use_prefix and not any(pref in text for pref in prefixes):
                return
            hits = set(_IDENT_RE.findall(text)) & wanted
            if not hits or hits <= seen:
                return
            if "//" not in text and "/*" not in text:
                seen.update(hits)
            else:
                code = SWIFT_TOKEN.sub(_keep_strings, text)
                seen.update(set(_IDENT_RE.findall(code)) & wanted)
        else:
            assert names is not None
            if not names.search(text):
                return
            if "//" not in text and "/*" not in text:
                seen.update(names.findall(text))
            else:
                code = SWIFT_TOKEN.sub(_keep_strings, text)
                seen.update(names.findall(code))

    if tree.rev is None and type(tree) is Tree:
        base = tree.repo / SWIFT_ROOT
        if not base.is_dir():
            return seen
        prefix_bytes = tuple(p.encode("utf-8") for p in prefixes) if use_prefix else ()
        skip_dirs = {".build", ".git", "node_modules"}
        swift_paths: list[str] = []
        stack = [str(base)]
        while stack:
            dirpath = stack.pop()
            try:
                with os.scandir(dirpath) as it:
                    for entry in it:
                        name = entry.name
                        try:
                            is_dir = entry.is_dir(follow_symlinks=True)
                        except OSError:
                            continue
                        if is_dir:
                            if not entry.is_symlink() and name != "Tests" and not name.endswith("Tests") and name not in skip_dirs:
                                stack.append(entry.path)
                            continue
                        if not name.endswith(".swift"):
                            continue
                        try:
                            if not entry.is_file(follow_symlinks=True):
                                continue
                        except OSError:
                            continue
                        swift_paths.append(entry.path)
            except OSError:
                continue
        workers = min(os.cpu_count() or 1, 8)
        if (
            len(swift_paths) >= 256
            and workers >= 2
            and threading.active_count() == 1
            and getattr(sys.modules.get(__name__), "_scan_ffi_slice", None) is _scan_ffi_slice
        ):
            chunk_size = max(128, (len(swift_paths) + workers * 2 - 1) // (workers * 2))
            bounds = [(i, min(i + chunk_size, len(swift_paths))) for i in range(0, len(swift_paths), chunk_size)]
            prev = (_FFI_WORK, _FFI_WANTED, _FFI_PREFIX_B, _FFI_USE_PREFIX, _FFI_ALL_IDENT, _FFI_NAMES_RE)
            _FFI_WORK = swift_paths
            _FFI_WANTED = wanted
            _FFI_PREFIX_B = prefix_bytes
            _FFI_USE_PREFIX = use_prefix
            _FFI_ALL_IDENT = all_ident
            _FFI_NAMES_RE = names
            try:
                with _managed_fork_pool(workers) as pool:
                    if pool is not None:
                        for part in pool.map(_scan_ffi_slice, bounds):
                            seen.update(part)
                        return seen
            finally:
                _FFI_WORK, _FFI_WANTED, _FFI_PREFIX_B, _FFI_USE_PREFIX, _FFI_ALL_IDENT, _FFI_NAMES_RE = prev
        return _scan_ffi_swift_paths(swift_paths, wanted, prefix_bytes, use_prefix, all_ident, names)

    paths = [p for p in tree.files(SWIFT_ROOT) if p.endswith(".swift") and not is_test_source(p)]
    for text in tree.read(paths).values():
        scan_text(text)
    return seen


def read_baseline(tree: Tree) -> dict[str, str]:
    entries: dict[str, str] = {}
    for line in tree.read([BASELINE]).get(BASELINE, "").splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        header, _, name = line.partition("\t")
        entries[name.strip()] = header.strip()
    return entries


def baseline_text(entries: dict[str, str]) -> str:
    rows = sorted(entries.items(), key=lambda item: (item[1], item[0]))
    return BASELINE_HEAD + "".join(f"{header}\t{name}\n" for name, header in rows)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    parser.add_argument("--repo", type=Path, default=Path(__file__).resolve().parents[2])
    parser.add_argument("--rev", help="check this commit (default: the working tree)")
    parser.add_argument("--update", action="store_true", help="drop baseline entries that gained a caller")
    parser.add_argument("--report", action="store_true", help="print called/exported per header")
    parser.add_argument("--inputs", action="store_true", help="print the paths it reads, and stop")
    args = parser.parse_args(argv)
    if args.inputs:
        print("\n".join(INPUTS))
        return 0
    if args.update and args.rev:
        parser.error("--update writes the working tree; it takes no --rev")
    tree = Tree(args.repo.resolve(), args.rev)

    exports = exported(tree)
    called = swift_callers(tree, set(exports))
    uncalled = {name: header for name, header in exports.items() if name not in called}
    baseline = read_baseline(tree)

    unlisted = set(uncalled) - set(baseline)
    tag_or_why, pinned = pinned_exports(tree) if unlisted or args.report else ("", None)
    # Not yet in the app's library, so no Swift can call it yet: a note until the re-pin, then step B is owed.
    awaiting = sorted((n for n in unlisted if pinned is not None and n not in pinned), key=lambda n: (uncalled[n], n))
    new = sorted(unlisted - set(awaiting), key=lambda n: (uncalled[n], n))
    if new and pinned is None and tag_or_why:
        print(f"{NOTE}{tag_or_why}, so every new export is judged without the pin (one the app library lacks"
              f" still counts)")
    stale = sorted(set(baseline) - set(uncalled), key=lambda n: (baseline[n], n))

    if args.report:
        per: dict[str, list[int]] = {}
        for name, header in exports.items():
            row = per.setdefault(header, [0, 0])
            row[0] += name in called
            row[1] += 1
        for header, (hit, total) in sorted(per.items()):
            print(f"{hit:4d} of {total:4d} called  {header}")
        print(f"ffi-caller-ratchet: {len(called)} of {len(exports)} exported functions have a Swift caller;"
              f" {len(uncalled)} have none;"
              f" {sum(pinned is not None and n not in pinned for n in uncalled)} of those are not in the pinned app"
              f" library yet")

    if args.update:
        for name in new:
            print(f"ffi-caller-ratchet: {name} ({uncalled[name]}) has no Swift caller and is not in the baseline;"
                  f" --update never adds it: give it a Swift caller or drop it from the header", file=sys.stderr)
        kept = {name: header for name, header in baseline.items() if name in uncalled}
        kept.update({name: uncalled[name] for name in awaiting})  # step A's debt, listed before its re-pin
        (tree.repo / BASELINE).write_text(baseline_text(kept), encoding="utf-8")
        print(f"ffi-caller-ratchet: baseline {len(baseline)} -> {len(kept)} entries"
              + (f" ({len(awaiting)} awaiting the pin added)" if awaiting else ""))
        return 1 if new else 0

    for name in new:
        print(f"ffi-caller-ratchet: {name} is exported in {uncalled[name]} and no Swift outside a test target calls"
              f" it (port drift). Fix: call it from the Swift that does this work and delete that Swift (the port's"
              f" step B), or drop it from the header if the app does not need it. Never add it to {BASELINE}.")
    for name in awaiting:
        print(f"ffi-caller-ratchet: {name} ({uncalled[name]}) is not exported by the pinned app library"
              f" ({tag_or_why}) and not in the baseline, so the re-pin that brings it in would be refused (the bot"
              f" cannot write step B). Fix: python3 {SCRIPT} --update (step B calls it and drops the line later)")
    for name in stale:
        why = "now has a Swift caller" if name in exports else "is no longer exported"
        print(f"ffi-caller-ratchet: {name} ({baseline[name]}) {why}, so its baseline line goes."
              f" Fix: python3 {SCRIPT} --update")
    if not new and not stale and not awaiting and not args.report:
        print(f"ffi-caller-ratchet: ok: {len(exports)} exported functions, {len(uncalled)} with no Swift caller,"
              f" all in the baseline")
    return 1 if new or stale or awaiting else 0


if __name__ == "__main__":
    sys.exit(main())
