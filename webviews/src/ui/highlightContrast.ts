// HIGHLIGHT-CONTRAST: the one rule for every fill drawn behind text to mark it (the text selection,
// Find's matches and its current match) on every page and in the agent chat. A highlight starts from
// its theme color (the Ghostty config's selection color, the theme's find highlight) and keeps it
// whenever it already reads; on a surface where it does not (a chat bubble, a card, a code block,
// glass, either theme) only its OKLCH lightness moves, step by step away from the surface, until
// the fill stands out from what it sits on and the text on it still reads (Leo 2026-11-07: "the
// highlight, I feel like it needs to be able to, like, auto-recognize what kind of thing, and ...
// change the hover, the highlight color, like starting from whichever one it was at ... it's about,
// like, in relation to, say, some of the bubbles").
//
// The floors are WCAG 2 contrast ratios. A highlight sits behind text, so the WCAG 1.4.11 3:1 for
// UI parts is kept for the current Find match only (with its text kept readable on it); the other
// matches and a selection keep a smaller, still clearly visible step from the surface, and every
// highlight keeps its text at WCAG AA (4.5:1), or, for text already fainter than that on its surface,
// all the contrast the fill's step leaves it.
import { matchesMedia } from "./mediaQuery";
import { DESKTOP_LEVELS, parseComputedColor, type RGBA } from "../backdrop";
import {
  contrast,
  contrastFromLuminance,
  fromOklchTrigPacked8Bit,
  luminance,
  luminance8Bit,
  toOklch,
  BLACK,
  WHITE,
  type RGB,
} from "../theme/color";
import { readBackdrop } from "./glass/glassState";

/** How far a highlight's fill must stand from its surface, and its text from the fill. */
export type HighlightFloor = {
  /** WCAG 2 contrast of the fill against the surface under it. */
  surface: number;
  /** WCAG 2 contrast of the text against the fill. */
  ink: number;
};

export const HIGHLIGHT_FLOORS = {
  /** Selected text: plainly marked (the system light selection, #b3d7ff on white, is 1.4), its text as
   * readable as before. */
  selection: { surface: 1.3, ink: 4.5 },
  /** Find's other matches: a softer mark than the current one. */
  findMatch: { surface: 1.3, ink: 4.5 },
  /** Find's current match: the UI-part floor, so it is found at a glance among the others. */
  findCurrent: { surface: 3, ink: 4.5 },
} as const satisfies Record<string, HighlightFloor>;

/** One highlight fit to a surface: its fill and the text color to draw on it. */
export type FitHighlight = { fill: RGB; ink: RGB };

const LIGHTNESS_STEP = 0.01;

/** `top` over the opaque `bottom`, channels 0...1. */
export function over(top: RGBA, bottom: RGB): RGB {
  const a = top.a;
  return {
    r: (top.r / 255) * a + bottom.r * (1 - a),
    g: (top.g / 255) * a + bottom.g * (1 - a),
    b: (top.b / 255) * a + bottom.b * (1 - a),
  };
}

/**
 * The color macOS WebKit paints for an opaque `::selection` background: it never paints one as is,
 * but the translucent color (alpha 0.6, 0.667, 0.733 or 0.8, the least whose channels stay >= 0)
 * that over white looks like it (Color::blendWithWhite). A translucent color is kept.
 */
const WEBKIT_SELECTION_ALPHAS = [0.6, 0.667, 0.733, 0.8] as const;

export function webKitSelectionColor(color: RGBA): RGBA {
  if (color.a < 1) return color;
  for (let i = 0; i < WEBKIT_SELECTION_ALPHAS.length; i += 1) {
    const alpha = WEBKIT_SELECTION_ALPHAS[i]!;
    const offset = 255 * (1 - alpha);
    const r = (color.r - offset) / alpha;
    const g = (color.g - offset) / alpha;
    const b = (color.b - offset) / alpha;
    if (r >= 0 && g >= 0 && b >= 0) return { r, g, b, a: alpha };
  }
  return color;
}

/** The best of `ink` and the other of black and white for text on `fill`. */
const readableInk = (fill: RGB): RGB => (contrast(BLACK, fill) >= contrast(WHITE, fill) ? BLACK : WHITE);

/** Room kept for a fainter text's floor: hue and chroma make the ratios multiply only roughly. */
const INK_SLACK = 1.15;

/**
 * `base` (as it draws over `surface`) fit to the floors: unchanged when it passes, else its OKLCH
 * lightness stepped away from the surface (toward the text first, then the other way) until fill
 * and text both pass. With `freeInk` the text may change too (Find's current match draws its own
 * text color): the more readable of black and white is tried after it. With no passing step it
 * returns the step closest to passing, which never trades the text's legibility for the fill's.
 */
export function fitHighlight(
  base: RGBA,
  surface: RGB,
  ink: RGB,
  floor: HighlightFloor,
  options: { freeInk?: boolean } = {},
): FitHighlight {
  return fitHighlightOn(base, [surface], ink, floor, options);
}

/**
 * The fit for every surface at once (a selection that starts on a bubble and ends on the page): it
 * starts from the base over the surface it reads worst on and passes only when it passes on all of
 * them, as `fitHighlight` does for one.
 */
export function fitHighlightOn(
  base: RGBA,
  surfaces: readonly RGB[],
  ink: RGB,
  floor: HighlightFloor,
  options: { freeInk?: boolean } = {},
): FitHighlight {
  const surfaceCount = surfaces.length;
  if (!surfaceCount) return { fill: over(base, WHITE), ink };
  const surfaceLums: number[] = [];
  for (let i = 0; i < surfaceCount; i += 1) surfaceLums.push(luminance(surfaces[i]!));
  let worst = surfaces[0]!;
  let start = over(base, worst);
  let worstContrast = contrastFromLuminance(luminance(start), surfaceLums[0]!);
  for (let i = 1; i < surfaceCount; i += 1) {
    const surface = surfaces[i]!;
    const blended = over(base, surface);
    const ratio = contrastFromLuminance(luminance(blended), surfaceLums[i]!);
    if (ratio < worstContrast) {
      worst = surface;
      start = blended;
      worstContrast = ratio;
    }
  }
  // The page's own text color (a selection, the other matches) keeps what the fill's step from the
  // surface leaves it when it is fainter than that already: contrast ratios multiply along lightness,
  // so asking more could never pass. A color the highlight draws its text in itself (`freeInk`, Find's
  // current match) is chosen for the fill and always keeps AA, switching to black or white if needed.
  // Over several surfaces (a selection from a bubble to the page, or one surface under a see-through
  // window over any desktop) the text is held to what it has on the surface it reads worst on: the
  // fill is one opaque color, so its text reads the same over all of them, and a floor taken from
  // the best one (a dark desktop) could leave no fill that also stands off the lightest.
  const floorSurface = floor.surface;
  const floorScale = floorSurface * INK_SLACK;
  const freeInk = Boolean(options.freeInk);
  const inkFloorOf = (textLum: number): number => {
    if (freeInk) return floor.ink;
    let minContrast = Infinity;
    for (let i = 0; i < surfaceCount; i += 1) {
      minContrast = Math.min(minContrast, contrastFromLuminance(textLum, surfaceLums[i]!));
    }
    return Math.min(floor.ink, minContrast / floorScale);
  };
  const scoreLum = (fillLum: number, textLum: number, textFloor: number): number => {
    let minScore = contrastFromLuminance(textLum, fillLum) / textFloor;
    for (let i = 0; i < surfaceCount; i += 1) {
      minScore = Math.min(minScore, contrastFromLuminance(fillLum, surfaceLums[i]!) / floorSurface);
    }
    return minScore;
  };
  const startLum = luminance(start);
  const initialInkLum = luminance(ink);
  const initialInkFloor = inkFloorOf(initialInkLum);
  let bestScore = scoreLum(startLum, initialInkLum, initialInkFloor);
  if (bestScore >= 1) return { fill: start, ink };
  // A highlight that draws its own text may take black or white where its own color cannot pass
  // (a 3:1 fill on a light gray surface is dark, and needs white text).
  const inks = freeInk ? [ink, BLACK, WHITE] : [ink];
  let best: FitHighlight = { fill: start, ink };
  const origin = toOklch(start);
  const originRadians = (origin.h * Math.PI) / 180;
  const originCos = Math.cos(originRadians);
  const originSin = Math.sin(originRadians);
  const surfaceLightness = toOklch(worst).l;
  for (let inkIndex = 0; inkIndex < inks.length; inkIndex += 1) {
    const text = inks[inkIndex]!;
    const textLum = inkIndex === 0 ? initialInkLum : luminance(text);
    const textFloor = inkIndex === 0 ? initialInkFloor : inkFloorOf(textLum);
    const textLightness = toOklch(text).l;
    const toward = textLightness !== surfaceLightness ? Math.sign(textLightness - surfaceLightness) : 1;
    for (let pass = 0; pass < 2; pass += 1) {
      const direction = pass === 0 ? toward : -toward;
      const delta = direction * LIGHTNESS_STEP;
      for (let l = origin.l; l >= 0 && l <= 1; l += delta) {
        // Scored as it will paint: 8 bits a channel (highlightCss), so a fill at the floor stays on it.
        const packed = fromOklchTrigPacked8Bit(l, origin.c, originCos, originSin);
        const r8 = (packed >> 16) & 0xff;
        const g8 = (packed >> 8) & 0xff;
        const b8 = packed & 0xff;
        const fillLum = luminance8Bit(r8, g8, b8);
        const textContrast = contrastFromLuminance(textLum, fillLum);
        let value = textContrast / textFloor;
        for (let i = 0; i < surfaceCount; i += 1) {
          value = Math.min(value, contrastFromLuminance(fillLum, surfaceLums[i]!) / floorSurface);
        }
        if (value >= 1) return { fill: { r: r8 / 255, g: g8 / 255, b: b8 / 255 }, ink: text };
        if (value > bestScore) {
          best = { fill: { r: r8 / 255, g: g8 / 255, b: b8 / 255 }, ink: text };
          bestScore = value;
        }
        // Toward the text, past the point where it stops reading on the fill, no further step helps.
        if (direction === toward && !(textContrast >= textFloor)) break;
      }
    }
  }
  return best;
}

/** A CSS color for `color`. Translucent by a hair, so WebKit paints a selection in it as is (an
 * opaque one it blends with white, webKitSelectionColor). */
export function highlightCss(color: RGB): string {
  const channel = (value: number) => Math.round(Math.min(Math.max(value, 0), 1) * 255);
  return `rgb(${channel(color.r)} ${channel(color.g)} ${channel(color.b)} / 0.99)`;
}

const isShadowRoot = (node: Node): node is ShadowRoot =>
  typeof ShadowRoot !== "undefined" && node instanceof ShadowRoot;

/** The element a node draws in: itself, its parent, or a shadow root's host. */
function elementOf(node: Node | null): Element | null {
  for (let at = node; at; at = at.parentNode ?? (isShadowRoot(at) ? at.host : null)) {
    if (at.nodeType === 1) return at as Element;
  }
  return null;
}

/** The parent element across a shadow root boundary. */
function parentOf(element: Element): Element | null {
  if (element.parentElement) return element.parentElement;
  const root = element.parentNode;
  return root && isShadowRoot(root) ? root.host : null;
}

/** The layers of a background: its color, then the solid stops of any gradient layer over it (a
 * card that lays its tint as `linear-gradient(X, X)`). Top first. */
const BACKGROUND_LAYER_SPLIT = /,(?![^(]*\))(?=\s*(?:linear|radial|conic|url|none))/;
const LINEAR_GRADIENT_PREFIX = /^\s*linear-gradient/;
const COLOR_STOP_RE = /(?:rgba?|color)\([^()]*\)/g;

const sameFiniteOrNonFinite = (a: number, b: number) => a === b || (!Number.isFinite(a) && !Number.isFinite(b));

function sameRgba(a: RGBA, b: RGBA): boolean {
  return (
    sameFiniteOrNonFinite(a.r, b.r) &&
    sameFiniteOrNonFinite(a.g, b.g) &&
    sameFiniteOrNonFinite(a.b, b.b) &&
    sameFiniteOrNonFinite(a.a, b.a)
  );
}

const EMPTY_LAYERS: readonly RGBA[] = [];
// colour-allow: CSS computed value for a transparent background (contributes no surface layer)
const CLEAR_BG_RGBA = "rgba(0, 0, 0, 0)";

function isClearBackground(rawColor: string): boolean {
  return !rawColor || rawColor === "transparent" || rawColor === CLEAR_BG_RGBA;
}

function backgroundLayers(style: CSSStyleDeclaration, colorCache?: Map<string, RGBA | null>): readonly RGBA[] {
  const image = style.backgroundImage;
  const rawColor = style.backgroundColor;
  const parseColor = (raw: string): RGBA | null => {
    if (!colorCache) return parseComputedColor(raw);
    let parsed = colorCache.get(raw);
    if (parsed === undefined) {
      parsed = parseComputedColor(raw);
      colorCache.set(raw, parsed);
    }
    return parsed;
  };
  if (!image || image === "none") {
    if (isClearBackground(rawColor)) {
      return EMPTY_LAYERS;
    }
    const color = parseColor(rawColor);
    return color && color.a > 0 ? [color] : EMPTY_LAYERS;
  }
  const layers: RGBA[] = [];
  const parts = image.split(BACKGROUND_LAYER_SPLIT);
  for (let i = 0; i < parts.length; i += 1) {
    const layer = parts[i]!;
    if (!LINEAR_GRADIENT_PREFIX.test(layer)) continue;
    COLOR_STOP_RE.lastIndex = 0;
    let first: RGBA | null = null;
    let valid = true;
    let match: RegExpExecArray | null;
    while ((match = COLOR_STOP_RE.exec(layer)) !== null) {
      const stop = parseColor(match[0]);
      if (!stop) {
        valid = false;
        break;
      }
      if (first === null) {
        first = stop;
      } else if (!sameRgba(stop, first)) {
        valid = false;
        break;
      }
    }
    // Only a solid layer (every stop the same) is a surface; a sheen or fade is not.
    if (valid && first !== null && first.a > 0) layers.push(first);
  }
  if (!isClearBackground(rawColor)) {
    const color = parseColor(rawColor);
    if (color && color.a > 0) layers.push(color);
  }
  return layers.length > 0 ? layers : EMPTY_LAYERS;
}

/** Surfaces already read in one pass, per element (ancestors shared by many matches read once). */
export type SurfaceMemo = Map<Element, RGB>;

/** The page canvas under every background: black in a dark page, else white. */
function canvasOf(element: Element): RGB {
  const view = element.ownerDocument.defaultView;
  const scheme = view?.getComputedStyle(element.ownerDocument.documentElement).colorScheme ?? "";
  const dark =
    scheme.includes("dark") && (!scheme.includes("light") || matchesMedia("(prefers-color-scheme: dark)", view));
  return dark ? BLACK : WHITE;
}

/** On `<html>` while the page background is not opaque (pages/shared/desktop.ts SEE_THROUGH_ATTRIBUTE):
 * the window draws its tint over a picture or the desktop under the page, natively. */
const SEE_THROUGH_ATTRIBUTE = "data-cmux-see-through";

/** The least tint a window lays over a background picture (ThemeTokens.wallpaperTintOpacity's floor),
 * for a host that sends no tint of its own: the widest the desktop can show through. */
const LEAST_WALLPAPER_TINT = 0.52;

/** The window's tint under a see-through page: the host's `--cmux-window-tint` (WebTheme.swift), else
 * the glass lens's wash (`cmuxTheme.backdrop`), else the page token at its own opacity, or at the least
 * wallpaper tint where that token is opaque (a picture behind an Opacity 100% window). */
function windowTint(doc: Document): RGBA {
  const sent = resolveCssColor(doc, "var(--cmux-window-tint, transparent)");
  if (sent && sent.a > 0) return sent;
  const view = doc.defaultView;
  const wash = view ? readBackdrop(view).tint : "transparent";
  const lens = wash === "transparent" ? null : resolveCssColor(doc, wash);
  if (lens && lens.a > 0) return lens;
  const token = resolveCssColor(doc, "var(--cmux-surface-token, transparent)");
  if (token && token.a > 0) return token.a < 1 ? token : { ...token, a: LEAST_WALLPAPER_TINT };
  return { r: 0, g: 0, b: 0, a: 0 };
}

/**
 * What lies under the page's root, as the eye sees it: the page canvas (black in a dark page, else
 * white) when the page is opaque or has no host; under a see-through window, which draws its tint over
 * a picture or the desktop that the page cannot see, that tint over every desktop from black to white.
 * A highlight fit on all of them stands out whatever is behind the window. Before 2026-11-15 the
 * see-through root was taken as black, so a bubble over a light picture measured far darker than it
 * showed, and a selection the bubble's own color passed (Monokai Classic at Opacity 0.85: 1.02:1 on
 * screen).
 */
export function pageCanvases(doc: Document): RGB[] {
  const root = doc.documentElement;
  if (!root.hasAttribute(SEE_THROUGH_ATTRIBUTE)) return [canvasOf(root)];
  const tint = windowTint(doc);
  return DESKTOP_LEVELS.map((level) => over(tint, { r: level, g: level, b: level }));
}

/** The backgrounds over the page's root under one element, bottom first: an opaque one starts the
 * stack (`solid`), else the stack sits on the root's canvas. */
type Stack = { solid: RGB | null; layers: readonly RGBA[] };

const EMPTY_STACK: Stack = { solid: null, layers: EMPTY_LAYERS };

/** Stacks already read in one pass, per element (ancestors shared by many nodes read once). */
export type StackMemo = Map<Element, Stack>;

function stackUnder(
  element: Element,
  memo: StackMemo,
  styleMemo?: Map<Element, CSSStyleDeclaration>,
  colorCache?: Map<string, RGBA | null>,
): Stack {
  const known = memo.get(element);
  if (known) return known;
  const view = element.ownerDocument.defaultView;
  let style: CSSStyleDeclaration | undefined;
  if (view) {
    style = styleMemo?.get(element);
    if (style === undefined) {
      style = view.getComputedStyle(element);
      styleMemo?.set(element, style);
    }
  }
  const layers = style ? backgroundLayers(style, colorCache) : EMPTY_LAYERS;
  const parent = parentOf(element);
  if (layers.length === 0) {
    const inherited = parent ? stackUnder(parent, memo, styleMemo, colorCache) : EMPTY_STACK;
    memo.set(element, inherited);
    return inherited;
  }
  let firstOpaque = -1;
  for (let i = 0; i < layers.length; i += 1) {
    if (layers[i]!.a >= 0.999) {
      firstOpaque = i;
      break;
    }
  }
  let folded: Stack;
  if (firstOpaque >= 0) {
    let color = over(layers[firstOpaque]!, WHITE);
    for (let i = firstOpaque - 1; i >= 0; i -= 1) {
      color = over(layers[i]!, color);
    }
    folded = { solid: color, layers: EMPTY_LAYERS };
  } else {
    const below = parent ? stackUnder(parent, memo, styleMemo, colorCache) : EMPTY_STACK;
    if (below.solid !== null) {
      let color = below.solid;
      for (let i = layers.length - 1; i >= 0; i -= 1) {
        color = over(layers[i]!, color);
      }
      folded = { solid: color, layers: EMPTY_LAYERS };
    } else {
      const combined = below.layers.slice();
      for (let i = layers.length - 1; i >= 0; i -= 1) {
        combined.push(layers[i]!);
      }
      folded = { solid: null, layers: combined };
    }
  }
  memo.set(element, folded);
  return folded;
}

function resolveStackSurfaces(stack: Stack, canvases: readonly RGB[], resolvedByStack: Map<Stack, RGB[]>): RGB[] {
  const cached = resolvedByStack.get(stack);
  if (cached !== undefined) return cached;
  let found: RGB[];
  if (stack.solid !== null) {
    found = [stack.solid];
  } else {
    found = [];
    const stackLayers = stack.layers;
    for (let c = 0; c < canvases.length; c += 1) {
      let surface = canvases[c]!;
      for (let l = 0; l < stackLayers.length; l += 1) {
        surface = over(stackLayers[l]!, surface);
      }
      let dup = false;
      for (let k = 0; k < found.length; k += 1) {
        const one = found[k]!;
        if (one.r === surface.r && one.g === surface.g && one.b === surface.b) {
          dup = true;
          break;
        }
      }
      if (!dup) found.push(surface);
    }
  }
  resolvedByStack.set(stack, found);
  return found;
}

/** Reads the surfaces under nodes of one document over each of its canvases (`pageCanvases`): each
 * element's styles once per pass, then plain arithmetic per canvas. Equal surfaces come back once. */
export function surfaceReader(doc: Document): (node: Node | null) => RGB[] {
  const canvases = pageCanvases(doc);
  const defaultSurfaces = [canvases[0]!];
  const memo: StackMemo = new Map();
  const resolvedByStack = new Map<Stack, RGB[]>();
  const colorCache = new Map<string, RGBA | null>();
  return (node) => {
    const element = elementOf(node);
    if (!element) return defaultSurfaces;
    const stack = stackUnder(element, memo, undefined, colorCache);
    return resolveStackSurfaces(stack, canvases, resolvedByStack);
  };
}

/** Reads both the surface stack and text ink of a node with a single `getComputedStyle` per element
 * and per-pass parsed-color caching, avoiding duplicate style queries when painting many Find ranges. */
export function surfaceAndInkReader(doc: Document): {
  readSurfaces: (node: Node | null) => RGB[];
  readInk: (node: Node | null, surface: RGB) => RGB;
} {
  const canvases = pageCanvases(doc);
  const defaultSurfaces = [canvases[0]!];
  const memo: StackMemo = new Map();
  const styleMemo = new Map<Element, CSSStyleDeclaration>();
  const resolvedByStack = new Map<Stack, RGB[]>();
  const colorCache = new Map<string, RGBA | null>();
  const parseColor = (raw: string): RGBA | null => {
    let parsed = colorCache.get(raw);
    if (parsed === undefined) {
      parsed = parseComputedColor(raw);
      colorCache.set(raw, parsed);
    }
    return parsed;
  };
  return {
    readSurfaces: (node) => {
      const element = elementOf(node);
      if (!element) return defaultSurfaces;
      const stack = stackUnder(element, memo, styleMemo, colorCache);
      return resolveStackSurfaces(stack, canvases, resolvedByStack);
    },
    readInk: (node, surface) => {
      const element = elementOf(node);
      if (!element) return readableInk(surface);
      let style = styleMemo.get(element);
      if (style === undefined) {
        const view = element.ownerDocument.defaultView;
        if (!view) return readableInk(surface);
        style = view.getComputedStyle(element);
        styleMemo.set(element, style);
      }
      const color = parseColor(style.color);
      return color ? over(color, surface) : readableInk(surface);
    },
  };
}

/**
 * The opaque color behind `node`: every background from it up to the page's root, composited, over
 * the page canvas. Reads one computed style per ancestor, so it costs the depth of the tree, never
 * its size; `memo` shares the ancestors' answers across one pass. A see-through page has more than
 * one canvas: `surfaceReader` reads them all.
 */
export function surfaceUnder(node: Node | null, memo?: SurfaceMemo): RGB {
  const element = elementOf(node);
  if (!element) return WHITE;
  const known = memo?.get(element);
  if (known) return known;
  const view = element.ownerDocument.defaultView;
  const layers = view ? backgroundLayers(view.getComputedStyle(element)) : [];
  const firstOpaque = layers.findIndex((layer) => layer.a >= 0.999);
  const parent = parentOf(element);
  let color: RGB = firstOpaque >= 0 ? WHITE : parent ? surfaceUnder(parent, memo) : canvasOf(element);
  // From the bottom layer up; anything under the first opaque layer is covered.
  const visible = firstOpaque >= 0 ? layers.slice(0, firstOpaque + 1) : layers;
  for (let index = visible.length - 1; index >= 0; index -= 1) color = over(visible[index]!, color);
  memo?.set(element, color);
  return color;
}

/** The text color `node` draws in, over its surface. */
export function inkOf(node: Node | null, surface: RGB): RGB {
  const element = elementOf(node);
  const view = element?.ownerDocument.defaultView;
  const color = element && view ? parseComputedColor(view.getComputedStyle(element).color) : null;
  return color ? over(color, surface) : readableInk(surface);
}

const probes = new WeakMap<Document, HTMLElement>();

/**
 * A CSS color expression resolved to its computed color. Through one hidden probe per document,
 * placed once outside the body, so a read never adds or removes nodes (no observer of the page
 * sees it) on every selection change or Find paint.
 */
export function resolveCssColor(doc: Document, expression: string): RGBA | null {
  const view = doc.defaultView;
  if (!view) return null;
  let probe = probes.get(doc);
  if (!probe?.isConnected) {
    probe = doc.createElement("span");
    probe.setAttribute("aria-hidden", "true");
    probe.dataset.cmuxColorProbe = "";
    probe.style.cssText = "position:absolute;width:0;height:0;overflow:hidden;visibility:hidden;pointer-events:none";
    doc.documentElement.append(probe);
    probes.set(doc, probe);
  }
  probe.style.color = "";
  probe.style.color = expression;
  if (!probe.style.color) return null;
  return parseComputedColor(view.getComputedStyle(probe).color);
}
