// The page's own blur under a floating glass in a see-through Chromium page (glass.css, "CHROMIUM
// OVER THE WINDOW GLASS"; Leo 2026-10-30: "I don't like the non-glassness"). Chromium draws a
// backdrop-filter's blurred copy over the page's own pixels, not in their place, so over a clear
// page the text under the glass stays sharp and reads through its tint. Here the elements under the
// glass blur themselves instead: each element it covers (its siblings, or a list the caller
// names) gets a CSS `filter` (an SVG filter this module writes) that blurs that element's own
// pixels inside the surface's rounded rect and leaves the rest of it untouched. The text under the glass is then blurred in place, as
// WebKit's backdrop draws it, and the glass needs no underlay to hide it (glass.css drops the
// underlay of a surface that carries data-glass-over). glass.css applies the filter only in a
// see-through Chromium page outside the lens and Reduce Transparency (or, for hover cards, on any
// Chromium page outside the lens and Reduce Transparency); an opaque page's backdrop already covers
// what is under other surfaces.
//
// Cost: nothing in WebKit (no listeners, no elements), and dormant (zero <svg>, zero observers on
// the surface or candidates, zero getBoundingClientRect/getComputedStyle, zero rAF/MessageChannel)
// whenever glass.css does not apply the blur on this document (e.g., data-cmux-see-through is off
// for non-hover-card surfaces, or data-glass-lens / data-reduce-transparency / data-glass="off"). A
// single shared MutationObserver per document watches <html>'s glass attributes and activates or
// tears down subscribed surfaces immediately when they toggle. In Chromium, while active: one
// hidden <svg> with a filter per covered element, a ResizeObserver on the surface, its parent and
// the candidates, a MutationObserver (direct children only, never the subtree) on the candidates'
// parents and on the surface's own inline style, and a requestAnimationFrame loop that follows the
// surface while its rect, opacity or visibility changes (its enter and exit, a resize, a move, a
// banner or Find bar coming in) and stops after STABLE_FRAMES unchanged frames. Each frame reads
// every rect first and writes only what changed. A change of the surface's own inline style alone
// (the rail's preview card moving to the next row by its transform) schedules a reusable
// MessageChannel post from the next animation frame so `measure()` runs right after paint with
// clean layout (zero forced synchronous layouts). Closing the surface removes all of it. A window
// without those observers (a test DOM) gets nothing.
import { matchesMedia } from "../mediaQuery";
import { type RefObject, useLayoutEffect } from "react";
import { getMediaQuery } from "../mediaQuery";
import { observeRootAttributes } from "../rootAttributeObserver";
import { isPageHidden, onPageVisibilityChange } from "../visibleInterval";
import { createSharedResizeObserver } from "../sharedResizeObserver";
import { GLASS_ATTRIBUTE, GLASS_OFF, LENS_ATTRIBUTE } from "./glassState";
import { REFRACTIONS, type Refraction, refractionNamed, rimMap } from "./rimRefraction";

const SVG_NS = "http://www.w3.org/2000/svg";
/** Unchanged frames before the follow loop stops. */
const STABLE_FRAMES = 3;
/** On <html> while the page is clear over the window's glass. */
const SEE_THROUGH_ATTRIBUTE = "data-cmux-see-through";
/** On <html> under the host's Reduce Transparency setting. */
const REDUCE_TRANSPARENCY_ATTRIBUTE = "data-reduce-transparency";
/** The owner word whose glass.css rule applies on opaque Chromium pages too (glass.css line 661). */
const HOVER_CARD_OWNER = "hover-card";
const ROOT_WATCH_ATTRIBUTES = [SEE_THROUGH_ATTRIBUTE, LENS_ATTRIBUTE, REDUCE_TRANSPARENCY_ATTRIBUTE, GLASS_ATTRIBUTE];
/** On an element under a surface: glass.css gives it `filter: var(--glass-under-filter)`. */
export const UNDER_ATTRIBUTE = "data-glass-under";
/** The custom property holding the element's own filter, `url(#…)`. */
export const UNDER_FILTER_PROPERTY = "--glass-under-filter";
/** One owner's filters alone on a covered element (`--glass-under-filter-hover-card`), for a rule
 * that blurs under one surface while another's holes stay kept (glass.css's hover card rule). */
export const ownerFilterProperty = (owner: string) => `${UNDER_FILTER_PROPERTY}-${owner}`;
/** On the surface while it blurs what is under it: glass.css drops its underlay. */
export const OVER_ATTRIBUTE = "data-glass-over";
/** On the surface while it lies over an element it may not blur (keepUnderlayOver: the composer):
 * its underlay hides what is under it there, so the App's glass under the page must not clear it. */
export const KEEPS_UNDERLAY_ATTRIBUTE = "data-glass-keeps-underlay";
/** The blur when the surface's own backdrop names none, CSS px (the plain glass blur). */
const FALLBACK_BLUR = 24;

/** The surface's rounded rect in a covered element's own box, and how the blur draws there. */
export type BlurHole = {
  x: number;
  y: number;
  width: number;
  height: number;
  radius: number;
  /** The Gaussian's standard deviation, CSS px: CSS `blur(r)` is a deviation of r. */
  blur: number;
  /** How the surface's rim bends what is under it (rimRefraction.ts, `--glass-refract`). */
  refraction: Refraction;
};

/** The blur radius in a `backdrop-filter` value ("blur(24px) saturate(1.8)" is 24), else `fallback`. */
export function backdropBlurRadius(value: string | null | undefined, fallback = FALLBACK_BLUR): number {
  const match = /blur\(\s*([\d.]+)px\s*\)/.exec(value ?? "");
  const radius = match ? Number.parseFloat(match[1]!) : Number.NaN;
  return Number.isFinite(radius) && radius > 0 ? radius : fallback;
}

/** Whether the rects overlap with any area. */
export function overlaps(a: DOMRectReadOnly, b: DOMRectReadOnly): boolean {
  return a.left < b.right && b.left < a.right && a.top < b.bottom && b.top < a.bottom;
}

/** Whether the element paints: one hidden by `visibility`, `display` or `content-visibility` shows
 * nothing for an underlay to hide. */
function paints(element: Element, view: Window): boolean {
  if (typeof element.checkVisibility === "function") return element.checkVisibility({ visibilityProperty: true });
  return view.getComputedStyle(element).visibility !== "hidden";
}

/** The surface's hole in `target`'s own box (the filter's user space is the element's border box). */
export function holeIn(
  surface: DOMRectReadOnly,
  target: DOMRectReadOnly,
  style: { radius: number; blur: number; refraction?: Refraction },
): BlurHole {
  return {
    x: surface.left - target.left,
    y: surface.top - target.top,
    width: surface.width,
    height: surface.height,
    radius: Math.min(style.radius, surface.width / 2, surface.height / 2),
    blur: style.blur,
    refraction: style.refraction ?? REFRACTIONS.none,
  };
}

/** The hole's shape: a rounded rect of its own size, as an SVG data URL for feImage. */
export function holeMask(width: number, height: number, radius: number): string {
  const w = Math.max(1, Math.round(width));
  const h = Math.max(1, Math.round(height));
  const r = Math.max(0, Math.round(radius));
  return `data:image/svg+xml,${encodeURIComponent(
    `<svg xmlns="${SVG_NS}" width="${w}" height="${h}"><rect width="${w}" height="${h}" rx="${r}" ry="${r}"/></svg>`,
  )}`;
}

function primitive(doc: Document, name: string, attributes: Record<string, string>): SVGElement {
  const element = doc.createElementNS(SVG_NS, name) as SVGElement;
  for (const key in attributes) {
    if (Object.hasOwn(attributes, key)) element.setAttribute(key, attributes[key]!);
  }
  return element;
}

/** Builds a covered element's filter: the element as it is outside the hole, and inside it its own
 * pixels blurred, cut to the rounded hole. Across the rim's band (rimRefraction.ts) the blur
 * cross-fades into a copy pulled in from further inside and only lightly blurred: the map's blue is
 * the rim's weight, so the band is `rim * w + blurred * (1 - w)`; with no rim the map is empty, its
 * weight 0, and the hole is the plain blur. The blur is all or nothing: a surface fading in or out
 * never draws its pixels part sharp, part blurred (Leo, 2026-10-26: "If we're doing blur, we're
 * doing blur. If we're not doing blur, we're not doing blur. We shouldn't have in-between states
 * ever. That cause flicker"). */
export function createHoleFilter(doc: Document, id: string): SVGFilterElement {
  const filter = primitive(doc, "filter", {
    id,
    filterUnits: "userSpaceOnUse",
    primitiveUnits: "userSpaceOnUse",
    "color-interpolation-filters": "sRGB",
  }) as SVGFilterElement;
  filter.append(
    primitive(doc, "feGaussianBlur", { in: "SourceGraphic", result: "blurred" }),
    primitive(doc, "feImage", { preserveAspectRatio: "none", result: "hole" }),
    primitive(doc, "feImage", { preserveAspectRatio: "none", result: "map" }),
    primitive(doc, "feDisplacementMap", {
      in: "SourceGraphic",
      in2: "map",
      scale: "0",
      xChannelSelector: "R",
      yChannelSelector: "G",
      result: "bent",
    }),
    primitive(doc, "feGaussianBlur", { in: "bent", stdDeviation: "0", result: "bentSoft" }),
    // The rim's weight as alpha: the map's blue.
    primitive(doc, "feColorMatrix", {
      in: "map",
      type: "matrix",
      values: "0 0 0 0 0  0 0 0 0 0  0 0 0 0 0  0 0 1 0 0",
      result: "weight",
    }),
    primitive(doc, "feComposite", { in: "bentSoft", in2: "weight", operator: "in", result: "rim" }),
    primitive(doc, "feComposite", { in: "blurred", in2: "weight", operator: "out", result: "middle" }),
    primitive(doc, "feComposite", {
      in: "rim",
      in2: "middle",
      operator: "arithmetic",
      k2: "1",
      k3: "1",
      result: "glass",
    }),
    primitive(doc, "feComposite", { in: "glass", in2: "hole", operator: "in", result: "inside" }),
    primitive(doc, "feComposite", { in: "SourceGraphic", in2: "hole", operator: "out", result: "outside" }),
  );
  const merge = primitive(doc, "feMerge", {});
  merge.append(primitive(doc, "feMergeNode", { in: "outside" }), primitive(doc, "feMergeNode", { in: "inside" }));
  filter.append(merge);
  return filter;
}

type FilterWriteState = {
  boxW: string;
  boxH: string;
  x: string;
  y: string;
  w: string;
  h: string;
  blur: string;
  maskKey: string;
  mapKey: string;
  mapHref: string;
  scale: string;
  bentBlur: string;
};

/** Last-written attribute values per filter so position-only moves touch only changed coordinates
 * and never re-set unchanged feImage `href` data URLs (which forces Chromium to re-decode them). */
const filterWriteState = new WeakMap<SVGFilterElement, FilterWriteState>();

function setAttrIf(element: Element | undefined, key: string, value: string): void {
  if (element) element.setAttribute(key, value);
}

/** Writes `hole` into a filter made by createHoleFilter, for an element whose box is `box`. The
 * filter region is the element's whole box, so everything outside the hole passes through. */
export function writeHoleFilter(
  filter: SVGFilterElement,
  box: { width: number; height: number },
  hole: BlurHole,
): void {
  const children = filter.children;
  const blur = children[0];
  const image = children[1];
  const map = children[2];
  const bend = children[3];
  const bentBlur = children[4];

  const prev = filterWriteState.get(filter);
  const boxW = String(Math.max(1, box.width));
  const boxH = String(Math.max(1, box.height));
  if (!prev) {
    filter.setAttribute("x", "0");
    filter.setAttribute("y", "0");
    filter.setAttribute("width", boxW);
    filter.setAttribute("height", boxH);
  } else {
    if (prev.boxW !== boxW) filter.setAttribute("width", boxW);
    if (prev.boxH !== boxH) filter.setAttribute("height", boxH);
  }

  const x = String(hole.x);
  const y = String(hole.y);
  const w = String(hole.width);
  const h = String(hole.height);
  if (!prev || prev.x !== x) {
    setAttrIf(blur, "x", x);
    setAttrIf(image, "x", x);
    setAttrIf(map, "x", x);
    setAttrIf(bend, "x", x);
    setAttrIf(bentBlur, "x", x);
  }
  if (!prev || prev.y !== y) {
    setAttrIf(blur, "y", y);
    setAttrIf(image, "y", y);
    setAttrIf(map, "y", y);
    setAttrIf(bend, "y", y);
    setAttrIf(bentBlur, "y", y);
  }
  if (!prev || prev.w !== w) {
    setAttrIf(blur, "width", w);
    setAttrIf(image, "width", w);
    setAttrIf(map, "width", w);
    setAttrIf(bend, "width", w);
    setAttrIf(bentBlur, "width", w);
  }
  if (!prev || prev.h !== h) {
    setAttrIf(blur, "height", h);
    setAttrIf(image, "height", h);
    setAttrIf(map, "height", h);
    setAttrIf(bend, "height", h);
    setAttrIf(bentBlur, "height", h);
  }

  const blurStd = String(hole.blur);
  if (!prev || prev.blur !== blurStd) setAttrIf(blur, "stdDeviation", blurStd);

  const maskKey = `${Math.max(1, Math.round(hole.width))}x${Math.max(1, Math.round(hole.height))}r${Math.max(0, Math.round(hole.radius))}`;
  if (!prev || prev.maskKey !== maskKey) {
    setAttrIf(image, "href", holeMask(hole.width, hole.height, hole.radius));
  }

  const { refraction } = hole;
  const mapKey = `${hole.width}x${hole.height}r${hole.radius}b${refraction.band}s${refraction.shift}`;
  let mapHref = prev ? prev.mapHref : "";
  if (!prev || prev.mapKey !== mapKey) {
    // An empty href would load the page itself as the map: no map is no href (an empty image).
    const nextHref = rimMap(filter.ownerDocument, hole.width, hole.height, hole.radius, refraction);
    if (!prev || nextHref !== mapHref) {
      if (nextHref) setAttrIf(map, "href", nextHref);
      else map?.removeAttribute("href");
    }
    mapHref = nextHref;
  }

  // feDisplacementMap moves a pixel by scale (C - 0.5): the most, at the edge, is scale / 2.
  const scale = String(mapHref ? refraction.shift * 2 : 0);
  if (!prev || prev.scale !== scale) setAttrIf(bend, "scale", scale);

  const bentStd = String(mapHref ? refraction.blur : 0);
  if (!prev || prev.bentBlur !== bentStd) setAttrIf(bentBlur, "stdDeviation", bentStd);

  if (prev) {
    prev.boxW = boxW;
    prev.boxH = boxH;
    prev.x = x;
    prev.y = y;
    prev.w = w;
    prev.h = h;
    prev.blur = blurStd;
    prev.maskKey = maskKey;
    prev.mapKey = mapKey;
    prev.mapHref = mapHref;
    prev.scale = scale;
    prev.bentBlur = bentStd;
  } else {
    filterWriteState.set(filter, {
      boxW,
      boxH,
      x,
      y,
      w,
      h,
      blur: blurStd,
      maskKey,
      mapKey,
      mapHref,
      scale,
      bentBlur: bentStd,
    });
  }
}

/** Whether this engine draws a backdrop over the page's pixels (Chromium) rather than in their
 * place (WebKit, which keeps -webkit-backdrop-filter): glass.css's own test for the underlay. */
export function drawsBackdropOver(view: Window): boolean {
  const css = (view as unknown as { CSS?: { supports?: unknown } }).CSS;
  if (typeof css?.supports !== "function") return false;
  return !(view as unknown as typeof globalThis).CSS.supports("-webkit-backdrop-filter", "none");
}

/** Whether glass.css applies an in-place blur for `owner` on `doc` right now. Matches glass.css:
 * - Never under Reduce Transparency (system or host), Liquid Glass off (`data-glass="off"`),
 *   or while the WebGL lens draws (`data-glass-lens`).
 * - Hover cards (`owner === "hover-card"`) blur in every Chromium page (glass.css line 661).
 * - Every other surface blurs only in a see-through page (`data-cmux-see-through` on `<html>`). */
const REDUCED_TRANSPARENCY_QUERY = "(prefers-reduced-transparency: reduce)";

export function seeThroughBlurApplies(doc: Document, view: Window, owner = "", reduceTransparency?: boolean): boolean {
  const root = doc.documentElement;
  if (!root) return false;
  if (owner !== HOVER_CARD_OWNER && !root.hasAttribute(SEE_THROUGH_ATTRIBUTE)) return false;
  if (
    root.hasAttribute(LENS_ATTRIBUTE) ||
    root.hasAttribute(REDUCE_TRANSPARENCY_ATTRIBUTE) ||
    root.getAttribute(GLASS_ATTRIBUTE) === GLASS_OFF
  ) {
    return false;
  }
  const reduced = reduceTransparency ?? matchesMedia(REDUCED_TRANSPARENCY_QUERY, view);
  return !reduced;
}

/** Whether the window has what the follow loop needs (a test DOM may lack them): without them the
 * surface keeps its underlay and nothing is attached. */
function canFollow(view: Window): boolean {
  const scope = view as unknown as Record<string, unknown>;
  return ["ResizeObserver", "MutationObserver", "requestAnimationFrame", "cancelAnimationFrame"].every(
    (name) => typeof scope[name] === "function",
  );
}

type RootWatcher = {
  listeners: Set<() => void>;
  stopRoot: () => void;
  media: MediaQueryList | undefined;
  onMediaChange: () => void;
};

/** One shared watcher per Document on <html>'s glass attributes and system Reduce Transparency so
 * dormant surfaces pay zero per-surface observer cost and activate instantaneously when toggled. */
const rootWatchers = new WeakMap<Document, RootWatcher>();

type BrowserView = Window & typeof globalThis;

function watchDocumentGlass(
  doc: Document,
  view: BrowserView,
  onChange: () => void,
): { reducedTransparency: () => boolean; stop: () => void } {
  let watcher = rootWatchers.get(doc);
  if (!watcher) {
    const listeners = new Set<() => void>();
    const notify = () => {
      for (const listener of listeners) listener();
    };
    const stopRoot = observeRootAttributes(doc, ROOT_WATCH_ATTRIBUTES, notify);
    const media = getMediaQuery("(prefers-reduced-transparency: reduce)", view);
    media?.addEventListener?.("change", notify);
    watcher = { listeners, stopRoot, media, onMediaChange: notify };
    rootWatchers.set(doc, watcher);
  }
  watcher.listeners.add(onChange);
  const current = watcher;
  return {
    reducedTransparency: () => current.media?.matches ?? false,
    stop: () => {
      current.listeners.delete(onChange);
      if (current.listeners.size === 0) {
        current.stopRoot();
        current.media?.removeEventListener?.("change", current.onMediaChange);
        if (rootWatchers.get(doc) === current) rootWatchers.delete(doc);
      }
    },
  };
}

let nextId = 0;

/** Every surface's filter on each covered element, by surface: two glasses over one element (the
 * rail's preview card and the Summary popover, both over the transcript) each keep their own hole.
 * The element draws their filters one after the other and carries every owner, so one surface's
 * release takes out its own hole alone. */
const holesOn = new WeakMap<HTMLElement, Map<number, { owner: string; filter: string }>>();

/** Writes `target`'s filter list and owners from its holes, or clears both when it has none. */
function writeHoles(target: HTMLElement): void {
  const existingOwners = target.getAttribute(UNDER_ATTRIBUTE);
  if (existingOwners) {
    let start = 0;
    const len = existingOwners.length;
    while (start < len) {
      const space = existingOwners.indexOf(" ", start);
      const end = space === -1 ? len : space;
      if (end > start) target.style.removeProperty(ownerFilterProperty(existingOwners.slice(start, end)));
      start = end + 1;
    }
  }
  const holeMap = holesOn.get(target);
  if (!holeMap || holeMap.size === 0) {
    holesOn.delete(target);
    target.removeAttribute(UNDER_ATTRIBUTE);
    target.style.removeProperty(UNDER_FILTER_PROPERTY);
    return;
  }
  let allFilters = "";
  let ownersAttr = "";
  const owned = new Map<string, string>();
  for (const { owner, filter } of holeMap.values()) {
    const url = `url(#${filter})`;
    allFilters = allFilters ? `${allFilters} ${url}` : url;
    if (owner) {
      const prev = owned.get(owner);
      if (prev === undefined) {
        owned.set(owner, url);
        ownersAttr = ownersAttr ? `${ownersAttr} ${owner}` : owner;
      } else {
        owned.set(owner, `${prev} ${url}`);
      }
    }
  }
  target.setAttribute(UNDER_ATTRIBUTE, ownersAttr);
  target.style.setProperty(UNDER_FILTER_PROPERTY, allFilters);
  for (const [owner, filters] of owned) target.style.setProperty(ownerFilterProperty(owner), filters);
}

/** The elements a surface may cover: by default its siblings. */
export type CoveredCandidates = (surface: HTMLElement) => Iterable<Element>;

const siblings: CoveredCandidates = (surface) => surface.parentElement?.children ?? [];

export type SeeThroughOptions = {
  /** A word of data-glass-under on what this surface covers (a list, matched with `~=`, when
   * several glasses cover one element), so a stylesheet can switch off one surface's filters. A
   * surface CSS hides with `visibility` must: its holes stay (summary.css does it for the Summary
   * card under Find, review and inspect). */
  owner?: string;
  /** Elements that must not take a filter (one would re-anchor their fixed menus: the composer).
   * While the surface overlaps one, it keeps its underlay, which hides what is under it there. */
  keepUnderlayOver?: CoveredCandidates;
};

type SurfaceLook = {
  radius: number;
  blur: number;
  refraction: Refraction;
  opacity: number;
};

function activateSeeThroughBlur(
  surface: HTMLElement,
  doc: Document,
  view: BrowserView,
  parent: HTMLElement,
  candidates: CoveredCandidates,
  owner: string,
  keepUnderlayOver: CoveredCandidates | undefined,
): () => void {
  const self = ++nextId;
  const svg = doc.createElementNS(SVG_NS, "svg");
  svg.setAttribute("aria-hidden", "true");
  svg.setAttribute("width", "0");
  svg.setAttribute("height", "0");
  svg.style.cssText = "position:absolute;width:0;height:0;overflow:hidden;pointer-events:none";
  doc.body.append(svg);
  const covered = new Map<HTMLElement, { filter: SVGFilterElement; key: string }>();
  let frame = 0;
  let moveFrame = 0;
  let stable = 0;
  let last = "";
  /// Whether the frame asked for follows until STABLE_FRAMES unchanged frames (`kick`), or measures
  /// once (`moved`).
  let following = false;
  let cachedLook: SurfaceLook | null = null;
  let lookDirty = true;
  let lastInlineOpacity = "";
  let lastInlineRadius = "";
  let lastInlineBackdrop = "";
  let lastInlineRefract = "";

  const syncInlineLookSnapshot = (): boolean => {
    const inline = surface.style;
    const opacity = inline.opacity;
    const radius = inline.borderTopLeftRadius;
    const backdrop = inline.backdropFilter;
    const refract = inline.getPropertyValue("--glass-refract");
    const changed =
      opacity !== lastInlineOpacity ||
      radius !== lastInlineRadius ||
      backdrop !== lastInlineBackdrop ||
      refract !== lastInlineRefract;
    lastInlineOpacity = opacity;
    lastInlineRadius = radius;
    lastInlineBackdrop = backdrop;
    lastInlineRefract = refract;
    return changed;
  };

  // Re-measure when anything the hole depends on changes: the surface (its size, its transitions),
  // each candidate's size, and the children of each candidate's parent (a banner or a Find bar
  // coming in moves the blocks, or hides the surface through a :has() rule, without resizing them).
  const kickSoon = () => kick();
  // A resize notification comes after layout and before paint, with style and layout clean: the
  // measure reads them there for free, in the frame that drew the new size. A size that animates
  // notifies again each frame it changes, so nothing has to follow it. Started from a frame instead,
  // the follow loop read in the next frames' animation callbacks, before their style and layout,
  // after a streaming reply had dirtied both: under the rail's card a resize from every streamed line
  // forced the transcript's style and layout (58 recalcs, 37 ms in a 1000-turn run).
  let pendingKick = false;
  let pendingMove = false;
  const resized = (): (() => void) | undefined => {
    if (following) return;
    lookDirty = true;
    if (isPageHidden(doc)) {
      pendingKick = true;
      return;
    }
    const plan = planMeasure(true);
    return () => {
      if (!surface.isConnected || !attached) return;
      if (isPageHidden(doc)) {
        pendingKick = true;
        return;
      }
      last = applyMeasure(plan);
    };
  };
  const resize = createSharedResizeObserver(resized),
    mutations = new view.MutationObserver(kickSoon);
  const watched = new Set<Element>();
  const watch = (element: Element, children: boolean) => {
    if (watched.has(element)) return;
    watched.add(element);
    resize.observe(element);
    if (children) mutations.observe(element, { childList: true });
  };

  const release = (target: HTMLElement) => {
    const entry = covered.get(target);
    if (!entry) return;
    entry.filter.remove();
    holesOn.get(target)?.delete(self);
    writeHoles(target);
    covered.delete(target);
  };

  type MeasurePlan = {
    over: boolean;
    unblurrable: boolean;
    under: { target: HTMLElement; box: DOMRect; hole: BlurHole; key: string }[];
    summary: string;
  };

  // Phase 1: every rect and style read without mutating DOM attributes or SVG filters.
  const planMeasure = (readLook: boolean): MeasurePlan => {
    const rect = surface.getBoundingClientRect();
    let look = cachedLook;
    if (readLook || !look) {
      const style = view.getComputedStyle(surface);
      let opacity = Number.parseFloat(style.opacity);
      if (!Number.isFinite(opacity)) opacity = 1;
      look = {
        radius: Number.parseFloat(style.borderTopLeftRadius) || 0,
        blur: backdropBlurRadius(style.backdropFilter),
        refraction: refractionNamed(style.getPropertyValue("--glass-refract")),
        opacity,
      };
      cachedLook = look;
      syncInlineLookSnapshot();
      lookDirty = false;
    }
    // A faded-out or empty surface covers nothing; any other covers in full. One CSS hides with visibility (the Summary card
    // under Find) keeps its holes, so they are right the moment it shows again with no event to see
    // it; the same CSS switches its blocks' filters off meanwhile (owner, summary.css).
    const shown = look.opacity > 0 && rect.width > 0 && rect.height > 0;
    const under: { target: HTMLElement; box: DOMRect; hole: BlurHole; key: string }[] = [];
    // A page with nothing this surface can blur (a hover card outside the chat) keeps its underlay.
    let blurrable = false;
    for (const child of candidates(surface)) {
      if (child === surface || child.contains(surface) || !(child instanceof view.HTMLElement)) continue;
      blurrable = true;
      watch(child, false);
      if (child.parentElement) watch(child.parentElement, true);
      if (!shown) continue;
      const box = child.getBoundingClientRect();
      if (!overlaps(rect, box)) continue;
      const hole = holeIn(rect, box, look);
      const key = `${box.width},${box.height},${hole.x},${hole.y},${hole.width},${hole.height},${hole.radius},${hole.blur},${hole.refraction.band},${hole.refraction.shift},${hole.refraction.blur}`;
      under.push({ target: child, box, hole, key });
    }
    let unblurrable = false;
    if (shown && keepUnderlayOver) {
      for (const element of keepUnderlayOver(surface)) {
        watch(element, false);
        // Only a composer that paints: a parked chat's dock (PaneBody.tsx PARKED_DOCK_STYLE) stays
        // mounted under New Tab, hidden at the pane's foot, and a long suggestions list over it
        // dropped the App's glass for the opaque underlay (Lucas, 2026-12-01).
        if (!unblurrable && overlaps(rect, element.getBoundingClientRect()) && paints(element, view)) {
          unblurrable = true;
        }
      }
    }
    const over = blurrable && !unblurrable;
    const summary =
      under.length === 0
        ? `${shown}|${blurrable}|${unblurrable}|`
        : under.length === 1
          ? `${shown}|${blurrable}|${unblurrable}|${under[0]!.key}`
          : `${shown}|${blurrable}|${unblurrable}|${under.map((entry) => entry.key).join("|")}`;
    return { over, unblurrable, under, summary };
  };

  // Phase 2: apply only the changed attributes, filters, and hole properties.
  const applyMeasure = ({ over, unblurrable, under, summary }: MeasurePlan): string => {
    if (surface.hasAttribute(OVER_ATTRIBUTE) !== over) surface.toggleAttribute(OVER_ATTRIBUTE, over);
    if (surface.hasAttribute(KEEPS_UNDERLAY_ATTRIBUTE) !== unblurrable) {
      surface.toggleAttribute(KEEPS_UNDERLAY_ATTRIBUTE, unblurrable);
    }
    if (covered.size > 0) {
      if (under.length === 0) {
        for (const target of covered.keys()) release(target);
      } else if (!(covered.size === 1 && under.length === 1 && covered.has(under[0]!.target))) {
        const keep = new Set<HTMLElement>();
        for (let i = 0; i < under.length; i++) keep.add(under[i]!.target);
        for (const target of covered.keys()) if (!keep.has(target)) release(target);
      }
    }
    for (let i = 0; i < under.length; i++) {
      const { target, box, hole, key } = under[i]!;
      let entry = covered.get(target);
      if (!entry) {
        const filter = createHoleFilter(doc, `cmux-see-through-blur-${++nextId}`);
        svg.append(filter);
        writeHoleFilter(filter, box, hole);
        entry = { filter, key };
        covered.set(target, entry);
        let holes = holesOn.get(target);
        if (!holes) holesOn.set(target, (holes = new Map()));
        holes.set(self, { owner, filter: filter.id });
        writeHoles(target);
      } else if (entry.key !== key) {
        writeHoleFilter(entry.filter, box, hole);
        entry.key = key;
      }
    }
    return summary;
  };

  // Two-phase pass: every rect and style read first, then only the changed writes.
  const measure = (readLook: boolean): string => applyMeasure(planMeasure(readLook));

  const tick = () => {
    frame = 0;
    if (isPageHidden(doc)) {
      pendingKick = true;
      following = false;
      return;
    }
    const key = measure(true);
    stable = key === last ? stable + 1 : 0;
    last = key;
    if (following && stable < STABLE_FRAMES) frame = view.requestAnimationFrame(tick);
    else following = false;
  };
  const kick = () => {
    if (moveFrame) {
      view.cancelAnimationFrame(moveFrame);
      moveFrame = 0;
    }
    lookDirty = true;
    if (isPageHidden(doc)) {
      pendingKick = true;
      following = false;
      return;
    }
    pendingKick = false;
    pendingMove = false;
    following = true;
    stable = 0;
    if (!frame) frame = view.requestAnimationFrame(tick);
  };
  /// The surface's inline style changed (a transform written in place, the rail's card reaching the
  /// next row): one measure right after the next frame paints finds it where it draws. A move
  /// animates through CSS, whose transitionrun follows it (`kick`), and a size change is the
  /// ResizeObserver's. The loop restarted on every row a sweep crossed, about every 40 ms, so it
  /// never stopped: every frame of the sweep re-read the surface's rect and style and each covered
  /// element's rect (Leo, 2026-11-04: "hover previews kinda lag across me hovering over the sidebar
  /// stuff").
  ///
  /// That one measure must wait for BeginMainFrame before posting its MessageChannel task: when the
  /// transform is written in an input/React commit task (PreviewCard's hover sweep), posting
  /// directly from the MutationObserver microtask ran `afterRender()` BEFORE the frame's style and
  /// layout, forcing a full synchronous layout on every row move. Posting from the animation frame
  /// callback runs the task immediately after that frame's paint commit, when style and layout are
  /// clean and reads cost nothing; a single MessageChannel is reused across moves. Without
  /// MessageChannel, falls back to the next animation frame.
  let posted = false;
  let attached = true;
  let channel: MessageChannel | null = null;
  const afterRender = () => {
    posted = false;
    if (!attached || frame || moveFrame) return;
    if (isPageHidden(doc)) {
      pendingMove = true;
      return;
    }
    last = measure(lookDirty);
  };
  const ensureChannel = (): MessageChannel | null => {
    if (channel) return channel;
    const Channel = (view as Window & { MessageChannel?: typeof MessageChannel }).MessageChannel;
    if (typeof Channel !== "function") return null;
    const next = new Channel();
    next.port1.onmessage = afterRender;
    channel = next;
    return next;
  };
  const moved = () => {
    if (syncInlineLookSnapshot()) lookDirty = true;
    if (isPageHidden(doc)) {
      pendingMove = true;
      return;
    }
    if (frame || moveFrame || posted) return;
    const ch = ensureChannel();
    if (!ch) {
      frame = view.requestAnimationFrame(tick);
      return;
    }
    moveFrame = view.requestAnimationFrame(() => {
      moveFrame = 0;
      if (!attached || frame || posted) return;
      posted = true;
      ch.port2.postMessage(null);
    });
  };
  const restyled = new view.MutationObserver(moved);

  watch(surface, false);
  watch(parent, true);
  // A surface placed by its own inline style (the rail's preview card follows the pointer from row
  // to row by its transform) moves with no resize or child change: its style measures again.
  restyled.observe(surface, { attributes: true, attributeFilter: ["style"] });
  // A popup is placed by its parent's inline style instead (Base UI's positioner, rewritten on scroll).
  restyled.observe(parent, { attributes: true, attributeFilter: ["style"] });
  if (isPageHidden(doc)) {
    pendingKick = true;
  } else {
    last = measure(true);
    kick();
  }
  const stopVisibility = onPageVisibilityChange((hidden) => {
    if (!attached) return;
    if (hidden) {
      if (frame) {
        view.cancelAnimationFrame(frame);
        frame = 0;
        pendingKick = true;
      }
      if (moveFrame) {
        view.cancelAnimationFrame(moveFrame);
        moveFrame = 0;
        pendingMove = true;
      }
      following = false;
      return;
    }
    if (pendingKick) {
      pendingKick = false;
      pendingMove = false;
      kick();
    } else if (pendingMove) {
      pendingMove = false;
      moved();
    }
  }, doc);
  surface.addEventListener("transitionrun", kick);
  // The loop may stop mid-fade (opacity is not in its key once shown): the fade's end measures again.
  surface.addEventListener("transitionend", kick);
  surface.addEventListener("animationstart", kick);
  view.addEventListener("resize", kick, { passive: true });
  return () => {
    attached = false;
    stopVisibility();
    if (frame) view.cancelAnimationFrame(frame);
    frame = 0;
    if (moveFrame) view.cancelAnimationFrame(moveFrame);
    moveFrame = 0;
    if (channel) {
      channel.port1.onmessage = null;
      channel.port1.close();
      channel.port2.close?.();
      channel = null;
    }
    resize.disconnect();
    mutations.disconnect();
    restyled.disconnect();
    surface.removeEventListener("transitionrun", kick);
    surface.removeEventListener("transitionend", kick);
    surface.removeEventListener("animationstart", kick);
    view.removeEventListener("resize", kick);
    for (const target of covered.keys()) release(target);
    surface.removeAttribute(OVER_ATTRIBUTE);
    surface.removeAttribute(KEEPS_UNDERLAY_ATTRIBUTE);
    svg.remove();
  };
}

/** Blurs, in place, what `surface` covers among `candidates` (its siblings by default) while it is
 * attached and glass.css applies the blur on its document. Returns the detach. Does nothing (and
 * returns a no-op) where the engine's backdrop already does it, and stays dormant with zero layout
 * or observer work while inactive, activating immediately if `data-cmux-see-through` or related
 * root attributes toggle. */
export function attachSeeThroughBlur(
  surface: HTMLElement,
  candidates: CoveredCandidates = siblings,
  { owner = "", keepUnderlayOver }: SeeThroughOptions = {},
): () => void {
  const doc = surface.ownerDocument;
  const view = doc.defaultView;
  if (!view || !surface.parentElement || !drawsBackdropOver(view) || !canFollow(view)) return () => {};
  let stopActive: (() => void) | null = null;
  let disposed = false;
  const sync = () => {
    if (disposed) return;
    const active = seeThroughBlurApplies(doc, view, owner, watcher.reducedTransparency());
    if (active) {
      const parent = surface.parentElement;
      if (!stopActive && surface.isConnected && parent) {
        stopActive = activateSeeThroughBlur(surface, doc, view, parent, candidates, owner, keepUnderlayOver);
      }
    } else if (stopActive) {
      stopActive();
      stopActive = null;
    }
  };
  const watcher = watchDocumentGlass(doc, view, sync);
  sync();
  return () => {
    disposed = true;
    watcher.stop();
    if (stopActive) {
      stopActive();
      stopActive = null;
    }
  };
}

/** attachSeeThroughBlur for a React surface: attached while `active` and mounted. `candidates` must be
 * stable (module-level constants). */
export function useSeeThroughBlur(
  surface: RefObject<HTMLElement | null>,
  active: boolean,
  candidates?: CoveredCandidates,
  options?: SeeThroughOptions,
): void {
  useLayoutEffect(() => {
    const node = surface.current;
    if (!active || !node) return;
    return attachSeeThroughBlur(node, candidates, options);
  }, [surface, active, candidates, options]);
}
