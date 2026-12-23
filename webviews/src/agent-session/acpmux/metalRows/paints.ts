// The colours of what the page lays out for the app (face.ts), in one table the app keeps beside its own: a row names a slot of it
// for each thing it draws, and another for each spot the pointer may be on. Rows that look alike (the same elements and classes)
// share theirs, so few are read however long the chat is, and another theme changes the table alone: no row is laid out again.
import { parseComputedColor, type RGBA } from "../../../backdrop";
import { learnPointed, setPointed } from "./pointedStyles";
import type { MetalPaints } from "./schema";

/** What an element paints: its fill, its border or ring, its own words, a line under them, an icon, an outline's fill and stroke. */
export type PaintKind = "fill" | "edge" | "words" | "line" | "icon" | "shape" | "stroke";
export type Paint = { at: Element; kind: PaintKind };

type Slot = readonly [r: number, g: number, b: number, a: number];
const CLEAR: Slot = [0, 0, 0, 0];

/** A copy of what looks like this, and the slots of its paints: at rest, then under the pointer on each of its spots. */
type Look = { copy: Element; paints: readonly Paint[]; spots: readonly Element[]; slots: number[][] };

/** A ring: a shadow with no blur and no offset. */
const RING = /^(.+?) 0px 0px 0px (-?[\d.]+)px( inset)?$/;
/** The parts of a computed list, whose colours have commas of their own. */
const listed = (value: string) => value.split(/,\s*(?![^(]*\))/);

export type Edge = { width: number; color: string; outside: boolean };
/** The border or ring `style` draws around its box. */
export function edgeOf(style: CSSStyleDeclaration): Edge | undefined {
  const width = Number.parseFloat(style.borderTopWidth) || 0;
  if (width > 0 && style.borderTopStyle !== "none" && style.borderBottomWidth === style.borderTopWidth)
    return { width, color: style.borderTopColor, outside: false };
  if (style.boxShadow === "none" || !style.boxShadow) return undefined;
  for (const shadow of listed(style.boxShadow)) {
    const [, color, spread, inset] = RING.exec(shadow) ?? [];
    if (color && Number(spread) > 0) return { width: Number(spread), color, outside: inset === undefined };
  }
  return undefined;
}

/** An outline's gradient as one colour, its middle stop's. */
function gradient(at: Element, paint: string): string {
  const id = /^url\(["']?#([^"')]+)["']?\)/.exec(paint)?.[1];
  const stops = id ? [...(at.ownerDocument.getElementById(id)?.querySelectorAll("stop") ?? [])] : [];
  const stop = stops[Math.floor(stops.length / 2)];
  return stop ? getComputedStyle(stop).stopColor : "transparent";
}

export class Paints {
  private readonly table: Slot[] = [CLEAR];
  private readonly looks = new Map<string, Look>();
  private readonly read = new Map<string, RGBA>();
  /** How many of them the app has, and which edition of them. */
  private told = 0;
  private stale = false;

  /** The slots of `paints` in `copy`, which is laid out in the page and looks like `like`, for each of `spots`. */
  of(like: string, copy: Element, paints: readonly Paint[], spots: readonly Element[]): readonly (readonly number[])[] {
    const held = this.looks.get(like);
    if (held?.paints.length === paints.length && held.spots.length === spots.length) return held.slots;
    learnPointed(copy.ownerDocument);
    const look: Look = { copy, paints, spots, slots: [] };
    const [rest, ...pointed] = this.states(look);
    const slots = rest!.map((color) => this.slot(color));
    look.slots = [
      slots,
      ...pointed.map((colors) => colors.map((color, at) => (same(color, rest![at]!) ? slots[at]! : this.slot(color)))),
    ];
    this.looks.set(like, look);
    return look.slots;
  }

  /** The theme changed: `lay` puts a kept copy into the page for as long as `read` runs. False when what one draws is not only
   * of other colours now, and every row has to be read again. */
  again(lay: (copy: Element, read: () => void) => void): boolean {
    if (!this.looks.size) return true;
    this.read.clear();
    let whole = true;
    const next = [...this.table];
    for (const look of this.looks.values())
      lay(look.copy, () => {
        const states = this.states(look);
        states.forEach((colors, state) =>
          colors.forEach((color, at) => {
            const slot = look.slots[state]![at]!;
            const rests = state > 0 && slot === look.slots[0]![at];
            if (slot === 0 ? color[3] > 0 : rests && !same(color, states[0]![at]!)) whole = false;
            else if (slot > 0 && !rests) next[slot] = color;
          }),
        );
      });
    next.forEach((color, at) => {
      if (same(color, this.table[at]!)) return;
      this.table[at] = color;
      this.stale = true;
    });
    // The rows that are read again get slots of their own: those that wait for it keep theirs.
    if (!whole) this.looks.clear();
    return whole;
  }

  /** What the app has to hear of them. `first`: it has none. */
  next(first: boolean): MetalPaints | undefined {
    const from = first || this.stale ? 0 : this.told;
    return this.table.length > Math.max(from, 1) ? { from, list: this.table.slice(from) } : undefined;
  }

  sent({ from, list }: MetalPaints): void {
    this.told = from + list.length;
    this.stale = false;
  }

  private slot(color: Slot): number {
    return color[3] > 0 ? this.table.push(color) - 1 : 0;
  }

  /** Its paints at rest, then with the pointer on each of its spots. */
  private states({ copy, paints, spots }: Look): Slot[][] {
    const colors = () => {
      const shown = new Map<Element, number>();
      return paints.map((paint) => this.color(paint, copy, shown));
    };
    return [
      colors(),
      ...spots.map((spot) => {
        setPointed(spot, copy, true);
        const read = colors();
        setPointed(spot, copy, false);
        return read;
      }),
    ];
  }

  private color({ at, kind }: Paint, copy: Element, shown: Map<Element, number>): Slot {
    const style = getComputedStyle(at);
    const opacity = style.visibility === "visible" ? opacityOf(at, copy, shown) : 0;
    if (opacity === 0) return CLEAR;
    const color = this.parse(cssOf(at, kind, style), at);
    const alpha = Math.round(color.a * opacity * 10_000) / 10_000;
    const channel = (value: number) => Math.round(Math.min(255, Math.max(0, value)) * 100) / 100;
    return alpha > 0 ? [channel(color.r), channel(color.g), channel(color.b), alpha] : CLEAR;
  }

  /** `css` in sRGB, whatever space it is computed in. */
  private parse(css: string, at: Element): RGBA {
    const held = this.read.get(css);
    if (held) return held;
    let color = parseComputedColor(css);
    if (!color) {
      const probe = at.ownerDocument.createElement("span");
      probe.style.color = `color-mix(in srgb, ${css} 100%, transparent)`;
      at.ownerDocument.body.append(probe);
      color = parseComputedColor(getComputedStyle(probe).color);
      probe.remove();
    }
    color ??= { r: 0, g: 0, b: 0, a: 0 };
    this.read.set(css, color);
    return color;
  }
}

const same = (a: Slot, b: Slot) => a.every((channel, at) => channel === b[at]);

function cssOf(at: Element, kind: PaintKind, style: CSSStyleDeclaration): string {
  const own = (paint: string) =>
    paint === "none" ? "transparent" : paint.startsWith("url(") ? gradient(at, paint) : paint;
  switch (kind) {
    case "fill":
      return style.backgroundColor;
    case "edge":
      return edgeOf(style)?.color ?? "transparent";
    case "line":
      return style.textDecorationLine.includes("underline") ? style.textDecorationColor : "transparent";
    case "shape":
      return own(style.fill);
    case "stroke":
      return own(style.stroke);
    default:
      return style.color;
  }
}

/** How much of `at` shows, by its own opacity and that of what it is in. */
function opacityOf(at: Element, copy: Element, shown: Map<Element, number>): number {
  const held = shown.get(at);
  if (held !== undefined) return held;
  const own = Number(getComputedStyle(at).opacity);
  const over = at === copy || !at.parentElement ? 1 : opacityOf(at.parentElement, copy, shown);
  shown.set(at, own * over);
  return own * over;
}
