import { describe, expect, test } from "bun:test";
import { fenceStep, fenceStepSpan, isJsWhitespace } from "../src/agent-session/acpmux/conversation/fenceRule";
import { normalizeMath } from "../src/agent-session/acpmux/conversation/mathDelimiters";
import { safeTail } from "../src/agent-session/acpmux/conversation/safeTail";
import {
  clearWholeParsesForTest,
  fenceLines,
  IncrementalMarkdown,
  lastBlockBoundary,
} from "../src/agent-session/acpmux/conversation/incrementalMarkdown";
import { parseMarkdown } from "../src/agent-session/acpmux/conversation/markdownModel";
import { isPromptMarkdown } from "../src/agent-session/acpmux/conversation/promptMarkdown";
import {
  isCappedPreview,
  plainWords,
  shownOfCut,
  wholeBlocksAfter,
  wholeBlocksBefore,
} from "../src/agent-session/acpmux/conversation/markdownCut";

// Deterministic PRNG for reproducible fuzz parity tests.
function mulberry32(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function pick<T>(rng: () => number, list: readonly T[]): T {
  return list[Math.floor(rng() * list.length)]!;
}

// ---------------------------------------------------------------------------
// Reference implementations matching the pre-optimization regex baselines
// ---------------------------------------------------------------------------
const REF_FENCE_OPENER = /^\s*(`{3,})([^\s`]*)[^`]*$/;
function refFenceStep(open: number, line: string): number {
  if (open === 0) return REF_FENCE_OPENER.exec(line)?.[1]!.length ?? 0;
  return new RegExp("^\\s*`{" + open + ",}\\s*$").test(line) ? 0 : open;
}

function refNormalizeMath(lines: string[]): string[] {
  const out: string[] = [];
  let fenced = 0;
  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i]!;
    fenced = refFenceStep(fenced, line);
    if (fenced) {
      out.push(line);
      continue;
    }
    const open = line.match(/^(\s*)\\\[(.*)$/);
    if (open) {
      const body: string[] = [];
      let rest = open[2]!;
      let j = i;
      while (!/\\\]\s*$/.test(rest) && j + 1 < lines.length) {
        body.push(rest);
        rest = lines[++j]!;
      }
      const tex = [...body, rest.replace(/\\\]\s*$/, "")]
        .map((b) => b.trim())
        .filter(Boolean)
        .join(" ");
      const prose = j === i && /^[A-Za-z'’,]+(?:\s+[A-Za-z'’,]+){2,}[.!?:]?$/.test(tex);
      if (/\\\]\s*$/.test(rest) && !prose) {
        out.push(`${open[1]}$$${tex}$$`);
        i = j;
        continue;
      }
    }
    out.push(line);
  }
  return out;
}

const REF_INLINE_MATH =
  /`[^`]*`|\\[\\$]|\$\$[^$\n]+?\$\$|(?<![\\$])\$(?=[^\s$])(?:\\.|[^$\\\n`])*?[^\s\\`]\$(?!\d)|\\\(.+?\\\)/g;
const REF_OPEN_MATH = /\$\$|\\\(|(?<!\\)\$(?![({])(?=[^\s\d$]|$)|\\$/;
const REF_DISPLAY_DOLLARS_OPEN = /^\s*\$\$(.*)$/;
const REF_DISPLAY_DOLLARS_CLOSE = /\$\$/;
const REF_DISPLAY_BRACKET_OPEN = /^\s*\\\[/;
const REF_DISPLAY_BRACKET_CLOSE = /\\\]\s*$/;
const REF_ITALIC_MASK = /`[^`]*`|\\.|\*\*/g;
const REF_ITALIC_LINK = /\[[^\]]*\]\([^)]*\)/g;
const REF_PARTIAL_BR_MASK = /`[^`]*`|\\./g;
const REF_PARTIAL_OPEN_TICKS = /^\s*`+[^`]*$/;
const REF_PIPE_ROW = /^\s*\|/;
const REF_SEP_ROW = /^\s*\|?\s*:?-/;
const REF_SEP_DASH_PIPE = /-\s*\|/;
const REF_OPEN_LINK = /^\[[^\]]*(?:\](?:\([^)]*)?)?$/;
const REF_TRAILING_BOLD = /\*{1,2}\s*$/;
const REF_TRAILING_TICK = /`\s*$/;
const REF_TRAILING_EMPHASIS = /(?<![*_\\])[*_]$/;
const REF_MARKER_LINE = /^\s*(?:[-*+]|\d{1,9}[.)]?|#{1,6})\s*$|^\s*[-*_][-*_\s]*$/;
const REF_RULE_LINE = /^\s*([-*_])(\s*\1){2,}\s*$/gm;
const REF_ITALIC = {
  "*": { whole: /(?<![\w*])\*[^*\s][^*]*\*(?![\w*])/g, open: /(?<=^|[\s(["'])\*(?=[^*\s])[^*]*$/ },
  _: { whole: /(?<![\w_])_[^_\s][^_]*_(?![\w_])/g, open: /(?<=^|[\s(["'])_(?=[^_\s])[^_]*$/ },
} as const;
const REF_PARTIAL_BR = /<[bB](?:[rR](?:\s*\/?)?)?$/;

function refSafeTail(tail: string): string {
  const rawLines = tail.split("\n");
  let dFence = 0;
  let dOpen = -1;
  let dCloser: RegExp = REF_DISPLAY_DOLLARS_CLOSE;
  let closesLast = false;
  for (let i = 0; i < rawLines.length; i += 1) {
    const line = rawLines[i]!;
    if (dOpen >= 0) {
      if (dCloser.test(line)) {
        dOpen = -1;
        if (i === rawLines.length - 1) {
          closesLast = true;
          break;
        }
      }
      continue;
    }
    dFence = refFenceStep(dFence, line);
    if (dFence) continue;
    const dollars = REF_DISPLAY_DOLLARS_OPEN.exec(line);
    if (dollars && !dollars[1]!.includes("$$")) {
      dOpen = i;
      dCloser = REF_DISPLAY_DOLLARS_CLOSE;
      continue;
    }
    if (REF_DISPLAY_BRACKET_OPEN.test(line) && !REF_DISPLAY_BRACKET_CLOSE.test(line)) {
      dOpen = i;
      dCloser = REF_DISPLAY_BRACKET_CLOSE;
    }
  }
  const lines = dOpen >= 0 ? rawLines.slice(0, dOpen).concat("") : rawLines;
  let fence = 0;
  for (let i = 0; i < lines.length - 1; i += 1) fence = refFenceStep(fence, lines[i]!);
  let last = lines[lines.length - 1] ?? "";
  if (fence > 0 && new RegExp("^\\s*(?:`{1," + fence + "}[^`]*)?$").test(last)) {
    lines.pop();
    last = lines[lines.length - 1]!;
  } else if (REF_PARTIAL_OPEN_TICKS.test(last)) {
    last = "";
  } else if (fence === 0) {
    if (!closesLast) {
      const masked = last.replace(REF_INLINE_MATH, (m) => " ".repeat(m.length));
      const open = masked.search(REF_OPEN_MATH);
      if (open >= 0) last = last.slice(0, open);
    }
    if (last && REF_MARKER_LINE.test(last)) last = "";
    if (REF_PIPE_ROW.test(last)) last = "";
    const header = lines.length - 2;
    const isRow = (line: string | undefined) => line !== undefined && REF_PIPE_ROW.test(line);
    if (header >= 0 && isRow(lines[header]) && !isRow(lines[header - 1])) lines[header] = "";
    else if (header > 0 && REF_SEP_ROW.test(lines[header]!) && isRow(lines[header - 1])) {
      if (!REF_SEP_DASH_PIPE.test(lines[header]!)) lines[header] = lines[header - 1] = "";
    }
    const open = last.lastIndexOf("[");
    if (open >= 0 && REF_OPEN_LINK.test(last.slice(open))) {
      last = last.slice(0, open > 0 && last.charCodeAt(open - 1) === 33 ? open - 1 : open);
    }
    const brMasked = last.replace(REF_PARTIAL_BR_MASK, (m) => " ".repeat(m.length));
    if (brMasked.indexOf("`") < 0) {
      const brMatch = REF_PARTIAL_BR.exec(brMasked);
      if (brMatch) last = last.slice(0, brMatch.index);
    }
  }
  lines[lines.length - 1] = last;
  let text = lines.length === 1 ? last : lines.join("\n");
  if (fence > 0) return text;
  const paragraph = (value: string) => value.slice(value.lastIndexOf("\n\n") + 1).replace(REF_RULE_LINE, "");
  const oddStars = (v: string) => (v.match(/\*\*/g)?.length ?? 0) % 2 === 1;
  const oddTicks = (v: string) => (v.match(/`/g)?.length ?? 0) % 2 === 1;
  if (oddStars(paragraph(text))) {
    const stripped = text.replace(REF_TRAILING_BOLD, "");
    text = oddStars(paragraph(stripped)) ? `${stripped}**` : stripped;
  }
  if (oddTicks(paragraph(text))) {
    const stripped = text.replace(REF_TRAILING_TICK, "");
    text = oddTicks(paragraph(stripped)) ? `${stripped}\`` : stripped;
  }
  text = text.replace(REF_TRAILING_EMPHASIS, "");
  const end = text.lastIndexOf("\n") + 1;
  let tailLine = text.slice(end);
  const masked = tailLine
    .replace(REF_ITALIC_MASK, (m) => " ".repeat(m.length))
    .replace(REF_ITALIC_LINK, (m) => " ".repeat(m.length));
  if (REF_ITALIC["*"].open.test(masked.replace(REF_ITALIC["*"].whole, (m) => " ".repeat(m.length)))) {
    tailLine += "*";
  } else if (REF_ITALIC["_"].open.test(masked.replace(REF_ITALIC["_"].whole, (m) => " ".repeat(m.length)))) {
    tailLine += "_";
  }
  return text.slice(0, end) + tailLine;
}

const REF_PROMPT_BLOCK = /(?:^|\n)(?:[ \t]*(?:>(?:[ \t]|$)|[-*+][ \t]+\S|\d+[.)][ \t]+\S|```)|#{1,6}[ \t]+\S)/;
const REF_PROMPT_INLINE =
  /`[^`\n]+`|\*\*[^*\s](?:[^*\n]*[^*\s])?\*\*|!?\[[^[\]\n]+\]\((?:[^()\s]|\([^()\s]*\))+\)|!\[\]\((?:[^()\s]|\([^()\s]*\))+\)/;
const REF_PROMPT_SEP = /^[ \t]*(?:\|[ \t]*)?:?-{2,}:?[ \t]*(?:\|[ \t]*:?-{2,}:?[ \t]*)*(?:\|[ \t]*)?$/;
function refIsPromptMarkdown(text: string): boolean {
  const src = text.includes("\r") ? text.replace(/\r\n?/g, "\n") : text;
  if (REF_PROMPT_BLOCK.test(src) || REF_PROMPT_INLINE.test(src)) return true;
  if (!src.includes("|") || !src.includes("--")) return false;
  const lines = src.split("\n");
  for (let i = 1; i < lines.length; i += 1) {
    if (lines[i]!.includes("|") && lines[i - 1]!.includes("|") && REF_PROMPT_SEP.test(lines[i]!)) return true;
  }
  return false;
}

const REF_LIST_START = /^(\s*)([-*+]|\d+[.)])\s+/;
const REF_DISPLAY_OPEN = /^\s*\\\[/;
const REF_DISPLAY_CLOSE = /\\\]\s*$/;
const REF_DOLLARS_OPEN = /^\s*\$\$(?!.*\$\$)/;
const REF_DOLLARS_CLOSE = /\$\$/;
function refLastBlockBoundary(source: string, from: number): number {
  let boundary = from;
  let fenced = 0;
  let display = false;
  let closer = REF_DISPLAY_CLOSE;
  let previousBlank = true;
  let start = from;
  while (start < source.length) {
    const newline = source.indexOf("\n", start);
    if (newline < 0) break;
    const line = source.slice(start, newline).replace(/\r$/, "");
    if (start > from && previousBlank && fenced === 0 && !display && /^\S/.test(line) && !REF_LIST_START.test(line))
      boundary = start;
    if (!display && refFenceStep(fenced, line) !== fenced) fenced = refFenceStep(fenced, line);
    else if (fenced === 0) {
      if (display) display = !closer.test(line);
      else if (REF_DOLLARS_OPEN.test(line)) [display, closer] = [true, REF_DOLLARS_CLOSE];
      else if (REF_DISPLAY_OPEN.test(line))
        [display, closer] = [!REF_DISPLAY_CLOSE.test(line.replace(REF_DISPLAY_OPEN, "")), REF_DISPLAY_CLOSE];
    }
    previousBlank = !line.trim();
    start = newline + 1;
  }
  return boundary;
}

const REF_FENCE_LINES = /^\s*```/gm;
const refFenceLines = (text: string) => text.match(REF_FENCE_LINES)?.length ?? 0;

const REF_CUT_ITEM = /^\s{0,3}(?:[-*+]|\d{1,9}[.)])\s/;
const REF_CUT_FENCE = /^\s{0,3}(`{3,}|~{3,})/;
function refFencedLines(lines: readonly string[]): { inside: boolean[]; open?: number } {
  const inside: boolean[] = [];
  let fenceOf: { mark: string; line: number } | undefined;
  for (let at = 0; at < lines.length; at += 1) {
    const line = lines[at]!;
    const fence = REF_CUT_FENCE.exec(line)?.[1];
    if (fenceOf) {
      inside.push(true);
      const closes = fence && fence[0] === fenceOf.mark[0] && fence.length >= fenceOf.mark.length;
      if (closes && !line.trim().slice(fence.length)) fenceOf = undefined;
    } else {
      inside.push(fence !== undefined);
      if (fence) fenceOf = { mark: fence, line: at };
    }
  }
  return { inside, open: fenceOf?.line };
}
function refWholeBlocksBefore(text: string): string {
  const trimmed = text.trimEnd();
  const src = trimmed.endsWith("…") ? trimmed.slice(0, -1) : trimmed;
  const lines = src.split("\n");
  const { inside, open } = refFencedLines(lines);
  let start = open ?? 0;
  if (open === undefined) {
    for (let at = 0; at < lines.length; at += 1) {
      if (!inside[at] && !lines[at]!.trim()) start = at + 1;
    }
  }
  let keep = start;
  if (open === undefined && REF_CUT_ITEM.test(lines[start] ?? "")) {
    for (let at = start; at < lines.length; at += 1) if (!inside[at] && REF_CUT_ITEM.test(lines[at]!)) keep = at;
  }
  return lines.slice(0, keep).join("\n").trimEnd();
}
function refWholeBlocksAfter(text: string): string {
  const trimmed = text.trimStart();
  const src = trimmed.startsWith("…") ? trimmed.slice(1) : trimmed;
  const lines = src.split("\n");
  const { inside, open } = refFencedLines(lines);
  if (open !== undefined) {
    const close = lines.findIndex((line) => REF_CUT_FENCE.test(line) && !line.trim().replace(/^(`{3,}|~{3,})/, ""));
    return close < 0
      ? ""
      : lines
          .slice(close + 1)
          .join("\n")
          .trim();
  }
  for (let at = 0; at < lines.length; at += 1)
    if (!inside[at] && !lines[at]!.trim())
      return lines
        .slice(at + 1)
        .join("\n")
        .trim();
  return "";
}
function refPlainWords(text: string): string {
  return text
    .replace(/…$/u, "")
    .replace(/^\s*(?:#{1,6}\s+|>\s*|[-*+]\s+(?:\[[ xX]\]\s+)?|\d{1,9}[.)]\s+)/gm, "")
    .replace(/!?\[([^\]]*)\]\([^)]*\)?/g, "$1")
    .replace(/(\*\*|__|`+|~~|[*_](?=\S)|(?<=\S)[*_])/g, "")
    .replace(/\s+/g, " ")
    .trim();
}
function refShownOfCut(text: string): string {
  const whole = refWholeBlocksBefore(text);
  if (whole) return whole;
  const words = refPlainWords(text);
  return words ? `${words.replace(/([\\`*_[\]<>#])/g, "\\$1")}…` : "";
}

// ---------------------------------------------------------------------------
// 1. isJsWhitespace & fenceRule exhaustive parity
// ---------------------------------------------------------------------------
describe("fenceRule exhaustive parity", () => {
  test("isJsWhitespace matches JS /\\s/ across all 65,536 BMP code points", () => {
    for (let cp = 0; cp <= 0xffff; cp += 1) {
      const expected = /^\s$/.test(String.fromCharCode(cp));
      expect(isJsWhitespace(cp)).toBe(expected);
    }
  });

  test("fenceStep and fenceStepSpan match reference on 2,000 fuzzed lines", () => {
    const rng = mulberry32(2701);
    const pieces = ["", " ", "  ", "\t", "\u00a0", "`", "``", "```", "````", "`````", "ts", "md", "x", " ", "a`b"];
    for (let i = 0; i < 2000; i += 1) {
      const parts = 1 + Math.floor(rng() * 5);
      let line = "";
      for (let p = 0; p < parts; p += 1) line += pick(rng, pieces);
      const padded = `prefix\n${line}\nsuffix`;
      for (const open of [0, 3, 4, 5]) {
        const expected = refFenceStep(open, line);
        expect(fenceStep(open, line)).toBe(expected);
        expect(fenceStepSpan(open, padded, 7, 7 + line.length)).toBe(expected);
      }
    }
  });
});

// ---------------------------------------------------------------------------
// 2. normalizeMath parity
// ---------------------------------------------------------------------------
describe("mathDelimiters exhaustive parity", () => {
  test("normalizeMath matches reference on 600 fuzzed documents", () => {
    const rng = mulberry32(2702);
    const pool = [
      "plain line",
      "```",
      "```tex",
      "````",
      "\\[",
      "  \\[",
      "\\]",
      "\\]  ",
      "\\[ x^2 + 1 \\]",
      "\\[\\]",
      "\\[ \\]",
      "\\[This bracket is escaped.\\]",
      "\\[One two three four?\\]",
      "\\[a + b\\] trailing",
      "  x_1 + y_1 = z_1  ",
      "",
      "inline \\(a+b\\) text",
    ];
    for (let i = 0; i < 600; i += 1) {
      const n = 1 + Math.floor(rng() * 14);
      const lines = Array.from({ length: n }, () => pick(rng, pool));
      expect(normalizeMath(lines)).toEqual(refNormalizeMath(lines));
    }
  });
});

// ---------------------------------------------------------------------------
// 3. safeTail exhaustive edge & fuzz parity
// ---------------------------------------------------------------------------
describe("safeTail exhaustive parity", () => {
  const edgeCases = [
    "",
    "*",
    "_",
    "**",
    "`",
    "``",
    "```",
    "\\",
    "$",
    "$$",
    "\\(",
    "\\[",
    "\\]",
    "<b",
    "<B",
    "<br",
    "<br ",
    "<br/",
    "<br /",
    "<br>",
    "`<br` <br",
    "`unclosed <br",
    "\\<br",
    "<br`x`",
    "$a + b$ and $c",
    "$a$5 and $b$",
    "$x$$",
    "$a $$",
    "$\\$x$ and $y",
    "$a\\\\$ and $b",
    "$$a$b$$",
    "$$a$$ and $$b",
    "\\(x + y\\) and \\(z",
    "\\(\\) and \\(a",
    "`$x` and $y",
    "2*3 and snake_case and *open",
    "*a* *b",
    "*a *b*",
    "(*a*)*b",
    "(*a*) *b",
    "_a__b",
    "**bold** and `code` and [link](https://ex.com/a_b) and _open",
    "a\n***\n**bold",
    "a\n---\n**bold",
    "a\n\n**bold** and **open*",
    "a\n\n`code` and `open ",
    "| a | b |\n",
    "| a | b |\n|---",
    "| a | b |\n|---|\n",
    "| a | b |\n| --- | --- |\n| 1 | 2",
    "intro\n| a | b |\nnext",
    "```ts\nconst x = 1;\n  ``",
    "````md\n```ts\nx\n```\n```",
    "$$\nx + y\n",
    "$$\nx + y\n$$",
    "\\[\nx + y\n",
    "\\[\nx + y\n\\]",
    "text [label](https://ex.com",
    "text ![alt](https://ex.com",
    "text [label]",
    "text [label] more",
    "text [^1] more",
    "123456789.",
    "1234567890.",
    "######",
    "#######",
    "  +  ",
    "  ++  ",
    "  - * _  ",
  ];

  test("edge cases match reference", () => {
    for (const tc of edgeCases) {
      expect(safeTail(tc)).toBe(refSafeTail(tc));
    }
  });

  test("3,000 randomized streaming tails match reference with 0 mismatches", () => {
    const rng = mulberry32(2703);
    const atoms = [
      "a",
      "b",
      "5",
      " ",
      "\t",
      "\n",
      "\n\n",
      "*",
      "**",
      "***",
      "_",
      "__",
      "`",
      "``",
      "```",
      "````",
      "$",
      "$$",
      "\\",
      "\\$",
      "\\\\",
      "\\(",
      "\\)",
      "\\[",
      "\\]",
      "[",
      "]",
      "![",
      "(",
      ")",
      "|",
      "-",
      "---",
      "+",
      "#",
      "1.",
      "<",
      "<b",
      "<br",
      "<br ",
      "<br/",
      "/",
      ":",
    ];
    for (let i = 0; i < 3000; i += 1) {
      const n = 1 + Math.floor(rng() * 20);
      let s = "";
      for (let k = 0; k < n; k += 1) s += pick(rng, atoms);
      const got = safeTail(s);
      const exp = refSafeTail(s);
      if (got !== exp) {
        throw new Error(
          `safeTail mismatch on ${JSON.stringify(s)}: got=${JSON.stringify(got)} exp=${JSON.stringify(exp)}`,
        );
      }
    }
  });
});

// ---------------------------------------------------------------------------
// 4. incrementalMarkdown exhaustive parity + streaming cursor
// ---------------------------------------------------------------------------
describe("incrementalMarkdown exhaustive parity", () => {
  test("lastBlockBoundary and fenceLines match reference on 1,500 fuzzed docs", () => {
    const rng = mulberry32(2704);
    const linesPool = [
      "",
      "  ",
      "Paragraph text.",
      "  Indented continuation",
      "- list item",
      "1. ordered item",
      "2) paren item",
      "## Heading",
      "```",
      "```ts",
      "  ```",
      "````md",
      "````",
      "inline ``` not fence",
      "$$",
      "  $$ a + b $$",
      "  $$",
      "\\[",
      "  \\[ a + b \\]",
      "\\]",
      "\\]  ",
      "code line",
    ];
    for (let i = 0; i < 1500; i += 1) {
      const n = 1 + Math.floor(rng() * 18);
      const sep = i % 5 === 0 ? "\r\n" : "\n";
      const doc = Array.from({ length: n }, () => pick(rng, linesPool)).join(sep);
      const from = i % 3 === 0 ? 0 : Math.min(doc.length, Math.floor(rng() * (doc.length + 1)));
      expect(lastBlockBoundary(doc, from)).toBe(refLastBlockBoundary(doc, from));
      expect(fenceLines(doc)).toBe(refFenceLines(doc));
    }
  });

  test("IncrementalMarkdown char-by-char streaming matches whole parse & fenceOpen on complex docs", () => {
    clearWholeParsesForTest();
    const docs = [
      "Intro\n\n```ts\nconst a = 1;\n```\n\n- item 1\n- item 2\n\nDone.",
      "````md\n```ts\nconst x = 1;\n```\n````\n\nAfter.",
      "$$\n\\alpha + \\beta\n$$\n\nParagraph\n\n\\[\nx^2 + y^2\n\\]\n\nTail",
      "CRLF\r\n\r\n```sh\r\necho hi\r\n```\r\n\r\nEnd",
      "| A | B |\n|---|---|\n| 1 | 2 |\n| 3 | 4 |\n\nFinal paragraph.",
    ];
    for (const doc of docs) {
      const parser = new IncrementalMarkdown();
      for (let end = 0; end <= doc.length; end += 1) {
        const prefix = doc.slice(0, end);
        parser.advance(prefix, { streaming: true });
        expect(parser.fenceOpen).toBe(refFenceLines(prefix) % 2 === 1);
      }
      const settled = parser.update(doc, { streaming: false }).map((b) => b.block);
      expect(settled).toEqual(parseMarkdown(doc));
    }
  });

  test("restored cached parser continues cleanly on subsequent appends and replacements", () => {
    clearWholeParsesForTest();
    const base = "First paragraph.\n\n```ts\nconst a = 1;\n```\n\nSecond paragraph.";
    const p1 = new IncrementalMarkdown();
    p1.advance(base, { streaming: false });
    const p2 = new IncrementalMarkdown();
    p2.advance(base, { streaming: false });
    expect(p2.lastParsedLength).toBe(0);
    const extended = `${base}\n\n\`\`\`js\nconst b = 2;\n`;
    p2.advance(extended, { streaming: true });
    expect(p2.fenceOpen).toBe(true);
    p2.advance("Completely replaced text", { streaming: true });
    expect(p2.fenceOpen).toBe(false);
    expect(p2.update("Completely replaced text", { streaming: false }).map((b) => b.block)).toEqual(
      parseMarkdown("Completely replaced text"),
    );
  });
});

// ---------------------------------------------------------------------------
// 5. isPromptMarkdown exhaustive edge & fuzz parity
// ---------------------------------------------------------------------------
describe("isPromptMarkdown exhaustive parity", () => {
  const edgeCases = [
    "",
    ">",
    "> ",
    ">\t",
    ">\nfoo",
    ">\rfoo",
    ">\r\nfoo",
    "foo\n>",
    "foo\r>",
    "foo\r\n>",
    "# a",
    "###### a",
    "####### a",
    " # a",
    "- a",
    "  - a",
    "- ",
    "1. a",
    "1) a",
    "123456789012345. a",
    "```",
    "  ```",
    "``",
    "`a`",
    "``",
    "```a",
    "a```b",
    "**a**",
    "***a**",
    "**a ***b**",
    "**a * **b**",
    "**a **b**",
    "**a*b**",
    "** a**",
    "**a **",
    "[a](b)",
    "![a](b)",
    "![](b)",
    "[](b)",
    "[a]()",
    "[a](())",
    "[a](https://en.wikipedia.org/wiki/Foo_(bar))",
    "[a](foo((bar)))",
    '[a](https://ex.com "title")',
    "[[a]](b)",
    "a | b\n---|---",
    "a | b\r\n---|---",
    "a | b\r---|---",
    "a | b\n| :--: | --: |",
    "a | b\n-|-",
    "a | b\n|---|---|",
    "a | b\n|---| |",
    "no pipe\n---|---",
  ];

  test("edge cases match reference (cold and warm cache)", () => {
    for (const tc of edgeCases) {
      const exp = refIsPromptMarkdown(tc);
      expect(isPromptMarkdown(tc)).toBe(exp);
      expect(isPromptMarkdown(tc)).toBe(exp);
    }
  });

  test("4,000 randomized prompts match reference with 0 mismatches", () => {
    const rng = mulberry32(2705);
    const atoms = [
      "a",
      "b",
      " ",
      "\t",
      "\n",
      "\r",
      "\r\n",
      "#",
      "##",
      ">",
      "-",
      "--",
      "---",
      "*",
      "**",
      "***",
      "+",
      "1.",
      "2)",
      "`",
      "``",
      "```",
      "[",
      "]",
      "!",
      "(",
      ")",
      "|",
      ":",
      "_",
    ];
    for (let i = 0; i < 4000; i += 1) {
      const n = 1 + Math.floor(rng() * 24);
      let s = "";
      for (let k = 0; k < n; k += 1) s += pick(rng, atoms);
      const got = isPromptMarkdown(s);
      const exp = refIsPromptMarkdown(s);
      if (got !== exp) {
        throw new Error(`isPromptMarkdown mismatch on ${JSON.stringify(s)}: got=${got} exp=${exp}`);
      }
    }
  });
});

// ---------------------------------------------------------------------------
// 6. markdownCut exhaustive parity
// ---------------------------------------------------------------------------
describe("markdownCut exhaustive parity", () => {
  test("isCappedPreview handles ASCII, trailing whitespace, and emoji surrogate pairs", () => {
    expect(isCappedPreview("hello…", 10)).toBe(true);
    expect(isCappedPreview("hello…   \n", 10)).toBe(true);
    expect(isCappedPreview("😀😀😀😀😀…", 10)).toBe(true);
    expect(isCappedPreview("short…", 50)).toBe(false);
    expect(isCappedPreview("no ellipsis", 15)).toBe(false);
  });

  test("wholeBlocksBefore, wholeBlocksAfter, plainWords, shownOfCut match reference on 2,000 fuzzed inputs", () => {
    const rng = mulberry32(2706);
    const lines = [
      "Plain paragraph with **bold** and _italic_ and `code`",
      "## Heading with [link](https://ex.com/a)",
      "> quoted ~~old~~ text",
      "- [x] done item with ![img](https://ex.com/i.png)",
      "1. numbered item with a * b and a_b and ** **",
      "- unclosed [link](https://ex.com/cut",
      "   ```ts",
      "```",
      "~~~",
      "~~~~md",
      "~~~~",
      "",
      "   ",
      "# ",
      "- ",
      "a***b c___d e```f g~~~h",
      "[[nested](url)",
    ];
    for (let i = 0; i < 2000; i += 1) {
      const n = 1 + Math.floor(rng() * 10);
      const body = Array.from({ length: n }, () => pick(rng, lines)).join("\n");
      const tailCut = i % 2 === 0 ? `${body}…` : body;
      const headCut = i % 2 === 0 ? `…${body}` : body;

      expect(wholeBlocksBefore(tailCut)).toBe(refWholeBlocksBefore(tailCut));
      expect(wholeBlocksAfter(headCut)).toBe(refWholeBlocksAfter(headCut));
      expect(plainWords(tailCut)).toBe(refPlainWords(tailCut));
      expect(shownOfCut(tailCut)).toBe(refShownOfCut(tailCut));
    }
  });
});
