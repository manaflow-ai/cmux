// The cards only the page can draw: a preview of HTML or SVG, a tour, a render card, a web video that plays in place. The app
// keeps a room as large as the card in its row, and the page lays its own component over that (AppCards.tsx) once the app has said
// where it is (asked.ts `{live}`). Here is which cards there are, by the place of each in its row, and how tall each was last.
import type { InlineOptions } from "../conversation/inlineMarkdown";
import type { MarkdownPlace } from "../conversation/markdownReads";
import type { MdBlock } from "../conversation/markdownModel";
import { codeCacheKey } from "../conversation/codeCacheKey";
import { INLINE_PREVIEW_MIN_HEIGHT, svgPreviewSize } from "../conversation/previewDocument";
import type { Tool } from "./drawn";
import type { MetalLive } from "./md/schema";

export type CardKind = "tour" | "render" | "preview" | "video";

/** What a card is drawn of: a block of Markdown, with what its words are read by, or a render call. `row`: its transcript row. */
export type CardOf = { row: string } & (
  | { block: MdBlock; opts: InlineOptions; folders: readonly string[]; place: MarkdownPlace }
  | { tool: Tool }
);

export type PageCard = {
  /** Its place and its source: another source is another card. */
  id: string;
  /** Its drawn row and where it stands in that. */
  place: string;
  of: CardOf;
};

/** A card near the reader, and how tall it is as far as the page knows. */
export type NearCard = { card: PageCard; h: number };

/** How tall a card is before the page drew it once, in px: what the page's own first frame has, where that is known. */
const HEAD = 38;
const WELL = 2;
const ABOUT: Record<CardKind, number> = {
  tour: 240,
  render: HEAD,
  preview: HEAD + WELL + INLINE_PREVIEW_MIN_HEIGHT,
  video: 270,
};
/** How wide a preview's frame is, about, in a column as wide as it gets. */
const FRAME = 680;

/** The first guess at the height of a preview of `code`: an SVG image's follows from its size. */
export function previewGuess(kind: "html" | "svg", code: string): number {
  const svg = kind === "svg" ? svgPreviewSize(code, FRAME) : undefined;
  return svg === undefined ? ABOUT.preview : HEAD + WELL + svg;
}

export class Cards {
  /** By their places. */
  private readonly all = new Map<string, { card: PageCard; live: MetalLive }>();
  /** The places of those the app's reader is near, down the transcript. */
  private near: readonly string[] = [];
  private shown: readonly NearCard[] = [];
  private readonly listeners = new Set<() => void>();

  /** `changed`: what a block says of its card is another now. */
  constructor(private readonly changed: () => void) {}

  readonly subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    return () => void this.listeners.delete(listener);
  };

  /** The cards near the reader: the same list until it is another. */
  readonly now = (): readonly NearCard[] => this.shown;

  /** The card at `place`, of `source`; none while the source still comes, whose card stays as it is. What its block says of it is
   * what the answer returns, the same object until it is drawn otherwise. */
  put(kind: CardKind, place: string, source: string | undefined, of: CardOf, h: number = ABOUT[kind]): () => MetalLive {
    const id = `${place}|${source === undefined ? "open" : codeCacheKey(source, kind)}`;
    const held = this.all.get(place);
    if (held?.card.id !== id) this.set({ id, place, of }, { id, h });
    else if (source !== undefined && !sameSource(held.card.of, of)) this.set({ id, place, of }, held.live);
    return () => this.all.get(place)!.live;
  }

  /** The app's reader is near the cards `ids`, down the transcript. One whose source is another by now is drawn in its place. */
  come(ids: readonly string[]): void {
    this.near = ids.map((id) => id.slice(0, id.lastIndexOf("|"))).filter((place) => this.all.has(place));
    this.show();
  }

  /** Card `id` is `h` px tall. */
  measured(id: string, h: number): void {
    const held = this.all.get(id.slice(0, id.lastIndexOf("|")));
    if (held?.card.id !== id || h <= 0 || held.live.h === h) return;
    held.live = { id, h };
    this.show();
    this.changed();
  }

  private set(card: PageCard, live: MetalLive): void {
    this.all.set(card.place, { card, live });
    if (this.near.includes(card.place)) this.show();
  }

  private show(): void {
    const shown = this.near.map((place): NearCard => {
      const { card, live } = this.all.get(place)!;
      return { card, h: live.h };
    });
    const same = ({ card, h }: NearCard, at: number) => card === this.shown[at]?.card && h === this.shown[at].h;
    if (shown.length === this.shown.length && shown.every(same)) return;
    this.shown = shown;
    for (const listener of this.listeners) listener();
  }
}

const sameSource = (a: CardOf, b: CardOf): boolean =>
  "tool" in a || "tool" in b
    ? "tool" in a && "tool" in b && a.tool === b.tool
    : a.block === b.block &&
      a.opts === b.opts &&
      a.place.scope === b.place.scope &&
      a.folders.join("\n") === b.folders.join("\n");
