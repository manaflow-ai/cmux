import { foldFind } from "./fold";
import type { FindMatch } from "./model";
import { clearAdaptiveFind, paintAdaptiveFind, releaseAdaptiveFind, type FindColors } from "../ui/findPaint";
import { isPageHidden, onPageVisibilityChange } from "../ui/visibleInterval";

export const FIND_HIGHLIGHT_NAME = "cmux-find-match";
export const FIND_ACTIVE_HIGHLIGHT_NAME = "cmux-find-active";

// ::highlight() pseudo styles are scoped per tree: rules in the outer
// document never reach shadow trees, and the code view renders every row
// inside `diffs-container` open shadow roots. The rules therefore live here
// and are adopted into the document AND into every shadow root that hosts
// rows (see ensureHighlightStyles).
const highlightCSS = `
::highlight(${FIND_HIGHLIGHT_NAME}) {
  background-color: light-dark(rgba(255, 199, 0, 0.42), rgba(255, 199, 0, 0.34));
}
::highlight(${FIND_ACTIVE_HIGHLIGHT_NAME}) {
  background-color: light-dark(#ff9632, #e8821e);
  color: #1a1208;
}
`;

/** highlightCSS's colors, fit to the surface under each match (an added or removed line's tint,
 * the file header, the page: ui/findPaint.ts); the rules above are the fallback. */
const findColors: FindColors = {
  match: "light-dark(rgba(255, 199, 0, 0.42), rgba(255, 199, 0, 0.34))",
  current: "light-dark(#ff9632, #e8821e)",
  currentInk: "#1a1208",
};

/**
 * What the painter reads on every pass. `activeItemSpan` is the active
 * match's file span in scroll coordinates (from the virtualizer's item
 * offsets); it disambiguates equal line numbers rendered by other files.
 */
export type FindPaintSnapshot = {
  /** Lowercased query, or "" when find is closed/empty. */
  query: string;
  active: FindMatch | null;
  activeItemSpan: { top: number; bottom: number } | null;
};

type PainterOptions = {
  container: HTMLElement;
  getSnapshot: () => FindPaintSnapshot;
  /** The ranges to paint, in place of the model-matched ones (`collectFindPaintRanges`): a view
   * that counts matches in its rendered rows (`collectQueryRanges`) picks the active one itself. */
  collect?: (container: HTMLElement, snapshot: FindPaintSnapshot, shadowRoots: ShadowRoot[]) => FindPaintRanges;
  /** Whether scrolling repaints (default true): a virtualized view mounts rows as it scrolls; a view
   * that renders every row does not need it (highlight ranges move with their text). */
  repaintOnScroll?: boolean;
};

export type FindHighlightPainter = {
  repaint: () => void;
  dispose: () => void;
};

export function supportsFindHighlights(): boolean {
  return typeof CSS !== "undefined" && "highlights" in CSS && typeof Highlight === "function";
}

function clearHighlights(): void {
  if (!supportsFindHighlights()) {
    return;
  }
  CSS.highlights.delete(FIND_HIGHLIGHT_NAME);
  CSS.highlights.delete(FIND_ACTIVE_HIGHLIGHT_NAME);
  clearAdaptiveFind(FIND_HIGHLIGHT_NAME);
}

/**
 * Every open shadow root under `root`, depth-first. The code view hosts rows
 * in (possibly nested) open shadow roots; walking elements directly avoids
 * `querySelectorAll("*")` selector matching and NodeList allocation across
 * thousands of syntax-token spans.
 */
export function collectOpenShadowRoots(root: ParentNode, into: ShadowRoot[] = []): ShadowRoot[] {
  let node: Element | null = root.firstElementChild;
  while (node !== null) {
    const shadowRoot = node.shadowRoot;
    if (shadowRoot != null) {
      into.push(shadowRoot);
      collectOpenShadowRoots(shadowRoot, into);
    }
    const firstChild = node.firstElementChild;
    if (firstChild !== null) {
      node = firstChild;
      continue;
    }
    while (node !== null) {
      const next = node.nextElementSibling;
      if (next !== null) {
        node = next;
        break;
      }
      const parent = node.parentNode;
      if (parent === null || parent === root) {
        return into;
      }
      node = parent as Element;
    }
  }
  return into;
}

// Code-line cells. The code view renders each line as a code cell carrying
// `data-line` (its own side's 1-based line number; context cells also carry
// `data-alt-line` for the other side) next to a SEPARATE line-number cell
// that carries `data-column-number` — the selector must never match the
// number cells, whose text is just digits. `data-no-newline` marks the
// final-line-without-newline cell variant.
function pushMatchingRows(root: ParentNode, into: Element[]): void {
  let node: Element | null = root.firstElementChild;
  while (node !== null) {
    const isLineCell = node.hasAttributes() && node.hasAttribute("data-line-type");
    if (isLineCell && (node.hasAttribute("data-line") || node.hasAttribute("data-no-newline"))) {
      into.push(node);
    }
    // Code-line cells never nest inside other code-line cells, so skip descending into their token spans.
    const firstChild = isLineCell ? null : node.firstElementChild;
    if (firstChild !== null) {
      node = firstChild;
      continue;
    }
    while (node !== null) {
      const next = node.nextElementSibling;
      if (next !== null) {
        node = next;
        break;
      }
      const parent = node.parentNode;
      if (parent === null || parent === root) {
        return;
      }
      node = parent as Element;
    }
  }
}

function collectRows(container: HTMLElement, shadowRoots: ShadowRoot[]): Element[] {
  const rows: Element[] = [];
  pushMatchingRows(container, rows);
  for (let i = 0; i < shadowRoots.length; i += 1) {
    pushMatchingRows(shadowRoots[i]!, rows);
  }
  return rows;
}

// Skip gutters (line numbers) and comment annotations; highlight only code.
function isExcludedElement(el: Element): boolean {
  return (
    el.hasAttributes() &&
    (el.hasAttribute("data-gutter") ||
      el.hasAttribute("data-gutter-buffer") ||
      el.hasAttribute("data-line-annotation") ||
      el.hasAttribute("data-gutter-utility-slot"))
  );
}

function hasExcludedAncestor(el: Element, cache: Map<Element, boolean>): boolean {
  const known = cache.get(el);
  if (known !== undefined) return known;
  if (isExcludedElement(el)) {
    cache.set(el, true);
    return true;
  }
  const parent = el.parentElement;
  const excluded = parent !== null && hasExcludedAncestor(parent, cache);
  cache.set(el, excluded);
  return excluded;
}

type RowScanScratch = {
  nodes: Text[];
  offsets: number[];
  count: number;
  text: string;
};

function visitRowText(parent: Node, scratch: RowScanScratch): void {
  const nodes = scratch.nodes;
  const offsets = scratch.offsets;
  for (let child = parent.firstChild; child !== null; child = child.nextSibling) {
    const type = child.nodeType;
    if (type === 3) {
      const data = (child as Text).data;
      if (data.length > 0) {
        const count = scratch.count;
        nodes[count] = child as Text;
        offsets[count] = scratch.text.length;
        scratch.count = count + 1;
        scratch.text += data;
      }
    } else if (type === 1) {
      if (!isExcludedElement(child as Element)) {
        visitRowText(child, scratch);
      }
    }
  }
}

/**
 * Collects non-excluded non-empty Text nodes inside `row` into reusable scratch arrays, pruning
 * excluded subtrees top-down instead of creating a TreeWalker + running `closest()` per token.
 */
function collectRowTextInto(row: Element, scratch: RowScanScratch): string {
  scratch.count = 0;
  scratch.text = "";
  visitRowText(row, scratch);
  return scratch.text;
}

function scanRowRanges(
  row: Element,
  query: string,
  scratch: RowScanScratch,
  excludedAncestors: Map<Element, boolean>,
  activeRow: Element | null,
  activeOccurrence: number,
  matchRanges: Range[],
  activeRanges: Range[],
): void {
  const first = row.firstChild;
  if (first === null) return;
  if (isExcludedElement(row)) return;
  const parent = row.parentElement;
  if (parent !== null && hasExcludedAncestor(parent, excludedAncestors)) return;

  const queryLen = query.length;
  const step = queryLen > 0 ? queryLen : 1;
  const isActiveRow = row === activeRow;

  // Fast path: plain single text node (no child elements, no scratch array work).
  if (first.nodeType === 3 && first.nextSibling === null) {
    const raw = (first as Text).data;
    if (raw.length < queryLen) return;
    const haystack = foldFind(raw);
    let start = haystack.indexOf(query);
    if (start === -1) return;
    const doc = row.ownerDocument;
    let occurrence = 0;
    while (start !== -1) {
      const range = doc.createRange();
      range.setStart(first, start);
      range.setEnd(first, start + queryLen);
      if (isActiveRow && occurrence === activeOccurrence) {
        activeRanges.push(range);
      } else {
        matchRanges.push(range);
      }
      occurrence += 1;
      start = haystack.indexOf(query, start + step);
    }
    return;
  }

  const text = collectRowTextInto(row, scratch);
  if (text.length < queryLen) return;
  const haystack = foldFind(text);
  let start = haystack.indexOf(query);
  if (start === -1) return;

  const count = scratch.count;
  const nodes = scratch.nodes;
  const offsets = scratch.offsets;
  const doc = row.ownerDocument;
  // Monotonic cursor over strictly increasing non-empty text node offsets: O(nodes + matches).
  let nodeIdx = 0;
  let occurrence = 0;
  while (start !== -1) {
    const end = start + queryLen;
    while (nodeIdx + 1 < count && offsets[nodeIdx + 1]! <= start) {
      nodeIdx += 1;
    }
    const startNode = nodes[nodeIdx]!;
    const startOffset = start - offsets[nodeIdx]!;
    let endIdx = nodeIdx;
    while (endIdx + 1 < count && offsets[endIdx + 1]! < end) {
      endIdx += 1;
    }
    const endNode = nodes[endIdx]!;
    const endOffset = end - offsets[endIdx]!;
    const range = doc.createRange();
    range.setStart(startNode, startOffset);
    range.setEnd(endNode, endOffset);
    if (isActiveRow && occurrence === activeOccurrence) {
      activeRanges.push(range);
    } else {
      matchRanges.push(range);
    }
    nodeIdx = endIdx;
    occurrence += 1;
    start = haystack.indexOf(query, start + step);
  }
}

function rowMatchesSide(row: Element, side: FindMatch["side"]): boolean {
  const lineType = row.getAttribute("data-line-type") ?? "";
  const isDeletionRow = lineType.includes("deletion");
  return side === "deletions" ? isDeletionRow : !isDeletionRow;
}

function findActiveRow(container: HTMLElement, rows: Element[], snapshot: FindPaintSnapshot): Element | null {
  const active = snapshot.active;
  if (active == null) {
    return null;
  }
  const lineNumber = String(active.lineNumber);
  const candidates: Element[] = [];
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (
      (row.getAttribute("data-line") === lineNumber || row.getAttribute("data-alt-line") === lineNumber) &&
      rowMatchesSide(row, active.side)
    ) {
      candidates.push(row);
    }
  }
  if (candidates.length === 0) {
    return null;
  }
  if (candidates.length === 1) {
    return candidates[0]!;
  }
  // Hoist container geometry once across all candidate comparisons.
  const containerScrollTop = container.scrollTop;
  const containerBase = containerScrollTop - container.getBoundingClientRect().top;
  const span = snapshot.activeItemSpan;
  if (span != null) {
    const minTop = span.top - 1;
    const maxTop = span.bottom + 1;
    for (let i = 0; i < candidates.length; i += 1) {
      const row = candidates[i]!;
      const top = row.getBoundingClientRect().top + containerBase;
      if (top >= minTop && top < maxTop) {
        return row;
      }
    }
  }
  // Fall back to the candidate closest to the viewport center; navigation
  // just centered the active match, so this only misfires if two files
  // render the same line number at the same height.
  const viewportCenter = containerScrollTop + container.clientHeight / 2;
  let best: Element | null = null;
  let bestDistance = Number.POSITIVE_INFINITY;
  for (let i = 0; i < candidates.length; i += 1) {
    const row = candidates[i]!;
    const distance = Math.abs(row.getBoundingClientRect().top + containerBase - viewportCenter);
    if (distance < bestDistance) {
      best = row;
      bestDistance = distance;
    }
  }
  return best;
}

export type FindPaintRanges = {
  matchRanges: Range[];
  activeRanges: Range[];
};

/**
 * Collects highlight ranges for every query occurrence in the currently
 * RENDERED rows (light DOM and open shadow roots). Pure DOM reads — the
 * registry/style side effects live in `paint`. Exported for tests.
 */
export function collectFindPaintRanges(
  container: HTMLElement,
  snapshot: FindPaintSnapshot,
  shadowRoots: ShadowRoot[] = collectOpenShadowRoots(container),
): FindPaintRanges {
  const matchRanges: Range[] = [];
  const activeRanges: Range[] = [];
  if (snapshot.query === "") {
    return { matchRanges, activeRanges };
  }
  const rows = collectRows(container, shadowRoots);
  const activeRow = findActiveRow(container, rows, snapshot);
  const activeOccurrence = snapshot.active?.occurrence ?? -1;
  const scratch: RowScanScratch = { nodes: [], offsets: [], count: 0, text: "" };
  const excludedAncestors = new Map<Element, boolean>();
  for (let i = 0; i < rows.length; i += 1) {
    scanRowRanges(
      rows[i]!,
      snapshot.query,
      scratch,
      excludedAncestors,
      activeRow,
      activeOccurrence,
      matchRanges,
      activeRanges,
    );
  }
  return { matchRanges, activeRanges };
}

/**
 * Every occurrence of `query` (lowercased) in the rendered rows' code, in document order, for a
 * view whose rows are all rendered, so the ranges are its matches.
 */
export function collectQueryRanges(
  container: HTMLElement,
  query: string,
  shadowRoots: ShadowRoot[] = collectOpenShadowRoots(container),
): Range[] {
  const ranges: Range[] = [];
  if (query === "") return ranges;
  const rows = collectRows(container, shadowRoots);
  const scratch: RowScanScratch = { nodes: [], offsets: [], count: 0, text: "" };
  const excludedAncestors = new Map<Element, boolean>();
  for (let i = 0; i < rows.length; i += 1) {
    scanRowRanges(rows[i]!, query, scratch, excludedAncestors, null, -1, ranges, ranges);
  }
  return ranges;
}

/**
 * Paints find highlights over the rendered rows using the CSS Custom
 * Highlight API. The code view virtualizes rows, so this runs on every
 * scroll/DOM change; match COUNTING is model-side (`collectFindMatches`)
 * and never depends on what happens to be rendered. Highlight ranges are
 * not DOM mutations, so painting never re-triggers the mutation observers.
 */
function paint(
  container: HTMLElement,
  snapshot: FindPaintSnapshot,
  shadowRoots: ShadowRoot[],
  collect: NonNullable<PainterOptions["collect"]> = collectFindPaintRanges,
): void {
  if (!supportsFindHighlights()) {
    return;
  }
  if (snapshot.query === "") {
    clearHighlights();
    return;
  }
  const { matchRanges, activeRanges } = collect(container, snapshot, shadowRoots);
  CSS.highlights.set(FIND_HIGHLIGHT_NAME, new Highlight(...matchRanges));
  const activeHighlight = new Highlight(...activeRanges);
  activeHighlight.priority = 1;
  CSS.highlights.set(FIND_ACTIVE_HIGHLIGHT_NAME, activeHighlight);
  paintAdaptiveFind(container.ownerDocument, FIND_HIGHLIGHT_NAME, findColors, matchRanges, activeRanges, shadowRoots);
}

/**
 * Installs the paint loop: repaints on scroll and on row churn in the light
 * DOM and in every open shadow root (the virtualizer's rows live in shadow
 * trees that a document-level observer cannot see), coalesced to one paint
 * per animation frame. Shadow roots also get the ::highlight styles adopted,
 * since outer-document rules do not apply inside them. Call `repaint()`
 * after query, navigation, or match changes; `dispose()` removes listeners
 * and clears all highlights.
 */
export function installFindHighlightPainter(options: PainterOptions): FindHighlightPainter {
  const { container, getSnapshot, collect, repaintOnScroll = true } = options;
  let frame: number | null = null;
  let disposed = false;
  let shadowRootsDirty = true;
  let cachedShadowRoots: ShadowRoot[] = [];
  let hasPainted = false;
  let highlightSheet: CSSStyleSheet | null = null;
  const styledRoots = new Set<DocumentOrShadowRoot & { adoptedStyleSheets: CSSStyleSheet[] }>();
  const observedRoots = new WeakSet<Node>();

  const adoptStyles = (root: DocumentOrShadowRoot & { adoptedStyleSheets: CSSStyleSheet[] }) => {
    if (styledRoots.has(root) || typeof CSSStyleSheet !== "function") {
      return;
    }
    try {
      highlightSheet ??= (() => {
        const sheet = new CSSStyleSheet();
        sheet.replaceSync(highlightCSS);
        return sheet;
      })();
      root.adoptedStyleSheets = [...root.adoptedStyleSheets, highlightSheet];
      styledRoots.add(root);
    } catch {
      // Constructable stylesheets unavailable: highlights simply stay
      // unstyled; find still counts and navigates.
    }
  };

  const syncShadowRoots = (): ShadowRoot[] => {
    const shadowRoots = collectOpenShadowRoots(container);
    for (let i = 0; i < shadowRoots.length; i += 1) {
      const root = shadowRoots[i]!;
      adoptStyles(root as DocumentOrShadowRoot & { adoptedStyleSheets: CSSStyleSheet[] });
      if (!observedRoots.has(root)) {
        observer.observe(root, { childList: true, subtree: true, characterData: true });
        observedRoots.add(root);
      }
    }
    cachedShadowRoots = shadowRoots;
    shadowRootsDirty = false;
    return shadowRoots;
  };

  const doc = container.ownerDocument;
  let pendingPaint = false;
  const paintNow = () => {
    frame = null;
    if (disposed) {
      return;
    }
    const snapshot = getSnapshot();
    if (snapshot.query === "") {
      pendingPaint = false;
      if (hasPainted) {
        clearHighlights();
        hasPainted = false;
      }
      return;
    }
    if (isPageHidden(doc)) {
      pendingPaint = true;
      return;
    }
    pendingPaint = false;
    // Re-walk shadow roots only after DOM mutations; scroll frames reuse the cached list.
    const shadowRoots = shadowRootsDirty ? syncShadowRoots() : cachedShadowRoots;
    paint(container, snapshot, shadowRoots, collect);
    hasPainted = true;
  };
  const schedule = () => {
    if (disposed) return;
    if (isPageHidden(doc)) {
      if (getSnapshot().query === "") {
        pendingPaint = false;
        if (hasPainted) {
          clearHighlights();
          hasPainted = false;
        }
      } else {
        pendingPaint = true;
      }
      return;
    }
    if (frame == null) {
      frame = requestAnimationFrame(paintNow);
    }
  };
  const stopVisibility = onPageVisibilityChange((hidden) => {
    if (disposed) return;
    if (hidden) {
      if (frame != null) {
        cancelAnimationFrame(frame);
        frame = null;
        if (getSnapshot().query === "") {
          pendingPaint = false;
          if (hasPainted) {
            clearHighlights();
            hasPainted = false;
          }
        } else {
          pendingPaint = true;
        }
      }
      return;
    }
    if (pendingPaint) {
      pendingPaint = false;
      schedule();
    }
  }, doc);

  const observer = new MutationObserver(() => {
    shadowRootsDirty = true;
    if (hasPainted || getSnapshot().query !== "") {
      schedule();
    }
  });
  const onScroll = () => {
    if (hasPainted || getSnapshot().query !== "") {
      schedule();
    }
  };

  adoptStyles(document as unknown as DocumentOrShadowRoot & { adoptedStyleSheets: CSSStyleSheet[] });
  if (repaintOnScroll) container.addEventListener("scroll", onScroll, { passive: true });
  observer.observe(container, { childList: true, subtree: true, characterData: true });
  if (getSnapshot().query !== "") {
    syncShadowRoots();
  }

  return {
    repaint: schedule,
    dispose() {
      disposed = true;
      pendingPaint = false;
      stopVisibility();
      if (frame != null) {
        cancelAnimationFrame(frame);
        frame = null;
      }
      container.removeEventListener("scroll", onScroll);
      observer.disconnect();
      cachedShadowRoots = [];
      hasPainted = false;
      clearHighlights();
      releaseAdaptiveFind(FIND_HIGHLIGHT_NAME);
      // A later painter adopts its own sheet; drop this one's.
      for (const root of styledRoots)
        root.adoptedStyleSheets = root.adoptedStyleSheets.filter((sheet) => sheet !== highlightSheet);
      styledRoots.clear();
    },
  };
}
