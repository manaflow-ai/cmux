import { describe, expect, test } from "bun:test";
import { IncrementalMarkdown } from "./incrementalMarkdown";

// A fling over a long chat mounts each reply it passes; every mount parsed the reply's whole text
// again on the frame that showed it. A finished text parses once.
describe("IncrementalMarkdown whole parses", () => {
  const text = "Answer.\n\n- one\n- two\n\n```ts\nlet x = 1\n```\n\nLast paragraph.";

  test("a row mounted again reads the blocks its text parsed to", () => {
    const first = new IncrementalMarkdown();
    const drawn = first.update(text, { messageAt: 7 });
    expect(first.lastParsedLength).toBeGreaterThan(0);
    const again = new IncrementalMarkdown();
    const redrawn = again.update(text, { messageAt: 7 });
    expect(again.lastParsedLength).toBe(0);
    expect(redrawn.map((entry) => entry.block)).toEqual(drawn.map((entry) => entry.block));
    expect(redrawn.map((entry) => entry.key)).toEqual(drawn.map((entry) => entry.key));
    expect(again.fenceOpen).toBe(first.fenceOpen);
  });

  test("another time stamp or a streaming text parses again", () => {
    new IncrementalMarkdown().update(text, { messageAt: 7 });
    const other = new IncrementalMarkdown();
    other.update(text, { messageAt: 8 });
    expect(other.lastParsedLength).toBeGreaterThan(0);
    const streaming = new IncrementalMarkdown();
    streaming.update(text, { messageAt: 7, streaming: true });
    expect(streaming.lastParsedLength).toBeGreaterThan(0);
  });

  test("a parser restored from a known text goes on as one that parsed it", () => {
    const more = `${text}\n\nA new paragraph.`;
    new IncrementalMarkdown().update(text, { messageAt: 9 });
    const restored = new IncrementalMarkdown();
    restored.update(text, { messageAt: 9 });
    const grown = restored.update(more, { messageAt: 9 });
    const whole = new IncrementalMarkdown().update(more, { messageAt: 10 });
    expect(grown.map((entry) => entry.key)).toEqual(whole.map((entry) => entry.key));
    expect(grown.length).toBe(whole.length);
    // A restored parser's arrays are its own: growing it leaves the known parse as it was.
    expect(new IncrementalMarkdown().update(text, { messageAt: 9 }).length).toBe(grown.length - 1);
  });
});

import { footnoteOrder, type MdBlock, parseMarkdown } from "./markdownModel";
import { ReplyScan } from "./replyScan";
import { replyFolders } from "../chips/replyFolders";
import { safeTail } from "./safeTail";

describe("IncrementalMarkdown streaming O(1) tail equivalence", () => {
  const messageAt = 1_700_000_000_000;

  const fixtures: { name: string; text: string }[] = [
    {
      name: "open and closed code fences with nested ticks and blank lines",
      text: [
        "Intro paragraph.",
        "",
        "```typescript",
        "export function add(a: number, b: number): number {",
        "  const msg = `sum=${a + b}`;",
        "",
        "  return a + b;",
        "}",
        "```",
        "",
        "````md",
        "```js",
        "const nested = true;",
        "```",
        "````",
        "",
        "After fences.",
      ].join("\n"),
    },
    {
      name: "tight, loose, numbered, nested, and task lists with timestamps",
      text: [
        "Summary of changes:",
        "- [x] First task at 12:30 UTC in `src/a/one.ts`",
        "  - Nested bullet with **bold** and *italic*",
        "  - Second nested item",
        "- [ ] Second task at 14:45 UTC with [link](docs/guide.md)",
        "",
        "- Third loose item after single blank line",
        "",
        "",
        "5. Ordered list starting at five",
        "6. Next ordered item with `inline_code`",
        "7. Third ordered item",
        "### Heading right after list",
        "Paragraph right after heading.",
      ].join("\n"),
    },
    {
      name: "GFM table with alignments, escaped pipes, timestamps, and trailing paragraph",
      text: [
        "Results:",
        "",
        "| File | Time | Notes |",
        "| :--- | :---: | ---: |",
        "| `src/foo.ts` | 09:15 UTC | a \\| b |",
        "| `src/bar.ts` | 10:30 UTC | **ok** |",
        "| `src/baz.ts` | 11:45 UTC | [pr](https://example.com/1) |",
        "### Heading | with pipe right after table",
        "",
        "Final paragraph.",
      ].join("\n"),
    },
    {
      name: "tight blocks, display math, footnotes, and inline code",
      text: [
        "### First heading",
        "Paragraph with inline math $x^2 + y^2$ and ref[^a].",
        "```python",
        'print("### not a heading")',
        "```",
        "### Second heading",
        "$$",
        "### not a heading inside display math",
        "\\sum_{i=1}^n i = \\frac{n(n+1)}{2}",
        "$$",
        "\\[",
        "a + b = c",
        "\\]",
        "After math[^b].",
        "",
        "[^a]: First note.",
        "[^b]: Second note.",
      ].join("\n"),
    },
    {
      name: "unpaired bold and backtick parity across list items and table rows",
      text: [
        "- item with **unclosed bold",
        "- next item closes** it",
        "- item with `unclosed tick",
        "- next item closes` it",
        "",
        "| A | B |",
        "| --- | --- |",
        "| **open | row1 |",
        "| close** | row2 |",
      ].join("\n"),
    },
    {
      name: "CRLF line endings across fences, lists, and tables",
      text: [
        "Heading\r\n",
        "```ts\r\nconst x = 1;\r\n```\r\n",
        "- item 1\r\n- item 2\r\n- item 3\r\n",
        "| A | B |\r\n| --- | --- |\r\n| 1 | 2 |\r\n| 3 | 4 |\r\n",
      ].join(""),
    },
  ];

  for (const { name, text } of fixtures) {
    test(`exact character-by-character equivalence (non-streaming & ReplyScan): ${name}`, () => {
      const parser = new IncrementalMarkdown();
      const scan = new ReplyScan();
      for (let end = 0; end <= text.length; end += 1) {
        const prefix = text.slice(0, end);
        const blocks = parser.update(prefix, { streaming: false, messageAt }).map((entry) => entry.block);
        expect([end, blocks]).toEqual([end, parseMarkdown(prefix, { messageAt })]);
        const scanned = scan.read(prefix, parser.closedState);
        expect([end, scanned.noteIds]).toEqual([end, footnoteOrder(prefix).join(" ")]);
        expect([end, scanned.folderKey]).toEqual([end, replyFolders(prefix).join("\n")]);
      }
    });

    test(`exact chunk-by-chunk streaming equivalence: ${name}`, () => {
      const parser = new IncrementalMarkdown();
      const scan = new ReplyScan();
      for (const step of [1, 7, 23]) {
        for (let end = step; end < text.length; end += step) {
          const prefix = text.slice(0, end);
          parser.advance(prefix, { streaming: true, messageAt });
          const scanned = scan.read(prefix, parser.closedState);
          expect(scanned.noteIds).toBe(footnoteOrder(prefix).join(" "));
          expect(scanned.folderKey).toBe(replyFolders(prefix).join("\n"));
          // Every streaming prefix with no dangling bold/backtick across a tight boundary must
          // match parseMarkdown(safeTail(...)) on the active tail and parseMarkdown on closed blocks.
          const closed = parser.closedBlocks.map((entry) => entry.block);
          const closedEnd = parser.closedState.end;
          if (closedEnd > 0) {
            expect(closed).toEqual(parseMarkdown(prefix.slice(0, closedEnd), { messageAt }));
          }
          const tail = parser.tailBlocks.map((entry) => entry.block);
          expect(tail).toEqual(parseMarkdown(safeTail(prefix.slice(closedEnd)), { messageAt }));
        }
        const finalBlocks = parser.update(text, { streaming: false, messageAt }).map((entry) => entry.block);
        expect(finalBlocks).toEqual(parseMarkdown(text, { messageAt }));
      }
    });
  }

  test("mid-stream edits, truncation, and replacement match full parse identically", () => {
    const parser = new IncrementalMarkdown();
    const scan = new ReplyScan();
    const v1 = ["Intro /repo/a/one.ts[^a]\n\n", "- item 1\n- item 2\n- item 3\n"].join("");
    parser.advance(v1, { streaming: true, messageAt });
    scan.read(v1, parser.closedState);

    // Edit inside the tail list (prefix before closedEnd unchanged).
    const v2 = "Intro /repo/a/one.ts[^a]\n\n- item 1\n- edited item 2\n- item 3\n- item 4\n";
    expect(parser.update(v2, { streaming: false, messageAt }).map((e) => e.block)).toEqual(
      parseMarkdown(v2, { messageAt }),
    );
    const s2 = scan.read(v2, parser.closedState);
    expect(s2.folderKey).toBe(replyFolders(v2).join("\n"));
    expect(s2.noteIds).toBe(footnoteOrder(v2).join(" "));

    // Edit inside the closed prefix (forces full reset).
    const v3 = "Replaced /repo/b/two.ts[^b]\n\n| A | B |\n| --- | --- |\n| 1 | 2 |\n";
    expect(parser.update(v3, { streaming: false, messageAt }).map((e) => e.block)).toEqual(
      parseMarkdown(v3, { messageAt }),
    );
    const s3 = scan.read(v3, parser.closedState);
    expect(s3.folderKey).toBe(replyFolders(v3).join("\n"));
    expect(s3.noteIds).toBe(footnoteOrder(v3).join(" "));
  });

  test("streaming large code fences, lists, tables, and tight blocks stays O(M) not O(M^2)", () => {
    const cases: { name: string; text: string }[] = [
      {
        name: "open-code-fence",
        text: `Intro.\n\n\`\`\`ts\n${Array.from({ length: 250 }, (_, i) => `const v_${i} = compute(${i});`).join("\n")}\n\`\`\`\n\nDone.`,
      },
      {
        name: "long-list",
        text: `Changes:\n${Array.from({ length: 180 }, (_, i) => `- Item ${i}: updated \`src/mod_${i}.ts\` at 12:30 UTC`).join("\n")}`,
      },
      {
        name: "long-table",
        text: `Table:\n\n| File | Value |\n| --- | ---: |\n${Array.from({ length: 180 }, (_, i) => `| \`src/f_${i}.ts\` | ${i} |`).join("\n")}`,
      },
      {
        name: "tight-blocks",
        text: Array.from(
          { length: 80 },
          (_, i) => `### Heading ${i}\nParagraph ${i} referencing \`src/p_${i}.ts\`.\n- a\n- b`,
        ).join("\n"),
      },
    ];

    for (const { name, text } of cases) {
      const parser = new IncrementalMarkdown();
      const scan = new ReplyScan();
      const step = Math.max(1, Math.ceil(text.length / 400));
      let parsedChars = 0;
      let scannedChars = 0;
      for (let end = step; end < text.length; end += step) {
        const prefix = text.slice(0, end);
        parser.advance(prefix, { streaming: true, messageAt });
        scan.read(prefix, parser.closedState);
        parsedChars += parser.lastParsedLength;
        scannedChars += scan.lastReadLength;
      }
      const finalBlocks = parser.update(text, { streaming: false, messageAt }).map((e) => e.block);
      expect([name, finalBlocks]).toEqual([name, parseMarkdown(text, { messageAt })]);
      // Quadratic re-parsing would exceed 150x text.length; incremental stays < 12x text.length.
      expect(parsedChars).toBeLessThan(text.length * 12);
      expect(scannedChars).toBeLessThan(text.length * 12);
    }
  });

  test("preserves tail block object identity on mid-row table deltas and held fence tails", () => {
    const parser = new IncrementalMarkdown();
    const baseTable = "Header:\n\n| A | B |\n| --- | --- |\n| 1 | 2 |\n";
    parser.advance(baseTable, { streaming: true });
    const blockAfterRow1 = parser.tailBlocks[0];
    // Partial next row is held back by safeTail: exact same KeyedBlock reference is reused.
    parser.advance(`${baseTable}| 3`, { streaming: true });
    expect(parser.tailBlocks[0]).toBe(blockAfterRow1);
    parser.advance(`${baseTable}| 3 | 4`, { streaming: true });
    expect(parser.tailBlocks[0]).toBe(blockAfterRow1);
    // Completing the row updates the block once.
    parser.advance(`${baseTable}| 3 | 4 |\n`, { streaming: true });
    expect(parser.tailBlocks[0]).not.toBe(blockAfterRow1);
    expect(parser.tailBlocks[0]?.block).toEqual({
      type: "table",
      align: [null, null],
      header: ["A", "B"],
      rows: [
        ["1", "2"],
        ["3", "4"],
      ],
    });

    const fenceParser = new IncrementalMarkdown();
    const baseFence = "```ts\nconst a = 1;\n";
    fenceParser.advance(baseFence, { streaming: true });
    const blockBeforeCloser = fenceParser.tailBlocks[0];
    // Partial closer backticks are held back: exact same KeyedBlock reference is reused.
    fenceParser.advance(`${baseFence}\``, { streaming: true });
    expect(fenceParser.tailBlocks[0]).toBe(blockBeforeCloser);
    fenceParser.advance(`${baseFence}\`\``, { streaming: true });
    expect(fenceParser.tailBlocks[0]).toBe(blockBeforeCloser);
  });
});

// Review of the O(1) tail (#84152): each input below drew differently from the parser before it.
describe("IncrementalMarkdown streaming tail regressions", () => {
  const blocksOf = (parser: IncrementalMarkdown) => [...parser.closedBlocks, ...parser.tailBlocks].map((e) => e.block);

  test("a closed fence and the next one stay two code blocks across a line with a pipe", () => {
    const text =
      "Install:\n\n```bash\nnpm i\n```\nThen filter with `cat log | grep err`:\n```bash\ncat log | grep err\ntail -f log";
    const want: MdBlock[] = [
      { type: "paragraph", text: "Install:" },
      { type: "code", lang: "bash", code: "npm i" },
      { type: "paragraph", text: "Then filter with `cat log | grep err`:" },
      { type: "code", lang: "bash", code: "cat log | grep err\ntail -f log", open: true },
    ];
    const parser = new IncrementalMarkdown();
    for (let end = 1; end <= text.length; end += 1)
      parser.advance(text.slice(0, end), { streaming: true, messageAt: 1 });
    expect(blocksOf(parser)).toEqual(want);
    parser.advance(text, { streaming: false, messageAt: 1 });
    expect(blocksOf(parser)).toEqual(parseMarkdown(text, { messageAt: 1 }));
  });

  test("one delta that closes a fence and opens the next keeps them apart", () => {
    const first = "Run:\n```sh\nmake\n";
    const text = `${first}\`\`\`\nThen | check:\n  \`\`\`ts\nlet x = 1\n`;
    const parser = new IncrementalMarkdown();
    parser.advance(first, { streaming: true, messageAt: 1 });
    parser.advance(text, { streaming: true, messageAt: 1 });
    const fresh = new IncrementalMarkdown();
    fresh.advance(text, { streaming: true, messageAt: 1 });
    const want: MdBlock[] = [
      { type: "paragraph", text: "Run:" },
      { type: "code", lang: "sh", code: "make" },
      { type: "paragraph", text: "Then | check:" },
      { type: "code", lang: "ts", code: "let x = 1", open: true },
    ];
    expect(blocksOf(parser)).toEqual(want);
    expect(blocksOf(fresh)).toEqual(want);
    parser.advance(text, { streaming: false, messageAt: 1 });
    expect(blocksOf(parser)).toEqual(parseMarkdown(text, { messageAt: 1 }));
  });

  test("a fence line inside a closed $$ display holds the tail as it did before", () => {
    // The fence line counts as a fence for the half-written tail, so the frame draws the equation.
    expect(safeTail("$$\nbold** *it* tick`\n```\n$$")).toBe("$$\nbold** *it* tick`\n```\n$$");
    const parser = new IncrementalMarkdown();
    parser.advance("$$\nbold** *it* tick`\n```\n$$", { streaming: true, messageAt: 1 });
    expect(blocksOf(parser)).toEqual([{ type: "math", tex: "bold** *it* tick`\n```" }]);
    const rule = "| **bold bold** |\n| ---: |\n\n$$\n[^n1] `tick\n```\n$$\n\n\n***";
    const rows = new IncrementalMarkdown();
    rows.advance(rule, { streaming: true, messageAt: 1 });
    expect(blocksOf(rows).at(-1)).toEqual({ type: "hr" });
  });
});
