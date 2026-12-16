// l10n-allow-file: differential equivalence and O(N^2) worst-case cliff verification for inlineParts.
import { describe, expect, test } from "bun:test";
import { inlineParts, type InlinePart } from "../src/agent-session/acpmux/conversation/inlineThoughts";

const NAMES = "think|thinking|thought|reasoning";
const REF_OPEN = new RegExp(`^ {0,3}<(${NAMES})>`, "i");
const REF_OPEN_ALONE = new RegExp(`^ {0,3}<(${NAMES})>[ \t]*\r?\n?$`, "i");
const REF_ORPHAN_CLOSE = new RegExp(`^ {0,3}</(${NAMES})>[ \t]*\r?\n?$`, "i");
const REF_FENCE = /^ {0,3}(`{3,}|~{3,})(.*)$/;
const REF_BLANK = /^[ \t]*\r?\n?$/;

function refCloseOf(text: string, from: number, name: string): { at: number; end: number } | undefined {
  const tags = new RegExp(`<(/?)${name}>`, "gi");
  tags.lastIndex = from;
  let depth = 1;
  for (let tag = tags.exec(text); tag; tag = tags.exec(text)) {
    depth += tag[1] ? -1 : 1;
    if (depth === 0) return { at: tag.index, end: tag.index + tag[0].length };
  }
  return undefined;
}

/// Pure original `inlineParts` algorithm used as the differential oracle.
function referenceInlineParts(text: string): InlinePart[] | undefined {
  if (!text.includes("<")) return undefined;
  const parts: InlinePart[] = [];
  const push = (thought: boolean, part: string) => {
    if (!part) return;
    const last = parts.at(-1);
    if (last && last.thought === thought) last.text += part;
    else parts.push({ thought, text: part });
  };
  let fence: { char: string; length: number } | undefined;
  let at = 0;
  let from = 0;
  let found = false;
  const opensHere = () => !text.slice(from, at).trim() && (found || from === 0);
  while (at < text.length) {
    const end = text.indexOf("\n", at);
    const lineEnd = end < 0 ? text.length : end + 1;
    const line = text.slice(at, lineEnd);
    const fenced = REF_FENCE.exec(line.replace(/\r?\n$/, ""));
    if (fenced) {
      const run = fenced[1]!;
      if (fence === undefined) fence = { char: run[0]!, length: run.length };
      else if (run[0] === fence.char && run.length >= fence.length && !fenced[2]!.trim()) fence = undefined;
      at = lineEnd;
      continue;
    }
    if (fence !== undefined) {
      at = lineEnd;
      continue;
    }
    if (!found && REF_ORPHAN_CLOSE.test(line) && text.slice(0, at).trim()) {
      const next = text.indexOf("\n", lineEnd);
      const following = text.slice(lineEnd, next < 0 ? text.length : next + 1);
      if (REF_BLANK.test(following)) {
        push(true, text.slice(from, at));
        found = true;
        at = from = lineEnd;
        continue;
      }
    }
    const open = REF_OPEN.exec(line);
    if (!open || !(REF_OPEN_ALONE.test(line) || opensHere())) {
      at = lineEnd;
      continue;
    }
    found = true;
    push(false, text.slice(from, at));
    const bodyStart = at + open[0].length;
    const close = refCloseOf(text, bodyStart, open[1]!);
    if (!close) {
      push(true, text.slice(bodyStart));
      from = at = text.length;
      break;
    }
    push(true, text.slice(bodyStart, close.at));
    at = from = close.end;
  }
  if (!found) return undefined;
  push(false, text.slice(from));
  return parts
    .map((part) => ({
      thought: part.thought,
      text: part.thought ? part.text.trim() : part.text.replace(/^(?:[ \t]*\r?\n)+/, ""),
    }))
    .filter((part) => part.text.trim());
}

function splitMix32(seed: number) {
  let s = seed >>> 0;
  return () => {
    s = (s + 0x9e3779b9) >>> 0;
    let z = s;
    z = Math.imul(z ^ (z >>> 16), 0x85ebca6b) >>> 0;
    z = Math.imul(z ^ (z >>> 13), 0xc2b2ae35) >>> 0;
    return ((z ^ (z >>> 16)) >>> 0) / 0x1_0000_0000;
  };
}

describe("inlineParts differential equivalence and O(N) worst-case cliff fix", () => {
  test("matches original reference parser on 500 seeded random inputs including fences, CRLF, nested tags, and orphan closes", () => {
    const rand = splitMix32(0x77aa5511);
    const fragments = [
      "",
      "   ",
      "\u2003\u3000",
      "plain prose line",
      "const xs: Array<number> = [];",
      "<think>",
      "  <think>  ",
      "<think>inline thought body",
      "   <THINK>UPPERCASE",
      "<thought>summary",
      "<thinking>",
      "<reasoning>step 1",
      "</think>",
      "  </think>  ",
      "</thought>",
      "</thinking>",
      "</reasoning>",
      "<think>nested <think>inner</think> outer</think> trailing text",
      "```ts",
      "```",
      "~~~md",
      "~~~",
      "    <think>indented four spaces",
      "<div>html</div>",
    ];
    for (let i = 0; i < 500; i += 1) {
      const lineCount = 1 + Math.floor(rand() * 22);
      const lines: string[] = [];
      for (let l = 0; l < lineCount; l += 1) {
        lines.push(fragments[Math.floor(rand() * fragments.length)]!);
      }
      const sep = rand() < 0.25 ? "\r\n" : "\n";
      const input = lines.join(sep);
      expect(inlineParts(input)).toEqual(referenceInlineParts(input));
    }
  });

  test("eliminates O(N^2) worst-case cliff on repeated inline <think> lines, orphan </think> lines, and 20k-line code replies", () => {
    const repeatedInlineOpen = (lines: number) =>
      `Prose intro.\n${Array.from({ length: lines }, (_, i) => `<think> inline text on line ${i}`).join("\n")}`;
    const repeatedOrphanClose = (lines: number) =>
      `Intro line.\n${Array.from({ length: lines }, (_, i) => `</think>\nnon-blank line ${i}`).join("\n")}`;
    const longTsCode = (lines: number) =>
      Array.from({ length: lines }, (_, i) => `const value${i}: Map<string, number> = new Map();`).join("\n");

    // Equivalence check on medium adversarial inputs.
    for (const sample of [repeatedInlineOpen(400), repeatedOrphanClose(400), longTsCode(400)]) {
      expect(inlineParts(sample)).toEqual(referenceInlineParts(sample));
    }

    const measure = (fn: () => void) => {
      fn(); // warmup
      const samples: number[] = [];
      for (let i = 0; i < 3; i += 1) {
        const t0 = performance.now();
        fn();
        samples.push(performance.now() - t0);
      }
      samples.sort((a, b) => a - b);
      return samples[1]!;
    };

    // Compare BEFORE (reference) vs AFTER (candidate) on 3,000-line adversarial cliff inputs.
    const advOpen3k = repeatedInlineOpen(3_000);
    const advClose3k = repeatedOrphanClose(3_000);
    const advCode20k = longTsCode(20_000);

    const beforeOpenMs = measure(() => void referenceInlineParts(advOpen3k));
    const afterOpenMs = measure(() => void inlineParts(advOpen3k));
    const beforeCloseMs = measure(() => void referenceInlineParts(advClose3k));
    const afterCloseMs = measure(() => void inlineParts(advClose3k));
    const beforeCodeMs = measure(() => void referenceInlineParts(advCode20k));
    const afterCodeMs = measure(() => void inlineParts(advCode20k));

    console.info("INLINE_PARTS_BENCH", {
      repeated_open_3k: { before_ms: +beforeOpenMs.toFixed(2), after_ms: +afterOpenMs.toFixed(2) },
      repeated_orphan_close_3k: { before_ms: +beforeCloseMs.toFixed(2), after_ms: +afterCloseMs.toFixed(2) },
      ts_generics_20k: { before_ms: +beforeCodeMs.toFixed(2), after_ms: +afterCodeMs.toFixed(2) },
    });

    // Candidate must scale linearly and stay fast on 10k adversarial lines.
    const smallMs = measure(() => void inlineParts(repeatedInlineOpen(1_000)));
    const largeMs = measure(() => void inlineParts(repeatedInlineOpen(10_000)));
    expect(largeMs / Math.max(smallMs, 0.1)).toBeLessThan(25);
    expect(afterOpenMs).toBeLessThan(beforeOpenMs);
    expect(afterCloseMs).toBeLessThan(beforeCloseMs);
    expect(afterCodeMs).toBeLessThan(beforeCodeMs);
  });
});
