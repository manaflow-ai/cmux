// l10n-allow-file: generated test replies, not shipped UI.
// Differential fuzz of the streaming Markdown parser (incrementalMarkdown.ts) and the reply scan
// (replyScan.ts) against whole parses. The O(1) tail caches and tight boundaries (#84152) each
// skip work a whole parse does; this checks, over seeded random replies streamed in random deltas
// (with rewrites), that skipping it never changes what draws: every frame equals a fresh parser's
// (outside display math), the scan equals a whole-text scan, and a finished text equals parseMarkdown.
import { describe, expect, test } from "bun:test";
import { replyFolders } from "../chips/replyFolders";
import { IncrementalMarkdown } from "./incrementalMarkdown";
import { footnoteOrder, parseMarkdown } from "./markdownModel";
import { ReplyScan } from "./replyScan";

/// A small linear congruential generator: the same seed gives the same replies on every run.
function generator(seed: number) {
  let state = seed;
  const rnd = () => {
    state = (state * 1103515245 + 12345) & 0x7fffffff;
    return state / 0x7fffffff;
  };
  const int = (n: number) => Math.floor(rnd() * n);
  const pick = <T>(items: readonly T[]): T => items[int(items.length)]!;
  const words = [
    "alpha",
    "**bold",
    "bold**",
    "`tick",
    "tick`",
    "ünïcødé",
    "日本語",
    "😀emoji",
    "$x^2$",
    "$5",
    "/repo/src/a.ts",
    "[^n1]",
    "[link](u)",
    "*it*",
    "12:30 UTC",
    "a|b",
    "\\|",
    "_s_",
    "~~x~~",
    "[x]",
  ];
  const inline = () => Array.from({ length: 1 + int(5) }, () => pick(words)).join(" ");
  const list = () => {
    const ordered = rnd() < 0.5;
    return Array.from({ length: 1 + int(6) }, (_, i) => {
      const indent = rnd() < 0.15 ? "  ".repeat(int(3)) : "";
      let item = `${indent}${ordered ? `${i + 1}.` : pick(["-", "*", "+"])} ${rnd() < 0.2 ? "[ ] " : ""}${inline()}`;
      if (rnd() < 0.2) item += `\n  ${pick(["-", "1."])} ${inline()}`;
      if (rnd() < 0.1) item += `\n    continuation ${inline()}`;
      if (rnd() < 0.1) item += "\n";
      return item;
    }).join("\n");
  };
  const table = () => {
    const columns = 1 + int(3);
    const row = () => `| ${Array.from({ length: columns }, inline).join(" | ")} |`;
    const delimiter = `|${Array.from({ length: columns }, () => pick([" --- ", " :--: ", " ---: ", ":---"])).join("|")}|`;
    return [row(), delimiter, ...Array.from({ length: int(8) }, row)].join("\n");
  };
  const fence = () => {
    const ticks = "`".repeat(3 + int(2));
    const lines = [
      "code()",
      "",
      "  indented",
      "```",
      "``",
      "`x",
      "### not heading",
      "| a | b |",
      "$$",
      "- item",
      "\\[",
    ];
    const body = Array.from({ length: int(10) }, () => pick(lines)).join("\n");
    return `${pick(["", "", "  "])}${ticks}${pick(["ts", "", "md", " title"])}\n${body}${rnd() < 0.85 ? `\n${ticks}` : ""}`;
  };
  const block = (): string => {
    switch (int(12)) {
      case 0:
        return inline();
      case 1:
        return `${"#".repeat(1 + int(3))} ${inline()}`;
      case 2:
        return list();
      case 3:
        return table();
      case 4:
        return fence();
      case 5:
        return `$$\n${inline()}\n${pick(["", "### h\n", "```\n"])}$$`;
      case 6:
        return `\\[\n${inline()}\n\\]`;
      case 7:
        return `[^n1]: ${inline()}`;
      case 8:
        return pick(["---", "***", "- - -", "___"]);
      case 9:
        return `> ${inline()}\n> ${inline()}`;
      case 10:
        return `${inline()}\n${inline()}`;
      default:
        return `    indented code ${inline()}`;
    }
  };
  const reply = () => {
    const count = 2 + int(10);
    let text = "";
    for (let i = 0; i < count; i += 1)
      text += block() + (i < count - 1 ? pick(["\n", "\n\n", "\n\n", "\n\n\n", "\n"]) : "");
    if (rnd() < 0.1) text = text.replace(/\n/g, "\r\n");
    else if (rnd() < 0.05) text = text.replace(/\n/, "\r\n");
    return text;
  };
  return { rnd, int, reply };
}

const blocksOf = (parser: IncrementalMarkdown) => [...parser.closedBlocks, ...parser.tailBlocks].map((e) => e.block);
const REPLIES_PER_SEED = 200;
const DISPLAY_MATH = /\$\$|\\\[/;

describe("streaming Markdown equals a whole parse (seeded differential fuzz)", () => {
  for (const seed of [1, 2, 3]) {
    test(`seed ${seed}: ${REPLIES_PER_SEED} replies`, () => {
      const { rnd, int, reply } = generator(seed);
      for (let n = 0; n < REPLIES_PER_SEED; n += 1) {
        const text = reply();
        const messageAt = 1_700_000_000_000 + n;
        const parser = new IncrementalMarkdown();
        const scan = new ReplyScan();
        const ends: number[] = [];
        for (let end = 0; end < text.length;) {
          end = Math.min(text.length, end + 1 + int(rnd() < 0.5 ? 3 : 25));
          ends.push(end);
        }
        // Sometimes the reply is rewritten mid-stream (a retry replaces its text), then streams on.
        const rewriteAt = rnd() < 0.15 ? int(ends.length) : -1;
        const other = rewriteAt >= 0 ? reply() : "";
        for (let k = 0; k < ends.length; k += 1) {
          let prefix = text.slice(0, ends[k]);
          if (k === rewriteAt) prefix = text.slice(0, int(ends[k]! + 1)) + other.slice(0, int(other.length));
          parser.advance(prefix, { streaming: true, messageAt });
          const fresh = new IncrementalMarkdown();
          fresh.advance(prefix, { streaming: true, messageAt });
          // A half-written display equation streams by heuristics (safeTail.ts) that read only the
          // tail, so with one in the text a frame can split differently from a fresh parse, as it
          // did before the O(1) tail; its finished text still equals a whole parse (below).
          if (!DISPLAY_MATH.test(prefix)) {
            expect({ prefix, blocks: blocksOf(parser) }).toEqual({ prefix, blocks: blocksOf(fresh) });
          }
          const read = scan.read(prefix, parser.closedState);
          expect({ prefix, notes: read.noteIds, folders: read.folderKey }).toEqual({
            prefix,
            notes: footnoteOrder(prefix).join(" "),
            folders: replyFolders(prefix).join("\n"),
          });
        }
        parser.advance(text, { streaming: false, messageAt });
        expect({ text, blocks: blocksOf(parser) }).toEqual({ text, blocks: parseMarkdown(text, { messageAt }) });
        if (n % 4 === 0) {
          // A finished text that grows (a fresh parser fed whole prefixes) parses as a whole too.
          const grown = new IncrementalMarkdown();
          for (let end = 1; end <= text.length; end += 1 + int(4)) {
            const prefix = text.slice(0, end);
            grown.advance(prefix, { streaming: false, messageAt: messageAt + 0.5 });
            expect({ prefix, blocks: blocksOf(grown) }).toEqual({
              prefix,
              blocks: parseMarkdown(prefix, { messageAt: messageAt + 0.5 }),
            });
          }
        }
      }
    }, 120_000);
  }
});
