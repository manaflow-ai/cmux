// l10n-allow-file: incremental layoutConversation equivalence and perf regression tests.
import { describe, expect, test } from "bun:test";
import { lexer, Tokenizer } from "marked";
import { noteKeptPrefix } from "../src/agent-session/acpmux/conversation/prefixFlatMap";
import {
  LayoutBuffers,
  layoutConversation,
  markdownBlocks,
  measuredText,
  PREPARED_ROWS,
  type AcpmuxRow,
  type PreparedRow,
  type RowHeights,
} from "../src/agent-session/acpmux/model";

const makeRow = (id: string, kind: string, extra: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  version: 1,
  at: 1000,
  ...extra,
});

function expectSameLayout(
  actual: ReturnType<typeof layoutConversation>,
  expected: ReturnType<typeof layoutConversation>,
) {
  expect(actual.totalHeight).toBeCloseTo(expected.totalHeight, 6);
  expect(actual.tailGap ?? 0).toBeCloseTo(expected.tailGap ?? 0, 6);
  expect(actual.restBand ?? 0).toBeCloseTo(expected.restBand ?? 0, 6);
  expect(actual.tops.length).toBe(expected.tops.length);
  for (let i = 0; i < expected.tops.length; i += 1) {
    expect(actual.tops[i]).toBeCloseTo(expected.tops[i]!, 6);
    expect(actual.heights[i]).toBeCloseTo(expected.heights[i]!, 6);
    expect(actual.gaps?.[i]).toBeCloseTo(expected.gaps?.[i] ?? 0, 6);
    expect(actual.marks?.[i]).toBe(expected.marks?.[i]);
  }
}

describe("layoutConversation incremental tail fast path", () => {
  test("streaming tokens (plain prose, intraword underscores, markdown blocks, and replacements) match fresh full layout exactly", () => {
    const baseRows: AcpmuxRow[] = [];
    for (let i = 0; i < 40; i += 1) {
      baseRows.push(makeRow(`u-${i}`, "user", { text: `Question ${i}` }));
      baseRows.push(makeRow(`a-${i}`, "assistant", { text: `Answer ${i} with **bold** and \`code\`.` }));
      baseRows.push(makeRow(`f-${i}`, "turnSummary", { status: "completed", durationMs: 1200 }));
    }

    const cache = new Map<string, PreparedRow>();
    const known: RowHeights = new WeakMap();
    const buffers = new LayoutBuffers();

    let text = "Starting reply with plain_identifier_1";
    let rows: AcpmuxRow[] = [...baseRows, makeRow("live-a", "assistant", { text, streaming: true })];
    let layout = layoutConversation(
      rows,
      760,
      cache,
      undefined,
      known,
      undefined,
      "s1",
      undefined,
      undefined,
      undefined,
      buffers,
    );

    const chunks = [
      " and more plain prose tokens",
      " including snake_case_2 and numbers 42.",
      "\n\n## Section Heading\n\n",
      "Paragraph with **emphasis** and `inline_code` and [link](https://example.com).",
      "\n\n```ts\nconst value = 1;\n```\n\n",
      "Back to plain trailing words after a closed fence",
      " continuing smoothly without markdown triggers",
      "\n\n- bullet one\n- bullet two",
    ];

    for (let step = 0; step < chunks.length; step += 1) {
      text += chunks[step]!;
      const next = rows.slice();
      next[next.length - 1] = makeRow("live-a", "assistant", { version: step + 2, text, streaming: true });
      noteKeptPrefix(next, rows, rows.length - 1, true);
      const updated = layoutConversation(
        next,
        760,
        cache,
        undefined,
        known,
        { rows, layout },
        "s1",
        undefined,
        undefined,
        undefined,
        buffers,
      );
      const fresh = layoutConversation(next, 760, undefined, undefined, undefined, undefined, "s1");
      expectSameLayout(updated, fresh);
      rows = next;
      layout = updated;
    }

    // Non-continuation replacement must reset closed blocks and still match fresh layout.
    const replaced = rows.slice();
    replaced[replaced.length - 1] = makeRow("live-a", "assistant", {
      version: 99,
      text: "Completely replaced reply text.",
      streaming: false,
    });
    noteKeptPrefix(replaced, rows, rows.length - 1, true);
    const updatedReplaced = layoutConversation(
      replaced,
      760,
      cache,
      undefined,
      known,
      { rows, layout },
      "s1",
      undefined,
      undefined,
      undefined,
      buffers,
    );
    const freshReplaced = layoutConversation(replaced, 760, undefined, undefined, undefined, undefined, "s1");
    expectSameLayout(updatedReplaced, freshReplaced);
  });

  test("O(1) tail metadata eliminates repeated backward scans across hidden bookkeeping runs and matches fresh layout on footer transitions", () => {
    let visits = 0;
    const hidden = Array.from({ length: 1_000 }, (_, i): AcpmuxRow => ({
      ...makeRow(`h-${i}`, "user"),
      get incoming(): AcpmuxRow["incoming"] {
        visits += 1;
        return { kind: "hidden" };
      },
    }));
    const answer = makeRow("answer", "assistant", { text: "Completed reply." });
    let rows: AcpmuxRow[] = [answer, ...hidden];
    const known: RowHeights = new WeakMap();
    const buffers = new LayoutBuffers();
    let layout = layoutConversation(
      rows,
      720,
      undefined,
      undefined,
      known,
      undefined,
      "s1",
      undefined,
      undefined,
      undefined,
      buffers,
    );

    // Steady tail updates past 1,000 hidden rows must not re-scan the hidden run.
    visits = 0;
    for (let rev = 2; rev <= 25; rev += 1) {
      const next = rows.slice();
      next[next.length - 1] = { ...makeRow("h-tail", "user", { version: rev }), incoming: { kind: "hidden" } };
      noteKeptPrefix(next, rows, rows.length - 1, true);
      const updated = layoutConversation(
        next,
        720,
        undefined,
        undefined,
        known,
        { rows, layout },
        "s1",
        undefined,
        undefined,
        undefined,
        buffers,
      );
      expect(updated.totalHeight).toBe(layout.totalHeight);
      expect(updated.tailGap).toBe(layout.tailGap);
      expect(updated.restBand).toBe(layout.restBand);
      rows = next;
      layout = updated;
    }
    expect(visits).toBeLessThan(20);

    // Appending an empty overlay footer (0 height, MARK_FOOTER) then a drawn row then removing must match fresh layout.
    const withEmptyFooter = [...rows, makeRow("empty-footer", "turnSummary")];
    noteKeptPrefix(withEmptyFooter, rows, rows.length, true);
    const layoutEmptyFooter = layoutConversation(
      withEmptyFooter,
      720,
      undefined,
      undefined,
      known,
      { rows, layout },
      "s1",
      undefined,
      undefined,
      undefined,
      buffers,
    );
    expectSameLayout(
      layoutEmptyFooter,
      layoutConversation(withEmptyFooter, 720, undefined, undefined, undefined, undefined, "s1"),
    );

    const withPromptAfter = [...withEmptyFooter, makeRow("next-prompt", "user", { text: "Follow-up question" })];
    noteKeptPrefix(withPromptAfter, withEmptyFooter, withEmptyFooter.length, true);
    const layoutPromptAfter = layoutConversation(
      withPromptAfter,
      720,
      undefined,
      undefined,
      known,
      { rows: withEmptyFooter, layout: layoutEmptyFooter },
      "s1",
      undefined,
      undefined,
      undefined,
      buffers,
    );
    expectSameLayout(
      layoutPromptAfter,
      layoutConversation(withPromptAfter, 720, undefined, undefined, undefined, undefined, "s1"),
    );

    // Truncating back to the empty footer preserves hasFooterAfter === true.
    const backToEmptyFooter = withEmptyFooter.slice();
    noteKeptPrefix(backToEmptyFooter, withPromptAfter, withEmptyFooter.length, true);
    const layoutBack = layoutConversation(
      backToEmptyFooter,
      720,
      undefined,
      undefined,
      known,
      { rows: withPromptAfter, layout: layoutPromptAfter },
      "s1",
      undefined,
      undefined,
      undefined,
      buffers,
    );
    expectSameLayout(
      layoutBack,
      layoutConversation(backToEmptyFooter, 720, undefined, undefined, undefined, undefined, "s1"),
    );
  });

  test("resize carry followed by incremental streaming delta stays equivalent to fresh layout", () => {
    const rows: AcpmuxRow[] = Array.from({ length: 120 }, (_, i) =>
      makeRow(`r-${i}`, i % 2 === 0 ? "user" : "assistant", {
        text: `Turn ${i}: ${"some wrapped words ".repeat(1 + (i % 4))}`,
      }),
    );
    const cache = new Map<string, PreparedRow>();
    const known: RowHeights = new WeakMap();
    const buffers = new LayoutBuffers();
    const wide = layoutConversation(
      rows,
      800,
      cache,
      undefined,
      known,
      undefined,
      "s1",
      undefined,
      undefined,
      undefined,
      buffers,
    );
    // Carry layout at new width (near.all) sets drawnTracked = false.
    const carried = layoutConversation(
      rows,
      560,
      cache,
      undefined,
      known,
      undefined,
      "s1",
      undefined,
      { from: 90, to: 120, all: true },
      undefined,
      buffers,
    );
    const next = [...rows, makeRow("r-120", "assistant", { text: "New streamed line.", streaming: true })];
    noteKeptPrefix(next, rows, rows.length, true);
    const afterDelta = layoutConversation(
      next,
      560,
      cache,
      undefined,
      known,
      { rows, layout: carried },
      "s1",
      undefined,
      undefined,
      undefined,
      buffers,
    );
    expect(afterDelta.tops.length).toBe(next.length);
    expect(afterDelta.heights.at(-1)).toBeCloseTo(
      layoutConversation(next, 560, undefined, undefined, undefined, undefined, "s1").heights.at(-1)!,
      6,
    );
    expect(wide.totalHeight).toBeGreaterThan(0);
    expect(cache.size).toBeLessThanOrEqual(PREPARED_ROWS);
  });

  test("markdownBlocks plain-paragraph fast path matches marked.lexer on prose, punctuation, and edge cases", () => {
    const refOpts = { gfm: true, breaks: true, tokenizer: new Tokenizer() };
    const samples = [
      "",
      "   ",
      "Simple streaming paragraph.",
      "   three leading spaces",
      "trailing spaces   ",
      "snake_case_identifier and alpha_1_beta_2",
      "don't can't \"quoted\" (100% + $42 / 7 - 3)",
      "_italic_ and __bold__ and a__b",
      "a_ _b trailing_ _leading",
      "1. ordered item",
      "- unordered item",
      "    four space code",
      "# heading",
      "> quote",
      "```ts\ncode\n```",
      "Check www.example.com and https://example.com and user@example.com",
      "HTML &amp; <span>tag</span> | table | cell",
      "Line one\nLine two",
    ];
    for (const s of samples) {
      const got = markdownBlocks(s);
      const ref = lexer(s, refOpts).filter((t) => t.type !== "space");
      expect(got.length).toBe(ref.length);
      for (let i = 0; i < ref.length; i += 1) {
        expect(got[i]!.type).toBe(ref[i]!.type);
        expect(got[i]!.raw).toBe(ref[i]!.raw);
        const gotText = measuredText(
          "tokens" in got[i]! ? (got[i] as { tokens?: typeof ref }).tokens : undefined,
          "text" in got[i]! ? String((got[i] as { text?: string }).text ?? "") : got[i]!.raw,
        );
        const refText = measuredText(
          "tokens" in ref[i]! ? (ref[i] as { tokens?: typeof ref }).tokens : undefined,
          "text" in ref[i]! ? String((ref[i] as { text?: string }).text ?? "") : ref[i]!.raw,
        );
        expect(gotText).toBe(refText);
      }
    }
  });
});
