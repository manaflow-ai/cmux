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
type ClipSides = { top: number; bottom: number };
type Curve = {
  range: (low: number, high: number) => Range;
  monotone: boolean;
};

const RE_CUBIC_BEZIER = /^cubic-bezier\(([^)]+)\)$/;
const RE_LINEAR = /^linear\(([^)]+)\)$/;
const RE_INSET = /^inset\(([^)]+)\)/;
const RE_WHITESPACE = /\s+/;

const ZERO_CLIP: ClipSides = { top: 0, bottom: 0 };
const FULL_UNIT_RANGE: Range = { low: 0, high: 1 };
const unit = (n: number) => Math.max(0, Math.min(1, n));
const span = (a: number, b: number): Range => ({ low: Math.min(a, b), high: Math.max(a, b) });
const inset = (top: number, bottom: number) => `inset(${top}px -4096px ${bottom}px -4096px)`;
const LINEAR_CURVE: Curve = { range: (a, b) => span(unit(a), unit(b)), monotone: true };
// CSS keyword definitions for interpreting an existing animation, not motion choices.
const cssCurves: Record<string, CubicBezier> = {
  ease: [0.25, 0.1, 0.25, 1],
  "ease-in": [0.42, 0, 1, 1],
  "ease-out": [0, 0, 0.58, 1],
  "ease-in-out": [0.42, 0, 0.58, 1],
};
export const MAX_CURVES = 64;
const curves = new Map<string, Curve>();

// CSS linear() allows zero, one or two input percentages per output, with
// omitted positions distributed between their specified neighbours. Duplicate
// positions describe a jump; both sides count when bounding an interval.
function parseLinearStops(stops: readonly string[]): { x: number; y: number }[] | undefined {
  const points: { x?: number; y: number }[] = [];
  for (let s = 0; s < stops.length; s += 1) {
    const parts = stops[s]!.trim().split(RE_WHITESPACE);
    const y = Number(parts[0]);
    if (!Number.isFinite(y) || parts.length > 3) return undefined;
    if (parts.length === 1) {
      points.push({ y });
    } else {
      for (let p = 1; p < parts.length; p += 1) {
        const position = parts[p]!;
        const x = position.endsWith("%") ? Number(position.slice(0, -1)) / 100 : NaN;
        if (!Number.isFinite(x)) return undefined;
        points.push({ x, y });
      }
    }
  }
  if (points.length < 2) return undefined;
  points[0]!.x ??= 0;
  points[points.length - 1]!.x ??= 1;
  let previous = points[0]!.x!;
  for (let i = 0; i < points.length; i += 1) {
    const point = points[i]!;
    if (point.x !== undefined) {
      point.x = Math.max(previous, point.x);
      previous = point.x;
    }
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
  if (text === "linear") return LINEAR_CURVE;
  const cached = curves.get(text);
  if (cached) {
    curves.delete(text);
    curves.set(text, cached);
    return cached;
  }
  const easing = text.trim();
  let result: Curve;
  if (easing === "linear") {
    result = LINEAR_CURVE;
  } else {
    // Unlike the curve editor's parser, CSS permits arbitrary y control points. Include
    // derivative roots, so an overshooting custom curve is bounded by its extrema too.
    let cubic: readonly number[] | undefined = cssCurves[easing];
    if (!cubic) {
      const cubicRaw = RE_CUBIC_BEZIER.exec(easing)?.[1];
      if (cubicRaw !== undefined) {
        const parts = cubicRaw.split(",");
        const nums: number[] = [];
        for (let i = 0; i < parts.length; i += 1) nums.push(Number(parts[i]));
        cubic = nums;
      }
    }
    const linearMatch = !cubic ? RE_LINEAR.exec(easing)?.[1] : undefined;
    const linear = linearMatch !== undefined ? linearMatch.split(",") : undefined;
    const linearPoints = linear ? parseLinearStops(linear) : undefined;
    if (cubic?.length === 4 && cubic.every(Number.isFinite)) {
      const bezier = cubic as unknown as CubicBezier;
      const [x1, y1, x2, y2] = bezier;
      const a = 3 * y1 - 3 * y2 + 1;
      const b = 2 * (y2 - 2 * y1);
      const c = y1;
      const roots =
        Math.abs(a) < 1e-12
          ? Math.abs(b) < 1e-12
            ? []
            : [-c / b]
          : b * b - 4 * a * c < 0
            ? []
            : [(-b - Math.sqrt(b * b - 4 * a * c)) / (2 * a), (-b + Math.sqrt(b * b - 4 * a * c)) / (2 * a)];
      const extrema: number[] = [];
      for (let i = 0; i < roots.length; i += 1) {
        const t = roots[i]!;
        if (t > 0 && t < 1) extrema.push(3 * (1 - t) ** 2 * t * x1 + 3 * (1 - t) * t ** 2 * x2 + t ** 3);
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
    } else if (linearPoints) {
      const points = linearPoints;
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
        monotone: value(0) === 0 && value(1) === 1 && points.every((p, i) => i === 0 || p.y >= points[i - 1]!.y),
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
  // The app's finite easing palette is reused every pass; evict oldest custom entries in LRU order.
  while (curves.size >= MAX_CURVES) {
    const oldest = curves.keys().next().value;
    if (oldest === undefined) break;
    curves.delete(oldest);
  }
  curves.set(text, result);
  return result;
}

function clipSides(frame: Keyframe): ClipSides {
  const raw = frame.clipPath;
  if (typeof raw !== "string") return ZERO_CLIP;
  const match = RE_INSET.exec(raw);
  if (!match) return ZERO_CLIP;
  const inner = match[1]!;
  // Fast zero-alloc scan of up to 3 whitespace-separated CSS length tokens (top, right, bottom).
  const len = inner.length;
  let idx = 0;
  let tok = 0;
  let first = 0;
  let hasFirst = false;
  let third = 0;
  let hasThird = false;
  while (idx <= len && tok < 3) {
    let end = idx;
    while (end < len && inner.charCodeAt(end) > 32) end += 1;
    if (tok === 0) {
      first = Number.parseFloat(inner.slice(idx, end));
      hasFirst = true;
    } else if (tok === 2) {
      third = Number.parseFloat(inner.slice(idx, end));
      hasThird = true;
      break;
    }
    tok += 1;
    if (end >= len) break;
    idx = end;
    while (idx < len && inner.charCodeAt(idx) <= 32) idx += 1;
  }
  const topVal = hasFirst ? first : 0;
  const bottomVal = hasThird ? third : topVal;
  return { top: Math.max(0, topVal), bottom: Math.max(0, bottomVal) };
}

function clipRangeInto(
  path: RetainedFoldPath,
  pathCurve: Curve,
  parsedClips: readonly ClipSides[] | undefined,
  low: number,
  high: number,
  slot: number,
  outTop: Float64Array,
  outBottom: Float64Array,
  outMinTop: Float64Array,
  outMinBottom: Float64Array,
): void {
  const frames = path.clip;
  if (frames.length === 0 || !parsedClips) {
    outTop[slot] = 0;
    outBottom[slot] = 0;
    outMinTop[slot] = 0;
    outMinBottom[slot] = 0;
    return;
  }
  const progress = (path.mode === "jump" ? LINEAR_CURVE : pathCurve).range(low, high);
  let top = 0;
  let minTop = Infinity;
  let bottom = 0;
  let minBottom = Infinity;
  const take = (a: ClipSides, b: ClipSides, range: Range) => {
    const tLow = a.top + (b.top - a.top) * range.low;
    const tHigh = a.top + (b.top - a.top) * range.high;
    const upperLow = tLow < tHigh ? tLow : tHigh;
    const upperHigh = tLow > tHigh ? tLow : tHigh;
    if (upperHigh > top) top = upperHigh;
    if (upperLow < minTop) minTop = upperLow;
    const bLow = a.bottom + (b.bottom - a.bottom) * range.low;
    const bHigh = a.bottom + (b.bottom - a.bottom) * range.high;
    const endLow = bLow < bHigh ? bLow : bHigh;
    const endHigh = bLow > bHigh ? bLow : bHigh;
    if (endHigh > bottom) bottom = endHigh;
    if (endLow < minBottom) minBottom = endLow;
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
    take(parsedClips[0]!, parsedClips[1]!, progress);
    outTop[slot] = top;
    outBottom[slot] = bottom;
    outMinTop[slot] = minTop > 0 ? minTop : 0;
    outMinBottom[slot] = minBottom > 0 ? minBottom : 0;
    return;
  }
  const lastIdx = frames.length - 1;
  for (let i = 0; i < lastIdx; i += 1) {
    const frame = frames[i]!;
    const start = frame.offset ?? i / lastIdx;
    const end = frames[i + 1]!.offset ?? (i + 1) / lastIdx;
    if (end < progress.low || start > progress.high) continue;
    const range =
      end === start
        ? FULL_UNIT_RANGE
        : (frame.easing ? curve(frame.easing) : LINEAR_CURVE).range(
            (Math.max(start, progress.low) - start) / (end - start),
            (Math.min(end, progress.high) - start) / (end - start),
          );
    take(parsedClips[i]!, parsedClips[i + 1]!, range);
  }
  if (!Number.isFinite(minBottom)) {
    const sides = parsedClips[progress.low >= 1 ? lastIdx : 0]!;
    outTop[slot] = sides.top;
    outBottom[slot] = sides.bottom;
    outMinTop[slot] = sides.top;
    outMinBottom[slot] = sides.bottom;
    return;
  }
  outTop[slot] = top;
  outBottom[slot] = bottom;
  outMinTop[slot] = minTop > 0 ? minTop : 0;
  outMinBottom[slot] = minBottom > 0 ? minBottom : 0;
}

function topRangeInto(
  path: RetainedFoldPath,
  pathCurve: Curve,
  low: number,
  high: number,
  slot: number,
  outLow: Float64Array,
  outHigh: Float64Array,
): void {
  if (!path.movable || path.mode === "end") {
    outLow[slot] = path.to;
    outHigh[slot] = path.to;
    return;
  }
  if (path.mode === "start") {
    outLow[slot] = path.from;
    outHigh[slot] = path.from;
    return;
  }
  if (path.mode === "jump") {
    if (high < 0.35) {
      outLow[slot] = path.from;
      outHigh[slot] = path.from;
      return;
    }
    if (low >= 0.35) {
      outLow[slot] = path.to;
      outHigh[slot] = path.to;
      return;
    }
    outLow[slot] = path.from < path.to ? path.from : path.to;
    outHigh[slot] = path.from > path.to ? path.from : path.to;
    return;
  }
  const progress = pathCurve.range(low, high);
  const a = path.from + (path.to - path.from) * progress.low;
  const b = path.from + (path.to - path.from) * progress.high;
  outLow[slot] = a < b ? a : b;
  outHigh[slot] = a > b ? a : b;
}

/** One group is one retained row; its live node and swap snapshot never cover each other. */
export function retainedFoldCover(
  groups: readonly (readonly RetainedFoldPath[])[],
): Map<HTMLElement, RetainedFoldEnvelope> {
  const output = new Map<HTMLElement, RetainedFoldEnvelope>();
  const groupCount = groups.length;
  const paths: RetainedFoldPath[] = [];
  const groupStarts = new Int32Array(groupCount);
  const groupEnds = new Int32Array(groupCount);
  const statics: { owner: number; top: number; bottom: number }[] = [];
  let firstMover: RetainedFoldPath | undefined;
  let moversShareClock = true;
  let duration = -Infinity;

  for (let owner = 0; owner < groupCount; owner += 1) {
    const group = groups[owner]!;
    groupStarts[owner] = paths.length;
    for (let j = 0; j < group.length; j += 1) {
      const path = group[j]!;
      paths.push(path);
      const endMs = path.delay + path.ms;
      if (endMs > duration) duration = endMs;
      if (path.movable) {
        if (!firstMover) {
          firstMover = path;
          if (path.mode !== "move" || path.clip.length > 2) {
            moversShareClock = false;
          } else {
            for (let f = 0; f < path.clip.length; f += 1) {
              const fe = path.clip[f]!.easing;
              if (fe && fe !== "linear") {
                moversShareClock = false;
                break;
              }
            }
          }
        } else if (moversShareClock) {
          if (
            path.mode !== "move" ||
            path.delay !== firstMover.delay ||
            path.ms !== firstMover.ms ||
            path.easing !== firstMover.easing ||
            path.clip.length > 2
          ) {
            moversShareClock = false;
          } else {
            for (let f = 0; f < path.clip.length; f += 1) {
              const fe = path.clip[f]!.easing;
              if (fe && fe !== "linear") {
                moversShareClock = false;
                break;
              }
            }
          }
        }
      } else if (path.height > 0) {
        statics.push({ owner, top: path.to, bottom: path.to + path.height });
      }
    }
    groupEnds[owner] = paths.length;
  }

  if (!firstMover) return output;
  const n = paths.length;

  // A visible row that does not move is still an obstacle, even when DOM order
  // temporarily puts a moving row on its other side. Keep the static text whole
  // and clip the mover against its nearest stationary neighbours at the landing.
  const staticAbove = new Float64Array(n);
  staticAbove.fill(-Infinity);
  const staticBelow = new Float64Array(n);
  staticBelow.fill(Infinity);
  if (statics.length > 0) {
    const below = statics.slice().sort((a, b) => a.top - b.top);
    const above = statics.sort((a, b) => a.bottom - b.bottom);
    const staticCount = statics.length;
    for (let owner = 0; owner < groupCount; owner += 1) {
      const start = groupStarts[owner]!;
      const end = groupEnds[owner]!;
      for (let p = start; p < end; p += 1) {
        const path = paths[p]!;
        if (!path.movable) continue;
        let low = 0;
        let high = staticCount;
        while (low < high) {
          const middle = (low + high) >>> 1;
          if (above[middle]!.bottom <= path.to) low = middle + 1;
          else high = middle;
        }
        let at = low - 1;
        // One live row and its snapshot form a group. A stationary live row must not
        // cover its own snapshot; there is at most one stationary entry per group.
        if (at >= 0 && above[at]!.owner === owner) at -= 1;
        staticAbove[p] = at >= 0 ? above[at]!.bottom : -Infinity;
        low = 0;
        high = staticCount;
        const pathBottom = path.to + path.height;
        while (low < high) {
          const middle = (low + high) >>> 1;
          if (below[middle]!.top < pathBottom) low = middle + 1;
          else high = middle;
        }
        if (low < staticCount && below[low]!.owner === owner) low += 1;
        staticBelow[p] = low < staticCount ? below[low]!.top : Infinity;
      }
    }
  }

  // A common monotone clock has an exact endpoint proof: each box and its clip use
  // the same progress. Keep the existing curve and fractional clip in that case.
  if (moversShareClock && curve(firstMover.easing).monotone) {
    let lowerFrom = Infinity;
    let lowerTo = Infinity;
    for (let g = groupCount - 1; g >= 0; g -= 1) {
      const gStart = groupStarts[g]!;
      const gEnd = groupEnds[g]!;
      for (let p = gStart; p < gEnd; p += 1) {
        const path = paths[p]!;
        if (!path.movable) continue;
        const clipLen = path.clip.length;
        const start = clipLen > 0 ? clipSides(path.clip[0]!) : ZERO_CLIP;
        const end = clipLen > 1 ? clipSides(path.clip[clipLen - 1]!) : start;
        const sAbove = staticAbove[p]!;
        const sBelow = staticBelow[p]!;
        const topFrom = Math.max(start.top, sAbove - path.from, 0);
        const topTo = Math.max(end.top, sAbove - path.to, 0);
        const bottomFrom = Math.max(start.bottom, path.from + path.height - Math.min(lowerFrom, sBelow), 0);
        const bottomTo = Math.max(end.bottom, path.to + path.height - Math.min(lowerTo, sBelow), 0);
        if (topFrom > start.top || topTo > end.top || bottomFrom > start.bottom || bottomTo > end.bottom)
          output.set(path.node, {
            frames: [{ clipPath: inset(topFrom, bottomFrom) }, { clipPath: inset(topTo, bottomTo) }],
            duration: firstMover.ms,
            easing: firstMover.easing,
            delay: firstMover.delay,
          });
      }
      for (let p = gStart; p < gEnd; p += 1) {
        const path = paths[p]!;
        if (!path.movable) continue;
        if (path.from < lowerFrom) lowerFrom = path.from;
        if (path.to < lowerTo) lowerTo = path.to;
      }
    }
    return output;
  }

  if (duration <= 0) return output;

  // Pre-resolve each path's curve and parsed clip frames once before the 32-step subdivision.
  const pathCurves: Curve[] = [];
  const parsedClips: (readonly ClipSides[] | undefined)[] = [];
  for (let p = 0; p < n; p += 1) {
    const path = paths[p]!;
    pathCurves.push(path.mode === "move" || path.clip.length > 0 ? curve(path.easing) : LINEAR_CURVE);
    if (path.clip.length > 0) {
      const clips: ClipSides[] = [];
      for (let f = 0; f < path.clip.length; f += 1) clips.push(clipSides(path.clip[f]!));
      parsedClips.push(clips);
    } else {
      parsedClips.push(undefined);
    }
  }

  // Fixed subdivision only tightens the bounds. Each interval uses all extrema,
  // not samples, so adding rows/delays cannot increase the number of intervals.
  const steps = 32;
  const bandTop = new Float64Array(n * steps);
  const bandBottom = new Float64Array(n * steps);
  const needed = new Uint8Array(n);
  const boxTopLow = new Float64Array(n);
  const boxTopHigh = new Float64Array(n);
  const boxClipTop = new Float64Array(n);
  const boxClipBottom = new Float64Array(n);
  const boxClipMinTop = new Float64Array(n);
  const boxClipMinBottom = new Float64Array(n);
  const boxActive = new Uint8Array(n);
  const bottoms: number[] = [];
  const ranks = new Map<number, number>();
  const tree = new Float64Array(n + 1);

  for (let step = 0; step < steps; step += 1) {
    const from = (duration * step) / steps;
    const to = (duration * (step + 1)) / steps;
    bottoms.length = 0;
    for (let p = 0; p < n; p += 1) {
      const path = paths[p]!;
      const invMs = 1 / Math.max(1, path.ms);
      const low = (from - path.delay) * invMs;
      const high = (to - path.delay) * invMs;
      const pathCurve = pathCurves[p]!;
      topRangeInto(path, pathCurve, low, high, p, boxTopLow, boxTopHigh);
      clipRangeInto(
        path,
        pathCurve,
        parsedClips[p],
        low,
        high,
        p,
        boxClipTop,
        boxClipBottom,
        boxClipMinTop,
        boxClipMinBottom,
      );
      const active = !(path.snapshot && from >= path.delay + path.ms);
      boxActive[p] = active ? 1 : 0;
      if (active) bottoms.push(boxTopHigh[p]! + path.height);
    }

    // Descending bottom coordinates let a prefix-min Fenwick tree answer:
    // nearest lower top among boxes whose bottom can reach this row's top.
    bottoms.sort((a, b) => b - a);
    let uniqueLen = 0;
    for (let k = 0; k < bottoms.length; k += 1) {
      const value = bottoms[k]!;
      if (uniqueLen === 0 || bottoms[uniqueLen - 1] !== value) {
        bottoms[uniqueLen] = value;
        uniqueLen += 1;
      }
    }
    bottoms.length = uniqueLen;
    ranks.clear();
    for (let k = 0; k < uniqueLen; k += 1) ranks.set(bottoms[k]!, k + 1);
    const treeLen = uniqueLen + 1;
    tree.fill(Infinity, 0, treeLen);

    for (let g = groupCount - 1; g >= 0; g -= 1) {
      const gStart = groupStarts[g]!;
      const gEnd = groupEnds[g]!;
      for (let p = gStart; p < gEnd; p += 1) {
        const path = paths[p]!;
        const active = boxActive[p] === 1;
        const topLow = boxTopLow[p]!;
        let low = 0;
        let high = uniqueLen;
        while (low < high) {
          const middle = (low + high) >>> 1;
          if (bottoms[middle]! > topLow) low = middle + 1;
          else high = middle;
        }
        let nearestVal = Infinity;
        for (let idx = low; idx > 0; idx -= idx & -idx) {
          const candidate = tree[idx]!;
          if (candidate < nearestVal) nearestVal = candidate;
        }
        const sAbove = staticAbove[p]!;
        const sBelow = staticBelow[p]!;
        const topClearance = sAbove - topLow;
        const clearance = boxTopHigh[p]! + path.height - (nearestVal < sBelow ? nearestVal : sBelow);
        if (
          path.movable &&
          active &&
          (clearance > boxClipMinBottom[p]! + 0.001 || topClearance > boxClipMinTop[p]! + 0.001)
        )
          needed[p] = 1;
        const bandSlot = p * steps + step;
        const clipTop = boxClipTop[p]!;
        const clipBottom = boxClipBottom[p]!;
        const activeTop = active ? topClearance : 0;
        const activeBottom = active ? clearance : 0;
        bandTop[bandSlot] = Math.max(clipTop, activeTop, 0);
        bandBottom[bandSlot] = Math.max(clipBottom, activeBottom, 0);
      }
      for (let p = gStart; p < gEnd; p += 1) {
        const path = paths[p]!;
        if (path.movable && boxActive[p] === 1) {
          const topLow = boxTopLow[p]!;
          for (let idx = ranks.get(boxTopHigh[p]! + path.height)!; idx < treeLen; idx += idx & -idx) {
            if (topLow < tree[idx]!) tree[idx] = topLow;
          }
        }
      }
    }
  }

  for (let p = 0; p < n; p += 1) {
    const path = paths[p]!;
    if (!path.movable || needed[p] === 0) continue;
    const frames: Keyframe[] = [];
    const base = p * steps;
    for (let step = 0; step <= steps; step += 1) {
      const beforeIdx = base + (step > 0 ? step - 1 : 0);
      const afterIdx = base + (step < steps ? step : steps - 1);
      // Both ends dominate the entire interval, so interpolation cannot expose ink
      // between inspected points, including a jump or a nonmonotone spring peak.
      const top = Math.ceil(Math.max(bandTop[beforeIdx]!, bandTop[afterIdx]!));
      const bottom = Math.ceil(Math.max(bandBottom[beforeIdx]!, bandBottom[afterIdx]!));
      frames.push({ offset: step / steps, clipPath: inset(top, bottom) });
    }
    // The exact end is settled layout (and snapshots are transparent). A duplicate
    // endpoint removes coverage then, never by opening it early in the last segment.
    frames.push({ offset: 1, clipPath: inset(0, 0) });
    output.set(path.node, { frames, duration, easing: "linear", delay: 0 });
  }
  return output;
}
