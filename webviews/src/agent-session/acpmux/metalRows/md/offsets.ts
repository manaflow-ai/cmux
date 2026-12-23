// Where a reply's words are by two counts of its characters: the app's, over the words of the row's Markdown as it was sent, and
// the page's own, over the text it draws (annotations/textAnchor.ts). They differ where the page's count leaves a button's words
// out (a file's chip, a footnote's number) or has more than was sent (an equation, a chart's name). Only the Markdown is
// read, for the page may not have the row drawn. What the page draws in a chart is in its own count too and is not known
// here, so words are looked for near the place their count gives.
import { loadedKaTeX } from "../../conversation/katex";
import { typesetTeX } from "../../conversation/mathModel";
import type { AnnotationSource } from "../../annotations/annotationModel";
import type { MetalBlock, MetalInline, MetalPicture, MetalSpan } from "./schema";

/** The same words by each count. `copy`: as a copy writes them, when it is neither. */
type Run = { app: string; page: string; copy?: string };
type Place = { from: number; to: number };

/** The chips the page draws as buttons. */
const BUTTONS = new Set(["path", "outside", "helper", "ask", "annotation", "note"]);

const isButton = ({ chip, href }: Exclude<MetalSpan, string>): boolean =>
  chip !== undefined && (BUTTONS.has(chip) || (chip === "session" && href === undefined));

/** Words both count, but for line breaks, which the page never does, nor the app in a table's cell. */
function* plain(text: string, cell: boolean): Generator<Run> {
  for (const part of text.split(/([\n\t])/)) {
    if (part === "\n" || part === "\t") yield { app: cell ? "" : part, page: part === "\t" ? part : "" };
    else if (part) yield { app: part, page: part };
  }
}

/** The text of an equation on the page: what VoiceOver reads of it, or its source while it is drawn as that. */
function equation(tex: string, block: boolean): string | undefined {
  const html = typesetTeX(loadedKaTeX(), tex, block);
  if (html === null) return undefined;
  return new DOMParser().parseFromString(html, "text/html").querySelector(".katex-mathml")?.textContent ?? "";
}

function* inline(words: MetalInline, cell = false): Generator<Run> {
  for (const span of typeof words === "string" ? [words] : words) {
    if (typeof span === "string") yield* plain(span, cell);
    else if (span.tex !== undefined) yield { app: span.t, page: equation(span.tex, span.block === true) ?? span.t };
    else if (isButton(span)) yield { app: span.t, page: "" };
    else if (span.copy !== undefined) yield { app: span.t, page: span.t, copy: span.copy };
    else yield* plain(span.t, cell);
    if (typeof span !== "string" && span.after) yield { app: span.after, page: span.after };
  }
}

/** What stands under a picture, or in its place. */
const pictureWords = ({ as, cap = "", name = "", after = "" }: MetalPicture): string =>
  as === "card" || as === "load" ? name + after : cap;

/** The runs of `blocks` in the order they are read. */
function* runsOf(blocks: readonly MetalBlock[]): Generator<Run> {
  for (const block of blocks)
    switch (block.b) {
      case "p":
      case "h":
        yield* inline(block.i);
        break;
      case "q":
        yield* runsOf(block.c);
        break;
      case "l":
        for (const { i, c = [] } of block.items) {
          yield* inline(i);
          yield* runsOf(c);
        }
        break;
      case "t":
        for (const row of [block.head ?? [], ...block.rows]) for (const cell of row) yield* inline(cell, true);
        break;
      case "f":
        for (const { i } of block.items) yield* inline(i);
        break;
      case "m":
        yield { app: "", page: equation(block.tex, true) ?? `$$\n${block.tex}\n$$` };
        break;
      case "c":
        if (block.chart) yield { app: "", page: block.chart.label };
        break;
      case "i":
        for (const picture of block.items) yield { app: "", page: pictureWords(picture) };
    }
}

/** `place` by the other count. Inside words that are not the same in both, it is all of them. */
function across(runs: readonly Run[], place: Place, by: "app" | "page"): Place {
  const other = by === "app" ? "page" : "app";
  let here = 0;
  let there = 0;
  let from: number | undefined;
  let to = 0;
  for (const run of runs) {
    const length = run[by].length;
    const same = run.app === run.page;
    if (place.from < here + length) from ??= there + (same ? Math.max(0, place.from - here) : 0);
    if (place.to > here) to = there + (same ? Math.min(place.to - here, length) : run[other].length);
    here += length;
    there += run[other].length;
  }
  return { from: from ?? there, to };
}

const BLANK = /\s/;
const solid = (text: string): string => text.replace(/\s+/g, "");

/** Where `words` are by the app's count, the nearest to `near`: spaces aside, which a copy puts between blocks and cells. */
function nearest(runs: readonly Run[], words: string, near: number): Place | undefined {
  const wanted = solid(words);
  if (!wanted) return undefined;
  let text = "";
  /** For each character of `text`, where the words it is of start and end. */
  const at: Place[] = [];
  let from = 0;
  for (const { app, copy } of runs) {
    const whole = copy === undefined ? undefined : { from, to: from + app.length };
    (copy ?? app).split("").forEach((character, index) => {
      if (BLANK.test(character)) return;
      text += character;
      at.push(whole ?? { from: from + index, to: from + index + 1 });
    });
    from += app.length;
  }
  let best: Place | undefined;
  const away = (place: Place) => Math.abs(place.from - near);
  for (let found = text.indexOf(wanted); found >= 0; found = text.indexOf(wanted, found + 1)) {
    const place = { from: at[found]!.from, to: at[found + wanted.length - 1]!.to };
    // The later ones are only further away.
    if (best && away(place) >= away(best)) break;
    best = place;
  }
  return best;
}

/** Where the app has `words`, which are at `source` by the page's count; undefined when the reply is not that long. */
export function toApp(
  md: readonly MetalBlock[],
  { startOffset, endOffset }: Pick<AnnotationSource, "startOffset" | "endOffset">,
  words: string,
): Place | undefined {
  const runs = [...runsOf(md)];
  const place = across(runs, { from: startOffset, to: endOffset }, "page");
  const there = runs
    .map(({ app }) => app)
    .join("")
    .slice(place.from, place.to);
  const found = solid(there) === solid(words) ? place : (nearest(runs, words, place.from) ?? place);
  return found.from < found.to ? found : undefined;
}

/** Where the page has the words between two places of the app's; undefined when it counts none of them. */
export function toPage(
  md: readonly MetalBlock[],
  from: number,
  to: number,
): Pick<AnnotationSource, "startOffset" | "endOffset"> | undefined {
  const place = across([...runsOf(md)], { from, to }, "app");
  return place.from < place.to ? { startOffset: place.from, endOffset: place.to } : undefined;
}
