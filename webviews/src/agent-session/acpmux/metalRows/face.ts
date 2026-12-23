// What a captured row draws, for the app, where it has no drawing of its own for that: a line with an agent's mark or a name's chip in
// it, a small card, a part of a row nobody told it of. The page lays a copy of it out in the transcript's column, unseen
// (FaceStage.css), and reads where each word, icon and box is, and what each is under the pointer; the app draws those
// (schema.ts `MetalFace`). So such a row looks as the page's own does without the app knowing what it is.
import { hostGlassPageZoom } from "../../../ui/glass/hostGlass";
import { firstLine, repeatsLabel } from "../../../ui/titleTooltips";
import { HEADER_TOGGLE_ATTRIBUTE } from "../conversation/headerToggle";
import { knownImageSize, type ImageSize } from "../conversation/imageEntries";
import { menuPartAt, type MenuPart } from "../conversation/menuParts";
import { isLineRow, type AcpmuxRow } from "../model";
import { rowKind } from "../virtualTranscriptModel";
import { edgeOf, Paints, type Paint, type PaintKind } from "./paints";
import type { MetalFace, MetalPaints, MetalPiece, MetalRect, MetalSpot } from "./schema";
import "./FaceStage.css";

/** What the transcript's stylesheets know a row by (transcript/RowFrame.tsx). */
export const rowClass = (row: AcpmuxRow): string =>
  `acpmux-row acpmux-${rowKind(row)}${isLineRow(row) ? " acpmux-row--line" : ""}`;

/** What `face` is to know of the row it is of. */
export type FaceOf = {
  row: AcpmuxRow;
  /** What the copy leaves out: what the row opens to. */
  without: string;
  /** The press of a button, or of a line that toggles as a whole. */
  press: (node: Element) => string | undefined;
  /** What the app asks for a picture by, a data URL. */
  picture: (src: string) => string;
};

/** `above` its top and `below` its end: the room it keeps there. */
export type Laid = { face: MetalFace; above: number; below: number };

/** The page's own of a face's spot: its place among the elements of its row, and what a right-click on it is of. */
export type Spot = { at: number; part?: MenuPart };

/** Which of a face's spots the app names, where it says what its pointer is on. */
export const spotAt = (press: string): number | undefined => {
  const at = /^spot:(\d+)$/.exec(press)?.[1];
  return at === undefined ? undefined : Number(at);
};

const PRESSABLE = "button, summary, a[href]";
/** What has a hover card (ui/Tooltip.tsx, chips/FactsHoverCard.tsx), a chat's among them. */
const CARDED = "[data-hover-card], [data-open-session]";
/** What makes two rows look alike or not, beside their elements. */
const LOOKS =
  /^(?:class|style|type|disabled|hidden|inert|open|fill|stroke|opacity|aria-(?:expanded|disabled|pressed|hidden))$/;
/** A state of an element, not a name or an address of something. */
const isState = (name: string, value: string) => LOOKS.test(name) || (name.startsWith("data-") && value.length <= 16);

/** Room for an ellipsis and a letter: a message's first line with less is not drawn (conversation/AgentMessageRow.tsx). */
const MIN_PREVIEW = 24;

/** How near a clip's edge words may end: a browser's own words end up to that past their box. */
const NEAR = 0.5;

/** The paint of a picture, which has none. */
const OWN = -1;

type Clip = { right: number; dots: boolean };
type Made = { paint: number; piece: Omit<MetalPiece, "c" | "on">; words?: "selects" | "still" };
type Box = { x: number; y: number; width: number; height: number };

const round = (value: number) => Math.round(value * 100) / 100;

/** A copy of `node` without what `without` names, and which element each of the copy's is of. */
class Copy {
  like = "";
  readonly of = new Map<Element, Element>();

  constructor(private readonly without: string) {}

  shallow(node: Element): Element {
    const copy = node.cloneNode(false) as Element;
    this.of.set(copy, node);
    this.like += `<${node.localName}`;
    for (const { name, value } of node.attributes) if (isState(name, value)) this.like += ` ${name}=${value}`;
    return copy;
  }

  deep(node: Element): Element {
    const copy = this.shallow(node);
    for (const child of node.childNodes) {
      if (child.nodeType === 3) {
        copy.append(child.cloneNode());
        if (child.textContent?.trim()) this.like += "#";
      } else if (child instanceof Element && !child.matches(this.without)) copy.append(this.deep(child));
    }
    this.like += ">";
    return copy;
  }
}

/** Reads what the copy `root` draws, from its left edge and top. */
class Drawing {
  readonly paints: Paint[] = [];
  readonly made: Made[] = [];
  selects = false;
  private readonly range: Range;

  constructor(
    private readonly origin: { x: number; y: number },
    private readonly zoom: number,
    private readonly name: FaceOf["picture"],
    root: Element,
  ) {
    this.range = root.ownerDocument.createRange();
    this.visit(root, { right: Number.POSITIVE_INFINITY, dots: false }, undefined);
  }

  private at({ x, y, width, height }: Box): Box {
    const { origin, zoom } = this;
    return { x: (x - origin.x) / zoom, y: (y - origin.y) / zoom, width: width / zoom, height: height / zoom };
  }

  private paint(at: Element, kind: PaintKind): number {
    return this.paints.push({ at, kind }) - 1;
  }

  private put(
    paint: number,
    { x, y, width, height }: Box,
    piece: Omit<MetalPiece, "r" | "c" | "on">,
    words?: Made["words"],
  ): void {
    if (width <= 0 || height <= 0) return;
    const r = [round(x), round(y), round(width), round(height)] as const;
    this.made.push({ paint, piece: { r, ...piece }, ...(words && { words }) });
  }

  private visit(node: Element, clip: Clip, hole: Hole | undefined): void {
    const style = getComputedStyle(node);
    if (node instanceof SVGSVGElement) return this.svg(node, clip, hole);
    const box = this.at(node.getBoundingClientRect());
    const [fill, edge] = [this.paint(node, "fill"), this.paint(node, "edge")];
    const shown = { ...box, width: Math.min(box.x + box.width, clip.right) - box.x };
    const corner = Math.min(radius(style, box), box.width / 2, box.height / 2);
    this.put(fill, shown, corner > 0 ? { round: round(corner) } : {});
    if (node instanceof HTMLImageElement) this.picture(node, style, box, clip);
    const ring = edgeOf(style);
    // One that comes only with the pointer is as wide as such rings are.
    const line = ring?.width ?? 1;
    const out = ring?.outside ? line : 0;
    const around = { x: shown.x - out, y: shown.y - out, width: shown.width + 2 * out, height: shown.height + 2 * out };
    this.put(edge, around, { line: round(line), ...(corner > 0 && { round: round(corner + out) }) });
    const inner = clipOf(style, box, clip);
    const cut = holeOf(style, box) ?? hole;
    let words: { paint: number; line: number } | undefined;
    for (const child of node.childNodes) {
      if (child.nodeType === 3) {
        if (!child.textContent?.trim()) continue;
        words ??= { paint: this.paint(node, "words"), line: this.paint(node, "line") };
        this.words(child as Text, style, inner, words);
      } else if (child instanceof Element) this.visit(child, inner, cut);
    }
  }

  /** The lines `node` is drawn on. */
  private lines(node: Text, keeps: boolean): { text: string; box: Box }[] {
    const { data } = node;
    const { range } = this;
    const [from, end] = keeps ? [0, data.length] : [data.search(/\S/), data.trimEnd().length];
    const over = (a: number, b: number) => {
      range.setStart(node, a);
      range.setEnd(node, b);
      return range;
    };
    const boxes = [...over(from, end).getClientRects()].filter(({ width }) => width > 0);
    const tops: number[] = [];
    for (const { top } of boxes) if (tops.every((one) => Math.abs(one - top) > 1)) tops.push(top);
    if (!boxes.length) return [];
    /** Where the line at `top` begins: every letter from there on is on it or under it. */
    const start = (top: number, first: number): number => {
      let [low, high] = [first, end];
      while (low < high) {
        const middle = (low + high) >> 1;
        const letter = [...over(middle, middle + 1).getClientRects()].at(-1);
        if (letter && letter.top >= top - 1) high = middle;
        else low = middle + 1;
      }
      return low;
    };
    const starts = tops.map((top, at) => (at === 0 ? from : start(top, from)));
    return starts.flatMap((at, line) => {
      const said = data.slice(at, starts[line + 1] ?? end);
      const text = keeps ? said.replace(/\n$/, "") : said.trim();
      if (!text) return [];
      const first = keeps ? at : at + said.search(/\S/);
      return [{ text, box: this.at(over(first, first + text.length).getBoundingClientRect()) }];
    });
  }

  private words(node: Text, style: CSSStyleDeclaration, clip: Clip, paint: { paint: number; line: number }): void {
    const keeps = /^(?:pre|break)/.test(style.whiteSpace) && style.whiteSpace !== "pre-line";
    const font = fontOf(style);
    const taken = selects(node.parentElement);
    this.selects ||= taken;
    const skip = node.parentElement?.closest("[data-find-skip]") != null;
    for (const { text, box } of this.lines(node, keeps)) {
      const room = clip.right - box.x;
      if (room < 4) continue;
      const cut = box.width > room + NEAR;
      const shown = { ...box, width: Math.min(box.width, room) };
      const said = keeps ? text : text.replace(/\s+/g, " ");
      const t = style.textTransform === "uppercase" ? said.toUpperCase() : said;
      const piece: Omit<MetalPiece, "r" | "c" | "on"> = {
        t,
        ...font,
        ...(cut && { cut: clip.dots ? "…" : "" }),
        ...(skip && { skip }),
      };
      this.put(paint.paint, shown, piece, taken ? "selects" : "still");
      this.put(paint.line, underline(shown, style), {});
    }
  }

  private picture(node: HTMLImageElement, style: CSSStyleDeclaration, box: Box, clip: Clip): void {
    const src = node.getAttribute("src") ?? "";
    if (!src.startsWith("data:") || box.x + box.width > clip.right + NEAR) return;
    const corner = Math.max(radius(style, box), cutBy(node));
    this.put(OWN, style.objectFit === "contain" ? within(box, knownImageSize(src)) : box, {
      img: this.name(src),
      ...(style.objectFit === "cover" && { fill: true as const }),
      ...(corner > 0 && { round: round(Math.min(corner, box.width / 2, box.height / 2)) }),
    });
  }

  private svg(node: SVGSVGElement, clip: Clip, hole: Hole | undefined): void {
    const box = this.at(node.getBoundingClientRect());
    const seen = box.x + box.width <= clip.right + NEAR;
    const name = node.getAttribute("data-icon");
    if (name !== null) {
      const paint = this.paint(node, "icon");
      const row = node.getAttribute("viewBox")?.startsWith("2.5");
      if (seen)
        this.put(paint, box, {
          icon: name,
          ...(row && { row: true as const }),
          ...(turned(node) && { turned: true as const }),
        });
      return;
    }
    for (const shape of node.querySelectorAll<SVGGeometryElement>("path, rect, circle, ellipse")) {
      const [fill, stroke] = [this.paint(shape, "shape"), this.paint(shape, "stroke")];
      const to = shape.getScreenCTM();
      const d = outline(shape);
      if (!seen || !to || !d) continue;
      const from = this.at({ x: to.e, y: to.f, width: 0, height: 0 });
      const { zoom } = this;
      const o = [to.a / zoom, to.d / zoom, from.x - box.x, from.y - box.y].map((one) => Math.round(one * 1e4) / 1e4);
      const style = getComputedStyle(shape);
      const part = {
        d,
        o: o as [number, number, number, number],
        ...(hole && { hole: [round(hole.x - box.x), round(hole.y - box.y), round(hole.r)] as const }),
      };
      this.put(fill, box, { ...part, ...(style.fillRule === "evenodd" && { even: true as const }) });
      const along = Number.parseFloat(style.strokeWidth) || 1;
      this.put(stroke, box, { ...part, line: along, ...(style.strokeLinecap === "round" && { round: 1 }) });
    }
  }
}

type Hole = { x: number; y: number; r: number };
/** The ring a mark is cut by for the badge on it (subagents/senderBadge.ts `badgeCut`), its soft edge at its middle. */
function holeOf(style: CSSStyleDeclaration, box: Box): Hole | undefined {
  const mask = style.maskImage || style.webkitMaskImage || "none";
  const [, x, y, inside, outside] =
    /^radial-gradient\((?:circle )?at ([\d.]+)px ([\d.]+)px, [^,]*(?:\([^)]*\))? ([\d.]+)px, .* ([\d.]+)px\)$/.exec(
      mask,
    ) ?? [];
  if (outside === undefined) return undefined;
  return { x: box.x + Number(x), y: box.y + Number(y), r: (Number(inside) + Number(outside)) / 2 };
}

/** The corner's own, the same at each. */
function radius(style: CSSStyleDeclaration, { width }: Box): number {
  const value = style.borderTopLeftRadius;
  return (Number.parseFloat(value) || 0) * (value.includes("%") ? width / 100 : 1);
}

/** The corners of a box as large as `node` that cuts it. */
function cutBy(node: Element): number {
  const over = node.parentElement;
  if (!over) return 0;
  const style = getComputedStyle(over);
  if (style.overflowX === "visible") return 0;
  const [own, box] = [node.getBoundingClientRect(), over.getBoundingClientRect()];
  return Math.abs(own.width - box.width) < 1 && Math.abs(own.height - box.height) < 1
    ? radius(style, { x: 0, y: 0, width: over.clientWidth, height: over.clientHeight })
    : 0;
}

/** Where a picture of `size` is whole in the middle of `box`. */
function within(box: Box, size: ImageSize | undefined): Box {
  if (!size) return box;
  const scale = Math.min(box.width / size.width, box.height / size.height);
  const [width, height] = [size.width * scale, size.height * scale];
  return { x: box.x + (box.width - width) / 2, y: box.y + (box.height - height) / 2, width, height };
}

/** Up to where what is in the box of `style` shows, when it cuts that off. */
function clipOf(style: CSSStyleDeclaration, { x, width }: Box, over: Clip): Clip {
  if (style.overflowX === "visible" || style.display === "inline" || style.display === "contents") return over;
  const px = (value: string) => Number.parseFloat(value) || 0;
  const edge = x + width - px(style.borderRightWidth);
  // An ellipsis is a block's own: it stands before its padding, and a row of boxes has none (CSS Overflow 4, `text-overflow`).
  const dots = style.textOverflow === "ellipsis" && !/flex|grid/.test(style.display);
  const right = dots ? edge - px(style.paddingRight) : edge;
  return right < over.right ? { right, dots } : over;
}

function fontOf(style: CSSStyleDeclaration): Pick<MetalPiece, "px" | "wt" | "it" | "mono" | "tab" | "ls"> {
  const weight = Number(style.fontWeight) || 400;
  const spacing = Number.parseFloat(style.letterSpacing) || 0;
  return {
    px: round(Number.parseFloat(style.fontSize) || 13),
    ...(weight !== 400 && { wt: weight }),
    ...(style.fontStyle !== "normal" && style.fontStyle && { it: true as const }),
    ...(/mono|menlo|courier/i.test(style.fontFamily.split(",")[0] ?? "") && { mono: true as const }),
    ...(style.fontVariantNumeric.includes("tabular-nums") && { tab: true as const }),
    ...(spacing !== 0 && { ls: Math.round(spacing * 1000) / 1000 }),
  };
}

/** The line under words of `style` that are in `box`. */
function underline({ x, y, width, height }: Box, style: CSSStyleDeclaration): Box {
  const thick = Number.parseFloat(style.textDecorationThickness) || 1;
  const offset = Number.parseFloat(style.textUnderlineOffset) || 1;
  // A font's own descent is about a fifth of its box.
  const base = Math.round(y + height * 0.8);
  return { x, y: base + offset, width, height: thick };
}

/** Whether a selection takes the words of `node`: what the nearest of its elements says that says anything. */
function selects(node: Element | null): boolean {
  for (let at = node; at; at = at.parentElement) {
    const { userSelect, webkitUserSelect } = getComputedStyle(at);
    const said = userSelect || webkitUserSelect;
    if (said && said !== "auto") return said !== "none";
  }
  return true;
}

/** A chevron that points down. */
function turned(node: Element): boolean {
  const { transform } = getComputedStyle(node);
  return /^matrix\((?:0|-?[\d.]+e-\d+), 1,/.test(transform);
}

/** A shape's outline as path data. */
function outline(shape: SVGGeometryElement): string {
  const number = (name: string) => Number.parseFloat(shape.getAttribute(name) ?? "") || 0;
  const oval = (cx: number, cy: number, rx: number, ry: number) =>
    `M${cx - rx} ${cy}A${rx} ${ry} 0 1 0 ${cx + rx} ${cy}A${rx} ${ry} 0 1 0 ${cx - rx} ${cy}Z`;
  switch (shape.localName) {
    case "path":
      return shape.getAttribute("d") ?? "";
    case "circle":
      return oval(number("cx"), number("cy"), number("r"), number("r"));
    case "ellipse":
      return oval(number("cx"), number("cy"), number("rx"), number("ry"));
    default: {
      const [x, y, w, h] = [number("x"), number("y"), number("width"), number("height")];
      const r = Math.min(number("rx") || number("ry"), w / 2, h / 2);
      if (r === 0) return `M${x} ${y}h${w}v${h}h${-w}Z`;
      const turn = (dx: number, dy: number) => `a${r} ${r} 0 0 1 ${dx} ${dy}`;
      const [across, down] = [w - 2 * r, h - 2 * r];
      return `M${x + r} ${y}h${across}${turn(r, r)}v${down}${turn(-r, r)}h${-across}${turn(-r, -r)}v${-down}${turn(r, -r)}Z`;
    }
  }
}

/** The gap between `node` and what is before it in its row, which its copy `root` stands without. */
function gapOver(node: Element, root: Element): number {
  const { display, rowGap } = root.parentElement ? getComputedStyle(root.parentElement) : { display: "", rowGap: "" };
  return node.previousElementSibling && /flex|grid/.test(display) ? Number.parseFloat(rowGap) || 0 : 0;
}

/** What stands between words `before` and those after them where a copy takes both. */
function between(before: MetalRect | undefined, after: MetalRect): "" | " " | "\n" {
  if (!before) return "";
  if (Math.abs(before[1] + before[3] / 2 - after[1] - after[3] / 2) > Math.min(before[3], after[3]) / 2) return "\n";
  return after[0] - before[0] - before[2] > 1.5 ? " " : "";
}

/** A column that is being dragged to another width is not laid out at each on the way: the app cuts its rows to it meanwhile. */
// motion-allow: waits for the column to stand still; nothing moves by it
const SETTLED_MS = 120;

export class Stage {
  private readonly paints = new Paints();
  /** A row was read that it could not lay out. */
  private missed = false;
  private node: HTMLElement | null = null;
  private width = 0;
  private watched: (() => void) | undefined;
  private readonly known = new WeakMap<MetalFace, readonly Spot[]>();

  private stale: (all: boolean) => void = () => {};

  /** `stale`: the rows it laid out are not as it would lay them out now; with `all`, any row may be. */
  watch(stale: (all: boolean) => void): () => void {
    this.stale = stale;
    return () => {
      this.stale = () => {};
    };
  }

  /** `node`: the column rows are laid out in (`.acpmux-thread`), once it is in the page. */
  readonly place = (node: HTMLElement | null): void => {
    this.watched?.();
    this.watched = undefined;
    this.node = node;
    if (!node) return;
    let wait: ReturnType<typeof setTimeout> | undefined;
    const sized = () => {
      const width = this.wide();
      if (width === 0 || width === this.width) return;
      const first = this.width === 0;
      this.width = width;
      clearTimeout(wait);
      if (first) this.again();
      else wait = setTimeout(() => this.again(), SETTLED_MS);
    };
    const loaded = () => this.stale(false);
    const sizes = new ResizeObserver(sized);
    sizes.observe(node);
    const { fonts } = node.ownerDocument;
    fonts?.addEventListener("loadingdone", loaded);
    this.watched = () => {
      clearTimeout(wait);
      sizes.disconnect();
      fonts?.removeEventListener("loadingdone", loaded);
    };
  };

  /** The theme changed: false when every row has to be read again. */
  recolor(): boolean {
    const { node } = this;
    if (!node || this.wide() === 0) return false;
    return this.paints.again((copy, read) => {
      node.append(copy);
      read();
      copy.remove();
    });
  }

  /** The colours the app has to hear of; `first`: it has none. */
  next(first: boolean): MetalPaints | undefined {
    return this.paints.next(first);
  }

  sent(paints: MetalPaints): void {
    this.paints.sent(paints);
  }

  /** How wide the column is now: 0 in a pane that is hidden, and where there is no layout. */
  private wide(): number {
    return this.node?.isConnected ? this.node.getBoundingClientRect().width : 0;
  }

  private again(): void {
    const { missed } = this;
    this.missed = false;
    this.stale(missed);
  }

  /** The column rows are laid out in, for one that stands there while the pointer is on it. */
  get at(): HTMLElement | null {
    return this.node;
  }

  /** The page's own of `face`'s spots. */
  spots(face: MetalFace): readonly Spot[] {
    return this.known.get(face) ?? [];
  }

  /** What `of`, which is in `host`, draws where it stands in a row of the transcript, how far under the row's top, and the room
   * it keeps under it. */
  face(of: Element, host: Element, about: FaceOf): Laid | undefined {
    if (!this.node || this.wide() === 0) {
      this.missed = true;
      return undefined;
    }
    const copy = new Copy(about.without);
    const row = this.node.ownerDocument.createElement("article");
    row.className = rowClass(about.row);
    copy.like = row.className;
    const over: Element[] = [];
    for (let at = of.parentElement; at && at !== host; at = at.parentElement) over.unshift(at);
    let into: Element = row;
    for (const one of over) {
      const next = copy.shallow(one);
      into.append(next);
      into = next;
    }
    const root = copy.deep(of);
    into.append(root);
    this.node.append(row);
    try {
      return this.read(row, root, copy, host, about);
    } finally {
      row.remove();
    }
  }

  private read(row: HTMLElement, root: Element, copy: Copy, host: Element, about: FaceOf) {
    const column = row.getBoundingClientRect();
    const page = hostGlassPageZoom(row.ownerDocument);
    const zoom = Math.abs(column.width / row.offsetWidth - page) < 0.01 ? page : 1;
    for (const preview of root.querySelectorAll(".cv-agentmsg__preview")) {
      // Its own row says so by its width, which it has none of off the document.
      preview.removeAttribute("data-squeezed");
      const { width } = preview.getBoundingClientRect();
      preview.toggleAttribute("data-squeezed", width / zoom < MIN_PREVIEW && Boolean(preview.textContent?.trim()));
      copy.like += preview.hasAttribute("data-squeezed") ? "|squeezed" : "";
    }
    const box = root.getBoundingClientRect();
    if (box.height <= 0) return undefined;
    const drawing = new Drawing({ x: column.left, y: box.top }, zoom, about.picture, root);
    const spots = this.pointed(root, copy, about);
    const order = new Map([...copy.of.keys()].map((node, at) => [node, at]));
    const like = `${copy.like}|${spots.map(({ copy: node }) => order.get(node)).join()}`;
    const [rest, ...pointed] = this.paints.of(
      like,
      row,
      drawing.paints,
      spots.map(({ copy: node }) => node),
    );
    // A spot that does nothing, and changes nothing, is none.
    const drawn = drawing.made.filter(
      ({ paint }) => paint === OWN || rest![paint] || pointed.some((slots) => slots[paint]),
    );
    const kept = spots.filter(
      ({ said }, at) => Object.keys(said).length > 0 || drawn.some(({ paint }) => pointed[at]![paint] !== rest![paint]),
    );
    const slotsOf = kept.map((spot) => pointed[spots.indexOf(spot)]!);
    let last: MetalRect | undefined;
    const at = drawn.map(({ paint, piece, words }): MetalPiece => {
      const c = rest![paint] ?? 0;
      const on = slotsOf.flatMap((slots, spot) => (slots[paint] === c ? [] : [[spot, slots[paint]!] as const]));
      const gap = words ? between(last, piece.r) : "";
      if (words) last = piece.r;
      const still = drawing.selects && words === "still";
      return { ...piece, c, ...(on.length > 0 && { on }), ...(gap && { gap }), ...(still && { still }) };
    });
    const place = ({ left, top, width, height }: DOMRect): MetalRect => {
      const [x, y] = [(left - column.left) / zoom, (top - box.top) / zoom];
      return [round(x), round(y), round(width / zoom), round(height / zoom)];
    };
    const face: MetalFace = {
      w: round(column.width / zoom),
      h: round(box.height / zoom),
      at,
      ...(kept.length > 0 && {
        spots: kept.map(({ copy: node, said }): MetalSpot => ({ r: [...node.getClientRects()].map(place), ...said })),
      }),
      ...(drawing.selects && { select: true as const }),
    };
    const all = kept.length ? [...host.querySelectorAll("*")] : [];
    this.known.set(
      face,
      kept.map(({ of }): Spot => {
        const part = menuPartAt(of);
        return { at: all.indexOf(of), ...(part && { part }) };
      }),
    );
    return {
      face,
      above: round((box.top - column.top) / zoom) + gapOver(copy.of.get(root)!, root),
      below: Number.parseFloat(getComputedStyle(root).marginBottom) || 0,
    };
  }

  /** What of the copy the pointer can be on, the last over those before it: the whole of it, a line that toggles, each of its
   * buttons, and what says more of itself. */
  private pointed(root: Element, copy: Copy, { press }: FaceOf) {
    type Said = Omit<MetalSpot, "r">;
    const spots: { copy: Element; of: HTMLElement; said: Said }[] = [];
    for (const [node, own] of copy.of) {
      if (!root.contains(node) || !(own instanceof HTMLElement) || !node.getClientRects().length) continue;
      const presses = node.matches(PRESSABLE);
      const action = presses || node.hasAttribute(HEADER_TOGGLE_ATTRIBUTE) ? press(own) : undefined;
      const title = firstLine(own.getAttribute("title") ?? "");
      const more = own.matches(CARDED);
      if (node !== root && action === undefined && !title && !more) continue;
      const words = own.textContent?.replace(/\s+/g, " ").trim();
      const label = presses ? own.getAttribute("aria-label") || words : undefined;
      // A glyph's name is its tooltip too (ui/Tooltip.tsx).
      const tip = title ? !repeatsLabel(node, title) && title : presses && !words && label;
      spots.push({
        copy: node,
        of: own,
        said: {
          ...(action !== undefined && { press: action }),
          ...(label && { label }),
          ...(tip && !more && { tip }),
          ...(more && { card: true as const }),
          ...(presses && own.matches("[aria-haspopup]") && { menu: true as const }),
          ...(presses && own.matches(":disabled, [aria-disabled='true']") && { off: true as const }),
        },
      });
    }
    return spots;
  }
}
