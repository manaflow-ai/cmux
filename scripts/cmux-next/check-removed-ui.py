#!/usr/bin/env python3
"""Leo's UI removals stay removed: fail when an element on the removed-UI list is back in the tree.

Leo, 2026-11-25 (ask-9e3c3b10a7): "why are random things getting introduced..." Each element he asked to
remove is a row in scripts/cmux-next/removed-ui.json: what it was, his words, the ask, the change that removed
it, and a `pattern` (a Python regex for a marker only that element has: its component name, class, test id or
string key) with the `paths` to search. This walks the tracked files under each row's paths (tests, docs,
snapshots and string catalogs are not read: a test may name the element to assert it is gone) and names every
line where a marker is back.

Bringing one back on purpose: give its row `"restored": "Leo, YYYY-MM-DD: \"...\""` (his words asking for it
back) in the same change; that row is then skipped. Adding a row: the pattern must match nothing at the base
(`--check-row ID` prints its hits).

  python3 -I scripts/cmux-next/check-removed-ui.py [--root DIR] [--list FILE] [--json]
"""
import argparse
import io
import json
import multiprocessing
import os
import re
import subprocess
import sys
import threading

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(HERE, "..", ".."))
LIST = "scripts/cmux-next/removed-ui.json"
# The paths a change must touch for the step to route: the list, this script and its test; the rows' own paths
# are read from the list (ci/steps.toml names the trees they cover).
INPUTS = (LIST, "scripts/cmux-next/check-removed-ui.py", "tests/test_check_removed_ui.py")
REQUIRED = ("id", "what", "leo", "ask", "date", "removed_by", "pattern", "paths")
# A test may name a removed element to prove it is gone; docs and catalogs record history.
SKIP = re.compile(
    r"(^|/)(tests?|__tests__|__snapshots__|docs?|fixtures?)/"
    r"|\.(test|spec)\.[cm]?[jt]sx?$|Tests?\.swift$|\.md$|\.xcstrings$|\.snap$"
)
TEXT_EXT = (".ts", ".tsx", ".js", ".jsx", ".mjs", ".css", ".html", ".swift", ".rs", ".json", ".toml", ".py")


def load(path):
    with open(path, encoding="utf-8") as f:
        rows = json.load(f)
    problems = []
    seen = set()
    for i, row in enumerate(rows):
        missing = [k for k in REQUIRED if not row.get(k)]
        if missing:
            problems.append(f"row {i} ({row.get('id', '?')}): missing {', '.join(missing)}")
            continue
        if row["id"] in seen:
            problems.append(f"row {i}: duplicate id {row['id']}")
        seen.add(row["id"])
        try:
            compiled = re.compile(row["pattern"])
            row["_re"] = compiled
            row["_re_ml"] = (
                re.compile(row["pattern"], compiled.flags | re.M)
                if "\\A" not in row["pattern"] and "\\Z" not in row["pattern"]
                else None
            )
            pat_s = row["pattern"]
            # ASCII-safe bytes prefilter only when raw un-normalized bytes (CRLF, multi-byte UTF-8) cannot diverge.
            if (
                pat_s.isascii()
                and row["_re_ml"] is not None
                and not any(
                    tok in pat_s
                    for tok in ("\\w", "\\W", "\\d", "\\D", "\\s", "\\S", "\\B", "(?u", "^", "$")
                )
                and not re.search(r"(?<!\\)(?:\\\\)*\.", pat_s)
                and not ("[^" in pat_s and "{" in pat_s)
            ):
                row["_re_b"] = re.compile(pat_s.encode("ascii"), (compiled.flags & ~re.U) | re.M)
            else:
                row["_re_b"] = None
        except re.error as e:
            problems.append(f"{row['id']}: bad pattern: {e}")
    return rows, problems


def tracked(root, paths):
    out = subprocess.run(
        ["git", "-C", root, "ls-files", "-z", "--", *paths],
        capture_output=True,
        check=True,
        timeout=60,
    )
    return [p for p in out.stdout.decode().split("\0") if p and p.endswith(TEXT_EXT) and not SKIP.search(p)]


def _line_hits(rel, text, pat):
    found = []
    for n, line in enumerate(io.StringIO(text), 1):
        if pat.search(line):
            found.append((rel, n, line.strip()[:160]))
    return found


def hits(root, row):
    found = []
    pat = row["_re"]
    pat_ml = row.get("_re_ml")
    pat_b = row.get("_re_b")
    for rel in tracked(root, row["paths"]):
        full = os.path.join(root, rel)
        try:
            with open(full, "rb") as f:
                raw = f.read()
        except FileNotFoundError:  # sparse checkout
            continue
        if pat_b is not None and pat_b.search(raw) is None:
            continue
        text = raw.decode("utf-8", errors="replace")
        if "\r" in text:
            text = text.replace("\r\n", "\n").replace("\r", "\n")
        if pat_ml is not None and pat_ml.search(text) is None:
            continue
        found.extend(_line_hits(rel, text, pat))
    return found


_RU_SCAN_CTX = None


def _scan_removed_ui_chunk(items):
    root, active_rows, group_combined = _RU_SCAN_CTX
    out = []
    for rel, row_idxs in items:
        try:
            with open(os.path.join(root, rel), "rb") as f:
                raw = f.read()
        except FileNotFoundError:  # sparse checkout
            continue
        combined_b = group_combined[row_idxs]
        if combined_b is not None and combined_b.search(raw) is None:
            continue
        text = None
        for idx in row_idxs:
            row = active_rows[idx]
            pat_b = row.get("_re_b")
            if pat_b is not None and pat_b.search(raw) is None:
                continue
            if text is None:
                text = raw.decode("utf-8", errors="replace")
                if "\r" in text:
                    text = text.replace("\r\n", "\n").replace("\r", "\n")
            pat_ml = row.get("_re_ml")
            if pat_ml is not None and pat_ml.search(text) is None:
                continue
            row_id = row["id"]
            for hit in _line_hits(rel, text, row["_re"]):
                out.append((row_id, hit))
    return out


def _batch_hits(root, active_rows):
    """Single git ls-files + single binary read per file across all active rows."""
    if not active_rows:
        return {}
    # Use one git ls-files call over the union of all row paths when every path is a plain path (no git magic).
    all_paths = []
    seen_p = set()
    plain = True
    for row in active_rows:
        for p in row["paths"]:
            if any(ch in p for ch in "*?[:") or p.startswith((":", "./")) or ".." in p.split("/"):
                plain = False
            if p not in seen_p:
                seen_p.add(p)
                all_paths.append(p)
    row_files = []
    if plain:
        union_files = tracked(root, all_paths)
        for row in active_rows:
            norm_prefixes = tuple(p.rstrip("/") for p in row["paths"])
            matched = []
            for rel in union_files:
                for pref in norm_prefixes:
                    if not pref or pref == "." or rel == pref or rel.startswith(pref + "/"):
                        matched.append(rel)
                        break
            row_files.append(matched)
    else:
        t_cache = {}
        for row in active_rows:
            key = tuple(row["paths"])
            if key not in t_cache:
                t_cache[key] = tracked(root, row["paths"])
            row_files.append(t_cache[key])

    # Map each unique file to the active row indices that inspect it.
    file_to_rows = {}
    for idx, rels in enumerate(row_files):
        for rel in rels:
            file_to_rows.setdefault(rel, []).append(idx)

    # Build a combined bytes regex per unique row-index group whose rows all have ASCII-safe bytes patterns.
    group_combined = {}
    for row_idxs in file_to_rows.values():
        key = tuple(row_idxs)
        if key in group_combined:
            continue
        if (
            len(key) > 1
            and all(active_rows[i].get("_re_b") is not None for i in key)
            and not any(active_rows[i]["_re"].flags & ~re.U for i in key)
        ):
            try:
                group_combined[key] = re.compile(
                    b"|".join(b"(?:" + active_rows[i]["pattern"].encode("ascii") + b")" for i in key),
                    re.M,
                )
            except re.error:
                group_combined[key] = None
        else:
            group_combined[key] = None

    items = [(rel, tuple(row_idxs)) for rel, row_idxs in file_to_rows.items()]
    global _RU_SCAN_CTX
    prev_ctx = _RU_SCAN_CTX
    _RU_SCAN_CTX = (root, active_rows, group_combined)
    try:
        workers = min(os.cpu_count() or 1, 8)
        if (
            len(items) >= 256
            and workers >= 2
            and threading.active_count() == 1
            and getattr(sys.modules.get(__name__), "_scan_removed_ui_chunk", None) is _scan_removed_ui_chunk
        ):
            step = (len(items) + workers - 1) // workers
            chunks = [items[i:i + step] for i in range(0, len(items), step)]
            try:
                ctx = multiprocessing.get_context("fork")
                with ctx.Pool(processes=workers) as pool:
                    parts = pool.map(_scan_removed_ui_chunk, chunks)
                    pool.close()
                    pool.join()
            except (OSError, ValueError):
                parts = [_scan_removed_ui_chunk(items)]
        else:
            parts = [_scan_removed_ui_chunk(items)]
    finally:
        _RU_SCAN_CTX = prev_ctx

    results = {row["id"]: [] for row in active_rows}
    for part in parts:
        for row_id, hit in part:
            results[row_id].append(hit)
    return results


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--root", default=REPO)
    ap.add_argument("--list", default=None)
    ap.add_argument("--check-row", default=None, help="print one row's hits and exit")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args(argv)
    rows, problems = load(a.list or os.path.join(a.root, LIST))
    for p in problems:
        print(f"::error title=removed-ui list::{p}")
    if problems:
        return 1
    back = []
    active_rows = []
    for row in rows:
        if a.check_row and row["id"] != a.check_row:
            continue
        if row.get("restored"):
            print(f"skip {row['id']}: restored ({row['restored']})")
            continue
        active_rows.append(row)
    checked = len(active_rows)
    found_by_id = _batch_hits(a.root, active_rows)
    for row in active_rows:
        for rel, n, text in found_by_id.get(row["id"], ()):
            back.append({"id": row["id"], "file": rel, "line": n, "text": text})
            print(
                f"::error file={rel},line={n},title=Removed UI is back: {row['id']}::"
                f"{row['what']} was removed on Leo's ask ({row['ask']}, {row['date']}: {row['leo']}) by "
                f"{row['removed_by']}. Remove it again, or add \"restored\": \"Leo, DATE: ...\" to its row in {LIST}."
            )
    if a.json:
        print(json.dumps({"checked": checked, "back": back}))
    elif not back:
        print(f"removed-ui: {checked} removed elements checked, none back")
    return 1 if back else 0


if __name__ == "__main__":
    sys.exit(main())
