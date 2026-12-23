// What a Markdown block draws as, decided once: for the transcript (Markdown.tsx) and for the rows the app's
// Metal transcript draws (metalRows/md).
import { isRemoteMedia } from "../chips/replyMediaModel";
import { isTourFence } from "../repoTour/tourBlockModel";
import { isChart } from "./diagramBlockModel";
import { imageOnlyItems, proseImages, type ThumbItem } from "./inlineMedia";
import type { InlineOptions } from "./inlineMarkdown";
import type { MdBlock } from "./markdownModel";
import { inlinePreviewKind } from "./previewDocument";
import { renderFence, type RenderCall } from "./renderCall";

/// A code block's stage: still open (plain lines), closed while streaming (highlighted once, faded in),
/// drawn finished (highlighted), or never highlighted.
export type FenceStage = "open" | "handoff" | "final" | "plain";

export type FenceLook =
  | { as: "tour" | "open" | "plain" | "chart" | "code" }
  | { as: "render"; call: RenderCall }
  | { as: "preview"; kind: "html" | "svg" };

export function fenceLook(block: Extract<MdBlock, { type: "code" }>, stage: FenceStage): FenceLook {
  const { lang, code, open = false } = block;
  // A repo tour (repoTour/): a ```cmux-tour fence is its card, a pending line while it streams,
  // never the streaming code it would otherwise draw as.
  if (stage !== "plain" && isTourFence(lang, code, open)) return { as: "tour" };
  if (stage === "open" || stage === "plain") return { as: stage };
  // A diagram draws once its fence closes; a Mermaid source still streaming stays code.
  if (isChart(lang, code) && !(open && lang.toLowerCase() === "mermaid")) return { as: "chart" };
  // A closed ```cmux-render fence gets the same card and execution policy as a render call.
  const call = open ? undefined : renderFence(lang, code);
  if (call) return { as: "render", call };
  // A closed ```html or ```svg fence draws as its document in a sandboxed frame (InlinePreview.tsx);
  // an open one stayed plain code above, so nothing renders mid-stream.
  const kind = open ? undefined : inlinePreviewKind(lang, code);
  return kind ? { as: "preview", kind } : { as: "code" };
}

/// The images and videos a block draws. A sent prompt (`thumbnails: false`) draws no image thumbnails, as
/// the images it sent show above its bubble (UserBubble.tsx), but a web video it links has no other place
/// to play, so it plays as a reply's does (Lawrence, 2026-12-04: every place a chat names a video). `whole`
/// (a paragraph of only media) keeps the row only when every item is such a video, else it reads as prose.
function shownMedia(items: ThumbItem[] | undefined, opts: InlineOptions, whole = false): ThumbItem[] | undefined {
  if (!items || opts.thumbnails !== false) return items;
  const videos = items.filter((item) => isRemoteMedia(item.src));
  if (whole) return videos.length && videos.length === items.length ? videos : undefined;
  return videos;
}

/// A paragraph: a web video link alone on its line plays in place (`video`; in a sentence it stays a link);
/// one of only images (a before/after pair, a screenshot alone on its line) is a row of thumbnails; any other
/// is its words, with a thumbnail under them for each image path they name. A paragraph still `arriving` is
/// its words only (a half-written line may still turn into prose).
export type ParagraphLook = { video: string } | { images: ThumbItem[] } | { named: ThumbItem[] };

export function paragraphLook(text: string, opts: InlineOptions, arriving: boolean): ParagraphLook {
  if (arriving) return { named: [] };
  const link = text.trim();
  if (!/\s/.test(link) && isRemoteMedia(link)) return { video: link };
  const images = shownMedia(imageOnlyItems(text), opts, true);
  return images ? { images } : { named: shownMedia(proseImages(text), opts) ?? [] };
}

/// A list item's image paths, as thumbnails under its text (a last item still arriving has none yet).
export function itemMedia(text: string, opts: InlineOptions, arriving: boolean): ThumbItem[] {
  return arriving ? [] : (shownMedia(proseImages(text), opts) ?? []);
}

/// A quote's options: the same object for the same `opts`, so its memoized blocks stay drawn.
const quotedOptions = new WeakMap<InlineOptions, InlineOptions>();
export function quoted(opts: InlineOptions): InlineOptions {
  if (opts.linkBareReferences === false) return opts;
  let kept = quotedOptions.get(opts);
  if (!kept) quotedOptions.set(opts, (kept = { ...opts, linkBareReferences: false }));
  return kept;
}
