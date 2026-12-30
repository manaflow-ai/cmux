#!/usr/bin/env python3
"""Git merge driver for files that branches grow by inserting lines at the same place.

Two branches that each add a different entry where a list, a log or a module ends
both insert lines between the same two base lines. A line merge cannot order the
two insertions, so it stops with a conflict even though nothing was changed by both
sides: a 7-day replay of every base merge on cmux pull requests (2026-10-31 to
2026-11-07) found 799 of about 3,000 conflicted file merges were only that
(owner logs, `pub mod` lists, Cargo members, appended tests, registries).

This runs git's own three-way merge (`git merge-file --diff3`) and then settles
each conflict whose base side is empty, an insertion on both sides, by keeping
all of ours and then all of theirs. Every other conflict (a line both sides changed, a delete
against a change) stays an ordinary conflict for the author. A .json or .toml
result, settled or clean, that no longer parses or names a key twice is written
back as the plain line merge and left conflicted, so a missing comma or a
doubled key never merges silently. When the line merge of such a file is clean, so
git wrote no markers, the line the parser stops at is marked as the conflict and the
reason is said on stderr, with the side that was already malformed before the merge
(cmux#50003: the base held `cmux-deadline` twice in one Cargo.toml, and every branch
merging it got a file with a conflict status, no markers and no reason).

A .plist or .mobileconfig result must still be well-formed XML the same way.

Generated files merge through this too (scripts/cmux-next/generated_merge.py says which):

  cmux-export-v1     a file only a Mac's export rewrites (the action exports, the CI target graph):
                     this merge as is, so both sides' rows stay and a real conflict stops
                     the merge naming the file. It used to keep this branch's copy, which dropped
                     every row the base added (cmux#45928, cmux#47525).
  cmux-generated-v1  a file `generated_merge.py regenerate` rebuilds on any host (--generated):
                     this merge when it is clean, so the base's rows stay even when no rebuild runs
                     (a merge stopped on a hand-written file never runs the post-merge hook); when
                     it is not, this branch's copy, said on stderr with the file and the command
                     that rebuilds it, and the merge goes on.

Usage (git): merge-insertions.py [--generated] %O %A %B %P %L; writes the result to %A and
exits 1 when a conflict remains.
"""
from __future__ import annotations

from collections import Counter
import json
import os
import re
import subprocess
import sys
import xml.parsers.expat


def plain_merge(ours: str, base: str, theirs: str, size: int) -> tuple[bytes, int]:
    result = subprocess.run(
        ["git", "merge-file", "-p", f"--marker-size={size}",
         "-L", "ours", "-L", "base", "-L", "theirs", ours, base, theirs],
        capture_output=True,
    )
    return result.stdout, result.returncode


def merge_file(ours: str, base: str, theirs: str, path: str, size: int) -> tuple[bytes, int]:
    result = subprocess.run(
        ["git", "merge-file", "-p", "--diff3", f"--marker-size={size}",
         "-L", "ours", "-L", "base", "-L", "theirs", ours, base, theirs],
        capture_output=True,
    )
    if result.returncode < 0 or result.returncode > 127:
        raise SystemExit(f"merge-insertions: git merge-file failed on {path}: {result.stderr.decode(errors='replace')}")
    return result.stdout, result.returncode


# git writes its markers for the parse longer than any run of marker characters that
# starts a line in the three inputs, so a line of the file that looks like a marker
# (a Markdown `=======` underline) is never read as one.
MIN_PARSE_MARKER = 51
MARKER_RUN = re.compile(rb"^([<|=>])\1*", re.MULTILINE)
_TOML_LINE_RE = re.compile(r"\(at line (\d+)")
_IMPORT_TAIL_QUOTE_RE = re.compile(r"[\"'];?\s*$")
_IMPORT_END_RE = re.compile(r"(?:from\s*|^import\s*)[\"'][^\"']+[\"'];?\s*$")
_BODY_IMPORT_RE = re.compile(r"^import[\s{*\"']", re.MULTILINE)


def _longest_marker_in_bytes(raw: bytes) -> int:
    longest = 0
    for match in MARKER_RUN.finditer(raw):
        run = match.end() - match.start()
        if run > longest:
            longest = run
    return longest


def parse_marker_size(*paths: str) -> int:
    longest = 0
    for path in paths:
        with open(path, "rb") as handle:
            run = _longest_marker_in_bytes(handle.read())
            if run > longest:
                longest = run
    return max(MIN_PARSE_MARKER, longest + 1)


def is_toml_header(line: bytes) -> bool:
    return line.lstrip().startswith(b"[") and not line.lstrip().startswith(b"[]")


def toml_union(ours: list[bytes], theirs: list[bytes]) -> list[bytes] | None:
    """Both insertions in TOML: key lines before a side's first table header belong to the
    table above the hunk, so they go first; tables follow. None when both sides insert such
    keys and a table, where no order keeps every key in its own table."""
    def split(block):
        for index, line in enumerate(block):
            if is_toml_header(line):
                return block[:index], block[index:]
        return block, []

    def has_keys(lines):
        return any(line.strip() and not line.lstrip().startswith(b"#") for line in lines)

    (our_lead, our_tables), (their_lead, their_tables) = split(ours), split(theirs)
    if has_keys(our_lead) and has_keys(their_lead) and (our_tables or their_tables):
        return None
    if not our_tables and not their_tables:
        return ours + theirs
    return our_lead + their_lead + our_tables + their_tables


# Two insertions that share this much of their substantive lines are one change made twice
# (a file or function both branches got from one commit, then edited): kept both, the file
# would hold it twice, so that stays a conflict. A line the base already has is not counted:
# it is the file's row shape (a plist's `<true/>`, a schema's `"type": "boolean"`), which every
# new row repeats, so two different settings rows added at one place are not one change
# (cmux#47525's settings exports).
SAME_CHANGE_SHARE = 0.3


def same_change(ours: list[bytes], theirs: list[bytes], common: frozenset[bytes] = frozenset()) -> bool:
    a = {s for line in ours if len(s := line.strip()) > 3} - common
    if not a:
        return False
    b = {s for line in theirs if len(s := line.strip()) > 3} - common
    return bool(b) and len(a & b) >= SAME_CHANGE_SHARE * min(len(a), len(b))


def settle(text: bytes, size: int, marker: int, toml: bool = False,
           common: frozenset[bytes] = frozenset()) -> tuple[bytes, int, int]:
    """Resolve both-sides-inserted hunks in merge-file output written with `marker`-long
    markers; return the text (remaining conflicts rewritten with `size` markers), how many
    conflicts remain, and how many hunks were read."""
    start, mid_base, mid, end = (c * marker for c in (b"<", b"|", b"=", b">"))
    start_sp = start + b" "
    if start_sp not in text:
        return text, 0, 0
    mid_base_sp = mid_base + b" "
    end_sp = end + b" "
    out_start_line = (b"<" * size) + b" ours\n"
    out_mid_line = (b"=" * size) + b"\n"
    out_end_line = (b">" * size) + b" theirs\n"
    out: list[bytes] = []
    remaining = hunks = 0
    lines = text.splitlines(keepends=True)
    n_lines = len(lines)
    i = 0
    while i < n_lines:
        line = lines[i]
        if not line.startswith(start_sp):
            out.append(line)
            i += 1
            continue
        # One diff3 hunk: <<< ours ||| base === theirs >>>.
        ours_sec: list[bytes] = []
        base_sec: list[bytes] = []
        theirs_sec: list[bytes] = []
        part = 0  # 0=ours, 1=base, 2=theirs
        j = i + 1
        closed = False
        while j < n_lines:
            current = lines[j]
            if part == 0 and current.startswith(mid_base_sp):
                part = 1
            elif part == 1 and current.rstrip(b"\r\n") == mid:
                part = 2
            elif part == 2 and current.startswith(end_sp):
                closed = True
                break
            elif part == 0:
                ours_sec.append(current)
            elif part == 1:
                base_sec.append(current)
            else:
                theirs_sec.append(current)
            j += 1
        if not closed:  # not a hunk git wrote; the caller falls back to the plain merge
            out.extend(lines[i:])
            remaining += 1
            break
        hunks += 1
        if base_sec:
            # Something both sides changed: keep git's conflict, without the base section.
            out.append(out_start_line)
            out.extend(ours_sec)
            out.append(out_mid_line)
            out.extend(theirs_sec)
            out.append(out_end_line)
            remaining += 1
        else:
            # Every line of both insertions, ours first. Lines both sides inserted
            # alike are not merged into one: two appended functions both end in `}`,
            # and each needs its own.
            for block in (ours_sec, theirs_sec):
                if block and not block[-1].endswith(b"\n"):
                    block[-1] += b"\n"
            if same_change(ours_sec, theirs_sec, common):
                joined = None
            else:
                joined = (toml_union(ours_sec, theirs_sec) if toml
                          else ours_sec + theirs_sec)
            if joined is None:
                out.append(out_start_line)
                out.extend(ours_sec)
                out.append(out_mid_line)
                out.extend(theirs_sec)
                out.append(out_end_line)
                remaining += 1
            else:
                out.extend(joined)
        i = j + 1
    return b"".join(out), remaining, hunks


def unique_keys(pairs):
    seen = {}
    for key, value in pairs:
        if key in seen:
            raise ValueError("duplicate key")
        seen[key] = value
    return seen


def parse_error(path: str, text: bytes) -> tuple[str, int | None] | None:
    """Why a .json, .toml or .plist text is no result, with the 1-based line the parser stopped
    at when it names one; None when the text is fine. A .json result must parse with no key
    twice in one object (both sides added the same key); .toml rejects a repeated key itself."""
    try:
        if path.endswith(".json"):
            json.loads(text, object_pairs_hook=unique_keys)
        elif path.endswith(".toml"):
            import tomllib  # Python 3.11+; an older python3 cannot check, so the merge stays a conflict
            tomllib.loads(text.decode("utf-8"))
        elif path.endswith((".plist", ".mobileconfig")):
            # Well-formed XML, not plistlib: the Intune plist is a fragment (key and value elements, no root).
            whole = text.lstrip().startswith((b"<?xml", b"<!DOCTYPE"))
            xml.parsers.expat.ParserCreate().Parse(text if whole else b"<fragment>" + text + b"</fragment>", True)
    except ImportError:
        return "this python3 has no tomllib (3.11+) to check it with", None
    except xml.parsers.expat.ExpatError as error:
        return str(error), error.lineno
    except (ValueError, UnicodeDecodeError) as error:
        line = getattr(error, "lineno", None)
        if line is None:
            named = _TOML_LINE_RE.search(str(error))  # tomllib says it only in the message
            line = int(named.group(1)) if named else None
        return str(error), line
    return None


def mark_unparsed(merged: bytes, ours: bytes, theirs: bytes, line: int | None, size: int) -> bytes:
    """A line merge that is clean but does not parse, with standard markers: around the line the
    parser stopped at, under the side or sides that hold that line, or around both sides whole
    when the parser names no line."""
    start, mid, end = (c * size for c in (b"<", b"=", b">"))
    lines = merged.splitlines(keepends=True)

    def block(ours_part: list[bytes], theirs_part: list[bytes]) -> list[bytes]:
        for part in (ours_part, theirs_part):
            if part and not part[-1].endswith(b"\n"):
                part[-1] += b"\n"
        return [start + b" ours\n", *ours_part, mid + b"\n", *theirs_part, end + b" theirs\n"]

    if line is None or not 1 <= line <= len(lines):
        return b"".join(block(ours.splitlines(keepends=True), theirs.splitlines(keepends=True)))
    bad = lines[line - 1]
    bad_stripped = bad.strip()
    sides = [[bad] if any(row.strip() == bad_stripped for row in side.splitlines()) else [] for side in (ours, theirs)]
    return b"".join(lines[:line - 1] + block(*sides) + lines[line:])


# TypeScript: two branches that each import a new name from one module both change that
# module's one import line, a changed-line conflict no union settles. A 7-day replay of the
# agent pane's App.tsx (2026-11-01 to 2026-11-11) found a quarter of its conflicted merges
# were only that. So a .ts or .tsx file's leading imports merge per statement and per name:
# a name either side added is kept, one either side removed is dropped, and the rest of the
# file is the ordinary merge below. Anything the reader does not know (a comment inside a
# statement, a default import both sides changed, CRLF, a line among the imports that is not
# one) leaves the whole file to that merge, so it is never worse than the line merge.
IMPORT_FILE = re.compile(r"\.(ts|tsx|mts|cts)$")
IMPORT_STATEMENT = re.compile(
    r"import\s+(type\s+)?(?:([A-Za-z_$][\w$]*)\s*,?\s*)?(?:\*\s+as\s+([A-Za-z_$][\w$]*)|\{([^{}]*)\})?\s*"
    r"from\s*([\"'])([^\"']+)\5;?", re.S)
SIDE_EFFECT_IMPORT = re.compile(r"import\s*([\"'])([^\"']+)\1;?")
# `import type from "t"` is a default import named `type`, which the pattern would read as
# the type-only keyword with nothing imported.
DEFAULT_NAMED_TYPE = re.compile(r"import\s+type\s*(,|from\b)")
PRINT_WIDTH = 120  # config/vite-plus/check.ts


class Import:
    def __init__(self, lead: str, text: str):
        self.lead, self.text = lead, text
        side = SIDE_EFFECT_IMPORT.fullmatch(text.strip())
        if side:
            self.type_only, self.default, self.namespace, self.quote, self.module = "", None, None, side.group(1), side.group(2)
            self.names: list[str] = []
            self.kind = "side"
            return
        match = IMPORT_STATEMENT.fullmatch(text.strip())
        if not match or "//" in text or "/*" in text or DEFAULT_NAMED_TYPE.match(text.strip()):
            raise ValueError(text)
        self.type_only = match.group(1) or ""
        self.default, self.namespace, self.quote, self.module = match.group(2), match.group(3), match.group(5), match.group(6)
        self.names = [" ".join(name.split()) for name in (match.group(4) or "").split(",") if name.strip()]
        self.kind = "type" if self.type_only else "namespace" if self.namespace else "value"

    def binds(self) -> list[str]:
        """The local names the statement declares."""
        names = [name.split()[-1] for name in self.names]
        return names + [name for name in (self.default, self.namespace) if name]

    def render(self, default, namespace, names) -> str:
        head = "import " + self.type_only + (default or "")
        tail = f' from {self.quote}{self.module}{self.quote};'
        if namespace:
            return head + ("" if not default else ", ") + "* as " + namespace + tail + "\n"
        if not names:
            return head + tail + "\n"
        joiner = ", " if default else ""
        line = head + joiner + "{ " + ", ".join(names) + " }" + tail
        if len(line) <= PRINT_WIDTH:
            return line + "\n"
        return head + joiner + "{\n" + "".join(f"  {name},\n" for name in names) + "}" + tail + "\n"


def split_imports(text: str) -> tuple[list[Import], str] | None:
    """The leading import statements (each with the comments and blank lines above it) and the
    rest of the file, or None when a statement there is not one the merge reads, or when an
    import follows the first other line: a side that put a line (a directive, a block comment,
    an export) among the imports would move the ones below it into its body, where the per-name
    merge cannot see them."""
    lines = text.splitlines(keepends=True)
    imports: list[Import] = []
    lead: list[str] = []
    i = 0
    while i < len(lines):
        line = lines[i]
        if not line.strip() or line.lstrip().startswith("//"):
            lead.append(line)
            i += 1
            continue
        if not line.startswith("import ") or line.startswith("import ("):
            break
        j = i
        while not _IMPORT_TAIL_QUOTE_RE.search(lines[j]) or not _IMPORT_END_RE.search(lines[j]):
            j += 1
            if j == len(lines) or j - i > 400:
                return None
        try:
            imports.append(Import("".join(lead), "".join(lines[i:j + 1])))
        except ValueError:
            return None
        lead, i = [], j + 1
    rest = "".join(lines[i:])
    if rest and _BODY_IMPORT_RE.search(rest):
        return None
    return imports, "".join(lead) + rest


def keyed(imports: list[Import]) -> dict[tuple, Import]:
    seen: dict[tuple, int] = {}
    out = {}
    for statement in imports:
        pair = (statement.module, statement.kind)
        ordinal = seen.get(pair, 0)
        seen[pair] = ordinal + 1
        out[(statement.module, statement.kind, ordinal)] = statement
    return out


def three_way(base, ours, theirs):
    if ours == theirs or theirs == base:
        return ours
    if ours == base:
        return theirs
    raise ValueError("both changed")


def merge_imports(base: list[Import], ours: list[Import], theirs: list[Import]) -> str | None:
    """One import header from three, or None when the three cannot be settled per name."""
    def whole(imports):
        return "".join(statement.lead + statement.text for statement in imports)
    b, o, t = (keyed(side) for side in (base, ours, theirs))
    # A module imported by more than one statement is matched by its place among them; a
    # side that adds or drops one of them would shift that, so the file takes the line merge.
    b_counts = Counter((k[0], k[1]) for k in b)
    o_counts = Counter((k[0], k[1]) for k in o)
    t_counts = Counter((k[0], k[1]) for k in t)
    for pair in set(b_counts) | set(o_counts) | set(t_counts):
        c_b, c_o, c_t = b_counts[pair], o_counts[pair], t_counts[pair]
        if (c_b != c_o or c_b != c_t) and max(c_b, c_o, c_t) > 1:
            return None
    # The statements' order is a three-way merge too (side-effect imports run in it): the side
    # that moved statements sets it, and both moving them is a conflict.
    shared_set = b.keys() & o.keys() & t.keys()
    seq_b = [k for k in b if k in shared_set]
    seq_o = [k for k in o if k in shared_set]
    seq_t = [k for k in t if k in shared_set]
    if seq_o == seq_b:
        first, second = t, o
    elif seq_t == seq_b or seq_t == seq_o:
        first, second = o, t
    else:
        return None
    order = list(first)
    in_order = set(order)
    last_present = None
    for key in second:
        if key in in_order:
            last_present = key
            continue
        insert_at = order.index(last_present) + 1 if last_present is not None else 0
        order.insert(insert_at, key)
        in_order.add(key)
        last_present = key
    # A statement each side added under the same comment or blank line would carry it twice.
    if any(k not in b and o[k].lead for k in o) and any(k not in b and t[k].lead for k in t):
        return None
    out = []
    binds: list[str] = []
    try:
        for key in order:
            s_b, s_o, s_t = b.get(key), o.get(key), t.get(key)
            if s_b and (not s_o or not s_t):
                kept_side = s_o or s_t
                if kept_side is None or (kept_side.lead + kept_side.text == s_b.lead + s_b.text):
                    continue  # removed by one side (or both), left as it was by the other
                raise ValueError("removed by one side, changed by the other")
            names_b = set(s_b.names) if s_b else set()
            names_o = set(s_o.names) if s_o else set()
            names_t = set(s_t.names) if s_t else set()
            dropped = (names_b - names_o) | (names_b - names_t)
            kept = list(dict.fromkeys(
                n for n in (s_o.names if s_o else []) + (s_t.names if s_t else []) if n not in dropped
            ))
            default = three_way(s_b.default if s_b else None, s_o.default if s_o else None, s_t.default if s_t else None)
            namespace = three_way(s_b.namespace if s_b else None, s_o.namespace if s_o else None, s_t.namespace if s_t else None)
            lead = three_way(s_b.lead if s_b else None, s_o.lead if s_o else None, s_t.lead if s_t else None) or ""
            shape = s_o if s_o is not None else s_t
            if not kept and not default and not namespace and shape.kind != "side":
                continue
            reused_side = None
            for side in (s_o, s_t):
                if side and side.names == kept and side.default == default and side.namespace == namespace:
                    reused_side = side
                    break
            if reused_side is not None:
                statement = reused_side.text
                out.append(lead + statement)
                binds.extend(reused_side.binds())
            else:
                statement = shape.render(default, namespace, kept)
                out.append(lead + statement)
                binds.extend(Import(lead, statement).binds())
    except ValueError:
        return None
    # Both sides importing one name (`B` and `type B`, or from two modules) declares it twice.
    if len(binds) != len(set(binds)):
        return None
    merged = "".join(out)
    # Read back what was written: a header the reader cannot parse again is no result.
    again = split_imports(merged)
    if again is None or whole(again[0]) != merged:
        return None
    return merged


def merge_typescript(base: str, ours: str, theirs: str, path: str, size: int) -> tuple[bytes, int] | None:
    """The import header merged per name and the body by the insertions merge, or None for
    the whole-file merge."""
    texts = []
    for name in (base, ours, theirs):
        with open(name, "rb") as handle:
            raw = handle.read()
        # The header is rebuilt with LF endings, so a CRLF file keeps the line merge.
        if b"\r" in raw or raw.startswith(b"\xef\xbb\xbf"):
            return None
        try:
            texts.append(raw.decode("utf-8"))
        except UnicodeDecodeError:
            return None
    parts = [split_imports(text) for text in texts]
    if any(part is None for part in parts):
        return None
    header = merge_imports(*(part[0] for part in parts))
    if header is None:
        return None
    import tempfile
    with tempfile.TemporaryDirectory(prefix="cmux-merge-imports-") as scratch:
        bodies = []
        for label, part in zip(("base", "ours", "theirs"), parts):
            body = os.path.join(scratch, label)
            with open(body, "wb") as handle:
                handle.write(part[1].encode("utf-8"))
            bodies.append(body)
        result, remaining = merge_lines(bodies[1], bodies[0], bodies[2], path, size)
    return header.encode("utf-8") + result, remaining


def merge_lines(ours: str, base: str, theirs: str, path: str, size: int) -> tuple[bytes, int]:
    with open(base, "rb") as handle:
        base_raw = handle.read()
    longest = _longest_marker_in_bytes(base_raw)
    for other_path in (ours, theirs):
        with open(other_path, "rb") as handle:
            run = _longest_marker_in_bytes(handle.read())
            if run > longest:
                longest = run
    marker = max(MIN_PARSE_MARKER, longest + 1)
    merged, status = merge_file(ours, base, theirs, path, marker)
    if status == 0:
        return merged, 0
    common = frozenset(line.strip() for line in base_raw.splitlines())
    result, remaining, hunks = settle(merged, size, marker, toml=path.endswith(".toml"), common=common)
    # git's exit status is its conflict count: a parse that read a different number
    # of hunks keeps git's own conflict instead.
    if hunks != status:
        return plain_merge(ours, base, theirs, size)[0], 1
    return result, remaining


# Rust module lists kept in name order (acpmux `hub/mod.rs`, cmux#56459): a top-level `mod x;` with the
# comment and attribute lines directly above it is one unit, and the units sit together sorted by name.
# A branch made before a file's list was sorted, merged with one made after, moves every line around its
# own new `mod`, so the line merge stops on lines nobody changed. When that merge leaves a conflict and one
# of the three copies already keeps the list sorted, the three are merged again with each one's list sorted
# the same way; that merge is taken only when it is clean. Module order means nothing to Rust except for
# macros, so a file with `macro_rules!` or `#[macro_use]` is never reordered.
RUST_MOD = re.compile(r"^(pub(\([^)]*\))? )?mod \w+;\s*$")
RUST_LEAD = re.compile(r"^(#\[|//(?!!))")


def sort_rust_mods(text: str) -> str:
    """The file with its top-level `mod x;` units moved to the first one's place, ordered by name."""
    lines = text.split("\n")
    units: list[list[str]] = []
    keep: list[str] = []
    pending: list[str] = []
    first = None
    for line in lines:
        if RUST_LEAD.match(line):
            pending.append(line)
            continue
        if RUST_MOD.match(line):
            if first is None:
                first = len(keep)
            units.append(pending + [line])
            pending = []
            continue
        keep += pending
        pending = []
        keep.append(line)
    keep += pending
    if first is None:
        return text
    units.sort(key=lambda unit: unit[-1].partition("mod ")[2])
    return "\n".join(keep[:first] + [line for unit in units for line in unit] + keep[first:])


def merge_rust_mods(base: str, ours: str, theirs: str, path: str, size: int) -> tuple[bytes, int] | None:
    texts = []
    for name in (base, ours, theirs):
        with open(name, "rb") as handle:
            try:
                texts.append(handle.read().decode("utf-8"))
            except UnicodeDecodeError:
                return None
    if any("macro_rules!" in text or "#[macro_use]" in text for text in texts):
        return None
    sorted_texts = [sort_rust_mods(text) for text in texts]
    if sum(1 for line in sorted_texts[0].split("\n") if RUST_MOD.match(line)) < 2:
        return None
    if not any(text == done for text, done in zip(texts, sorted_texts)) or texts == sorted_texts:
        return None
    import tempfile
    with tempfile.TemporaryDirectory(prefix="cmux-merge-rust-mods-") as scratch:
        names = []
        for label, text in zip(("base", "ours", "theirs"), sorted_texts):
            name = os.path.join(scratch, label)
            with open(name, "wb") as handle:
                handle.write(text.encode("utf-8"))
            names.append(name)
        result, remaining = merge_lines(names[1], names[0], names[2], path, size)
    return (result, 0) if remaining == 0 else None


def main(argv: list[str]) -> int:
    generated = len(argv) > 1 and argv[1] == "--generated"
    if generated:
        argv = argv[:1] + argv[2:]
    if len(argv) not in (5, 6):
        print("usage: merge-insertions.py [--generated] %O %A %B %P [%L]", file=sys.stderr)
        return 2
    base, ours, theirs, path = argv[1:5]
    size = int(argv[5]) if len(argv) == 6 else 7
    if os.path.getsize(base) == 0:
        # Both branches created the file: two versions of it are not two insertions.
        result, status = plain_merge(ours, base, theirs, size)
        remaining = 1 if status else 0
    else:
        typescript = merge_typescript(base, ours, theirs, path, size) if IMPORT_FILE.search(path) else None
        result, remaining = typescript or merge_lines(ours, base, theirs, path, size)
        if remaining and path.endswith(".rs"):
            result, remaining = merge_rust_mods(base, ours, theirs, path, size) or (result, remaining)
    # A .json or .toml result, settled or merged clean (both sides adding one key in
    # different places), must parse with no key twice, and a python3 with no tomllib
    # cannot say it does. Otherwise it is git's plain merge, marked conflicted for the
    # author, even when a side was already malformed.
    error = parse_error(path, result) if remaining == 0 else None
    if error:
        why, line = error
        with open(ours, "rb") as handle:
            our_text = handle.read()
        with open(theirs, "rb") as handle:
            their_text = handle.read()
        plain, status = plain_merge(ours, base, theirs, size)
        if status == 0 or status > 127:
            # No hunk for git to mark: the two sides' lines merge, the file they make does not parse.
            plain = mark_unparsed(result, our_text, their_text, line, size)
        result, remaining = plain, 1
        if not generated:
            broken = [name for name, text in (("this branch's copy", our_text), ("the copy being merged in", their_text))
                      if parse_error(path, text)]
            already = (f"; {' and '.join(broken)} already did not parse before this merge, so fix it there too"
                       if broken else "")
            print(f"cmux merge: {path}: the merged file does not parse ({why}){already}. It is left as a conflict "
                  "with markers at the line to fix.", file=sys.stderr)
    if remaining and generated:
        # %A already holds this branch's copy: leave it, and say so.
        print(f"cmux merge: {path}: both sides rebuilt this generated file and their copies do not merge; kept "
              "this branch's copy. Rebuild it from the merged sources before committing: "
              "python3 scripts/cmux-next/generated_merge.py regenerate --merge --stage", file=sys.stderr)
        return 0
    with open(ours, "wb") as handle:
        handle.write(result)
    return 1 if remaining else 0

if __name__ == "__main__":
    sys.exit(main(sys.argv))
