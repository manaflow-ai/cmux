// One Markdown block as the app draws it: what Markdown.tsx's Block draws, by the same decisions
// (conversation/blockLook.ts) and the same inline elements, read instead of drawn.
import { artifactKind } from "../../conversation/artifactPreview";
import { fenceLook, itemMedia, paragraphLook, quoted, type FenceStage } from "../../conversation/blockLook";
import { languageLabel } from "../../conversation/codeBlockModel";
import { isDiagram, isUnlabeledLang } from "../../conversation/codeShape";
import { chartSourceLanguage } from "../../conversation/diagramBlockModel";
import { highlightsCode } from "../../conversation/highlightLimits";
import { videoPair } from "../../conversation/inlineMedia";
import { previewFramed, previewScripted } from "../../conversation/previewDocument";
import type { RenderCall } from "../../conversation/renderCall";
import { renderInline, type InlineOptions } from "../../conversation/inlineMarkdown";
import type { Align, MdBlock } from "../../conversation/markdownModel";
import { hasHeader } from "../../conversation/tableFormats";
import { previewGuess, type CardKind, type CardOf } from "../cards";
import type { Tool } from "../drawn";
import "./chips";
import { picturesOf } from "./pictures";
import type { MetalBlock, MetalInline, MetalLive } from "./schema";
import { inlineOf, spansOf, type At } from "./spans";

/**
 * What a block is read with: its reply's options, and `arriving` for the last block of one still streaming. `row`: its transcript
 * row. `path`: its drawn row and its place there, as the page names a document in it (Markdown.tsx `artifactIdentity`).
 */
export type BlockContext = {
  opts: InlineOptions;
  at: At;
  stage: FenceStage;
  arriving: boolean;
  row: string;
  path: string;
};

/** How tall the line of a web video is that waits for a click, in px. */
const VIDEO_WAITS = 30;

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
        if (!pic!.kind) return [{ b: "p", i: inlineText(block.text, read) }];
        const of: CardOf = { row: read.row, block, opts, folders: at.folders, place: at.reading.place };
        const card = live("video", look.video, of, at, read.path, pic!.as === "load" ? VIDEO_WAITS : undefined);
        return [{ b: "c", as: "video", lang: "", code: look.video, live: card }];
      }
      const words: MetalBlock = { b: "p", i: inlineText(block.text, read) };
      return look.named.length ? [words, { b: "i", items: picturesOf(look.named, opts, at) }] : [words];
    }
    case "hr":
      return [{ b: "hr" }];
    case "blockquote":
      return [{ b: "q", c: readNested(block.children, { ...read, opts: quoted(opts), path: `${read.path}.q` }) }];
    case "list": {
      const last = block.items.length - 1;
      return [
        {
          b: "l",
          ...(block.ordered && { n: block.start }),
          items: block.items.map((item, index) => {
            const named = itemMedia(item.text, opts, read.arriving && index === last);
            const under: MetalBlock[] = named.length ? [{ b: "i", items: picturesOf(named, opts, at) }] : [];
            under.push(...readNested(item.children, { ...read, path: `${read.path}.i${index}` }));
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
  blocks.flatMap((block, index) =>
    readBlock(block, {
      ...read,
      arriving: false,
      stage: read.stage === "plain" ? "plain" : "final",
      path: `${read.path}.${index}`,
    }),
  );

const MARKS = { tour: "tour", chart: "chart", render: "render", preview: "preview", plain: "plain" } as const;

type Fence = Extract<MdBlock, { type: "code" }>;

/** What the page's own card for `of` is called and how tall it is, for the app to keep its room. */
function live(kind: CardKind, source: string | undefined, of: CardOf, at: At, path: string, h?: number): MetalLive {
  return at.reading.answer(at.reading.env.cards.put(kind, path, source, of, h));
}

/** The card of a render call, which draws what it was called with. */
export type CallPart = { type: "card"; tool: Tool; call: RenderCall };

export const readCall = ({ tool, call }: CallPart, at: At, row: string, path: string): MetalBlock => ({
  b: "c",
  as: "render",
  lang: "html",
  label: call.title ?? at.reading.env.t("render.untitled"),
  code: "",
  live: live("render", call.path ?? call.html, { row, tool }, at, path),
});

/** Whether a fence is a document with a script in it, which stays source: read once, for its block stands as it is. */
const scripts = new WeakMap<Fence, boolean>();
function scripted(block: Fence, kind: "html" | "svg"): boolean {
  let is = scripts.get(block);
  if (is === undefined) scripts.set(block, (is = previewScripted(kind, block.code)));
  return is;
}

/** The page's own card for a fence; undefined for one that it draws as its source, or that the app draws. */
function cardOf(block: Fence, look: ReturnType<typeof fenceLook>, { at, opts, row, path }: BlockContext) {
  const { folders, reading } = at;
  const of: CardOf = { row, block, opts, folders, place: reading.place };
  if (look.as === "tour") return live("tour", block.open ? undefined : block.code, of, at, path);
  if (look.as === "render") return live("render", block.code, of, at, path);
  if (look.as !== "preview" || !previewFramed() || scripted(block, look.kind)) return undefined;
  return live("preview", block.code, of, at, path, previewGuess(look.kind, block.code));
}

function readFence(block: Fence, read: BlockContext): MetalBlock {
  const { lang, code } = block;
  const { at, stage } = read;
  const { env } = at.reading;
  const look = fenceLook(block, stage);
  const open = look.as === "open" || (look.as === "tour" && block.open === true);
  const tree = isDiagram(code, lang);
  const as = look.as in MARKS ? MARKS[look.as as keyof typeof MARKS] : tree ? ("tree" as const) : undefined;
  const chart = as === "chart" ? at.reading.answer(() => env.charts.look(lang, code, env.t)) : undefined;
  const card = cardOf(block, look, read);
  // The card under a chart's bar is of its source.
  const written = chart ? chartSourceLanguage(lang) : lang;
  return {
    b: "c",
    lang,
    // The lines the card draws (StreamingCode.tsx): a last line end is no line of its own, but in a drawn tree.
    code: open || !tree ? code.replace(/\n$/, "") : code,
    ...(open && { open: true as const }),
    ...(look.as === "render"
      ? { label: look.call.title ?? env.t("render.untitled") }
      : !isUnlabeledLang(written) && { label: languageLabel(written, env.t) }),
    ...((look.as === "code" || chart) && !tree && highlightsCode(code) && { wrap: false as const }),
    ...(env.opensPanel && artifactKind(written, code) && { panel: true as const }),
    ...(as && { as }),
    ...(card && { live: card }),
    ...(chart && { chart }),
  };
}
