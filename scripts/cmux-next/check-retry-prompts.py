#!/usr/bin/env python3
"""No vacuous retry prompts: the app retries on its own instead of asking the person to "Try again".

Leo, 2026-11-22, on "Couldn't read the held messages. Try again": "im sure there can be more graceful situations to
just have these go on automatically. i dont know what kind of decision a "try again" would be other than "ok i guess
ill click this." vacuous decisions like that should be just done and the underlying problems should be done better
at the root".

A retry prompt is text a person reads that asks them to try again, retry, reload or reconnect: a "Try again" or
"Retry" button, "Couldn't load X. Try again.", a CLI error ending "; try again". When the only sensible answer is
yes, the code retries by itself (jittered backoff while the view is shown, one quiet line after the shared bound in
schemas/notice-timing/notice-timing.json) and fixes the failure at its root. A real prompt stays only where retrying
has a cost or a side effect the person must choose (re-sending a paid request, re-running a command that changes
things, a sign-in code). Such a site says why in a `retry-prompt-ok: <reason>` comment on its line or within the
three lines above it.

What it reads: the cmux NEXT UI and CLI (SURFACES): web pages (webviews/src, .ts/.tsx), the Mac and iOS apps
(.swift) and the Rust crates (cmux-tui/crates, .rs). Tests, galleries, previews, fixtures and Rust `#[cfg(test)]`
modules are not read; nor are comments, log lines, or lowercase identifiers ("retry", "action.retry"). A dotted
string-table key (`t("project.retry")`) counts when its English value in a Localizable.xcstrings says one.

Sites from before the rule have a count per file in retry-prompts-baseline.tsv. A file fails with more unmarked
prompts than its row. One with fewer passes with a note asking to lower the row (`--update-baseline`): a fix that
landed without running this check must not turn the base red. `--update-baseline` never raises a row or adds a file.

    python3 scripts/cmux-next/check-retry-prompts.py                    # the working tree
    python3 scripts/cmux-next/check-retry-prompts.py --list             # every unmarked prompt
    python3 scripts/cmux-next/check-retry-prompts.py --update-baseline  # lower the rows of files that improved
"""
from __future__ import annotations

import argparse
import json
import multiprocessing
import os
import threading
import re
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BASELINE = "scripts/cmux-next/retry-prompts-baseline.tsv"
BASELINE_HEADER = (
    "# check-retry-prompts.py baseline: path<TAB>unmarked retry prompts. Counts only go down: a change that removes a\n"
    "# prompt (an automatic retry, or a `retry-prompt-ok: <reason>` mark) lowers its row with --update-baseline.\n"
)

SURFACES = (
    "webviews/src/",
    "Packages/macOS/CmuxNext/",
    "Packages/Shared/",
    "Packages/iOS/",
    "cmux-next-ios/",
    "ios/",
    "cmux-tui/crates/",
)
SOURCE_SUFFIXES = (".ts", ".tsx", ".swift", ".rs")
STRING_TABLE = "Localizable.xcstrings"

# Not text a person sees: tests, galleries, previews, fixtures, mocks, benches, generated files, build scripts,
# and the executable chat-simulator scenarios in the one verified simulator tree. The simulator drives the real UI
# with synthetic records, so its strings are inputs to a test harness rather than shipped copy.
SKIP = re.compile(
    r"(^|/)(test|tests|\w*Tests|__tests__|testdata|fixtures|Fixtures|Preview Content|gallery|Gallery|prototypes?|"
    r"benches|examples|scripts|verify|stress)/"
    r"|\.(test|spec|gallery|stories|fixtures?|experiment|bench|generated)\.(ts|tsx|swift)$"
    r"|(Tests?|Previews?|Gallery\w*|Fixtures?|Mock\w*)\.swift$"
    r"|(^|/)(Mock|mock)\w*\.(ts|tsx|swift)$|[Ff]ixtures?\w*\.(ts|tsx|swift)$"
    r"|^webviews/src/agent-session/acpmux/sim/"
    # The sidebar gallery loads this module of synthetic session titles.
    r"|^webviews/src/sidebar/SidebarEdgeFadeDesigns\.tsx$"
    # Commands the person runs on purpose (the action catalog's "Reload Extension") and release notes that only
    # describe the app.
    r"|^cmux-tui/crates/cmux-action-catalog/|/action_catalog\.rs$|^webviews/src/pages/changelog/"
    r"|^cmux-tui/crates/acpmux-tui/src/actions/table\.rs$"
    r"|(^|/)(tests?|\w+_tests?|build)\.rs$"
)

# The words of a retry prompt. Not their progress forms ("Retrying…", "Reconnecting…": check-connection-notices.py
# owns states) and not the past ("Reloaded").
RETRY_WORDS = re.compile(
    r"(?i)\btry(?:ing)? (?:it |that |this )?again\b"
    # retry, reload and reconnect as something the person is told to do: a label's first word, or after a stop,
    # "then", "or", "and", "to" or "please" ("Retry", "Reload Page", "then retry the reset"); not a noun in a
    # setting's name ("hook retry max_attempts") or a log's ("reconnect checkpoint").
    r"|(?:^|[.;:!?\u2014(]\s*|\b(?:then|or|and|to|please)\s+)(?:re-?try|reload|reconnect)\b"
    # Not the start of a file or identifier name ("(reload-log-path.sh did not answer)", "reconnect_state"):
    # the word goes on with a hyphen, underscore or dot and more letters.
    r"(?![-_.]\w)"
)
# Progress notices, diagnostic labels and configuration names use the same words. Remove only
# the descriptive phrase so that another sentence can still ask the person to retry.
RETRY_STATUS = re.compile(
    r"(?i)\b(?:will try (?:it |that |this )?again|backoff and retry limit)\b"
    r"|^retry sent[.!]?$|^reconnect(?:-failed:| \{attempt\}:| backoff$| deadline expired$)"
    r"|\b(?:retry|reconnect) failed(?=:|[.!]?$)|\breload-config(?= takes no arguments)"
    r"|\btrying again(?= \{next\}:)|^retry \{attempt\} of \{of\} waits out\b"
)


def has_prompt_words(text: str) -> bool:
    return bool(RETRY_WORDS.search(RETRY_STATUS.sub("", text)))


# A string literal that is copy: it starts with a capital or has a space.
TEXT_SHAPE = re.compile(r"^[\s“\"'(%\\]*[A-Z]|\s")
# A regular expression, a path or a URL, not copy.
NOT_COPY = re.compile(r"\(\?|\\b|\||^/|://|\{\{|<script")
# A dotted string-table key.
KEY_SHAPE = re.compile(r"^[A-Za-z0-9_]+(?:[.\-][A-Za-z0-9_]+)+$")
# Lines that are not text a person sees: logs, traces, assertions.
NOT_UI_LINE = re.compile(
    r"\b(log(?:ger)?\.\w+|Logger\b|os_log|NSLog|debugPrint|console\.\w+|signpost|breadcrumb|fatalError|"
    r"precondition\w*|assert\w*|tracing::|log::)"
    r"|\b(trace|debug|info|warn|error|event|span|debug_span|info_span)!\s*\("
)
MARK = re.compile(r"retry-prompt-ok:\s*\S")
MARK_REACH = 3  # lines above a site a mark may sit on

STRING_LITERAL = re.compile(r'"((?:[^"\\\n]|\\.)*)"|\'((?:[^\'\\\n]|\\.)*)\'|`((?:[^`\\]|\\.)*)`')
RUST_STRING = re.compile(r'"((?:[^"\\\n]|\\.)*)"')
JSX_TEXT = re.compile(r">\s*([^<>{}\n]*[A-Za-z][^<>{}\n]*)\s*<")
LINE_COMMENT = re.compile(r"(^|[^:\"'\\])//.*$")
BLOCK_COMMENT = re.compile(r"/\*.*?\*/", re.S)
RUST_CFG = re.compile(r"^[ \t]*#\[cfg\(([^\]\n]*)\)\][ \t]*(?:\n|$)", re.MULTILINE)
RUST_TEST_CFG = re.compile(
    r"^[ \t]*#\[cfg\((?:test\b|all\(\s*test(?:\s*,|\s*\)))", re.MULTILINE
)


@dataclass(frozen=True)
class Site:
    path: str
    line: int
    text: str


_DEFAULT_CHECK_OUTPUT = subprocess.check_output


def _walk_surfaces(root: Path) -> list[str]:
    names: list[str] = []
    for pre in SURFACES:
        base = root / pre
        if not base.is_dir():
            continue
        init_prefix = pre.rstrip("/") + "/"
        stack = [(os.fspath(base), init_prefix)]
        while stack:
            cur, prefix = stack.pop()
            try:
                with os.scandir(cur) as it:
                    for entry in it:
                        try:
                            if entry.is_dir(follow_symlinks=False):
                                stack.append((entry.path, f"{prefix}{entry.name}/"))
                            elif entry.is_file(follow_symlinks=True):
                                names.append(f"{prefix}{entry.name}")
                        except OSError:
                            pass
            except OSError:
                pass
    return names


def tracked(root: Path) -> list[str]:
    try:
        out = subprocess.run(["git", "-C", str(root), "ls-files", "-z", "--", *SURFACES],
                             check=True, capture_output=True, timeout=30).stdout.decode()
        names = [n for n in out.split("\0") if n]
    except (OSError, subprocess.CalledProcessError):
        names = []
    if not names:  # not a git tree (an exported copy): walk it
        return sorted(_walk_surfaces(root))
    root_str = str(root)
    return sorted(n for n in names if os.path.isfile(os.path.join(root_str, n)))


def _tracked_split(root: Path) -> tuple[list[str], list[str]]:
    """Return (string_tables, candidate_sources) without statting 25k source files up front."""
    try:
        out = subprocess.run(["git", "-C", str(root), "ls-files", "-z", "--", *SURFACES],
                             check=True, capture_output=True, timeout=30).stdout.decode()
        names = [n for n in out.split("\0") if n]
        from_walk = False
    except (OSError, subprocess.CalledProcessError):
        names = []
        from_walk = False
    if not names:  # not a git tree (an exported copy): walk it
        names = _walk_surfaces(root)
        from_walk = True
    root_str = str(root)
    tables = sorted(n for n in names if n.endswith(STRING_TABLE) and (from_walk or os.path.isfile(os.path.join(root_str, n))))
    work = sorted(n for n in names if n.endswith(SOURCE_SUFFIXES) and not SKIP.search(n))
    return tables, work


_RETRY_STEMS_B = (b"again", b"retry", b"re-try", b"reload", b"reconnect")
_KEY_TOKEN_B = re.compile(rb"[A-Za-z0-9_]+(?:[.\-][A-Za-z0-9_]+)+")


def retry_keys(root: Path, files: list[str]) -> set[str]:
    """Every string-table key whose English value asks for a retry."""
    keys: set[str] = set()
    root_str = str(root)
    for path in files:
        if not path.endswith(STRING_TABLE):
            continue
        try:
            with open(os.path.join(root_str, path), "rb") as handle:
                raw_b = handle.read()
            if b"\\u" not in raw_b:
                low_b = raw_b.lower()
                if not any(stem in low_b for stem in _RETRY_STEMS_B):
                    continue
            strings = json.loads(raw_b.decode("utf-8")).get("strings", {})
        except (OSError, ValueError, AttributeError):
            continue
        for key, entry in strings.items():
            try:
                english = entry["localizations"]["en"]["stringUnit"]["value"]
            except (KeyError, TypeError):
                english = key
            if KEY_SHAPE.match(key) and isinstance(english, str) and has_prompt_words(english):
                keys.add(key)
    return keys


LINE_COMMENT_ML = re.compile(r"(^|[^:\"'\\\n])//[^\n]*", re.M)


_NO_COMMENT_PREV = frozenset(":\"'\\")


def strip_comments(source: str) -> str:
    if "/*" in source:
        source = BLOCK_COMMENT.sub(lambda m: "\n" * m.group(0).count("\n"), source)
    pos = source.find("//")
    if pos < 0:
        return source
    out: list[str] = []
    last = 0
    n = len(source)
    no_prev = _NO_COMMENT_PREV
    while pos >= 0:
        if pos == 0 or source[pos - 1] not in no_prev:
            out.append(source[last:pos])
            nl = source.find("\n", pos + 2)
            if nl < 0:
                last = n
                break
            last = nl
            pos = source.find("//", nl + 1)
        else:
            pos = source.find("//", pos + 1)
    if last < n:
        out.append(source[last:])
    return "".join(out)


def rust_code_mask(source: str) -> str:
    """Blank Rust comments and literals while preserving newlines and structural braces."""
    masked = list(source)
    length = len(source)

    def blank(start: int, end: int) -> None:
        for index in range(start, end):
            if source[index] != "\n":
                masked[index] = " "

    def quoted_end(start: int, quote: str) -> int:
        index = start + 1
        while index < length:
            if source[index] == "\\":
                index += 2
            elif source[index] == quote:
                return index + 1
            else:
                index += 1
        return length

    def char_end(start: int) -> int | None:
        if start >= length or source[start] != "'" or start + 2 >= length:
            return None
        index = start + 1
        if source[index] == "\\":
            index += 1
            if index < length and source[index] == "u" and index + 1 < length and source[index + 1] == "{":
                close = source.find("}", index + 2)
                if close < 0:
                    return None
                index = close + 1
            else:
                index += 1
        else:
            index += 1
        return index + 1 if index < length and source[index] == "'" else None

    index = 0
    while index < length:
        if source.startswith("//", index):
            end = source.find("\n", index)
            end = length if end < 0 else end
            blank(index, end)
            index = end
            continue
        if source.startswith("/*", index):
            end, depth = index + 2, 1
            while end < length and depth:
                if source.startswith("/*", end):
                    depth += 1
                    end += 2
                elif source.startswith("*/", end):
                    depth -= 1
                    end += 2
                else:
                    end += 1
            blank(index, end)
            index = end
            continue
        raw_start = index
        if source.startswith("br", index) or source.startswith("r", index):
            if source.startswith("br", index):
                raw_start, quote = index, index + 2
            else:
                raw_start, quote = index, index + 1
            hashes = 0
            while quote + hashes < length and source[quote + hashes] == "#":
                hashes += 1
            if quote + hashes < length and source[quote + hashes] == '"':
                close = '"' + ("#" * hashes)
                end = source.find(close, quote + hashes + 1)
                end = length if end < 0 else end + len(close)
                blank(raw_start, end)
                index = end
                continue
        if source[index] == "\"" or (source[index] == "b" and index + 1 < length and source[index + 1] == '"'):
            start = index
            if source[index] == "b":
                index += 1
            end = quoted_end(index, '"')
            blank(start, end)
            index = end
            continue
        if source[index] == "'" or (source[index] == "b" and index + 1 < length and source[index + 1] == "'"):
            start = index
            if source[index] == "b":
                index += 1
            end = char_end(index)
            if end is not None:
                blank(start, end)
                index = end
                continue
        index += 1
    return "".join(masked)


def rust_without_test_items(source: str) -> str:
    """Blank each `#[cfg(test)]` item, leaving later production items visible."""
    if not RUST_TEST_CFG.search(source):
        return source
    masked = rust_code_mask(source)
    spans: list[tuple[int, int]] = []
    position = 0
    while True:
        match = RUST_CFG.search(masked, position)
        if match is None:
            break
        condition = match.group(1).strip()
        is_test = condition == "test"
        if condition.startswith("all(") and condition.endswith(")"):
            is_test = condition[4:-1].split(",", 1)[0].strip() == "test"
        if not is_test:
            position = match.end()
            continue
        start = match.start()
        item_start = match.end()
        while item_start < len(masked) and masked[item_start].isspace():
            item_start += 1
        while masked.startswith("#[", item_start):
            depth, cursor = 1, item_start + 2
            while cursor < len(masked) and depth:
                if masked[cursor] == "[":
                    depth += 1
                elif masked[cursor] == "]":
                    depth -= 1
                cursor += 1
            if depth:
                item_start = len(masked)
                break
            item_start = cursor
            while item_start < len(masked) and masked[item_start].isspace():
                item_start += 1
        end_marker = item_start
        while end_marker < len(masked) and masked[end_marker] not in "{;":
            end_marker += 1
        if end_marker >= len(masked):
            end = len(masked)
        elif masked[end_marker] == ";":
            end = end_marker + 1
        else:
            stack = ["}"]
            cursor = end_marker + 1
            while cursor < len(masked) and stack:
                char = masked[cursor]
                if char == "{":
                    stack.append("}")
                elif char == stack[-1]:
                    stack.pop()
                cursor += 1
            end = cursor
        spans.append((start, end))
        position = end
    if not spans:
        return source
    chunks: list[str] = []
    cursor = 0
    for start, end in spans:
        chunks.append(source[cursor:start])
        chunks.append("".join("\n" if char == "\n" else " " for char in source[start:end]))
        cursor = end
    chunks.append(source[cursor:])
    return "".join(chunks)


def is_prompt(text: str, keys: set[str]) -> bool:
    if KEY_SHAPE.match(text):
        return text in keys
    if NOT_COPY.search(text):
        return False
    return has_prompt_words(text) and bool(TEXT_SHAPE.search(text))


DEFAULT_VALUE = re.compile(r"\bdefaultValue\s*:")
DEFAULT_VALUE_REACH = 2  # lines after a key its call's defaultValue may sit on


def has_default_value_after(lines: list[str], i: int) -> bool:
    """Whether the call a string-table key opens on line i gives its English text in a defaultValue."""
    if not any("localized" in line for line in lines[max(0, i - 1):i + 1]):
        return False
    return any(DEFAULT_VALUE.search(line) for line in lines[i:i + 1 + DEFAULT_VALUE_REACH])


_RETRY_STEMS = ("again", "retry", "re-try", "reload", "reconnect")
_RETRY_STEMS_RE = re.compile(r"(?i)again|retry|re-try|reload|reconnect")
# A dotted/hyphenated key can only match a string literal (quotes) or JSX text (>...<).
_KEY_TOKEN = re.compile(r"[A-Za-z0-9_]+(?:[.\-][A-Za-z0-9_]+)+")


def _compile_key_trie_str(keys: set[str]) -> re.Pattern[str] | None:
    if not keys:
        return None
    trie: dict[str, dict] = {}
    for k in sorted(keys):
        node = trie
        for ch in k:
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


def _compile_key_trie_bytes_pair(
    keys_b: frozenset[bytes],
) -> tuple[re.Pattern[bytes] | None, re.Pattern[bytes] | None]:
    """Quote-anchored bytes trie regexes: keys only match whole string literals (or JSX text in .tsx)."""
    if not keys_b:
        return None, None
    trie: dict[bytes, dict] = {}
    for k in sorted(keys_b):
        node = trie
        for idx in range(len(k)):
            b = k[idx:idx + 1]
            node = node.setdefault(b, {})
        node[b""] = {}

    def _emit(node: dict[bytes, dict]) -> bytes:
        if b"" in node and len(node) == 1:
            return b""
        parts = [re.escape(c) + _emit(sub) for c, sub in sorted((c, s) for c, s in node.items() if c != b"")]
        body = parts[0] if len(parts) == 1 else b"(?:" + b"|".join(parts) + b")"
        if b"" in node:
            is_single = len(body) == 1 or (len(body) == 2 and body[0:1] == b"\\")
            return body + b"?" if (len(parts) > 1 or is_single) else b"(?:" + body + b")?"
        return body

    core = _emit(trie)
    quoted = re.compile(b"[\"\x27`]" + core + b"[\"\x27`]")
    tsx = re.compile(b"(?:[\"\x27`]|(?:>|\\*/)(?:[ \t\f\v\x1c-\x1f]|[\xc2-\xf4][\x80-\xbf]{1,3})*)" + core + b"(?![A-Za-z0-9_.\\-])")
    return quoted, tsx


def _match_line_indices(source: str, pattern: re.Pattern[str]) -> set[int]:
    out: set[int] = set()
    prev = 0
    lineno = 0
    for m in pattern.finditer(source):
        pos = m.start()
        lineno += source.count("\n", prev, pos)
        prev = pos
        out.add(lineno)
    return out


def _scan_lines(
    path: str,
    raw_text: str,
    keys: set[str],
    has_words: bool,
    has_keys: bool,
    key_re: re.Pattern[str] | None = None,
) -> tuple[list[Site], int]:
    stripped = strip_comments(raw_text)
    cand_lines: set[int] = set()
    if has_words:
        cand_lines.update(_match_line_indices(stripped, _RETRY_STEMS_RE))
    if has_keys:
        if key_re is not None:
            cand_lines.update(_match_line_indices(stripped, key_re))
        elif keys and ("." in stripped or "-" in stripped):
            cand_lines.update(_match_line_indices(stripped, _KEY_TOKEN))
    if not cand_lines:
        return [], 0
    raw_lines = raw_text.split("\n")
    lines = stripped.split("\n")
    is_rs = path.endswith(".rs")
    is_tsx = path.endswith(".tsx")
    unmarked: list[Site] = []
    marked = 0
    for i in sorted(cand_lines):
        line = lines[i]
        if is_rs and '"' not in line:
            continue
        if NOT_UI_LINE.search(line):
            continue
        if is_rs:
            said = [m.group(1) for m in RUST_STRING.finditer(line)]
        else:
            said = [g for m in STRING_LITERAL.finditer(line) for g in m.groups() if g is not None]
            if is_tsx:
                said += [m.group(1).strip() for m in JSX_TEXT.finditer(line)]
        hit = next((s for s in said if is_prompt(s, keys)), None)
        if hit is None:
            continue
        if KEY_SHAPE.match(hit) and has_default_value_after(lines, i):
            # `String(localized: "a.b", defaultValue: "Try again")`: the key and its English text are one
            # prompt; the defaultValue line is the site that counts (and the one a mark sits above).
            continue
        if any(MARK.search(raw_lines[j]) for j in range(max(0, i - MARK_REACH), i + 1)):
            marked += 1
        else:
            unmarked.append(Site(path, i + 1, hit))
    return unmarked, marked


def _sites_in_prechecked(
    path: str,
    raw: str,
    keys: set[str],
    has_words: bool,
    has_keys: bool,
    key_re: re.Pattern[str] | None = None,
) -> tuple[list[Site], int]:
    if not has_words and not has_keys:
        return [], 0
    if path.endswith(".rs") and "cfg(" in raw and "test" in raw:
        # rust_without_test_items only blanks #[cfg(test)] items; if the unmasked file has no prompt in any
        # string literal at all, masking test items cannot create one.
        unmasked_unmarked, unmasked_marked = _scan_lines(path, raw, keys, has_words, has_keys, key_re)
        if not unmasked_unmarked and not unmasked_marked:
            return [], 0
        masked_raw = rust_without_test_items(raw)
        return _scan_lines(path, masked_raw, keys, has_words, has_keys, key_re)
    return _scan_lines(path, raw, keys, has_words, has_keys, key_re)


def sites_in(path: str, raw: str, keys: set[str]) -> tuple[list[Site], int]:
    """The unmarked prompts in one file, and how many marked ones it has."""
    low = raw.lower()
    has_words = any(stem in low for stem in _RETRY_STEMS)
    key_re = _compile_key_trie_str(keys) if keys and ("." in raw or "-" in raw) else None
    has_keys = key_re is not None and key_re.search(raw) is not None
    return _sites_in_prechecked(path, raw, keys, has_words, has_keys, key_re)


_SCAN_CTX: tuple[str, set[str], re.Pattern[bytes] | None, re.Pattern[bytes] | None, re.Pattern[str] | None] | None = None


def _scan_one_retry(path: str) -> tuple[str, list[Site], int]:
    assert _SCAN_CTX is not None
    root_str, keys, key_re_b_quoted, key_re_b_tsx, key_re_s = _SCAN_CTX
    try:
        with open(os.path.join(root_str, path), "rb") as handle:
            raw_b = handle.read()
    except OSError:
        return path, [], 0
    low_b = raw_b.lower()
    has_word_b = any(stem in low_b for stem in _RETRY_STEMS_B)
    key_re_b = key_re_b_tsx if path.endswith(".tsx") else key_re_b_quoted
    has_key_b = (
        key_re_b is not None
        and (b"." in raw_b or b"-" in raw_b)
        and key_re_b.search(raw_b) is not None
    )
    if not has_word_b and not has_key_b:
        return path, [], 0
    text = raw_b.decode("utf-8", errors="replace")
    if "\r" in text:
        text = text.replace("\r\n", "\n").replace("\r", "\n")
    found, kept = _sites_in_prechecked(path, text, keys, has_word_b, has_key_b, key_re_s)
    return path, found, kept


def _scan_chunk_retry(paths: list[str]) -> tuple[list[tuple[str, list[Site]]], int]:
    non_empty: list[tuple[str, list[Site]]] = []
    marked = 0
    for path in paths:
        _, found, kept = _scan_one_retry(path)
        marked += kept
        if found:
            non_empty.append((path, found))
    return non_empty, marked


def scan(root: Path) -> tuple[dict[str, list[Site]], int]:
    global _SCAN_CTX
    tables, work = _tracked_split(root)
    keys = retry_keys(root, tables)
    keys_b = frozenset(k.encode("utf-8") for k in keys)
    key_re_b_quoted, key_re_b_tsx = _compile_key_trie_bytes_pair(keys_b)
    key_re_s = _compile_key_trie_str(keys)
    prev_ctx = _SCAN_CTX
    _SCAN_CTX = (str(root), keys, key_re_b_quoted, key_re_b_tsx, key_re_s)
    by_file: dict[str, list[Site]] = {}
    marked = 0
    try:
        if (
            len(work) >= 256
            and sys.modules.get(__name__) is not None
            and len(threading.enumerate()) == 1
        ):
            workers = min(os.cpu_count() or 1, 8)
            if workers > 1:
                try:
                    ctx = multiprocessing.get_context("fork")
                    chunk_size = max(64, (len(work) + workers * 4 - 1) // (workers * 4))
                    chunks = [work[i:i + chunk_size] for i in range(0, len(work), chunk_size)]
                    with ctx.Pool(processes=workers) as pool:
                        for part_files, part_marked in pool.map(_scan_chunk_retry, chunks):
                            marked += part_marked
                            for path, found in part_files:
                                by_file[path] = found
                    return by_file, marked
                except Exception:
                    pass
        part_files, part_marked = _scan_chunk_retry(work)
        marked += part_marked
        for path, found in part_files:
            by_file[path] = found
    finally:
        _SCAN_CTX = prev_ctx
    return by_file, marked


def read_baseline(path: Path) -> dict[str, int]:
    rows: dict[str, int] = {}
    if not path.exists():
        return rows
    for line in path.read_text(encoding="utf-8").split("\n"):
        if not line.strip() or line.startswith("#"):
            continue
        name, _, count = line.partition("\t")
        rows[name] = int(count)
    return rows


def write_baseline(path: Path, rows: dict[str, int]) -> None:
    body = "".join(f"{name}\t{count}\n" for name, count in sorted(rows.items()) if count > 0)
    path.write_text(BASELINE_HEADER + body, encoding="utf-8")


_HUNK_RE = re.compile(rb"^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@", re.M)


def changed_lines(root: Path, revision: str) -> dict[str, set[int]]:
    """Added lines per file, using NUL-delimited names for unusual Git paths."""
    git = ["git", "-C", str(root), "diff", "--no-ext-diff", "--no-color", "--no-renames"]
    paths = subprocess.check_output([*git, "--name-only", "-z", "--diff-filter=AM",
                                     revision, "--", *SURFACES], timeout=30)
    cand = [
        p for p in (os.fsdecode(name) for name in paths.split(b"\0") if name)
        if p.endswith(SOURCE_SUFFIXES) and not SKIP.search(p)
    ]
    if not cand:
        return {}
    if (len(cand) > 1 and subprocess.check_output is _DEFAULT_CHECK_OUTPUT
            and all("\n" not in p and "\r" not in p and "\t" not in p for p in cand)):
        patch = subprocess.check_output(
            ["git", "-C", str(root), "-c", "core.quotePath=false", "diff",
             "--no-ext-diff", "--no-color", "--no-renames", "--unified=0", revision, "--", *cand],
            timeout=60,
        )
        result: dict[str, set[int]] = {p: set() for p in cand}
        cand_set = set(cand)
        cur_path: str | None = None
        for line in patch.splitlines():
            if line.startswith(b"+++ b/"):
                p = os.fsdecode(line[6:])
                cur_path = p if p in cand_set else None
            elif line.startswith(b"diff --git "):
                cur_path = None
            elif cur_path is not None and line.startswith(b"@@ "):
                m = _HUNK_RE.match(line)
                if m:
                    start = int(m[1])
                    result[cur_path].update(range(start, start + int(m[2] or 1)))
        return result
    result = {}
    for path in cand:
        patch = subprocess.check_output([*git, "--unified=0", revision, "--", path], timeout=30)
        lines: set[int] = set()
        for match in _HUNK_RE.finditer(patch):
            start = int(match[1])
            lines.update(range(start, start + int(match[2] or 1)))
        result[path] = lines
    return result


def check(root: Path, *, list_all: bool = False, update: bool = False, seed: bool = False,
          changed_from: str | None = None, out=sys.stdout) -> int:
    by_file, marked = scan(root)
    added = changed_lines(root, changed_from) if changed_from else None
    baseline_path = root / BASELINE
    baseline = read_baseline(baseline_path)
    if list_all:
        for sites in by_file.values():
            for s in sites:
                print(f"{s.path}:{s.line}: {s.text!r}", file=out)
        print(f"retry prompts: {sum(map(len, by_file.values()))} unmarked in {len(by_file)} files, {marked} marked",
              file=out)
        return 0
    if seed:
        write_baseline(baseline_path, {p: len(s) for p, s in by_file.items()})
        print(f"retry prompts: wrote {BASELINE} ({len(by_file)} files)", file=out)
        return 0
    if update:
        # A row whose file is not on disk here (a sparse checkout, a partial copy) keeps its count: this tree did
        # not read it. A sparse wt checkout once lowered every ios/ row to 0 and turned the base red.
        rows = {p: min(c, len(by_file.get(p, []))) if (root / p).is_file() else c for p, c in baseline.items()}
        write_baseline(baseline_path, rows)
        print(f"retry prompts: lowered {BASELINE} to the tree's counts", file=out)
    problems: list[str] = []
    for path, sites in sorted(by_file.items()):
        if added is not None:
            sites = [site for site in sites if site.line in added.get(path, set())]
        allowed = baseline.get(path, 0) if added is None else 0
        if len(sites) > allowed:
            problems.append(
                f"{path}: {len(sites)} retry prompt(s), {allowed} allowed. Retry automatically (jittered backoff while "
                f"the view is shown, one quiet line after the shared bound) and fix the failure at its root; keep a "
                f"prompt only where retrying has a cost or side effect the person must choose, marked "
                f"`retry-prompt-ok: <reason>`:")
            problems += [f"    line {s.line}: {s.text!r}" for s in sites]
    notes: list[str] = []
    if not update and added is None:
        for path, allowed in sorted(baseline.items()):
            now = len(by_file.get(path, []))
            if now < allowed:
                notes.append(f"{path}: {now} retry prompt(s), its row says {allowed}; lower it: "
                                f"python3 {BASELINE.replace('retry-prompts-baseline.tsv', 'check-retry-prompts.py')} "
                                f"--update-baseline")
    for note in notes:
        print(f"note: {note}", file=out)
    if problems:
        print("retry prompts (Leo 2026-11-22: \"vacuous decisions like that should be just done\"):", file=out)
        for p in problems:
            print(p, file=out)
        return 1
    count = sum(len(sites) for sites in by_file.values()) if added is None else sum(
        1 for path, sites in by_file.items() for site in sites if site.line in added.get(path, set()))
    print(f"retry prompts: ok ({count} baseline, {marked} marked with a reason)", file=out)
    return 0


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--root", type=Path, default=ROOT)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--list", action="store_true", help="print every unmarked prompt")
    group.add_argument("--update-baseline", action="store_true", help="lower rows to the tree's counts")
    group.add_argument("--changed-from", metavar="REVISION",
                       help="check only newly added prompt lines against REVISION")
    group.add_argument("--seed-baseline", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args(argv)
    if os.environ.get("CMUX_RETRY_PROMPTS_SEED") != "1" and args.seed_baseline:
        parser.error("--seed-baseline writes every count anew; set CMUX_RETRY_PROMPTS_SEED=1 to mean it")
    return check(args.root.resolve(), list_all=args.list, update=args.update_baseline,
                 seed=args.seed_baseline, changed_from=args.changed_from)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
