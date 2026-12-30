#!/usr/bin/env python3
"""Module maps: a short map of every meaningful directory of the repo at one commit, for agents reading the code.

    python3 scripts/code-index/module_maps.py generate --checkout . --sha SHA --out maps.json.gz [--days 30]

A map (at most ~40 lines) holds: purpose (the directory's README/AGENTS.md/CLAUDE.md, a package description, or the
top doc comment of its main file, else its declared names), entry points (top-level types and functions, file:line),
the files in it, hot paths (the most-changed files over --days of first-parent history), the files outside it most
often changed in the same commit, owners (CODEOWNERS plus the top recent authors, GitHub logins only), the tests
that cover it (tests inside it, test files named for it, docs/benches/relevance-map.toml) and its child maps.
Vendored, generated, build-output and asset directories get none.

Maps are generated per commit and never committed: with ~270 merges a day, thousands of MAP.md files would conflict
constantly. code-index-module-maps.yml generates them for the feat-cmux-next tip and saves them to the NEXT cache
bucket (namespace code-index, key cmux-module-maps-<sha>, pointer latest/cmux-module-maps-). Every map names its
commit. The checkout needs history back --days (a blobless shallow fetch is enough). Python 3.9+, stdlib only.
"""
from __future__ import annotations

import argparse
import collections
import fnmatch
import functools
import gzip
import json
import os
import re
import stat
import subprocess
import sys
import time
from pathlib import Path

SCHEMA = 1
DEFAULT_REPO = "manaflow-ai/cmux"
MAX_LINES = 40
CO_MAX = 40
GENERIC = {"src", "lib", "core", "test", "tests", "sources", "app", "main", "packages", "crates", "scripts", "docs",
           "utils", "util", "common", "shared", "server", "client", "components", "ui", "api", "types", "models"}

CODE_EXT = {"swift": "swift", "rs": "rust", "ts": "ts", "tsx": "ts", "go": "go", "js": "js", "jsx": "js",
            "mjs": "js", "py": "py", "m": "objc", "mm": "objc", "c": "c", "h": "c", "cpp": "c", "zig": "zig",
            "kt": "kotlin", "java": "java", "sh": "sh"}
# A path component that makes everything under it vendored, generated, build output or assets (case-insensitive).
SKIP_PARTS = {"vendor", "vendored", "third_party", "third-party", "thirdparty", "node_modules", "pods", "carthage",
              "build", "dist", "out", ".build", "target", "generated", "__generated__", "gen", "assets", "images",
              "art", "fixtures", "testdata", "__snapshots__", "snapshots", "golden", "goldens", "locales", "i18n",
              "l10n", "fonts", "icons", "media", "screenshots", "deriveddata", ".next", "coverage"}
SKIP_SUFFIX = (".xcassets", ".lproj", ".xcodeproj", ".xcworkspace", ".icon", ".bundle", ".framework",
               ".xcframework", ".appiconset", ".imageset")
KEEP_HIDDEN = {".github"}
TEST_RE = re.compile(r"(^|/)(tests?|__tests__|spec|specs|e2e|[A-Za-z0-9_]+Tests|[A-Za-z0-9_]+UITests)/"
                     r"|(_test\.go|_test\.rs|\.test\.[jt]sx?|\.spec\.[jt]sx?|Tests?\.swift|_test\.py|^test_[^/]*\.py"
                     r"|/test_[^/]*\.py)$")
DOC_NAMES = ("README.md", "AGENTS.md", "CLAUDE.md", "README", "readme.md", "MAP.md")
BOT_RE = re.compile(r"\[bot\]|^bot@|github-actions|dependabot|renovate", re.I)
NOREPLY_RE = re.compile(r"^(?:\d+\+)?([A-Za-z0-9-]+)@users\.noreply\.github\.com$", re.I)

DECL = {
    "swift": re.compile(r"^(?:@\w+(?:\([^)]*\))?\s+)*(?:public\s+|open\s+|internal\s+)?(?:final\s+)?"
                        r"(class|struct|enum|protocol|actor)\s+([A-Z]\w*)"),
    "rust": re.compile(r"^pub(?:\(crate\))?\s+(?:async\s+)?(?:unsafe\s+)?(fn|struct|enum|trait|type|mod)\s+(\w+)"),
    "ts": re.compile(r"^export\s+(?:default\s+)?(?:async\s+)?(?:abstract\s+)?"
                     r"(function|class|const|interface|type|enum)\s+(\w+)"),
    "js": re.compile(r"^export\s+(?:default\s+)?(?:async\s+)?(function|class|const)\s+(\w+)"),
    "go": re.compile(r"^(func|type)\s+(?:\([^)]*\)\s*)?([A-Z]\w*)"),
    "py": re.compile(r"^(def|class)\s+([A-Za-z]\w*)"),
}
_DECL_PREFIX = {
    "rust": "pub",
    "ts": "export",
    "js": "export",
    "py": ("def", "class"),
    "go": ("func", "type"),
}
_SWIFT_DECL_FIRST = frozenset("@poifcsea")
_RULE_LINE_RE = re.compile(r"[-=*_]{3,}")
_WS_RE = re.compile(r"\s+")
_MD_LINK_RE = re.compile(r"\[([^\]]+)\]\([^)]+\)")
_PY_DOC_RE = re.compile(r'\s*(?:#[^\n]*\n)*\s*(?:"""|\'\'\')(.*?)(?:"""|\'\'\')', re.S)
_BOILERPLATE_RE = re.compile(
    r"(?i)created by|copyright|\.swift$|\.ts$|\.rs$|license|spdx|^import\b|swiftlint|eslint|biome-ignore|@ts-"
)
_TOML_DESC_RE = re.compile(r'^description\s*=\s*"([^"]+)"', re.M)
_SYM_TRAIL_RE = re.compile(r"[^\w]+$")
_TEST_EXT_RE = re.compile(r"\.[a-z]+$")
_O_NOFOLLOW = getattr(os, "O_NOFOLLOW", 0)
KIND_RANK = {"class": 0, "struct": 0, "actor": 0, "protocol": 1, "trait": 1, "interface": 1, "enum": 2, "type": 2,
             "mod": 3, "fn": 3, "func": 3, "function": 3, "def": 3, "const": 4}


def say(message: str) -> None:
    print(f"module-maps: {message}", file=sys.stderr, flush=True)


def git(top: str | Path, *args: str, timeout: float = 1800) -> str:
    got = subprocess.run(["git", "-C", str(top), *args], capture_output=True,
                         text=True, errors="surrogateescape", timeout=timeout)
    if got.returncode != 0:
        raise RuntimeError(f"git {' '.join(args[:3])}: {got.stderr.strip()[-300:]}")
    return got.stdout


# ---------------------------------------------------------------------------------------------------------------
# Which directories get a map


@functools.lru_cache(maxsize=2048)
def _fnmatch_match(pat: str):
    return re.compile(fnmatch.translate(os.path.normcase(pat))).match


@functools.lru_cache(maxsize=256)
def _compiled_gen_patterns(pats: tuple[str, ...]) -> tuple[tuple[object, object], ...]:
    return tuple((_fnmatch_match(p), _fnmatch_match(p.rstrip("/*"))) for p in pats)


def skipped(dirpath: str, gen_patterns: list[str]) -> bool:
    for part in dirpath.split("/"):
        low = part.lower()
        if low in SKIP_PARTS or low.endswith(SKIP_SUFFIX):
            return True
        if part.startswith(".") and part not in KEEP_HIDDEN:
            return True
    if not gen_patterns:
        return False
    probe = dirpath + "/x"
    for m_probe, m_dir in _compiled_gen_patterns(tuple(gen_patterns)):
        if m_probe(probe) is not None or m_dir(dirpath) is not None:
            return True
    return False


def generated_patterns(text: str) -> list[str]:
    """.gitattributes patterns marked linguist-generated or linguist-vendored, as fnmatch globs."""
    out = []
    for line in text.splitlines():
        parts = line.split()
        if len(parts) >= 2 and any(a in ("linguist-generated", "linguist-vendored", "linguist-generated=true",
                                         "linguist-vendored=true") for a in parts[1:]):
            p = parts[0].lstrip("/")
            out.append(p if "/" in p or "*" in p else f"*{p}*")
    return out


def ext_of(path: str) -> str:
    base = path.rsplit("/", 1)[-1]
    return base.rsplit(".", 1)[-1].lower() if "." in base else ""


def parents(path: str):
    parts = path.split("/")[:-1]
    for i in range(1, len(parts) + 1):
        yield "/".join(parts[:i])


def _parents_of_dir(d: str, cache: dict[str, tuple[str, ...]]) -> tuple[str, ...]:
    hit = cache.get(d)
    if hit is not None:
        return hit
    if not d:
        cache[d] = ()
        return ()
    parts = d.split("/")
    ps = tuple("/".join(parts[:i]) for i in range(1, len(parts) + 1))
    cache[d] = ps
    return ps


def mapped_dirs(files: list[str], gen_patterns: list[str], min_code: int = 2) -> list[str]:
    """Every dir with >= MIN_CODE code files under it (top-level dirs always), minus skipped ones and pass-through
    dirs (no file of their own and exactly one child dir)."""
    code_under: collections.Counter = collections.Counter()
    own_files: collections.Counter = collections.Counter()
    children: dict[str, set] = collections.defaultdict(set)
    pcache: dict[str, tuple[str, ...]] = {"": ()}
    code_ext = CODE_EXT
    for f in files:
        slash = f.rfind("/")
        if slash == -1:
            continue
        pdir = f[:slash]
        ps = pcache.get(pdir)
        if ps is None:
            ps = _parents_of_dir(pdir, pcache)
            for i in range(len(ps) - 1):
                children[ps[i]].add(ps[i + 1])
        own_files[pdir] += 1
        base = f[slash + 1:]
        dot = base.rfind(".")
        if dot != -1 and base[dot + 1:].lower() in code_ext:
            for d in ps:
                code_under[d] += 1
    keep = []
    for d in sorted(set(own_files) | set(children)):
        top = "/" not in d
        if skipped(d, gen_patterns):
            continue
        if not top and code_under[d] < min_code:
            continue
        if not top and own_files[d] == 0 and len(children[d]) == 1:
            continue
        keep.append(d)
    return keep


# ---------------------------------------------------------------------------------------------------------------
# Reading a dir


def first_paragraph(text: str, limit: int = 260) -> str:
    lines, started = [], False
    in_front = text.startswith("---\n")
    for raw in text.splitlines()[1 if in_front else 0:]:
        line = raw.strip()
        if in_front:
            if line == "---":
                in_front = False
            continue
        if not line:
            if started:
                break
            continue
        if line.startswith(("#", "<", "![", "[![", "```", "|", ">", "---", "===")) or _RULE_LINE_RE.fullmatch(line):
            if started:
                break
            continue
        lines.append(line)
        started = True
    out = _WS_RE.sub(" ", " ".join(lines))
    if "[" in out:
        out = _MD_LINK_RE.sub(r"\1", out)
    return out if len(out) <= limit else out[:limit - 1].rsplit(" ", 1)[0] + "…"


def doc_comment(text: str, lang: str) -> str:
    """The top doc comment of a source file: Rust //!, Go // Package, Python docstring, a leading /** */ or ///
    block, or Swift's header block without Xcode boilerplate."""
    if lang == "py":
        m = _PY_DOC_RE.match(text)
        return first_paragraph(m.group(1)) if m else ""
    lines = text.split("\n", 80)[:80]
    picked = []
    if lang in ("rust", "go"):
        for line in lines:
            s = line.strip()
            if lang == "rust" and s.startswith("//!"):
                picked.append(s[3:].strip())
                continue
            if lang == "go" and s.startswith("// Package"):
                picked.append(s[2:].strip())
                continue
            if picked and s.startswith("//"):
                picked.append(s.lstrip("/").strip())
                continue
            if picked:
                break
    if picked:
        return first_paragraph("\n".join(picked))
    block, inside = [], False
    for line in lines:
        s = line.strip()
        if not inside and s.startswith("/**"):
            inside = True
            s = s[3:]
        if inside:
            end = "*/" in s
            block.append(s.split("*/")[0].lstrip("*").strip())
            if end:
                break
            continue
        if s.startswith("///"):
            block.append(s[3:].strip())
            continue
        if block:
            break
        if s.startswith("//"):
            body = s.lstrip("/").strip()
            if not body or _BOILERPLATE_RE.search(body):
                continue
            block.append(body)
            continue
        if s.startswith(("import ", "use ", "package ", "#", "@file")) or not s:
            continue
        break
    return first_paragraph("\n".join(block)) if block else ""


def manifest_description(name: str, text: str) -> str:
    if name == "package.json":
        try:
            return str(json.loads(text).get("description") or "")
        except ValueError:
            return ""
    m = _TOML_DESC_RE.search(text)
    return m.group(1) if m else ""


def read_text(root: Path | str, rel: str, cap: int = 400_000) -> str:
    """Read a regular non-symlink UTF-8 file via raw fd syscalls (openat+fstat+read+close, no lstat/ioctl/lseek)."""
    try:
        fd = os.open(f"{root}/{rel}", os.O_RDONLY | _O_NOFOLLOW)
    except OSError:
        return ""
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_size > cap:
            return ""
        sz = st.st_size
        if sz == 0:
            return ""
        chunk = os.read(fd, sz)
        if len(chunk) < sz:
            parts = [chunk]
            rem = sz - len(chunk)
            while rem > 0:
                more = os.read(fd, rem)
                if not more:
                    break
                parts.append(more)
                rem -= len(more)
            chunk = b"".join(parts)
        text = chunk.decode("utf-8", errors="replace")
        if "\r" in text:
            text = text.replace("\r\n", "\n").replace("\r", "\n")
        return text
    except OSError:
        return ""
    finally:
        os.close(fd)


def declarations(text: str, lang: str) -> list[tuple[int, str, str]]:
    rx = DECL.get(lang)
    if not rx:
        return []
    match = rx.match
    out: list[tuple[int, str, str]] = []
    prefix = _DECL_PREFIX.get(lang)
    if prefix is not None:
        for i, line in enumerate(text.splitlines(), 1):
            if line.startswith(prefix):
                m = match(line)
                if m:
                    name = m.group(2)
                    if not name.startswith("_"):
                        out.append((i, m.group(1), name))
        return out
    if lang == "swift":
        first = _SWIFT_DECL_FIRST
        for i, line in enumerate(text.splitlines(), 1):
            if line and line[0] in first:
                m = match(line)
                if m:
                    name = m.group(2)
                    if not name.startswith("_"):
                        out.append((i, m.group(1), name))
        return out
    for i, line in enumerate(text.splitlines(), 1):
        m = match(line)
        if m:
            name = m.group(2)
            if not name.startswith("_"):
                out.append((i, m.group(1), name))
    return out


# ---------------------------------------------------------------------------------------------------------------
# Owners


def codeowners_rules(text: str) -> list[tuple[str, list[str]]]:
    rules = []
    for line in text.splitlines():
        line = line.split("#", 1)[0].strip()
        if not line:
            continue
        parts = line.split()
        rules.append((parts[0], [o for o in parts[1:] if o.startswith("@")]))
    return rules


@functools.lru_cache(maxsize=2048)
def _codeowners_pat_re(pat: str) -> re.Pattern[str]:
    anchored = pat.startswith("/") or "/" in pat.rstrip("/")
    p = pat.lstrip("/")
    if p.endswith("/"):
        p += "**"
    cands = (p,) if anchored else (p, "**/" + p)
    parts = []
    for c in cands:
        g = c.replace("**/", "\0").replace("**", "\1")
        rx = re.escape(g).replace(r"\*", "[^/]*").replace(r"\?", "[^/]").replace("\0", "(?:.*/)?").replace(
            "\1", ".*")
        parts.append(f"(?:{rx})(?:/.*)?")
    return re.compile("^(?:" + "|".join(parts) + r")\Z")


def codeowners_for(rules: list[tuple[str, list[str]]], d: str) -> list[str]:
    """The last matching CODEOWNERS rule for a file directly in D (gitignore-style, the common cases)."""
    probe = d + "/x"
    for pat, owners in reversed(rules):
        if _codeowners_pat_re(pat).match(probe) is not None:
            return owners
    return []


def login_of(email: str, name: str, names_to_login: dict[str, str]) -> str | None:
    m = NOREPLY_RE.match(email or "")
    if m:
        return m.group(1)
    return names_to_login.get(name)


# ---------------------------------------------------------------------------------------------------------------
# Generate


def history(top: str, sha: str, days: int) -> tuple[dict, dict, dict, list]:
    """Per file: commits over DAYS (first parent) and authors; per file: newest commit time; commits seen."""
    raw = git(top, "log", "--first-parent", f"--since={days}.days.ago", "--no-renames", "--format=%x00%H%x09%ct%x09%ae%x09%an%x09%P",
              "--name-only", sha)
    churn: collections.Counter = collections.Counter()
    authors: dict[str, collections.Counter] = collections.defaultdict(collections.Counter)
    newest: dict[str, int] = {}
    names_to_login: dict[str, str] = {}
    commits = []
    for block in raw.split("\0")[1:]:
        head, _, rest = block.partition("\n")
        h, ct, email, name, par = (head.split("\t") + ["", "", "", "", ""])[:5]
        if not par.strip():
            continue  # a root, or a shallow clone's boundary: its diff is the whole tree, not a change
        commits.append((h, int(ct or 0), email, name, [f for f in rest.splitlines() if f]))
        m = NOREPLY_RE.match(email)
        if m and name:
            names_to_login.setdefault(name, m.group(1))
    for h, ct, email, name, paths in commits:
        bot = bool(BOT_RE.search(email) or BOT_RE.search(name))
        who = None if bot else login_of(email, name, names_to_login)
        for f in paths:
            churn[f] += 1
            newest.setdefault(f, ct)
            if who:
                authors[f][who] += 1
    return churn, authors, newest, commits


def relevance_areas(text: str) -> list[dict]:
    try:
        import tomllib
    except ImportError:
        return []
    try:
        data = tomllib.loads(text)
    except Exception:  # noqa: BLE001 - a broken map is the repo's own check
        return []
    areas = data.get("area") or data.get("areas") or []
    return [a for a in areas if isinstance(a, dict)]


def _compile_areas(areas: list[dict]) -> list[tuple[list[tuple[object, object, str]], list[str]]]:
    compiled: list[tuple[list[tuple[object, object, str]], list[str]]] = []
    for a in areas:
        globs = a.get("paths") or a.get("globs") or []
        matchers = []
        for g in globs:
            if isinstance(g, str):
                stripped = g.rstrip("/*")
                matchers.append((_fnmatch_match(g), _fnmatch_match(stripped), stripped))
        if not matchers:
            continue
        extra: list[str] = []
        for key in ("tests", "test", "benches"):
            v = a.get(key) or []
            extra.extend(str(x) for x in (v if isinstance(v, list) else [v]))
        name = a.get("name")
        if name:
            extra.append(f"(area {name})")
        compiled.append((matchers, extra))
    return compiled


def _area_tests_compiled(compiled: list[tuple[list[tuple[object, object, str]], list[str]]], d: str) -> list[str]:
    if not compiled:
        return []
    out: list[str] = []
    probe = d + "/x"
    for matchers, extra in compiled:
        for m_probe, m_dir, stripped in matchers:
            if stripped == d or m_probe(probe) is not None or m_dir(d) is not None:
                out.extend(extra)
                break
    return out


def area_tests(areas: list[dict], d: str) -> list[str]:
    return _area_tests_compiled(_compile_areas(areas), d)


def short(path: str, d: str) -> str:
    return path[len(d) + 1:] if path.startswith(d + "/") else path


def generate(top: str, sha: str, days: int = 30, repo: str = DEFAULT_REPO, ref: str = "",
             index: dict | None = None) -> dict:
    t0 = time.monotonic()
    root = Path(top)
    listed = git(top, "ls-tree", "-r", "-z", "--format=%(objecttype)\t%(objectsize)\t%(path)", sha)
    files, size = [], {}
    for entry in listed.split("\0"):
        if not entry:
            continue
        kind, sz, path = entry.split("\t", 2)
        if kind == "blob":
            files.append(path)
            size[path] = int(sz) if sz.isdigit() else 0
    commit_time = int(git(top, "show", "-s", "--format=%ct", sha).strip() or 0)
    gen = generated_patterns(read_text(root, ".gitattributes"))
    dirs = mapped_dirs(files, gen)
    dirset = set(dirs)
    churn, authors, newest, commits = history(top, sha, days)
    n_commits = len(commits)
    owners_text = ""
    for p in (".github/CODEOWNERS", "CODEOWNERS", "docs/CODEOWNERS"):
        if p in size:
            owners_text = read_text(root, p)
            break
    if not owners_text:
        for p in (".github/CODEOWNERS", "CODEOWNERS", "docs/CODEOWNERS"):
            t = read_text(root, p)
            if t:
                owners_text = t
                break
    rules = codeowners_rules(owners_text)
    compiled_rules = [( _codeowners_pat_re(pat), owners) for pat, owners in reversed(rules)]
    areas = relevance_areas(read_text(root, "docs/benches/relevance-map.toml"))
    compiled_areas = _compile_areas(areas)

    # Single pass for by_dir, tests_all, and subtree aggregates (with cached parent chains per unique dir).
    by_dir: dict[str, list[str]] = collections.defaultdict(list)  # files directly in the dir
    tests_all: list[str] = []
    sub_code: dict[str, collections.Counter] = collections.defaultdict(collections.Counter)
    sub_files: collections.Counter = collections.Counter()
    sub_hot: dict[str, list] = collections.defaultdict(list)
    sub_auth: dict[str, collections.Counter] = collections.defaultdict(collections.Counter)
    sub_tests: dict[str, list] = collections.defaultdict(list)
    sub_newest: dict[str, int] = {}
    pcache: dict[str, tuple[str, ...]] = {"": ()}
    code_ext = CODE_EXT
    test_search = TEST_RE.search
    for f in files:
        slash = f.rfind("/")
        if slash == -1:
            pdir = ""
            base = f
        else:
            pdir = f[:slash]
            base = f[slash + 1:]
        by_dir[pdir].append(f)
        dot = base.rfind(".")
        lang = code_ext.get(base[dot + 1:].lower()) if dot != -1 else None
        is_test = lang is not None and test_search(f) is not None
        if is_test:
            tests_all.append(f)
        if not pdir:
            continue
        ps = pcache.get(pdir)
        if ps is None:
            ps = _parents_of_dir(pdir, pcache)
        has_churn = bool(churn.get(f))
        f_auth = authors.get(f) if has_churn else None
        f_new = newest.get(f)
        for d in ps:
            sub_files[d] += 1
            if lang:
                sub_code[d][lang] += 1
            if has_churn:
                sub_hot[d].append(f)
                if f_auth:
                    sub_auth[d].update(f_auth)
            if is_test:
                sub_tests[d].append(f)
            if f_new is not None and f_new > sub_newest.get(d, 0):
                sub_newest[d] = f_new

    test_index = _build_test_index(tests_all)

    # Co-change: per mapped dir, the files outside it most often changed in the same commit as a file in it
    # (commits of <= CO_MAX files: a mass rename or format says nothing about coupling).
    leaf_cache: dict[str, str | None] = {}

    def leaf(f: str) -> str | None:
        slash = f.rfind("/")
        if slash == -1:
            return None
        p = f[:slash]
        hit = leaf_cache.get(p)
        if hit is None and p not in leaf_cache:
            hit = leaf_cache[p] = nearest(dirset, p)
        return hit

    co: dict[str, collections.Counter] = collections.defaultdict(collections.Counter)
    for _, _, _, _, paths in commits:
        if len(paths) > CO_MAX or len(paths) < 2:
            continue
        here: set[str] = set()
        valid: list[str] = []
        for f in paths:
            lf = leaf(f)
            if lf is not None:
                here.add(lf)
                if f in size:
                    valid.append(f)
        for d in here:
            d_prefix = d + "/"
            co_d = co[d]
            for f in valid:
                if not f.startswith(d_prefix):
                    co_d[f] += 1

    child_of: dict[str, list[str]] = collections.defaultdict(list)
    for d in dirs:
        p = d.rsplit("/", 1)[0] if "/" in d else ""
        while p and p not in dirset:
            p = p.rsplit("/", 1)[0] if "/" in p else ""
        child_of[p].append(d)

    index_by_dir = _index_decls_by_dir(index) if index else None
    root_str = str(root)
    purposes: dict[str, tuple[str, str]] = {}
    entries: dict[str, list] = {}
    for d in dirs:
        own = by_dir.get(d, ())
        own_set = set(own)
        purpose, source = "", ""
        for name in DOC_NAMES:
            cand = f"{d}/{name}"
            if cand in own_set:
                purpose = first_paragraph(read_text(root_str, cand))
                if purpose:
                    source = cand
                    break
        if not purpose:
            for name in ("Cargo.toml", "package.json", "pyproject.toml"):
                cand = f"{d}/{name}"
                if cand in own_set:
                    purpose = manifest_description(name, read_text(root_str, cand))
                    if purpose:
                        source = cand
                        break
        base = d.rsplit("/", 1)[-1]
        mains = [f"{d}/{n}" for n in ("lib.rs", "main.rs", "mod.rs", "src/lib.rs", "src/main.rs", "doc.go", "main.go",
                                      "index.ts", "index.tsx", "__init__.py", f"{base}.swift", f"{base}.ts",
                                      f"{base}.rs", f"{base.lower()}.go", "App.swift")]
        mains_set = set(mains)
        idx_decls = index_by_dir.get(d) if index_by_dir is not None else None
        decls = []
        if not idx_decls or not purpose:
            for f in sorted(own, key=lambda f: (-churn.get(f, 0), f)):
                if idx_decls and f not in mains_set:
                    continue
                lang = code_ext.get(ext_of(f))
                if not lang or test_search(f) or size.get(f, 0) > 400_000:
                    continue
                text = read_text(root_str, f)
                if not text:
                    continue
                if not purpose and f in mains_set:
                    purpose = doc_comment(text, lang)
                    if purpose:
                        source = f
                        if idx_decls:
                            break
                if not idx_decls:
                    f_churn = -churn.get(f, 0)
                    for line, kind, name in declarations(text, lang):
                        decls.append((KIND_RANK.get(kind, 5), f_churn, f, line, kind, name))
        if not purpose:
            for f in mains:
                if f in size and f not in own_set:
                    text = read_text(root_str, f)
                    purpose = doc_comment(text, code_ext.get(ext_of(f), "")) if text else ""
                    if purpose:
                        source = f
                        break
        if idx_decls:
            decls = list(idx_decls)
        decls.sort(key=lambda x: (x[0], x[1], x[2], x[3]))
        entries[d] = decls
        if not purpose and decls:
            names = []
            seen_names: set[str] = set()
            for x in decls:
                xn = x[5]
                if xn not in seen_names:
                    seen_names.add(xn)
                    names.append(xn)
                    if len(names) > 6:
                        break
            purpose = "defines " + ", ".join(names[:6]) + ("…" if len(names) > 6 else "")
            source = "derived from its declarations"
        purposes[d] = (purpose, source)

    maps = {}
    for d in dirs:
        probe = d + "/x"
        owners: list[str] = []
        for pat_re, rule_owners in compiled_rules:
            if pat_re.match(probe) is not None:
                owners = rule_owners
                break
        maps[d] = {
            "md": render(d, repo, sha, commit_time, days, purposes, entries.get(d, []), sub_files[d], sub_code[d],
                         sub_hot[d], churn, sub_auth[d], owners,
                         _tests_for_indexed(d, sub_tests[d], test_index, compiled_areas),
                         child_of.get(d, []), by_dir.get(d, []), co.get(d), sub_hot=sub_hot),
            "newest_change": sub_newest.get(d, 0),
        }
    root_children = child_of.get("", [])
    maps[""] = {"md": render_root(repo, sha, commit_time, root_children, purposes, sub_files, sub_hot), "newest_change": 0}
    return {"schema": SCHEMA, "repo": repo, "sha": sha, "ref": ref, "commit_time": commit_time,
            "generated_at": int(time.time()), "days": days, "commits": n_commits, "files": len(files),
            "dirs": len(dirs), "seconds": round(time.monotonic() - t0, 1), "maps": maps}


def _index_decls_by_dir(index: dict) -> dict[str, list]:
    """Single-pass directory index over code-index symbols (eliminates O(dirs * symbols) scanning)."""
    files = index.get("files") or []
    n_files = len(files)
    by_dir: dict[str, list] = collections.defaultdict(list)
    for sym, entry in (index.get("symbols") or {}).items():
        ds = entry.get("d")
        if not ds:
            continue
        fi, line = ds[0]
        f = files[fi] if fi < n_files else ""
        d = f.rsplit("/", 1)[0]
        name = _SYM_TRAIL_RE.sub("", sym.split()[-1]).rsplit("/", 1)[-1].rsplit("#", 1)[-1].rstrip("().")
        refs = len(entry.get("r", ()))
        by_dir[d].append((0, -refs, f, line, "def", name or sym))
    return by_dir


def index_decls(index: dict, d: str, churn) -> list:
    """Definitions under D from a blast_radius/code-index file (files list + symbols with d=[[fi, line]])."""
    files = index.get("files") or []
    n_files = len(files)
    out = []
    for sym, entry in (index.get("symbols") or {}).items():
        for fi, line in entry.get("d", [])[:1]:
            f = files[fi] if fi < n_files else ""
            if f.rsplit("/", 1)[0] == d:
                name = _SYM_TRAIL_RE.sub("", sym.split()[-1]).rsplit("/", 1)[-1].rsplit("#", 1)[-1].rstrip("().")
                refs = len(entry.get("r", []))
                out.append((0, -refs, f, line, "def", name or sym))
    return out


_TEST_STEM_SUFFIXES = ("tests", "test", "_test", ".test", ".spec")


def _build_test_index(tests_all: list[str]) -> dict[str, list[str]]:
    """Pre-index tests_all by lowercase directory/stem keys so per-directory test lookup is O(matches)."""
    idx: dict[str, list[str]] = collections.defaultdict(list)
    for t in tests_all:
        tl = t.lower()
        keys: set[str] = set()
        parts = tl.split("/")
        for seg in parts[1:-1]:
            if seg.endswith("tests") and len(seg) > 5:
                keys.add(seg[:-5])
                if seg.endswith("_tests") and len(seg) > 6:
                    keys.add(seg[:-6])
        fname = parts[-1]
        m = _TEST_EXT_RE.search(fname)
        if m:
            stem = fname[:m.start()]
            cands = (stem, stem[5:]) if stem.startswith("test_") else (stem,)
            for c in cands:
                if len(c) >= 4:
                    keys.add(c)
                for suf in _TEST_STEM_SUFFIXES:
                    if c.endswith(suf) and len(c) - len(suf) >= 4:
                        keys.add(c[:-len(suf)])
        for k in keys:
            if len(k) >= 4 and k not in GENERIC:
                idx[k].append(t)
    return idx


def _tests_for_indexed(d: str, inside: list[str], test_index: dict[str, list[str]],
                       compiled_areas: list[tuple[list[tuple[object, object, str]], list[str]]]) -> list[str]:
    out: list[str] = []
    if inside:
        dirs = collections.Counter(t.rsplit("/", 1)[0] for t in inside)
        out += [f"{x}/ ({n})" for x, n in dirs.most_common(3)]
    base = d.rsplit("/", 1)[-1]
    if len(base) >= 4:
        b = base.lower()
        if b not in GENERIC:
            cands = test_index.get(b)
            if cands:
                d_prefix = d + "/"
                named = []
                for t in cands:
                    if not t.startswith(d_prefix):
                        named.append(t)
                        if len(named) == 4:
                            break
                out += named
    out += _area_tests_compiled(compiled_areas, d)[:4]
    seen, uniq = set(), []
    for x in out:
        if x not in seen:
            seen.add(x)
            uniq.append(x)
            if len(uniq) == 6:
                break
    return uniq


def tests_for(d: str, inside: list[str], tests_all: list[str], areas: list[dict]) -> list[str]:
    out = []
    if inside:
        dirs = collections.Counter(t.rsplit("/", 1)[0] for t in inside)
        out += [f"{x}/ ({n})" for x, n in dirs.most_common(3)]
    base = d.rsplit("/", 1)[-1]
    if len(base) >= 4 and base.lower() not in GENERIC:
        b = base.lower()
        d_prefix = d + "/"
        pat_tests = f"/{b}tests/"
        pat_utests = f"/{b}_tests/"
        pat_re = re.compile(rf"(^|/)(test_)?{re.escape(b)}(tests?|_test|\.test|\.spec)?\.[a-z]+$")
        named = []
        for t in tests_all:
            if t.startswith(d_prefix):
                continue
            tl = t.lower()
            if pat_tests in tl or pat_utests in tl or pat_re.search(tl):
                named.append(t)
                if len(named) == 4:
                    break
        out += named
    out += area_tests(areas, d)[:4]
    seen, uniq = set(), []
    for x in out:
        if x not in seen:
            seen.add(x)
            uniq.append(x)
            if len(uniq) == 6:
                break
    return uniq


def render(d, repo, sha, commit_time, days, purposes, decls, n_files, code, hot, churn, auth, owners, tests,
           children, own=(), co=None, sub_hot=None) -> str:
    purpose, source = purposes[d]
    when = time.strftime("%Y-%m-%d", time.gmtime(commit_time))
    lines = [f"# {d}/  ({repo} @ {sha[:10]}, {when})"]
    lines.append(f"purpose: {purpose or '(none found)'}" + (f"  [{source}]" if source else ""))
    langs = ", ".join(f"{k} {v}" for k, v in code.most_common(4))
    lines.append(f"size: {n_files} files" + (f" ({langs})" if langs else ""))
    if decls:
        lines.append("entry points:")
        seen = set()
        for _, _, f, line, kind, name in decls:
            if name in seen:
                continue
            seen.add(name)
            lines.append(f"- {kind} {name}  {short(f, d)}:{line}")
            if len(seen) >= 8:
                break
    if own:
        names = sorted((f.rsplit("/", 1)[-1] for f in own), key=lambda n: (-churn.get(f"{d}/{n}", 0), n))
        lines.append(f"files here ({len(names)}): " + ", ".join(names[:24]) + (" …" if len(names) > 24 else ""))
    hot_sorted = sorted(hot, key=lambda f: (-churn[f], f))[:6]
    if hot_sorted:
        lines.append(f"hot ({days}d commits): " + ", ".join(f"{short(f, d)} {churn[f]}" for f in hot_sorted))
    if co:
        lines.append("changed with (same commit, outside): " + ", ".join(f"{f} {n}" for f, n in co.most_common(5)))
    who = [f"{a} ({n})" for a, n in auth.most_common(4)]
    if owners or who:
        lines.append("owners: " + (("CODEOWNERS " + " ".join(owners)) if owners else "no CODEOWNERS rule")
                     + ("; recent: " + ", ".join(who) if who else ""))
    if tests:
        lines.append("tests: " + ", ".join(short(t, d) if not t.startswith("(") else t for t in tests))
    if children:
        lines.append("children:")
        room = MAX_LINES - len(lines) - 1
        if sub_hot is not None:
            ranked = sorted(children, key=lambda c: (-len(sub_hot.get(c, ())), c))
        else:
            ranked = sorted(children, key=lambda c: (-len(hot_of(c, hot)), c))
        for c in sorted(ranked[:room]):
            p = purposes.get(c, ("", ""))[0]
            lines.append(f"- {short(c, d)}/" + (f": {p[:110]}" if p else ""))
        if len(children) > room:
            lines.append(f"- … {len(children) - room} more (code-index map {d}/NAME)")
    return "\n".join(lines[:MAX_LINES]) + "\n"


def hot_of(child: str, hot: list[str]) -> list[str]:
    return [f for f in hot if f.startswith(child + "/")]


def render_root(repo, sha, commit_time, children, purposes, sub_files, sub_hot) -> str:
    when = time.strftime("%Y-%m-%d", time.gmtime(commit_time))
    lines = [f"# {repo} @ {sha[:10]} ({when}): top-level areas"]
    for c in sorted(children, key=lambda c: (-len(sub_hot.get(c, [])), c)):
        p = purposes.get(c, ("", ""))[0]
        lines.append(f"- {c}/ ({sub_files[c]} files, {len(sub_hot.get(c, []))} changed): {p[:120]}")
    return "\n".join(lines) + "\n"



def nearest(dirs: dict, d: str) -> str | None:
    d = d.strip("/")
    while True:
        if d in dirs:
            return d
        if not d:
            return None
        d = d.rsplit("/", 1)[0] if "/" in d else ""



def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = p.add_subparsers(dest="command", required=True)
    s = sub.add_parser("generate")
    s.add_argument("--checkout", required=True)
    s.add_argument("--sha", required=True)
    s.add_argument("--repo", default=DEFAULT_REPO)
    s.add_argument("--ref", default="")
    s.add_argument("--days", type=int, default=30)
    s.add_argument("--index", help="a code index (json.gz: files, symbols with d=[[file index, line]]) for entry points")
    s.add_argument("--out", required=True)
    a = p.parse_args(argv)
    index = json.loads(gzip.decompress(Path(a.index).read_bytes())) if a.index else None
    data = generate(a.checkout, a.sha, a.days, a.repo, a.ref, index)
    blob = gzip.compress(json.dumps(data, separators=(",", ":")).encode(), 9)
    Path(a.out).write_bytes(blob)
    lines = sorted(m["md"].count("\n") for m in data["maps"].values())
    say(f"{data['dirs']} maps of {data['files']} files, {data['commits']} commits in {a.days} d; {len(blob)} bytes gz; "
        f"lines p50 {lines[len(lines) // 2]} max {lines[-1]}; {data['seconds']} s")
    return 0


if __name__ == "__main__":
    sys.exit(main())
