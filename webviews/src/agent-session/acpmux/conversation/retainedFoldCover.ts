// Retained rows can have different fold clocks: a slide, a delayed slide, a dip, or the
// two stationary pictures of a swap. Bound their painted boxes without changing those clocks.
import { bezierAt, type CubicBezier } from "../../../ui/cubicBezier";

export type RetainedFoldPath = {
  node: HTMLElement;
  from: number;
  to: number;
  height: number;
  delay: number;
  ms: number;
  easing: string;
  mode: "move" | "jump" | "start" | "end";
  clip: Keyframe[];
  movable: boolean;
  snapshot?: boolean;
};

export type RetainedFoldEnvelope = {
  frames: Keyframe[];
  duration: number;
  easing: string;
  delay: number;
};

type Range = { low: number; high: number };
type Curve = {
  range: (low: number, high: number) => Range;
  monotone: boolean;
};
const unit = (n: number) => Math.max(0, Math.min(1, n));
const span = (a: number, b: number): Range => ({ low: Math.min(a, b), high: Math.max(a, b) });
const inset = (top: number, bottom: number) => `inset(${top}px -4096px ${bottom}px -4096px)`;
// CSS keyword definitions for interpreting an existing animation, not motion choices.
const cssCurves: Record<string, CubicBezier> = {
  ease: [0.25, 0.1, 0.25, 1],
  "ease-in": [0.42, 0, 1, 1],
  "ease-out": [0, 0, 0.58, 1],
  "ease-in-out": [0.42, 0, 0.58, 1],
};
export const MAX_CURVES = 64;
const curves = new Map<string, Curve>();
const WHITESPACE_RE = /\s+/;
const CUBIC_BEZIER_RE = /^cubic-bezier\(([^)]+)\)$/;
const LINEAR_EASING_RE = /^linear\(([^)]+)\)$/;
const INSET_RE = /^inset\(([^)]+)\)/;
const ZERO_CLIP_SIDES = { top: 0, bottom: 0 };
const ZERO_CLIP_RANGE = { top: 0, bottom: 0, minTop: 0, minBottom: 0 };

// CSS linear() allows zero, one or two input percentages per output, with
// omitted positions distributed between their specified neighbours. Duplicate
// positions describe a jump; both sides count when bounding an interval.
function parseLinearStops(stops: readonly string[]): { x: number; y: number }[] | undefined {
  const points: { x?: number; y: number }[] = [];
  for (let s = 0; s < stops.length; s += 1) {
    const parts = stops[s]!.trim().split(WHITESPACE_RE);
    const y = Number(parts[0]);
    if (!Number.isFinite(y) || parts.length > 3) return undefined;
    if (parts.length === 1) {
      points.push({ y });
    } else {
      for (let i = 1; i < parts.length; i += 1) {
        const position = parts[i]!;
        if (!position.endsWith("%")) return undefined;
        const x = Number(position.slice(0, -1)) / 100;
        if (!Number.isFinite(x)) return undefined;
        points.push({ x, y });
      }
    }
  }
  if (points.length < 2) return undefined;
  points[0]!.x ??= 0;
  points[points.length - 1]!.x ??= 1;
  let previous = points[0]!.x!;
  for (const point of points)
    if (point.x !== undefined) {
      point.x = Math.max(previous, point.x);
      previous = point.x;
    }
  let left = 0;
  for (let right = 1; right < points.length; right += 1) {
    if (points[right]!.x === undefined) continue;
    for (let at = left + 1; at < right; at += 1)
      points[at]!.x = points[left]!.x! + ((points[right]!.x! - points[left]!.x!) * (at - left)) / (right - left);
    left = right;
  }
  return points as { x: number; y: number }[];
}

function curve(text: string): Curve {
  const cached = curves.get(text);
  if (cached) {
    curves.delete(text);
    curves.set(text, cached);
    return cached;
  }
  const easing = text.trim();
  let result: Curve;
  if (easing === "linear") {
    result = { range: (a, b) => span(unit(a), unit(b)), monotone: true };
  } else {
    // Unlike the curve editor's parser, CSS permits arbitrary y control points. Include
    // derivative roots, so an overshooting custom curve is bounded by its extrema too.
    let bezier: CubicBezier | undefined = cssCurves[easing];
    if (!bezier) {
      const cubicMatch = CUBIC_BEZIER_RE.exec(easing);
      if (cubicMatch) {
        const raw = cubicMatch[1]!.split(",");
        if (raw.length === 4) {
          const c0 = Number(raw[0]);
          const c1 = Number(raw[1]);
          const c2 = Number(raw[2]);
          const c3 = Number(raw[3]);
          if (Number.isFinite(c0) && Number.isFinite(c1) && Number.isFinite(c2) && Number.isFinite(c3)) {
            bezier = [c0, c1, c2, c3];
          }
        }
      }
    }
    if (bezier) {
      const [x1, y1, x2, y2] = bezier;
      const a = 3 * y1 - 3 * y2 + 1;
      const b = 2 * (y2 - 2 * y1);
      const c = y1;
      const extrema: number[] = [];
      const pushRoot = (t: number) => {
        if (t > 0 && t < 1) {
          const u = 1 - t;
          extrema.push(3 * u * u * t * x1 + 3 * u * t * t * x2 + t * t * t);
        }
      };
      if (Math.abs(a) < 1e-12) {
        if (Math.abs(b) >= 1e-12) pushRoot(-c / b);
      } else {
        const disc = b * b - 4 * a * c;
        if (disc >= 0) {
          const rootDisc = Math.sqrt(disc);
          pushRoot((-b - rootDisc) / (2 * a));
          pushRoot((-b + rootDisc) / (2 * a));
        }
      }
      result = {
        range: (low, high) => {
          const a = unit(low);
          const b = unit(high);
          const va = bezierAt(bezier, a);
          const vb = bezierAt(bezier, b);
          let minVal = va < vb ? va : vb;
          let maxVal = va > vb ? va : vb;
          for (let i = 0; i < extrema.length; i += 1) {
            const x = extrema[i]!;
            if (x > a && x < b) {
              const vx = bezierAt(bezier, x);
              if (vx < minVal) minVal = vx;
              if (vx > maxVal) maxVal = vx;
            }
          }
          return { low: minVal, high: maxVal };
        },
        monotone: extrema.length === 0 && y1 >= 0 && y2 <= 1,
      };
    } else {
      const linearMatch = LINEAR_EASING_RE.exec(easing);
      let linear: string[] | undefined;
      if (linearMatch) {
        const raw = linearMatch[1]!.split(",");
        linear = [];
        for (let i = 0; i < raw.length; i += 1) linear.push(raw[i]!.trim());
      }
      const points = linear ? parseLinearStops(linear) : undefined;
      if (points) {
        const value = (input: number) => {
          const x = unit(input);
          let low = 0;
          while (low < points.length - 2 && points[low + 1]!.x <= x) low += 1;
          // CSS extrapolates from its first/last nonzero interval outside the stops.
          if (x < points[0]!.x) while (low < points.length - 2 && points[low + 1]!.x === points[low]!.x) low += 1;
          let high = low + 1;
          while (high < points.length - 1 && points[high]!.x === points[low]!.x) high += 1;
          const a = points[low]!;
          const b = points[high]!;
          return b.x === a.x ? b.y : a.y + ((b.y - a.y) * (x - a.x)) / (b.x - a.x);
        };
        let nonDecreasing = value(0) === 0 && value(1) === 1;
        if (nonDecreasing) {
          for (let i = 1; i < points.length; i += 1) {
            if (points[i]!.y < points[i - 1]!.y) {
              nonDecreasing = false;
              break;
            }
          }
        }
        result = {
          range: (a, b) => {
            const ua = unit(a);
            const ub = unit(b);
            const va = value(a);
            const vb = value(b);
            let minVal = va < vb ? va : vb;
            let maxVal = va > vb ? va : vb;
            for (let i = 0; i < points.length; i += 1) {
              const point = points[i]!;
              if (point.x >= ua && point.x <= ub) {
                if (point.y < minVal) minVal = point.y;
                if (point.y > maxVal) maxVal = point.y;
              }
            }
            return { low: minVal, high: maxVal };
          },
          monotone: nonDecreasing,
        };
      } else {
        // steps() stays in [0,1]. A linear() with explicit stops can overshoot; its
        // output values bound the entire interpolation, even without parsing its stops.
        let minVal = 0;
        let maxVal = 1;
        if (linear) {
          for (let i = 0; i < linear.length; i += 1) {
            const parsed = Number.parseFloat(linear[i]!);
            if (Number.isFinite(parsed)) {
              if (parsed < minVal) minVal = parsed;
              if (parsed > maxVal) maxVal = parsed;
            }
          }
        }
        const bounds = { low: minVal, high: maxVal };
        result = { range: () => bounds, monotone: false };
      }
    }
  }
  // The app's finite easing palette is reused every pass; evict oldest custom entries in LRU order.
  while (curves.size >= MAX_CURVES) {
    const oldest = curves.keys().next().value;
    if (oldest === undefined) break;
    curves.delete(oldest);
  }
  curves.set(text, result);
  return result;
}

function clipSides(frame: Keyframe): { top: number; bottom: number } {
  const raw = frame.clipPath;
  if (raw == null) return ZERO_CLIP_SIDES;
  const match = INSET_RE.exec(typeof raw === "string" ? raw : String(raw));
  if (!match) return ZERO_CLIP_SIDES;
  const body = match[1]!;
  const len = body.length;
  let pos = 0;
  let tokenIndex = 0;
  let firstVal: number | undefined;
  let thirdVal: number | undefined;
  // Parse at most the first 3 whitespace-separated tokens (top, right, bottom) without split/map arrays.
  while (pos < len && tokenIndex < 3) {
    let end = pos;
    while (end < len) {
      const ch = body.charCodeAt(end);
      if (ch === 32 || ch === 9 || ch === 10 || ch === 13 || ch === 12 || ch === 11) break;
      end += 1;
    }
    if (tokenIndex === 0) firstVal = Number.parseFloat(body.slice(pos, end));
    else if (tokenIndex === 2) thirdVal = Number.parseFloat(body.slice(pos, end));
    tokenIndex += 1;
    if (end >= len) break;
    pos = end;
    while (pos < len) {
      const ch = body.charCodeAt(pos);
      if (ch !== 32 && ch !== 9 && ch !== 10 && ch !== 13 && ch !== 12 && ch !== 11) break;
      pos += 1;
    }
  }
  const topRaw = firstVal ?? 0;
  const bottomRaw = thirdVal ?? firstVal ?? 0;
  return { top: Math.max(0, topRaw), bottom: Math.max(0, bottomRaw) };
}

function clipRange(path: RetainedFoldPath, low: number, high: number) {
  const frames = path.clip;
  if (frames.length === 0) return ZERO_CLIP_RANGE;
  const progress = curve(path.mode === "jump" ? "linear" : path.easing).range(low, high);
  let top = 0;
  let minTop = Infinity;
  let bottom = 0;
  let minBottom = Infinity;
  const take = (a: { top: number; bottom: number }, b: { top: number; bottom: number }, range: Range) => {
    const upper = span(a.top + (b.top - a.top) * range.low, a.top + (b.top - a.top) * range.high);
    top = Math.max(top, upper.high);
    minTop = Math.min(minTop, upper.low);
    const ends = span(a.bottom + (b.bottom - a.bottom) * range.low, a.bottom + (b.bottom - a.bottom) * range.high);
    bottom = Math.max(bottom, ends.high);
    minBottom = Math.min(minBottom, ends.low);
  };
  // Animation-level easing can overshoot its keyframe interval. A two-frame
  // clip extrapolates there too; clamping its progress would reopen the baseline
  // top cover (or bottom reveal) while a custom spring is still outside [0,1].
  if (
    frames.length === 2 &&
    (frames[0]!.offset ?? 0) === 0 &&
    (frames[1]!.offset ?? 1) === 1 &&
    (!frames[0]!.easing || frames[0]!.easing === "linear")
  ) {
    take(clipSides(frames[0]!), clipSides(frames[1]!), progress);
    return { top, bottom, minTop: Math.max(0, minTop), minBottom: Math.max(0, minBottom) };
  }
  for (let i = 0; i < frames.length - 1; i += 1) {
    const start = frames[i]!.offset ?? i / (frames.length - 1);
    const end = frames[i + 1]!.offset ?? (i + 1) / (frames.length - 1);
    if (end < progress.low || start > progress.high) continue;
    const range =
      end === start
        ? { low: 0, high: 1 }
        : curve(frames[i]!.easing ?? "linear").range(
            (Math.max(start, progress.low) - start) / (end - start),
            (Math.min(end, progress.high) - start) / (end - start),
          );
    take(clipSides(frames[i]!), clipSides(frames[i + 1]!), range);
  }
  if (!Number.isFinite(minBottom)) {
    const sides = clipSides(frames[progress.low >= 1 ? frames.length - 1 : 0]!);
    return { ...sides, minTop: sides.top, minBottom: sides.bottom };
  }
  return { top, bottom, minTop: Math.max(0, minTop), minBottom: Math.max(0, minBottom) };
}

function topRange(path: RetainedFoldPath, low: number, high: number): Range {
  if (!path.movable || path.mode === "end") return span(path.to, path.to);
  if (path.mode === "start") return span(path.from, path.from);
  if (path.mode === "jump") {
    if (high < 0.35) return span(path.from, path.from);
    if (low >= 0.35) return span(path.to, path.to);
    return span(path.from, path.to);
  }
  const progress = curve(path.easing).range(low, high);
  return span(path.from + (path.to - path.from) * progress.low, path.from + (path.to - path.from) * progress.high);
}

/** One group is one retained row; its live node and swap snapshot never cover each other. */
export function retainedFoldCover(
  groups: readonly (readonly RetainedFoldPath[])[],
): Map<HTMLElement, RetainedFoldEnvelope> {
  const output = new Map<HTMLElement, RetainedFoldEnvelope>();
  const paths: RetainedFoldPath[] = [];
  const statics: { owner: number; top: number; bottom: number }[] = [];
  let first: RetainedFoldPath | undefined;
  let sharedCandidates = true;
  for (let owner = 0; owner < groups.length; owner += 1) {
    const group = groups[owner]!;
    for (let j = 0; j < group.length; j += 1) {
      const path = group[j]!;
      paths.push(path);
      if (path.movable) {
        if (!first) first = path;
        if (sharedCandidates) {
          if (
            path.mode !== "move" ||
            path.delay !== first.delay ||
            path.ms !== first.ms ||
            path.easing !== first.easing ||
            path.clip.length > 2
          ) {
            sharedCandidates = false;
          } else {
            for (let k = 0; k < path.clip.length; k += 1) {
              const frameEasing = path.clip[k]!.easing;
              if (frameEasing && frameEasing !== "linear") {
                sharedCandidates = false;
                break;
              }
            }
          }
        }
      } else if (path.height > 0) {
        statics.push({ owner, top: path.to, bottom: path.to + path.height });
      }
    }
  }
  if (!first) return output;
  // A visible row that does not move is still an obstacle, even when DOM order
  // temporarily puts a moving row on its other side. Keep the static text whole
  // and clip the mover against its nearest stationary neighbours at the landing.
  const above = statics;
  const below = statics.length > 1 ? statics.slice() : statics;
  if (statics.length > 1) {
    above.sort((a, b) => a.bottom - b.bottom);
    below.sort((a, b) => a.top - b.top);
  }
  const staticBounds = new Map<RetainedFoldPath, { above: number; below: number }>();
  for (let owner = 0; owner < groups.length; owner += 1) {
    const group = groups[owner]!;
    for (let j = 0; j < group.length; j += 1) {
      const path = group[j]!;
      if (!path.movable) continue;
      let low = 0;
      let high = above.length;
      while (low < high) {
        const middle = (low + high) >>> 1;
        if (above[middle]!.bottom <= path.to) low = middle + 1;
        else high = middle;
      }
      let at = low - 1;
      // One live row and its snapshot form a group. A stationary live row must not
      // cover its own snapshot; there is at most one stationary entry per group.
      if (above[at]?.owner === owner) at -= 1;
      const upper = above[at]?.bottom ?? -Infinity;
      low = 0;
      high = below.length;
      while (low < high) {
        const middle = (low + high) >>> 1;
        if (below[middle]!.top < path.to + path.height) low = middle + 1;
        else high = middle;
      }
      if (below[low]?.owner === owner) low += 1;
      staticBounds.set(path, { above: upper, below: below[low]?.top ?? Infinity });
    }
  }

  // A common monotone clock has an exact endpoint proof: each box and its clip use
  // the same progress. Keep the existing curve and fractional clip in that case.
  const shared = sharedCandidates && curve(first.easing).monotone;
  if (shared) {
    let lowerFrom = Infinity;
    let lowerTo = Infinity;
    for (let i = groups.length - 1; i >= 0; i -= 1) {
      for (const path of groups[i]!) {
        if (!path.movable) continue;
        const start = clipSides(path.clip[0] ?? {});
        const end = clipSides(path.clip.at(-1) ?? {});
        const stationary = staticBounds.get(path)!;
        const topFrom = Math.max(start.top, stationary.above - path.from, 0);
        const topTo = Math.max(end.top, stationary.above - path.to, 0);
        const bottomFrom = Math.max(start.bottom, path.from + path.height - Math.min(lowerFrom, stationary.below), 0);
        const bottomTo = Math.max(end.bottom, path.to + path.height - Math.min(lowerTo, stationary.below), 0);
        if (topFrom > start.top || topTo > end.top || bottomFrom > start.bottom || bottomTo > end.bottom)
          output.set(path.node, {
            frames: [{ clipPath: inset(topFrom, bottomFrom) }, { clipPath: inset(topTo, bottomTo) }],
            duration: first.ms,
            easing: first.easing,
            delay: first.delay,
          });
      }
      for (const path of groups[i]!) {
        if (!path.movable) continue;
        lowerFrom = Math.min(lowerFrom, path.movable ? path.from : path.to);
        lowerTo = Math.min(lowerTo, path.to);
      }
    }
    return output;
  }
  const pathCount = paths.length;
  let duration = -Infinity;
  for (let i = 0; i < pathCount; i += 1) {
    const end = paths[i]!.delay + paths[i]!.ms;
    if (end > duration) duration = end;
  }
  if (duration <= 0) return output;
  // Fixed subdivision only tightens the bounds. Each interval uses all extrema,
  // not samples, so adding rows/delays cannot increase the number of intervals.
  const steps = 32;
  const bands: { top: number; bottom: number }[][] = [];
  const needed = new Uint8Array(pathCount);
  const index = new Map<RetainedFoldPath, number>();
  for (let i = 0; i < pathCount; i += 1) {
    bands.push([]);
    index.set(paths[i]!, i);
  }
  type StepBox = {
    top: Range;
    clip: { top: number; bottom: number; minTop: number; minBottom: number };
    active: boolean;
  };
  const boxes: StepBox[] = [];
  const bottoms: number[] = [];
  const ranks = new Map<number, number>();
  const tree = new Float64Array(pathCount + 1);
  for (let step = 0; step < steps; step += 1) {
    const from = (duration * step) / steps;
    const to = (duration * (step + 1)) / steps;
    bottoms.length = 0;
    for (let i = 0; i < pathCount; i += 1) {
      const path = paths[i]!;
      const invMs = 1 / Math.max(1, path.ms);
      const low = (from - path.delay) * invMs;
      const high = (to - path.delay) * invMs;
      const top = topRange(path, low, high);
      const active = !(path.snapshot && from >= path.delay + path.ms);
      boxes[i] = { top, clip: clipRange(path, low, high), active };
      if (active) bottoms.push(top.high + path.height);
    }
    // Descending bottom coordinates let a prefix-min Fenwick tree answer:
    // nearest lower top among boxes whose bottom can reach this row's top.
    if (bottoms.length > 1) bottoms.sort((a, b) => b - a);
    let uniqueBottoms = 0;
    ranks.clear();
    for (let i = 0; i < bottoms.length; i += 1) {
      const value = bottoms[i]!;
      if (uniqueBottoms === 0 || value !== bottoms[uniqueBottoms - 1]) {
        bottoms[uniqueBottoms] = value;
        uniqueBottoms += 1;
        ranks.set(value, uniqueBottoms);
      }
    }
    bottoms.length = uniqueBottoms;
    const treeLen = uniqueBottoms + 1;
    tree.fill(Infinity, 0, treeLen);
    const add = (bottom: number, top: number) => {
      for (let i = ranks.get(bottom)!; i < treeLen; i += i & -i) {
        if (top < tree[i]!) tree[i] = top;
      }
    };
    const nearest = (top: number) => {
      let low = 0;
      let high = uniqueBottoms;
      while (low < high) {
        const middle = (low + high) >>> 1;
        if (bottoms[middle]! > top) low = middle + 1;
        else high = middle;
      }
      let value = Infinity;
      for (let i = low; i > 0; i -= i & -i) {
        const candidate = tree[i]!;
        if (candidate < value) value = candidate;
      }
      return value;
    };
    for (let group = groups.length - 1; group >= 0; group -= 1) {
      const items = groups[group]!;
      for (let g = 0; g < items.length; g += 1) {
        const path = items[g]!;
        const i = index.get(path)!;
        const box = boxes[i]!;
        const stationary = staticBounds.get(path);
        const topClearance = (stationary?.above ?? -Infinity) - box.top.low;
        const clearance = box.top.high + path.height - Math.min(nearest(box.top.low), stationary?.below ?? Infinity);
        if (
          path.movable &&
          box.active &&
          (clearance > box.clip.minBottom + 0.001 || topClearance > box.clip.minTop + 0.001)
        )
          needed[i] = 1;
        bands[i]!.push({
          top: Math.max(box.clip.top, box.active ? topClearance : 0, 0),
          bottom: Math.max(box.clip.bottom, box.active ? clearance : 0, 0),
        });
      }
      for (let g = 0; g < items.length; g += 1) {
        const path = items[g]!;
        const box = boxes[index.get(path)!]!;
        if (path.movable && box.active) add(box.top.high + path.height, box.top.low);
      }
    }
  }
  for (let i = 0; i < pathCount; i += 1) {
    const path = paths[i]!;
    if (!path.movable || !needed[i]) continue;
    const frames: Keyframe[] = [];
    const pathBands = bands[i]!;
    for (let step = 0; step <= steps; step += 1) {
      const before = pathBands[Math.max(0, step - 1)]!;
      const after = pathBands[Math.min(steps - 1, step)]!;
      // Both ends dominate the entire interval, so interpolation cannot expose ink
      // between inspected points, including a jump or a nonmonotone spring peak.
      const top = Math.ceil(Math.max(before.top, after.top));
      const bottom = Math.ceil(Math.max(before.bottom, after.bottom));
      frames.push({ offset: step / steps, clipPath: inset(top, bottom) });
    }
    // The exact end is settled layout (and snapshots are transparent). A duplicate
    // endpoint removes coverage then, never by opening it early in the last segment.
    frames.push({ offset: 1, clipPath: inset(0, 0) });
    output.set(path.node, { frames, duration, easing: "linear", delay: 0 });
  }
  return output;
}
