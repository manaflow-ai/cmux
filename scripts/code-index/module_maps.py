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

--index takes the precise code index for the same commit (cmux-infra tools/code_index.py: SQLite, .sqlite or
.sqlite.gz) or a blast_radius json.gz. With the SQLite index a map's entry points are its most-referenced definitions
(references from other files) and its tests include the test files that reference its code most.
"""
from __future__ import annotations

import argparse
import collections
import fnmatch
import gzip
import json
import os
import re
import sqlite3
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


def skipped(dirpath: str, gen_patterns: list[str]) -> bool:
    for part in dirpath.split("/"):
        low = part.lower()
        if low in SKIP_PARTS or low.endswith(SKIP_SUFFIX):
            return True
        if part.startswith(".") and part not in KEEP_HIDDEN:
            return True
    return any(fnmatch.fnmatch(dirpath + "/x", p) or fnmatch.fnmatch(dirpath, p.rstrip("/*")) for p in gen_patterns)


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


def mapped_dirs(files: list[str], gen_patterns: list[str], min_code: int = 2) -> list[str]:
    """Every dir with >= MIN_CODE code files under it (top-level dirs always), minus skipped ones and pass-through
    dirs (no file of their own and exactly one child dir)."""
    code_under: collections.Counter = collections.Counter()
    own_files: collections.Counter = collections.Counter()
    children: dict[str, set] = collections.defaultdict(set)
    for f in files:
        ps = list(parents(f))
        if ps:
            own_files[ps[-1]] += 1
        for i, d in enumerate(ps):
            if i + 1 < len(ps):
                children[d].add(ps[i + 1])
            if ext_of(f) in CODE_EXT:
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
        if line.startswith(("#", "<", "![", "[![", "```", "|", ">", "---", "===")) or re.fullmatch(r"[-=*_]{3,}", line):
            if started:
                break
            continue
        lines.append(line)
        started = True
    out = re.sub(r"\s+", " ", " ".join(lines))
    out = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", out)
    return out if len(out) <= limit else out[:limit - 1].rsplit(" ", 1)[0] + "…"


def doc_comment(text: str, lang: str) -> str:
    """The top doc comment of a source file: Rust //!, Go // Package, Python docstring, a leading /** */ or ///
    block, or Swift's header block without Xcode boilerplate."""
    lines = text.splitlines()[:80]
    if lang == "py":
        m = re.match(r'\s*(?:#[^\n]*\n)*\s*(?:"""|\'\'\')(.*?)(?:"""|\'\'\')', text, re.S)
        return first_paragraph(m.group(1)) if m else ""
    picked = []
    for line in lines:
        s = line.strip()
        if lang == "rust" and s.startswith("//!"):
            picked.append(s[3:].strip())
            continue
        if lang == "go" and s.startswith("// Package"):
            picked.append(s[2:].strip())
            continue
        if picked and lang in ("rust", "go") and s.startswith("//"):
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
            if not body or re.search(r"(?i)created by|copyright|\.swift$|\.ts$|\.rs$|license|spdx|^import\b|"
                                     r"swiftlint|eslint|biome-ignore|@ts-", body):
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
    m = re.search(r'^description\s*=\s*"([^"]+)"', text, re.M)
    return m.group(1) if m else ""


def read_text(root: Path, rel: str, cap: int = 400_000) -> str:
    try:
        p = root / rel
        if p.is_symlink() or not p.is_file() or p.stat().st_size > cap:
            return ""
        return p.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return ""


def declarations(text: str, lang: str) -> list[tuple[int, str, str]]:
    rx = DECL.get(lang)
    if not rx:
        return []
    out = []
    for i, line in enumerate(text.splitlines(), 1):
        m = rx.match(line)
        if m and not m.group(2).startswith("_"):
            out.append((i, m.group(1), m.group(2)))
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


def codeowners_for(rules: list[tuple[str, list[str]]], d: str) -> list[str]:
    """The last matching CODEOWNERS rule for a file directly in D (gitignore-style, the common cases)."""
    probe = d + "/x"
    found: list[str] = []
    for pat, owners in rules:
        anchored = pat.startswith("/") or "/" in pat.rstrip("/")
        p = pat.lstrip("/")
        if p.endswith("/"):
            p += "**"
        cands = [p] if anchored else [p, "**/" + p]
        hit = False
        for c in cands:
            g = c.replace("**/", "\0").replace("**", "\1")
            rx = re.escape(g).replace(r"\*", "[^/]*").replace(r"\?", "[^/]").replace("\0", "(?:.*/)?").replace(
                "\1", ".*")
            if re.fullmatch(rx, probe) or re.fullmatch(rx + "(?:/.*)?", probe):
                hit = True
                break
        if hit:
            found = owners
    return found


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


def area_tests(areas: list[dict], d: str) -> list[str]:
    out = []
    for a in areas:
        globs = a.get("paths") or a.get("globs") or []
        if any(fnmatch.fnmatch(d + "/x", g) or fnmatch.fnmatch(d, g.rstrip("/*")) or g.rstrip("/*") == d
               for g in globs if isinstance(g, str)):
            for key in ("tests", "test", "benches"):
                v = a.get(key) or []
                out += [str(x) for x in (v if isinstance(v, list) else [v])]
            name = a.get("name")
            if name:
                out.append(f"(area {name})")
    return out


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
    owners_text = next((read_text(root, p) for p in (".github/CODEOWNERS", "CODEOWNERS", "docs/CODEOWNERS")
                        if (root / p).is_file()), "")
    rules = codeowners_rules(owners_text)
    areas = relevance_areas(read_text(root, "docs/benches/relevance-map.toml"))
    by_dir: dict[str, list[str]] = collections.defaultdict(list)  # files directly in the dir
    for f in files:
        by_dir[f.rsplit("/", 1)[0] if "/" in f else ""].append(f)
    tests_all = [f for f in files if TEST_RE.search(f) and ext_of(f) in CODE_EXT]

    # Subtree aggregates in one pass.
    sub_code: dict[str, collections.Counter] = collections.defaultdict(collections.Counter)
    sub_files: collections.Counter = collections.Counter()
    sub_hot: dict[str, list] = collections.defaultdict(list)
    sub_auth: dict[str, collections.Counter] = collections.defaultdict(collections.Counter)
    sub_tests: dict[str, list] = collections.defaultdict(list)
    sub_newest: dict[str, int] = {}
    for f in files:
        lang = CODE_EXT.get(ext_of(f))
        is_test = lang is not None and TEST_RE.search(f) is not None
        for d in parents(f):
            sub_files[d] += 1
            if lang:
                sub_code[d][lang] += 1
            if churn.get(f):
                sub_hot[d].append(f)
                sub_auth[d].update(authors.get(f, {}))
            if is_test:
                sub_tests[d].append(f)
            if f in newest and newest[f] > sub_newest.get(d, 0):
                sub_newest[d] = newest[f]

    # Co-change: per mapped dir, the files outside it most often changed in the same commit as a file in it
    # (commits of <= CO_MAX files: a mass rename or format says nothing about coupling).
    leaf_cache: dict[str, str | None] = {}

    def leaf(f: str) -> str | None:
        p = f.rsplit("/", 1)[0] if "/" in f else ""
        if p not in leaf_cache:
            leaf_cache[p] = nearest(dirset, p) if p else None
        return leaf_cache[p]

    co: dict[str, collections.Counter] = collections.defaultdict(collections.Counter)
    for _, _, _, _, paths in commits:
        if len(paths) > CO_MAX or len(paths) < 2:
            continue
        here = {leaf(f) for f in paths} - {None}
        for d in here:
            for f in paths:
                if not f.startswith(d + "/") and f in size and leaf(f) is not None:
                    co[d][f] += 1

    child_of: dict[str, list[str]] = collections.defaultdict(list)
    for d in dirs:
        p = d.rsplit("/", 1)[0] if "/" in d else ""
        while p and p not in dirset:
            p = p.rsplit("/", 1)[0] if "/" in p else ""
        child_of[p].append(d)

    purposes: dict[str, tuple[str, str]] = {}
    entries: dict[str, list] = {}
    for d in dirs:
        own = by_dir.get(d, [])
        purpose, source = "", ""
        for name in DOC_NAMES:
            if f"{d}/{name}" in own:
                purpose = first_paragraph(read_text(root, f"{d}/{name}"))
                if purpose:
                    source = f"{d}/{name}"
                    break
        if not purpose:
            for name in ("Cargo.toml", "package.json", "pyproject.toml"):
                if f"{d}/{name}" in own:
                    purpose = manifest_description(name, read_text(root, f"{d}/{name}"))
                    if purpose:
                        source = f"{d}/{name}"
                        break
        base = d.rsplit("/", 1)[-1]
        mains = [f"{d}/{n}" for n in ("lib.rs", "main.rs", "mod.rs", "src/lib.rs", "src/main.rs", "doc.go", "main.go",
                                      "index.ts", "index.tsx", "__init__.py", f"{base}.swift", f"{base}.ts",
                                      f"{base}.rs", f"{base.lower()}.go", "App.swift")]
        decls = []
        for f in sorted(own, key=lambda f: (-churn.get(f, 0), f)):
            lang = CODE_EXT.get(ext_of(f))
            if not lang or TEST_RE.search(f) or size.get(f, 0) > 400_000:
                continue
            text = read_text(root, f)
            if not text:
                continue
            if not purpose and f in mains:
                purpose = doc_comment(text, lang)
                if purpose:
                    source = f
            for line, kind, name in declarations(text, lang):
                decls.append((KIND_RANK.get(kind, 5), -churn.get(f, 0), f, line, kind, name))
        if not purpose:
            for f in mains:
                if f in size and f not in own:
                    text = read_text(root, f)
                    purpose = doc_comment(text, CODE_EXT.get(ext_of(f), "")) if text else ""
                    if purpose:
                        source = f
                        break
        if index:
            decls = (index["entries"].get(d, []) if "entries" in index else index_decls(index, d, churn)) or decls
        decls.sort(key=lambda x: (x[0], x[1], x[2], x[3]))
        entries[d] = decls
        if not purpose and decls:
            names = []
            for x in decls:
                if x[5] not in names:
                    names.append(x[5])
            purpose = "defines " + ", ".join(names[:6]) + ("…" if len(names) > 6 else "")
            source = "derived from its declarations"
        purposes[d] = (purpose, source)

    maps = {}
    for d in dirs:
        maps[d] = {
            "md": render(d, repo, sha, commit_time, days, purposes, entries.get(d, []), sub_files[d], sub_code[d],
                         sub_hot[d], churn, sub_auth[d], codeowners_for(rules, d), tests_for(d, sub_tests[d],
                                                                                              tests_all, areas,
                                                                                              covering(index, d)),
                         child_of.get(d, []), by_dir.get(d, []), co.get(d)),
            "newest_change": sub_newest.get(d, 0),
        }
    root_children = child_of.get("", [])
    maps[""] = {"md": render_root(repo, sha, commit_time, root_children, purposes, sub_files, sub_hot), "newest_change": 0}
    return {"schema": SCHEMA, "repo": repo, "sha": sha, "ref": ref, "commit_time": commit_time,
            "generated_at": int(time.time()), "days": days, "commits": n_commits, "files": len(files),
            "dirs": len(dirs), "seconds": round(time.monotonic() - t0, 1), "maps": maps}


def index_decls(index: dict, d: str, churn) -> list:
    """Definitions under D from a blast_radius/code-index file (files list + symbols with d=[[fi, line]])."""
    files = index.get("files") or []
    out = []
    for sym, entry in (index.get("symbols") or {}).items():
        for fi, line in entry.get("d", [])[:1]:
            f = files[fi] if fi < len(files) else ""
            if f.rsplit("/", 1)[0] == d:
                name = re.sub(r"[^\w]+$", "", sym.split()[-1]).rsplit("/", 1)[-1].rsplit("#", 1)[-1].rstrip("().")
                refs = len(entry.get("r", []))
                out.append((0, -refs, f, line, "def", name or sym))
    return out


ENTRY_KINDS = ("fn", "type", "method")  # a module is referenced by every path through it: noise
ENTRY_MAX = 12  # per directory, before render's cut to 8 names
COVER_MAX = 3


def sqlite_index(path: str | Path) -> dict:
    """Entry points and covering tests per directory from a code-index SQLite file (cmux-infra tools/code_index.py:
    files, syms, defs, refs). entries[d]: the definitions in D's own files, the most referenced from other files
    first. tests[d]: the test files outside D whose references land most on definitions under D (its subtree)."""
    path = Path(path)
    if path.suffix == ".gz":
        raw = path.with_suffix("")
        if not raw.exists():
            raw.write_bytes(gzip.decompress(path.read_bytes()))
        path = raw
    db = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
    try:
        files = dict(db.execute("SELECT id, path FROM files"))
        marks = ",".join("?" * len(ENTRY_KINDS))
        by_dir: dict[str, list] = collections.defaultdict(list)
        for fid, line, kind, name, refs in db.execute(
                "SELECT d.file, d.line, s.kind, s.name, (SELECT count(*) FROM refs r WHERE r.sym = d.sym AND "
                f"r.file != d.file) FROM defs d JOIN syms s ON s.id = d.sym WHERE s.kind IN ({marks})", ENTRY_KINDS):
            f = files.get(fid, "")
            if refs and name and not TEST_RE.search(f):
                by_dir[f.rsplit("/", 1)[0] if "/" in f else ""].append(
                    (0, -refs, f, line, KIND_WORD.get(kind, kind), name))
        entries = {d: sorted(x, key=lambda e: (e[1], e[2], e[3]))[:ENTRY_MAX] for d, x in by_dir.items()}
        db.execute("CREATE TEMP TABLE test_files(id INTEGER PRIMARY KEY)")
        db.executemany("INSERT INTO test_files VALUES (?)",
                       [(i,) for i, f in files.items() if TEST_RE.search(f) and ext_of(f) in CODE_EXT])
        hits: dict[str, collections.Counter] = collections.defaultdict(collections.Counter)
        for tid, fid, n in db.execute(
                "SELECT r.file, d.file, count(*) FROM refs r JOIN test_files t ON t.id = r.file "
                "JOIN defs d ON d.sym = r.sym WHERE d.file != r.file GROUP BY r.file, d.file"):
            f = files.get(fid, "")
            if TEST_RE.search(f):
                continue
            for d in parents(f):
                if not files[tid].startswith(d + "/"):  # tests inside D are listed already, by folder
                    hits[d][files[tid]] += n
        tests = {d: [t for t, _ in c.most_common(COVER_MAX)] for d, c in hits.items()}
    finally:
        db.close()
    return {"entries": entries, "tests": tests}


KIND_WORD = {"fn": "fn", "type": "type", "method": "method"}


def covering(index: dict | None, d: str) -> list[str]:
    return (index or {}).get("tests", {}).get(d, [])


def load_index(path: str) -> dict:
    if path.endswith((".sqlite", ".sqlite.gz", ".db", ".db.gz")):
        return sqlite_index(path)
    return json.loads(gzip.decompress(Path(path).read_bytes()))


def tests_for(d: str, inside: list[str], tests_all: list[str], areas: list[dict], by_refs=()) -> list[str]:
    out = []
    if inside:
        dirs = collections.Counter(t.rsplit("/", 1)[0] for t in inside)
        out += [f"{x}/ ({n})" for x, n in dirs.most_common(3)]
    out += list(by_refs)[:COVER_MAX]
    base = d.rsplit("/", 1)[-1]
    if len(base) >= 4 and base.lower() not in GENERIC:
        b = base.lower()
        named = [t for t in tests_all if not t.startswith(d + "/") and (
            f"/{b}tests/" in t.lower() or f"/{b}_tests/" in t.lower() or re.search(
                rf"(^|/)(test_)?{re.escape(b)}(tests?|_test|\.test|\.spec)?\.[a-z]+$", t.lower()))]
        out += named[:4]
    out += area_tests(areas, d)[:4]
    seen, uniq = set(), []
    for x in out:
        if x not in seen:
            seen.add(x)
            uniq.append(x)
    return uniq[:6]


def render(d, repo, sha, commit_time, days, purposes, decls, n_files, code, hot, churn, auth, owners, tests,
           children, own=(), co=None) -> str:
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
    s.add_argument("--index", help="the code index for this commit: tools/code_index.py's SQLite (.sqlite[.gz]) for "
                   "entry points by references and covering tests, or a json.gz (files, symbols with d=[[fi, line]])")
    s.add_argument("--out", required=True)
    a = p.parse_args(argv)
    index = load_index(a.index) if a.index else None
    data = generate(a.checkout, a.sha, a.days, a.repo, a.ref, index)
    blob = gzip.compress(json.dumps(data, separators=(",", ":")).encode(), 9)
    Path(a.out).write_bytes(blob)
    lines = sorted(m["md"].count("\n") for m in data["maps"].values())
    say(f"{data['dirs']} maps of {data['files']} files, {data['commits']} commits in {a.days} d; {len(blob)} bytes gz; "
        f"lines p50 {lines[len(lines) // 2]} max {lines[-1]}; {data['seconds']} s")
    return 0


if __name__ == "__main__":
    sys.exit(main())
