// Model, exact OmnibarInk / AddressBarSurface color solver, and native IconPixelGrid + InkCenteredGlyphView
// port for the promoted New Tab omnibar.
// Kept separate from NewTabOmnibar.tsx so React Fast Refresh never invalidates on save.
import type { IconLayer } from "../icons/types";
import type { OmnibarContext } from "../omnibar";
import { canonicalAddress, isAddress, shortHost } from "./screenModel";

export type NewTabToolbarMenuButton = "extensions" | "profile" | "more";
export type NewTabToolbarMenuRect = { x: number; y: number; width: number; height: number };

/// Native GroupColor.rgb(.fill, dark) pairs from cmux-design-core/src/tokens/group/kinds.rs:78-119.
/// Dark fill = swatch.mixed(#1C1C1E, 0.55); Light fill = swatch.mixed(#FFFFFF, 0.70).
export const PROFILE_COLOR_FILLS: Readonly<Record<string, { light: string; dark: string }>> = {
  grey: { light: "#dddddf", dark: "#58585d" }, // colour-allow: GroupColor.grey fill token mirror
  gray: { light: "#dddddf", dark: "#58585d" }, // colour-allow: GroupColor.grey fill token mirror
  blue: { light: "#c8dffb", dark: "#3b5b83" }, // colour-allow: GroupColor.blue fill token mirror
  red: { light: "#f7d0d1", dark: "#814344" }, // colour-allow: GroupColor.red fill token mirror
  yellow: { light: "#f3e3b6", dark: "#7d6319" }, // colour-allow: GroupColor.yellow fill token mirror
  green: { light: "#c2e6ce", dark: "#1e673b" }, // colour-allow: GroupColor.green fill token mirror
  pink: { light: "#f2d1e5", dark: "#7d4066" }, // colour-allow: GroupColor.pink fill token mirror
  purple: { light: "#e2d7f8", dark: "#5f4e82" }, // colour-allow: GroupColor.purple fill token mirror
  cyan: { light: "#b7e4e6", dark: "#196368" }, // colour-allow: GroupColor.cyan fill token mirror
  orange: { light: "#f7d5c1", dark: "#824b2c" }, // colour-allow: GroupColor.orange fill token mirror
};

// ============================================================================
// Exact port of cmux-design-core/src/tokens/omnibar_ink.rs (AddressBarSurface + OmnibarInk)
// Reads CSS-resolved colors from a hidden probe so var(...), light-dark(...), and color-mix(...)
// always resolve to concrete sRGB values in both WebKit and Chromium.
// ============================================================================
type RGB = readonly [number, number, number];
type RGBA = readonly [number, number, number, number];

let colorProbeCanvas: CanvasRenderingContext2D | null | undefined;

function parseResolvedColor(raw: string): RGBA | null {
  const s = raw.trim();
  if (!s || s === "transparent") return null;
  const m = /^rgba?\(\s*([\d.]+)[,\s]+([\d.]+)[,\s]+([\d.]+)(?:\s*[,/]\s*([\d.]+%?))?\s*\)$/i.exec(s);
  if (m) {
    let a = 1;
    if (m[4]) a = m[4].endsWith("%") ? Number.parseFloat(m[4]) / 100 : Number.parseFloat(m[4]);
    const alpha = Math.max(0, Math.min(1, a));
    if (alpha === 0 && Number(m[1]) === 0 && Number(m[2]) === 0 && Number(m[3]) === 0) return null;
    return [Number(m[1]), Number(m[2]), Number(m[3]), alpha];
  }
  const srgb = /^color\(\s*srgb\s+([-\d.eE+]+)\s+([-\d.eE+]+)\s+([-\d.eE+]+)(?:\s*\/\s*([-\d.eE+]+%?))?\s*\)$/i.exec(s);
  if (srgb) {
    let a = 1;
    if (srgb[4]) a = srgb[4].endsWith("%") ? Number.parseFloat(srgb[4]) / 100 : Number.parseFloat(srgb[4]);
    return [
      Math.max(0, Math.min(255, Number(srgb[1]) * 255)),
      Math.max(0, Math.min(255, Number(srgb[2]) * 255)),
      Math.max(0, Math.min(255, Number(srgb[3]) * 255)),
      Math.max(0, Math.min(1, a)),
    ];
  }
  try {
    if (colorProbeCanvas === undefined) {
      const c = document.createElement("canvas");
      c.width = 1;
      c.height = 1;
      colorProbeCanvas = c.getContext("2d", { willReadFrequently: true });
    }
    if (!colorProbeCanvas) return null;
    colorProbeCanvas.clearRect(0, 0, 1, 1);
    colorProbeCanvas.fillStyle = s;
    colorProbeCanvas.fillRect(0, 0, 1, 1);
    const d = colorProbeCanvas.getImageData(0, 0, 1, 1).data;
    if (d[3] === 0) return null;
    return [d[0]!, d[1]!, d[2]!, d[3]! / 255];
  } catch {
    return null;
  }
}

function parseHexRgb(hex: string): RGB | null {
  const m = /^#([0-9a-f]{2})([0-9a-f]{2})([0-9a-f]{2})$/i.exec(hex.trim());
  if (!m) return null;
  return [Number.parseInt(m[1]!, 16), Number.parseInt(m[2]!, 16), Number.parseInt(m[3]!, 16)];
}

function srgbLin(c: number): number {
  const n = c / 255;
  return n <= 0.04045 ? n / 12.92 : ((n + 0.055) / 1.055) ** 2.4;
}

function relLum(c: RGB): number {
  return 0.2126 * srgbLin(c[0]) + 0.7152 * srgbLin(c[1]) + 0.0722 * srgbLin(c[2]);
}

function contrastRatio(a: RGB, b: RGB): number {
  const la = relLum(a);
  const lb = relLum(b);
  return (Math.max(la, lb) + 0.05) / (Math.min(la, lb) + 0.05);
}

function mixRgb(a: RGB, b: RGB, t: number): RGB {
  return [a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t, a[2] + (b[2] - a[2]) * t];
}

function compositeOver(fg: RGB, alpha: number, bg: RGB): RGB {
  return mixRgb(bg, fg, alpha);
}

function worstContrast(fg: RGB, alpha: number, grounds: readonly RGB[]): number {
  let worst = 21;
  for (const g of grounds) {
    const c = contrastRatio(compositeOver(fg, alpha, g), g);
    if (c < worst) worst = c;
  }
  return worst;
}

function readableInk(pref: RGB, alpha: number, grounds: readonly RGB[], fallback: RGB | null, minimum = 4.5): RGB {
  if (worstContrast(pref, alpha, grounds) >= minimum) {
    return alpha < 1 ? compositeOver(pref, alpha, grounds[0]!) : pref;
  }
  if (fallback && worstContrast(fallback, 1, grounds) >= minimum) return fallback;
  const white: RGB = [255, 255, 255];
  const black: RGB = [0, 0, 0];
  const pole = worstContrast(white, 1, grounds) < worstContrast(black, 1, grounds) ? black : white;
  const start = compositeOver(pref, alpha, grounds[0]!);
  for (let pct = 5; pct <= 100; pct += 5) {
    const cand = mixRgb(start, pole, pct / 100);
    if (worstContrast(cand, 1, grounds) >= minimum) return cand;
  }
  return pole;
}

function cssRgb(c: RGB): string {
  return `rgb(${Math.round(c[0])} ${Math.round(c[1])} ${Math.round(c[2])})`;
}

function cssRgba(c: RGB, alpha: number): string {
  const roundedAlpha = Math.round(alpha * 1000) / 1000;
  return `rgb(${Math.round(c[0])} ${Math.round(c[1])} ${Math.round(c[2])} / ${roundedAlpha})`;
}

function rgbDiffers(a: RGB, b: RGB): boolean {
  return Math.abs(a[0] - b[0]) > 1.5 || Math.abs(a[1] - b[1]) > 1.5 || Math.abs(a[2] - b[2]) > 1.5;
}

export type ResolvedOmnibarPalette = {
  isDark: boolean;
  toolbarBg: string;
  rest: string;
  hover: string;
  card: string;
  rowSelected: string;
  primary: string;
  placeholder: string;
  barIcon: string;
  toolbarIcon: string;
  resultsIcon: string;
  focusRing: string;
  profilePlate: string;
  profileInk: string;
  profileInkForColor(colorName: string): string;
};

/// Reads resolved theme colors from the hidden `.nt-omnibar-probe` element (whose standard CSS properties
/// force the browser to resolve all nested var()/light-dark()/color-mix() tokens).
export function resolveOmnibarPalette(probe: HTMLElement): ResolvedOmnibarPalette | null {
  const cs = getComputedStyle(probe);
  const bgRaw = parseResolvedColor(cs.backgroundColor);
  const textRaw = parseResolvedColor(cs.color);
  if (!bgRaw || !textRaw) return null;

  const bg: RGB = [bgRaw[0], bgRaw[1], bgRaw[2]];
  const text: RGB = [textRaw[0], textRaw[1], textRaw[2]];
  const secRaw = parseResolvedColor(cs.borderTopColor);
  const sec: RGB = secRaw ? compositeOver([secRaw[0], secRaw[1], secRaw[2]], secRaw[3], bg) : mixRgb(bg, text, 0.7);
  const isDark = relLum(bg) < 0.5;

  const readableStep = (initial: number): number => {
    let step = initial;
    while (step > 0 && contrastRatio(text, mixRgb(bg, text, step)) < 4.5) {
      step = Math.max(0, step - 0.01);
    }
    return step;
  };

  const restStep = readableStep(isDark ? 0.1 : 0.07);
  const hoverStep = readableStep(isDark ? 0.245 : 0.12);
  const cardStep = isDark ? 0.12 : 0;

  // AddressBarSurface.layered(step, coverage=0) paints translucent text at alpha=step over the pane,
  // matching OmnibarPillView's exact composited RGB and keeping see-through/wallpaper windows transparent.
  const restGround = mixRgb(bg, text, restStep);
  const hoverGround = mixRgb(bg, text, hoverStep);
  const cardGround = mixRgb(bg, text, cardStep);
  const grounds: RGB[] = [cardGround, restGround, hoverGround];

  const primary = readableInk(text, 1, grounds, null);
  const placeholder = readableInk(sec, 1, grounds, primary);
  const baseIcon = readableInk(text, 0.83, grounds, primary);

  // ThemeTokens.swift:151,159: hoverFill = fg at 5% dark / 4% light, pressedFill = fg at 12% dark / 10% light.
  const hoverPlateRaw = parseResolvedColor(cs.borderLeftColor);
  const pressedPlateRaw = parseResolvedColor(cs.borderBottomColor);
  const hoverPlate: [RGB, number] = hoverPlateRaw
    ? [[hoverPlateRaw[0], hoverPlateRaw[1], hoverPlateRaw[2]], hoverPlateRaw[3]]
    : [text, isDark ? 0.05 : 0.04];
  const pressedPlate: [RGB, number] = pressedPlateRaw
    ? [[pressedPlateRaw[0], pressedPlateRaw[1], pressedPlateRaw[2]], pressedPlateRaw[3]]
    : [text, isDark ? 0.12 : 0.1];
  const starPlate: [RGB, number] = isDark ? [[255, 255, 255], 0.128] : [[0, 0, 0], 0.06];

  const iconGrounds: RGB[] = [
    ...grounds,
    ...grounds.map((g) => compositeOver(hoverPlate[0], hoverPlate[1], g)),
    ...grounds.map((g) => compositeOver(pressedPlate[0], pressedPlate[1], g)),
    ...grounds.map((g) => compositeOver(starPlate[0], starPlate[1], g)),
  ];
  const barIcon = readableInk(baseIcon, 1, iconGrounds, primary);

  // ProfileBadgeView.swift:193: OmnibarStyle.ink.iconColor(on: [plate], bare: false).
  const profileInkForPlate = (plateRgb: RGB, plateAlpha: number): string => {
    const plateGrounds = grounds.map((g) => compositeOver(plateRgb, plateAlpha, g));
    return cssRgb(readableInk(baseIcon, 1, plateGrounds, primary));
  };
  const defaultProfileInk = profileInkForPlate(hoverPlate[0], hoverPlate[1]);

  // ThemeTokens.swift:210: focusRing = accent ?? fg.withAlpha(0.40).
  const accentRaw = parseResolvedColor(cs.borderRightColor);
  const focusRing =
    accentRaw && rgbDiffers([accentRaw[0], accentRaw[1], accentRaw[2]], text)
      ? cssRgb([accentRaw[0], accentRaw[1], accentRaw[2]])
      : cssRgba(text, 0.4);

  // BrowserChromeView.swift:513-519: opaque windows paint solid surfaceBackground on the toolbar
  // (keeping all semi-transparent bar/button/profile fills in sRGB instead of WindowServer linear blend);
  // see-through/wallpaper windows (windowTint alpha < 1) leave the toolbar transparent.
  const windowTintRaw = parseResolvedColor(cs.caretColor);
  const isOpaqueWindow = !windowTintRaw || windowTintRaw[3] >= 0.995;
  const toolbarBg = isOpaqueWindow ? cssRgb(bg) : "transparent";

  return {
    isDark,
    toolbarBg,
    rest: cssRgba(text, restStep),
    hover: cssRgba(text, hoverStep),
    card: cssRgb(cardGround),
    rowSelected: cssRgba(text, isDark ? 0.105 : 0.05),
    primary: cssRgb(primary),
    placeholder: cssRgb(placeholder),
    barIcon: cssRgb(barIcon),
    toolbarIcon: cssRgb(text),
    resultsIcon: cssRgba(text, 0.83),
    focusRing,
    profilePlate: cssRgba(hoverPlate[0], hoverPlate[1]),
    profileInk: defaultProfileInk,
    profileInkForColor(colorName: string): string {
      const pair = PROFILE_COLOR_FILLS[colorName.toLowerCase()];
      const hex = pair ? (isDark ? pair.dark : pair.light) : undefined;
      const rgb = hex ? parseHexRgb(hex) : null;
      return rgb ? profileInkForPlate(rgb, 1) : defaultProfileInk;
    },
  };
}

// ============================================================================
// Exact port of IconPixelGrid.swift + InkCenteredGlyphView.swift
// Fits icon pack paths onto the device pixel grid so horizontal/vertical stems,
// closed-curve rings (search), and toolbar ink centers match native NSImage.icon
// 1:1 on both 1x and 2x displays.
// ============================================================================
type Point = { x: number; y: number };
type Segment = { kind: "L"; p: Point } | { kind: "C"; c1: Point; c2: Point; p: Point };
type Subpath = { start: Point; elements: Segment[]; closed: boolean };

const GRID_EPS = 1e-3;
const PATH_NUM_RE = /-?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?/g;

function snapPixel(value: number, phase: number): number {
  const offset = Math.round((value - phase) * 1024) / 1024;
  return Math.floor(offset + 0.5) + phase;
}

function parseSubpaths(d: string, scale: number): Subpath[] {
  const subpaths: Subpath[] = [];
  for (const match of d.matchAll(/([MLCZ])([^MLCZ]*)/gi)) {
    const cmd = match[1]!.toUpperCase();
    const nums = (match[2]!.match(PATH_NUM_RE) ?? []).map(Number);
    if (cmd === "M") {
      for (let i = 0; i + 1 < nums.length; i += 2) {
        const pt = { x: nums[i]! * scale, y: nums[i + 1]! * scale };
        if (i === 0) subpaths.push({ start: pt, elements: [], closed: false });
        else subpaths[subpaths.length - 1]?.elements.push({ kind: "L", p: pt });
      }
    } else if (cmd === "L") {
      const cur = subpaths[subpaths.length - 1];
      if (!cur) continue;
      for (let i = 0; i + 1 < nums.length; i += 2) {
        cur.elements.push({ kind: "L", p: { x: nums[i]! * scale, y: nums[i + 1]! * scale } });
      }
    } else if (cmd === "C") {
      const cur = subpaths[subpaths.length - 1];
      if (!cur) continue;
      for (let i = 0; i + 5 < nums.length; i += 6) {
        cur.elements.push({
          kind: "C",
          c1: { x: nums[i]! * scale, y: nums[i + 1]! * scale },
          c2: { x: nums[i + 2]! * scale, y: nums[i + 3]! * scale },
          p: { x: nums[i + 4]! * scale, y: nums[i + 5]! * scale },
        });
      }
    } else if (cmd === "Z") {
      const cur = subpaths[subpaths.length - 1];
      if (cur) cur.closed = true;
    }
  }
  return subpaths;
}

function straightSegments(sp: Subpath): [Point, Point][] {
  const out: [Point, Point][] = [];
  let cur = sp.start;
  for (const el of sp.elements) {
    if (el.kind === "L") {
      out.push([cur, el.p]);
      cur = el.p;
    } else {
      cur = el.p;
    }
  }
  if (sp.closed) out.push([cur, sp.start]);
  return out;
}

function subpathEnd(sp: Subpath): Point {
  const last = sp.elements[sp.elements.length - 1];
  return last ? last.p : sp.start;
}

function isClosedCurveSubpath(sp: Subpath): boolean {
  const hasCurve = sp.elements.some((el) => el.kind === "C");
  const hasStraight = straightSegments(sp).some(([a, b]) => Math.hypot(b.x - a.x, b.y - a.y) > GRID_EPS);
  const end = subpathEnd(sp);
  const ends = Math.hypot(end.x - sp.start.x, end.y - sp.start.y) <= GRID_EPS;
  return hasCurve && !hasStraight && (sp.closed || ends);
}

function cubicExtrema(p0: number, p1: number, p2: number, p3: number): number[] {
  const a = -p0 + 3 * p1 - 3 * p2 + p3;
  const b = 2 * (p0 - 2 * p1 + p2);
  const c = p1 - p0;
  const roots: number[] = [];
  if (Math.abs(a) < 1e-9) {
    if (Math.abs(b) > 1e-9) roots.push(-c / b);
  } else {
    const disc = b * b - 4 * a * c;
    if (disc >= 0) {
      const sq = Math.sqrt(disc);
      roots.push((-b + sq) / (2 * a), (-b - sq) / (2 * a));
    }
  }
  return roots.filter((t) => t > 0 && t < 1);
}

function cubicEval(p0: number, p1: number, p2: number, p3: number, t: number): number {
  const u = 1 - t;
  return u * u * u * p0 + 3 * u * u * t * p1 + 3 * u * t * t * p2 + t * t * t * p3;
}

type Bounds = { minX: number; minY: number; maxX: number; maxY: number };

function extendBounds(box: Bounds, x: number, y: number): void {
  if (x < box.minX) box.minX = x;
  if (y < box.minY) box.minY = y;
  if (x > box.maxX) box.maxX = x;
  if (y > box.maxY) box.maxY = y;
}

function subpathBounds(sp: Subpath, box: Bounds): void {
  let cur = sp.start;
  extendBounds(box, cur.x, cur.y);
  for (const el of sp.elements) {
    if (el.kind === "L") {
      extendBounds(box, el.p.x, el.p.y);
      cur = el.p;
    } else {
      for (const t of cubicExtrema(cur.x, el.c1.x, el.c2.x, el.p.x)) {
        extendBounds(box, cubicEval(cur.x, el.c1.x, el.c2.x, el.p.x, t), cur.y);
      }
      for (const t of cubicExtrema(cur.y, el.c1.y, el.c2.y, el.p.y)) {
        extendBounds(box, cur.x, cubicEval(cur.y, el.c1.y, el.c2.y, el.p.y, t));
      }
      extendBounds(box, el.p.x, el.p.y);
      cur = el.p;
    }
  }
}

function buildAxisMapper(stemsMap: Map<number, number>): (value: number) => number {
  const stems = Array.from(stemsMap.entries()).sort((a, b) => a[0] - b[0]);
  if (stems.length === 0) return (v) => v;
  const first = stems[0]!;
  const last = stems[stems.length - 1]!;
  return (value: number) => {
    if (value <= first[0]) return value + first[1] - first[0];
    for (let i = 0; i + 1 < stems.length; i += 1) {
      const low = stems[i]!;
      const high = stems[i + 1]!;
      if (value <= high[0]) {
        const t = (value - low[0]) / (high[0] - low[0]);
        return low[1] + t * (high[1] - low[1]);
      }
    }
    return value + last[1] - last[0];
  };
}

function fmtCoord(n: number): string {
  const r = Math.round(n * 1000) / 1000;
  return Object.is(r, -0) ? "0" : String(r);
}

function serializeSubpaths(subpaths: Subpath[], dx: number, dy: number): string {
  const parts: string[] = [];
  for (const sp of subpaths) {
    parts.push(`M${fmtCoord(sp.start.x + dx)} ${fmtCoord(sp.start.y + dy)}`);
    for (const el of sp.elements) {
      if (el.kind === "L") {
        parts.push(`L${fmtCoord(el.p.x + dx)} ${fmtCoord(el.p.y + dy)}`);
      } else {
        parts.push(
          `C${fmtCoord(el.c1.x + dx)} ${fmtCoord(el.c1.y + dy)} ${fmtCoord(el.c2.x + dx)} ${fmtCoord(el.c2.y + dy)} ${fmtCoord(el.p.x + dx)} ${fmtCoord(el.p.y + dy)}`,
        );
      }
    }
    if (sp.closed) parts.push("Z");
  }
  return parts.join("");
}

export type PixelFittedIconResult = {
  width: number;
  height: number;
  viewBox: string;
  layers: IconLayer[];
};

/// Fits `layers` onto the device pixel grid at `size` CSS px and `dpr`.
/// - `centerMode === "ink"`: ink-centers inside `boxSize` (InkCenteredGlyphView.swift for toolbar buttons).
/// - `centerMode === "frame"`: centers the glyph square inside `boxSize` on whole device pixels (PageInfoChipButton.swift).
export function fitIconToPixelGrid(
  layers: IconLayer[],
  size: number,
  dpr: number,
  boxSize?: number,
  centerMode: "ink" | "frame" = "ink",
): PixelFittedIconResult {
  const safeDpr = Number.isFinite(dpr) && dpr > 0 ? dpr : 2;
  const glyphPx = Math.max(1, Math.round(size * safeDpr));
  const scale = glyphPx / 24;

  const layerStrokePx = (layer: IconLayer) => Math.max(1, Math.round((layer.w ?? 1.5) * scale));
  const layerPhase = (layer: IconLayer) => {
    const strokes = layer.op === "stroke" || layer.op === "clearStroke";
    return strokes && layerStrokePx(layer) % 2 === 1 ? 0.5 : 0;
  };

  const parsed = layers.map((layer) => ({ layer, subpaths: parseSubpaths(layer.d, scale) }));
  const firstStroke = parsed.find((p) => p.layer.op === "stroke");
  const center = firstStroke ? layerPhase(firstStroke.layer) : 0;

  const xStems = new Map<number, number>();
  const yStems = new Map<number, number>();
  for (const { layer, subpaths } of parsed) {
    const edge = layerPhase(layer);
    for (const sp of subpaths) {
      if (isClosedCurveSubpath(sp)) continue;
      for (const [a, b] of straightSegments(sp)) {
        const dx = Math.abs(b.x - a.x);
        const dy = Math.abs(b.y - a.y);
        if (dx <= GRID_EPS && dy > GRID_EPS && !xStems.has(a.x)) {
          xStems.set(a.x, snapPixel(a.x, edge));
        } else if (dy <= GRID_EPS && dx > GRID_EPS && !yStems.has(a.y)) {
          yStems.set(a.y, snapPixel(a.y, edge));
        }
      }
    }
  }

  const mapX = buildAxisMapper(xStems);
  const mapY = buildAxisMapper(yStems);

  const inkBox: Bounds = { minX: Infinity, minY: Infinity, maxX: -Infinity, maxY: -Infinity };
  const fittedEntries = parsed.map(({ layer, subpaths }) => {
    const edge = layerPhase(layer);
    const strokes = layer.op === "stroke" || layer.op === "clearStroke";
    const strokeW = strokes ? layerStrokePx(layer) : layer.w;

    const movedSubpaths = subpaths.map((sp): Subpath => {
      let move: (pt: Point) => Point;
      if (isClosedCurveSubpath(sp)) {
        const b: Bounds = { minX: Infinity, minY: Infinity, maxX: -Infinity, maxY: -Infinity };
        subpathBounds(sp, b);
        const bw = b.maxX - b.minX;
        const bh = b.maxY - b.minY;
        const midX = (b.minX + b.maxX) / 2;
        const midY = (b.minY + b.maxY) / 2;
        const odd = Math.round(2 * Math.abs(edge - center)) % 2 !== 0;
        const span = (len: number) =>
          odd ? Math.max(1, 2 * Math.round((len - 1) / 2) + 1) : Math.max(2, 2 * Math.round(len / 2));
        const w = span(bw);
        const h = Math.abs(bw - bh) <= GRID_EPS ? w : span(bh);
        const cx = snapPixel(midX, center);
        const cy = snapPixel(midY, center);
        const sx = bw > 0 ? w / bw : 1;
        const sy = bh > 0 ? h / bh : 1;
        move = (pt) => ({ x: cx + (pt.x - midX) * sx, y: cy + (pt.y - midY) * sy });
      } else {
        move = (pt) => ({ x: mapX(pt.x), y: mapY(pt.y) });
      }

      const moved: Subpath = {
        start: move(sp.start),
        elements: sp.elements.map((el) =>
          el.kind === "L"
            ? { kind: "L", p: move(el.p) }
            : { kind: "C", c1: move(el.c1), c2: move(el.c2), p: move(el.p) },
        ),
        closed: sp.closed,
      };
      if (layer.op === "fill" || layer.op === "stroke") {
        const pad = layer.op === "stroke" && strokeW ? strokeW / 2 : 0;
        const b: Bounds = { minX: Infinity, minY: Infinity, maxX: -Infinity, maxY: -Infinity };
        subpathBounds(moved, b);
        if (Number.isFinite(b.minX)) {
          extendBounds(inkBox, b.minX - pad, b.minY - pad);
          extendBounds(inkBox, b.maxX + pad, b.maxY + pad);
        }
      }
      return moved;
    });

    return { layer, strokeW, movedSubpaths };
  });

  if (boxSize !== undefined && Number.isFinite(inkBox.minX)) {
    const boxPx = Math.max(1, Math.round(boxSize * safeDpr));
    let dx: number;
    let dy: number;
    if (centerMode === "frame") {
      // PageInfoChipButton.swift:98 centers the glyph image frame in the chip square at exact (side - icon) / 2.
      dx = (boxPx - glyphPx) / 2;
      dy = (boxPx - glyphPx) / 2;
    } else {
      const inkMinX = Math.floor(inkBox.minX + 1e-4);
      const inkMaxX = Math.ceil(inkBox.maxX - 1e-4) - 1;
      const inkMinY = Math.floor(inkBox.minY + 1e-4);
      const inkMaxY = Math.ceil(inkBox.maxY - 1e-4) - 1;
      const inkW = Math.max(1, inkMaxX - inkMinX + 1);
      const inkH = Math.max(1, inkMaxY - inkMinY + 1);
      const left = Math.floor((boxPx - inkW) / 2);
      const top = Math.floor((boxPx - inkH) / 2);
      dx = left - inkMinX;
      dy = top - inkMinY;
    }
    return {
      width: boxPx / safeDpr,
      height: boxPx / safeDpr,
      viewBox: `0 0 ${boxPx} ${boxPx}`,
      layers: fittedEntries.map(({ layer, strokeW, movedSubpaths }) => ({
        ...layer,
        d: serializeSubpaths(movedSubpaths, dx, dy),
        ...(strokeW !== undefined ? { w: strokeW } : {}),
      })),
    };
  }

  return {
    width: glyphPx / safeDpr,
    height: glyphPx / safeDpr,
    viewBox: `0 0 ${glyphPx} ${glyphPx}`,
    layers: fittedEntries.map(({ layer, strokeW, movedSubpaths }) => ({
      ...layer,
      d: serializeSubpaths(movedSubpaths, 0, 0),
      ...(strokeW !== undefined ? { w: strokeW } : {}),
    })),
  };
}

// ============================================================================
// Omnibar Suggestions & Profile Monogram
// ============================================================================
export type SuggestionItem =
  | { kind: "open"; id: string; title: string; url: string }
  | { kind: "search"; id: string; title: string; query: string }
  | { kind: "tab"; id: string; tabId: string; title: string; detail?: string; icon?: string }
  | { kind: "history"; id: string; title: string; detail: string; url: string; icon?: string };

const FALLBACK_SITES: readonly { title: string; url: string }[] = [
  { title: "manaflow-ai/cmux - Pull Requests", url: "https://github.com/manaflow-ai/cmux/pulls" },
  { title: "Linear - cmux Active Sprint", url: "https://linear.app/cmux" },
  { title: "Local dev server", url: "http://localhost:3000" },
  {
    title: "NSVisualEffectView & Liquid Glass Material Reference - Apple Developer Documentation",
    url: "https://developer.apple.com/documentation/appkit/nsvisualeffectview",
  },
  { title: "Hacker News", url: "https://news.ycombinator.com" },
];

function isUsefulTab(tab: { title: string; detail?: string }): boolean {
  const t = tab.title.trim().toLowerCase();
  if (!t || t === "new tab" || t === "about:blank" || t.startsWith("chrome://newtab")) return false;
  const d = (tab.detail ?? "").trim().toLowerCase();
  if (d.startsWith("chrome://newtab") || d === "about:blank") return false;
  return true;
}

export function buildSuggestions(query: string, context: OmnibarContext | undefined): SuggestionItem[] {
  const trimmed = query.trim();
  const needle = trimmed.toLowerCase();
  const rows: SuggestionItem[] = [];

  const tabs = (context?.tabs ?? []).filter(isUsefulTab);
  const history = context?.history ?? [];
  const sites = history.length > 0 ? history : FALLBACK_SITES;

  if (!trimmed) {
    for (const tab of tabs.slice(0, 2)) {
      rows.push({
        kind: "tab",
        id: `tab:${tab.id}`,
        tabId: tab.id,
        title: tab.title,
        ...(tab.detail ? { detail: tab.detail } : {}),
        ...(tab.icon ? { icon: tab.icon } : {}),
      });
    }
    for (const site of sites.slice(0, 5)) {
      rows.push({
        kind: "history",
        id: `history:${site.url}`,
        title: site.title ?? canonicalAddress(site.url),
        detail: shortHost(site.url),
        url: site.url,
        ...("icon" in site && site.icon ? { icon: site.icon } : {}),
      });
    }
    return rows.slice(0, 6);
  }

  if (isAddress(trimmed)) {
    const url = canonicalAddress(trimmed);
    rows.push({ kind: "open", id: `open:${url}`, title: trimmed, url });
  } else {
    rows.push({ kind: "search", id: `search:${trimmed}`, title: trimmed, query: trimmed });
  }

  for (const tab of tabs) {
    const hay = `${tab.title} ${tab.detail ?? ""}`.toLowerCase();
    if (hay.includes(needle)) {
      rows.push({
        kind: "tab",
        id: `tab:${tab.id}`,
        tabId: tab.id,
        title: tab.title,
        ...(tab.detail ? { detail: tab.detail } : {}),
        ...(tab.icon ? { icon: tab.icon } : {}),
      });
    }
    if (rows.length >= 4) break;
  }

  for (const site of sites) {
    const host = shortHost(site.url);
    const hay = `${site.title ?? ""} ${site.url} ${host}`.toLowerCase();
    if (hay.includes(needle)) {
      rows.push({
        kind: "history",
        id: `history:${site.url}`,
        title: site.title ?? canonicalAddress(site.url),
        detail: host,
        url: site.url,
        ...("icon" in site && site.icon ? { icon: site.icon } : {}),
      });
    }
    if (rows.length >= 6) break;
  }

  return rows.slice(0, 6);
}

/// First character uppercased, matching BrowserProfileRecord.monogram (BrowserProfileRecord.swift:65-67).
export function profileMonogram(name: string): string {
  const first = Array.from(name.trim())[0];
  return first ? first.toUpperCase() : "?";
}
