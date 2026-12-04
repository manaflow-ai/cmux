// Glisse by Kelvin Zhang (0kzh), https://github.com/0kzh/glisse at 91ea5e93786588b57c952ba28add1a4192caecc0.
// MIT License, Copyright (c) 2026 Kelvin Zhang: see LICENSE in this folder. Vendored source; see README.md.

import { useEffect, useRef, type RefObject } from "react";

import { mediaQuery, sizeObserver } from "./env";
import { useLayout } from "./layout";
import {
  createLens,
  edgeOf,
  fitBackdropLens,
  flat,
  onPress,
  REFRACTION,
  shapeOf,
  unseen,
  whenCalm,
  whenIdle,
  type Edge,
  type Lens,
  type LensOptions,
  type Shape,
} from "./lens";
import { createDrawnLens, drawsLens } from "./drawn";
import { createOpticLens, drawsWhole } from "./optics";
import { container, svg } from "./svg";

// Glass bends what's behind it as light does through a rounded bezel (see
// lens.ts): straight in from its rim, most at the very edge, through a band
// three tenths of its shorter side wide, 36px at most, reaching as far in
// again as the band is wide. --lg-glass-bend overrides that reach, as a share
// of the band's width, and --lg-glass-dispersion how far its colours split
// (0.6: red bends 12% further than blue). The light on its rim the glass
// paints over its own frost, as iOS does (below).
export const GLASS: LensOptions = {
  strength: 2,
  strengthProperty: "--lg-glass-bend",
  dispersion: 0.6,
  dispersionProperty: "--lg-glass-dispersion",
  depth: 0.3,
  maxDepth: 36,
  dome: 0,
  splay: 1,
  relative: true,
  bezel: true,
  paintsLight: true,
};

const clamp = (value: number, min: number, max: number) => Math.min(max, Math.max(min, value));

// The light on glass's rim, as iOS 26.1 draws it on `.glassEffect()`,
// measured at 3x over flat grey: a line brightest at the very edge and gone
// 1.2px in, slightly bowed. A light from the top left lights the whole of
// the left side and top, and its reflection the right side and bottom; it
// fades out over the corners between, and is a little wider on the two
// corners it faces. Over 50% grey it lifts the glass 0.65 of the way to
// white on a light page and 0.3 on a dark one (0.13 over black). Part of
// that is the backdrop's own colour, which iOS lets through at the edge, so
// a rim of white alone reads harsher: --lg-rim-shine sets it at 0.3 on a
// light page and 0.13 on a dark one, iOS's white alone over black.
//
// Under the light it draws the glass's 0.5px --lg-edge line, which CSS would
// otherwise draw over it as an inset shadow (see styles.css).
const RIM_WIDTH = 1.22;
const EDGE_WIDTH = 0.5;

/** An sRGB colour, 0–255, with alpha 0–1. */
type Colour = readonly [number, number, number, number];

/** The rim's light, white, over its edge line, at `density` pixels to the px. */
export function rimMap(
  { width, height, radius, exponent = 2 }: Shape,
  shine: number,
  density: number,
  edge: Colour = [0, 0, 0, 0],
): { columns: number; rows: number; data: Uint8ClampedArray } {
  const columns = Math.max(1, Math.round(width * density));
  const rows = Math.max(1, Math.round(height * density));
  const data = new Uint8ClampedArray(columns * rows * 4);
  const halfWidth = width / 2;
  const halfHeight = height / 2;
  const corner = clamp(radius, 0, Math.min(halfWidth, halfHeight));
  const half = 0.5 / density;
  const at: Edge = { distance: 0, x: 0, y: 0 };
  // The rim is a band along the edge, and the map is asked for as its glass
  // is first seen: the middle of each row, further in than the band, is
  // passed over unmeasured. Clear of the corners' arcs a point is as deep as
  // its nearer side is far.
  const band = 2 * RIM_WIDTH + 2 / density;
  for (let row = 0; row < rows; row++) {
    const y = ((row + 0.5) / rows) * height - halfHeight;
    const down = halfHeight - Math.abs(y);
    const inner = down > band ? halfWidth - Math.max(band, down < corner ? corner : 0) : 0;
    const from = inner > 0 ? Math.ceil(((halfWidth - inner) / width) * columns) : columns;
    const to = columns - from;
    for (let column = 0; column < columns; column++) {
      if (column === from && to > from) column = to;
      const x = ((column + 0.5) / columns) * width - halfWidth;
      edgeOf(x, y, halfWidth, halfHeight, corner, exponent, at);
      const depth = -at.distance;
      if (depth < -half || depth > 2 * RIM_WIDTH) continue;
      // The nearest edge's outward normal.
      const nx = Math.sign(x) * at.x;
      const ny = Math.sign(y) * at.y;
      // 1 along the lit sides, √2 on the corners they meet at, 0 on the others.
      const facing = Math.abs(nx + ny);
      const along = Math.max(0, depth) / (RIM_WIDTH * Math.sqrt(Math.max(1, facing)));
      // How much of the pixel the shape, and the edge line, cover.
      const cover = clamp((depth + half) * density, 0, 1);
      const lined = clamp((Math.min(EDGE_WIDTH, depth + half) - Math.max(0, depth - half)) * density, 0, 1);
      const light = along < 1 ? shine * Math.min(1, facing) ** 1.5 * (1 - along ** 1.5) * cover : 0;
      const line = edge[3] * lined * (1 - light);
      const alpha = light + line;
      if (alpha <= 0) continue;
      const i = (row * columns + column) * 4;
      for (let channel = 0; channel < 3; channel++) data[i + channel] = Math.round((255 * light + edge[channel]! * line) / alpha);
      data[i + 3] = Math.round(255 * alpha);
    }
  }
  return { columns, rows, data };
}

// A CSS colour as sRGB and alpha, by the canvas's own parsing.
function parseColour(context: CanvasRenderingContext2D, colour: string): Colour {
  context.fillStyle = "#0000";
  context.fillStyle = colour;
  const value = String(context.fillStyle);
  if (value.startsWith("#")) {
    const [r, g, b] = [1, 3, 5].map((at) => parseInt(value.slice(at, at + 2), 16));
    return [r!, g!, b!, 1];
  }
  const [r = 0, g = 0, b = 0, a = 1] = (value.match(/[\d.]+/g) ?? []).map(Number);
  return [r, g, b, a];
}

// The light on a rim lit along it (--lg-rim-lit: along), as macOS draws it on
// a field's `.glassEffect()`, measured at 1x over flat colours, light and
// dark. The top and bottom edges catch the light: a line brightest at the very
// edge and gone 1.2px in, with a soft glow inside it that is a fifth as bright
// 1.5px in and gone by 7px. Both fade out round a corner, and are gone where
// the edge stands upright; there the glass is shaded from outside instead,
// which styles.css draws as a shadow. --lg-rim-shine sets how bright the light is.
const GLOW = 0.31;
const GLOW_FALL = 2.1;
const GLOW_REACH = 7;

/** The light of a rim lit along its top and bottom, white, at `density` pixels to the px. */
export function alongRimMap(
  { width, height, radius, exponent = 2 }: Shape,
  shine: number,
  density: number,
): { columns: number; rows: number; data: Uint8ClampedArray } {
  const columns = Math.max(1, Math.round(width * density));
  const rows = Math.max(1, Math.round(height * density));
  const data = new Uint8ClampedArray(columns * rows * 4);
  const halfWidth = width / 2;
  const halfHeight = height / 2;
  const corner = clamp(radius, 0, Math.min(halfWidth, halfHeight));
  const half = 0.5 / density;
  const at: Edge = { distance: 0, x: 0, y: 0 };
  // The light lies along the top and the bottom, and the map is asked for as
  // its glass is first seen: the rows between, further in than the light
  // reaches, are passed over unmeasured.
  const band = GLOW_REACH + 2 / density;
  for (let row = 0; row < rows; row++) {
    const y = ((row + 0.5) / rows) * height - halfHeight;
    if (halfHeight - Math.abs(y) > band) continue;
    for (let column = 0; column < columns; column++) {
      const x = ((column + 0.5) / columns) * width - halfWidth;
      edgeOf(x, y, halfWidth, halfHeight, corner, exponent, at);
      const depth = -at.distance;
      if (depth < -half || depth > GLOW_REACH) continue;
      // How far the nearest edge's outward normal points up or down: 1 where
      // the edge lies flat, under the light, and 0 where it stands upright.
      const facing = at.y;
      if (facing <= 0) continue;
      const inside = Math.max(0, depth);
      const along = inside / RIM_WIDTH;
      const line = along < 1 ? 1 - along ** 1.5 : 0;
      const glow = GLOW * Math.exp(-inside / GLOW_FALL) * (1 - inside / GLOW_REACH);
      // Dimmed by how much of the pixel the shape covers.
      const alpha = shine * facing ** 3 * Math.max(line, glow) * clamp((depth + half) * density, 0, 1);
      if (alpha <= 0) continue;
      const i = (row * columns + column) * 4;
      data[i] = data[i + 1] = data[i + 2] = 255;
      data[i + 3] = Math.round(255 * alpha);
    }
  }
  return { columns, rows, data };
}

const rims = new Map<string, string>();
let palette: CanvasRenderingContext2D | null | undefined;

// The rim's picture for a shape, as a data URL: drawn once, and kept for the
// next glass of that shape.
function rimPicture(shape: Shape, shine: number, edge: Colour | null, density: number): string | undefined {
  const key = [shape.width, shape.height, shape.radius, shape.exponent ?? 2, shine, edge ?? "along", density].join("|");
  let url = rims.get(key);
  if (!url) {
    const { columns, rows, data } = edge ? rimMap(shape, shine, density, edge) : alongRimMap(shape, shine, density);
    const canvas = document.createElement("canvas");
    canvas.width = columns;
    canvas.height = rows;
    const context = canvas.getContext("2d", { willReadFrequently: true });
    if (!context) return;
    const image = context.createImageData(columns, rows);
    image.data.set(data);
    context.putImageData(image, 0, 0);
    url = canvas.toDataURL();
    rims.set(key, url);
  }
  return url;
}

// How far past a corner's arc its piece of the tile runs, as far as a rim lit
// along it glows where that's further, and how much of the straight side
// between two corners is stretched to fill the rest, in px.
const PAST = 3;
const BETWEEN = 2;

// The rim of glass on its way from one size to another: the corners of a
// small tile, with its straight sides stretched between them. The rim is the
// same all along a straight side, so this is the rim it would have drawn
// whole, without drawing a picture the size of the glass for a size it has
// for one frame.
function slicedRim(shape: Shape, shine: number, edge: Colour | null, density: number): string | undefined {
  const corner = clamp(shape.radius, 0, Math.min(shape.width, shape.height) / 2);
  const past = edge ? PAST : GLOW_REACH;
  const most = 2 * (corner + past) + BETWEEN;
  const wide = shape.width > most;
  const tall = shape.height > most;
  if (!wide && !tall) return rimPicture(shape, shine, edge, density);
  const tile = { ...shape, width: wide ? Math.ceil(most) : shape.width, height: tall ? Math.ceil(most) : shape.height, radius: corner };
  const picture = rimPicture(tile, shine, edge, density);
  if (!picture) return;
  // Along each axis: where each piece lies on the glass and its length, and where it starts on the tile and its length there.
  const along = (size: number, tiled: number, stretched: boolean): [at: number, length: number, from: number, of: number][] => {
    const end = stretched ? (tiled - BETWEEN) / 2 : size / 2;
    const pieces: [number, number, number, number][] = [
      [0, end, 0, end],
      [size - end, end, tiled - end, end],
    ];
    if (stretched) pieces.push([end, size - 2 * end, end, BETWEEN]);
    return pieces;
  };
  let pieces = "";
  for (const [x, width, fromX, ofX] of along(shape.width, tile.width, wide)) {
    for (const [y, height, fromY, ofY] of along(shape.height, tile.height, tall)) {
      pieces += `<svg x='${x}' y='${y}' width='${width}' height='${height}' viewBox='${fromX} ${fromY} ${ofX} ${ofY}' preserveAspectRatio='none'><use href='#tile'/></svg>`;
    }
  }
  return (
    "data:image/svg+xml," +
    encodeURIComponent(
      `<svg xmlns='http://www.w3.org/2000/svg' width='${shape.width}' height='${shape.height}'>` +
        `<defs><image id='tile' width='${tile.width}' height='${tile.height}' preserveAspectRatio='none' href='${picture}'/></defs>${pieces}</svg>`,
    )
  );
}

// The pictures loaded for a rim to change to, kept so that a theme come back
// to finds its own still loaded, and the rim each glass is waiting to take.
const loaded = new Map<string, HTMLImageElement>();
const awaited = new WeakMap<HTMLElement, string>();
const KEPT = 96;

// Outside Chromium a picture not yet used is loaded after the frame it's set
// in, and a rim changed to one is gone until it has: every rim on the page,
// for a few frames of a new theme. There the glass keeps the rim it has until
// the new one is ready to be painted.
function swapRim(element: HTMLElement, url: string): void {
  const swap = () => {
    if (awaited.get(element) !== url) return;
    awaited.delete(element);
    if (element.hasAttribute("data-rim")) element.style.setProperty("--lg-rim", `url("${url}")`);
  };
  awaited.set(element, url);
  // The rim it has already, as glass no theme recolours: nothing to wait for.
  if (element.style.getPropertyValue("--lg-rim") === `url("${url}")`) return swap();
  let picture = loaded.get(url);
  // Kept by when each was last asked for: a page goes back to the theme it left.
  loaded.delete(url);
  loaded.set(url, (picture ??= Object.assign(new Image(), { src: url })));
  if (loaded.size > KEPT) loaded.delete(loaded.keys().next().value!);
  if (picture.complete) return swap();
  (picture.decode?.() ?? Promise.reject()).then(swap, swap);
}

// Sets the glass's --lg-rim for its size, corners and page, and marks it
// data-rim, as its rim now draws its edge line. `moving` is glass whose size
// is changing from frame to frame; `kept` is glass whose rim is only changing
// colour, which keeps the one it has until the next can be painted.
function paintRim(element: HTMLElement, moving = false, kept = false): void {
  const style = getComputedStyle(element);
  const shape = shapeOf(element, style);
  palette ??= document.createElement("canvas").getContext("2d");
  if (!shape || !palette) return;
  const tuned = parseFloat(style.getPropertyValue("--lg-rim-shine"));
  const shine = Number.isFinite(tuned) ? clamp(tuned, 0, 1) : 0.13;
  // A rim lit along it has its edge drawn outside it, by styles.css.
  const edge = style.getPropertyValue("--lg-rim-lit").trim() === "along" ? null : parseColour(palette, style.getPropertyValue("--lg-edge").trim() || "transparent");
  const density = Math.min(devicePixelRatio || 1, 3);
  const url = (moving ? slicedRim : rimPicture)(shape, shine, edge, density);
  if (!url) return;
  if (kept && element.hasAttribute("data-rim") && !refractsBackdrop()) return swapRim(element, url);
  awaited.delete(element);
  element.style.setProperty("--lg-rim", `url("${url}")`);
  element.setAttribute("data-rim", "");
}

// Glass that had no shape when its rim was to be painted, in a dialog yet to
// open or a panel yet to be shown, takes its rim as it's first laid out:
// left to when the page is next idle, it would be seen without one.
function rimless(element: HTMLElement): void {
  if (!element.hasAttribute("data-rim")) paintRim(element);
}

// What a theme recolours, of the properties that ease.
const PAINTED = /color$|^fill$|^stroke$|shadow$/;
const OURS = '[class^="lg-"], [class*=" lg-"]';

// Colours that ease on hover would ease into a new theme too, each in its own
// time, while the page around them changes at once. Whatever colour is easing
// in or under glass is taken to its end before the theme is painted; what's on
// the move is left to run.
function together(): void {
  for (const animation of document.getAnimations?.() ?? []) {
    const property = (animation as CSSTransition).transitionProperty;
    if (!property || !PAINTED.test(property)) continue;
    const target = (animation.effect as KeyframeEffect | null)?.target;
    if (target?.closest(OURS)) animation.finish();
  }
}

// What to repaint when the page's theme changes, which no resize reports: a
// data-theme set anywhere, or the system's light or dark.
const repaints = new Set<() => void>();
let unwatch: (() => void) | undefined;

export function onThemeChange(repaint: () => void): () => void {
  repaints.add(repaint);
  if (!unwatch) {
    const run = () => {
      together();
      repaints.forEach((each) => each());
    };
    const observer = new MutationObserver(run);
    observer.observe(document.documentElement, { attributes: true, attributeFilter: ["data-theme"], subtree: true });
    const scheme = mediaQuery("(prefers-color-scheme: dark)");
    scheme.addEventListener?.("change", run);
    unwatch = () => {
      observer.disconnect();
      scheme.removeEventListener?.("change", run);
    };
  }
  return () => {
    repaints.delete(repaint);
    if (repaints.size) return;
    unwatch?.();
    unwatch = undefined;
  };
}

interface Fitting {
  /** Fits again now, once it has fitted at all: for settings changed without a resize. */
  refit(): void;
  /** Stops, and removes what fitting set. */
  stop(): void;
}

// How long, in ms, glass may be fitted for ahead of a paint, in any one
// second: a page that comes in with more glass than that has the rest
// fitted once it's idle.
const SPARE = 100;
const BURST = 1000;
// How long glass keeps one size before it's taken to have stopped changing, in ms.
const STILL = 120;
let burst = -Infinity;
let spent = 0;

// Whether the glass comes in with a dialog, a popover, a menu or a list
// opening: its fitting would hold up the opening, which is in motion while
// the glass in it is fitted.
const arriving = (element: HTMLElement): boolean => !!element.closest("dialog, [popover], .lg-menu-card, .lg-combobox-card");

// Whether the glass is in the window.
function onScreen(element: HTMLElement): boolean {
  const box = element.getBoundingClientRect();
  return !(!box.width || !box.height || box.bottom <= 0 || box.right <= 0 || box.top >= innerHeight || box.left >= innerWidth);
}

// Fits the glass before it's first painted, where it's on screen and there's
// time for it: fitted only once the page is idle, it would be seen for a
// moment without its bend, and then gain it. Glass out of sight or past that
// time is fitted once the page is idle, as it is again whenever it changes size.
// `sized` is told of each size at once, before it's painted. With `resized`,
// glass already fitted is told of each new size the same way, and is fitted
// again only once its size has stopped changing: fitted on every frame of a
// panel sliding open, it would hold up the slide. `patient` glass that comes
// in with something opening waits the same way, as does any not yet fitted
// that changes size again: a list's glass grows out of its field, and a lens
// filtered for a size it's passing through would bend only that much of it.
// Glass drawn over marked content isn't: its lens is drawn at each size.
function refitting(element: HTMLElement, fit: () => void, properties: string[], sized?: () => void, resized?: () => void, patient = false, early = false): Fitting {
  let cancel: (() => void) | undefined;
  let fitted = false;
  let seen = false;
  const first = () => {
    fitted = true;
    fit();
  };
  const onceStill = (then: () => void) => {
    const still = setTimeout(() => {
      cancel = whenIdle(then);
    }, STILL);
    cancel = () => clearTimeout(still);
  };
  const observer = sizeObserver(() => {
    sized?.();
    // Drawn glass already waiting keeps its turn: put off at each new size, a
    // card's wouldn't be drawn until it had opened, where idle time is only a wait.
    if (!fitted && seen && !patient) return;
    cancel?.();
    if (fitted && resized) {
      resized();
      return onceStill(fit);
    }
    const now = performance.now();
    if (now - burst > BURST) {
      burst = now;
      spent = 0;
    }
    const opening = !fitted && arriving(element);
    if (!fitted && (early || (!opening && spent < SPARE)) && onScreen(element)) {
      cancel = undefined;
      fitted = true;
      fit();
      spent += performance.now() - now;
      return;
    }
    if (!fitted && patient && (seen || opening)) return onceStill(first);
    seen = true;
    cancel = whenIdle(first);
  });
  observer.observe(element);
  return {
    refit: () => {
      if (fitted) fit();
    },
    stop: () => {
      cancel?.();
      observer.disconnect();
      for (const name of properties) element.style.removeProperty(name);
    },
  };
}

const NONE: Fitting = { refit() {}, stop() {} };

/** Only Chromium applies SVG filters to the live backdrop. */
export const refractsBackdrop = (): boolean => /Chrom(?:e|ium)\//.test(navigator.userAgent);

const MARK = "data-glisse-backdrop";

// What's seen of each content, measured once for all the glass asked in a frame.
let boxes: Map<HTMLElement, DOMRect> | null = null;

// A text's parts between whatever `at` matches outside any brackets.
function parts(text: string, at: RegExp): string[] {
  const found: string[] = [];
  let depth = 0;
  let from = 0;
  for (let to = 0; to <= text.length; to++) {
    const next = text[to] ?? "";
    if (next === "(") depth++;
    else if (next === ")") depth--;
    else if (to < text.length && (depth || !at.test(next))) continue;
    else {
      if (to > from) found.push(text.slice(from, to));
      from = to + 1;
    }
  }
  return found;
}

// One length of a clip path in pixels: so many, a share of `whole`, a sum of such, or the least, most or bounded of them, one within another. Any other is not a number.
function measured(length = "", whole: number): number {
  const terms = parts(length, /\s/);
  if (terms.length > 1) {
    let sum = 0;
    let sign = 1;
    for (const term of terms) {
      if (term === "+" || term === "-") sign = term === "-" ? -1 : 1;
      else sum += sign * measured(term, whole);
    }
    return sum;
  }
  const [, pick, among] = /^(calc|min|max|clamp|)\((.*)\)$/.exec(length) ?? [];
  if (among === undefined) {
    const [, value, unit] = /^(-?[\d.]+(?:e[+-]?\d+)?)(px|%)$/.exec(length) ?? [];
    return unit ? +value! * (unit === "%" ? whole / 100 : 1) : NaN;
  }
  if (!pick || pick === "calc") return measured(among, whole);
  const [first = NaN, ...rest] = parts(among, /,/).map((each) => measured(each.trim(), whole));
  return pick === "clamp" ? Math.max(first, Math.min(rest[0] ?? NaN, rest[1] ?? NaN)) : Math[pick as "min" | "max"](first, ...rest);
}

// A clip path's lengths, a sum in brackets being one of them.
const lengths = (shape: string) => parts(shape, /[\s,]/);

// How far a clip path cuts into a box, so wide and so tall in its own pixels, from its top, right, bottom and left:
// an inset, or the box around a circle, an ellipse or a polygon. What can't be read of one (a path, a length in other terms) cuts nothing.
function insets(path: string, wide: number, tall: number): number[] {
  const [, shape, within = ""] = /^(inset|circle|ellipse|polygon)\((.*)\)/.exec(path) ?? [];
  let cut: number[] = [];
  if (shape === "inset") {
    const [top = "0px", right = top, bottom = top, left = right] = lengths(within.split(/\s+round\s/)[0]!);
    cut = [measured(top, tall), measured(right, wide), measured(bottom, tall), measured(left, wide)];
  } else if (shape === "polygon") {
    const points = lengths(within.replace(/^(?:nonzero|evenodd),/, ""));
    const xs = points.filter((_, index) => index % 2 === 0).map((x) => measured(x, wide));
    const ys = points.filter((_, index) => index % 2).map((y) => measured(y, tall));
    cut = [Math.min(...ys), wide - Math.max(...xs), tall - Math.max(...ys), Math.min(...xs)];
  } else if (shape) {
    const [radii = "", at = "50% 50%"] = within.split(/\s*\bat\s+/);
    const [x = NaN, y = NaN] = lengths(at).map((length, index) => measured(length, index ? tall : wide));
    const [rx = NaN, ry = rx] =
      shape === "circle"
        ? [measured(lengths(radii)[0], Math.hypot(wide, tall) / Math.SQRT2)]
        : lengths(radii).map((length, index) => measured(length, index ? tall : wide));
    cut = [y - ry, wide - x - rx, tall - y - ry, x - rx];
  }
  return [0, 1, 2, 3].map((side) => Math.max(0, cut[side]!) || 0);
}

// Whether an element's sides are still the page's: not turned past halfway to its side, nor mirrored, by all that it and what holds it are turned and scaled by, taken together.
function upright(node: HTMLElement | null): boolean {
  let [a, b, c, d] = [1, 0, 0, 1];
  for (; node; node = node.parentElement) {
    const { transform = "", rotate = "", scale = "" } = getComputedStyle(node);
    const matrix = transform.slice(transform.indexOf("(") + 1).split(",").map(parseFloat);
    let [p = 1, q = 0, r = 0, s = 1] = transform.startsWith("matrix3d") ? [matrix[0], matrix[1], matrix[4], matrix[5]] : transform.startsWith("matrix") ? matrix : [];
    const [wide = 1, tall = wide] = scale.split(" ").map(parseFloat).filter(isFinite);
    [p, q, r, s] = [p * wide, q * tall, r * wide, s * tall];
    const [, by, unit] = /^(?:z |0 0 1 )?(-?[\d.]+(?:e[+-]?\d+)?)(deg|grad|rad|turn)$/.exec(rotate) ?? [];
    if (!unit && /\d*[1-9]/.test(rotate)) return false;
    const angle = (+(by ?? 0) * Math.PI) / { deg: 180, grad: 200, rad: Math.PI, turn: 0.5 }[unit ?? "deg"]!;
    const [cos, sin] = [Math.cos(angle), Math.sin(angle)];
    [p, q, r, s] = [cos * p - sin * q, sin * p + cos * q, cos * r - sin * s, sin * r + cos * s];
    [a, b, c, d] = [p * a + r * b, q * a + s * b, p * c + r * d, q * c + s * d];
  }
  return a > Math.abs(b) && d > Math.abs(c);
}

// What an element shows of itself is its content alone: a picture, a film, a drawing.
const REPLACED = /^(img|video|canvas|svg)$/i;

// The part of an element that can be seen, cut down by its own clip path and by every ancestor that
// keeps its content to its box (a large image inside a small scroller shows only the scroller).
function visibleBox(element: HTMLElement): DOMRect {
  const kept = boxes?.get(element);
  if (kept) return kept;
  let { left, top, right, bottom } = element.getBoundingClientRect();
  // As far as the body: what's shown over the page from there, as a context menu's card, has the page's content behind it.
  for (let node: HTMLElement | null = element; node && node !== document.documentElement; node = node.parentElement) {
    const style = getComputedStyle(node);
    const cut = style.clipPath && style.clipPath !== "none" ? style.clipPath : "";
    // Whatever keeps its content to its own box: a scroller, paint containment, a clip path.
    const kept = node === element ? "" : `${style.overflow} ${style.overflowX} ${style.overflowY} ${style.contain} ${style.contentVisibility}`;
    // Content kept from being drawn at all still has its place. A box so kept still draws itself, its background with it; a picture is nothing but its content.
    const undrawn = style.contentVisibility === "hidden" && (node !== element || REPLACED.test(node.tagName));
    if (!cut && !undrawn && !/hidden|clip|auto|scroll|paint|strict|content/.test(kept)) continue;
    if (undrawn) right = left;
    const clip = node.getBoundingClientRect();
    // A clip path is measured in the element's own pixels, which a transform scales.
    const wide = node.offsetWidth || clip.width;
    const tall = node.offsetHeight || clip.height;
    let sides = insets(cut, wide, tall);
    // Turned or mirrored, its sides aren't where the page has them: it's taken whole.
    if (sides.some(Boolean) && !upright(node)) sides = [0, 0, 0, 0];
    const [above, after, below, before] = sides.map((side, index) => side * ((index % 2 ? clip.width / wide : clip.height / tall) || 1));
    left = Math.max(left, clip.left + before!);
    top = Math.max(top, clip.top + above!);
    right = Math.min(right, clip.right - after!);
    bottom = Math.min(bottom, clip.bottom - below!);
  }
  const box = new DOMRect(left, top, Math.max(0, right - left), Math.max(0, bottom - top));
  boxes?.set(element, box);
  return box;
}

// Whether the glass stands within the visible part of the content. Glass that
// reaches past it has something else behind the rest of it, which the content
// can't stand in for: a panel over the edge of a picture would be the
// picture's edge, smeared to its own.
function standsWithin(box: DOMRect, candidate: HTMLElement): boolean {
  const other = visibleBox(candidate);
  const overlaps = other.left < box.right && other.right > box.left && other.top < box.bottom && other.bottom > box.top;
  // To a pixel: boxes laid out at fractions of one.
  return overlaps && other.left <= box.left + 1 && other.right >= box.right - 1 && other.top <= box.top + 1 && other.bottom >= box.bottom - 1;
}

// Glass growing to fill what holds it, as a context menu's out of a point,
// stands where it will once grown: content it would leave on the way isn't
// taken up for the few frames it has it, to be dropped in sight.
const extent = (element: HTMLElement): HTMLElement | null => {
  const held = element.parentElement;
  return held?.hasAttribute("data-lg-extent") ? held : null;
};

function reach(element: HTMLElement, box = element.getBoundingClientRect()): DOMRect {
  const held = extent(element);
  if (!held) return box;
  const to = held.getBoundingClientRect();
  const left = Math.min(box.left, to.left);
  const top = Math.min(box.top, to.top);
  return new DOMRect(left, top, Math.max(box.right, to.right) - left, Math.max(box.bottom, to.bottom) - top);
}

/** The marked content behind the glass: the closest one whose visible part the glass stands within. */
export function findBackdrop(element: HTMLElement): HTMLElement | null {
  const box = reach(element);
  const behind = (candidate: HTMLElement) =>
    !candidate.contains(element) && !element.contains(candidate) && !(candidate instanceof SVGElement && candidate.ownerSVGElement) && standsWithin(box, candidate);
  // As far as the body: what's shown over the page from there, as a context menu's card, has the page's content behind it.
  for (let node = element.parentElement; node && node !== document.documentElement; node = node.parentElement) {
    const found = [...node.querySelectorAll<HTMLElement>(`[${MARK}]`)].find(behind);
    if (found) return found;
  }
  return null;
}

// Content can scroll out from under glass that stays, a bar fixed over a
// page and a picture going by, and either can be moved from under the other
// by the page's layout, which tells no one. Glass over marked content, or
// that has left some, is asked each frame if it still is.
const standing = new Set<() => void>();
let asking = 0;

function ask(): void {
  boxes = new Map();
  for (const still of [...standing]) still();
  boxes = null;
  // One asked may have stopped and begun again.
  cancelAnimationFrame(asking);
  asking = standing.size ? requestAnimationFrame(ask) : 0;
}

function onMoved(still: () => void): () => void {
  standing.add(still);
  asking ||= requestAnimationFrame(ask);
  return () => {
    standing.delete(still);
    if (standing.size) return;
    cancelAnimationFrame(asking);
    asking = 0;
  };
}

// Marked content coming, going, or being marked: told once a frame, however
// much of the page changed. So is the bending being turned off or on (see
// flat, in lens.ts), which changes what glass has behind it to bend: nothing,
// or what's there. And changing size, which may bring it under glass
// that had none of it: told once it has stopped, as a page being resized
// changes the size of all of it on every frame.
const finders = new Set<() => void>();
let watcher: MutationObserver | undefined;
let sizes: ResizeObserver | undefined;
const sized = new Map<HTMLElement, string>();
let finding = 0;
let settling: ReturnType<typeof setTimeout> | undefined;

const marked = (nodes: NodeList): boolean =>
  [...nodes].some((node) => node instanceof Element && (node.hasAttribute(MARK) || !!node.querySelector(`[${MARK}]`)));

// An SVG has no offset size.
const sizeOf = (content: HTMLElement) => {
  if (content.offsetWidth !== undefined) return `${content.offsetWidth} ${content.offsetHeight}`;
  const { width, height } = content.getBoundingClientRect();
  return `${width} ${height}`;
};

const tell = () => {
  for (const find of [...finders]) find();
};

function watchSizes(): void {
  for (const content of [...sized.keys()]) {
    if (content.isConnected && content.hasAttribute(MARK)) continue;
    sizes!.unobserve(content);
    sized.delete(content);
  }
  for (const content of document.querySelectorAll<HTMLElement>(`[${MARK}]`)) {
    if (sized.has(content) || (content instanceof SVGElement && content.ownerSVGElement)) continue;
    sized.set(content, sizeOf(content));
    sizes!.observe(content);
  }
}

export function onBackdropChange(found: () => void): () => void {
  if (!watcher) {
    watcher = new MutationObserver((records) => {
      if (finding || !records.some((record) => record.type === "attributes" || marked(record.addedNodes) || marked(record.removedNodes)))
        return;
      finding = requestAnimationFrame(() => {
        finding = 0;
        watchSizes();
        tell();
      });
    });
    watcher.observe(document.documentElement, { childList: true, subtree: true, attributes: true, attributeFilter: [MARK, REFRACTION] });
    sizes = sizeObserver(() => {
      let changed = false;
      for (const [content, was] of sized) {
        const now = sizeOf(content);
        if (now === was) continue;
        sized.set(content, now);
        changed = true;
      }
      if (!changed) return;
      clearTimeout(settling);
      settling = setTimeout(tell, STILL);
    });
    watchSizes();
  }
  finders.add(found);
  return () => {
    finders.delete(found);
    if (finders.size) return;
    watcher?.disconnect();
    watcher = undefined;
    sizes?.disconnect();
    sizes = undefined;
    sized.clear();
    cancelAnimationFrame(finding);
    clearTimeout(settling);
    finding = 0;
  };
}

// The lenses kept over marked content, by the content. Each frame, one lens
// over each piece of content places them all (see lens.ts), so the bend
// stays under every glass however it or the content moves.
const followed = new Map<HTMLElement, Set<Lens>>();
let following = 0;

function follow(): void {
  for (const lenses of followed.values()) lenses.values().next().value?.update();
  following = followed.size ? requestAnimationFrame(follow) : 0;
}

// Makes the glass a lens over the marked content behind it, as a thumb is
// over its track: the content is filtered with the glass's map placed where
// the glass stands, and the glass frosts it as usual. WebKit, which filters
// too slowly for a lens to move, has the glass draw its own bent rim instead
// (see drawn.ts), which follows the glass by itself.
function bend(element: HTMLElement, source: HTMLElement): Fitting {
  const whole = drawsWhole(source);
  const draws = whole || drawsLens();
  // A filtered lens is moved by hand, each frame its glass is on screen.
  const filter = (): Lens => {
    const made = createLens(element, source, GLASS);
    let lenses = followed.get(source);
    if (!lenses) followed.set(source, (lenses = new Set()));
    lenses.add(made);
    following ||= requestAnimationFrame(follow);
    return {
      setActive: made.setActive,
      update: made.update,
      refit: made.refit,
      destroy() {
        const lenses = followed.get(source);
        lenses?.delete(made);
        if (lenses && !lenses.size) followed.delete(source);
        made.destroy();
      },
    };
  };
  // A picture from another origin can't be read, and is bent as any other content is.
  const plain = () => (drawsLens() ? createDrawnLens(element, source, GLASS) : filter());
  const lens = whole ? createOpticLens(element, source, GLASS, { instead: plain }) : plain();
  let started = false;
  // Glass that draws its face has it from the first frame it's seen in, an
  // opening's too: left to when the page is idle, as a filter's fitting is,
  // a card would come up frosted and change its material on the way.
  if (whole && element.offsetWidth) {
    started = true;
    lens.setActive(true);
  }
  const fitting = refitting(
    element,
    () => {
      paintRim(element);
      if (started) return lens.refit();
      started = true;
      lens.setActive(true);
    },
    ["--lg-rim"],
    () => rimless(element),
    // At each size on its way to another, as a menu's card growing over a
    // picture, its rim is that size's: the last one's would be stretched
    // over it, corners and all.
    () => paintRim(element, true),
  );
  return {
    refit: fitting.refit,
    stop: () => {
      fitting.stop();
      lens.destroy();
    },
  };
}

// A browser bends what's behind glass a pixel at a time, every frame the
// glass or anything behind it moves: a frame's worth of work for a panel the
// size of a sheet, and for the sake of a rim that's a sliver of it. So glass
// above this area, in CSS pixels, frosts what's behind it and keeps its
// painted rim, but doesn't bend.
const VAST = 80_000;

/**
 * Bends what's behind the element. Content marked `data-glisse-backdrop`
 * behind it is bent in every browser: filtered with the glass's lens placed
 * where the glass stands, or in WebKit drawn bent by the glass. Over anything else, Chromium filters the live
 * backdrop with the same lens, and other browsers keep the frost and the lit
 * rim. `selection` is the tab bar's lifted lens, whose own bend is below;
 * with `bendsBackdrop` false it only takes its rims, and bends its backdrop
 * itself.
 *
 * The glass reads its settings (--lg-glass-bend, --lg-glass-dispersion,
 * --lg-rim-shine) when it fits, and again each time it renders, so settings
 * set from React, on it or above it, take effect at once.
 *
 * Plain glass with `bendsBackdrop` false only frosts what's behind it, as
 * glass too large to bend does (see VAST), and as any glass does under
 * `data-glisse-refraction="off"` (see flat, in lens.ts).
 */
/**
 * The glass this stands on, if it's inside one. Glass on glass has the glass under it behind it, not the page: it's
 * a faint layer on that (see styles.css), as a control in a panel is on a Mac. What opens over the page from inside
 * glass, as a menu's card, isn't on it.
 */
export function glassUnder(element: HTMLElement): HTMLElement | null {
  for (let at = element.parentElement; at; at = at.parentElement) {
    if (at.classList.contains("lg-glass")) return at;
    if (at.hasAttribute("popover") || at.matches("dialog, .lg-menu-card, .lg-combobox-card, .lg-context-menu-card")) return null;
  }
  return null;
}

export function useRefraction(ref: RefObject<HTMLElement | null>, selection = false, bendsBackdrop = true): void {
  const refit = useRef<(() => void) | null>(null);
  // Its rim is painted before it's first seen. The rest of its fitting, the
  // costlier part, waits for the page to be idle: without this the glass
  // would show for a moment with no rim, and then gain one.
  useLayout(() => {
    const element = ref.current;
    if (!element) return;
    if (selection) fitSelection(element, bendsBackdrop && refractsBackdrop());
    else {
      element.toggleAttribute("data-within", !!glassUnder(element));
      paintRim(element);
    }
  }, [ref, selection, bendsBackdrop]);
  // In time for the first paint too: what watches its size is told of it before then.
  useLayout(() => {
    const element = ref.current;
    if (!element) return;
    if (selection) {
      const stop = refractSelection(element, bendsBackdrop);
      // Fitted again after each render, as plain glass is: its corners may have been given another shape.
      refit.current = () => fitSelection(element, bendsBackdrop && refractsBackdrop());
      return () => {
        refit.current = null;
        stop();
      };
    }
    // The size its lens was last drawn for.
    let across = 0;
    let down = 0;
    // What it grows to, where it's held in that (see reach): its lens is
    // drawn for it there from the start, to be grown into. Drawn for each
    // size on the way it would be drawn too often, and drawn only once it
    // had stopped, the glass would open frosted and then change.
    const whole = extent(element) ?? element;
    const over = (source: HTMLElement | null) =>
      source
        ? bend(element, source)
        : refitting(
            element,
            () => {
              paintRim(element);
              if (bendsBackdrop && !flat(element) && refractsBackdrop() && whole.offsetWidth * whole.offsetHeight <= VAST) {
                fitBackdropLens(element, GLASS, whole);
                across = whole.offsetWidth;
                down = whole.offsetHeight;
              } else {
                element.style.removeProperty("--lg-filter");
                across = down = 0;
              }
            },
            ["--lg-filter", "--lg-rim"],
            () => rimless(element),
            () => {
              paintRim(element, true);
              // A lens filters only as far as it was drawn: glass grown past
              // it would show what's behind the rest of it plain, not even
              // frosted. Until it's fitted again it only frosts.
              if (across && (element.offsetWidth > across + 1 || element.offsetHeight > down + 1)) {
                element.style.removeProperty("--lg-filter");
                across = down = 0;
              }
            },
            true,
            whole !== element,
          );
    // A dialog opened over another has that one behind it, not the page's picture.
    const behind = () =>
      bendsBackdrop && !flat(element) && !element.hasAttribute("data-within") && !element.closest("dialog[data-over]")
        ? findBackdrop(element)
        : null;
    let source: HTMLElement | null = null;
    // Content it has left, which it may come to stand within again.
    let left: HTMLElement | null = null;
    let fitting = NONE;
    // Let go of what was behind it, with nothing yet fitted in its place.
    let bare = false;
    let stopStanding: (() => void) | undefined;
    // Where it and the content were when last asked.
    let stood: number[] = [];
    const still = () => {
      const content = source ?? left!;
      const box = reach(element);
      // What's seen of it: a scroller around it may close in while neither of them moves.
      const from = visibleBox(content);
      const now = [box.x, box.y, box.width, box.height, from.x, from.y, from.width, from.height];
      if (now.every((value, index) => value === stood[index])) return;
      stood = now;
      // Content it left that's no longer laid out isn't waited for: it's found again when it has a size.
      if (!source && !content.getClientRects().length) return void ((left = null), hold(null));
      if (standsWithin(box, content) !== !!source) find();
    };
    const hold = (next: HTMLElement | null) => {
      if (source) grown.unobserve(source);
      left = next ? null : (source ?? left);
      // Not kept once it's gone from the page, nor by flat glass, which is told when it's to bend again.
      if (!left?.isConnected || flat(element)) left = null;
      source = next;
      if (source) grown.observe(source);
      stood = [];
      if (!(source ?? left)) stopStanding = void stopStanding?.();
      else stopStanding ??= onMoved(still);
    };
    // A page may swap what's behind its glass: a new picture's element in place of the last.
    const find = () => {
      const found = behind();
      if (found === source && !bare) return void (left && !left.isConnected && hold(source));
      bare = false;
      fitting.stop();
      hold(found);
      fitting = over(found);
      // Stopping took its rim with it, and the new fitting waits for the page
      // to be idle: painted again now, the glass isn't left without one.
      paintRim(element);
    };
    // Glass that grows past its content, as a menu's card opened by a
    // picture's edge, or whose content shrinks from under it, lets go of it.
    // And glass put in its place only after it was laid out, as a card at the
    // pointer, looks once more from there.
    const laid = element.getBoundingClientRect();
    let placed = false;
    let looking = 0;
    const grown = sizeObserver(() => {
      const box = element.getBoundingClientRect();
      const moved = !placed && !source && (box.left !== laid.left || box.top !== laid.top || box.width !== laid.width || box.height !== laid.height);
      // The first size it's told of may be the one it was laid out with, its place not yet given.
      if (moved) placed = true;
      // Let go of now, ahead of this frame's paint: a lens drawn once more
      // would show the content over what lies past its edge.
      if (source && !standsWithin(reach(element, box), source)) {
        fitting.stop();
        fitting = NONE;
        hold(null);
        bare = true;
        paintRim(element);
      }
      // Next frame: its new fitting watches its size too, which can't begin while sizes are being told.
      if (moved || bare) {
        cancelAnimationFrame(looking);
        looking = requestAnimationFrame(find);
      }
    });
    hold(behind());
    fitting = over(source);
    refit.current = () => fitting.refit();
    grown.observe(element);
    const stopWatching = onThemeChange(() => paintRim(element, false, true));
    // Turned flat, or back, it's fitted again even with nothing marked behind it: its own backdrop is what it bent.
    let level = flat(element);
    const stopFinding = onBackdropChange(() => {
      find();
      if (level === flat(element)) return;
      level = !level;
      fitting.refit();
    });
    return () => {
      refit.current = null;
      grown.disconnect();
      cancelAnimationFrame(looking);
      stopWatching();
      stopFinding();
      stopStanding?.();
      fitting.stop();
      element.removeAttribute("data-rim");
    };
  }, [ref, selection, bendsBackdrop]);
  // After every render: cheap when nothing changed, as the maps are cached.
  useEffect(() => refit.current?.());
}

// A segmented control's lifted lens, on a light page, bends the track and the
// page behind it where the browser can: by Snell's law through a squircle rim
// (https://kube.io/blog/liquid-glass-css-svg/), pushed outwards, split into
// red, green and blue. Both its and the tab bar's lifted lenses take iOS's
// brighter rim from here; the tab bar bends its backdrop with the same lens
// as its labels (see segments.tsx).

const SELECTION_PROPERTIES = ["--lg-filter", "--lg-rim", "--lg-rim-bright"];

/**
 * Keeps a lifted selection's rims, and with `bendsBackdrop` its bend of what's
 * behind it, fitted to it as it grows. Returns a function that stops.
 */
export function refractSelection(element: HTMLElement, bendsBackdrop: boolean): () => void {
  const properties = bendsBackdrop ? SELECTION_PROPERTIES : SELECTION_PROPERTIES.filter((name) => name !== "--lg-filter");
  const fit = () => fitSelection(element, bendsBackdrop && refractsBackdrop());
  // Its rims are fitted as it's first laid out, as plain glass's is painted: it isn't seen without them.
  const fitting = refitting(element, fit, properties, () => element.style.getPropertyValue("--lg-rim") || fit());
  if (!bendsBackdrop) return fitting.stop;
  // Turned flat, or back, it's fitted again: what it bends with is taken from it, or given back.
  let level = flat(element);
  const stopWatching = onBackdropChange(() => {
    if (level === flat(element)) return;
    level = !level;
    fitting.refit();
  });
  return () => {
    stopWatching();
    fitting.stop();
  };
}

interface Selection {
  filter: string;
  rim: string;
  /** The brighter rim, for a light page. */
  brightRim: string;
}

const selections = new Map<string, Selection>();

function profile(bezel: number, thickness: number): { samples: Float32Array; maximum: number } {
  const samples = new Float32Array(128);
  let maximum = 0;
  for (let i = 0; i < samples.length; i++) {
    const t = Math.max(0.001, i / (samples.length - 1));
    const surface = (1 - (1 - t) ** 4) ** 0.25;
    const incident = Math.atan((1 - t) ** 3 / surface ** 3);
    const refracted = Math.asin(Math.sin(incident) / 1.5);
    samples[i] = Math.tan(incident - refracted) * (thickness + surface * bezel);
    maximum = Math.max(maximum, samples[i]!);
  }
  return { samples, maximum };
}

function selectionMaps({ width, height, radius, exponent = 2 }: Shape) {
  const density = Math.min(devicePixelRatio || 1, 2);
  const bezel = clamp(Math.min(width, height) * 0.12, 4, 10);
  const thickness = clamp(Math.min(width, height) * 0.2, 8, 24);
  const { samples, maximum } = profile(bezel, thickness);

  const canvas = document.createElement("canvas");
  canvas.width = Math.ceil(width * density);
  canvas.height = Math.ceil(height * density);
  const context = canvas.getContext("2d", { willReadFrequently: true })!;
  const field = context.createImageData(canvas.width, canvas.height);
  const shine = context.createImageData(canvas.width, canvas.height);
  const bright = context.createImageData(canvas.width, canvas.height);
  const at: Edge = { distance: 0, x: 0, y: 0 };

  for (let y = 0; y < canvas.height; y++) {
    for (let x = 0; x < canvas.width; x++) {
      const px = ((x + 0.5) * width) / canvas.width - width / 2;
      const py = ((y + 0.5) * height) / canvas.height - height / 2;
      // How far in from the edge, and the way the edge faces there.
      edgeOf(px, py, width / 2, height / 2, radius, exponent, at);
      const distance = -at.distance;
      const nx = at.x * Math.sign(px);
      const ny = at.y * Math.sign(py);

      let shift = 0;
      if (distance >= 0 && distance < bezel) {
        const sample = (distance / bezel) * (samples.length - 1);
        const lower = Math.floor(sample);
        const a = samples[lower]!;
        const b = samples[Math.min(lower + 1, samples.length - 1)]!;
        shift = a + (b - a) * (sample - lower);
      }

      const i = (y * canvas.width + x) * 4;
      field.data[i] = Math.round(127.5 + ((nx * shift) / maximum) * 127.5);
      field.data[i + 1] = Math.round(127.5 + ((ny * shift) / maximum) * 127.5);
      field.data[i + 2] = 128;
      field.data[i + 3] = 255;

      const light = -(nx + ny) * Math.SQRT1_2;
      const glint = Math.max(light, 0) ** 3;
      const reflected = Math.max(-light, 0) ** 3;
      shine.data[i] = shine.data[i + 1] = shine.data[i + 2] = 255;

      let alpha = 0;
      if (distance >= 0) {
        const bands = [0.18, 0.42, 0.66].map((centre) => Math.exp(-(((distance - centre) / 0.22) ** 2)));
        const peak = Math.max(...bands);
        alpha = peak * (0.06 + 0.8 * glint + 0.35 * reflected) * 0.85;
        for (let channel = 0; channel < 3; channel++) {
          shine.data[i + channel] = Math.round(255 * (0.65 + 0.35 * (peak ? bands[channel]! / peak : 0)));
        }
        // On a light page, iOS 26.1's held lens, measured: a white line about
        // 1.2px wide just inside its edge, lifting what's behind it 60-70% of
        // the way to white on every side, most where the light falls. Drawn
        // for the lens at rest, which a hold enlarges by about 1.3.
        const wide = [0.4, 0.5, 0.6].map((centre) => Math.exp(-(((distance - centre) / 0.4) ** 2)));
        const top = Math.max(...wide);
        for (let channel = 0; channel < 3; channel++) {
          bright.data[i + channel] = Math.round(255 * (0.85 + 0.15 * (top ? wide[channel]! / top : 0)));
        }
        bright.data[i + 3] = Math.round(clamp(top * (0.55 + 0.3 * glint + 0.15 * reflected), 0, 1) * 255);
      }
      shine.data[i + 3] = Math.round(clamp(alpha, 0, 1) * 255);
    }
  }

  context.putImageData(field, 0, 0);
  const displacement = canvas.toDataURL();
  context.putImageData(shine, 0, 0);
  const highlight = canvas.toDataURL();
  context.putImageData(bright, 0, 0);
  const brightHighlight = canvas.toDataURL();
  return { displacement, highlight, brightHighlight, scale: maximum * 2 };
}

// The filter only bends the rim. The rim highlight is applied in CSS, which
// Chromium positions correctly when it repaints part of the glass.
function selectionLens(shape: Shape): Selection {
  const { width, height } = shape;
  const key = [width, height, shape.radius, shape.exponent ?? 2].join("-");
  const cached = selections.get(key);
  if (cached) return cached;

  const { displacement, highlight, brightHighlight, scale } = selectionMaps(shape);
  const id = `glisse-selection-${selections.size}`;
  const box = { x: 0, y: 0, width, height };
  const filter = svg("filter", {
    id,
    ...box,
    filterUnits: "userSpaceOnUse",
    primitiveUnits: "userSpaceOnUse",
    "color-interpolation-filters": "sRGB",
  });
  filter.append(svg("feImage", { href: displacement, ...box, preserveAspectRatio: "none", result: "field" }));
  const channels = [
    ["r", 1.035, "1 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 1 0"],
    ["g", 1, "0 0 0 0 0 0 1 0 0 0 0 0 0 0 0 0 0 0 1 0"],
    ["b", 0.965, "0 0 0 0 0 0 0 0 0 0 0 0 1 0 0 0 0 0 1 0"],
  ] as const;
  for (const [name, factor, values] of channels) {
    filter.append(
      svg("feDisplacementMap", {
        in: "SourceGraphic",
        in2: "field",
        scale: scale * factor,
        xChannelSelector: "R",
        yChannelSelector: "G",
        result: `${name}-ray`,
      }),
      svg("feColorMatrix", { in: `${name}-ray`, type: "matrix", values, result: name }),
    );
  }
  filter.append(
    svg("feComposite", { in: "r", in2: "g", operator: "arithmetic", k2: 1, k3: 1, result: "rg" }),
    svg("feComposite", { in: "rg", in2: "b", operator: "arithmetic", k2: 1, k3: 1 }),
  );
  container().append(filter);

  const result = { filter: `url("#${id}")`, rim: `url("${highlight}")`, brightRim: `url("${brightHighlight}")` };
  selections.set(key, result);
  return result;
}

function fitSelection(element: HTMLElement, filtered: boolean): void {
  const shape = shapeOf(element);
  if (!shape) return;
  const { filter, rim, brightRim } = selectionLens(shape);
  if (filtered && flat(element)) element.style.removeProperty("--lg-filter");
  else if (filtered) element.style.setProperty("--lg-filter", filter);
  element.style.setProperty("--lg-rim", rim);
  element.style.setProperty("--lg-rim-bright", brightRim);
}

// Rehearsals take turns, one control's at a time, so a page of controls
// doesn't draw them all in the same frames.
const line: Array<() => void> = [];
let turn: (() => void) | null = null;
const pass = (from: () => void): void => {
  if (turn !== from) return;
  turn = null;
  line.shift()?.();
};

// How long what's behind must hold still before it's rehearsed over again;
// doubled, up to SETTLED, each time it changes again after that.
const SETTLE = 300;
const SETTLED = 2400;

// What a browser readies for one control's first lift serves every control
// like it, so of the controls of one kind on a page only one rehearses: the
// kinds rehearsed, and how many controls on the page each stands for.
const rehearsed = new Map<string, number>();
const marks = new WeakMap<Element, number>();
let marking = 0;

/**
 * The kind of control `control` is to rehearse as: those of one class and
 * theme, with a lens as tall as `lens`, scaled alike by the page, over the
 * same marked backdrop, are drawn alike.
 */
export function kindOf(control: HTMLElement, lens: Element = control): string {
  const behind = findBackdrop(control);
  if (behind && !marks.has(behind)) marks.set(behind, ++marking);
  const box = control.getBoundingClientRect();
  // To a tenth: a width laid out at a fraction of a pixel is a hundredth off its drawn one.
  const scaled = (drawn: number, laid: number) => (laid ? (drawn / laid).toFixed(1) : "1.0");
  return [
    control.className,
    control.dataset.variant ?? "",
    "destructive" in control.dataset ? "destructive" : "",
    "tint" in control.dataset ? control.style.getPropertyValue("--lg-tint") : "",
    control.closest<HTMLElement>("[data-theme]")?.dataset.theme ?? "",
    Math.round(lens.getBoundingClientRect().height),
    scaled(box.width, control.offsetWidth),
    scaled(box.height, control.offsetHeight),
    behind ? marks.get(behind) : 0,
  ].join("|");
}

/** Stops a rehearsal for good; `retry` has it tried again, as when its control was busy and no longer is. */
export type Rehearsal = (() => void) & { retry(): void };

/**
 * Runs a rehearsal of a first lift while the page is idle (see segments.tsx),
 * and again once what the lift is drawn over has changed and settled: the
 * backdrop, the page's theme, or a hidden page being shown. `run` calls its
 * argument when it's done, with whether it drew anything; `end` calls off one
 * under way, and is also called when none is: it must do nothing then. It's
 * left out while another control of the same `kind` has rehearsed. Given the
 * `control`, one that wasn't laid out then is tried again once it is.
 */
export function rehearsing(
  run: (done: (drew?: boolean) => void) => void,
  end: () => void,
  kind: () => string,
  control?: Element | null,
): Rehearsal {
  let cancel = (): void => {};
  let wait = 0;
  let settle = SETTLE;
  let changed = -Infinity;
  let settling = false;
  let stood: string | null = null;
  let running = false;
  const stand = (of: string) => {
    stood = of;
    rehearsed.set(of, (rehearsed.get(of) ?? 0) + 1);
  };
  const leave = () => {
    if (stood === null) return;
    const left = rehearsed.get(stood)! - 1;
    if (left) rehearsed.set(stood, left);
    else rehearsed.delete(stood);
    stood = null;
  };
  const go = () => {
    turn = go;
    cancel = whenCalm(() => {
      const of = kind();
      if (rehearsed.has(of)) {
        stand(of);
        return pass(go);
      }
      running = true;
      run((drew) => {
        running = false;
        if (drew) stand(of);
        pass(go);
      });
    });
  };
  const queue = () => {
    settling = false;
    if (turn) line.push(go);
    else go();
  };
  const off = () => {
    running = false;
    clearTimeout(wait);
    cancel();
    end();
    const at = line.indexOf(go);
    if (at >= 0) line.splice(at, 1);
    pass(go);
  };
  const again = () => {
    off();
    leave();
    const now = performance.now();
    if (!settling) settle = now - changed > 4 * SETTLED ? SETTLE : Math.min(settle * 2, SETTLED);
    changed = now;
    settling = true;
    wait = window.setTimeout(queue, settle);
  };
  const shown = () => document.hidden || again();
  document.addEventListener("visibilitychange", shown);
  // One under way as a press begins is called off and waits its turn again:
  // it would be drawn through the start of whatever the press drags.
  const pressed = () => {
    if (!running) return;
    off();
    queue();
  };
  const stops = [onBackdropChange(again), onThemeChange(again), onPress(pressed)];
  queue();
  let stopped = false;
  const stop = () => {
    stopped = true;
    off();
    leave();
    document.removeEventListener("visibilitychange", shown);
    stops.forEach((stop) => stop());
  };
  const retry = () => {
    if (stopped || stood !== null || settling || turn === go || line.includes(go)) return;
    queue();
  };
  // A control that wasn't laid out when its turn came, as in a panel that
  // isn't shown yet, rehearses once it is.
  if (control && typeof ResizeObserver !== "undefined") {
    let was = !unseen(control);
    const laid = sizeObserver(() => {
      const now = !unseen(control);
      if (now && !was) retry();
      was = now;
    });
    laid.observe(control);
    stops.push(() => laid.disconnect());
  }
  return Object.assign(stop, { retry });
}
