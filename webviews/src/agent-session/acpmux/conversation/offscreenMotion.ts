// A CSS animation or transition that starts outside the view is drawn at its end
// (cmuxterm-hq docs/design/transcript-animation-rules.md, rule 1: "inside the view only").
//
// Leo, 2026-11-22: "your chat folds or whatever, i scroll down, some nonsense ABOVE folds...? and plays an
// animation!? so there's some nonsense animation where i dont expect it to be, which is horrendous."
//
// The transcript's CSS motions (a row's entrance, the streamed words' fade, the Thinking line's roll, the
// Worked for clock's roll) start from a class or a mount, whatever the view: the overscan holds up to
// four viewports of rows the reader cannot see, and each one's motion played there, half done when he
// scrolled to it. A mutation observer on the thread sees each mount and class change in the microtask
// after its commit and judges them in the next frame's animation callbacks, before that frame draws them:
// a row there that is out of the view has its new finite animations finished, so it is drawn once, at its end. `animationstart` and
// `transitionrun` catch what no mutation starts (a transition from an inherited value). Ambient loops
// (infinite iterations: a spinner) are left alone. WAAPI motions are not seen here; each WAAPI site
// gates itself (turnEndFold.ts).
//
// Cost: historical rows mounted during 120Hz flings carry no finite mount animation; checking them against
// the document's cached finite-animation index (bucketed by subject class/attribute so 99%+ of elements
// never invoke `Element.matches` or `querySelector`) costs zero forced style recalcs and schedules no `judge`
// rAF at all. During active scroll / dirty-style frames, `animationstart` / `transitionrun` events are
// coalesced and judged post-paint via one flat `document.getAnimations()` scan on clean layout/style
// (zero forced synchronous `UpdateLayoutTree`), while idle events still finish synchronously.

/// A box this far past the view's edge still counts as in it (rounding, a 1 px border).
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

const EDGE_PX = 1;
const ROW_CLASS = "acpmux-row";
const INERT_ANIMATION_VALUE = /^\s*(none|initial|unset|revert|revert-layer)\b/i;
const SIMPLE_IDENT = /^[a-zA-Z_-][a-zA-Z0-9_-]*$/;
const ANIMATION_SHORTHAND_KEYWORDS = new Set([
  "none",
  "initial",
  "unset",
  "revert",
  "revert-layer",
  "inherit",
  "linear",
  "ease",
  "ease-in",
  "ease-out",
  "ease-in-out",
  "step-start",
  "step-end",
  "infinite",
  "normal",
  "reverse",
  "alternate",
  "alternate-reverse",
  "forwards",
  "backwards",
  "both",
  "running",
  "paused",
  "auto",
]);
/// Broad container classes present on almost every transcript row; when a finite-animation selector's
/// subject carries a more specific class alongside one of these, bucket by the specific class so plain
/// rows never run `Element.matches`.
const COMMON_ROW_CLASSES = new Set([
  ROW_CLASS,
  "acpmux-user",
  "acpmux-assistant",
  "acpmux-turnSummary",
  "cv-user",
  "cv-turn",
]);

type Box = { top: number; bottom: number; width: number; height: number };

/// Whether `box` is wholly past one of `view`'s edges. A box of no size is exempt (a line that has
/// mounted with no box yet), and so is a view of no height: a scroller that has not been laid out
/// has no view to judge against, and reading it as a sliver at the top would end motion the reader is
/// about to see.
const misses = (box: Box, view: Box) =>
  !(box.width === 0 && box.height === 0) &&
  view.height !== 0 &&
  (box.bottom <= view.top + EDGE_PX || box.top >= view.bottom - EDGE_PX);

/// Whether `element`'s box misses `scroller`'s.
export function outOfView(element: Element, scroller: Element): boolean {
  return misses(element.getBoundingClientRect(), scroller.getBoundingClientRect());
}

/// Walks up from `element` to the nearest `.acpmux-row` inside `scroller` without CSS selector parsing.
function closestRow(element: Element, scroller: Element): Element | null {
  let cursor: Element | null = element;
  while (cursor) {
    if (cursor.classList.contains(ROW_CLASS)) return cursor;
    if (cursor === scroller) return null;
    cursor = cursor.parentElement;
  }
  return null;
}

/// The properties a motion may have for it to be finished here: paint only. A motion that sizes or
/// places a box (a height, a padding, a margin) out of the view still moves what is in it when the
/// view is pinned to the bottom, so ending it at once would step the rows in view; those belong to
/// the anchor pass and their owners.
const PAINT = new Set([
  "opacity",
  "transform",
  "translate",
  "scale",
  "rotate",
  "clip-path",
  "filter",
  "color",
  "background-color",
  "background-position",
  "border-color",
  "box-shadow",
  "outline-color",
  "text-decoration-color",
  "fill",
  "stroke",
  "visibility",
]);
const kebab = (name: string) => name.replace(/[A-Z]/g, (letter) => `-${letter.toLowerCase()}`);
const TIMING_KEYS = new Set(["offset", "computedOffset", "easing", "composite"]);
/// `paintsOnly` by a CSS animation's name: its keyframes are the stylesheet's `@keyframes` rule of that name, the same
/// for every animation that plays it. `getKeyframes` builds a fresh array of objects each call, and the judge read it
/// for each motion of each changed row every frame: a streamed reply taller than the view is never wholly in it, so
/// each token paid it for every word's fade (0.39 ms a token at 2,775 rows, bench/transcript-replay.bench.ts PROFILE=1,
/// `getKeyframes <- paintsOnly <- finishable <- judge`).
export const MAX_PAINTS_BY_NAME = 256;
const paintsByName = new Map<string, boolean>();

export function paintsByNameCacheSizeForTest(): number {
  return paintsByName.size;
}

export function resetPaintsByNameCacheForTest(): void {
  paintsByName.clear();
}

export function paintsOnlyForTest(animation: Animation): boolean {
  return paintsOnly(animation);
}

function paintsOnly(animation: Animation): boolean {
  const transition = (animation as Animation & { transitionProperty?: string }).transitionProperty;
  if (typeof transition === "string") return PAINT.has(transition);
  const name = (animation as Animation & { animationName?: string }).animationName;
  if (typeof name === "string") {
    const known = paintsByName.get(name);
    if (known !== undefined) {
      paintsByName.delete(name);
      paintsByName.set(name, known);
      return known;
    }
  }
  const effect = animation.effect as KeyframeEffect | null;
  const frames = effect?.getKeyframes?.() ?? [];
  let paints = true;
  outer: for (const frame of frames)
    for (const key of Object.keys(frame))
      if (!TIMING_KEYS.has(key) && !PAINT.has(kebab(key))) {
        paints = false;
        break outer;
      }
  // A CSS animation whose keyframes are not resolved yet (no frames) is not cached: its rule may still be loading.
  if (typeof name === "string" && frames.length > 0) {
    if (paintsByName.has(name)) {
      paintsByName.delete(name);
    } else if (paintsByName.size >= MAX_PAINTS_BY_NAME) {
      const oldest = paintsByName.keys().next().value;
      if (oldest !== undefined) paintsByName.delete(oldest);
    }
    paintsByName.set(name, paints);
  }
  return paints;
}

/// Whether `animation` has a finite end, is still to play and paints only: one this module ends.
function finishable(animation: Animation): boolean {
  if (animation.playState === "finished" || animation.playState === "idle") return false;
  const end = animation.effect?.getComputedTiming?.().endTime;
  if (end === undefined || !Number.isFinite(Number(end))) return false;
  return paintsOnly(animation);
}

/// Finishes each of `animations` already verified by `finishable`.
function finishChecked(animations: readonly Animation[]): void {
  for (const animation of animations) {
    try {
      animation.finish();
    } catch {
      // An animation that cannot finish keeps running.
    }
  }
}

/// Finishes each of `animations` that `finishable` names.
function finishAll(animations: readonly Animation[]): void {
  for (const animation of animations) {
    if (!finishable(animation)) continue;
    try {
      animation.finish();
    } catch {
      // An animation that cannot finish keeps running.
    }
  }
}

/// Splits a CSS selector or shorthand layer list on top-level commas, ignoring commas inside `(...)`, `[...]`, or quotes.
function splitTopLevelCommas(text: string): string[] {
  const parts: string[] = [];
  let start = 0;
  let parens = 0;
  let brackets = 0;
  let quote = "";
  for (let i = 0; i < text.length; i += 1) {
    const ch = text[i]!;
    if (quote) {
      if (ch === "\\" && i + 1 < text.length) i += 1;
      else if (ch === quote) quote = "";
      continue;
    }
    if (ch === '"' || ch === "\x27") quote = ch;
    else if (ch === "(") parens += 1;
    else if (ch === ")" && parens > 0) parens -= 1;
    else if (ch === "[") brackets += 1;
    else if (ch === "]" && brackets > 0) brackets -= 1;
    else if (ch === "," && parens === 0 && brackets === 0) {
      const part = text.slice(start, i).trim();
      if (part) parts.push(part);
      start = i + 1;
    }
  }
  const tail = text.slice(start).trim();
  if (tail) parts.push(tail);
  return parts;
}

/// Strips pseudo-elements (`::before`, `::after`, `:before`, `::part(...)`, etc.) so `Element.matches`
/// matches the host element on which a pseudo-element animation runs.
function stripPseudoElements(selector: string): string {
  return selector
    .replace(/::[a-zA-Z-]+(\([^)]*\))?/g, "")
    .replace(/:(before|after|first-line|first-letter)\b/gi, "")
    .trim();
}

function isInertAnimationNameList(value: string): boolean {
  const parts = value.split(",");
  return parts.length > 0 && parts.every((part) => INERT_ANIMATION_VALUE.test(part));
}

function extractShorthandAnimationNames(layer: string): string[] {
  const names: string[] = [];
  let i = 0;
  const len = layer.length;
  while (i < len) {
    while (i < len && layer.charCodeAt(i) <= 32) i += 1;
    if (i >= len) break;
    if (layer[i] === "(") {
      let depth = 1;
      i += 1;
      while (i < len && depth > 0) {
        if (layer[i] === "(") depth += 1;
        else if (layer[i] === ")") depth -= 1;
        i += 1;
      }
      continue;
    }
    const start = i;
    while (i < len && layer.charCodeAt(i) > 32 && layer[i] !== "(") i += 1;
    if (i < len && layer[i] === "(") {
      let depth = 1;
      i += 1;
      while (i < len && depth > 0) {
        if (layer[i] === "(") depth += 1;
        else if (layer[i] === ")") depth -= 1;
        i += 1;
      }
      continue;
    }
    const token = layer.slice(start, i);
    if (SIMPLE_IDENT.test(token) && !ANIMATION_SHORTHAND_KEYWORDS.has(token.toLowerCase())) {
      names.push(token);
    }
  }
  return names;
}

type AnimationRuleInfo = {
  kind: "none" | "finite" | "infinite";
  names: string[];
};

/// Classifies a `CSSStyleDeclaration`'s animation properties as inert, finite, or infinite-only.
function classifyAnimationRule(style: CSSStyleDeclaration): AnimationRuleInfo {
  const name = style.animationName;
  if (name) {
    // When `animation-name` is explicitly expanded (including by `animation: none`, which Chromium
    // serializes in `style.animation` as `"auto ease 0s 1 normal none running none"`), trust it
    // directly rather than falling back to the shorthand serialization.
    if (isInertAnimationNameList(name)) return { kind: "none", names: [] };
    const names = name
      .split(",")
      .map((part) => part.trim())
      .filter((part) => Boolean(part) && !INERT_ANIMATION_VALUE.test(part));
    if (names.length === 0) return { kind: "none", names: [] };
    const iter = style.animationIterationCount;
    if (iter) {
      const counts = iter.split(",");
      if (counts.length > 0 && counts.every((count) => count.trim().toLowerCase() === "infinite")) {
        return { kind: "infinite", names };
      }
    }
    return { kind: "finite", names };
  }
  const shorthand = style.animation;
  if (!shorthand || INERT_ANIMATION_VALUE.test(shorthand)) return { kind: "none", names: [] };
  const layers = splitTopLevelCommas(shorthand);
  if (layers.length === 0) return { kind: "none", names: [] };
  const names: string[] = [];
  for (const layer of layers) names.push(...extractShorthandAnimationNames(layer));
  if (layers.every((layer) => /\binfinite\b/i.test(layer))) {
    return { kind: "infinite", names };
  }
  return { kind: "finite", names };
}

/// Finds the rightmost compound selector (the subject) after the last top-level combinator.
function rightmostCompound(selector: string): string {
  let parens = 0;
  let brackets = 0;
  let quote = "";
  let lastCombinatorEnd = 0;
  for (let i = 0; i < selector.length; i += 1) {
    const ch = selector[i]!;
    if (quote) {
      if (ch === "\\" && i + 1 < selector.length) i += 1;
      else if (ch === quote) quote = "";
      continue;
    }
    if (ch === "\\" && i + 1 < selector.length) {
      i += 1;
      continue;
    }
    if (ch === '"' || ch === "\x27") quote = ch;
    else if (ch === "(") parens += 1;
    else if (ch === ")" && parens > 0) parens -= 1;
    else if (ch === "[") brackets += 1;
    else if (ch === "]" && brackets > 0) brackets -= 1;
    else if (parens === 0 && brackets === 0) {
      const code = ch.charCodeAt(0);
      if (code <= 32 || ch === ">" || ch === "+" || ch === "~") {
        lastCombinatorEnd = i + 1;
      }
    }
  }
  return selector.slice(lastCombinatorEnd).trim();
}

function hasTopLevelCommaOrCombinator(selector: string): boolean {
  let parens = 0;
  let brackets = 0;
  let quote = "";
  for (let i = 0; i < selector.length; i += 1) {
    const ch = selector[i]!;
    if (quote) {
      if (ch === "\\" && i + 1 < selector.length) i += 1;
      else if (ch === quote) quote = "";
      continue;
    }
    if (ch === "\\" && i + 1 < selector.length) {
      i += 1;
      continue;
    }
    if (ch === '"' || ch === "\x27") quote = ch;
    else if (ch === "(") parens += 1;
    else if (ch === ")" && parens > 0) parens -= 1;
    else if (ch === "[") brackets += 1;
    else if (ch === "]" && brackets > 0) brackets -= 1;
    else if (parens === 0 && brackets === 0) {
      const code = ch.charCodeAt(0);
      if (ch === "," || code <= 32 || ch === ">" || ch === "+" || ch === "~") return true;
    }
  }
  return false;
}

function parseCompoundTokens(compound: string, classes: string[], attrs: string[], tags: string[]): void {
  let i = 0;
  const len = compound.length;
  // Optional leading type selector (tag name) or `*`.
  if (i < len && compound[i] === "*") {
    i += 1;
  } else if (i < len && /[a-zA-Z]/.test(compound[i]!)) {
    const start = i;
    while (i < len && /[a-zA-Z0-9_-]/.test(compound[i]!)) i += 1;
    if (i === len || (compound[i] !== "|" && compound[i] !== "\\")) {
      tags.push(compound.slice(start, i).toUpperCase());
    }
  }
  while (i < len) {
    const ch = compound[i]!;
    if (ch === ".") {
      i += 1;
      const start = i;
      let escaped = false;
      while (i < len) {
        const c = compound[i]!;
        if (c === "\\" && i + 1 < len) {
          escaped = true;
          i += 2;
          continue;
        }
        if (c === "." || c === "#" || c === "[" || c === ":" || c.charCodeAt(0) <= 32) break;
        i += 1;
      }
      const token = compound.slice(start, i);
      if (!escaped && SIMPLE_IDENT.test(token)) classes.push(token);
      continue;
    }
    if (ch === "[") {
      i += 1;
      const innerStart = i;
      let quote = "";
      while (i < len) {
        const c = compound[i]!;
        if (quote) {
          if (c === "\\" && i + 1 < len) i += 2;
          else {
            if (c === quote) quote = "";
            i += 1;
          }
          continue;
        }
        if (c === '"' || c === "\x27") quote = c;
        else if (c === "]") break;
        i += 1;
      }
      const inner = compound.slice(innerStart, i).trim();
      if (i < len && compound[i] === "]") i += 1;
      const m = /^([a-zA-Z_-][a-zA-Z0-9_-]*)(?:\s*(?:$|=|~=|\|=|\^=|\$=|\*=))/.exec(inner);
      if (m) attrs.push(m[1]!.toLowerCase());
      continue;
    }
    if (ch === "#") {
      i += 1;
      while (i < len) {
        const c = compound[i]!;
        if (c === "\\" && i + 1 < len) {
          i += 2;
          continue;
        }
        if (c === "." || c === "#" || c === "[" || c === ":" || c.charCodeAt(0) <= 32) break;
        i += 1;
      }
      continue;
    }
    if (ch === ":") {
      i += 1;
      if (i < len && compound[i] === ":") i += 1;
      const nameStart = i;
      while (i < len && /[a-zA-Z0-9_-]/.test(compound[i]!)) i += 1;
      const pseudo = compound.slice(nameStart, i).toLowerCase();
      if (i < len && compound[i] === "(") {
        const open = i;
        let depth = 1;
        let quote = "";
        i += 1;
        while (i < len && depth > 0) {
          const c = compound[i]!;
          if (quote) {
            if (c === "\\" && i + 1 < len) i += 2;
            else {
              if (c === quote) quote = "";
              i += 1;
            }
            continue;
          }
          if (c === '"' || c === "\x27") quote = c;
          else if (c === "(") depth += 1;
          else if (c === ")") depth -= 1;
          i += 1;
        }
        if (depth === 0 && (pseudo === "is" || pseudo === "where")) {
          const inner = compound.slice(open + 1, i - 1).trim();
          if (inner && !hasTopLevelCommaOrCombinator(inner)) {
            parseCompoundTokens(inner, classes, attrs, tags);
          }
        }
      }
      continue;
    }
    i += 1;
  }
}

type SubjectFilter = {
  className?: string;
  attrName?: string;
  tagName?: string;
};

/// Extracts a sound necessary condition (zero false negatives) from `selector`'s rightmost compound
/// selector so element matching only tests the 1-2 selectors relevant to an element's own classes/attrs.
function extractSubjectFilter(selector: string): SubjectFilter {
  const compound = rightmostCompound(selector);
  if (!compound) return {};
  const classes: string[] = [];
  const attrs: string[] = [];
  const tags: string[] = [];
  parseCompoundTokens(compound, classes, attrs, tags);
  if (classes.length > 0) {
    let best = classes[0]!;
    let bestCommon = COMMON_ROW_CLASSES.has(best);
    for (let i = 1; i < classes.length; i += 1) {
      const candidate = classes[i]!;
      const candidateCommon = COMMON_ROW_CLASSES.has(candidate);
      if ((bestCommon && !candidateCommon) || (bestCommon === candidateCommon && candidate.length > best.length)) {
        best = candidate;
        bestCommon = candidateCommon;
      }
    }
    return { className: best };
  }
  if (attrs.length > 0) {
    let best = attrs[0]!;
    for (let i = 1; i < attrs.length; i += 1) {
      const candidate = attrs[i]!;
      if (best === "style" || best === "class" || candidate.length > best.length) best = candidate;
    }
    return { attrName: best };
  }
  if (tags.length > 0) return { tagName: tags[0]! };
  return {};
}

type SheetIndex = {
  key: string;
  epoch: number;
  sheetCount: number;
  adoptedCount: number;
  lastSheet: CSSStyleSheet | undefined;
  trusted: boolean;
  byClass: Map<string, string>;
  byAttr: Map<string, string>;
  attrNames: string[];
  fallbackSelector: string;
  fallbackTags: Set<string> | null;
  infiniteOnlyNames: Set<string>;
};

type SheetScan = {
  ruleCount: number;
  trusted: boolean;
  selectors: string[];
  finiteNames: string[];
  infiniteNames: string[];
};

type HeadWatcher = {
  refs: number;
  epoch: number;
  observer?: MutationObserver;
};

/// Uncached rule count past which the initial CSSOM animation scan defers past first paint so cold
/// chat loads never block 100+ ms walking the full bundled stylesheet (small test sheets scan inline).
const LARGE_SHEET_RULE_THRESHOLD = 200;
/// Below this stylesheet count (unit tests / tiny pages), verify every sheet's `cssRules.length` on each
/// check so direct `sheet.insertRule()` mutations are caught immediately. Above it, trust the `doc.head`
/// mutation epoch + sheet counts so 120Hz flings never iterate 190+ stylesheets per mutation batch.
const SMALL_SHEET_COUNT_THRESHOLD = 8;

const EMPTY_CLASS_MAP = new Map<string, string>();
const EMPTY_ATTR_NAMES: string[] = [];
const EMPTY_NAME_SET = new Set<string>();

const sheetIndexes = new WeakMap<Document, SheetIndex>();
const scannedSheets = new WeakMap<CSSStyleSheet, SheetScan>();
const pendingIndexBuilds = new WeakMap<Document, () => void>();
const headWatchers = new WeakMap<Document, HeadWatcher>();

function retainHeadWatcher(doc: Document): () => void {
  let watcher = headWatchers.get(doc);
  if (watcher) {
    watcher.refs += 1;
  } else {
    watcher = { refs: 1, epoch: 0 };
    const View = doc.defaultView;
    const head = doc.head;
    if (View?.MutationObserver && head) {
      const obs = new View.MutationObserver(() => {
        watcher!.epoch += 1;
      });
      obs.observe(head, { childList: true, subtree: true, characterData: true });
      watcher.observer = obs;
    }
    headWatchers.set(doc, watcher);
  }
  let released = false;
  return () => {
    if (released) return;
    released = true;
    const current = headWatchers.get(doc);
    if (!current) return;
    current.refs -= 1;
    if (current.refs <= 0) {
      current.observer?.disconnect();
      headWatchers.delete(doc);
    }
  };
}

function resolveNested(childText: string, parentParts?: readonly string[]): string[] {
  const childParts = splitTopLevelCommas(childText);
  if (!parentParts || parentParts.length === 0) return childParts;
  const combined: string[] = [];
  for (const parent of parentParts) {
    for (const child of childParts) {
      combined.push(child.includes("&") ? child.replace(/&/g, parent) : `${parent} ${child}`);
    }
  }
  return combined;
}

/// Scans one `CSSStyleSheet` and caches its finite-animation selectors keyed by `ruleCount`, so
/// dynamically appended `<style>` sheets never re-scan immutable bundled sheets.
function scanStyleSheet(sheet: CSSStyleSheet, ruleCount: number, probe: Element): SheetScan {
  const cached = scannedSheets.get(sheet);
  if (cached && cached.ruleCount === ruleCount) return cached;

  const selectors: string[] = [];
  const finiteNames: string[] = [];
  const infiniteNames: string[] = [];
  let trusted = true;

  const visit = (rules: CSSRuleList, parentParts?: readonly string[], inStartingStyle = false): void => {
    const len = rules.length;
    for (let i = 0; i < len; i += 1) {
      const rule = rules[i]!;
      const ruleType = rule.type;
      // Fast-skip non-style, non-grouping at-rules (@keyframes=7, @font-face=5, @import=3, @charset=2, @namespace=10).
      if (ruleType === 7 || ruleType === 5 || ruleType === 3 || ruleType === 2 || ruleType === 10) continue;
      if (ruleType === 1 || ("selectorText" in rule && typeof (rule as CSSStyleRule).selectorText === "string")) {
        const styleRule = rule as CSSStyleRule & { cssRules?: CSSRuleList };
        const nested = styleRule.cssRules;
        const hasNested = Boolean(nested && nested.length > 0);
        const info = inStartingStyle ? { kind: "finite" as const, names: [] } : classifyAnimationRule(styleRule.style);
        if (info.kind === "infinite") {
          for (const animName of info.names) infiniteNames.push(animName);
        } else if (info.kind === "finite") {
          for (const animName of info.names) finiteNames.push(animName);
        }
        const animates = info.kind === "finite";
        if (!animates && !hasNested) continue;
        const resolved = resolveNested(styleRule.selectorText, parentParts);
        if (animates) {
          for (const raw of resolved) {
            const clean = stripPseudoElements(raw);
            if (!clean) {
              trusted = false;
              return;
            }
            try {
              probe.matches(clean);
            } catch {
              trusted = false;
              return;
            }
            selectors.push(clean);
          }
        }
        if (hasNested) {
          visit(nested!, resolved, inStartingStyle);
          if (!trusted) return;
        }
      } else if ("cssRules" in rule && (rule as CSSGroupingRule).cssRules) {
        const starting = inStartingStyle || rule.constructor?.name === "CSSStartingStyleRule";
        visit((rule as CSSGroupingRule).cssRules, parentParts, starting);
        if (!trusted) return;
      }
    }
  };

  try {
    visit(sheet.cssRules);
  } catch {
    trusted = false;
  }

  const scan: SheetScan = {
    ruleCount,
    trusted,
    selectors: trusted ? selectors : [],
    finiteNames: trusted ? finiteNames : [],
    infiniteNames: trusted ? infiniteNames : [],
  };
  scannedSheets.set(sheet, scan);
  return scan;
}

function untrustedIndex(key = "", epoch = -1, sheetCount = 0, adoptedCount = 0, lastSheet?: CSSStyleSheet): SheetIndex {
  return {
    key,
    epoch,
    sheetCount,
    adoptedCount,
    lastSheet,
    trusted: false,
    byClass: EMPTY_CLASS_MAP,
    byAttr: EMPTY_CLASS_MAP,
    attrNames: EMPTY_ATTR_NAMES,
    fallbackSelector: "",
    fallbackTags: null,
    infiniteOnlyNames: EMPTY_NAME_SET,
  };
}

/// Builds (and caches per stylesheet set) an indexed lookup of every CSS selector that could
/// start a finite CSS animation or `@starting-style` transition upon DOM insertion.
/// When stylesheets are unreadable (cross-origin `SecurityError`), absent (jsdom mocks), or contain an
/// animation selector that cannot be validated via `Element.matches`, returns `trusted: false` so the
/// caller falls back conservatively to full `getAnimations()` checking.
/// With `deferLarge: true`, a cold large stylesheet (> LARGE_SHEET_RULE_THRESHOLD uncached rules)
/// defers its one-time CSSOM scan until after first paint and returns `trusted: false` for the initial
/// load frame (one `document.getAnimations()` call instead of 100+ ms blocking first paint).
function mountAnimationSelector(doc: Document, deferLarge = false): SheetIndex {
  if (typeof doc.getAnimations !== "function") {
    return untrustedIndex();
  }
  const adopted = (doc as Document & { adoptedStyleSheets?: readonly CSSStyleSheet[] }).adoptedStyleSheets;
  const docSheetCount = doc.styleSheets.length;
  const adoptedCount = adopted?.length ?? 0;
  const totalSheets = docSheetCount + adoptedCount;
  if (totalSheets === 0) {
    return untrustedIndex();
  }
  const epoch = headWatchers.get(doc)?.epoch ?? -1;
  const lastSheet = docSheetCount > 0 ? doc.styleSheets[docSheetCount - 1] : adopted?.[adoptedCount - 1];
  const cached = sheetIndexes.get(doc);
  if (
    cached &&
    totalSheets > SMALL_SHEET_COUNT_THRESHOLD &&
    epoch >= 0 &&
    cached.epoch === epoch &&
    cached.sheetCount === docSheetCount &&
    cached.adoptedCount === adoptedCount &&
    cached.lastSheet === lastSheet
  ) {
    return cached;
  }

  const entries: Array<{ sheet: CSSStyleSheet; ruleCount: number }> = [];
  let key = `${docSheetCount}:${adoptedCount}`;
  let uncachedRules = 0;
  try {
    for (let i = 0; i < docSheetCount; i += 1) {
      const sheet = doc.styleSheets[i]!;
      const ruleCount = sheet.cssRules.length;
      entries.push({ sheet, ruleCount });
      key += `,${ruleCount}`;
      const prev = scannedSheets.get(sheet);
      if (!prev || prev.ruleCount !== ruleCount) uncachedRules += ruleCount;
    }
    if (adopted) {
      for (let i = 0; i < adoptedCount; i += 1) {
        const sheet = adopted[i]!;
        const ruleCount = sheet.cssRules.length;
        entries.push({ sheet, ruleCount });
        key += `,a${ruleCount}`;
        const prev = scannedSheets.get(sheet);
        if (!prev || prev.ruleCount !== ruleCount) uncachedRules += ruleCount;
      }
    }
  } catch {
    return untrustedIndex();
  }
  if (cached && cached.key === key) {
    cached.epoch = epoch;
    cached.sheetCount = docSheetCount;
    cached.adoptedCount = adoptedCount;
    cached.lastSheet = lastSheet;
    return cached;
  }

  const probe = doc.documentElement;
  if (!probe || typeof probe.matches !== "function") {
    return untrustedIndex(key, epoch, docSheetCount, adoptedCount, lastSheet);
  }

  if (deferLarge && uncachedRules > LARGE_SHEET_RULE_THRESHOLD) {
    const View = doc.defaultView;
    if (View && !pendingIndexBuilds.has(doc)) {
      let raf = 0;
      let idle = 0;
      let timer: ReturnType<typeof setTimeout> | undefined;
      let stopVisibility: (() => void) | undefined;
      let cancelled = false;
      const win = View as Window & {
        requestIdleCallback?: (cb: () => void, options?: { timeout?: number }) => number;
        cancelIdleCallback?: (id: number) => void;
      };
      const clearScheduled = () => {
        if (raf) {
          View.cancelAnimationFrame?.(raf);
          raf = 0;
        }
        if (idle) {
          win.cancelIdleCallback?.(idle);
          idle = 0;
        }
        if (timer !== undefined) {
          clearTimeout(timer);
          timer = undefined;
        }
      };
      const cancel = () => {
        cancelled = true;
        clearScheduled();
        stopVisibility?.();
        stopVisibility = undefined;
        pendingIndexBuilds.delete(doc);
      };
      const run = () => {
        idle = 0;
        timer = undefined;
        if (cancelled || !doc.defaultView) {
          cancel();
          return;
        }
        if (isPageHidden(doc)) return;
        stopVisibility?.();
        stopVisibility = undefined;
        pendingIndexBuilds.delete(doc);
        mountAnimationSelector(doc, false);
      };
      const scheduleAfterPaint = () => {
        if (cancelled || isPageHidden(doc)) return;
        if (typeof win.requestIdleCallback === "function") {
          idle = win.requestIdleCallback(run, { timeout: 1500 });
        } else {
          timer = setTimeout(run, 0);
        }
      };
      const scheduleBuild = () => {
        if (cancelled || isPageHidden(doc) || raf || idle || timer !== undefined) return;
        if (typeof View.requestAnimationFrame === "function") {
          raf = View.requestAnimationFrame(() => {
            raf = 0;
            scheduleAfterPaint();
          });
        } else {
          scheduleAfterPaint();
        }
      };
      pendingIndexBuilds.set(doc, cancel);
      if (typeof doc.addEventListener === "function") {
        stopVisibility = onPageVisibilityChange((hidden) => {
          if (cancelled) return;
          if (hidden) clearScheduled();
          else scheduleBuild();
        }, doc);
      }
      if (!isPageHidden(doc)) {
        scheduleBuild();
      }
    }
    return untrustedIndex(key, epoch, docSheetCount, adoptedCount, lastSheet);
  }

  const collected = new Set<string>();
  const finiteNames = new Set<string>();
  const infiniteNames = new Set<string>();
  let trusted = true;

  for (const { sheet, ruleCount } of entries) {
    const scan = scanStyleSheet(sheet, ruleCount, probe);
    if (!scan.trusted) {
      trusted = false;
      break;
    }
    for (const sel of scan.selectors) collected.add(sel);
    for (const animName of scan.finiteNames) finiteNames.add(animName);
    for (const animName of scan.infiniteNames) infiniteNames.add(animName);
  }

  if (!trusted) {
    const index = untrustedIndex(key, epoch, docSheetCount, adoptedCount, lastSheet);
    sheetIndexes.set(doc, index);
    return index;
  }

  const byClassSets = new Map<string, Set<string>>();
  const byAttrSets = new Map<string, Set<string>>();
  const fallbackList: string[] = [];
  let fallbackTags: Set<string> | null = new Set<string>();

  for (const sel of collected) {
    const filter = extractSubjectFilter(sel);
    if (filter.className) {
      let bucket = byClassSets.get(filter.className);
      if (!bucket) {
        bucket = new Set<string>();
        byClassSets.set(filter.className, bucket);
      }
      bucket.add(sel);
    } else if (filter.attrName) {
      let bucket = byAttrSets.get(filter.attrName);
      if (!bucket) {
        bucket = new Set<string>();
        byAttrSets.set(filter.attrName, bucket);
      }
      bucket.add(sel);
    } else {
      fallbackList.push(sel);
      if (fallbackTags !== null) {
        if (filter.tagName) fallbackTags.add(filter.tagName);
        else fallbackTags = null;
      }
    }
  }

  const byClass = new Map<string, string>();
  for (const [cls, set] of byClassSets) {
    const combined = [...set].join(", ");
    try {
      probe.matches(combined);
    } catch {
      trusted = false;
      break;
    }
    byClass.set(cls, combined);
  }
  const byAttr = new Map<string, string>();
  if (trusted) {
    for (const [attr, set] of byAttrSets) {
      const combined = [...set].join(", ");
      try {
        probe.matches(combined);
      } catch {
        trusted = false;
        break;
      }
      byAttr.set(attr, combined);
    }
  }
  const fallbackSelector = trusted && fallbackList.length > 0 ? fallbackList.join(", ") : "";
  if (trusted && fallbackSelector) {
    try {
      probe.matches(fallbackSelector);
    } catch {
      trusted = false;
    }
  }
  if (!trusted) {
    const index = untrustedIndex(key, epoch, docSheetCount, adoptedCount, lastSheet);
    sheetIndexes.set(doc, index);
    return index;
  }

  const infiniteOnlyNames = new Set<string>();
  for (const animName of infiniteNames) {
    if (!finiteNames.has(animName)) infiniteOnlyNames.add(animName);
  }

  const index: SheetIndex = {
    key,
    epoch,
    sheetCount: docSheetCount,
    adoptedCount,
    lastSheet,
    trusted: true,
    byClass,
    byAttr,
    attrNames: [...byAttr.keys()],
    fallbackSelector,
    fallbackTags: fallbackSelector ? fallbackTags : null,
    infiniteOnlyNames,
  };
  sheetIndexes.set(doc, index);
  return index;
}

function elementMatchesIndex(el: Element, index: SheetIndex): boolean {
  const styleAttr = el.getAttribute("style");
  if (styleAttr !== null && (styleAttr.includes("animation") || /animation/i.test(styleAttr))) {
    return true;
  }
  if (index.byClass.size > 0) {
    const rawClass = (el as HTMLElement).className;
    const className = typeof rawClass === "string" ? rawClass : el.getAttribute("class");
    if (className) {
      let start = 0;
      const len = className.length;
      while (start < len) {
        while (start < len && className.charCodeAt(start) <= 32) start += 1;
        if (start >= len) break;
        let end = start + 1;
        while (end < len && className.charCodeAt(end) > 32) end += 1;
        const token = start === 0 && end === len ? className : className.slice(start, end);
        const sel = index.byClass.get(token);
        if (sel !== undefined && el.matches(sel)) return true;
        start = end + 1;
      }
    }
  }
  const attrNames = index.attrNames;
  for (let i = 0; i < attrNames.length; i += 1) {
    const attr = attrNames[i]!;
    if (el.hasAttribute(attr) && el.matches(index.byAttr.get(attr)!)) return true;
  }
  if (index.fallbackSelector) {
    if (index.fallbackTags === null || index.fallbackTags.has(el.tagName)) {
      if (el.matches(index.fallbackSelector)) return true;
    }
  }
  return false;
}

/// Checks `root` and its descendants iteratively with zero allocations and zero `Element.matches`
/// calls on elements whose classes/attributes/tags cannot match any finite-animation stylesheet rule.
function mightAnimateOnMount(root: Element, index: SheetIndex): boolean {
  if (elementMatchesIndex(root, index)) return true;
  let cursor = root.firstElementChild;
  while (cursor) {
    if (elementMatchesIndex(cursor, index)) return true;
    const child = cursor.firstElementChild;
    if (child) {
      cursor = child;
      continue;
    }
    while (cursor && cursor !== root && !cursor.nextElementSibling) {
      cursor = cursor.parentElement;
    }
    if (!cursor || cursor === root) break;
    cursor = cursor.nextElementSibling;
  }
  return false;
}

/// Ends, at once, each finite CSS animation or transition that starts inside `scroller` out of its view.
/// Returns the unsubscribe.
export function endOffscreenMotion(scroller: HTMLElement | null | undefined): () => void {
  if (!scroller || typeof scroller.addEventListener !== "function") return () => {};
  const doc = scroller.ownerDocument;
  const View = doc.defaultView;
  const releaseHeadWatcher = retainHeadWatcher(doc);
  const isCssMotion = (animation: Animation) =>
    Boolean(
      (View?.CSSAnimation && animation instanceof View.CSSAnimation) ||
      (View?.CSSTransition && animation instanceof View.CSSTransition),
    );
  /// The rows' own CSS animations only: a WAAPI motion (a fold's clip, a glide) is its owner's to gate.
  const cssOf = (element: Element) => element.getAnimations({ subtree: true }).filter(isCssMotion);
  /// For `animationstart` / `transitionrun` targets: the event fires directly on the animating element
  /// (or its originating element for `::before` / `::after`), so no subtree walk is needed.
  const cssOfSelf = (element: Element) => element.getAnimations().filter(isCssMotion);
  // The rows wholly in the view as the browser last laid them out (an intersection observer, told in
  // the frame's own layout, never a forced one): every element of such a row is in the view too, so a
  // mutation or a motion's start in it needs no box read. A row it has not reported yet, or that the
  // view cuts, is read as before. A row that grows past the view's edge is told so in the next frame.
  const whole = new WeakSet<Element>();
  const seen = View?.IntersectionObserver
    ? new View.IntersectionObserver(
        (entries) => {
          for (const entry of entries)
            if (entry.isIntersecting && entry.intersectionRatio >= 1) whole.add(entry.target);
            else whole.delete(entry.target);
        },
        { root: scroller, rootMargin: `${EDGE_PX}px`, threshold: [0, 1] },
      )
    : undefined;
  const watched = new WeakSet<Element>();
  const watch = (row: Element) => {
    if (!seen || watched.has(row)) return;
    watched.add(row);
    seen.observe(row);
  };
  const unwatchRow = (row: Element) => {
    if (!watched.has(row) || row.isConnected) return;
    watched.delete(row);
    whole.delete(row);
    seen!.unobserve(row);
  };
  const unwatch = (node: Element) => {
    if (node.classList.contains(ROW_CLASS)) {
      unwatchRow(node);
      return;
    }
    if (!node.firstElementChild) return;
    const rowsInside = node.getElementsByClassName(ROW_CLASS);
    for (let i = 0; i < rowsInside.length; i += 1) unwatchRow(rowsInside[i]!);
  };
  if (seen) {
    const existing = scroller.getElementsByClassName(ROW_CLASS);
    for (let i = 0; i < existing.length; i += 1) watch(existing[i]!);
  }
  // The rows and elements the commits since the last frame touched, judged once, just before that frame draws.
  const rows = new Set<Element>();
  const changed = new Set<Element>();
  let pending = 0;
  let pendingHiddenJudge = false;
  let pendingHiddenStarted = false;
  let disposed = false;
  // Tracks whether scroll or DOM mutations have dirtied style/layout since the last animation frame.
  // While dirty (e.g. during a 120Hz fling), `animationstart` / `transitionrun` handlers coalesce into
  // a single post-paint check so they never force synchronous `UpdateLayoutTree` mid-frame.
  let styleDirty = false;
  let dirtyClearRaf = 0;
  const startedTargets = new Map<Element, Element>();
  let startedRaf = 0;
  let startedTimer: ReturnType<typeof setTimeout> | undefined;
  let startedQueuedPostPaint = false;
  const ChannelCtor =
    (View as (Window & { MessageChannel?: typeof MessageChannel }) | null)?.MessageChannel ??
    (typeof MessageChannel === "function" ? MessageChannel : undefined);
  let startedChannel: MessageChannel | undefined;

  const frame = View?.requestAnimationFrame?.bind(View);

  const flushStarted = () => {
    startedQueuedPostPaint = false;
    startedTimer = undefined;
    if (disposed || startedTargets.size === 0) return;
    if (isPageHidden(doc)) {
      pendingHiddenStarted = true;
      return;
    }
    const targets = new Map<Element, Element>();
    for (const [target, row] of startedTargets) {
      if (target.isConnected && row.isConnected && !whole.has(row)) {
        targets.set(target, row);
      }
    }
    startedTargets.clear();
    if (targets.size === 0) return;
    let view: DOMRect | undefined;
    const outsideCache = new Map<Element, boolean>();
    const outside = (element: Element): boolean => {
      const cached = outsideCache.get(element);
      if (cached !== undefined) return cached;
      const result = misses(element.getBoundingClientRect(), (view ??= scroller.getBoundingClientRect()));
      outsideCache.set(element, result);
      return result;
    };
    // Layout is clean post-paint: filter to offscreen targets first so visible streaming frames
    // skip `document.getAnimations()` completely instead of scanning every active animation.
    const offscreenTargets = new Map<Element, Element>();
    for (const [target, row] of targets) {
      if (outside(row) || outside(target)) offscreenTargets.set(target, row);
    }
    if (offscreenTargets.size === 0) return;
    const toFinish: Animation[] = [];
    if (typeof doc.getAnimations === "function") {
      // Single flat document animation scan on clean post-paint style (zero forced UpdateLayoutTree).
      const all = doc.getAnimations();
      for (const animation of all) {
        if (!isCssMotion(animation) || !finishable(animation)) continue;
        const target = (animation.effect as KeyframeEffect | null)?.target;
        if (!(target instanceof Element)) continue;
        if (offscreenTargets.has(target)) toFinish.push(animation);
      }
    } else {
      for (const target of offscreenTargets.keys()) {
        const motions = cssOfSelf(target).filter(finishable);
        if (motions.length > 0) toFinish.push(...motions);
      }
    }
    if (toFinish.length > 0) finishChecked(toFinish);
  };

  const schedulePostPaintStarted = () => {
    if (disposed) return;
    if (isPageHidden(doc)) {
      pendingHiddenStarted = true;
      return;
    }
    if (startedRaf || startedQueuedPostPaint || startedTimer !== undefined) return;
    if (!frame) {
      flushStarted();
      return;
    }
    startedRaf = frame(() => {
      startedRaf = 0;
      if (disposed || startedTargets.size === 0) return;
      if (ChannelCtor) {
        if (!startedChannel) {
          startedChannel = new ChannelCtor();
          startedChannel.port1.onmessage = () => {
            flushStarted();
          };
        }
        startedQueuedPostPaint = true;
        startedChannel.port2.postMessage(null);
      } else {
        startedTimer = setTimeout(flushStarted, 0);
      }
    });
  };

  const markStyleDirty = () => {
    if (!frame || isPageHidden(doc)) return;
    styleDirty = true;
    if (!dirtyClearRaf) {
      dirtyClearRaf = frame(() => {
        dirtyClearRaf = 0;
        styleDirty = false;
      });
    }
  };
  const onScroll = () => {
    markStyleDirty();
  };
  scroller.addEventListener("scroll", onScroll, { passive: true });

  // Whether `target` (or one of its ancestors up to `row`) is in `changed`.
  const inChanged = (target: Element, row: Element): boolean => {
    if (changed.size === 0) return false;
    let cursor: Element | null = target;
    while (cursor && cursor !== row) {
      if (changed.has(cursor)) return true;
      cursor = cursor.parentElement;
    }
    return false;
  };
  // Boxes only where there is a motion to end: a box read is a forced layout of the page after React's writes,
  // and a fling up mounts a page of rows every frame with no motion in them (a 100k-row chat paid 9 s of a 46 s
  // fling in this read, 10.8 ms a frame, bench/transcript-scroll-up.bench.ts MODE=fling SPLIT=1,
  // `getBoundingClientRect <- observer`).
  //
  // And once a frame, not once a commit: `getAnimations` brings style and layout up to date, so reading the
  // motions in each commit's microtask paid a whole style and layout pass per commit, and a fling commits many
  // times a frame (a 100k-row chat paid 9,944 forced style-and-layout passes over 830 frames, 12 a frame,
  // `cssOf <- observer`, bench/transcript-scroll-up.bench.ts RESTYLE=1). In the frame's animation callbacks the
  // pass is the one the frame would run anyway, and a motion ended there is still drawn at its end: no frame
  // has drawn the row since it mounted. A motion that starts later is `started`'s, below.
  const judge = () => {
    pending = 0;
    if (disposed) return;
    if (isPageHidden(doc)) {
      if (rows.size > 0 || changed.size > 0) pendingHiddenJudge = true;
      return;
    }
    let view: DOMRect | undefined;
    const outsideCache = new Map<Element, boolean>();
    const outside = (element: Element): boolean => {
      const cached = outsideCache.get(element);
      if (cached !== undefined) return cached;
      const result = misses(element.getBoundingClientRect(), (view ??= scroller.getBoundingClientRect()));
      outsideCache.set(element, result);
      return result;
    };
    const toFinish: Animation[] = [];
    // When stylesheet indexing is trusted (real browser CSS), `rows` / `changed` only hold elements
    // that matched a finite-animation rule or class toggle. Check whether any touched row or leaf
    // element is actually offscreen before invoking `doc.getAnimations()`: during live streaming of a
    // reply taller than the viewport (`!whole.has(row)`), every newly added `.cv-fresh` leaf span is
    // in view, so skipping the full-document animation scan saves forced style recalcs every frame.
    let skipDocScan = false;
    if (sheetIndexes.get(doc)?.trusted) {
      let anyOffscreen = false;
      for (const row of rows) {
        if (row.isConnected && !whole.has(row) && outside(row)) {
          anyOffscreen = true;
          break;
        }
      }
      if (!anyOffscreen) {
        for (const el of changed) {
          if (!el.isConnected) continue;
          if (el.firstElementChild !== null || outside(el)) {
            anyOffscreen = true;
            break;
          }
        }
      }
      if (!anyOffscreen) skipDocScan = true;
    }
    if (skipDocScan) {
      // Every touched row and leaf element is inside the viewport; no offscreen motion to end.
    } else if (typeof doc.getAnimations === "function") {
      // Single flat document animation scan instead of walking every touched row's DOM subtree.
      const all = doc.getAnimations();
      for (const animation of all) {
        if (!isCssMotion(animation) || !finishable(animation)) continue;
        const target = (animation.effect as KeyframeEffect | null)?.target;
        if (!(target instanceof Element)) continue;
        const row = closestRow(target, scroller);
        if (!row || whole.has(row)) continue;
        if ((rows.has(row) && outside(row)) || (inChanged(target, row) && outside(target))) {
          toFinish.push(animation);
        }
      }
    } else {
      for (const row of rows) {
        if (!row.isConnected || whole.has(row)) continue;
        const motions = cssOf(row).filter(finishable);
        if (motions.length > 0 && outside(row)) toFinish.push(...motions);
      }
      for (const element of changed) {
        if (!element.isConnected) continue;
        const row = closestRow(element, scroller);
        if (row && whole.has(row)) continue;
        const motions = cssOf(element).filter(finishable);
        if (motions.length > 0 && outside(element)) toFinish.push(...motions);
      }
    }
    rows.clear();
    changed.clear();
    if (toFinish.length > 0) finishChecked(toFinish);
  };
  const observer = View?.MutationObserver
    ? new View.MutationObserver((records) => {
        markStyleDirty();
        // Each row the commit touched, by the row's box, and each element it added or re-classed, by its
        // own box: a long row that is partly in the view still has its words below the view's edge
        // streaming in out of sight. An element's own box alone is not enough: a line that mounts with
        // no box yet (the Thinking roll) reads as in view.
        let sheetIndex: SheetIndex | undefined;
        for (const record of records) {
          if (record.type === "childList") {
            // A row that left is no longer watched (the observer would hold it for the chat's life).
            if (seen) {
              for (const node of record.removedNodes) if (node instanceof Element) unwatch(node);
            }
            if (record.addedNodes.length === 0) continue;
            sheetIndex ??= mountAnimationSelector(doc, true);
            for (const node of record.addedNodes) {
              if (!(node instanceof Element)) continue;
              const row = closestRow(node, scroller);
              if (!row) continue;
              watch(row);
              if (whole.has(row)) continue;
              if (node === row && rows.has(row)) continue;
              if (sheetIndex.trusted && !mightAnimateOnMount(node, sheetIndex)) {
                continue;
              }
              rows.add(row);
              if (node !== row) changed.add(node);
            }
          } else {
            const node = record.target;
            if (!(node instanceof Element)) continue;
            const row = closestRow(node, scroller);
            if (!row) continue;
            watch(row);
            if (whole.has(row)) continue;
            rows.add(row);
            if (node !== row) changed.add(node);
          }
        }
        if (rows.size === 0 || pending) return;
        if (isPageHidden(doc)) {
          pendingHiddenJudge = true;
          return;
        }
        // No frame to wait for (a page with no animation frames): judged now, as before.
        if (!frame) judge();
        else pending = frame(judge);
      })
    : undefined;
  observer?.observe(scroller, { childList: true, subtree: true, attributes: true, attributeFilter: ["class"] });
  // What no mutation of a class started: a transition from an inherited value, and the motions a
  // `data-*` flip starts (the send entrance, a card's reveal). Judged exactly as the observer judges
  // them, by the row's box as well as the element's own: a line that has mounted with no box yet
  // reads as in view by its own box alone, and this is the only pass that sees these.
  const started = (event: Event) => {
    if (isPageHidden(doc)) return;
    const target = event.target;
    if (!(target instanceof Element) || typeof target.getAnimations !== "function") return;
    let knownFinitePaintEvent = false;
    if (event.type === "transitionrun") {
      const prop = (event as TransitionEvent).propertyName;
      if (typeof prop === "string" && prop.length > 0) {
        if (!PAINT.has(prop)) return;
        knownFinitePaintEvent = true;
      }
    } else if (event.type === "animationstart") {
      const animName = (event as AnimationEvent).animationName;
      if (typeof animName === "string" && animName.length > 0) {
        if (paintsByName.get(animName) === false) return;
        const idx = sheetIndexes.get(doc);
        if (idx?.trusted && idx.infiniteOnlyNames.has(animName)) return;
        if (idx?.trusted) knownFinitePaintEvent = true;
      }
    }
    const row = closestRow(target, scroller);
    if (!row || whole.has(row)) return;
    if (styleDirty && frame) {
      // Active scroll / DOM-mutation frame: defer to one flat post-paint scan on clean layout/style
      // instead of forcing a synchronous `UpdateLayoutTree` per hover/transition event mid-fling.
      startedTargets.set(target, row);
      schedulePostPaintStarted();
      return;
    }
    // When the event names a paint transition or non-infinite CSS animation under a trusted sheet
    // index and style is clean, check boxes first to skip `target.getAnimations()` on visible
    // streaming elements. Otherwise check for finishable CSS motions before forcing layout via
    // getBoundingClientRect (ambient loops like spinners/shimmers and sizing transitions need no box read).
    if (!styleDirty && knownFinitePaintEvent) {
      const view = scroller.getBoundingClientRect();
      if (!misses(row.getBoundingClientRect(), view) && !misses(target.getBoundingClientRect(), view)) return;
      const motions = cssOfSelf(target);
      if (motions.some(finishable)) finishAll(motions);
      return;
    }
    const motions = cssOfSelf(target);
    if (!motions.some(finishable)) return;
    const view = scroller.getBoundingClientRect();
    if (!misses(row.getBoundingClientRect(), view) && !misses(target.getBoundingClientRect(), view)) return;
    finishAll(motions);
  };
  const stopVisibility =
    typeof doc.addEventListener === "function"
      ? onPageVisibilityChange((hidden) => {
          if (disposed) return;
          if (hidden) {
            if (pending) {
              View?.cancelAnimationFrame?.(pending);
              pending = 0;
              pendingHiddenJudge = true;
            }
            if (dirtyClearRaf) {
              View?.cancelAnimationFrame?.(dirtyClearRaf);
              dirtyClearRaf = 0;
            }
            styleDirty = false;
            if (startedRaf) {
              View?.cancelAnimationFrame?.(startedRaf);
              startedRaf = 0;
              pendingHiddenStarted = true;
            }
            if (startedTimer !== undefined) {
              clearTimeout(startedTimer);
              startedTimer = undefined;
              pendingHiddenStarted = true;
            }
            startedQueuedPostPaint = false;
            return;
          }
          if (pendingHiddenJudge && rows.size > 0 && !pending) {
            pendingHiddenJudge = false;
            if (!frame) judge();
            else pending = frame(judge);
          } else {
            pendingHiddenJudge = false;
          }
          if (pendingHiddenStarted && startedTargets.size > 0) {
            pendingHiddenStarted = false;
            schedulePostPaintStarted();
          } else {
            pendingHiddenStarted = false;
          }
        }, doc)
      : undefined;
  scroller.addEventListener("animationstart", started, true);
  scroller.addEventListener("transitionrun", started, true);
  return () => {
    disposed = true;
    stopVisibility?.();
    if (pending) View?.cancelAnimationFrame?.(pending);
    pending = 0;
    if (dirtyClearRaf) View?.cancelAnimationFrame?.(dirtyClearRaf);
    dirtyClearRaf = 0;
    if (startedRaf) View?.cancelAnimationFrame?.(startedRaf);
    startedRaf = 0;
    if (startedTimer !== undefined) clearTimeout(startedTimer);
    startedTimer = undefined;
    startedQueuedPostPaint = false;
    if (startedChannel) {
      startedChannel.port1.onmessage = null;
      startedChannel.port1.close();
      startedChannel.port2.close();
      startedChannel = undefined;
    }
    rows.clear();
    changed.clear();
    startedTargets.clear();
    observer?.disconnect();
    seen?.disconnect();
    releaseHeadWatcher();
    scroller.removeEventListener("scroll", onScroll);
    scroller.removeEventListener("animationstart", started, true);
    scroller.removeEventListener("transitionrun", started, true);
  };
}
