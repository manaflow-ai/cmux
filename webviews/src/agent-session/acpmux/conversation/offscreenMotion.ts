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
// the document's cached finite-animation stylesheet selector (`Element.matches` / `querySelector`) costs
// zero forced style recalcs and schedules no `judge` rAF at all. When a finite mount animation or a class
// mutation does occur, `judge` runs one `document.getAnimations()` call per frame (instead of walking each
// row's DOM subtree via `row.getAnimations({ subtree: true })`) and batches all `getBoundingClientRect()`
// reads before finishing any animations.

/// A box this far past the view's edge still counts as in it (rounding, a 1 px border).
const EDGE_PX = 1;
const ROW = ".acpmux-row";
const INLINE_ANIMATION_SELECTOR = '[style*="animation"]';
const INERT_ANIMATION_VALUE = /^\s*(none|initial|unset|revert|revert-layer)\b/i;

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

/// Splits a CSS selector list on top-level commas, ignoring commas inside `(...)`, `[...]`, or quotes.
function splitSelectorList(selectorText: string): string[] {
  const parts: string[] = [];
  let start = 0;
  let parens = 0;
  let brackets = 0;
  let quote = "";
  for (let i = 0; i < selectorText.length; i += 1) {
    const ch = selectorText[i]!;
    if (quote) {
      if (ch === "\\" && i + 1 < selectorText.length) i += 1;
      else if (ch === quote) quote = "";
      continue;
    }
    if (ch === '"' || ch === "'") quote = ch;
    else if (ch === "(") parens += 1;
    else if (ch === ")" && parens > 0) parens -= 1;
    else if (ch === "[") brackets += 1;
    else if (ch === "]" && brackets > 0) brackets -= 1;
    else if (ch === "," && parens === 0 && brackets === 0) {
      const part = selectorText.slice(start, i).trim();
      if (part) parts.push(part);
      start = i + 1;
    }
  }
  const tail = selectorText.slice(start).trim();
  if (tail) parts.push(tail);
  return parts;
}

/// Strips pseudo-elements (`::before`, `::after`, `:before`, `::part(...)`, etc.) so `Element.matches`
/// and `querySelector` match the host element on which a pseudo-element animation runs.
function stripPseudoElements(selector: string): string {
  return selector
    .replace(/::[a-zA-Z-]+(\([^)]*\))?/g, "")
    .replace(/:(before|after|first-line|first-letter)\b/gi, "")
    .trim();
}

/// Whether a `CSSStyleDeclaration` declares at least one potentially finite CSS animation.
function declaresFiniteAnimation(style: CSSStyleDeclaration): boolean {
  const name = style.animationName;
  const shorthand = style.animation;
  const hasName = Boolean(name && !INERT_ANIMATION_VALUE.test(name));
  const hasShorthand = Boolean(shorthand && !INERT_ANIMATION_VALUE.test(shorthand));
  if (!hasName && !hasShorthand) return false;
  const iter = style.animationIterationCount;
  if (iter) {
    const counts = iter.split(",");
    if (counts.length > 0 && counts.every((count) => count.trim().toLowerCase() === "infinite")) return false;
  } else if (!hasName && /\binfinite\b/i.test(shorthand)) {
    return false;
  }
  return true;
}

type SheetIndex = {
  key: string;
  trusted: boolean;
  selector: string;
};

type SheetScan = {
  ruleCount: number;
  trusted: boolean;
  selectors: string[];
};

/// Uncached rule count past which the initial CSSOM animation scan defers past first paint so cold
/// chat loads never block 100+ ms walking the full bundled stylesheet (small test sheets scan inline).
const LARGE_SHEET_RULE_THRESHOLD = 200;

const sheetIndexes = new WeakMap<Document, SheetIndex>();
const scannedSheets = new WeakMap<CSSStyleSheet, SheetScan>();
const pendingIndexBuilds = new WeakMap<Document, () => void>();

function resolveNested(childText: string, parentParts?: readonly string[]): string[] {
  const childParts = splitSelectorList(childText);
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
        const animates = inStartingStyle || declaresFiniteAnimation(styleRule.style);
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

  const scan: SheetScan = { ruleCount, trusted, selectors: trusted ? selectors : [] };
  scannedSheets.set(sheet, scan);
  return scan;
}

/// Builds (and caches per stylesheet set) a combined CSS selector matching any element that could
/// start a finite CSS animation or `@starting-style` transition upon DOM insertion.
/// When stylesheets are unreadable (cross-origin `SecurityError`), absent (jsdom mocks), or contain an
/// animation selector that cannot be validated via `Element.matches`, returns `trusted: false` so the
/// caller falls back conservatively to full `getAnimations()` checking.
/// With `deferLarge: true`, a cold large stylesheet (> LARGE_SHEET_RULE_THRESHOLD uncached rules)
/// defers its one-time CSSOM scan until after first paint and returns `trusted: false` for the initial
/// load frame (one `document.getAnimations()` call instead of 100+ ms blocking first paint).
function mountAnimationSelector(doc: Document, deferLarge = false): SheetIndex {
  if (typeof doc.getAnimations !== "function") {
    return { key: "", trusted: false, selector: "" };
  }
  const adopted = (doc as Document & { adoptedStyleSheets?: readonly CSSStyleSheet[] }).adoptedStyleSheets;
  const sheetCount = doc.styleSheets.length + (adopted?.length ?? 0);
  if (sheetCount === 0) {
    return { key: "", trusted: false, selector: "" };
  }
  const entries: Array<{ sheet: CSSStyleSheet; ruleCount: number }> = [];
  let key = `${doc.styleSheets.length}:${adopted?.length ?? 0}`;
  let uncachedRules = 0;
  try {
    for (let i = 0; i < doc.styleSheets.length; i += 1) {
      const sheet = doc.styleSheets[i]!;
      const ruleCount = sheet.cssRules.length;
      entries.push({ sheet, ruleCount });
      key += `,${ruleCount}`;
      const prev = scannedSheets.get(sheet);
      if (!prev || prev.ruleCount !== ruleCount) uncachedRules += ruleCount;
    }
    if (adopted) {
      for (let i = 0; i < adopted.length; i += 1) {
        const sheet = adopted[i]!;
        const ruleCount = sheet.cssRules.length;
        entries.push({ sheet, ruleCount });
        key += `,a${ruleCount}`;
        const prev = scannedSheets.get(sheet);
        if (!prev || prev.ruleCount !== ruleCount) uncachedRules += ruleCount;
      }
    }
  } catch {
    return { key: "", trusted: false, selector: "" };
  }
  const cached = sheetIndexes.get(doc);
  if (cached && cached.key === key) return cached;

  const probe = doc.documentElement;
  if (!probe || typeof probe.matches !== "function") {
    return { key, trusted: false, selector: "" };
  }

  if (deferLarge && uncachedRules > LARGE_SHEET_RULE_THRESHOLD) {
    const View = doc.defaultView;
    if (View && !pendingIndexBuilds.has(doc)) {
      let raf = 0;
      let idle = 0;
      let timer: ReturnType<typeof setTimeout> | undefined;
      let cancelled = false;
      const win = View as Window & {
        requestIdleCallback?: (cb: () => void, options?: { timeout?: number }) => number;
        cancelIdleCallback?: (id: number) => void;
      };
      const run = () => {
        idle = 0;
        timer = undefined;
        pendingIndexBuilds.delete(doc);
        if (!cancelled && doc.defaultView) mountAnimationSelector(doc, false);
      };
      const scheduleAfterPaint = () => {
        if (typeof win.requestIdleCallback === "function") {
          idle = win.requestIdleCallback(run, { timeout: 1500 });
        } else {
          timer = setTimeout(run, 0);
        }
      };
      const cancel = () => {
        cancelled = true;
        if (raf) View.cancelAnimationFrame?.(raf);
        if (idle) win.cancelIdleCallback?.(idle);
        if (timer !== undefined) clearTimeout(timer);
        pendingIndexBuilds.delete(doc);
      };
      pendingIndexBuilds.set(doc, cancel);
      if (typeof View.requestAnimationFrame === "function") {
        raf = View.requestAnimationFrame(() => {
          raf = 0;
          scheduleAfterPaint();
        });
      } else {
        scheduleAfterPaint();
      }
    }
    return { key, trusted: false, selector: "" };
  }

  const collected = new Set<string>([INLINE_ANIMATION_SELECTOR]);
  let trusted = true;

  for (const { sheet, ruleCount } of entries) {
    const scan = scanStyleSheet(sheet, ruleCount, probe);
    if (!scan.trusted) {
      trusted = false;
      break;
    }
    for (const sel of scan.selectors) collected.add(sel);
  }

  const selector = trusted ? [...collected].join(", ") : "";
  if (trusted && selector) {
    try {
      probe.matches(selector);
    } catch {
      trusted = false;
    }
  }
  const index: SheetIndex = { key, trusted, selector: trusted ? selector : "" };
  sheetIndexes.set(doc, index);
  return index;
}

/// Ends, at once, each finite CSS animation or transition that starts inside `scroller` out of its view.
/// Returns the unsubscribe.
export function endOffscreenMotion(scroller: HTMLElement | null | undefined): () => void {
  if (!scroller || typeof scroller.addEventListener !== "function") return () => {};
  const doc = scroller.ownerDocument;
  const View = doc.defaultView;
  const isCssMotion = (animation: Animation) =>
    Boolean(
      (View?.CSSAnimation && animation instanceof View.CSSAnimation) ||
      (View?.CSSTransition && animation instanceof View.CSSTransition),
    );
  /// The rows' own CSS animations only: a WAAPI motion (a fold's clip, a glide) is its owner's to gate.
  const cssOf = (element: Element) => element.getAnimations({ subtree: true }).filter(isCssMotion);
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
  const unwatch = (node: Element) => {
    const gone = node.matches(ROW) ? [node] : node.firstElementChild ? [...node.querySelectorAll(ROW)] : [];
    for (const row of gone) {
      if (!watched.has(row) || row.isConnected) continue;
      watched.delete(row);
      whole.delete(row);
      seen!.unobserve(row);
    }
  };
  if (seen) for (const row of scroller.querySelectorAll(ROW)) watch(row);
  // The rows and elements the commits since the last frame touched, judged once, just before that frame draws.
  const rows = new Set<Element>();
  const changed = new Set<Element>();
  let pending = 0;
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
    if (typeof doc.getAnimations === "function") {
      // Single flat document animation scan instead of walking every touched row's DOM subtree.
      const all = doc.getAnimations();
      for (const animation of all) {
        if (!isCssMotion(animation) || !finishable(animation)) continue;
        const target = (animation.effect as KeyframeEffect | null)?.target;
        if (!(target instanceof Element) || !scroller.contains(target)) continue;
        const row = target.closest(ROW);
        if (!row || whole.has(row)) continue;
        if ((rows.has(row) && outside(row)) || (inChanged(target, row) && outside(target))) {
          toFinish.push(animation);
        }
      }
    } else {
      for (const row of rows) {
        if (!row.isConnected || whole.has(row)) continue;
        const motions = cssOf(row);
        if (motions.some(finishable) && outside(row)) toFinish.push(...motions);
      }
      for (const element of changed) {
        if (!element.isConnected) continue;
        const row = element.closest(ROW);
        if (row && whole.has(row)) continue;
        const motions = cssOf(element);
        if (motions.some(finishable) && outside(element)) toFinish.push(...motions);
      }
    }
    rows.clear();
    changed.clear();
    if (toFinish.length > 0) finishAll(toFinish);
  };
  const frame = View?.requestAnimationFrame?.bind(View);
  const observer = View?.MutationObserver
    ? new View.MutationObserver((records) => {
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
              const row = node.closest(ROW);
              if (!row || !scroller.contains(row)) continue;
              watch(row);
              if (whole.has(row)) continue;
              if (
                sheetIndex.trusted &&
                !node.matches(sheetIndex.selector) &&
                node.querySelector(sheetIndex.selector) === null
              ) {
                continue;
              }
              rows.add(row);
              if (node !== row) changed.add(node);
            }
          } else {
            const node = record.target;
            if (!(node instanceof Element)) continue;
            const row = node.closest(ROW);
            if (!row || !scroller.contains(row)) continue;
            watch(row);
            if (whole.has(row)) continue;
            rows.add(row);
            if (node !== row) changed.add(node);
          }
        }
        if (rows.size === 0 || pending) return;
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
    const target = event.target;
    if (!(target instanceof Element) || typeof target.getAnimations !== "function") return;
    const row = target.closest(ROW);
    if (!row || !scroller.contains(row) || whole.has(row)) return;
    // Check for finishable CSS motions before forcing layout via getBoundingClientRect (ambient loops
    // like spinners/shimmers and sizing transitions need no box read).
    const motions = cssOf(target);
    if (!motions.some(finishable)) return;
    const view = scroller.getBoundingClientRect();
    if (!misses(row.getBoundingClientRect(), view) && !misses(target.getBoundingClientRect(), view)) return;
    finishAll(motions);
  };
  scroller.addEventListener("animationstart", started, true);
  scroller.addEventListener("transitionrun", started, true);
  return () => {
    if (pending) View?.cancelAnimationFrame?.(pending);
    pending = 0;
    rows.clear();
    changed.clear();
    observer?.disconnect();
    seen?.disconnect();
    scroller.removeEventListener("animationstart", started, true);
    scroller.removeEventListener("transitionrun", started, true);
  };
}
