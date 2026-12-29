// The UI inspector's live label and hint, as a model (Leo, 2026-11-08: "you should be able to just
// see maybe some sort of preview as you're going and hovering"). While picking, a label beside the
// outline names the element (its component, else its tag, and a short selector), quotes its text and
// gives its size and key styles, so the person sees what a click would pick before clicking. A
// one-line hint says what the picker is for and which keys it takes.
//
// Where the label sits: beside the outline, never over it, and always whole on screen. Each
// placement is an order of sides to try; the first side where the label fits inside the viewport
// (its cross axis clamped to the edges) without touching the element wins. An element too big for
// any side (a whole column) takes the spot that covers it least. The hint keeps to the top edge and
// moves to the bottom when the pointer, the outline or the label is under it.
import { componentOf, selectorOf } from "./report";

/** How much the label says: one line; a name line and the text; or those and the key styles. */
export type LabelDensity = "compact" | "standard" | "card";
/** Where the label goes first: above the outline (flips below), below (flips above), at its side, or inside its corner. */
export type LabelPlacement = "above" | "below" | "side" | "inside";
export type LabelSide = "above" | "below" | "right" | "left" | "inside" | "over";

/**
 * The shipped label (gallery `agent-pane.ui-inspector` compares the rest): the card, because the
 * styles answer "what is this UI thing" and its three short lines still fit a narrow pane; above the
 * outline first, as the eye reads a name before the thing it names, flipping below at the top edge.
 */
export const UI_POINTER_LABEL_DENSITY: LabelDensity = "card";
export const UI_POINTER_LABEL_PLACEMENT: LabelPlacement = "above";

/** The label's and hint's distance from the viewport's edges, in CSS px. */
export const UI_POINTER_EDGE = 4;
/** The gap between the outline and the label. */
export const UI_POINTER_LABEL_GAP = 4;
/** How far around the hint the pointer, outline or label pushes it to the other edge. */
const HINT_CLEARANCE = 8;
/** The longest text quote the label shows, in characters. */
const SNIPPET_LIMIT = 80;

export type Box = { x: number; y: number; width: number; height: number };
type Size = { width: number; height: number };

const ORDER: Record<LabelPlacement, readonly LabelSide[]> = {
  above: ["above", "below", "right", "left"],
  below: ["below", "above", "right", "left"],
  side: ["right", "left", "above", "below"],
  inside: ["inside"],
};

const FALLBACK_ORDER: Record<LabelPlacement, readonly LabelSide[]> = {
  above: ["above", "below", "right", "left", "inside"],
  below: ["below", "above", "right", "left", "inside"],
  side: ["right", "left", "above", "below", "inside"],
  inside: ["inside", "inside"],
};

const clamp = (value: number, low: number, high: number) => (value < low ? low : value > high ? high : value);

function overlapAreaScalars(
  ax: number,
  ay: number,
  aw: number,
  ah: number,
  bx: number,
  by: number,
  bw: number,
  bh: number,
): number {
  const ox = Math.min(ax + aw, bx + bw) - Math.max(ax, bx);
  if (ox <= 0) return 0;
  const oy = Math.min(ay + ah, by + bh) - Math.max(ay, by);
  return oy <= 0 ? 0 : ox * oy;
}

/** Where the label goes for `target` (viewport px): its top-left corner and the side it took. */
export function placeLabel(
  target: Box,
  label: Size,
  view: Size,
  placement: LabelPlacement,
): { x: number; y: number; side: LabelSide } {
  /** The part of `box` inside the viewport (a box past an edge is measured from what shows). */
  const vw = view.width;
  const vh = view.height;
  const tx = clamp(target.x, 0, vw);
  const ty = clamp(target.y, 0, vh);
  const tw = clamp(target.x + target.width, 0, vw) - tx;
  const th = clamp(target.y + target.height, 0, vh) - ty;

  const lw = label.width;
  const lh = label.height;
  const minX = UI_POINTER_EDGE;
  const minY = UI_POINTER_EDGE;
  // The last top-left corner that keeps the label whole on screen; a label wider (or taller) than
  // the viewport has none, so its bound stays at the near edge: it starts there and runs past the far one.
  const lastX = vw - UI_POINTER_EDGE - lw;
  const lastY = vh - UI_POINTER_EDGE - lh;
  const maxX = minX > lastX ? minX : lastX;
  const maxY = minY > lastY ? minY : lastY;
  const gap = UI_POINTER_LABEL_GAP;

  const sides = ORDER[placement];
  for (let i = 0; i < sides.length; i += 1) {
    const side = sides[i]!;
    let ax: number;
    let ay: number;
    if (side === "above") {
      ax = clamp(tx, minX, maxX);
      ay = ty - gap - lh;
    } else if (side === "below") {
      ax = clamp(tx, minX, maxX);
      ay = ty + th + gap;
    } else if (side === "right") {
      ax = tx + tw + gap;
      ay = clamp(ty, minY, maxY);
    } else if (side === "left") {
      ax = tx - gap - lw;
      ay = clamp(ty, minY, maxY);
    } else {
      ax = clamp(tx + gap, minX, maxX);
      ay = clamp(ty + gap, minY, maxY);
    }
    if (
      ax >= minX &&
      ay >= minY &&
      ax <= lastX &&
      ay <= lastY &&
      (side === "inside" || overlapAreaScalars(ax, ay, lw, lh, tx, ty, tw, th) === 0)
    ) {
      return { x: ax, y: ay, side };
    }
  }

  // No side fits whole: every side's spot pulled on screen, the one that covers the element least.
  let bestX = minX;
  let bestY = minY;
  let bestArea = Number.POSITIVE_INFINITY;
  const fallback = FALLBACK_ORDER[placement];
  for (let i = 0; i < fallback.length; i += 1) {
    const side = fallback[i]!;
    let ax: number;
    let ay: number;
    if (side === "above") {
      ax = clamp(tx, minX, maxX);
      ay = ty - gap - lh;
    } else if (side === "below") {
      ax = clamp(tx, minX, maxX);
      ay = ty + th + gap;
    } else if (side === "right") {
      ax = tx + tw + gap;
      ay = clamp(ty, minY, maxY);
    } else if (side === "left") {
      ax = tx - gap - lw;
      ay = clamp(ty, minY, maxY);
    } else {
      ax = clamp(tx + gap, minX, maxX);
      ay = clamp(ty + gap, minY, maxY);
    }
    const x = clamp(ax, minX, maxX);
    const y = clamp(ay, minY, maxY);
    const area = overlapAreaScalars(x, y, lw, lh, tx, ty, tw, th);
    if (area < bestArea) {
      bestX = x;
      bestY = y;
      bestArea = area;
    }
  }
  return { x: bestX, y: bestY, side: "over" };
}

/** The edge the hint takes: the top, unless something it must not cover is there and not at the bottom. */
export function hintEdge(hint: Size, view: Size, obstacles: readonly Box[]): "top" | "bottom" {
  const bx = (view.width - hint.width) / 2 - HINT_CLEARANCE;
  const bx2 = bx + hint.width + 2 * HINT_CLEARANCE;
  const height = hint.height + 2 * HINT_CLEARANCE;
  const topY = UI_POINTER_EDGE - HINT_CLEARANCE;
  const topY2 = topY + height;
  const bottomY = view.height - UI_POINTER_EDGE - hint.height - HINT_CLEARANCE;
  const bottomY2 = bottomY + height;
  let coversTop = false;
  let coversBottom = false;
  for (let i = 0; i < obstacles.length; i += 1) {
    const o = obstacles[i]!;
    if (o.x > bx2 || bx > o.x + o.width) continue;
    const oy = o.y;
    const oy2 = oy + o.height;
    if (!coversTop && oy <= topY2 && topY <= oy2) coversTop = true;
    if (!coversBottom && oy <= bottomY2 && bottomY <= oy2) coversBottom = true;
    if (coversTop && coversBottom) return "top";
  }
  return coversTop ? "bottom" : "top";
}

/** What the label says about an element. `snippet` is null for an element with no text. */
export type LabelFacts = {
  name: string;
  selector: string;
  snippet: string | null;
  size: string;
  font: string;
  color: string;
  display: string;
};

/** The short selector the label shows: the tag with the id, test id or first class that names it. */
function shortSelector(element: Element): string {
  const tag = element.localName || "element";
  const selector = selectorOf(element);
  if (selector.startsWith("#")) return `${tag}${selector}`;
  if (selector === tag && element.classList.length > 0) return `${tag}.${element.classList[0]}`;
  return selector;
}

export function labelFacts(element: Element): LabelFacts {
  const view = element.ownerDocument.defaultView ?? window;
  const rect = element.getBoundingClientRect();
  const computed = view.getComputedStyle(element);
  const text = ((element as HTMLElement).innerText ?? element.textContent ?? "").replace(/\s+/g, " ").trim();
  return {
    name: componentOf(element) ?? (element.localName || "element"),
    selector: shortSelector(element),
    snippet: text ? (text.length > SNIPPET_LIMIT ? `${text.slice(0, SNIPPET_LIMIT - 1)}…` : text) : null,
    size: `${Math.round(rect.width)}×${Math.round(rect.height)}`,
    font: `${computed.fontSize} ${computed.fontWeight}`,
    color: computed.color,
    display: computed.display,
  };
}
