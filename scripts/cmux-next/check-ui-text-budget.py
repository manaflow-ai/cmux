#!/usr/bin/env python3
"""UI text says only what the person can act on (Leo, 2026-11-16: "this needs to shut up / most of our s***
probably needs to shut up / and stop writing so much s***").

Every visible string has a word budget by the kind of place it is drawn. The check reads every string table
(`*.xcstrings`, English value, else the key) under the roots below and the settings schema
(`schemas/settings/source/*.json`: a row's `summary` is drawn on every row, its `help` only feeds Settings search),
names each string's kind from its key, and fails a string over its kind's budget.

Legal, privacy and consent copy is its own kind, `legal`, with its own budget: it says what the law or the person's
consent needs (what is kept, for how long, who sees it), so cutting it to a hint's budget cuts the disclosure (Leo,
2026-12-15, on a change that shortened the privacy and consent strings: "hold 84106 and maybe 84123? idk what the
point of them are"). A prose key with a word of LEGAL_WORDS is legal; a key whose name does not say so is a row of
LEGAL_KEYS with the reason it is legal copy. Labels, statuses and errors keep their own budgets.

Strings over budget when the check landed are rows of `scripts/cmux-next/ui-text-budget-allowlist.tsv`
(path, key, words, budget, and an optional reason). The list only shrinks, except for existing copy:
  - a string over budget with no row fails: cut it (delete it, or shorten it);
  - a change may add a row only for existing copy: the row carries a reason (its fifth field) and the string's
    text is the same at `--base` as now. A new or edited string is never listed: cut it (Leo, 2026-12-15, on a
    change that shortened his existing copy to fit: "idk what the point of them are");
  - a row whose string grew past its row's count fails;
  - a stale row (the string is gone, within budget or shorter than its row) fails; the fix is
    `--write-allowlist`, which only drops rows or lowers their counts;
  - a row whose table git tracks but the checkout lacks (a sparse checkout) exits 2 before judging or writing:
    read as gone, `--write-allowlist` would drop rows CI still needs;
  - with `--base REF` (CI passes the pull request's base) a row the base lacks (unless it is existing copy with a
    reason, above), or a row whose count is higher than the base's, fails. A `--base` git cannot resolve exits 2.
`--write-allowlist` keeps each row's reason.

  python3 scripts/cmux-next/check-ui-text-budget.py [--base REF] [--write-allowlist] [--report] [ROOT]
"""
from __future__ import annotations

import argparse
import glob
import json
import os
import re
import subprocess
import sys
import threading
from concurrent.futures import ThreadPoolExecutor
from functools import cached_property
from dataclasses import dataclass
from typing import Callable

# The budgets, in words, by kind. Tune here, with evidence (the counts `--report` prints).
#   kind        budget  key words that name it (the key's last segment, read from its end)
BUDGETS: dict[str, int] = {
    "label": 6,  # title label name button placeholder action cta heading
    "status": 12,  # status toast banner badge line state, and state words: running done offline busy ...
    "error": 20,  # error failed refused unavailable timedOut invalid conflict: the cause and the one next step
    "cli": 30,  # a CLI or socket refusal (a `cli` segment, or a `handlers.` / `control.` key): cause, then next step
    "empty": 10,  # empty none nothing
    "summary": 10,  # a settings row's `summary` (drawn on every row)
    "hint": 25,  # hint subtitle detail body message description lead intro help tooltip caption footer note
    "dialog": 40,  # a hint-kind string under a dialog, alert, confirm or sheet key
    "search-help": 60,  # a settings row's `help` (Settings search and the schema export only)
    "legal": 60,  # legal, privacy and consent prose: what is kept, for how long, who sees it (LEGAL_WORDS, LEGAL_KEYS)
    "text": 25,  # a key that names no kind (an English sentence used as its own key)
}

KIND_WORDS: dict[str, str] = {}
for _kind, _words in {
    "label": "title label name button placeholder action cta heading",
    "status": "status toast banner badge line state running done offline online busy connecting reconnecting "
              "connected disconnected waiting loading pending ready idle stopped paused queued success succeeded",
    "error": "error errors failed failure refused refusal unavailable timedout invalid conflict conflicts",
    "empty": "empty none nothing",
    "hint": "hint subtitle detail details body message description lead intro help tooltip caption footer note "
            "summary explanation info",
}.items():
    for _word in _words.split():
        KIND_WORDS[_word] = _kind
DIALOG_WORDS = {"dialog", "alert", "confirm", "confirmation", "sheet"}
# A label word after one of these names a state, not a label ("copyName.noName", "laneNeedsName", "badAction": a refusal).
NOT_LABEL_WORDS = {"no", "needs", "missing", "removed", "gone", "required", "unknown", "not", "bad"}
CLI_FIRST_SEGMENTS = {"handlers", "control", "cli"}
# A prose key (hint, dialog or text) with one of these words anywhere in it is legal copy.
LEGAL_WORDS = {"consent", "privacy", "legal", "terms", "license", "disclosure"}
# Legal copy whose key does not say so: key -> why it is legal copy. Add a row only for a disclosure the person
# must read to consent or that the law requires; anything else is cut to its kind's budget.
LEGAL_KEYS: dict[str, str] = {
    "mobile.diagnostics.notice": "the phone's diagnostics privacy notice: what is reported, kept 30 days, the "
                                 "crash provider's IP retention, and what reports exclude",
}
PROSE_KINDS = {"hint", "dialog", "text"}

TABLE_ROOTS = ("webviews/src", "Packages/macOS/CmuxNext", "Packages/iOS", "Packages/Shared", "cmux-next-ios")
SKIP_DIRS = {"node_modules", ".build", "build", "DerivedData", ".git"}
SCHEMA_GLOB = "schemas/settings/source/*.json"
SCHEMA_FIELDS = {"summary": "summary", "help": "search-help"}
ALLOWLIST = "scripts/cmux-next/ui-text-budget-allowlist.tsv"
HEADER = ("# Strings over their word budget (scripts/cmux-next/check-ui-text-budget.py). The list only shrinks:\n"
          "# cut a string and run the check with --write-allowlist. A row is added only for existing copy (its text\n"
          "# unchanged since the base), with a reason.\n"
          "# path\tkey\twords\tbudget\t[reason]\n")
LEO = "(Leo: say only what the person can act on)"

WORD = re.compile(r"[A-Za-z0-9'\u2019]+")
# printf specifiers (%@, %lld, %1$@) and {named} placeholders: one word each.
PLACEHOLDER = re.compile(r"%(?:\d+\$)?[-+ #0]*\d*(?:\.\d+)?(?:hh|h|ll|l|q|L|z|t|j)?[@dDuUxXoOfFeEgGcCsSpaAi]|\{[^{}]*\}")
CAMEL = re.compile(r"[A-Z]+(?![a-z])|[A-Z]?[a-z]+|\d+")
KEY_VALID = re.compile(r"[A-Za-z0-9_.\-]+")
KEY_SPLIT = re.compile(r"[._\-]+")


@dataclass(frozen=True)
class Text:
    path: str
    key: str
    value: str
    kind: str

    @cached_property
    def words(self) -> int:
        return count_words(self.value)

    @property
    def budget(self) -> int:
        return BUDGETS[self.kind]


def count_words(value: str) -> int:
    text = PLACEHOLDER.sub(" X ", value) if ("%" in value or "{" in value) else value
    return len(WORD.findall(text))


def key_tokens(segment: str) -> list[str]:
    return [token.lower() for token in CAMEL.findall(segment)]


def _classify_key(key: str) -> tuple[str, list[list[str]] | None]:
    if not key or " " in key or KEY_VALID.fullmatch(key) is None:
        return "text", None
    segments = [s for s in KEY_SPLIT.split(key) if s]
    if not segments:
        return "text", None
    tokens_by_segment = [key_tokens(s) for s in segments]
    if segments[0].lower() in CLI_FIRST_SEGMENTS or any(s.lower() == "cli" for s in segments):
        return "cli", tokens_by_segment
    found = None
    for tokens in reversed(tokens_by_segment):
        for token in reversed(tokens):
            if token in KIND_WORDS:
                found = KIND_WORDS[token]
                break
        if found:
            break
        if len(tokens) > 1:
            for i in range(len(tokens) - 2, -1, -1):
                joined = tokens[i] + tokens[i + 1]
                if joined in KIND_WORDS:
                    found = KIND_WORDS[joined]
                    break
            if found:
                break
    if found is None:
        return "text", tokens_by_segment
    if found == "label" and any(t in NOT_LABEL_WORDS for t in tokens_by_segment[-1]):
        return "status", tokens_by_segment
    if found in ("hint", "text") and any(t in DIALOG_WORDS for tokens in tokens_by_segment for t in tokens):
        return "dialog", tokens_by_segment
    return found, tokens_by_segment


def kind_of(key: str) -> str:
    """The kind a key names: its last segment's words read from the end, then earlier segments'. Prose that is
    legal, privacy or consent copy is `legal`."""
    if key in LEGAL_KEYS:
        return "legal"
    kind, tokens_by_segment = _classify_key(key)
    if kind in PROSE_KINDS and tokens_by_segment is not None:
        if any(t in LEGAL_WORDS for tokens in tokens_by_segment for t in tokens):
            return "legal"
    return kind


def base_kind_of(key: str) -> str:
    return _classify_key(key)[0]


def english(entry: object, key: str) -> str:
    """A table entry's English: its stringUnit, else its plural `other` variation, else the key."""
    loc = ((entry or {}).get("localizations") or {}).get("en") if isinstance(entry, dict) else None
    if isinstance(loc, dict):
        unit = loc.get("stringUnit")
        if isinstance(unit, dict) and isinstance(unit.get("value"), str):
            return unit["value"]
        plural = ((loc.get("variations") or {}).get("plural") or {})
        for form in ("other", "one"):
            unit = (plural.get(form) or {}).get("stringUnit") or {}
            if isinstance(unit.get("value"), str):
                return unit["value"]
    return key


def tables(root: str) -> list[str]:
    found: list[str] = []
    stack = [os.path.join(root, top) for top in TABLE_ROOTS]
    while stack:
        directory = stack.pop()
        try:
            with os.scandir(directory) as entries:
                for entry in entries:
                    name = entry.name
                    try:
                        if entry.is_dir(follow_symlinks=False):
                            if name not in SKIP_DIRS:
                                stack.append(entry.path)
                        elif name.endswith(".xcstrings"):
                            found.append(entry.path)
                    except OSError:
                        continue
        except OSError:
            continue
    found.sort()
    return found


def schema_texts(root: str) -> tuple[list[Text], set[str]]:
    """Settings rows' `summary` and `help`, and every string key the schema owns (its tables copy them)."""
    texts: list[Text] = []
    owned: set[str] = set()
    for path in sorted(glob.glob(os.path.join(root, SCHEMA_GLOB))):
        rel = os.path.relpath(path, root)
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)

        def walk(node: object) -> None:
            if isinstance(node, dict):
                for field, value in node.items():
                    if isinstance(value, dict) and isinstance(value.get("key"), str) and isinstance(value.get("text"), str):
                        owned.add(value["key"])
                        if field in SCHEMA_FIELDS:
                            texts.append(Text(rel, value["key"], value["text"], SCHEMA_FIELDS[field]))
                    walk(value)
            elif isinstance(node, list):
                for value in node:
                    walk(value)

        walk(data)
    return texts, owned


_COLLECT_CTX: tuple[str, set[str]] | None = None


def _collect_table_chunk(paths: list[str]) -> list[Text]:
    assert _COLLECT_CTX is not None
    root, owned = _COLLECT_CTX
    prefix = root if root.endswith(os.sep) else root + os.sep
    prefix_len = len(prefix)
    out: list[Text] = []
    for path in paths:
        rel = path[prefix_len:] if path.startswith(prefix) else os.path.relpath(path, root)
        # An entry file of a one-file-per-key table (<Table>.xcstrings.d/<key>.xcstrings,
        # scripts/cmux-next/string_catalogs.py) is judged and listed as its table's.
        slash = rel.rfind(os.sep)
        if slash > 0 and rel.endswith(".xcstrings.d", 0, slash):
            rel = rel[: slash - 2]
        with open(path, "rb") as handle:
            data = json.loads(handle.read())
        for key, entry in (data.get("strings") or {}).items():
            if key in owned:
                continue
            out.append(Text(rel, key, english(entry, key), kind_of(key)))
    return out


def collect(root: str) -> list[Text]:
    texts, owned = schema_texts(root)
    all_tables = tables(root)
    global _COLLECT_CTX
    _COLLECT_CTX = (root, owned)
    workers = min(os.cpu_count() or 1, 16)
    try:
        if (len(all_tables) >= 128 and workers >= 2
                and getattr(sys.modules.get(__name__), "_collect_table_chunk", None) is _collect_table_chunk):
            chunk_size = max(64, (len(all_tables) + workers * 4 - 1) // (workers * 4))
            chunks = [all_tables[i:i + chunk_size] for i in range(0, len(all_tables), chunk_size)]
            used_fork = False
            if sys.platform != "win32" and threading.active_count() == 1:
                import multiprocessing
                try:
                    ctx = multiprocessing.get_context("fork")
                    with ctx.Pool(processes=workers) as pool:
                        for group in pool.map(_collect_table_chunk, chunks):
                            texts.extend(group)
                    used_fork = True
                except (OSError, ValueError):
                    pass
            if not used_fork:
                with ThreadPoolExecutor(max_workers=min(workers, 8)) as pool:
                    for group in pool.map(_collect_table_chunk, chunks):
                        texts.extend(group)
        else:
            texts.extend(_collect_table_chunk(all_tables))
    finally:
        _COLLECT_CTX = None
    return texts


def escape(field: str) -> str:
    return field.replace("\\", "\\\\").replace("\t", "\\t").replace("\n", "\\n").replace("\r", "\\r")


def unescape(field: str) -> str:
    return re.sub(r"\\(.)", lambda m: {"t": "\t", "n": "\n", "r": "\r"}.get(m.group(1), m.group(1)), field)


Row = tuple[str, str]


def parse_rows(text: str, source: str,
               reasons: dict[Row, str] | None = None) -> tuple[dict[Row, tuple[int, int]], list[str]]:
    """The rows, and problems; each row's reason (its optional fifth field) goes into `reasons` when given."""
    rows: dict[Row, tuple[int, int]] = {}
    problems: list[str] = []
    for number, line in enumerate(text.splitlines(), 1):
        if not line.strip() or line.startswith("#"):
            continue
        parts = line.split("\t")
        if len(parts) not in (4, 5) or not parts[2].isdigit() or not parts[3].isdigit():
            problems.append(f"{source}:{number}: a row is path, key, words, budget, [reason] (tab-separated)")
            continue
        row = (unescape(parts[0]), unescape(parts[1]))
        if row in rows:
            problems.append(f"{source}:{number}: duplicate row for {row[0]}: {row[1]}")
        rows[row] = (int(parts[2]), int(parts[3]))
        if reasons is not None and len(parts) == 5 and unescape(parts[4]).strip():
            reasons[row] = unescape(parts[4]).strip()
    return rows, problems


def render_rows(rows: dict[Row, tuple[int, int]], reasons: dict[Row, str] | None = None) -> str:
    reasons = reasons or {}
    body = "".join(f"{escape(p)}\t{escape(k)}\t{w}\t{b}"
                   + (f"\t{escape(reasons[(p, k)])}" if reasons.get((p, k)) else "") + "\n"
                   for (p, k), (w, b) in sorted(rows.items()))
    return HEADER + body


def git(root: str, *args: str) -> subprocess.CompletedProcess:
    return subprocess.run(["git", "-C", root, *args], capture_output=True, text=True)


def not_checked_out(root: str, rows: dict[Row, tuple[int, int]]) -> list[str]:
    """Row paths git tracks that are missing on disk (a sparse checkout). Their strings would read as gone, and
    `--write-allowlist` would drop rows CI still needs, so the check refuses to judge them."""
    paths = sorted({path for path, _ in rows if not os.path.exists(os.path.join(root, path))})
    if not paths:
        return []
    listed = git(root, "ls-files", "--", *paths)
    return [path for path in listed.stdout.splitlines() if path] if listed.returncode == 0 else []


def base_rows(root: str, base: str) -> dict[Row, tuple[int, int]] | None:
    """The list at `base`; None when the base has no list (the change that adds it). Raises on a bad ref."""
    if git(root, "rev-parse", "--verify", "--quiet", f"{base}^{{commit}}").returncode != 0:
        raise LookupError(base)
    shown = git(root, "show", f"{base}:{ALLOWLIST}")
    if shown.returncode != 0:
        return None
    return parse_rows(shown.stdout, f"{base}:{ALLOWLIST}")[0]


def base_value(root: str, base: str, row: Row) -> str | None:
    """The row's English at `base` (its table, or the table's one-file-per-key entry); None when the base lacks it."""
    path, key = row
    for rel in (path, f"{path}.d/{key}.xcstrings"):
        shown = git(root, "show", f"{base}:{rel}")
        if shown.returncode != 0:
            continue
        try:
            strings = json.loads(shown.stdout).get("strings") or {}
        except (ValueError, AttributeError):
            continue
        if key in strings:
            return english(strings[key], key)
    return None


def judge(texts: list[Text], rows: dict[Row, tuple[int, int]],
          base: dict[Row, tuple[int, int]] | None, reasons: dict[Row, str] | None = None,
          base_text: Callable[[Row], str | None] | None = None) -> list[str]:
    failures: list[str] = []
    current: dict[Row, Text] = {}
    for text in texts:
        current.setdefault((text.path, text.key), text)
    over_budget = [(row, text) for row, text in current.items() if text.words > text.budget]
    over_budget.sort(key=lambda item: item[0])
    for row, text in over_budget:
        words = text.words
        listed = rows.get(row)
        message = f"{text.path}: {text.key}: {words} words, budget {text.budget} for {text.kind} {LEO}"
        if listed is None:
            failures.append(message)
        elif words > listed[0]:
            failures.append(f"{message}; it grew past its allowlist row ({listed[0]}): cut it back")
    for row, (words, budget) in sorted(rows.items()):
        text = current.get(row)
        now = text.words if text else None
        if text is None:
            why = "the string is gone"
        elif now <= text.budget:
            why = f"it is {now} words, within budget {text.budget}"
        elif now < words or budget != text.budget:
            why = f"it is {now} words, budget {text.budget} (row says {words}, {budget})"
        else:
            why = None
        if why:
            failures.append(f"{ALLOWLIST}: stale row {row[0]}: {row[1]}: {why}; "
                            f"fix: python3 scripts/cmux-next/check-ui-text-budget.py --write-allowlist")
    if base is not None:
        for row, (words, _) in sorted(rows.items()):
            before = base.get(row)
            if before is None:
                text = current.get(row)
                if not (reasons or {}).get(row):
                    failures.append(f"{ALLOWLIST}: new row {row[0]}: {row[1]}: the list only shrinks; cut the string "
                                    f"instead, or, for existing copy unchanged since the base, give the row a reason "
                                    f"(its fifth field) {LEO}")
                elif text is None or base_text is None or base_text(row) != text.value:
                    failures.append(f"{ALLOWLIST}: new row {row[0]}: {row[1]}: its text is new or changed since the "
                                    f"base, so it is not existing copy; cut the string instead {LEO}")
            elif words > before[0]:
                failures.append(f"{ALLOWLIST}: row {row[0]}: {row[1]} grew from {before[0]} to {words} words: the "
                                f"list only shrinks; cut the string instead {LEO}")
    return failures


def shrunk(texts: list[Text], rows: dict[Row, tuple[int, int]]) -> dict[Row, tuple[int, int]]:
    """Rows still over budget, each at most its current count; never a new row, never a higher count."""
    current = {(t.path, t.key): t for t in texts}
    kept: dict[Row, tuple[int, int]] = {}
    for row, (words, budget) in rows.items():
        text = current.get(row)
        if text is None or text.words <= text.budget:
            continue
        kept[row] = (min(words, text.words), text.budget)
    return kept


def seeded(texts: list[Text]) -> dict[Row, tuple[int, int]]:
    return {(t.path, t.key): (t.words, t.budget) for t in texts if t.words > t.budget}


def report(texts: list[Text]) -> None:
    by_kind: dict[str, list[int]] = {}
    for text in texts:
        by_kind.setdefault(text.kind, []).append(text.words)
    print(f"{len({t.path for t in texts})} files, {len(texts)} strings, {sum(t.words for t in texts)} words")
    for kind, counts in sorted(by_kind.items()):
        counts.sort()
        over = sum(1 for c in counts if c > BUDGETS[kind])
        p90 = counts[int(len(counts) * 0.9)] if counts else 0
        print(f"  {kind:12} budget {BUDGETS[kind]:3}  strings {len(counts):6}  p90 {p90:3}  max {counts[-1]:4}  "
              f"over {over}")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("root", nargs="?", default=".")
    parser.add_argument("--base", help="the revision this change is judged against (CI: the pull request's base)")
    parser.add_argument("--write-allowlist", action="store_true",
                        help="drop stale rows and lower counts to the strings' current words; adds no row")
    parser.add_argument("--seed-allowlist", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--report", action="store_true", help="print strings and over-budget counts per kind")
    args = parser.parse_args(argv)
    root = os.path.abspath(args.root)
    texts = collect(root)
    if args.report:
        report(texts)
        return 0
    list_path = os.path.join(root, ALLOWLIST)
    text = open(list_path, encoding="utf-8").read() if os.path.exists(list_path) else ""
    reasons: dict[Row, str] = {}
    rows, problems = parse_rows(text, ALLOWLIST, reasons)
    missing = not_checked_out(root, rows)
    if missing:
        for path in missing:
            print(f"check-ui-text-budget: {path} is tracked but not checked out (a sparse checkout); its rows "
                  f"cannot be judged. next: git sparse-checkout add /{path}", file=sys.stderr)
        return 2
    if args.seed_allowlist or args.write_allowlist:
        new = seeded(texts) if args.seed_allowlist else shrunk(texts, rows)
        # A first seed may run in a tree with no scripts/cmux-next/ yet (a fresh fixture repo).
        os.makedirs(os.path.dirname(list_path), exist_ok=True)
        with open(list_path, "w", encoding="utf-8") as handle:
            handle.write(render_rows(new, reasons))
        print(f"{ALLOWLIST}: {len(rows)} -> {len(new)} rows")
        return 0
    base = None
    if args.base:
        try:
            base = base_rows(root, args.base)
        except LookupError:
            print(f"check-ui-text-budget: --base {args.base} does not resolve to a commit; fetch it or pass a "
                  f"reachable revision", file=sys.stderr)
            return 2
    failures = problems + judge(texts, rows, base, reasons,
                                (lambda row: base_value(root, args.base, row)) if args.base else None)
    for failure in failures:
        print(failure)
    if failures:
        print(f"{len(failures)} UI text budget failure(s). Cut the text (delete the string and its use, or "
              f"shorten it); budgets are the table at the top of scripts/cmux-next/check-ui-text-budget.py.")
        return 1
    over = sum(1 for t in texts if t.words > t.budget)
    print(f"UI text budget: {len(texts)} strings, {over} over budget, all listed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
