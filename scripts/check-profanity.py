#!/usr/bin/env python3
"""Refuse profanity in tracked files, added lines, commit messages and PR titles.

  check-profanity.py                     every tracked file in the working tree
  check-profanity.py --diff BASE [--head HEAD]
                                         only lines added between BASE and HEAD
  check-profanity.py --commits BASE..HEAD
                                         the messages of the commits in the range
  check-profanity.py --text FILE|-       free text (a PR body, a file)
  check-profanity.py --title TEXT        a pull request title (combines with --diff and --commits)
  check-profanity.py --pre-push REMOTE   git's pre-push lines on stdin: what each pushed ref adds
                                         (the net change since every remote-tracking ref) and the
                                         messages of its commits

Exit 0 when nothing is found, 1 when something is, 2 on a usage or git error.
`--summary` adds counts by directory; `--json` prints one record per hit.

The word list is scripts/profanity/words.rot13 (ROT13-encoded, so the list never
matches a search of the tree). A false positive goes in
scripts/profanity/allowlist.txt, which a reviewer reads; there is no inline
escape. `--diff ... --head REV` and `--pre-push` read the allowlist as REV (the
pushed head) has it, so a change that adds an entry is judged by it.

Matching works on words: `Scunthorpe`, `class`, `assert`, `cockpit`, `shitake`,
`fsck` and `$hits` never match, while camelCase, snake_case,
leetspeak (a digit or symbol for a letter) and masked forms (a letter, then
asterisks) do. Examples stay out of this file: tests/test_check_profanity.py holds
them ROT13-encoded.
"""
from __future__ import annotations

import argparse
import codecs
import fnmatch
import json
import multiprocessing
import os
import re
import stat
import subprocess
import sys
import threading
from concurrent.futures import ProcessPoolExecutor
from dataclasses import dataclass, field
from pathlib import Path

sys.dont_write_bytecode = True

HERE = Path(__file__).resolve().parent
WORDS_FILE = HERE / "profanity" / "words.rot13"
ALLOWLIST_FILE = HERE / "profanity" / "allowlist.txt"
ALLOWLIST_PATH = "scripts/profanity/allowlist.txt"
EMPTY_TREE = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
ZERO = re.compile(r"^0+$")

# Leetspeak stand-ins. A word is decoded only when it starts with a letter or `@`,
# has two real letters and one stand-in, and is not hex (`a55`, `5ec7`): so `45s`,
# `2fa`, `x86`, a shell variable such as `$hits` and a template's `as${` stay clean.
LEET = str.maketrans({"0": "o", "1": "i", "3": "e", "4": "a", "5": "s", "7": "t", "@": "a", "$": "s", "!": "i"})
HEX = re.compile(r"^[0-9a-fA-F]+$")
# Masked forms: a letter or two, then symbols standing in for the rest.
MASKED = [
    re.compile(r"(?<![A-Za-z0-9])f(?:u|[*#@%!])[*#@%!]{0,2}c?k(?:ing|in|ed|er|ers|s)?(?![A-Za-z0-9])", re.I),
    re.compile(r"(?<![A-Za-z0-9])f[*#@%!]{1,3}(?:ing|in|ed)(?![A-Za-z0-9])", re.I),
    re.compile(r"(?<![A-Za-z0-9*])f[*]{3}(?![\w*])", re.I),
    re.compile(r"(?<![A-Za-z0-9])(?:bull)?sh[*#@%!]t(?:ty|s)?(?![A-Za-z0-9])", re.I),
    re.compile(r"(?<![A-Za-z0-9])(?:bull)?s[*]{2}t(?![A-Za-z0-9])", re.I),
    re.compile(r"(?<![A-Za-z0-9])b[*#@%!]tch(?:es|y|ing)?(?![A-Za-z0-9])", re.I),
    re.compile(r"(?<![A-Za-z0-9])a[*$]{2}hole(?:s)?(?![A-Za-z0-9])", re.I),
    re.compile(r"(?<![A-Za-z0-9])c[*]nt(?:s)?(?![A-Za-z0-9])", re.I),
]
MASKED_ANY = re.compile("|".join(p.pattern for p in MASKED), re.I)
# Every masked match holds one of these (lowercased): a plain substring test rules a text out
# about four times faster than the lookbehind regex, which is the whole-tree scan's main cost.
MASK_SYMBOLS = "*#@%!"
MASK_SEEDS = tuple({lead + sym for lead in ("f", "fu", "sh", "b") for sym in MASK_SYMBOLS}
                   | {"s**", "a**", "a$$", "a*$", "a$*", "c*n"}
                   | {codecs.decode(seed, "rot13") for seed in ("shx", "shpx")})


def _phrase_search(lowered: str, body_re: re.Pattern[str]) -> bool:
    """Exact equivalent of (?<![a-z])<body_re>(?![a-z]) using fast C literal prefix skip."""
    pos = 0
    n = len(lowered)
    while True:
        m = body_re.search(lowered, pos)
        if m is None:
            return False
        s, e = m.start(), m.end()
        if (s == 0 or not ("a" <= lowered[s - 1] <= "z")) and (e == n or not ("a" <= lowered[e] <= "z")):
            return True
        pos = s + 1


def _build_seed_trie_re(seeds: tuple[str, ...]) -> re.Pattern[str]:
    trie: dict[str, dict] = {}
    for seed in sorted(set(seeds)):
        node = trie
        for ch in seed:
            node = node.setdefault(ch, {})
        node[""] = {}

    def _emit(node: dict[str, dict]) -> str:
        if "" in node and len(node) == 1:
            return ""
        parts = [re.escape(ch) + _emit(sub) for ch, sub in sorted((c, s) for c, s in node.items() if c != "")]
        body = parts[0] if len(parts) == 1 else "(?:" + "|".join(parts) + ")"
        if "" in node:
            is_single = len(body) == 1 or (len(body) == 2 and body[0] == "\\")
            return f"{body}?" if (len(parts) > 1 or is_single) else f"(?:{body})?"
        return body

    return re.compile(_emit(trie))


_MASK_SEED_RE = _build_seed_trie_re(MASK_SEEDS)


def _has_masked(text: str, lowered: str) -> bool:
    """Exact equivalent of MASKED_ANY.search(text) is not None, guarded by a single-pass seed trie."""
    if _MASK_SEED_RE.search(lowered) is None:
        return False
    return MASKED_ANY.search(text) is not None


def maybe_masked(lowered: str) -> bool:
    return _MASK_SEED_RE.search(lowered) is not None


# A long run with digits is an id, hash or encoded blob: its letters are noise.
BLOB = re.compile(r"[A-Za-z0-9+/_-]{24,}={0,2}")
# Words are Unicode-aware, so `retardée` or `assíncrona` stay one (non-English) word.
WORD = re.compile(r"[\w@$!]+")
ALNUM = re.compile(r"[^\W_]+")
_LEET_CHARS = "0134579@$!"
CAMEL = re.compile(r"[A-Z]+(?![a-z])|[A-Z]?[a-z]+|[0-9]+")
MAX_LINE = 4000
MAX_OVERLAP = 64  # longer than any word or phrase, so a piece boundary never splits one unread


def _leet_candidate(piece: str) -> bool:
    return (len(piece) <= 15 and piece.isascii() and (piece[0].isalpha() or piece[0] == "@")
            and sum(c.isalpha() for c in piece) >= 2 and any(c in piece for c in "0134579@$!")
            and not HEX.match(piece.rstrip("!$")))


@dataclass
class Lexicon:
    sub: dict[str, str]
    tok: dict[str, str]
    phrases: list[tuple[re.Pattern[str], tuple[str, ...], str]]
    memo: dict[str, tuple[str, str] | None] = field(default_factory=dict)
    _clean_words: set[str] = field(default_factory=set, repr=False)
    _sub_items: tuple[tuple[str, str], ...] = field(init=False, repr=False)
    _min_len: int = field(init=False, repr=False)
    _ascii_word_re: re.Pattern[str] = field(init=False, repr=False)
    _phrase_fast: tuple[tuple[re.Pattern[str], tuple[str, ...], str], ...] = field(init=False, repr=False)
    _phrase_anchor_re: re.Pattern[str] | None = field(init=False, repr=False)

    def __post_init__(self) -> None:
        self._sub_items = tuple(self.sub.items())
        all_words = list(self.sub) + list(self.tok)
        self._min_len = min((len(w) for w in all_words), default=1)
        self._ascii_word_re = re.compile(rf"[A-Za-z0-9_@$!]{{{max(1, self._min_len)},}}")
        self._phrase_fast = tuple(
            (re.compile(r"\s+".join(map(re.escape, words))), words, severity)
            for _, words, severity in self.phrases
        )
        anchors = tuple(sorted({max(words, key=len) for _, words, _ in self.phrases if words}))
        self._phrase_anchor_re = _build_seed_trie_re(anchors) if anchors else None

    @classmethod
    def load(cls, path: Path = WORDS_FILE) -> "Lexicon":
        sub: dict[str, str] = {}
        tok: dict[str, str] = {}
        phrases: list[tuple[re.Pattern[str], tuple[str, ...], str]] = []
        for raw in path.read_text(encoding="utf-8").splitlines():
            if not raw.strip() or raw.startswith("#"):
                continue
            kind, severity, *forms = codecs.decode(raw, "rot13").split()
            if kind == "sub":
                sub.update({f: severity for f in forms})
            elif kind == "tok":
                tok.update({f: severity for f in forms})
            elif kind == "phrase":
                pattern = re.compile(r"(?<![a-z])" + r"\s+".join(map(re.escape, forms)) + r"(?![a-z])")
                phrases.append((pattern, tuple(forms), severity))
            else:
                raise ValueError(f"{path}: unknown kind {kind!r}")
        return cls(sub, tok, phrases)

    def _stem(self, lower: str) -> str | None:
        for stem, severity in self._sub_items:
            if stem in lower:
                return severity
        return None

    def judge_word(self, raw: str) -> tuple[str, str] | None:
        """Judge one run of word characters (`fooBarBaz`, `foo_bar`, a leetspeak word); memoized."""
        if len(raw) < self._min_len:
            return None
        memo = self.memo
        if raw in memo:
            return memo[raw]
        found = None
        if raw.isascii():
            if raw.isalpha():
                low = raw.lower()
                severity = self._stem(low)
                if severity:
                    found = (raw, severity)
                elif raw.islower() or raw.isupper() or (raw[0].isupper() and raw[1:].islower()):
                    severity = self.tok.get(low)
                    if severity:
                        found = (raw, severity)
                else:
                    parts = CAMEL.findall(raw)
                    for part in parts:
                        severity = self.tok.get(part.lower())
                        if severity and (len(parts) == 1 or len(part) > 3
                                         or all(len(p) >= 3 and p.isalpha() for p in parts)):
                            found = (part, severity)
                            break
                memo[raw] = found
                if found is None:
                    self._clean_words.add(raw)
                return found
            if raw.isdigit():
                memo[raw] = None
                self._clean_words.add(raw)
                return None
        for word in ALNUM.findall(raw):
            if not word.isascii():
                continue
            low = word.lower()
            severity = self._stem(low)
            if severity:
                found = (word, severity)
                break
            if word.isalpha() and (word.islower() or word.isupper() or (word[0].isupper() and word[1:].islower())):
                severity = self.tok.get(low)
                if severity:
                    found = (word, severity)
                    break
                continue
            parts = CAMEL.findall(word)
            for part in parts:
                severity = self.tok.get(part.lower())
                # A three-letter word inside a generated id (`mwAss`, `xWtfQ9`) is noise:
                # count it only when every piece of the name is a real word.
                if severity and (len(parts) == 1 or len(part) > 3
                                 or all(len(p) >= 3 and p.isalpha() for p in parts)):
                    found = (part, severity)
                    break
            if found:
                break
        if found is None and any(c in raw for c in _LEET_CHARS):
            for piece in raw.split("_"):
                if piece and _leet_candidate(piece):
                    decoded = piece.rstrip("!$").translate(LEET).lower()
                    severity = self.tok.get(decoded) or self._stem(decoded)
                    if severity:
                        found = (piece, severity)
                        break
        memo[raw] = found
        if found is None:
            self._clean_words.add(raw)
        return found

    def _file_triggers(self, text: str) -> tuple[tuple[str, ...], bool, bool]:
        """Return (bad_words, has_masked, has_phrase) for TEXT; all empty/False means find() flags no line."""
        words_found = self._ascii_word_re.findall(text) if text.isascii() else WORD.findall(text)
        clean = self._clean_words
        unknown = set(words_found) - clean if clean else set(words_found)
        judge = self.judge_word
        bad_words = tuple(raw for raw in unknown if judge(raw) is not None)
        lowered = text.lower()
        has_masked = _has_masked(text, lowered)
        has_phrase = (
            self._phrase_anchor_re is not None
            and self._phrase_anchor_re.search(lowered) is not None
            and any(all(word in lowered for word in words) and _phrase_search(lowered, body_re)
                    for body_re, words, _ in self._phrase_fast)
        )
        return bad_words, has_masked, has_phrase

    def may_match(self, text: str) -> bool:
        """A cheap whole-file test: False means find() flags no line of the text."""
        bad_words, has_masked, has_phrase = self._file_triggers(text)
        return bool(bad_words) or has_masked or has_phrase

    def find(self, line: str) -> list[tuple[str, str]]:
        """Return (matched text, severity) for each profane word in the line. A long line (minified code, a JSON
        document on one line) is read in overlapping pieces, so a word past its first MAX_LINE characters counts."""
        if len(line) <= MAX_LINE:
            return self._find(line)
        hits: list[tuple[str, str]] = []
        for start in range(0, len(line), MAX_LINE - MAX_OVERLAP):
            for hit in self._find(line[start:start + MAX_LINE]):
                if hit not in hits:
                    hits.append(hit)
        return hits

    def _find(self, line: str) -> list[tuple[str, str]]:
        masked = list(MASKED_ANY.finditer(line)) if _has_masked(line, line.lower()) else []
        hits = [(m.group(0), "strong") for m in masked]
        clean = BLOB.sub(lambda m: " " if sum(c.isdigit() for c in m.group(0)) >= 3 or len(m.group(0)) >= 64
                         else m.group(0), line)
        for m in WORD.finditer(clean):
            # `[Pp]ass` in a regex or `\nass` after an escape is not a word on its own.
            if m.start() and clean[m.start() - 1] in "]\\":
                continue
            # A word the masked forms already matched (a masked word's tail is a word too) counts once.
            if any(span.start() <= m.start() < span.end() for span in masked):
                continue
            found = self.judge_word(m.group(0))
            if found:
                hits.append(found)
        lowered = " ".join(clean.lower().split())
        for body_re, words, severity in self._phrase_fast:
            if all(word in lowered for word in words) and _phrase_search(lowered, body_re):
                hits.append((" ".join(words), severity))
        return hits


@dataclass(frozen=True)
class Allowlist:
    paths: tuple[str, ...]
    matches: tuple[tuple[str, str], ...]
    _skip_re: re.Pattern[str] | None = field(init=False, repr=False, compare=False)

    def __post_init__(self) -> None:
        skip_re = re.compile("|".join(fnmatch.translate(g) for g in self.paths)) if self.paths else None
        object.__setattr__(self, "_skip_re", skip_re)

    @classmethod
    def load(cls, path: Path = ALLOWLIST_FILE) -> "Allowlist":
        return cls.parse(path.read_text(encoding="utf-8") if path.exists() else "", str(path))

    @classmethod
    def parse(cls, text: str, source: str) -> "Allowlist":
        paths: list[str] = []
        matches: list[tuple[str, str]] = []
        for raw in text.splitlines():
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            kind, _, rest = line.partition(" ")
            if kind == "path":
                paths.append(rest.strip())
            elif kind == "match":
                glob, _, allowed = rest.strip().partition(" ")
                if not allowed:
                    raise ValueError(f"{source}: `match` needs a path glob and the allowed text: {raw!r}")
                matches.append((glob, allowed))
            else:
                raise ValueError(f"{source}: unknown entry {raw!r}")
        return cls(tuple(paths), tuple(matches))

    @classmethod
    def at(cls, repo: Path, rev: str, fallback: Path) -> "Allowlist":
        """The allowlist as REV has it; FALLBACK when REV has none (a repository before the check landed)."""
        result = subprocess.run(["git", "-C", str(repo), "show", f"{rev}:{ALLOWLIST_PATH}"], capture_output=True)
        if result.returncode != 0:
            return cls.load(fallback)
        return cls.parse(result.stdout.decode("utf-8", errors="replace"), f"{rev}:{ALLOWLIST_PATH}")

    def skips_path(self, path: str) -> bool:
        # The allowlist names the words it allows; its entries are read by a reviewer, not judged.
        return path == ALLOWLIST_PATH or (self._skip_re is not None and self._skip_re.match(path) is not None)

    def allows(self, path: str, line: str) -> bool:
        return any(fnmatch.fnmatchcase(path, glob) and text in line for glob, text in self.matches)


def mask(word: str) -> str:
    return word[0] + "*" * max(len(word) - 1, 1) if word else word


def git(repo: Path, *args: str, stdin: bytes | None = None) -> bytes:
    result = subprocess.run(["git", "-C", str(repo), *args], capture_output=True, input=stdin)
    if result.returncode != 0:
        sys.stderr.write(result.stderr.decode(errors="replace"))
        raise SystemExit(2)
    return result.stdout


def _judge(path: str, lineno: int, line: str, lex: Lexicon, allow: Allowlist) -> list[dict]:
    found = lex.find(line)
    if not found or allow.allows(path, line):
        return []
    return [{"path": path, "line": lineno, "word": word, "severity": severity, "text": line.strip()[:200]}
            for word, severity in found]


TRAILERS = ("co-authored-by:", "signed-off-by:")


def scan_text(text: str, label: str, lex: Lexicon, allow: Allowlist) -> list[dict]:
    hits: list[dict] = []
    for n, line in enumerate(text.splitlines(), 1):
        if line.lower().startswith(TRAILERS):
            continue  # a person's name, not the author's wording
        hits.extend(_judge(label, n, line, lex, allow))
    return hits


_WORKER: tuple[Path, Lexicon, Allowlist] | None = None


def _init_worker(repo: Path, words: Path, allowlist: Path) -> None:
    global _WORKER
    _WORKER = (repo, Lexicon.load(words), Allowlist.load(allowlist))


def _scan_files(paths: list[str]) -> list[dict]:
    assert _WORKER is not None
    repo, lex, allow = _WORKER
    repo_str = str(repo)
    lstat = os.lstat
    isreg = stat.S_ISREG
    join = os.path.join
    hits: list[dict] = []
    for path in paths:
        full = join(repo_str, path)
        try:
            if not isreg(lstat(full).st_mode):
                continue  # a submodule (gitlink) or a symlink to another tracked file
            with open(full, "rb") as handle:
                data = handle.read()
        except OSError:
            continue
        if b"\0" in data[:8000]:
            continue
        text = data.decode("utf-8", errors="replace")
        bad_words, has_masked, has_phrase = lex._file_triggers(text)
        if not bad_words and not has_masked and not has_phrase:
            continue
        if has_masked or has_phrase:
            hits.extend(scan_text(text, path, lex, allow))
        else:
            for n, line in enumerate(text.splitlines(), 1):
                if not any(w in line for w in bad_words):
                    continue
                if line.lower().startswith(TRAILERS):
                    continue  # a person's name, not the author's wording
                hits.extend(_judge(path, n, line, lex, allow))
    return hits


def scan_tree(repo: Path, words: Path, allowlist: Path, jobs: int) -> list[dict]:
    """Every tracked regular text file; submodules and symlinks are not read."""
    global _WORKER
    allow = Allowlist.load(allowlist)
    paths = [p for p in git(repo, "ls-files", "-z").decode(errors="surrogateescape").split("\0")
             if p and not allow.skips_path(p)]
    chunks = [paths[i:i + 120] for i in range(0, len(paths), 120)]
    if jobs <= 1:
        _init_worker(repo, words, allowlist)
        return [hit for chunk in chunks for hit in _scan_files(chunk)]
    if (
        threading.active_count() == 1
        and getattr(sys.modules.get(__name__), "_scan_files", None) is _scan_files
    ):
        try:
            ctx = multiprocessing.get_context("fork")
            lex = Lexicon.load(words)
            prev_worker = _WORKER
            _WORKER = (repo, lex, allow)
            try:
                with ProcessPoolExecutor(jobs, mp_context=ctx) as pool:
                    return [hit for result in pool.map(_scan_files, chunks) for hit in result]
            finally:
                _WORKER = prev_worker
        except (OSError, ValueError):
            pass
    with ProcessPoolExecutor(jobs, initializer=_init_worker, initargs=(repo, words, allowlist)) as pool:
        return [hit for result in pool.map(_scan_files, chunks) for hit in result]


# Fixed prefixes and unquoted paths whatever the person's config says (diff.noprefix, diff.mnemonicPrefix,
# core.quotePath): the parser below reads `+++ b/PATH`.
DIFF = ("-c", "core.quotePath=false", "diff", "--no-color", "--no-ext-diff", "--no-renames", "--no-textconv",
        "--src-prefix=a/", "--dst-prefix=b/", "-U0", "--diff-filter=AMT")


def _diff_path(header: str) -> str | None:
    """PATH from a `+++ b/PATH` header line (git quotes a name with a quote, tab or newline in it)."""
    name = header[4:].rstrip("\t")
    if name.startswith('"') and name.endswith('"'):
        name = codecs.escape_decode(name[1:-1].encode("utf-8", "surrogateescape"))[0].decode("utf-8", "replace")
    return name[2:] if name.startswith("b/") else None


def added_lines(repo: Path, *spec: str) -> list[tuple[str, int, str]]:
    """(path, line number, text) of each line `git diff SPEC` adds; renames count as a delete and an add."""
    out = git(repo, *DIFF, *spec)
    lines: list[tuple[str, int, str]] = []
    path = None
    lineno = 0
    header = False  # between `diff --git` and the first hunk: `+++ ` there names the file, not an added line
    for raw in out.decode(errors="replace").splitlines():
        if raw.startswith("diff --git "):
            header, path = True, None
        elif header and raw.startswith("+++ "):
            path = _diff_path(raw)
        elif raw.startswith("@@"):
            header = False
            m = re.search(r"\+(\d+)", raw)
            lineno = int(m.group(1)) if m else 0
        elif not header and raw.startswith("+") and path:
            lines.append((path, lineno, raw[1:]))
            lineno += 1
    return lines


def judge_lines(lines: list[tuple[str, int, str]], lex: Lexicon, allow: Allowlist) -> list[dict]:
    hits: list[dict] = []
    for path, lineno, text in lines:
        if not allow.skips_path(path):
            hits.extend(_judge(path, lineno, text, lex, allow))
    return hits


def scan_diff(repo: Path, lex: Lexicon, allow: Allowlist, base: str, head: str) -> list[dict]:
    return judge_lines(added_lines(repo, f"{base}...{head}"), lex, allow)


def scan_commits(repo: Path, lex: Lexicon, allow: Allowlist, *revs: str, stdin: list[str] | None = None,
                 first_parent: bool = False) -> list[dict]:
    if stdin is not None:  # many commits: on stdin, never one argv past the system's limit
        out = git(repo, "log", "--format=%H%x00%B%x01", "--no-walk", "--stdin", *revs,
                  stdin="".join(f"{sha}\n" for sha in stdin).encode()).decode(errors="replace")
    else:
        log_args = ["log", "--format=%H%x00%B%x01"]
        if first_parent:
            # A PR can merge its moving base. Its second-parent commits are already in the base
            # history and are not commits authored by the PR, so commit-message checks must stay
            # on the PR's first-parent path just like the push mode's boundary handling.
            log_args.append("--first-parent")
        out = git(repo, *log_args, *revs).decode(errors="replace")
    hits: list[dict] = []
    for record in out.split("\x01"):
        sha, _, body = record.strip("\n").partition("\x00")
        if not sha:
            continue
        for n, line in enumerate(body.splitlines(), 1):
            if line.lower().startswith(TRAILERS):
                continue
            hits.extend(_judge(f"commit {sha[:12]}", n, line, lex, allow))
    return hits


def _changed_paths(repo: Path, base: str, head: str) -> set[str]:
    out = git(repo, "-c", "core.quotePath=false", "diff", "--no-renames", "--diff-filter=AMT", "--name-only", "-z",
              base, head)
    return {path for path in out.decode("utf-8", "surrogateescape").split("\0") if path}


def scan_push(repo: Path, lex: Lexicon, refs: str, allowlist: Path, explicit_allowlist: bool) -> list[dict]:
    """What each pushed ref adds. The push's own commits are those no remote-tracking ref (and not the ref's old
    remote head) reaches; their boundary commits are where it starts. A line is the push's own when it is added
    against every boundary, so lines a merge brought in from upstream are not judged, and a later commit of the
    push may reword an earlier one (only the net change lands). Only paths every boundary sees changed are
    diffed in full, so a branch that merged its base many times costs one name list per merge."""
    hits: list[dict] = []
    for raw in refs.splitlines():
        fields = raw.split()
        if len(fields) != 4 or ZERO.match(fields[1]):
            continue  # a delete, or not a pre-push line
        local, remote_sha = fields[1], fields[3]
        stop = ["--remotes"]
        if not ZERO.match(remote_sha) and subprocess.run(
                ["git", "-C", str(repo), "cat-file", "-e", f"{remote_sha}^{{commit}}"], capture_output=True
        ).returncode == 0:
            stop.append(remote_sha)
        listed = git(repo, "rev-list", "--boundary", local, "--not", *stop).decode().split()
        own = [line for line in listed if not line.startswith("-")]
        bases = [line[1:] for line in listed if line.startswith("-")]
        if not own:
            continue
        if not bases:
            # No remote-tracking ref or old remote head bounds the push (a mirror clone, a first push of a new
            # history): every commit would count as the push's own. CI judges what reaches a pull request.
            print(f"check-profanity: {fields[2]}: no remote-tracking ref bounds this push; not judged here",
                  file=sys.stderr)
            continue
        allow = Allowlist.load(allowlist) if explicit_allowlist else Allowlist.at(repo, local, allowlist)
        paths = set.intersection(*(_changed_paths(repo, base, local) for base in bases))
        paths = sorted(path for path in paths if not allow.skips_path(path))
        added: list[tuple[str, int, str]] = []
        for start in range(0, len(paths), 200):
            chunk = paths[start:start + 200]
            found = added_lines(repo, bases[0], local, "--", *(f":(literal){path}" for path in chunk))
            for base in bases[1:]:
                keep = {(path, text) for path, _, text in
                        added_lines(repo, base, local, "--", *(f":(literal){path}" for path in chunk))}
                found = [line for line in found if (line[0], line[2]) in keep]
            added += found
        hits.extend(judge_lines(added, lex, allow))
        hits.extend(scan_commits(repo, lex, allow, stdin=own))
    return hits


def summarize(hits: list[dict]) -> dict[str, int]:
    counts: dict[str, int] = {}
    for hit in hits:
        parts = hit["path"].split("/")
        key = "/".join(parts[:2]) if len(parts) > 2 else parts[0]
        counts[key] = counts.get(key, 0) + 1
    return dict(sorted(counts.items(), key=lambda kv: (-kv[1], kv[0])))


def main(argv: list[str] | None = None) -> int:
    try:
        return _main(argv)
    except (ValueError, OSError) as error:  # a malformed allowlist or word list, an unreadable file
        print(f"check-profanity: {error}", file=sys.stderr)
        return 2


def _main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    # --diff, --commits and --title combine (one CI step judges a pull request's lines, commits and title);
    # with none of them, nor --text or --pre-push, the whole tree is scanned.
    parser.add_argument("--diff", metavar="BASE", help="scan only lines added since BASE (merge base with --head)")
    parser.add_argument("--commits", metavar="RANGE", help="scan commit messages in RANGE, such as BASE..HEAD")
    parser.add_argument("--first-parent", action="store_true",
                        help="when scanning a range, follow only the first-parent PR history")
    parser.add_argument("--title", metavar="TEXT", help="scan TEXT as a pull request title")
    parser.add_argument("--text", metavar="FILE", help="scan free text from FILE, or - for stdin")
    parser.add_argument("--pre-push", metavar="REMOTE",
                        help="a pre-push hook: read git's pushed-ref lines on stdin and scan what they add")
    parser.add_argument("--head", default="HEAD", help="head for --diff (default HEAD)")
    parser.add_argument("--label", default="text", help="name shown for --text hits")
    parser.add_argument("--repo", default=".", help="repository root (default: current directory)")
    parser.add_argument("--allowlist", type=Path, default=None,
                        help="allowlist file (default: the head's for --diff and --pre-push, "
                             "else scripts/profanity/allowlist.txt beside this script)")
    parser.add_argument("--words", type=Path, default=WORDS_FILE)
    parser.add_argument("--jobs", type=int, default=min(os.cpu_count() or 1, 8),
                        help="processes for the whole-tree scan")
    parser.add_argument("--json", action="store_true", help="print hits as JSON lines")
    parser.add_argument("--summary", action="store_true", help="print hit counts by directory")
    args = parser.parse_args(argv)
    combined = args.diff or args.commits or args.title is not None
    if sum((args.text is not None, args.pre_push is not None, bool(combined))) > 1:
        parser.error("--text and --pre-push stand alone")

    lex = Lexicon.load(args.words)
    allowlist = args.allowlist or ALLOWLIST_FILE
    repo = Path(args.repo).resolve()
    hits: list[dict] = []
    if args.pre_push is not None:
        hits = scan_push(repo, lex, sys.stdin.read(), allowlist, args.allowlist is not None)
    elif args.text is not None:
        text = sys.stdin.read() if args.text == "-" else Path(args.text).read_text(encoding="utf-8", errors="replace")
        hits = scan_text(text, args.label, lex, Allowlist.load(allowlist))
    elif combined:
        allow = Allowlist.load(allowlist) if args.allowlist else Allowlist.at(repo, args.head, allowlist)
        if args.diff:
            hits += scan_diff(repo, lex, allow, args.diff, args.head)
        if args.commits:
            hits += scan_commits(repo, lex, allow, args.commits, first_parent=args.first_parent)
        if args.title is not None:
            hits += scan_text(args.title, "PR title", lex, allow)
    else:
        hits = scan_tree(repo, args.words, allowlist, args.jobs)

    for hit in hits:
        if args.json:
            print(json.dumps(hit))
        else:
            shown = hit["text"].replace(hit["word"], mask(hit["word"]))
            print(f"{hit['path']}:{hit['line']}: {hit['severity']} {mask(hit['word'])!r}: {shown}")
    if args.summary:
        for key, count in summarize(hits).items():
            print(f"{count:6d}  {key}", file=sys.stderr)
    if hits:
        print(f"check-profanity: {len(hits)} hit(s). Reword them in neutral terms "
              "(a false positive goes in scripts/profanity/allowlist.txt, with a reason).", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
