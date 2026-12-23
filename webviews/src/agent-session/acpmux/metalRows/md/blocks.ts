// One Markdown block as the app draws it: what Markdown.tsx's Block draws, by the same decisions
// (conversation/blockLook.ts) and the same inline elements, read instead of drawn.
import { artifactKind } from "../../conversation/artifactPreview";
import { fenceLook, itemMedia, paragraphLook, quoted, type FenceStage } from "../../conversation/blockLook";
import { languageLabel } from "../../conversation/codeBlockModel";
import { isDiagram, isUnlabeledLang } from "../../conversation/codeShape";
import { chartSourceLanguage } from "../../conversation/diagramBlockModel";
import { highlightsCode } from "../../conversation/highlightLimits";
import { videoPair } from "../../conversation/inlineMedia";
import { renderInline, type InlineOptions } from "../../conversation/inlineMarkdown";
import type { Align, MdBlock } from "../../conversation/markdownModel";
import { hasHeader } from "../../conversation/tableFormats";
import "./chips";
import { picturesOf } from "./pictures";
import type { MetalBlock, MetalInline } from "./schema";
import { inlineOf, spansOf, type At } from "./spans";

/** What a block is read with: its reply's options, and `arriving` for the last block of one still streaming. */
export type BlockContext = { opts: InlineOptions; at: At; stage: FenceStage; arriving: boolean };

const ALIGN: Record<NonNullable<Align>, "l" | "c" | "r"> = { left: "l", center: "c", right: "r" };

export const inlineText = (text: string, { opts, at }: BlockContext): MetalInline =>
  inlineOf(spansOf(renderInline(text, opts), at));

export function readBlock(block: MdBlock, read: BlockContext): MetalBlock[] {
  const { opts, at } = read;
  switch (block.type) {
    case "heading":
      return [{ b: "h", n: Math.min(block.level, 4) as 1 | 2 | 3 | 4, i: inlineText(block.text, read) }];
    case "paragraph": {
      const look = paragraphLook(block.text, opts, read.arriving);
      if ("images" in look) {
        const compare = videoPair(look.images) !== undefined;
        return [{ b: "i", items: picturesOf(look.images, opts, at), ...(compare && { compare }) }];
      }
      if ("video" in look) {
        const [pic] = picturesOf([{ src: look.video, alt: "" }], opts, at);
        // One the pane does not play is its link, in a paragraph.
        return pic!.kind ? [{ b: "i", items: [pic!] }] : [{ b: "p", i: inlineText(block.text, read) }];
      }
      const words: MetalBlock = { b: "p", i: inlineText(block.text, read) };
      return look.named.length ? [words, { b: "i", items: picturesOf(look.named, opts, at) }] : [words];
    }
    case "hr":
      return [{ b: "hr" }];
    case "blockquote":
      return [{ b: "q", c: readNested(block.children, { ...read, opts: quoted(opts) }) }];
    case "list": {
      const last = block.items.length - 1;
      return [
        {
          b: "l",
          ...(block.ordered && { n: block.start }),
          items: block.items.map((item, index) => {
            const named = itemMedia(item.text, opts, read.arriving && index === last);
            const under: MetalBlock[] = named.length ? [{ b: "i", items: picturesOf(named, opts, at) }] : [];
            under.push(...readNested(item.children, read));
            return {
              i: inlineText(item.text, read),
              ...(item.task && { task: Boolean(item.checked) }),
              ...(under.length > 0 && { c: under }),
            };
          }),
        },
      ];
    }
    case "table": {
      const cells = (row: readonly string[]) => row.map((cell) => inlineText(cell, read));
      return [
        {
          b: "t",
          ...(block.align.some(Boolean) && { align: block.align.map((one) => (one ? ALIGN[one] : null)) }),
          ...(hasHeader(block) && { head: cells(block.header) }),
          rows: block.rows.map(cells),
        },
      ];
    }
    case "code":
      return [readFence(block, read)];
    case "math":
      return [{ b: "m", tex: block.tex }];
    case "footnote": {
      const n = opts.notes?.numbers.get(block.id);
      return [{ b: "f", items: [{ ...(n !== undefined && { n }), i: inlineText(block.text, read) }] }];
    }
  }
}

/** A quote's or an item's blocks: whole once their block is there, their fences plain in a plain reply. */
const readNested = (blocks: readonly MdBlock[], read: BlockContext): MetalBlock[] =>
  blocks.flatMap((block) =>
    readBlock(block, { ...read, arriving: false, stage: read.stage === "plain" ? "plain" : "final" }),
  );

const MARKS = { tour: "tour", chart: "chart", render: "render", preview: "preview", plain: "plain" } as const;

function readFence(block: Extract<MdBlock, { type: "code" }>, { at, stage }: BlockContext): MetalBlock {
  const { lang, code } = block;
  const { env } = at.reading;
  const look = fenceLook(block, stage);
  const open = look.as === "open" || (look.as === "tour" && block.open === true);
  const tree = isDiagram(code, lang);
  const as = look.as in MARKS ? MARKS[look.as as keyof typeof MARKS] : tree ? ("tree" as const) : undefined;
  const chart = as === "chart" ? at.reading.answer(() => env.charts.look(lang, code, env.t)) : undefined;
  // The card under a chart's bar is of its source.
  const written = chart ? chartSourceLanguage(lang) : lang;
  return {
    b: "c",
    lang,
    // The lines the card draws (StreamingCode.tsx): a last line end is no line of its own, but in a drawn tree.
    code: open || !tree ? code.replace(/\n$/, "") : code,
    ...(open && { open: true as const }),
    ...(!isUnlabeledLang(written) && { label: languageLabel(written, env.t) }),
    ...((look.as === "code" || chart) && !tree && highlightsCode(code) && { wrap: false as const }),
    ...(env.opensPanel && artifactKind(written, code) && { panel: true as const }),
    ...(as && { as }),
    ...(chart && { chart }),
  };
}
