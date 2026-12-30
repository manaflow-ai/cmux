import { describe, expect, test } from "bun:test";
import { renderToStaticMarkup } from "react-dom/server";
import { renderInline } from "../src/agent-session/acpmux/conversation/inlineMarkdown";
import { parseMarkdown } from "../src/agent-session/acpmux/conversation/markdownModel";
import {
  needsCodeSpanStandIns,
  PROSE_ANNOTATION,
  PROSE_BACKSLASH,
  PROSE_BACKTICK,
  PROSE_DOT_ALPHA,
  PROSE_HASH,
  PROSE_HEX_SHA,
  PROSE_INLINE_SYNTAX,
  PROSE_LIBFILE,
  PROSE_LONG_TOKEN,
  PROSE_NEWLINE,
  PROSE_RUN_DIGITS,
  PROSE_SCHEME,
  PROSE_SLASH,
  PROSE_TIME,
  scanProseFlags,
} from "../src/agent-session/acpmux/conversation/proseScan";
import { mayHaveTime } from "../src/agent-session/acpmux/conversation/timeHoverModel";
import { codeSpans } from "../src/agent-session/acpmux/slashCommands";
import { commitReferences } from "../src/githubReferences";

describe("proseScan pre-scanner bitmask", () => {
  test("returns 0 for plain prose including colons, hex-like English words, and short tokens", () => {
    expect(scanProseFlags("Note: checked edge cases around folds and queued messages.")).toBe(0);
    expect(scanProseFlags("Todo: run the verification suite before opening the pull request.")).toBe(0);
    expect(scanProseFlags("Tested commit deadbee and facade and 1234567.")).toBe(0);
    expect(scanProseFlags("twentythreecharactertok")).toBe(0);
  });

  test("sets exact flags for each syntax and reference trigger", () => {
    expect(scanProseFlags(':cmux-annotation{index="1"}') & PROSE_ANNOTATION).not.toBe(0);
    expect(scanProseFlags("Note: plain colon") & PROSE_ANNOTATION).toBe(0);
    expect(scanProseFlags("cmux://workspace/ws_1") & (PROSE_SCHEME | PROSE_SLASH)).toBe(PROSE_SCHEME | PROSE_SLASH);
    expect(scanProseFlags("See PR #86000") & PROSE_HASH).not.toBe(0);
    expect(scanProseFlags("commit abc1234 landed") & PROSE_HEX_SHA).not.toBe(0);
    expect(scanProseFlags("commit 000000a landed") & PROSE_HEX_SHA).not.toBe(0);
    expect(scanProseFlags("commit deadbee landed") & PROSE_HEX_SHA).toBe(0);
    expect(scanProseFlags("commit 1234567 landed") & PROSE_HEX_SHA).toBe(0);
    expect(scanProseFlags("run 42709495104 failed") & PROSE_RUN_DIGITS).not.toBe(0);
    expect(scanProseFlags("run 12345678 short") & PROSE_RUN_DIGITS).toBe(0);
    expect(scanProseFlags("file libfile_12345678 here") & PROSE_LIBFILE).not.toBe(0);
    expect(scanProseFlags("edit app.tsx now") & PROSE_DOT_ALPHA).not.toBe(0);
    expect(scanProseFlags("end of sentence. Next") & PROSE_DOT_ALPHA).toBe(0);
    expect(scanProseFlags("twentyfourcharactertoken") & PROSE_LONG_TOKEN).not.toBe(0);
    expect(scanProseFlags("before \uE000time\uE001 after") & PROSE_TIME).not.toBe(0);
    for (const ch of ["`", "*", "~", "_", "[", "\n", "$", "\\", "<"]) {
      expect(scanProseFlags(`a${ch}b`) & PROSE_INLINE_SYNTAX).not.toBe(0);
    }
    expect(scanProseFlags("`x`") & PROSE_BACKTICK).not.toBe(0);
    expect(scanProseFlags("a\\b") & PROSE_BACKSLASH).not.toBe(0);
    expect(scanProseFlags("a\nb") & PROSE_NEWLINE).not.toBe(0);
  });

  test("needsCodeSpanStandIns skips clean single-backtick spans and keeps tricky cases", () => {
    const check = (s: string) => needsCodeSpanStandIns(s, scanProseFlags(s));
    expect(check("Updated `VirtualTranscript.tsx` and `turns.ts`.")).toBe(false);
    expect(check("No backticks at all")).toBe(false);
    expect(check("Unclosed `backtick only")).toBe(false);
    expect(check("Double ``a ` b`` span")).toBe(true);
    expect(check("Tricky `a``b` span")).toBe(true);
    expect(check("Escaped \\`tick\\`")).toBe(true);
    expect(check("Bold **`a*b`** span")).toBe(true);
    expect(check("Link [`a]b`](https://example.com)")).toBe(true);
    expect(check("Multiline `a\nb` span")).toBe(true);
    expect(check("Underscore `foo_bar` span")).toBe(true);
  });
});

describe("renderInline equivalence across fast and full paths", () => {
  const opts = { githubRepository: "manaflow-ai/cmux" } as const;

  test("renders plain prose, bold, italic, strikethrough, and clean code spans accurately", () => {
    const plain = renderInline("Todo: run the verification suite before opening the pull request.", opts);
    expect(plain).toEqual(["Todo: run the verification suite before opening the pull request."]);

    const richHtml = renderToStaticMarkup(
      <>{renderInline("Updated **layout calculation** and verified `rowFrames.tsx` and *nested emphasis*.", opts)}</>,
    );
    expect(richHtml).toContain("<strong>layout calculation</strong>");
    expect(richHtml).toContain("rowFrames.tsx");
    expect(richHtml).toContain("<em>nested emphasis</em>");
  });

  test("handles nested delimiters inside code spans, multi-backticks, and escaped backticks", () => {
    const boldWithStarCode = renderToStaticMarkup(<>{renderInline("**`a*b`** and ~~`c~d`~~", opts)}</>);
    expect(boldWithStarCode).toContain("<strong>");
    expect(boldWithStarCode).toContain("a*b");
    expect(boldWithStarCode).toContain("<del>");
    expect(boldWithStarCode).toContain("c~d");

    const multiTick = renderToStaticMarkup(<>{renderInline("Use ``a ` b`` and `x``y` here", opts)}</>);
    expect(multiTick).toContain("a ` b");
    expect(multiTick).toContain("x``y");

    const linkWithBracketCode = renderToStaticMarkup(<>{renderInline("[`arr[0]`](https://example.com/docs)", opts)}</>);
    expect(linkWithBracketCode).toContain("https://example.com/docs");
    expect(linkWithBracketCode).toContain("arr[0]");
  });

  test("renders GitHub refs, real commit SHAs (not hex-only words), runs, annotations, soft breaks, and time hovers", () => {
    expect(commitReferences("Tested commit deadbee and 1234567", "manaflow-ai/cmux")).toEqual([]);
    const commits = commitReferences("Landed abc1234 and manaflow-ai/cmux@0123456789abcdef", "manaflow-ai/cmux");
    expect(commits.map((c) => c.sha)).toEqual(["abc1234", "0123456789abcdef"]);

    const refHtml = renderToStaticMarkup(
      <>{renderInline("Tested commit deadbee, sha abc1234, PR #86000, and run 42709495104.", opts)}</>,
    );
    expect(refHtml).toContain("https://github.com/manaflow-ai/cmux/commit/abc1234");
    expect(refHtml).toContain("#86000");
    expect(refHtml).toContain("https://github.com/manaflow-ai/cmux/actions/runs/42709495104");
    expect(refHtml).not.toContain("/commit/deadbee");

    const messageAt = Date.UTC(2026, 11, 18, 18, 30, 0);
    const blocks = parseMarkdown("Deploy at 14:30 UTC fixed #86000 and https://example.com/a/b.", { messageAt });
    expect(blocks[0]?.type).toBe("paragraph");
    const timeHtml = renderToStaticMarkup(<>{renderInline((blocks[0] as { text: string }).text, opts)}</>);
    expect(timeHtml).toContain("14:30 UTC");
    expect(timeHtml).toContain("#86000");
    expect(timeHtml).toContain("https://example.com/a/b");

    const longTokenHtml = renderToStaticMarkup(
      <>{renderInline("Token super_long_identifier_with_segments_here stays readable", opts)}</>,
    );
    expect(longTokenHtml).toContain("<wbr/>");

    const annotHtml = renderToStaticMarkup(
      <>{renderInline(':cmux-annotation{index="2"} and `:cmux-annotation{index="3"}`', opts)}</>,
    );
    expect(annotHtml).toContain("Annotation 2");
    expect(annotHtml).toContain("Annotation 3");
  });
});

describe("parseMarkdown, mayHaveTime, and codeSpans fast paths", () => {
  test("mayHaveTime matches regex behavior across positive and negative inputs", () => {
    expect(mayHaveTime("14:30 UTC")).toBe(true);
    expect(mayHaveTime("9am")).toBe(true);
    expect(mayHaveTime("9:30 p.m.")).toBe(true);
    expect(mayHaveTime("2026-12-25T14:30:00Z")).toBe(true);
    expect(mayHaveTime("Note: zero regressions across 200 turns.")).toBe(false);
    expect(mayHaveTime("PR #86000 and 120fps")).toBe(false);
    expect(mayHaveTime("ratio 16:x not a time")).toBe(false);
  });

  test("parseMarkdown handles headings, lists, nested lists, paragraph interruption, and messageAt decoration", () => {
    const md = [
      "### Heading Three",
      "####### Not a heading",
      "",
      "Wrapped ref cmux#",
      "29613 stays one paragraph",
      "29613) does not interrupt",
      "1. interrupts paragraph",
      "",
      "- first item",
      "  - nested child",
      "",
      "  - spaced nested child",
      "- [x] done task",
      "- [ ] open task",
    ].join("\n");
    const blocks = parseMarkdown(md, { messageAt: Date.UTC(2026, 11, 18, 18, 30, 0) });
    expect(blocks[0]).toEqual({ type: "heading", level: 3, text: "Heading Three" });
    expect(blocks[1]).toEqual({ type: "paragraph", text: "####### Not a heading" });
    expect(blocks[2]).toEqual({
      type: "paragraph",
      text: "Wrapped ref cmux#29613 stays one paragraph\n29613) does not interrupt",
    });
    expect(blocks[3]).toEqual({
      type: "list",
      ordered: true,
      start: 1,
      items: [{ text: "interrupts paragraph", children: [] }],
    });
    expect(blocks[4]?.type).toBe("list");
    if (blocks[4]?.type === "list") {
      expect(blocks[4].ordered).toBe(false);
      expect(blocks[4].items).toHaveLength(3);
      expect(blocks[4].items[0]!.children).toHaveLength(1);
      expect(blocks[4].items[1]).toMatchObject({ text: "done task", task: true, checked: true });
      expect(blocks[4].items[2]).toMatchObject({ text: "open task", task: true, checked: false });
    }
  });

  test("codeSpans handles single-line and multi-line inputs identically", () => {
    expect(codeSpans("no ticks")).toEqual([]);
    expect(codeSpans("one `alpha` and two ``beta ` gamma``")).toEqual([
      { start: 4, end: 11, inner: [5, 10], run: 1 },
      { start: 20, end: 36, inner: [22, 34], run: 2 },
    ]);
    expect(codeSpans("unclosed `tick\n\n# heading `here")).toEqual([]);
  });
});
