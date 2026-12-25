// l10n-allow-file: synthetic prompt fixtures, not shipped UI.
import { afterEach, expect, spyOn, test } from "bun:test";
import * as marked from "marked";
import { currentChatMetrics, setChatDisplay } from "./chatDisplay";
import { COLLAPSED_PROMPT_LINES, PROMPT_MORE_HEIGHT } from "./conversation/promptCollapse";
import { layoutConversation, type AcpmuxRow, type PreparedRow } from "./model";

const text = "Describe this synthetic onboarding fixture";
const long = "A long ordinary prompt about a session and its next sensible step. ".repeat(8).trim();
const unicode = "Réponds en français et explique la prochaine étape.";
const prompt = (value: string, extra: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id: "prompt",
  version: 1,
  at: 0,
  kind: "user",
  text: value,
  ...extra,
});
const height = (row: AcpmuxRow, width: number) => layoutConversation([row], width).heights[0];
/// Whether the row took the plain prompt path (literal spans, no Markdown): only it keeps a plainHeight.
const tookPlainPath = (row: AcpmuxRow, width: number) => {
  const cache = new Map<string, PreparedRow>();
  layoutConversation([row], width, cache);
  return cache.get(row.id)?.plainHeight !== undefined;
};

afterEach(() => setChatDisplay({}));

// First-layout estimates include text wrapping and collapse controls. Codex keeps 10px of
// block padding on each side of the bubble, including when the reading font changes.
// Meta controls and the outer gaps belong to the virtual stack, not this content height.
const FOLDED = -1;
const folded = () => {
  const { lineHeight } = currentChatMetrics();
  return 20 + COLLAPSED_PROMPT_LINES * lineHeight + PROMPT_MORE_HEIGHT;
};
for (const [font, expected] of [
  [
    14,
    [
      [65.5, FOLDED, 88.25],
      [42.75, 247.5, 42.75],
      [42.75, 133.75, 42.75],
    ],
  ],
  [
    20,
    [
      // Since #75544 replaced pretext's glyph widths with the character-count estimate (model.ts
      // textHeight), a character is wider at a larger font (FALLBACK_CHAR_WIDTH scaled by the line
      // height), so at font 20 each prompt estimates a line or more past what pretext measured.
      // TanStack Virtual measures the drawn row: only the first placement uses these.
      [117.5, FOLDED, 150],
      [85, 507.5, 85],
      [52.5, 280, 52.5],
    ],
  ],
] as const) {
  test(`plain prompt estimates keep wrapping and collapse geometry at font ${font}`, () => {
    setChatDisplay({ "agentPane.display.font.size": font });
    [320, 720, 1400].forEach((width, index) => {
      [text, long, unicode].forEach((value, sample) => {
        const want = expected[index]![sample]!;
        expect(height(prompt(value), width)).toBeCloseTo(want === FOLDED ? folded() : want, 5);
      });
    });
  });
}

test("a cold plain user prompt is placed without initializing the Markdown parser", () => {
  const lexer = spyOn(marked, "lexer");
  try {
    for (const width of [320, 720, 1400]) expect(tookPlainPath(prompt(text), width)).toBe(true);
    expect(lexer).not.toHaveBeenCalled();
  } finally {
    lexer.mockRestore();
  }
});

test("Markdown-looking, multiline, attachment and Chief paths retain their parser", () => {
  const lexer = spyOn(marked, "lexer");
  try {
    // Markdown-looking text reaches marked.lexer. Plain text on a Chief or attachment row takes the
    // Markdown path too, but since #84289 markdownBlocks reads a plain single paragraph without the
    // lexer (the same tokens), so those rows prove their path by the plain prompt's cache entry they lack.
    const plainText = [
      prompt("A plain question", { from: "chief" }),
      prompt(text, { images: [{ id: "image", mimeType: "image/png" }] }),
      prompt(text, { retryAttachments: [{ id: "file", name: "note.txt", mimeType: "text/plain", size: 12 }] as never }),
    ];
    for (const row of plainText) expect(tookPlainPath(row, 720)).toBe(false);
    // All Markdown-looking prompts still take the Markdown estimator path (`tookPlainPath === false`),
    // while constructs outside fastMarkdownBlocks fall back to marked.lexer directly.
    const fastMarkdownRows = [
      prompt("---"),
      prompt("----"),
      prompt("--- ---"),
      prompt("1. ordered item"),
      prompt("**bold** and `code`"),
      prompt("First paragraph\n\nSecond paragraph"),
      prompt("A [link](https://example.com)"),
    ];
    for (const row of fastMarkdownRows) {
      expect(tookPlainPath(row, 720)).toBe(false);
    }
    const markedFallbackRows = [prompt("> quoted passage"), prompt("A &amp; B")];
    for (const row of markedFallbackRows) {
      lexer.mockClear();
      expect(tookPlainPath(row, 720)).toBe(false);
      expect(lexer).toHaveBeenCalled();
    }
  } finally {
    lexer.mockRestore();
  }
});

test("thematic breaks keep the same padding at different reading sizes", () => {
  for (const font of [14, 20, 28]) {
    setChatDisplay({ "agentPane.display.font.size": font });
    for (const text of ["---", "----", "--- ---"]) expect(height(prompt(text), 720)).toBe(22);
  }
});

test("a large reading font retains the bubble padding before measurement", () => {
  setChatDisplay({ "agentPane.display.font.size": 28 });
  expect(height(prompt("Short"), 720)).toBeCloseTo(65.5, 5);
});

test("plain height follows width and font changes without stale placement", () => {
  const cache = new Map();
  const row = prompt(long);
  const estimate = (width: number) => layoutConversation([row], width, cache).heights[0]!;
  setChatDisplay({ "agentPane.display.font.size": 14 });
  const narrow = estimate(320);
  const wide = estimate(1400);
  expect(wide).toBeLessThan(narrow);
  setChatDisplay({ "agentPane.display.font.size": 20 });
  const larger = estimate(1400);
  expect(larger).toBeGreaterThan(wide);
  // A repeated layout at the same metrics remains stable for the rows below it.
  expect(estimate(1400)).toBe(larger);
});

// Leo, 2026-11-22: "The fucsking collapsing of the composer / it takes too long". A
// prompt sent from a draft of thousands of lines is shut on its fold: its estimate is the fold's,
// read from its head, never a lex and layout of every line in the send's own task.
test("a long prompt shut on its fold lexes and measures only its head, at the fold's height", () => {
  const lines = (count: number) =>
    Array.from({ length: count }, (_, index) => `Line ${index + 1} of the draft, a few more words here`).join("\n\n");
  const lexer = spyOn(marked, "lexer");
  try {
    for (const count of [300, 2000]) {
      const value = lines(count);
      for (const width of [320, 720, 1400]) {
        lexer.mockClear();
        expect(height(prompt(value, { id: `long-${count}-${width}` }), width)).toBeCloseTo(folded(), 5);
        const lexed = lexer.mock.calls.reduce((sum, [source]) => sum + String(source).length, 0);
        expect(lexed).toBeLessThan(5_000);
      }
    }
    // One long line, no Markdown: the plain path measures its head too.
    const block = Array.from({ length: 2000 }, (_, index) => `word${index} of the long block`).join(" ");
    for (const width of [320, 720, 1400]) expect(height(prompt(block), width)).toBeCloseTo(folded(), 5);
  } finally {
    lexer.mockRestore();
  }
});
