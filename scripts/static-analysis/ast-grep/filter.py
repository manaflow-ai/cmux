"""Read ast-grep's --json=stream matches on stdin; drop those an escape comment covers; print the report.

A rule's `metadata.escape` (a regex) is the escape its original detector honors: the match is dropped
when its first line, or a comment line of the contiguous block directly above it, has the escape. That
is the originals' rule (check-concurrency.sh `allowed`, lint-connection-lifetimes.py `escaped`), and a
tree rule cannot ask which line a sibling comment sits on.

Usage: python3 -I filter.py REPORT_TXT REPORT_JSON < matches.jsonl   (prints the finding count last)
"""
import collections
import json
import os
import re
import sys

COMMENT = re.compile(r"^\s*(//|/\*|\*|#\[|@)")
lines_of = {}
_escape_cache = {}


def _read_lines_raw_fd(path):
    """Read and split file lines using raw POSIX open/read/close (3 syscalls/file instead of 6)."""
    fd = os.open(path, os.O_RDONLY)
    try:
        chunks = []
        while True:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            chunks.append(chunk)
        data = chunks[0] if len(chunks) == 1 else b"".join(chunks)
        return data.decode("utf-8", errors="replace").split("\n")
    finally:
        os.close(fd)


def escaped(path, line, escape):
    lines = lines_of.get(path)
    if lines is None:
        try:
            lines = _read_lines_raw_fd(path)
        except OSError:
            lines = []
        lines_of[path] = lines
    if line < len(lines) and escape.search(lines[line]):
        return True
    j = line - 1
    while j >= 0 and COMMENT.match(lines[j]):
        if escape.search(lines[j]):
            return True
        j -= 1
    return False


def main(argv=None, stdin=None):
    argv = sys.argv if argv is None else argv
    stdin = sys.stdin if stdin is None else stdin
    kept = []
    escape_cache = _escape_cache
    for raw in stdin:
        if not raw or raw.isspace():
            continue
        m = json.loads(raw)
        meta = m.get("metadata")
        escape = meta.get("escape") if meta else None
        if escape:
            rx = escape_cache.get(escape)
            if rx is None:
                rx = re.compile(escape)
                escape_cache[escape] = rx
            if escaped(m["file"], m["range"]["start"]["line"], rx):
                continue
        kept.append(m)
    kept.sort(key=lambda m: (m["ruleId"], m["file"], m["range"]["start"]["line"]))
    with open(argv[2], "w", encoding="utf-8") as f:
        json.dump(kept, f, indent=1)
    counts = collections.Counter(m["ruleId"] for m in kept)
    out = [f"ast-grep findings: {len(kept)}\n\n== by rule\n"]
    out.extend(f"{n:6d} {rule}\n" for rule, n in sorted(counts.items(), key=lambda kv: -kv[1]))
    current = None
    for m in kept:
        rule_id = m["ruleId"]
        if rule_id != current:
            current = rule_id
            out.append(f"\n== {current}: {m['message']}\n   note: {m.get('note') or ''}\n")
        first = m["lines"].split("\n", 1)[0].strip()
        out.append(f"{m['file']}:{m['range']['start']['line'] + 1}: {first[:160]}\n")
    with open(argv[1], "w", encoding="utf-8") as f:
        f.write("".join(out))
    print(len(kept))


if __name__ == "__main__":
    main()
