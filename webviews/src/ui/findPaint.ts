// Find's highlights drawn to the surface under each match (HIGHLIGHT-CONTRAST, highlightContrast.ts):
// one shared painter for Find in Chat, the diff and code views and the Markdown page. The matches
// are grouped by the fill they get on their surface (a bubble, a card, a code block, the page), and
// each group is a CSS custom highlight of its own with a rule for its colors, in one stylesheet per
// document (and per shadow root that draws matches). A page has a handful of surfaces, so a paint
// makes a handful of highlights however many matches it draws. The current match takes the strong
// fill and its own text color, the others a softer one that keeps the text's color. A page keeps
// its own two highlights (every match, and the current one) registered for what reads them (the
// transcript finds its current match there); their stylesheet rules are only the fallback where
// this painter cannot run, and its groups draw over them (`priority`).
import { getMediaQuery } from "./mediaQuery";
import { observeRootAttributes } from "./rootAttributeObserver";
import { isPageHidden, onPageVisibilityChange } from "./visibleInterval";
import {
  fitHighlightOn,
  highlightCss,
  HIGHLIGHT_FLOORS,
  resolveCssColor,
  surfaceAndInkReader,
  type HighlightFloor,
} from "./highlightContrast";
import type { RGB } from "../theme/color";
import type { RGBA } from "../backdrop";

/** The theme colors a page's Find starts from: CSS color expressions (custom properties allowed). */
export type FindColors = {
  /** The other matches' fill (a soft tint of the highlight). */
  match: string;
  /** The current match's fill. */
  current: string;
  /** The current match's text color. */
  currentInk: string;
};

type HighlightRegistry = { set(name: string, value: unknown): void; delete(name: string): void };
type HighlightCtor = new (...ranges: Range[]) => { priority: number };
type StyledRoot = DocumentOrShadowRoot & { adoptedStyleSheets: CSSStyleSheet[] };

function registry(): HighlightRegistry | undefined {
  return (globalThis.CSS as unknown as { highlights?: HighlightRegistry } | undefined)?.highlights;
}

function highlightCtor(): HighlightCtor | undefined {
  return (globalThis as unknown as { Highlight?: HighlightCtor }).Highlight;
}

/** The highlight names a painter last set, per base name, so the next paint and a clear remove them. */
const painted = new Map<string, string[]>();
/** One stylesheet per base name: its groups' rules, adopted wherever its matches draw. */
const sheets = new Map<
  string,
  { sheet: CSSStyleSheet | null; css: string; roots: WeakSet<StyledRoot>; refs: Set<WeakRef<StyledRoot>> }
>();

function sheetFor(name: string) {
  let entry = sheets.get(name);
  if (!entry) {
    let sheet: CSSStyleSheet | null = null;
    try {
      sheet = typeof CSSStyleSheet === "function" ? new CSSStyleSheet() : null;
    } catch {
      // Constructable stylesheets unavailable: the matches stay unstyled; Find still counts them.
    }
    entry = { sheet, css: "", roots: new WeakSet(), refs: new Set() };
    sheets.set(name, entry);
  }
  return entry;
}

function adopt(name: string, root: StyledRoot) {
  const entry = sheetFor(name);
  if (!entry.sheet || entry.roots.has(root)) return;
  try {
    root.adoptedStyleSheets = [...root.adoptedStyleSheets, entry.sheet];
    entry.roots.add(root);
    entry.refs.add(new WeakRef(root));
    if (entry.refs.size > 32) {
      for (const ref of entry.refs) if (ref.deref() === undefined) entry.refs.delete(ref);
    }
  } catch {
    // A root that refuses adoption keeps its matches unstyled.
  }
}

/** Each painter's last paint, replayed when the theme changes: the fills are fit to the surfaces
 * and colors of the theme they were painted in, which `light-dark()` rules would have followed. */
type PaintArgs = Parameters<typeof paintAdaptiveFind>;
const lastPaint = new Map<string, PaintArgs>();
const themeWatched = new WeakSet<Document>();

function hasDocPaint(doc: Document): boolean {
  for (const args of lastPaint.values()) if (args[0] === doc) return true;
  return false;
}

/** Repaints every painter of `doc` once, on the next frame after the host's theme or the color
 * scheme changes. One listener pair per document; a paint with no painter left does nothing. */
function watchTheme(doc: Document): void {
  const view = doc.defaultView;
  if (!view || themeWatched.has(doc)) return;
  themeWatched.add(doc);
  let frame = 0;
  let pendingWhileHidden = false;
  const repaint = () => {
    frame = 0;
    if (isPageHidden(doc)) {
      if (hasDocPaint(doc)) pendingWhileHidden = true;
      return;
    }
    pendingWhileHidden = false;
    for (const args of lastPaint.values()) if (args[0] === doc) paintAdaptiveFind(...args);
  };
  const schedule = () => {
    if (!hasDocPaint(doc)) return;
    if (isPageHidden(doc)) {
      pendingWhileHidden = true;
      if (frame) {
        view.cancelAnimationFrame(frame);
        frame = 0;
      }
      return;
    }
    if (!frame) frame = view.requestAnimationFrame(repaint);
  };
  view.addEventListener("cmux-theme", schedule);
  getMediaQuery("(prefers-color-scheme: dark)", view)?.addEventListener?.("change", schedule);
  // A page's own look on its root (the Markdown page's paper theme, Reading Settings) changes with no
  // host event. Only the theme attributes: the root's style carries the selection fill, set on every
  // selection change (adaptiveSelection.ts).
  observeRootAttributes(doc, THEME_ATTRIBUTES, schedule);
  if (typeof doc.addEventListener === "function") {
    onPageVisibilityChange((hidden) => {
      if (hidden) {
        if (frame) {
          view.cancelAnimationFrame(frame);
          frame = 0;
          if (hasDocPaint(doc)) pendingWhileHidden = true;
        }
        return;
      }
      if (pendingWhileHidden) {
        pendingWhileHidden = false;
        if (!frame && hasDocPaint(doc)) frame = view.requestAnimationFrame(repaint);
      }
    }, doc);
  }
}

/** Root attributes that change a page's colors: its scheme class, the agent pane's theme and the
 * Markdown page's paper theme (settings.ts applyMarkdownLook). */
const THEME_ATTRIBUTES = ["class", "data-theme", "data-cmux-md-theme", "data-cmux-see-through"];

/** Removes every highlight `name`'s painter set. */
export function clearAdaptiveFind(name: string): void {
  const highlights = registry();
  for (const group of painted.get(name) ?? []) highlights?.delete(group);
  painted.delete(name);
  lastPaint.delete(name);
}

/** Drops `name`'s stylesheet from every root it was adopted into (a painter's dispose). */
export function releaseAdaptiveFind(name: string): void {
  clearAdaptiveFind(name);
  const entry = sheets.get(name);
  if (!entry) return;
  for (const ref of entry.refs) {
    const root = ref.deref();
    if (root && entry.sheet && root.adoptedStyleSheets.includes(entry.sheet)) {
      root.adoptedStyleSheets = root.adoptedStyleSheets.filter((s) => s !== entry.sheet);
    }
  }
  sheets.delete(name);
}

/** Above a page's own two highlights (priority 0 and 1). */
const PRIORITY = 2;

const DEFAULT_FLOORS: { match: HighlightFloor; current: HighlightFloor } = {
  match: HIGHLIGHT_FLOORS.findMatch,
  current: HIGHLIGHT_FLOORS.findCurrent,
};

/** Packs an RGB (0..1 channels) to the exact 24-bit key that `highlightCss` formats. */
function packRgb8(color: RGB): number {
  return (Math.round(color.r * 255) << 16) | (Math.round(color.g * 255) << 8) | Math.round(color.b * 255);
}

type HighlightGroup = { rule: string; ranges: Range[]; priority: number };

/**
 * Paints `ranges` as Find's matches and `current` (the one the reader is on, its ranges) each fit to the
 * surface under it. `roots` are the shadow roots matches draw in (highlight rules do not cross a
 * shadow boundary); the document always gets the rules.
 */
export function paintAdaptiveFind(
  doc: Document,
  name: string,
  colors: FindColors,
  ranges: readonly Range[],
  current: readonly Range[],
  roots: readonly ShadowRoot[] = [],
  /** The floors to fit to; the shared ones unless a gallery compares others. */
  floors: { match: HighlightFloor; current: HighlightFloor } = DEFAULT_FLOORS,
): void {
  const highlights = registry();
  const Highlight = highlightCtor();
  if (!highlights || !Highlight) return;
  lastPaint.set(name, [doc, name, colors, ranges, current, roots, floors]);
  watchTheme(doc);
  const matchBase = resolveCssColor(doc, colors.match);
  const currentBase = resolveCssColor(doc, colors.current);
  const currentInk = resolveCssColor(doc, colors.currentInk);
  const currentInkRgb: RGB | null = currentInk
    ? { r: currentInk.r / 255, g: currentInk.g / 255, b: currentInk.b / 255 }
    : null;
  const currentInkPacked = currentInkRgb ? packRgb8(currentInkRgb) : -1;

  // Every surface under a match: one in an opaque page, the window's range in a see-through one.
  // Share one getComputedStyle per element across both surface and ink reads.
  const { readSurfaces, readInk } = surfaceAndInkReader(doc);
  // Matches on the same parent element share identical surfaces and text ink, so resolve once per owner.
  const matchGroupByEl = new Map<Element, HighlightGroup>();
  const currentGroupByEl = current.length > 1 ? new Map<Element, HighlightGroup>() : null;
  let nullMatchGroup: HighlightGroup | undefined;
  let nullCurrentGroup: HighlightGroup | undefined;
  const inks = new Map<Element, RGB>();
  // Single-surface fits keyed by packed 49-bit safe integer; multi-surface (see-through) by string.
  const singleFits = new Map<number, HighlightGroup>();
  const multiFits = new Map<string, HighlightGroup>();
  const surfaceKeys = new Map<RGB[], string>();
  const groups = new Map<string, HighlightGroup>();

  const resolveGroup = (active: boolean, rule: string): HighlightGroup => {
    const key = `${active ? "1" : "0"}:${rule}`;
    let group = groups.get(key);
    if (!group) {
      group = { rule, ranges: [], priority: PRIORITY + (active ? 1 : 0) };
      groups.set(key, group);
    }
    return group;
  };

  const add = (range: Range, base: RGBA | null, active: boolean) => {
    if (!base) return;
    const startContainer = range.startContainer;
    const el = startContainer.nodeType === 1 ? (startContainer as Element) : startContainer.parentElement;
    if (el !== null) {
      const cache = active ? currentGroupByEl : matchGroupByEl;
      const hit = cache?.get(el);
      if (hit !== undefined) {
        hit.ranges.push(range);
        return;
      }
    } else {
      const hit = active ? nullCurrentGroup : nullMatchGroup;
      if (hit !== undefined) {
        hit.ranges.push(range);
        return;
      }
    }

    const surfaces = readSurfaces(startContainer);
    let ink: RGB;
    let inkPacked: number;
    if (active && currentInkRgb !== null) {
      ink = currentInkRgb;
      inkPacked = currentInkPacked;
    } else if (el !== null) {
      let knownInk = inks.get(el);
      if (knownInk === undefined) {
        knownInk = readInk(el, surfaces[0]!);
        inks.set(el, knownInk);
      }
      ink = knownInk;
      inkPacked = packRgb8(ink);
    } else {
      ink = readInk(startContainer, surfaces[0]!);
      inkPacked = packRgb8(ink);
    }

    let group: HighlightGroup;
    if (surfaces.length === 1) {
      const numKey = (active ? 1 : 0) + 2 * (packRgb8(surfaces[0]!) + 16777216 * inkPacked);
      const known = singleFits.get(numKey);
      if (known !== undefined) {
        group = known;
      } else {
        const fit = fitHighlightOn(base, surfaces, ink, active ? floors.current : floors.match, { freeInk: active });
        const fill = highlightCss(fit.fill);
        // The other matches keep their text's own color; only the current one draws its own.
        const rule = active
          ? `background-color: ${fill}; color: ${highlightCss(fit.ink)};`
          : `background-color: ${fill};`;
        group = resolveGroup(active, rule);
        singleFits.set(numKey, group);
      }
    } else {
      let surfaceKey = surfaceKeys.get(surfaces);
      if (surfaceKey === undefined) {
        let joined = "";
        for (let i = 0; i < surfaces.length; i += 1) {
          if (i > 0) joined += " ";
          joined += highlightCss(surfaces[i]!);
        }
        surfaceKey = joined;
        surfaceKeys.set(surfaces, surfaceKey);
      }
      const fitKey = `${active ? "1" : "0"} ${surfaceKey} ${inkPacked}`;
      const known = multiFits.get(fitKey);
      if (known !== undefined) {
        group = known;
      } else {
        const fit = fitHighlightOn(base, surfaces, ink, active ? floors.current : floors.match, { freeInk: active });
        const fill = highlightCss(fit.fill);
        const rule = active
          ? `background-color: ${fill}; color: ${highlightCss(fit.ink)};`
          : `background-color: ${fill};`;
        group = resolveGroup(active, rule);
        multiFits.set(fitKey, group);
      }
    }

    group.ranges.push(range);
    if (el !== null) {
      const cache = active ? currentGroupByEl : matchGroupByEl;
      cache?.set(el, group);
    } else if (active) {
      nullCurrentGroup = group;
    } else {
      nullMatchGroup = group;
    }
  };

  if (current.length === 0) {
    for (let i = 0; i < ranges.length; i += 1) add(ranges[i]!, matchBase, false);
  } else if (current.length === 1) {
    const onlyCurrent = current[0]!;
    for (let i = 0; i < ranges.length; i += 1) {
      const range = ranges[i]!;
      if (range !== onlyCurrent) add(range, matchBase, false);
    }
    add(onlyCurrent, currentBase, true);
  } else {
    const currentSet = new Set(current);
    for (let i = 0; i < ranges.length; i += 1) {
      const range = ranges[i]!;
      if (!currentSet.has(range)) add(range, matchBase, false);
    }
    for (let i = 0; i < current.length; i += 1) add(current[i]!, currentBase, true);
  }

  const names: string[] = [];
  let css = "";
  for (const group of groups.values()) {
    const groupName = `${name}-fit-${names.length}`;
    names.push(groupName);
    css += `::highlight(${groupName}) { ${group.rule} }\n`;
    const highlight = new Highlight(...group.ranges);
    highlight.priority = group.priority;
    highlights.set(groupName, highlight);
  }
  const previous = painted.get(name);
  if (previous) {
    for (let i = names.length; i < previous.length; i += 1) {
      highlights.delete(previous[i]!);
    }
  }
  painted.set(name, names);

  const entry = sheetFor(name);
  adopt(name, doc as unknown as StyledRoot);
  for (let i = 0; i < roots.length; i += 1) adopt(name, roots[i]! as unknown as StyledRoot);
  if (entry.sheet && entry.css !== css) {
    entry.sheet.replaceSync(css);
    entry.css = css;
  }
}
