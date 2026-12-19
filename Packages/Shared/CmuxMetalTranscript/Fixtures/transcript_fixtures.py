#!/usr/bin/env python3
"""Deterministic agent-chat transcripts for the transcript benches (old React/UIKit views and the Metal view).

One generator, two ports: this file and `Sources/CmuxMetalTranscript/Fixtures/TranscriptFixtures.swift` emit the
same bytes for the same (set, seed, size). `--sha` prints the SHA-256 of a set's JSONL, which the Swift port's
fixture test compares against (`Fixtures/expected-sha256.json`).

Each line is one transcript item:

    {"id": "m000001", "role": "user" | "assistant", "kind": "text" | "thought" | "tool" | "diff" | "image",
     "title": str (tool, diff), "status": "completed" | "failed" (tool, diff), "text": str (markdown or diff),
     "w": int, "h": int (image)}

Sets:
    mixed-N        N items like a long coding chat: prose, lists, inline code, fenced code, tables, tool calls,
                   diffs, thoughts, an image now and then (N = 1000, 10000, 100000, or any number).
    markdown-huge  one assistant message of about SIZE bytes of markdown (default 100 MB).
    diff-huge      one diff tool call of SIZE lines (default 200000).
    code-huge      one assistant message holding one fenced code block of SIZE lines (default 200000).
    stream         the text a streaming bench appends to the newest message, about SIZE bytes (default 200000).

    python3 -I transcript_fixtures.py mixed-10k > mixed-10k.jsonl
    python3 -I transcript_fixtures.py markdown-huge --size 100000000 > md-100mb.jsonl
    python3 -I transcript_fixtures.py --sha mixed-1k
"""

from __future__ import annotations

import argparse
import hashlib
import json
import sys

MASK = (1 << 64) - 1

WORDS = (
    "the agent reads file and then runs tests before it writes a patch for review while the build "
    "finishes on fleet with every check green except one flaky step that retries once more so we "
    "can land change pane scroll view frame layout glyph atlas metal render cache prefix sum height "
    "stream token message transcript selection anchor offset index row block line text code diff"
).split()

CODE = [
    "fn layout(blocks: &[Block], width: f32) -> Vec<Line> {",
    "    let mut lines = Vec::with_capacity(blocks.len() * 4);",
    "    for (index, block) in blocks.iter().enumerate() {",
    "        let height = measure(block, width); // cached per width",
    "        lines.push(Line { index, height, top: 0.0 });",
    "    }",
    "    if lines.is_empty() { return Vec::new(); }",
    '    let label = format!("{} lines", lines.len());',
    "    lines",
    "}",
    "struct Atlas { width: u32, height: u32, shelves: Vec<Shelf> }",
    "const MAX_GLYPHS: usize = 65_536;",
]

LANGS = ["rust", "swift", "ts", "python"]


class Rng:
    """splitmix64: the same sequence in Python and Swift (wrapping 64-bit arithmetic)."""

    def __init__(self, seed: int) -> None:
        self.state = seed & MASK

    def next(self) -> int:
        self.state = (self.state + 0x9E3779B97F4A7C15) & MASK
        z = self.state
        z = ((z ^ (z >> 30)) * 0xBF58476D1CE4E5B9) & MASK
        z = ((z ^ (z >> 27)) * 0x94D049BB133111EB) & MASK
        return z ^ (z >> 31)

    def below(self, n: int) -> int:
        return self.next() % n


def sentence(rng: Rng) -> str:
    count = 6 + rng.below(14)
    words = [WORDS[rng.below(len(WORDS))] for _ in range(count)]
    style = rng.below(10)
    if style == 0:
        words[1] = "`" + words[1] + "`"
    elif style == 1:
        words[2] = "**" + words[2] + "**"
    elif style == 2:
        words[0] = "[" + words[0] + "](https://cmux.dev/" + words[0] + ")"
    text = " ".join(words)
    return text[0].upper() + text[1:] + "."


def paragraph(rng: Rng) -> str:
    return " ".join(sentence(rng) for _ in range(1 + rng.below(4)))


def code_block(rng: Rng, lines: int) -> str:
    lang = LANGS[rng.below(len(LANGS))]
    start = rng.below(len(CODE))
    body = "\n".join(CODE[(start + i) % len(CODE)] for i in range(lines))
    return "```" + lang + "\n" + body + "\n```"


def table(rng: Rng) -> str:
    rows = ["| step | ms | state |", "| --- | ---: | --- |"]
    for i in range(2 + rng.below(5)):
        rows.append("| " + WORDS[rng.below(len(WORDS))] + " | " + str(rng.below(5000)) + " | ok |")
    return "\n".join(rows)


def bullet_list(rng: Rng) -> str:
    return "\n".join("- " + sentence(rng) for _ in range(2 + rng.below(5)))


def assistant_markdown(rng: Rng) -> str:
    parts = []
    for _ in range(1 + rng.below(4)):
        kind = rng.below(10)
        if kind < 5:
            parts.append(paragraph(rng))
        elif kind < 7:
            parts.append(bullet_list(rng))
        elif kind < 9:
            parts.append(code_block(rng, 3 + rng.below(18)))
        else:
            parts.append(table(rng))
    if rng.below(6) == 0:
        parts.insert(0, "## " + sentence(rng).rstrip("."))
    return "\n\n".join(parts)


def diff_text(rng: Rng, lines: int) -> str:
    out = ["--- a/src/transcript/layout.rs", "+++ b/src/transcript/layout.rs"]
    line = 1 + rng.below(400)
    emitted = 0
    while emitted < lines:
        hunk = min(lines - emitted, 6 + rng.below(20))
        out.append("@@ -" + str(line) + "," + str(hunk) + " +" + str(line) + "," + str(hunk) + " @@")
        for _ in range(hunk):
            mark = " +-"[rng.below(3)]
            out.append(mark + CODE[rng.below(len(CODE))])
        emitted += hunk
        line += hunk + rng.below(40)
    return "\n".join(out)


def item_id(index: int) -> str:
    return "m" + str(index).zfill(6)


def mixed(count: int, seed: int):
    rng = Rng(seed)
    for index in range(count):
        if index % 2 == 0:
            yield {"id": item_id(index), "role": "user", "kind": "text", "text": paragraph(rng)}
            continue
        pick = rng.below(20)
        if pick < 12:
            yield {"id": item_id(index), "role": "assistant", "kind": "text", "text": assistant_markdown(rng)}
        elif pick < 15:
            title = "Run `cargo test -p " + WORDS[rng.below(len(WORDS))] + "`"
            status = "failed" if rng.below(8) == 0 else "completed"
            yield {"id": item_id(index), "role": "assistant", "kind": "tool", "title": title, "status": status,
                   "text": "\n".join(CODE[rng.below(len(CODE))] for _ in range(2 + rng.below(8)))}
        elif pick < 18:
            yield {"id": item_id(index), "role": "assistant", "kind": "diff", "title": "Edit layout.rs",
                   "status": "completed", "text": diff_text(rng, 4 + rng.below(30))}
        elif pick < 19:
            yield {"id": item_id(index), "role": "assistant", "kind": "thought", "text": paragraph(rng)}
        else:
            yield {"id": item_id(index), "role": "assistant", "kind": "image", "text": "screenshot.png",
                   "w": 640 + 8 * rng.below(80), "h": 360 + 8 * rng.below(60)}


def markdown_huge(size: int, seed: int):
    rng = Rng(seed)
    parts = []
    total = 0
    while total < size:
        piece = assistant_markdown(rng)
        parts.append(piece)
        total += len(piece) + 2
    yield {"id": item_id(0), "role": "user", "kind": "text", "text": "Paste the whole design doc."}
    yield {"id": item_id(1), "role": "assistant", "kind": "text", "text": "\n\n".join(parts)}


def diff_huge(lines: int, seed: int):
    rng = Rng(seed)
    yield {"id": item_id(0), "role": "user", "kind": "text", "text": "Rewrite the layout module."}
    yield {"id": item_id(1), "role": "assistant", "kind": "diff", "title": "Edit layout.rs", "status": "completed",
           "text": diff_text(rng, lines)}


def code_huge(lines: int, seed: int):
    rng = Rng(seed)
    yield {"id": item_id(0), "role": "user", "kind": "text", "text": "Print the generated file."}
    yield {"id": item_id(1), "role": "assistant", "kind": "text", "text": code_block(rng, lines)}


def stream(size: int, seed: int):
    rng = Rng(seed)
    parts = []
    total = 0
    while total < size:
        piece = assistant_markdown(rng)
        parts.append(piece)
        total += len(piece) + 2
    yield {"id": "stream", "role": "assistant", "kind": "text", "text": "\n\n".join(parts)}


def items(name: str, seed: int, size: int | None):
    if name.startswith("mixed-"):
        count = name.removeprefix("mixed-").replace("k", "000")
        return mixed(int(count), seed)
    if name == "markdown-huge":
        return markdown_huge(size or 100_000_000, seed)
    if name == "diff-huge":
        return diff_huge(size or 200_000, seed)
    if name == "code-huge":
        return code_huge(size or 200_000, seed)
    if name == "stream":
        return stream(size or 200_000, seed)
    raise SystemExit("unknown set: " + name)


def lines(name: str, seed: int, size: int | None):
    for item in items(name, seed, size):
        yield json.dumps(item, separators=(",", ":"), ensure_ascii=False) + "\n"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("set")
    parser.add_argument("--seed", type=int, default=1)
    parser.add_argument("--size", type=int)
    parser.add_argument("--sha", action="store_true", help="print the JSONL's SHA-256 instead of the JSONL")
    args = parser.parse_args()
    if args.sha:
        digest = hashlib.sha256()
        for line in lines(args.set, args.seed, args.size):
            digest.update(line.encode())
        print(digest.hexdigest())
        return 0
    out = sys.stdout
    for line in lines(args.set, args.seed, args.size):
        out.write(line)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
