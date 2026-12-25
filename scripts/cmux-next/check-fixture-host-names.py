#!/usr/bin/env python3
"""Neutral machine names in public sample data.

Two passes, one check:

1. Gallery fixtures are public sample data that the gallery and `cmux-ci capture` render into
   screenshots. They name machines in the style of "studio-mac" or "build-box", never a real
   machine: a macOS default host name ("someones-mac-mini") is refused here.
   Fixture files: Swift `*Gallery*.swift` and `*Showcase*.swift` under Packages/, Swift
   `*Fixture*.swift` under a Packages/ Sources/ folder (vendored code under Vendor/ is left out),
   and under webviews/src every `*.gallery.ts(x)`, every file whose name says fixture, and every
   file in a `fixtures/` folder.

2. The maintainers' list. Which names are refused, and under which folders (gallery fixtures and
   the cmux-tui tests among them), is a list the maintainers keep outside this repository. A
   maintainer's machine reads it with `gh` (cached for a day) and runs it over the tree; it prints
   where a name sits, never the name. Anywhere the list cannot be read (a contributor's machine, a
   GitHub Actions job, which never fetches it) this pass is skipped and says so: the pull request's `private-names`
   check reads the same list.

Runs in the `cmux-next checks` job and the pre-push gate (scripts/cmux-next/prepush-gate.py).
Usage: scripts/cmux-next/check-fixture-host-names.py [repo-root]
Prints `path:line: rule: source` for each hit and exits 1 when there is one.
CMUX_PRIVATE_NAMES_CHECKER=PATH uses that checker file; =off skips pass 2.
"""

from __future__ import annotations

import multiprocessing
import os
import re
import subprocess
import sys
import tempfile
import threading
import time

RULE = "machine name in a gallery fixture (use a neutral name such as studio-mac or build-box)"
HOST = re.compile(r"(?<![\w-])[a-z0-9]+(?:-[a-z0-9]+)*s?-mac-mini(?:-[a-z0-9]+)*(?![\w-])", re.IGNORECASE)
SWIFT_FIXTURE = re.compile(r"(Gallery|Showcase)[^/]*\.swift$")
SWIFT_SOURCE_FIXTURE = re.compile(r"/Sources/(?:[^/]+/)*[^/]*Fixture[^/]*\.swift$")
WEB_FIXTURE = re.compile(r"\.gallery\.tsx?$|/fixtures/|fixture[^/]*$", re.IGNORECASE)
CHECKER_ENV = "CMUX_PRIVATE_NAMES_CHECKER"
CHECKER_API = "repos/manaflow-ai/cmuxterm-hq/contents/tools/agent-guards/private_names.py"
CHECKER_MAX_AGE_S = 24 * 3600
CHECKER_FETCH_S = 20
CHECKER_MISS_S = 3600  # after a failed read, this machine asks again an hour later
# Any of these says a CI runner; tests clear GITHUB_ACTIONS (it turns the hook's guardrails off) but not the rest.
RUNNER_MARKERS = ("GITHUB_ACTIONS", "GITHUB_RUN_ID", "GITHUB_WORKFLOW", "RUNNER_TEMP", "RUNNER_NAME",
                  "ACTIONS_RUNTIME_TOKEN", "CI")
CHECKER_RUN_S = 240


def is_fixture(rel: str) -> bool:
    """True for a gallery fixture file; `rel` is its path from the repository root."""
    if rel.startswith("Packages/"):
        return bool(SWIFT_FIXTURE.search(rel)) or (
            bool(SWIFT_SOURCE_FIXTURE.search(rel)) and "/Vendor/" not in rel)
    if rel.startswith("webviews/src/"):
        return bool(WEB_FIXTURE.search(rel))
    return False


_HOST_NEEDLE_RE = re.compile(r"-mac-mini", re.IGNORECASE)
_HOST_NEEDLE_B = re.compile(rb"-mac-m", re.IGNORECASE)
_FIXTURE_ROOT = ""


def scan_file(rel: str, text: str) -> list[str]:
    """The hits in one file."""
    if not _HOST_NEEDLE_RE.search(text):
        return []
    return [f"{rel}:{i}: {RULE}: {line.strip()[:160]}"
            for i, line in enumerate(text.splitlines(), 1) if HOST.search(line)]


def fixture_files(root: str) -> list[str]:
    """Every fixture file under `root`, as sorted paths from it."""
    found = []
    root_norm = os.path.normpath(root)
    skip_dirs = ("node_modules", ".build", "dist")
    for top in ("Packages", "webviews/src"):
        base = os.path.join(root_norm, top)
        if not os.path.isdir(base):
            continue
        is_packages = top == "Packages"
        stack = [(base, f"{top}/")]
        while stack:
            cur, rel_prefix = stack.pop()
            try:
                with os.scandir(cur) as it:
                    for entry in it:
                        name = entry.name
                        try:
                            if entry.is_dir(follow_symlinks=False):
                                if name not in skip_dirs:
                                    stack.append((entry.path, f"{rel_prefix}{name}/"))
                                continue
                        except OSError:
                            continue
                        if is_packages and not name.endswith(".swift"):
                            continue
                        rel = f"{rel_prefix}{name}"
                        if is_fixture(rel):
                            found.append(rel)
            except OSError:
                pass
    return sorted(found)


def _scan_fixture_host_chunk(files: list[str]) -> list[str]:
    root = _FIXTURE_ROOT
    hits: list[str] = []
    for rel in files:
        try:
            with open(os.path.join(root, rel), "rb") as stream:
                raw = stream.read()
        except OSError:
            continue
        if not _HOST_NEEDLE_B.search(raw):
            continue
        try:
            text = raw.decode("utf-8")
        except UnicodeDecodeError:
            continue
        if "\r" in text:
            text = text.replace("\r\n", "\n").replace("\r", "\n")
        hits.extend(scan_file(rel, text))
    return hits


def scan(root: str) -> tuple[list[str], int]:
    """(hits, files scanned) for the tree at `root`."""
    global _FIXTURE_ROOT
    files = fixture_files(root)
    workers = min(os.cpu_count() or 1, 8)
    _FIXTURE_ROOT = root
    try:
        if (
            len(files) >= 256
            and workers >= 2
            and threading.active_count() == 1
            and getattr(sys.modules.get(__name__), "_scan_fixture_host_chunk", None) is _scan_fixture_host_chunk
        ):
            chunk_size = max(64, (len(files) + workers * 4 - 1) // (workers * 4))
            chunks = [files[i:i + chunk_size] for i in range(0, len(files), chunk_size)]
            try:
                ctx = multiprocessing.get_context("fork")
                with ctx.Pool(processes=workers) as pool:
                    parts = pool.map(_scan_fixture_host_chunk, chunks)
                    pool.close()
                    pool.join()
            except (OSError, ValueError):
                parts = [_scan_fixture_host_chunk(files)]
        else:
            parts = [_scan_fixture_host_chunk(files)]
    finally:
        _FIXTURE_ROOT = ""
    hits: list[str] = []
    for part in parts:
        hits.extend(part)
    return hits, len(files)


def cache_path() -> str:
    base = os.environ.get("XDG_CACHE_HOME") or os.path.join(os.path.expanduser("~"), ".cache")
    return os.path.join(base, "cmux-next", "private-names", "private_names.py")


def private_checker(now: float | None = None, fetch=None) -> str | None:
    """The maintainers' checker file, or None where it cannot be read. A copy under a day old is reused."""
    named = os.environ.get(CHECKER_ENV, "")
    if named == "off":
        return None
    if named:
        return named if os.path.isfile(named) else None
    path, now = cache_path(), time.time() if now is None else now
    try:
        if now - os.path.getmtime(path) < CHECKER_MAX_AGE_S and os.path.getsize(path) > 0:
            return path
    except OSError:
        pass
    text = (fetch or fetch_checker)()
    if not text:
        return path if os.path.isfile(path) and os.path.getsize(path) > 0 else None  # a stale copy beats none
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        temp = f"{path}.{os.getpid()}"
        with open(temp, "w", encoding="utf-8") as stream:
            stream.write(text)
        os.replace(temp, path)
    except OSError:
        return None
    return path


def on_runner() -> bool:
    return any(os.environ.get(key, "").strip().lower() not in ("", "0", "false") for key in RUNNER_MARKERS)


def miss_path() -> str:
    """Where a failed read is remembered: the temp folder, per user, not HOME, which tests reset per run."""
    uid = os.getuid() if hasattr(os, "getuid") else 0
    return os.path.join(tempfile.gettempdir(), f"cmux-private-names-miss-{uid}")


def fetch_checker() -> str | None:
    # A CI job's token reads only this repository, so the fetch always fails there, caches nothing and would
    # run again on every call, each one spent from the repository's shared REST budget: 234 calls in one
    # cmux-next guards job (run 48869178671), then, with GITHUB_ACTIONS cleared by the pre-push gate's tests,
    # 714 in one pr pipeline linux job (2026-12-13). The pull request's private-names check reads it.
    if on_runner():
        return None
    marker = miss_path()
    try:
        if time.time() - os.path.getmtime(marker) < CHECKER_MISS_S:
            return None
    except OSError:
        pass
    try:
        done = subprocess.run(["gh", "api", CHECKER_API, "-H", "Accept: application/vnd.github.raw"],
                              capture_output=True, text=True, timeout=CHECKER_FETCH_S, check=False)
    except (OSError, subprocess.SubprocessError):
        done = None
    if done is not None and done.returncode == 0 and "def main" in done.stdout:
        try:
            os.remove(marker)
        except OSError:
            pass
        return done.stdout
    try:
        with open(marker, "w", encoding="utf-8"):
            pass
    except OSError:
        pass
    return None


def private_pass(root: str, checker: str | None) -> tuple[int, str]:
    """(exit code, what to print) of the maintainers' list over the tree at `root`."""
    if checker is None:
        return 0, "Maintainers' name list: not readable here, skipped (the pull request's private-names check reads it)"
    try:
        done = subprocess.run([sys.executable, "-I", checker, "check-tree", root], capture_output=True, text=True,
                              timeout=CHECKER_RUN_S, check=False)
    except (OSError, subprocess.SubprocessError):
        return 0, "Maintainers' name list: its checker did not finish here, skipped"
    if done.returncode == 1:
        return 1, (done.stdout.rstrip() + "\nEach line above names a machine, a vendor or an internal address where "
                   "public sample data never does; use a neutral name (host-a, build-box, example.ts.net).")
    if done.returncode != 0:  # a checker older than check-tree, or one that could not run
        return 0, "Maintainers' name list: its checker has no tree pass here, skipped"
    return 0, "Maintainers' name list: ok"


def main(argv: list[str]) -> int:
    root = os.path.abspath(argv[1] if len(argv) > 1 else os.path.join(os.path.dirname(__file__), "../.."))
    hits, count = scan(root)
    for hit in hits:
        print(hit)
    code, said = private_pass(root, private_checker())
    print(said)
    if hits:
        print(f"{len(hits)} machine name(s) in gallery fixtures; rename each to a neutral machine name.",
              file=sys.stderr)
        return 1
    if code:
        return code
    print(f"Fixture host names: ok ({count} fixture files)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
