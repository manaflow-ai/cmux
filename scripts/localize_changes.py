#!/usr/bin/env python3
"""Prepare, import, and validate localization work for the current git diff."""

from __future__ import annotations

import argparse
import importlib.util
import json
import os
import re
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Iterable

SCRIPT_DIR = Path(__file__).resolve().parent
ROOT = SCRIPT_DIR.parent
CATALOG_SPEC = importlib.util.spec_from_file_location("cmux_localization_catalog", SCRIPT_DIR / "localization_catalog.py")
if CATALOG_SPEC is None or CATALOG_SPEC.loader is None:
    raise RuntimeError("unable to load scripts/localization_catalog.py")
CATALOG = importlib.util.module_from_spec(CATALOG_SPEC)
sys.modules[CATALOG_SPEC.name] = CATALOG
CATALOG_SPEC.loader.exec_module(CATALOG)

SWIFT_CALL = re.compile(
    r"(?P<kind>String\s*\(\s*localized:|LocalizedStringResource\s*\()\s*"
    r'(?P<key>"(?:\\.|[^"\\])*")'

)
MULTILINE = r'"""[\s\S]*?"""'
SWIFT_DEFAULT = re.compile(
    r'defaultValue\s*:\s*(?P<value>' + MULTILINE + r'|"(?:\\.|[^"\\])*")'
)
SWIFT_COMMENT = re.compile(
    r'comment\s*:\s*(?P<comment>' + MULTILINE + r'|"(?:\\.|[^"\\])*")'
)
WEB_LOCALES = re.compile(r"export\s+const\s+locales\s*=\s*\[(?P<body>[\s\S]*?)\]\s*as\s+const")
QUOTED = re.compile(r'"((?:\\.|[^"\\])*)"|\'((?:\\.|[^\'\\])*)\'')
INTEGER_FORMAT = re.compile(r"%(?:\d+\$)?(?:hh|ll|[hlLqjzt])?[diouxX]")
_UNICODE_HEX_RE = re.compile(r"[0-9A-Fa-f]{1,8}")
_SWIFT_ESCAPES = {"n": "\n", "r": "\r", "t": "\t", '"': '"', "\\": "\\", "0": "\0", "\n": ""}
_SWIFT_SUFFIX_TOK_RE = re.compile(r'"""|"(?:\\.|[^"\\])*"|[()]')


@dataclass(frozen=True)
class SwiftMessage:
    path: str
    key: str
    source: str
    comment: str | None = None


@dataclass
class PreparationResult:
    changed_keys: list[tuple[Path, str]]
    prepared: int
    stale: int
    attention: list[str]


def run_git(root: Path, *args: str, check: bool = True) -> str:
    result = subprocess.run(
        ["git", *args],
        cwd=root,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )
    if check and result.returncode:
        detail = result.stderr.strip() or result.stdout.strip() or f"git {' '.join(args)} failed"
        raise ValueError(detail)
    return result.stdout


def resolve_root() -> Path:
    output = run_git(Path.cwd(), "rev-parse", "--show-toplevel")
    return Path(output.strip()).resolve()


def resolve_base(root: Path, requested: str | None) -> str:
    requested = requested or os.environ.get("CMUX_LOCALIZATION_BASE")
    if requested:
        run_git(root, "rev-parse", "--verify", requested)
        return run_git(root, "merge-base", "HEAD", requested).strip()
    for candidate in ("refs/remotes/upstream/main", "refs/remotes/origin/main", "refs/heads/main"):
        if run_git(root, "rev-parse", "--verify", candidate, check=False).strip():
            return run_git(root, "merge-base", "HEAD", candidate).strip()
    raise ValueError("cannot determine localization diff base; pass --base <ref>")


def changed_files(root: Path, base: str) -> list[str]:
    tracked = {
        line for line in run_git(root, "diff", "--name-only", "--diff-filter=ACDMRT", base, "--").splitlines()
        if line
    }
    untracked = {
        line for line in run_git(root, "ls-files", "--others", "--exclude-standard").splitlines()
        if line
    }
    return sorted(tracked | untracked)


def base_text(root: Path, base: str, path: str) -> str:
    result = subprocess.run(
        ["git", "show", f"{base}:{path}"],
        cwd=root,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        check=False,
    )
    return result.stdout if result.returncode == 0 else ""


_DEFAULT_BASE_TEXT = base_text


def _batch_base_texts(root: Path, base: str, paths: Iterable[str]) -> dict[str, str]:
    """Fetch multiple `{base}:{path}` blobs in a single `git cat-file --batch` call."""
    unique = list(dict.fromkeys(paths))
    if not unique:
        return {}
    if base_text is not _DEFAULT_BASE_TEXT or len(unique) == 1:
        return {p: base_text(root, base, p) for p in unique}
    payload = "".join(f"{base}:{p}\n" for p in unique).encode("utf-8")
    proc = subprocess.run(
        ["git", "cat-file", "--batch"],
        cwd=root,
        input=payload,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        check=False,
    )
    if proc.returncode != 0:
        return {p: base_text(root, base, p) for p in unique}
    raw = proc.stdout
    out: dict[str, str] = {}
    pos = 0
    raw_len = len(raw)
    for p in unique:
        nl = raw.find(b"\n", pos)
        if nl < 0:
            out[p] = ""
            continue
        header = raw[pos:nl]
        pos = nl + 1
        if header.endswith(b" missing"):
            out[p] = ""
            continue
        parts = header.split()
        if len(parts) < 3:
            out[p] = ""
            continue
        size = int(parts[2])
        blob = raw[pos : pos + size]
        pos += size + 1  # trailing LF
        if pos > raw_len + 1:
            out[p] = ""
            continue
        out[p] = blob.decode("utf-8", errors="replace") if parts[1] == b"blob" else ""
    return out


def decode_swift_string(literal: str) -> str:
    if literal.startswith('"""') and literal.endswith('"""') and len(literal) >= 6:
        return decode_swift_multiline(literal)
    if not (literal.startswith('"') and literal.endswith('"')):
        raise ValueError("unsupported Swift string literal")
    return decode_swift_escapes(literal[1:-1])


def decode_swift_multiline(literal: str) -> str:
    """Decodes a Swift multi-line literal the way the compiler does.

    Long help text is written as a `\"\"\"` literal, so the English source of a
    CLI help key only reaches the catalog if this helper reads the same text the
    binary prints: content starts after the opening line, ends before the
    closing delimiter's line, and every line loses the closing delimiter's
    indentation.
    """
    lines = literal[3:-3].split("\n")
    if len(lines) < 2 or lines[0].strip() or lines[-1].strip():
        raise ValueError("unsupported Swift string literal")
    indent = lines[-1]
    body: list[str] = []
    for line in lines[1:-1]:
        if line.startswith(indent):
            body.append(line[len(indent):])
        elif not line.strip():
            body.append("")
        else:
            raise ValueError("unsupported Swift multi-line indentation in defaultValue")
    return decode_swift_escapes("\n".join(body))


def decode_swift_escapes(value: str) -> str:
    if "\\" not in value:
        return value
    if "\\(" in value:
        raise ValueError("interpolated defaultValue requires manual catalog review")
    result: list[str] = []
    index = 0
    length = len(value)
    escapes = _SWIFT_ESCAPES
    find_bs = value.find
    while index < length:
        bs = find_bs("\\", index)
        if bs < 0:
            result.append(value[index:])
            break
        if bs > index:
            result.append(value[index:bs])
        index = bs + 1
        if index < length and value[index] == "u" and index + 1 < length and value[index + 1] == "{":
            end = value.find("}", index + 2)
            if end < 0:
                raise ValueError("unsupported Swift Unicode escape in defaultValue")
            digits = value[index + 2:end]
            if not _UNICODE_HEX_RE.fullmatch(digits):
                raise ValueError("unsupported Swift Unicode escape in defaultValue")
            scalar = int(digits, 16)
            if scalar > 0x10FFFF or 0xD800 <= scalar <= 0xDFFF:
                raise ValueError("invalid Swift Unicode scalar in defaultValue")
            result.append(chr(scalar))
            index = end + 1
            continue
        if index >= length or value[index] not in escapes:
            raise ValueError("unsupported Swift escape in defaultValue")
        result.append(escapes[value[index]])
        index += 1
    return "".join(result)


def swift_call_suffix(text: str, start: int) -> str:
    """Read through the closing call parenthesis, respecting nested calls and strings.

    Multi-line literals are skipped whole: help text holds parentheses and
    quotes of its own, and counting those as code would end the call early.
    """
    depth = 1
    index = start
    length = len(text)
    search_tok = _SWIFT_SUFFIX_TOK_RE.search
    while index < length:
        m = search_tok(text, index)
        if m is None:
            return ""
        tok = m.group(0)
        if tok == "(":
            depth += 1
            index = m.end()
        elif tok == ")":
            depth -= 1
            if depth == 0:
                return text[start:m.start()]
            index = m.end()
        elif tok == '"""':
            closing = text.find('"""', m.end())
            if closing < 0:
                return ""
            index = closing + 3
        else:
            index = m.end()
    return ""


def parse_swift_messages(path: str, text: str, *,
                         conflicts: set[str] | None = None) -> tuple[dict[str, SwiftMessage], list[str]]:
    """Map each key to its one message; keys whose call sites disagree are dropped.

    Pass ``conflicts`` to learn which keys were dropped: they are only named in
    ``attention`` otherwise, and a caller merging several files must not let one
    file's single default stand in for another file's disagreement.
    """
    if "localized:" not in text and "LocalizedStringResource" not in text:
        return {}, []
    messages: dict[str, SwiftMessage] = {}
    attention: list[str] = []
    if conflicts is None:
        conflicts = set()
    handled = 0
    for match in SWIFT_CALL.finditer(text):
        suffix = swift_call_suffix(text, match.end())
        default = SWIFT_DEFAULT.search(suffix)
        if default is None:
            continue
        handled += 1
        try:
            key = decode_swift_string(match.group("key"))
            source = decode_swift_string(default.group("value"))
            comment_match = SWIFT_COMMENT.search(suffix)
            comment = decode_swift_string(comment_match.group("comment")) if comment_match else None
        except ValueError as error:
            attention.append(f"{path}: {error}")
            continue
        if key in conflicts:
            continue
        previous = messages.get(key)
        candidate = SwiftMessage(path=path, key=key, source=source, comment=comment)
        if previous and previous.source != candidate.source:
            # Never pick one of the defaults: the key stays unprepared until the call sites agree.
            attention.append(f"{path}: localization key {key!r} has multiple default values")
            conflicts.add(key)
            del messages[key]
            continue
        messages[key] = candidate
    markers = text.count("String(localized:") + text.count("LocalizedStringResource(")
    if markers > handled:
        attention.append(
            f"{path}: {markers - handled} localized call(s) use a form this helper cannot safely prepare; review them manually"
        )
    return messages, attention


def swift_paths_using_keys(root: Path, keys: Iterable[str]) -> list[str]:
    """List tracked and untracked Swift files that mention any key, in one repository search."""
    patterns = [argument for key in sorted(set(keys)) for argument in ("-e", json.dumps(key, ensure_ascii=False))]
    if not patterns:
        return []
    return run_git(root, "grep", "-l", "--untracked", "-F", *patterns, "--", "*.swift", check=False).splitlines()


def changed_swift_messages(root: Path, base: str, paths: Iterable[str]) -> tuple[list[SwiftMessage], list[str]]:
    changed: list[SwiftMessage] = []
    attention: list[str] = []
    parsed: dict[str, dict[str, SwiftMessage]] = {}
    swift_paths = [p for p in paths if p.endswith(".swift") and (root / p).is_file()]
    base_texts = _batch_base_texts(root, base, swift_paths)
    for path in swift_paths:
        current, current_attention = parse_swift_messages(path, (root / path).read_text(encoding="utf-8"))
        previous, _ = parse_swift_messages(path, base_texts.get(path, ""))
        attention.extend(current_attention)
        parsed[path] = current
        for key, message in sorted(current.items()):
            if key not in previous or previous[key].source != message.source:
                changed.append(message)
    # A changed default must agree with every other call site of the key, including
    # unchanged calls and untouched files, or the catalog would silently pick one.
    keys = {message.key for message in changed}
    for path in swift_paths_using_keys(root, keys):
        if path not in parsed and (root / path).is_file():
            parsed[path], _ = parse_swift_messages(path, (root / path).read_text(encoding="utf-8"))
    sources: dict[str, dict[str, set[str]]] = {}
    for path, current in parsed.items():
        for key in keys & current.keys():
            sources.setdefault(key, {}).setdefault(current[key].source, set()).add(path)
    conflicts = {key for key, by_source in sources.items() if len(by_source) > 1}
    for key in sorted(conflicts):
        locations = sorted(set().union(*sources[key].values()))
        attention.append(f"{', '.join(locations)}: localization key {key!r} has multiple default values")
    return [message for message in changed if message.key not in conflicts], attention


def discover_web_locales(root: Path) -> tuple[str, ...]:
    routing = (root / "web/i18n/routing.ts").read_text(encoding="utf-8")
    match = WEB_LOCALES.search(routing)
    if not match:
        raise ValueError("cannot parse web/i18n/routing.ts locale list")
    locales = tuple(left or right for left, right in QUOTED.findall(match.group("body")))
    if not locales or len(locales) != len(set(locales)):
        raise ValueError("web/i18n/routing.ts contains no locales or duplicate locales")
    return locales


def macos_locales() -> tuple[str, ...]:
    return tuple(CATALOG.LOCALES)


def packet_catalogs(root: Path) -> list[Path]:
    """Catalogs the packet may write: the macOS ones the validator checks, plus the web pages'
    (webviews/src), which carry their own locale lists."""
    paths = set(CATALOG.discover(root))
    if (root / "webviews/src").is_dir():
        paths.update((root / "webviews/src").rglob("*.xcstrings"))
    return sorted(paths)


def catalog_index(root: Path) -> tuple[list[Path], dict[str, list[tuple[Path, object]]], dict[Path, str]]:
    """Parse every catalog once; entry offsets refer to the returned texts."""
    paths = CATALOG.discover(root)
    index: dict[str, list[tuple[Path, object]]] = {}
    texts: dict[Path, str] = {}
    for path in paths:
        texts[path] = path.read_text(encoding="utf-8")
        for entry in CATALOG.catalog_entries(texts[path]):
            index.setdefault(entry.key, []).append((path, entry))
    return paths, index, texts


def choose_catalog(root: Path, message: SwiftMessage, paths: list[Path], index: dict[str, list[tuple[Path, object]]], override: Path | None) -> Path:
    existing = index.get(message.key, [])
    if len(existing) == 1:
        return existing[0][0]
    if len(existing) > 1:
        exact = [path for path, entry in existing if CATALOG.canonical_text(CATALOG.source(entry.value)) == CATALOG.canonical_text(message.source)]
        if len(exact) == 1:
            return exact[0]
        raise ValueError(f"{message.path}: localization key {message.key!r} exists in multiple catalogs")
    if override:
        selected = override if override.is_absolute() else root / override
        if selected not in paths:
            raise ValueError(f"--catalog {override} is not a discovered macOS string catalog")
        return selected
    parts = Path(message.path).parts
    if len(parts) >= 3 and parts[:2] == ("Packages", "macOS"):
        package_root = root / Path(*parts[:3])
        candidates = [path for path in paths if package_root in path.parents]
        if len(candidates) == 1:
            return candidates[0]
        if len(candidates) > 1:
            raise ValueError(f"{message.path}: package has multiple string catalogs; pass --catalog")
    raise ValueError(f"{message.path}: cannot infer catalog for new key {message.key!r}; pass --catalog")


def string_unit(value: str, state: str = "translated") -> dict:
    return {"stringUnit": {"state": state, "value": value}}


def new_entry_text(key: str, source: str, comment: str | None) -> str:
    record: dict = {"extractionState": "manual", "localizations": {"en": string_unit(source)}}
    if comment:
        record = {"comment": comment, **record}
    return f"\n    {json.dumps(key, ensure_ascii=False)}: " + CATALOG.render(record, 4)


def insertion_change(text: str, last_end: int | None, additions: list[str]) -> tuple[int, int, str]:
    """Append rendered entries after the last existing entry (or into an empty strings object)."""
    if last_end is None:
        root_members = CATALOG.members(text, len(text) - len(text.lstrip()))
        insertion = next(item for item in root_members if item.key == "strings").start + 1
        return insertion, insertion, ",".join(additions)
    return last_end, last_end, "".join("," + addition for addition in additions)


def insert_catalog_entry(path: Path, key: str, source: str, comment: str | None) -> None:
    text = path.read_text(encoding="utf-8")
    entries = CATALOG.catalog_entries(text)
    if any(entry.key == key for entry in entries):
        return
    last_end = max(entry.end for entry in entries) if entries else None
    updated = CATALOG.apply_changes(text, [insertion_change(text, last_end, [new_entry_text(key, source, comment)])])
    CATALOG.catalog_entries(updated)
    CATALOG.atomic_write(path, updated)


def mark_needs_review(localization: dict) -> dict:
    value = json.loads(json.dumps(localization, ensure_ascii=False))
    touched = False

    def visit(node: object) -> None:
        nonlocal touched
        if not isinstance(node, dict):
            return
        unit = node.get("stringUnit")
        if isinstance(unit, dict):
            unit["state"] = "needs_review"
            touched = True
        for child in node.values():
            if isinstance(child, dict):
                visit(child)

    visit(value)
    return value if touched else localization


def simple_source_change(path: Path, text: str, matches: list, key: str, new_source: str) -> tuple[tuple[int, int, str] | None, str | None]:
    """Return the English edit for an already parsed entry, or the reason it needs a human."""
    if len(matches) != 1:
        return None, f"{path}: key {key!r} is duplicated; update it manually"
    entry = matches[0]
    current_source = CATALOG.source(entry.value)
    if CATALOG.canonical_text(current_source) == CATALOG.canonical_text(new_source):
        return None, None
    english = entry.value.get("localizations", {}).get("en", {})
    if "variations" in english or "substitutions" in english:
        return None, f"{path}: key {key!r} has plural/variant English; update its source manually to preserve plural semantics"
    # The base-aware catalog diff pass stales only untouched translations.
    return CATALOG.replace_locale(text, entry, "en", string_unit(new_source)), None


def prepare_macos(root: Path, messages: list[SwiftMessage], override: Path | None, counts: dict) -> PreparationResult:
    paths, index, texts = catalog_index(root)
    attention: list[str] = []
    changed_keys: list[tuple[Path, str]] = []
    prepared = stale = 0
    seen: set[tuple[Path, str]] = set()
    # Edits are collected per catalog so each catalog is parsed and written once, not once per key.
    changes: dict[Path, list[tuple[int, int, str]]] = {}
    additions: dict[Path, list[str]] = {}
    pending: dict[str, Path] = {}
    sources: dict[str, set[str]] = {}
    for message in messages:
        sources.setdefault(message.key, set()).add(message.source)
    conflicts = {key for key, values in sources.items() if len(values) > 1}
    for key in sorted(conflicts):
        locations = sorted({message.path for message in messages if message.key == key})
        attention.append(f"{', '.join(locations)}: localization key {key!r} has multiple default values")
    for message in messages:
        if message.key in conflicts:
            continue
        try:
            path = pending.get(message.key) or choose_catalog(root, message, paths, index, override)
        except ValueError as error:
            attention.append(str(error))
            continue
        identity = (path, message.key)
        if identity in seen:
            continue
        seen.add(identity)
        existing = index.get(message.key, [])
        if not existing:
            if message.key in counts or INTEGER_FORMAT.search(message.source):
                attention.append(
                    f"{message.path}: new count-like key {message.key!r} needs an explicit plural catalog entry and localization-plurals metadata"
                )
                continue
            additions.setdefault(path, []).append(new_entry_text(message.key, message.source, message.comment))
            pending[message.key] = path
            prepared += 1
        else:
            matches = [entry for entry_path, entry in existing if entry_path == path]
            change, problem = simple_source_change(path, texts[path], matches, message.key, message.source)
            if problem:
                attention.append(problem)
                continue
            if change:
                changes.setdefault(path, []).append(change)
            # Stale counts are reported by changed_catalog_keys after comparison to base.
        changed_keys.append(identity)
    max_end_by_path: dict[Path, int] = {}
    if additions:
        for entries in index.values():
            for entry_path, entry in entries:
                if entry_path in additions:
                    prev = max_end_by_path.get(entry_path)
                    if prev is None or entry.end > prev:
                        max_end_by_path[entry_path] = entry.end
    for path in sorted(changes.keys() | additions.keys()):
        edits = changes.get(path, [])
        if path in additions:
            edits.append(insertion_change(texts[path], max_end_by_path.get(path), additions[path]))
        updated = CATALOG.apply_changes(texts[path], edits)
        CATALOG.catalog_entries(updated)
        CATALOG.atomic_write(path, updated)
    return PreparationResult(changed_keys=changed_keys, prepared=prepared, stale=stale, attention=attention)


def confirms(row: dict | None, localization: dict) -> bool:
    """True when a completed packet row supplied exactly this localization."""
    if row is None:
        return False
    if "localization" in row:
        return row["localization"] == localization
    unit = localization.get("stringUnit")
    return isinstance(unit, dict) and unit.get("value") == row.get("value")


def changed_catalog_keys(root: Path, base: str, paths: Iterable[str],
                         confirmed: dict[tuple[str, str, str, str], dict] | None = None) -> PreparationResult:
    """Find English catalog source changes and stale only untouched, unconfirmed translations."""
    confirmed = confirmed or {}
    changed_keys: list[tuple[Path, str]] = []
    attention: list[str] = []
    stale = 0
    xcstrings_paths = [
        relative for relative in sorted(set(paths))
        if relative.endswith(".xcstrings") and (root / relative).is_file()
    ]
    base_texts = _batch_base_texts(root, base, xcstrings_paths)
    for relative in xcstrings_paths:
        path = root / relative
        try:
            previous_text = base_texts.get(relative, "")
            previous_entries = CATALOG.catalog_entries(previous_text) if previous_text else []
            current_text = path.read_text(encoding="utf-8")
            current_entries = CATALOG.catalog_entries(current_text)
        except (ValueError, json.JSONDecodeError) as error:
            attention.append(f"{relative}: cannot inspect catalog diff: {error}")
            continue
        previous_by_key: dict[str, list[object]] = {}
        current_counts: dict[str, int] = {}
        for entry in previous_entries:
            previous_by_key.setdefault(entry.key, []).append(entry)
        for entry in current_entries:
            current_counts[entry.key] = current_counts.get(entry.key, 0) + 1
        current_by_key = {entry.key: entry for entry in current_entries if current_counts[entry.key] == 1}
        changes: list[tuple[int, int, str]] = []
        for key in sorted(current_counts):
            if current_counts[key] != 1:
                attention.append(f"{relative}: key {key!r} is duplicated; review it manually")
                continue
            old_matches = previous_by_key.get(key, [])
            if len(old_matches) > 1:
                attention.append(f"{relative}: base key {key!r} is duplicated; review it manually")
                continue
            entry = current_by_key[key]
            try:
                current_source = CATALOG.source(entry.value)
                old_source = CATALOG.source(old_matches[0].value) if old_matches else None
            except ValueError as error:
                attention.append(f"{relative}: key {key!r}: {error}")
                continue
            canonical_current = CATALOG.canonical_text(current_source)
            if old_source is not None and CATALOG.canonical_text(old_source) == canonical_current:
                continue
            changed_keys.append((path, key))
            if not old_matches:
                continue
            old = old_matches[0]
            current_localizations = entry.value.get("localizations", {})
            old_localizations = old.value.get("localizations", {})
            change_count = len(changes)
            for locale, localization in current_localizations.items():
                if locale == "en" or old_localizations.get(locale) != localization:
                    continue
                # A translation completed through the packet for this English source was reviewed,
                # even when it matches the base text; marking it again would never let the run finish.
                if confirms(confirmed.get((relative, key, canonical_current, locale)), localization):
                    continue
                reviewed = mark_needs_review(localization)
                if reviewed != localization:
                    changes.append(CATALOG.replace_locale(current_text, entry, locale, reviewed))
            if len(changes) > change_count:
                stale += 1
        if changes:
            updated = CATALOG.apply_changes(current_text, changes)
            CATALOG.catalog_entries(updated)
            CATALOG.atomic_write(path, updated)
    return PreparationResult(changed_keys=changed_keys, prepared=0, stale=stale, attention=attention)


def load_work(path: Path) -> dict:
    if not path.exists():
        return {}
    data = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(data, dict) or data.get("version") != 1:
        raise ValueError(f"{path}: unsupported localization work packet")
    return data


def translation_index(work: dict) -> dict[tuple[str, str, str, str], dict]:
    result = {}
    for row in work.get("entries", []):
        if not isinstance(row, dict):
            continue
        identity = (row.get("catalog"), row.get("key"), row.get("source"), row.get("locale"))
        if all(isinstance(part, str) for part in identity):
            result[identity] = row
    return result


def confirmed_translations(work: dict) -> dict[tuple[str, str, str, str], dict]:
    """Completed packet rows, remembered across runs, keyed by catalog, key, English source, and locale."""
    result = {}
    for row in [*work.get("confirmed", []), *work.get("entries", [])]:
        if not isinstance(row, dict):
            continue
        identity = tuple(row.get(name) for name in ("catalog", "key", "source", "locale"))
        if not all(isinstance(part, str) for part in identity):
            continue
        if isinstance(row.get("localization"), dict) or (isinstance(row.get("value"), str) and row["value"].strip()):
            catalog, key, source, locale = identity
            result[(catalog, key, CATALOG.canonical_text(source), locale)] = {
                name: row[name] for name in ("catalog", "key", "source", "locale", "value", "localization") if name in row
            }
    return result


def apply_completed(root: Path, work: dict, omissions: dict) -> int:
    grouped: dict[tuple[str, str], list[dict]] = {}
    root = root.resolve()
    allowed = {str(path.relative_to(root)) for path in packet_catalogs(root)
               if path.resolve().is_relative_to(root) and path.resolve() == path}
    catalog_locales: dict[str, tuple[str, ...]] = {}
    identities: set[tuple[str, str, str, str]] = set()
    catalog_rows: dict[str, set[tuple[str, str]]] = {}
    orig_texts: dict[str, str] = {}
    for row in work.get("entries", []):
        if not isinstance(row, dict) or ("value" not in row and "localization" not in row):
            continue
        identity = tuple(row.get(key) for key in ("catalog", "key", "source", "locale"))
        if not all(isinstance(part, str) and part for part in identity):
            raise ValueError("completed packet row requires catalog, key, source, and locale strings")
        catalog_path, key, source, locale = identity
        if catalog_path not in allowed:
            raise ValueError(f"{catalog_path}: unknown catalog")
        if catalog_path not in catalog_locales:
            raw_text = (root / catalog_path).read_text(encoding="utf-8")
            orig_texts[catalog_path] = raw_text
            entries = CATALOG.catalog_entries(raw_text)
            catalog_locales[catalog_path] = CATALOG.catalog_locales(entries)
            catalog_rows[catalog_path] = {
                (entry.key, CATALOG.canonical_text(CATALOG.source(entry.value)))
                for entry in entries
            }
        if locale not in catalog_locales[catalog_path]:
            raise ValueError(f"{catalog_path}: unknown catalog or locale {locale!r}")
        if identity in identities:
            raise ValueError(f"{key}: duplicate packet identity")
        identities.add(identity)
        if (key, CATALOG.canonical_text(source)) not in catalog_rows[catalog_path]:
            raise ValueError(f"{key}: unknown key or stale English source")
        if "value" in row and (not isinstance(row["value"], str) or not row["value"].strip()):
            continue
        if "localization" in row and not isinstance(row["localization"], dict):
            raise ValueError(f"{row.get('key')}: localization must be an object")
        grouped.setdefault((row["catalog"], row["locale"]), []).append({
            key: row[key] for key in ("key", "source", "value", "localization") if key in row
        })
    updated = 0
    staged: dict[Path, str] = {}
    orig_by_path: dict[Path, str] = {}
    # Validate and compose every locale before modifying any catalog on disk.
    for (catalog_path, locale), rows in sorted(grouped.items()):
        path = root / catalog_path
        text = staged.get(path)
        if text is None:
            text = orig_texts[catalog_path]
            orig_by_path[path] = text
        staged[path], changes = CATALOG.merge_text(text, locale, rows, omissions)
        updated += changes
    for path, text in staged.items():
        if orig_by_path[path] != text:
            CATALOG.atomic_write(path, text)
    return updated


def extract_changed(root: Path, changed_keys: list[tuple[Path, str]], omissions: dict, counts: dict, prior: dict) -> list[dict]:
    preserved = translation_index(prior)
    rows: list[dict] = []
    parsed: dict[Path, dict[str, list]] = {}
    locales: dict[Path, tuple[str, ...]] = {}
    for path, key in sorted(changed_keys, key=lambda item: (str(item[0]), item[1])):
        if path not in parsed:
            parsed[path] = {}
            entries = CATALOG.catalog_entries(path.read_text(encoding="utf-8"))
            for entry in entries:
                parsed[path].setdefault(entry.key, []).append(entry)
            # Every locale the catalog carries, not only the macOS ones.
            locales[path] = CATALOG.catalog_locales(entries)
        for entry in parsed[path].get(key, []):
            english = CATALOG.source(entry.value)
            for locale in locales[path]:
                errors = CATALOG.check_entry(entry, locale, omissions, counts)
                if not errors:
                    continue
                row = {
                    "catalog": str(path.relative_to(root)),
                    "key": key,
                    "source": english,
                    "comment": entry.value.get("comment"),
                    "placeholders": CATALOG.placeholders(english),
                    "locale": locale,
                    "issues": errors,
                }
                current = entry.value.get("localizations", {}).get(locale)
                if current is not None:
                    row["currentLocalization"] = current
                old = preserved.get((row["catalog"], key, english, locale), {})
                if "value" in old:
                    row["value"] = old["value"]
                if "localization" in old:
                    row["localization"] = old["localization"]
                rows.append(row)
    return rows


def flatten_messages(value: object, prefix: str = "") -> dict[str, object]:
    """Flatten nested message objects; strings and list-valued messages are leaves."""
    result: dict[str, object] = {}
    if isinstance(value, dict):
        for key, child in value.items():
            child_prefix = f"{prefix}.{key}" if prefix else str(key)
            result.update(flatten_messages(child, child_prefix))
    elif prefix:
        result[prefix] = value
    return result


def json_at(root: Path, path: str) -> dict:
    value = json.loads((root / path).read_text(encoding="utf-8"))
    if not isinstance(value, dict):
        raise ValueError(f"{path}: expected a JSON object")
    return value


def base_json(root: Path, base: str, path: str) -> dict:
    text = base_text(root, base, path)
    if not text:
        return {}
    value = json.loads(text)
    return value if isinstance(value, dict) else {}


_DEFAULT_BASE_JSON = base_json


def web_work(root: Path, base: str, paths: Iterable[str], locales: tuple[str, ...]) -> tuple[list[dict], list[str], int]:
    english_path = "web/messages/en.json"
    relevant = any(path == "web/i18n/routing.ts" or
                   (path.startswith("web/messages/") and path.endswith(".json")) for path in paths)
    if not relevant:
        missing = [locale for locale in locales if not (root / f"web/messages/{locale}.json").is_file()]
        return [], [f"web/messages/{locale}.json: missing catalog declared by web/i18n/routing.ts" for locale in missing], 0
    existing_locale_paths = [
        f"web/messages/{locale}.json"
        for locale in locales
        if locale != "en" and (root / f"web/messages/{locale}.json").is_file()
    ]
    batched_base: dict[str, str] | None = None
    if base_json is _DEFAULT_BASE_JSON and base_text is _DEFAULT_BASE_TEXT:
        batched_base = _batch_base_texts(root, base, [english_path, *existing_locale_paths])

    def _base_json_for(rel: str) -> dict:
        if batched_base is not None:
            txt = batched_base.get(rel, "")
            if not txt:
                return {}
            val = json.loads(txt)
            return val if isinstance(val, dict) else {}
        return base_json(root, base, rel)

    current_en = flatten_messages(json_at(root, english_path))
    previous_en = flatten_messages(_base_json_for(english_path))
    changed = {key: value for key, value in current_en.items() if previous_en.get(key) != value}
    removed = previous_en.keys() - current_en.keys()
    rows: list[dict] = []
    attention: list[str] = []
    for locale in locales:
        message_path = root / f"web/messages/{locale}.json"
        if not message_path.is_file():
            attention.append(f"{message_path.relative_to(root)}: missing catalog declared by web/i18n/routing.ts")
            continue
        if locale == "en":
            continue
        localized = flatten_messages(json.loads(message_path.read_text(encoding="utf-8")))
        previous_localized = flatten_messages(_base_json_for(f"web/messages/{locale}.json"))
        for key in sorted(localized.keys() - current_en.keys()):
            attention.append(f"web/messages/{locale}.json: extra message key {key!r}; remove it to match English")
        required = changed.keys() | (current_en.keys() - localized.keys())
        for key in sorted(required):
            source = current_en[key]
            value = localized.get(key)
            issues: list[str] = []
            if value is None:
                issues.append("missing message key")
            elif value in ("", []) or (isinstance(value, str) and not value.strip()):
                issues.append("empty translation")
            elif key in previous_en and previous_en[key] != source:
                previous_source = previous_en[key]
                previous_value = previous_localized.get(key)
                if previous_value == value:
                    issues.append("translation was unchanged after the English source changed; review it")
                elif isinstance(source, list):
                    if not isinstance(value, list) or len(value) != len(source):
                        issues.append("translation array does not match the English array length; review it")
                    elif isinstance(previous_source, list) and isinstance(previous_value, list):
                        stale = [index for index, item in enumerate(source)
                                 if index < len(previous_source) and item != previous_source[index]
                                 and index < len(previous_value) and value[index] == previous_value[index]]
                        if stale:
                            issues.append(f"translation array elements {stale} were unchanged after the English source changed; review them")
            if issues:
                row = {"catalog": f"web/messages/{locale}.json", "key": key, "source": source, "locale": locale, "issues": issues}
                if value is not None:
                    row["currentValue"] = value
                rows.append(row)
    return rows, attention, len(changed) + len(removed)


def default_work_path(root: Path) -> Path:
    relative = run_git(root, "rev-parse", "--git-path", "cmux-localization/work.json").strip()
    path = Path(relative)
    return path if path.is_absolute() else root / path


def write_work(path: Path, base: str, entries: list[dict], web_entries: list[dict], attention: list[str],
               web_locales: tuple[str, ...], confirmed: list[dict]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    payload = {
        "version": 1,
        "base": base,
        "macOSLocales": list(macos_locales()),
        "webLocales": list(web_locales),
        "entries": entries,
        "confirmed": confirmed,
        "webEntries": web_entries,
        "attention": sorted(dict.fromkeys(attention)),
    }
    path.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def run_validator(root: Path) -> tuple[int, str, str]:
    result = subprocess.run(
        [sys.executable, str(root / "scripts/localization_catalog.py"), "check", "--root", str(root)],
        cwd=root,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )
    return result.returncode, result.stdout.strip(), result.stderr.strip()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", help="git ref to compare against; defaults to upstream/main, origin/main, or main")
    parser.add_argument("--catalog", type=Path, help="catalog to use for otherwise ambiguous new Swift keys")
    parser.add_argument("--work-file", type=Path, help="machine-readable translation packet (default: git metadata directory)")
    args = parser.parse_args(argv)

    root = resolve_root()
    base = resolve_base(root, args.base)
    paths = changed_files(root, base)
    work_path = args.work_file or default_work_path(root)
    if not work_path.is_absolute():
        work_path = root / work_path
    prior = load_work(work_path)
    omissions = CATALOG.load_metadata("localization-allowed-omissions.json")
    counts = CATALOG.load_metadata("localization-plurals.json")

    imported = apply_completed(root, prior, omissions)
    confirmed = confirmed_translations(prior)
    messages, attention = changed_swift_messages(root, base, paths)
    prepared = prepare_macos(root, messages, args.catalog, counts)
    attention.extend(prepared.attention)
    catalog_paths = set(paths)
    catalog_paths.update(str(path.relative_to(root)) for path, _ in prepared.changed_keys)
    catalog_changes = changed_catalog_keys(root, base, catalog_paths, confirmed)
    attention.extend(catalog_changes.attention)
    changed_keys = sorted(set(prepared.changed_keys + catalog_changes.changed_keys), key=lambda item: (str(item[0]), item[1]))
    entries = extract_changed(root, changed_keys, omissions, counts, prior)

    web_locales = discover_web_locales(root)
    web_entries, web_attention, web_changed = web_work(root, base, paths, web_locales)
    attention.extend(web_attention)
    # Confirmations stay relevant only while their key still differs from the base.
    still_changed = {(str(path.relative_to(root)), key) for path, key in changed_keys}
    kept = [row for identity, row in sorted(confirmed.items()) if identity[:2] in still_changed]
    write_work(work_path, base, entries, web_entries, attention, web_locales, kept)

    validator_code, validator_out, validator_err = run_validator(root)
    outstanding = len(entries) + len(web_entries) + len(set(attention))
    print(f"Localization diff base: {base}")
    print(f"macOS locales: {', '.join(macos_locales())}")
    print(f"web locales: {', '.join(web_locales)}")
    print(f"Prepared {prepared.prepared} new macOS key(s); marked {prepared.stale + catalog_changes.stale} changed key(s) for translation review; imported {imported} completed locale entry/entries.")
    print(f"Changed web English message keys: {web_changed}")
    print(f"Translation work packet: {work_path}")
    if validator_out:
        print(validator_out)
    if outstanding or validator_code:
        if entries:
            print(f"Outstanding macOS translation rows: {len(entries)}", file=sys.stderr)
        if web_entries:
            print(f"Outstanding web translation rows: {len(web_entries)}", file=sys.stderr)
        for item in sorted(dict.fromkeys(attention)):
            print(f"Human attention: {item}", file=sys.stderr)
        if validator_code:
            print("Strict catalog validator failed.", file=sys.stderr)
        if validator_err:
            print(validator_err, file=sys.stderr)
        print("Fill value/localization fields in the work packet (and any listed web catalogs), then run ./scripts/localize-changes again.", file=sys.stderr)
        return 1
    print("Localization ready: changed work is complete and the strict catalog validator passed.")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, ValueError, KeyError, TypeError, json.JSONDecodeError) as error:
        print(f"error: {error}", file=sys.stderr)
        raise SystemExit(2)
