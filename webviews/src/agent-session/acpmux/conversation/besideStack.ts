// Where the rows stay in sight beside the bottom stack (conversation.css `--acpmux-beside-*`). The
// transcript's mask ends the view at the stack's top (`--acpmux-view-foot`), so a row the stack
// reaches over was cut along one straight line across the whole pane, its gutters and the card's
// rounded corners too: a reply's action icons lost their lower half beside the card's corner. The
// ChatGPT and Codex apps keep the row whole there and let the card itself cover it (Lucas,
// 2026-11-17: "this is the issue here, it gets clipped", "where as chatgpt allows it like this").
// So the mask gains a few layers over the stack's reach: each surface's two gutters down to the
// next surface (or its own bottom), and the room outside each top corner's curve. Under a surface's
// glass the rows stay out of sight, as before.

/// One of the stack's surfaces (the tray, the composer card), in the scroller's own coordinates.
export type StackSurface = {
  left: number;
  top: number;
  right: number;
  bottom: number;
  radiusLeft: number;
  radiusRight: number;
  /** The composer's card (`.acpmux-composer-box`), the one surface the dock band arms reach under. */
  card?: boolean;
};

/// How much of the transcript shows in the band at the stack's foot, the composer card and the quiet
/// row under it (dockBand.experiment.ts; Leo, 2026-11-22: "I KINDA HATE HOW MUCH SOLID + BLUR
/// THERE IS AT THE BOTTOM [...] OF THE BOX"). `height` is the scroller's own height: the pane's
/// bottom edge, where the quiet row ends.
export type DockBand = { arm: DockBandArm; height: number };
export type DockBandArm = "shipped" | "frost" | "frost-ramp" | "frost-through";

/// The ramp under the card in `frost-ramp`: the rows fade out over it, into the quiet row.
export const DOCK_BAND_RAMP = 16;

/// The extra mask layers: as many images as sizes and positions, comma-joined, or undefined for none.
export type BesideMask = { images: string; sizes: string; positions: string };

const SOLID = "linear-gradient(#000, #000)"; // colour-allow: a mask layer's alpha only, never painted
const RAMP = "linear-gradient(#000, transparent)"; // colour-allow: a mask ramp, alpha only
const px = (value: number) => `${Math.round(value * 2) / 2}px`;

/// The mask layers that keep the rows in sight beside `surfaces` (top to bottom, any order in),
/// in a scroller `width` wide. Undefined when nothing is beside them.
export function besideMask(surfaces: readonly StackSurface[], width: number, band?: DockBand): BesideMask | undefined {
  const sorted: StackSurface[] = [];
  for (let i = 0; i < surfaces.length; i += 1) {
    const s = surfaces[i]!;
    if (s.right > s.left && s.bottom > s.top) sorted.push(s);
  }
  const len = sorted.length;
  if (len === 0) return undefined;
  if (len === 2) {
    if (sorted[0]!.top > sorted[1]!.top) {
      const tmp = sorted[0]!;
      sorted[0] = sorted[1]!;
      sorted[1] = tmp;
    }
  } else if (len > 2) {
    // Stable insertion sort: stacks typically hold 2–6 surfaces.
    for (let i = 1; i < len; i += 1) {
      const cur = sorted[i]!;
      let j = i - 1;
      while (j >= 0 && sorted[j]!.top > cur.top) {
        sorted[j + 1] = sorted[j]!;
        j -= 1;
      }
      sorted[j + 1] = cur;
    }
  }
  const images: string[] = [];
  const sizes: string[] = [];
  const positions: string[] = [];
  const add = (image: string, x: number, y: number, w: number, h: number) => {
    if (w <= 0.25 || h <= 0.25) return;
    images.push(image);
    sizes.push(`${px(w)} ${px(h)}`);
    positions.push(`${px(x)} ${px(y)}`);
  };
  for (let at = 0; at < len; at += 1) {
    const surface = sorted[at]!;
    const next = at + 1 < len ? sorted[at + 1] : undefined;
    const previous = at > 0 ? sorted[at - 1] : undefined;
    // A surface's gutters run down to the next surface's top: the next one (the card under the
    // tray) covers its own sides from there.
    const end = next ? Math.min(next.top, surface.bottom) : surface.bottom;
    // A surface tucked under the one above it (the tray's foot under the card's top edge) keeps
    // that one's sides: until its foot, the gutters stay outside it too, and the corner room reaches
    // only to where it begins. A tray wider than the card hides the rows under its foot as well.
    const tucked = previous && previous.bottom > surface.top ? previous : undefined;
    const foot = tucked ? Math.min(tucked.bottom, end) : surface.top;
    if (tucked) {
      const rightEdge = Math.max(surface.right, tucked.right);
      add(SOLID, 0, surface.top, Math.min(surface.left, tucked.left), foot - surface.top);
      add(SOLID, rightEdge, surface.top, width - rightEdge, foot - surface.top);
    }
    add(SOLID, 0, foot, surface.left, end - foot);
    add(SOLID, surface.right, foot, width - surface.right, end - foot);
    const leftRoom = tucked ? Math.max(0, tucked.left - surface.left) : Infinity;
    const rightRoom = tucked ? Math.max(0, surface.right - tucked.right) : Infinity;
    const r = surface.radiusLeft;
    if (r > 0) {
      const rPx = px(r);
      add(
        `radial-gradient(circle ${rPx} at ${rPx} ${rPx}, transparent ${px(r - 0.5)}, #000 ${px(r + 0.5)})`, // colour-allow: mask alpha only
        surface.left,
        surface.top,
        Math.min(r, leftRoom),
        Math.min(r, surface.bottom - surface.top),
      );
    }
    const q = surface.radiusRight;
    if (q > 0) {
      const w = Math.min(q, rightRoom);
      const qPx = px(q);
      add(
        // The curve's centre is q in from the surface's right edge, so w - q from the piece's left.
        `radial-gradient(circle ${qPx} at ${px(w - q)} ${qPx}, transparent ${px(q - 0.5)}, #000 ${px(q + 0.5)})`, // colour-allow: mask alpha only
        surface.right - w,
        surface.top,
        w,
        Math.min(q, surface.bottom - surface.top),
      );
    }
    // The frost arms: the rows run on under the card, where its own glass frosts them (the one stack
    // material, composerStates.css; no blur of their own), and past its bottom edge as the arm says.
    if (surface.card && band && band.arm !== "shipped") {
      add(SOLID, surface.left, surface.top, surface.right - surface.left, surface.bottom - surface.top);
      const ramp =
        band.arm === "frost-ramp"
          ? Math.min(DOCK_BAND_RAMP, band.height - surface.bottom)
          : band.arm === "frost-through"
            ? band.height - surface.bottom
            : 0;
      add(RAMP, 0, surface.bottom, width, ramp);
    }
  }
  if (!images.length) return undefined;
  return { images: images.join(", "), sizes: sizes.join(", "), positions: positions.join(", ") };
}

/// A box drawn in a band of the stack (the "Needs your input" line's label and Dismiss, a waiting
/// question's card), in the scroller's own coordinates, with its corner radius.
export type BandHole = { left: number; top: number; right: number; bottom: number; radius: number };

type RectEdges = Pick<DOMRect, "left" | "top" | "right" | "bottom">;

/// The portion of `rect` that remains visible inside `clip`, or nothing when the clip removes it.
/// Pending asks use this while their section folds and clips a card whose layout rect still has its
/// old height (useBesideStack.ts).
export function clippedRect(rect: RectEdges, clip: RectEdges): RectEdges | undefined {
  const left = Math.max(rect.left, clip.left);
  const top = Math.max(rect.top, clip.top);
  const right = Math.min(rect.right, clip.right);
  const bottom = Math.min(rect.bottom, clip.bottom);
  return right > left && bottom > top ? { left, top, right, bottom } : undefined;
}

/// A part of the stack with no surface of its own (the asks stack: a quiet label line over a card),
/// from `top` to `bottom` across the pane, and the boxes it draws.
export type StackBand = { top: number; bottom: number; holes: readonly BandHole[] };

/// The mask layers that keep the rows in sight across `band`, everywhere but under its holes and
/// inside their rounded corners (Leo, 2026-11-17: "why do you have the entire row blanked out? don't
/// ever do that. this needs your input dismiss row erases things behind it"). The band is cut into
/// slices at each hole's top and bottom; each slice keeps the room between the holes it crosses.
export function bandMask(band: StackBand, width: number): BesideMask | undefined {
  if (band.bottom - band.top <= 0.25 || width <= 0.25) return undefined;
  const rawHoles = band.holes;
  const holes: BandHole[] = [];
  for (let i = 0; i < rawHoles.length; i += 1) {
    const hole = rawHoles[i]!;
    const left = hole.left > 0 ? hole.left : 0;
    const right = hole.right < width ? hole.right : width;
    if (right - left <= 0.25) continue;
    const top = hole.top > band.top ? hole.top : band.top;
    const bottom = hole.bottom < band.bottom ? hole.bottom : band.bottom;
    if (bottom - top <= 0.25) continue;
    holes.push({ left, right, top, bottom, radius: hole.radius });
  }
  const holeCount = holes.length;
  if (holeCount === 0) {
    return {
      images: SOLID,
      sizes: `${px(width)} ${px(band.bottom - band.top)}`,
      positions: `0px ${px(band.top)}`,
    };
  }
  const images: string[] = [];
  const sizes: string[] = [];
  const positions: string[] = [];
  const add = (image: string, x: number, y: number, w: number, h: number) => {
    if (w <= 0.25 || h <= 0.25) return;
    images.push(image);
    sizes.push(`${px(w)} ${px(h)}`);
    positions.push(`${px(x)} ${px(y)}`);
  };
  const edges = new Array<number>(2 + holeCount * 2);
  edges[0] = band.top;
  edges[1] = band.bottom;
  for (let i = 0; i < holeCount; i += 1) {
    const hole = holes[i]!;
    edges[2 + i * 2] = hole.top;
    edges[3 + i * 2] = hole.bottom;
  }
  edges.sort((a, b) => a - b);
  let edgeCount = 1;
  for (let i = 1; i < edges.length; i += 1) {
    if (edges[i] !== edges[edgeCount - 1]) edges[edgeCount++] = edges[i]!;
  }
  // Pre-sort a shallow copy by `left` once so every Y-slice scans without per-slice filter+sort.
  const byLeft = holeCount > 1 ? holes.slice().sort((a, b) => a.left - b.left) : holes;
  for (let at = 0; at + 1 < edgeCount; at += 1) {
    const top = edges[at]!;
    const bottom = edges[at + 1]!;
    const h = bottom - top;
    let x = 0;
    for (let i = 0; i < holeCount; i += 1) {
      const hole = byLeft[i]!;
      if (hole.top < bottom && hole.bottom > top) {
        add(SOLID, x, top, hole.left - x, h);
        if (hole.right > x) x = hole.right;
      }
    }
    add(SOLID, x, top, width - x, h);
  }
  // The room outside each hole's four rounded corners (in input hole order).
  for (let i = 0; i < holeCount; i += 1) {
    const hole = holes[i]!;
    const r = Math.min(hole.radius, (hole.right - hole.left) / 2, (hole.bottom - hole.top) / 2);
    if (r <= 0.5) continue;
    const rPx = px(r);
    const inner = px(r - 0.5);
    const outer = px(r + 0.5);
    const tail = `, transparent ${inner}, #000 ${outer})`; // colour-allow: mask alpha only
    add(`radial-gradient(circle ${rPx} at ${rPx} ${rPx}${tail}`, hole.left, hole.top, r, r);
    add(`radial-gradient(circle ${rPx} at 0px ${rPx}${tail}`, hole.right - r, hole.top, r, r);
    add(`radial-gradient(circle ${rPx} at ${rPx} 0px${tail}`, hole.left, hole.bottom - r, r, r);
    add(`radial-gradient(circle ${rPx} at 0px 0px${tail}`, hole.right - r, hole.bottom - r, r, r);
  }
  if (!images.length) return undefined;
  return { images: images.join(", "), sizes: sizes.join(", "), positions: positions.join(", ") };
}

/// Two sets of mask layers as one (either may be absent).
export function joinMasks(a: BesideMask | undefined, b: BesideMask | undefined): BesideMask | undefined {
  if (!a) return b;
  if (!b) return a;
  return {
    images: `${a.images}, ${b.images}`,
    sizes: `${a.sizes}, ${b.sizes}`,
    positions: `${a.positions}, ${b.positions}`,
  };
}
