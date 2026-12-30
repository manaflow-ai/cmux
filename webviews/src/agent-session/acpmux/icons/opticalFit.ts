import { ROW_VIEWBOX } from "./iconSize";
import type { IconLayer } from "./types";

/// A fitted row icon's ink, stroke included, spans this many units of the row's 19-unit crop on its
/// longer side, so a wide glyph (a Mac) and a tall one (a phone) read as one size in an icon column.
export const INK_BOX = 17;
/// The crop a row icon draws in (ROW_VIEWBOX's width).
const ROW_SPAN = 19;
const DEFAULT_STROKE = 1.5;

type Box = { x0: number; y0: number; x1: number; y1: number };

const cubicAt = (p0: number, p1: number, p2: number, p3: number, t: number) => {
  const u = 1 - t;
  return u * u * u * p0 + 3 * u * u * t * p1 + 3 * u * t * t * p2 + t * t * t * p3;
};

function addPoint(box: Box, x: number, y: number): void {
  if (x < box.x0) box.x0 = x;
  if (y < box.y0) box.y0 = y;
  if (x > box.x1) box.x1 = x;
  if (y > box.y1) box.y1 = y;
}

function addCubicAxisExtremaX(box: Box, p0: number, p1: number, p2: number, p3: number, y: number): void {
  const a = -p0 + 3 * p1 - 3 * p2 + p3;
  const b = 2 * (p0 - 2 * p1 + p2);
  const c = p1 - p0;
  if (Math.abs(a) < 1e-9) {
    if (Math.abs(b) > 1e-9) {
      const t = -c / b;
      if (t > 0 && t < 1) addPoint(box, cubicAt(p0, p1, p2, p3, t), y);
    }
    return;
  }
  const disc = b * b - 4 * a * c;
  if (disc >= 0) {
    const sq = Math.sqrt(disc);
    const t1 = (-b + sq) / (2 * a);
    if (t1 > 0 && t1 < 1) addPoint(box, cubicAt(p0, p1, p2, p3, t1), y);
    const t2 = (-b - sq) / (2 * a);
    if (t2 > 0 && t2 < 1) addPoint(box, cubicAt(p0, p1, p2, p3, t2), y);
  }
}

function addCubicAxisExtremaY(box: Box, x: number, p0: number, p1: number, p2: number, p3: number): void {
  const a = -p0 + 3 * p1 - 3 * p2 + p3;
  const b = 2 * (p0 - 2 * p1 + p2);
  const c = p1 - p0;
  if (Math.abs(a) < 1e-9) {
    if (Math.abs(b) > 1e-9) {
      const t = -c / b;
      if (t > 0 && t < 1) addPoint(box, x, cubicAt(p0, p1, p2, p3, t));
    }
    return;
  }
  const disc = b * b - 4 * a * c;
  if (disc >= 0) {
    const sq = Math.sqrt(disc);
    const t1 = (-b + sq) / (2 * a);
    if (t1 > 0 && t1 < 1) addPoint(box, x, cubicAt(p0, p1, p2, p3, t1));
    const t2 = (-b - sq) / (2 * a);
    if (t2 > 0 && t2 < 1) addPoint(box, x, cubicAt(p0, p1, p2, p3, t2));
  }
}

/// Read the next SVG path number in `d` within `[pos, limit)` matching `/-?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?/`.
/// Returns `-1` when none remains; writes the parsed value into `numOut[0]`.
const numOut = [0];
function nextNumber(d: string, pos: number, limit: number): number {
  let i = pos;
  while (i < limit) {
    let start = i;
    let c = d.charCodeAt(i);
    if (c === 45) {
      if (i + 1 >= limit) return -1;
      const n = d.charCodeAt(i + 1);
      if ((n < 48 || n > 57) && n !== 46) {
        i += 1;
        continue;
      }
      i += 1;
      c = n;
    }
    if (c >= 48 && c <= 57) {
      i += 1;
      while (i < limit) {
        const k = d.charCodeAt(i);
        if (k < 48 || k > 57) break;
        i += 1;
      }
      if (i < limit && d.charCodeAt(i) === 46) {
        i += 1;
        while (i < limit) {
          const k = d.charCodeAt(i);
          if (k < 48 || k > 57) break;
          i += 1;
        }
      }
    } else if (c === 46 && i + 1 < limit) {
      const n = d.charCodeAt(i + 1);
      if (n < 48 || n > 57) {
        i += 1;
        continue;
      }
      i += 2;
      while (i < limit) {
        const k = d.charCodeAt(i);
        if (k < 48 || k > 57) break;
        i += 1;
      }
    } else {
      i += 1;
      continue;
    }
    if (i < limit) {
      const e = d.charCodeAt(i);
      if (e === 101 || e === 69) {
        let j = i + 1;
        if (j < limit) {
          const s = d.charCodeAt(j);
          if (s === 43 || s === 45) j += 1;
        }
        if (j < limit) {
          const k = d.charCodeAt(j);
          if (k >= 48 && k <= 57) {
            i = j + 1;
            while (i < limit) {
              const m = d.charCodeAt(i);
              if (m < 48 || m > 57) break;
              i += 1;
            }
          }
        }
      }
    }
    numOut[0] = Number(d.slice(start, i));
    return i;
  }
  return -1;
}

function isCmdChar(code: number): boolean {
  const lower = code | 32;
  return lower === 109 || lower === 108 || lower === 99 || lower === 122;
}

/// The exact geometric bounds of one path (the pack uses only absolute M, L, C and Z), with no stroke.
function pathBounds(d: string, box: Box) {
  const len = d.length;
  let x = 0;
  let y = 0;
  let i = 0;
  while (i < len) {
    const code = d.charCodeAt(i);
    if (!isCmdChar(code)) {
      i += 1;
      continue;
    }
    const op = code | 32;
    let end = i + 1;
    while (end < len && !isCmdChar(d.charCodeAt(end))) end += 1;
    if (op === 109 || op === 108) {
      let pos = i + 1;
      while (pos < end) {
        pos = nextNumber(d, pos, end);
        if (pos < 0) break;
        const nx = numOut[0]!;
        pos = nextNumber(d, pos, end);
        if (pos < 0) break;
        x = nx;
        y = numOut[0]!;
        addPoint(box, x, y);
      }
    } else if (op === 99) {
      let pos = i + 1;
      while (pos < end) {
        pos = nextNumber(d, pos, end);
        if (pos < 0) break;
        const x1 = numOut[0]!;
        pos = nextNumber(d, pos, end);
        if (pos < 0) break;
        const y1 = numOut[0]!;
        pos = nextNumber(d, pos, end);
        if (pos < 0) break;
        const x2 = numOut[0]!;
        pos = nextNumber(d, pos, end);
        if (pos < 0) break;
        const y2 = numOut[0]!;
        pos = nextNumber(d, pos, end);
        if (pos < 0) break;
        const x3 = numOut[0]!;
        pos = nextNumber(d, pos, end);
        if (pos < 0) break;
        const y3 = numOut[0]!;
        addCubicAxisExtremaX(box, x, x1, x2, x3, y);
        addCubicAxisExtremaY(box, x, y, y1, y2, y3);
        x = x3;
        y = y3;
        addPoint(box, x, y);
      }
    }
    i = end;
  }
}

/// The drawn layers' geometric bounds (erasing layers excluded) and their widest stroke, or nothing
/// for an empty drawing.
export function inkBounds(layers: readonly IconLayer[]): (Box & { stroke: number }) | undefined {
  const box: Box = { x0: Infinity, y0: Infinity, x1: -Infinity, y1: -Infinity };
  let stroke = 0;
  for (const layer of layers) {
    if (layer.op !== "stroke" && layer.op !== "fill") continue;
    pathBounds(layer.d, box);
    if (layer.op === "stroke") stroke = Math.max(stroke, layer.w ?? DEFAULT_STROKE);
  }
  return Number.isFinite(box.x0) ? { ...box, stroke } : undefined;
}

const fits = new WeakMap<readonly IconLayer[], { viewBox: string; layers: IconLayer[] }>();

/// A row icon fitted to the icon column: its ink centred on the slot and scaled so its longer side
/// spans INK_BOX units of the row crop, with every stroke widened or narrowed by the inverse scale so
/// it draws at the pack's weight. Glyphs drawn to different extents (a short Mac, a phone taller than
/// the crop) then share one optical size, centre and stroke.
export function opticalRowFit(layers: IconLayer[]): { viewBox: string; layers: IconLayer[] } {
  const cached = fits.get(layers);
  if (cached) return cached;
  const ink = inkBounds(layers);
  let fit = { viewBox: ROW_VIEWBOX, layers };
  if (ink) {
    const longest = Math.max(ink.x1 - ink.x0, ink.y1 - ink.y0);
    const stroke = ink.stroke || 0;
    // Units of the drawing per unit of the row crop: the geometry spans INK_BOX less one stroke.
    const scale = longest > 0 ? longest / (INK_BOX - stroke) : 1;
    const span = ROW_SPAN * scale;
    const cx = (ink.x0 + ink.x1) / 2;
    const cy = (ink.y0 + ink.y1) / 2;
    const round = (v: number) => Math.round(v * 1000) / 1000;
    fit = {
      viewBox: `${round(cx - span / 2)} ${round(cy - span / 2)} ${round(span)} ${round(span)}`,
      layers: layers.map((layer) =>
        layer.op === "stroke" || layer.op === "clearStroke"
          ? { ...layer, w: round((layer.w ?? DEFAULT_STROKE) * scale) }
          : layer,
      ),
    };
  }
  fits.set(layers, fit);
  return fit;
}
