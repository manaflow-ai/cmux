#!/usr/bin/env python3
"""Git merge driver for Xcode string catalogs (.xcstrings).

A string catalog is one large JSON object keyed by string id. Two branches that
each add a different key collide positionally even though the keys are disjoint,
because both insertions land in the same region of the file. On the former
app string catalog (~6,700 entries) that produced 42 conflict hunks in a single
pull request, none of them a semantic disagreement.

This driver merges per key instead of per line. It is deliberately conservative:
when the same key is changed on both sides it exits non-zero after materializing
a visible diff3 conflict in %A, so a real disagreement is never resolved
silently or mistaken for an ours-only file.

Formatting is preserved by construction. The driver never re-serializes the
document; it locates the byte span of each key's `"key": value` pair and
assembles the result from those spans verbatim, taking each key's text from
whichever side supplies it. Catalogs in this repository are written in at least
three different styles (nested two-space, compacted leaf objects, and Xcode's
`"key" : value` spacing), and a branch often carries a different style from
main, so re-rendering would rewrite formatting the driver does not own.

Usage (git passes these): merge-xcstrings.py %O %A %B %P %L
"""
from __future__ import annotations

from functools import cached_property
import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path

DECODER = json.JSONDecoder()
_SCAN_ONCE = DECODER.scan_once
WHITESPACE = " \t\r\n"
_WS_MATCH = re.compile(r"[ \t\r\n]*").match
_MEMBER_KEY_MATCH = re.compile(r'[ \t\r\n]*(?:,[ \t\r\n]*)?("([^"\\]*)")[ \t\r\n]*:[ \t\r\n]*').match


def _skip_whitespace(text: str, index: int) -> int:
    return _WS_MATCH(text, index).end()


def _scan_object_with_values(
    text: str,
    open_index: int,
    *,
    descend_key: str | None = None,
) -> tuple[list[tuple[str, int, int, int]], int, dict[str, object], tuple[int, list[tuple[str, int, int, int]], int, dict[str, object]] | None]:
    """Single-pass C-speed JSON object scanner using `_json.scan_once`.

    Returns `(members, close_index, parsed_dict, descended)`.
    When `descend_key` is given and its value starts with `{`, scans that child
    object once instead of parsing it twice (once as a top-level value and again
    as a child `Layout`).
    """
    text_len = len(text)
    if open_index >= text_len or text[open_index] != "{":
        raise ValueError(f"expected an object at offset {open_index}")
    index: int = open_index + 1
    members: list[tuple[str, int, int, int]] = []
    parsed: dict[str, object] = {}
    descended = None
    ws_match = _WS_MATCH
    member_key_match = _MEMBER_KEY_MATCH
    scan_once = _SCAN_ONCE
    append_member = members.append
    while True:
        km = member_key_match(text, index)
        if km is not None:
            key_start = km.start(1)
            key = km.group(2)
            value_start = index = km.end()
        else:
            index = ws_match(text, index).end()
            if index >= text_len:
                raise ValueError("unterminated object")
            char = text[index]
            if char == "}":
                return members, index, parsed, descended
            if char == ",":
                index += 1
                continue
            if char != '"':
                raise ValueError(f"expected a key at offset {index}, found {char!r}")
            key_start = index
            try:
                key, index = scan_once(text, index)
            except StopIteration as exc:
                raise json.JSONDecodeError("Expecting property name", text, index) from exc
            index = ws_match(text, index).end()
            if index >= text_len or text[index] != ":":
                raise ValueError(f"expected ':' after key {key!r}")
            value_start = index = ws_match(text, index + 1).end()
        if descend_key is not None and key == descend_key and index < text_len and text[index] == "{":
            sub_members, sub_close, sub_parsed, _ = _scan_object_with_values(text, index)
            index = sub_close + 1
            parsed[key] = sub_parsed
            descended = (value_start, sub_members, sub_close, sub_parsed)
        else:
            try:
                value, index = scan_once(text, index)
            except StopIteration as exc:
                raise json.JSONDecodeError("Expecting value", text, index) from exc
            parsed[key] = value
        append_member((key, key_start, value_start, index))


def scan_object(text: str, open_index: int) -> tuple[list[tuple[str, int, int, int]], int]:
    """Index one JSON object's members without re-serializing it.

    `open_index` is the offset of its `{`. Returns the member list, each entry
    `(key, key_start, value_start, value_end)`, and the offset of the closing
    `}`. Works regardless of the whitespace style the file was written in.
    """
    members, close_index, _, _ = _scan_object_with_values(text, open_index)
    return members, close_index


class Layout:
    """One object's members plus the whitespace used to lay them out."""

    def __init__(
        self,
        text: str,
        open_index: int,
        *,
        _precomputed: tuple[list[tuple[str, int, int, int]], int] | None = None,
    ) -> None:
        if _precomputed is not None:
            members, close_index = _precomputed
        else:
            members, close_index = scan_object(text, open_index)
        self.text = text
        self.open_index = open_index
        self.close_index = close_index
        self.members = members
        self.blocks = {key: text[key_start:value_end] for key, key_start, _, value_end in members}
        if members:
            self.lead = text[open_index + 1 : members[0][1]]
            self.tail = text[members[-1][3] : close_index]
            if len(members) >= 2:
                self.separator = text[members[0][3] : members[1][1]]
            else:
                self.separator = "," + self.lead
        else:
            self.lead = self.tail = text[open_index + 1 : close_index]
            self.separator = ","

    @cached_property
    def spans(self) -> dict[str, tuple[int, int, int]]:
        return {key: (key_start, value_start, value_end) for key, key_start, value_start, value_end in self.members}

    @cached_property
    def values(self) -> dict[str, str]:
        text = self.text
        return {key: text[value_start:value_end] for key, _, value_start, value_end in self.members}

    def assemble(self, ordered: list[tuple[str, str]]) -> str:
        """Rebuild this object from `(key, block_text)` pairs, keeping our layout."""
        if not ordered:
            return "{" + self.tail.strip(WHITESPACE) + "}"
        body = self.separator.join(block for _, block in ordered)
        return "{" + self.lead + body + self.tail + "}"


def _canonical(value: object) -> str:
    """Type-strict identity for JSON values: `True` and `1` are different edits."""
    return json.dumps(value, sort_keys=True, ensure_ascii=False)


def _shared_order(mapping: dict, shared: set[str]) -> list[str]:
    return [key for key in mapping if key in shared]


def ordering_side(base: dict, ours: dict, theirs: dict) -> str:
    """Whose key order the merged keys follow: the side that reordered them.

    Ours by default, so a pull request keeps its own order. But a merge must not
    undo a reorder either: when the keys all three files share sit in ours in the
    base's order and in theirs in a different one, theirs reordered them on
    purpose and the result follows theirs. Merging the base into a branch whose
    catalog the base reordered then lands the base's order, not an order that is
    neither side's -- which every check passes and only `base...HEAD` shows.
    If ours reordered them, or both did, ours wins as before.
    """
    shared = set(base) & set(ours) & set(theirs)
    if len(shared) < 2:
        return "ours"
    base_order = _shared_order(base, shared)
    ours_kept = _shared_order(ours, shared) == base_order
    theirs_kept = _shared_order(theirs, shared) == base_order
    return "theirs" if ours_kept and not theirs_kept else "ours"


def merge_keys(
    base: dict, ours: dict, theirs: dict, label: str, texts: tuple[dict, dict, dict] | None = None
) -> tuple[list[tuple[str, str]], list[str]]:
    """Three-way merge one mapping by key. Returns ((key, side) list, conflicts).

    `side` is "ours" or "theirs", naming which file the key's text comes from.
    Keys keep the order of the side `ordering_side` names -- ours unless only
    theirs reordered the shared keys -- and a key only the other side has goes
    before the key that follows it there, so merging the base into a branch
    leaves the base's order alone.
    """
    decided, conflicts = _decide_keys(base, ours, theirs, label, texts)
    side_of = dict(decided)
    if ordering_side(base, ours, theirs) == "ours":
        skeleton, other = ours, theirs
    else:
        skeleton, other = theirs, ours
    before: dict[str | None, list[str]] = {}
    following: str | None = None
    for key in reversed(other):
        if key in skeleton:
            if key in side_of:
                following = key
        elif key in side_of:
            before.setdefault(following, []).append(key)
    ordered: list[tuple[str, str]] = []
    for key in skeleton:
        if key not in side_of:
            continue
        placed_list = before.get(key)
        if placed_list:
            for placed in reversed(placed_list):
                ordered.append((placed, side_of[placed]))
        ordered.append((key, side_of[key]))
    tail_list = before.get(None)
    if tail_list:
        for placed in reversed(tail_list):
            ordered.append((placed, side_of[placed]))
    return ordered, conflicts


def _decide_keys(
    base: dict, ours: dict, theirs: dict, label: str, texts: tuple[dict, dict, dict] | None = None
) -> tuple[list[tuple[str, str]], list[str]]:
    """Which side each surviving key's text comes from, and the conflicting keys.

    `texts`, each side's verbatim block per key, decides a key neither side changed
    in value: theirs when only theirs rewrote its text. A base that reformats the
    catalog (#40447 compacted 458k lines to 267k) changes every key's text and no
    key's value; taking ours there put the branch's old layout back over every key,
    a 360k-line diff on a pull request that adds 8 keys (#50146).
    """
    ordered: list[tuple[str, str]] = []
    conflicts: list[str] = []
    base_texts = ours_texts = theirs_texts = None
    if texts is not None:
        base_texts, ours_texts, theirs_texts = texts

    all_keys = list(ours)
    all_keys.extend(k for k in theirs if k not in ours)
    for key in all_keys:
        in_ours = key in ours
        in_theirs = key in theirs
        if not in_ours and not in_theirs:
            continue
        in_base = key in base

        # Fast paths using verbatim JSON text equality (type-strict: "true" != "1")
        # avoid serializing unchanged or one-sided keys with json.dumps(sort_keys=True).
        if not in_base:
            if in_ours and not in_theirs:
                ordered.append((key, "ours"))
                continue
            if in_theirs and not in_ours:
                ordered.append((key, "theirs"))
                continue
            if ours_texts is not None and theirs_texts is not None:
                ot = ours_texts.get(key)
                if ot is not None and ot == theirs_texts.get(key):
                    ordered.append((key, "ours"))
                    continue
            if _canonical(ours[key]) == _canonical(theirs[key]):
                ordered.append((key, "ours"))
            else:
                conflicts.append(f"{label}.{key}")
                ordered.append((key, "ours"))
            continue

        if base_texts is not None:
            bt = base_texts.get(key)
            if bt is not None:
                if in_ours and in_theirs:
                    ot = ours_texts.get(key)
                    tt = theirs_texts.get(key)
                    if ot == bt:
                        # ours is byte-identical to base: either theirs changed/rewrote it
                        # ("theirs") or theirs is also byte-identical to base ("ours").
                        ordered.append((key, "theirs" if tt not in (None, bt) else "ours"))
                        continue
                    if tt == bt:
                        # theirs is byte-identical to base, ours changed or reformatted:
                        # neither conflict nor only-theirs-rewrite can occur.
                        ordered.append((key, "ours"))
                        continue
                elif in_ours:
                    if ours_texts.get(key) == bt:
                        # theirs deleted, ours untouched -> accept deletion.
                        continue
                else:
                    if theirs_texts.get(key) == bt:
                        # ours deleted, theirs untouched -> accept deletion.
                        continue

        base_key = _canonical(base[key])
        if in_ours and in_theirs:
            ours_key = _canonical(ours[key])
            theirs_key = _canonical(theirs[key])
            ours_changed = ours_key != base_key
            theirs_changed = theirs_key != base_key
            if ours_changed and theirs_changed:
                if ours_key == theirs_key:
                    ordered.append((key, "ours"))
                else:
                    conflicts.append(f"{label}.{key}")
                    ordered.append((key, "ours"))
            elif ours_changed:
                ordered.append((key, "ours"))
            elif theirs_changed:
                ordered.append((key, "theirs"))
            else:
                ordered.append((key, "theirs" if texts is not None and _only_theirs_rewrote(texts, key) else "ours"))
        elif in_ours:
            if _canonical(ours[key]) != base_key:
                conflicts.append(f"{label}.{key}")
                ordered.append((key, "ours"))
        else:
            if _canonical(theirs[key]) != base_key:
                conflicts.append(f"{label}.{key}")
                ordered.append((key, "theirs"))
    return ordered, conflicts


def _only_theirs_rewrote(texts: tuple[dict, dict, dict], key: str) -> bool:
    base_text, ours_text, theirs_text = (t.get(key) for t in texts)
    return base_text is not None and ours_text == base_text and theirs_text not in (None, base_text)


def _layout_side(layouts: dict[str, Layout]) -> str:
    """Whose separators lay out the merged object: theirs when only theirs changed them."""
    shape = lambda layout: (layout.lead, layout.separator, layout.tail)  # noqa: E731
    base, ours, theirs = (shape(layouts[side]) for side in ("base", "ours", "theirs"))
    return "theirs" if ours == base and theirs != base else "ours"


def _strings_open_index(text: str, layout: Layout) -> int:
    if "strings" not in layout.spans:
        raise ValueError("catalog has no 'strings' object")
    _, value_start, _ = layout.spans["strings"]
    if text[value_start] != "{":
        raise ValueError("'strings' is not an object")
    return value_start


def _parse_catalog_side(text: str) -> tuple[dict, Layout, Layout]:
    """Validate and index one catalog in a single pass (1 C decode instead of 3)."""
    start = _WS_MATCH(text, 0).end()
    if start >= len(text) or text[start] != "{":
        # Delegate to json.loads so non-object or malformed inputs raise the exact JSONDecodeError.
        parsed = json.loads(text)
        raise ValueError(f"expected catalog object, found {type(parsed).__name__}")
    try:
        top_members, top_close, top_doc, descended = _scan_object_with_values(
            text, start, descend_key="strings"
        )
    except ValueError:
        # Preserve exact JSONDecodeError semantics for malformed JSON inputs.
        json.loads(text)
        raise
    trailing = _WS_MATCH(text, top_close + 1).end()
    if trailing != len(text):
        raise json.JSONDecodeError("Extra data", text, trailing)
    top_layout = Layout(text, start, _precomputed=(top_members, top_close))
    if descended is None:
        if "strings" not in top_layout.spans:
            raise ValueError("catalog has no 'strings' object")
        raise ValueError("'strings' is not an object")
    str_open, str_members, str_close, _ = descended
    strings_layout = Layout(text, str_open, _precomputed=(str_members, str_close))
    return top_doc, top_layout, strings_layout


def merge_catalog_text(
    base_text: str, ours_text: str, theirs_text: str
) -> tuple[str, list[str], list[str]]:
    """Merge three catalog texts by key. Returns (text, conflicts, merged keys)."""
    base_doc, base_top, base_strings = _parse_catalog_side(base_text)
    ours_doc, ours_top, ours_strings = _parse_catalog_side(ours_text)
    theirs_doc, theirs_top, theirs_strings = _parse_catalog_side(theirs_text)
    tops = {"base": base_top, "ours": ours_top, "theirs": theirs_top}
    strings = {"base": base_strings, "ours": ours_strings, "theirs": theirs_strings}

    ordered_strings, conflicts = merge_keys(
        base_doc.get("strings", {}),
        ours_doc.get("strings", {}),
        theirs_doc.get("strings", {}),
        "strings",
        (strings["base"].blocks, strings["ours"].blocks, strings["theirs"].blocks),
    )
    strings_text = strings[_layout_side(strings)].assemble(
        [(key, strings[side].blocks[key]) for key, side in ordered_strings]
    )

    top_ordered, top_conflicts = merge_keys(
        {k: v for k, v in base_doc.items() if k != "strings"},
        {k: v for k, v in ours_doc.items() if k != "strings"},
        {k: v for k, v in theirs_doc.items() if k != "strings"},
        "catalog",
    )
    side_of = dict(top_ordered)
    strings_block = json.dumps("strings") + _joiner(tops["ours"], "strings") + strings_text

    # Keep our member order, substituting the rebuilt "strings" object in place,
    # then append any top-level key only theirs introduced.
    rebuilt: list[tuple[str, str]] = []
    for key, _, _, _ in tops["ours"].members:
        if key == "strings":
            rebuilt.append((key, strings_block))
        elif key in side_of:
            rebuilt.append((key, tops[side_of[key]].blocks[key]))
    for key, side in top_ordered:
        if key not in ours_doc:
            rebuilt.append((key, tops[side].blocks[key]))

    merged_text = (
        ours_text[: tops["ours"].open_index]
        + tops["ours"].assemble(rebuilt)
        + ours_text[tops["ours"].close_index + 1 :]
    )
    return merged_text, conflicts + top_conflicts, [key for key, _ in ordered_strings]


def _joiner(layout: Layout, key: str) -> str:
    """The exact text between a key and its value in this file, e.g. ': ' or ' : '."""
    key_start, value_start, _ = layout.spans[key]
    key_text_end = key_start + len(json.dumps(key))
    return layout.text[key_text_end:value_start]


def _line_start(text: str, index: int) -> int:
    newline = text.rfind("\n", 0, index)
    return 0 if newline < 0 else newline + 1


def materialize_catalog_conflicts(
    base_text: str,
    ours_text: str,
    theirs_text: str,
    merged_text: str,
    conflicts: list[str],
    width: int,
) -> str:
    """Insert per-key conflicts into an otherwise key-merged catalog.

    This helper is intentionally separate from `merge_catalog_text`, which is
    also used by catch_up_pr.py and must never produce conflict markers.
    """
    source_texts = {"base": base_text, "ours": ours_text, "theirs": theirs_text}
    source_tops = {
        side: Layout(text, text.index("{")) for side, text in source_texts.items()
    }
    source_strings = {
        side: Layout(text, _strings_open_index(text, source_tops[side]))
        for side, text in source_texts.items()
    }
    merged_top = Layout(merged_text, merged_text.index("{"))
    merged_strings = Layout(merged_text, _strings_open_index(merged_text, merged_top))
    replacements: list[tuple[int, int, str]] = []
    for name in conflicts:
        scope, key = name.split(".", 1)
        if scope == "strings":
            target = merged_strings
            sources = source_strings
        elif scope == "catalog":
            target = merged_top
            sources = source_tops
        else:
            raise ValueError(f"unknown conflict scope {scope!r}")
        if key not in target.spans:
            raise ValueError(f"conflict key {name!r} is absent from merged catalog")
        base_block = sources["base"].blocks.get(key, "")
        ours_block = sources["ours"].blocks.get(key, "")
        theirs_block = sources["theirs"].blocks.get(key, "")
        start, _, end = target.spans[key]
        line_start = _line_start(merged_text, start)
        if merged_text[line_start:start].strip():
            raise ValueError(f"conflict key {name!r} shares a line with other text")
        suffix = merged_text[end:]
        comma = "," if suffix.startswith(",") else ""
        replacements.append(
            (
                line_start,
                end + len(comma),
                conflict_text(base_block, ours_block, theirs_block, width) + comma,
            )
        )
    ranges = sorted(replacements)
    for (_, first_end, _), (next_start, _, _) in zip(ranges, ranges[1:]):
        if first_end > next_start:
            raise ValueError("conflict keys overlap in the merged catalog")
    result = merged_text
    for start, end, replacement in sorted(replacements, reverse=True):
        result = result[:start] + replacement + result[end:]
    return result


def explicit_conflict(base: str, ours: str, theirs: str, width: int = 7) -> str:
    """A visible whole-file conflict when line-level merging is unavailable."""
    return (
        f"{'<' * width} ours\n{ours.rstrip()}\n"
        f"{'|' * width} base\n{base.rstrip()}\n"
        f"{'=' * width}\n{theirs.rstrip()}\n"
        f"{'>' * width} theirs\n"
    )


def explicit_conflict_bytes(base: bytes, ours: bytes, theirs: bytes, width: int = 7) -> bytes:
    """The byte-preserving equivalent used when one side is not UTF-8."""
    return (
        b"<" * width + b" ours\n" + ours.rstrip() + b"\n"
        + b"|" * width + b" base\n" + base.rstrip() + b"\n"
        + b"=" * width + b"\n" + theirs.rstrip() + b"\n"
        + b">" * width + b" theirs\n"
    )


def _marker_run_length(line: str) -> int:
    if not line or line[0] not in "<|=>":
        return 0
    marker = line[0]
    index = 1
    while index < len(line) and line[index] == marker:
        index += 1
    return index


def conflict_text(base: str, ours: str, theirs: str, width: int = 7) -> str:
    """Prefer a line-level diff3 conflict and fall back to an explicit one."""
    marker_prefixes = tuple(character * width for character in "<|=>")
    longest_marker = max(
        (
            _marker_run_length(line)
            for text in (base, ours, theirs)
            for line in text.splitlines()
        ),
        default=0,
    )
    if longest_marker:
        return explicit_conflict(base, ours, theirs, max(width, longest_marker + 1))

    # Keep this helper self-contained. A merge driver can run against an
    # untrusted checkout, so importing another checked-out helper would grant
    # that branch code execution.
    try:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            base_path = root / "base"
            ours_path = root / "ours"
            theirs_path = root / "theirs"
            base_path.write_text(base, encoding="utf-8")
            ours_path.write_text(ours, encoding="utf-8")
            theirs_path.write_text(theirs, encoding="utf-8")
            result = subprocess.run(
                [
                    "git",
                    "merge-file",
                    "--diff3",
                    f"--marker-size={width}",
                    "-L",
                    "ours",
                    "-L",
                    "base",
                    "-L",
                    "theirs",
                    "-p",
                    str(ours_path),
                    str(base_path),
                    str(theirs_path),
                ],
                capture_output=True,
                text=True,
                check=False,
            )
        merged = result.stdout
    except (OSError, UnicodeError):
        return explicit_conflict(base, ours, theirs, width)

    if 0 <= result.returncode <= 127 and any(
        line.startswith(marker_prefixes) for line in merged.splitlines()
    ):
        return merged
    return explicit_conflict(base, ours, theirs, width)


def _read_bytes(path: Path, label: str) -> tuple[bytes, OSError | None]:
    try:
        return path.read_bytes(), None
    except OSError as error:
        return f"[merge-xcstrings could not read {label}: {error}]\n".encode(), error


def _blank(path: Path, name: str) -> None:
    """Make `%A` not-ours when the conflict itself cannot be written.

    A driver cannot ask git to abort. The failure this guards against is `%A`
    left byte-identical to ours: git records the path as unmerged, but the file
    on disk has no markers, so it reads as "nothing to resolve here" and gets
    staged. An empty file is the loudest signal left, and it is never valid
    JSON, so anything downstream that parses the catalog fails instead of
    accepting ours as the merge result.

    Reopening can fail for the same reason the first write did, and then there
    is genuinely nothing left to do but say so.
    """
    try:
        path.write_bytes(b"")
    except Exception as error:
        print(
            f"merge-xcstrings: {name}: cannot write a conflict or blank the result ({error}); "
            f"{path} is still ours and must not be committed as a merge of theirs",
            file=sys.stderr,
        )


def _materialize_conflict(
    path: Path, base: str, ours: str, theirs: str, width: int, name: str
) -> None:
    # Build the text before opening the file, and catch everything: a refusal
    # that raises past main() exits nonzero with %A untouched, which is the
    # exact fail-open this function exists to prevent.
    try:
        text = conflict_text(base, ours, theirs, width)
    except Exception as error:
        print(f"merge-xcstrings: {name}: cannot render conflict ({error})", file=sys.stderr)
        _blank(path, name)
        return
    try:
        path.write_text(text, encoding="utf-8")
    except Exception as error:
        print(f"merge-xcstrings: {name}: cannot materialize conflict ({error})", file=sys.stderr)
        _blank(path, name)


def _materialize_conflict_bytes(
    path: Path, base: bytes, ours: bytes, theirs: bytes, width: int, name: str
) -> None:
    try:
        payload = explicit_conflict_bytes(base, ours, theirs, width)
    except Exception as error:
        print(f"merge-xcstrings: {name}: cannot render conflict ({error})", file=sys.stderr)
        _blank(path, name)
        return
    try:
        path.write_bytes(payload)
    except Exception as error:
        print(f"merge-xcstrings: {name}: cannot materialize conflict ({error})", file=sys.stderr)
        _blank(path, name)


def main(argv: list[str]) -> int:
    if len(argv) < 4:
        print("usage: merge-xcstrings.py %O %A %B [%P] [%L]", file=sys.stderr)
        return 2
    base_path, ours_path, theirs_path = (Path(p) for p in argv[1:4])
    name = argv[4] if len(argv) > 4 else str(ours_path)
    try:
        marker_size = max(1, int(argv[5])) if len(argv) > 5 else 7
    except ValueError:
        marker_size = 7
    base_bytes, base_error = _read_bytes(base_path, "base")
    ours_bytes, ours_error = _read_bytes(ours_path, "ours")
    theirs_bytes, theirs_error = _read_bytes(theirs_path, "theirs")
    read_errors = [error for error in (base_error, ours_error, theirs_error) if error is not None]
    if read_errors:
        _materialize_conflict_bytes(ours_path, base_bytes, ours_bytes, theirs_bytes, marker_size, name)
        print(f"merge-xcstrings: {name}: cannot read merge inputs ({read_errors[0]}); falling back", file=sys.stderr)
        return 1
    try:
        base_text = base_bytes.decode("utf-8")
        ours_text = ours_bytes.decode("utf-8")
        theirs_text = theirs_bytes.decode("utf-8")
    except UnicodeDecodeError as error:
        _materialize_conflict_bytes(ours_path, base_bytes, ours_bytes, theirs_bytes, marker_size, name)
        print(f"merge-xcstrings: {name}: merge input is not UTF-8 ({error}); falling back", file=sys.stderr)
        return 1
    try:
        merged_text, conflicts, planned = merge_catalog_text(base_text, ours_text, theirs_text)
    except json.JSONDecodeError as error:
        _materialize_conflict(ours_path, base_text, ours_text, theirs_text, marker_size, name)
        print(f"merge-xcstrings: {name}: cannot parse ({error}); falling back", file=sys.stderr)
        return 1
    except Exception as error:
        _materialize_conflict(ours_path, base_text, ours_text, theirs_text, marker_size, name)
        print(f"merge-xcstrings: {name}: cannot merge ({error}); falling back", file=sys.stderr)
        return 1
    if conflicts:
        try:
            conflict_result = materialize_catalog_conflicts(
                base_text,
                ours_text,
                theirs_text,
                merged_text,
                conflicts,
                marker_size,
            )
            ours_path.write_text(conflict_result, encoding="utf-8")
        except Exception as error:
            print(f"merge-xcstrings: {name}: cannot render per-key conflict ({error})", file=sys.stderr)
            _materialize_conflict(ours_path, base_text, ours_text, theirs_text, marker_size, name)
        print(
            f"merge-xcstrings: {name}: {len(conflicts)} key(s) changed on both sides; "
            "materializing a conflict: " + ", ".join(conflicts[:5]),
            file=sys.stderr,
        )
        return 1
    # Assembling text by hand earns a proof that the result is the catalog we
    # planned: valid JSON, with exactly the keys the three-way merge decided on.
    try:
        reparsed = json.loads(merged_text)
    except ValueError as error:
        _materialize_conflict(ours_path, base_text, ours_text, theirs_text, marker_size, name)
        print(f"merge-xcstrings: {name}: refusing to write invalid JSON ({error})", file=sys.stderr)
        return 1
    try:
        actual_keys = list(reparsed.get("strings", {}))
    except (AttributeError, TypeError):
        actual_keys = []
    if actual_keys != planned:
        _materialize_conflict(ours_path, base_text, ours_text, theirs_text, marker_size, name)
        print(f"merge-xcstrings: {name}: merged key set did not match the plan", file=sys.stderr)
        return 1
    # A failed write here can leave ours in place just as silently as a failed
    # refusal, so it gets the same treatment rather than an escaping traceback.
    try:
        ours_path.write_text(merged_text, encoding="utf-8")
    except Exception as error:
        print(f"merge-xcstrings: {name}: cannot write the merged catalog ({error})", file=sys.stderr)
        _blank(ours_path, name)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
