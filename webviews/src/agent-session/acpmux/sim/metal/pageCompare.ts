// The Metal half against the page's own rows (sim/metal/README.md, "The page's rows"): what the app's Metal transcript draws
// for the page's posts, held against the list those posts make. A row that says something must be drawn, in the list's order,
// saying it: its words in order, a reply's no more than once.
import type { MetalBlock, MetalInline } from "../../metalRows/md/schema";
import type { MetalRow } from "../../metalRows/schema";

/** One row the Metal half draws (AgentPaneMetalDiffTests `rows`): its item, words, buttons' labels and box. */
export type DrawnRow = { id: string; text: string; labels: string[]; top: number; height: number };

/** Letters and digits only: the two halves break lines, space words and mark Markdown each their own way. */
const letters = (text: string) => text.normalize("NFC").replace(/[^\p{L}\p{N}]+/gu, "");

const inline = (words: MetalInline | undefined): string =>
  typeof words === "string"
    ? words
    : (words ?? []).map((span) => (typeof span === "string" ? span : `${span.t}${span.after ?? ""}`)).join("");

/** What a list of blocks draws as words, a block each. */
export function blockWords(md: readonly MetalBlock[]): string[] {
  return md.flatMap((block): string[] => {
    switch (block.b) {
      case "p":
      case "h":
      case "w":
        return [inline(block.i)];
      case "q":
        return blockWords(block.c);
      case "l":
        return block.items.flatMap((item) => [inline(item.i), ...blockWords(item.c ?? [])]);
      case "t":
        return [[...(block.head ?? []), ...block.rows.flat()].map(inline).join(" ")];
      case "c":
        return [block.code];
      case "m":
        return [block.tex];
      case "f":
        return block.items.map((item) => inline(item.i));
      case "paste":
        return [`${block.label ?? ""} ${block.t}`];
      case "peek":
        return [`${block.t} ${block.code}`];
      case "hits":
        return [`${block.t} ${block.lines.map((line) => line.t).join(" ")}`];
      default:
        return [];
    }
  });
}

/** What row `row` must draw, in order; undefined for a row whose words are not checked (cards, buttons, opened details). */
export function partsOf(row: MetalRow): string[] | undefined {
  switch (row.k) {
    case "text":
    case "body":
      return row.md ? blockWords(row.md) : [row.text ?? ""];
    case "prompt":
      return [row.date ?? "", ...(row.md ? blockWords(row.md) : [row.text ?? ""])];
    case "head":
    case "live":
    case "line":
      return [row.label ?? row.clock?.before ?? "", row.word ?? "", ...(row.counts ?? [])];
    case "note":
      return [row.date ?? row.text ?? ""];
    default:
      return undefined;
  }
}

export type RowDifference = { cls: string; detail: string };

const short = (text: string) => JSON.stringify(text.length > 100 ? `${text.slice(0, 100)}…` : text);

/** Where what the Metal half draws parts from the list `rows` it was sent: each class once, at its first row. */
export function compareDrawn(drawn: readonly DrawnRow[], rows: readonly MetalRow[]): RowDifference[] {
  const out = new Map<string, RowDifference>();
  const add = (cls: string, detail: string) => {
    if (!out.has(cls)) out.set(cls, { cls, detail });
  };
  const place = new Map(rows.map((row, at) => [row.id, at]));
  const byId = new Map(drawn.map((one) => [one.id, one]));
  let last = -1;
  for (const one of drawn) {
    const at = place.get(one.id);
    if (at === undefined) {
      add("extra row", `item ${one.id} ${short(one.text)} is in no row of the page's list`);
      continue;
    }
    const row = rows[at]!;
    if (at < last) add(`order ${row.k}`, `${row.k} ${row.id} (#${at}) drawn after the list's #${last}`);
    last = Math.max(last, at);
    const parts = partsOf(row)?.map(letters).filter(Boolean);
    if (!parts) continue;
    const words = letters(one.text);
    let from = 0;
    for (const part of parts) {
      const found = words.indexOf(part, from);
      if (found < 0) {
        const cut = part.length > 60 ? `${part.slice(0, 60)}…` : part;
        add(`text ${row.k}`, `${row.k} ${row.id}: the row says ${JSON.stringify(cut)}, Metal draws ${short(one.text)}`);
        break;
      }
      from = found + part.length;
    }
    const length = parts.reduce((sum, part) => sum + part.length, 0);
    if ((row.k === "text" || row.k === "prompt") && words.length > length * 1.5 + 40)
      add(
        `extra-words ${row.k}`,
        `${row.k} ${row.id}: ${words.length} letters drawn for the row's ${length}: ${short(one.text)}`,
      );
  }
  for (const row of rows) {
    const parts = partsOf(row)?.map(letters).filter(Boolean);
    if (parts?.length && !byId.has(row.id))
      add(`missing ${row.k}`, `${row.k} ${row.id} ${short(parts.join(" "))} is not drawn`);
  }
  return [...out.values()];
}
