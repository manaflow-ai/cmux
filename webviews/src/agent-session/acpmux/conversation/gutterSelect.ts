// A drag starting in the transcript's side gutters or empty row spacing selects text, as a document's margins do (Leo 2026-10-21: "i want click and drag to highlight text even
// when im just clicking on the left or right of the main pane").
//
// The browser can't do this alone: the page is `user-select: none` with messages opting back in (shared/desktop.css), and rows are absolutely placed (virtualized), so a gutter press hits the scroller or spacer and finds no line beside it. Making the gutter selectable would anchor at the thread's start. So the press is taken over: nothing starts until the pointer moves, then it selects from the nearest mounted caret beside the press to the caret under the pointer, x clamped into the column.
// The press still takes focus off the composer (Leo 2026-10-20, composerFocus.ts); a plain click selects nothing.
//
// Cleanup: window and scroll listeners and the frame request are removed on pointerup, on a move with the button up, on window blur, and on unmount. A selection the drag leaves keeps its two end rows mounted via one `selectionchange` listener and one childList MutationObserver on those rows' parents. Both go when the selection is cleared, leaves its row or loses an end row, on the next margin press, on chat change, or on unmount. One caret hit test per animation frame during a drag. Edge scrolling repeats only while the pointer stays above or below the view, and stops at the view's end.

import { swallowsPress } from "../menuPressGuard";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

/// A row held mounted while a drag's selection starts in it: its id and its index at drag start (from `aria-posinset`, no row walk).
export type HeldRow = { id: string; index: number };

/// The column's left and right edges and the view's box, in client coordinates.
export type GutterGeometry = {
  column: { left: number; right: number };
  view: { left: number; right: number; top: number; bottom: number };
  /// The scrollbar lane at the view's right edge; a press there is the scrollbar's.
  lane: number;
};

/// Pointer travel in CSS pixels before a gutter press becomes a selection; a plain click does nothing.
export const GUTTER_DRAG_THRESHOLD = 3;
/// Widest edge-scroll step per frame, in CSS pixels.
const EDGE_SCROLL_MAX = 40;
/// Scrollbar lane when the scroller names none (conversation.css --acpmux-scrollbar-lane).
const DEFAULT_LANE = 16;

/// Whether `x` is in a side gutter: inside the view, beside the column, clear of the scrollbar lane.
export function inGutter(x: number, geometry: GutterGeometry): boolean {
  const { column, view, lane } = geometry;
  if (x < view.left || x >= view.right - lane) return false;
  return x < column.left || x > column.right;
}

/// Moves a point into the column's content box (1px in from each edge) and into the view above the bottom stack, so the caret hit test finds a line.
export function clampIntoColumn(x: number, y: number, geometry: GutterGeometry): { x: number; y: number } {
  const { column, view } = geometry;
  const clamp = (value: number, low: number, high: number) =>
    high - low < 2 ? (low + high) / 2 : Math.min(Math.max(value, low + 1), high - 1);
  return { x: clamp(x, column.left, column.right), y: clamp(y, view.top, view.bottom) };
}

/// Whether the pointer moved far enough to start a selection.
export function pastThreshold(dx: number, dy: number): boolean {
  return Math.hypot(dx, dy) >= GUTTER_DRAG_THRESHOLD;
}

/// Edge scroll for pointer `y` outside the view: negative above, positive below, 0 inside.
export function edgeScrollStep(y: number, view: { top: number; bottom: number }): number {
  const past = y < view.top ? y - view.top : y > view.bottom ? y - view.bottom : 0;
  if (past === 0) return 0;
  const step = Math.min(EDGE_SCROLL_MAX, Math.max(2, Math.abs(past) / 2));
  return Math.sign(past) * step;
}

type Caret = { node: Node; offset: number };
type CaretDocument = Document & {
  caretPositionFromPoint?: (x: number, y: number) => { offsetNode: Node; offset: number } | null;
  caretRangeFromPoint?: (x: number, y: number) => Range | null;
};

// Composer strips have a full-width layout context around their controls. Controls and padding keep native pointer handling; a drag from the blank room uses the transcript selection path.
const INTERACTIVE_TARGETS =
  'button, a[href], input, textarea, select, label, summary, [contenteditable="true"], [draggable="true"], [data-interactive], [role="button"], [role="link"], [role="menuitem"], [role="option"], [role="textbox"], [role="combobox"], [role="listbox"], [role="menu"], [role="dialog"]';

/// The caret at a client point: caretPositionFromPoint, else caretRangeFromPoint (WebKit, older Chromium).
export function caretAt(doc: Document, x: number, y: number): Caret | undefined {
  const caretDoc = doc as CaretDocument;
  if (typeof caretDoc.caretPositionFromPoint === "function") {
    const position = caretDoc.caretPositionFromPoint(x, y);
    if (position) return { node: position.offsetNode, offset: position.offset };
  }
  if (typeof caretDoc.caretRangeFromPoint === "function") {
    const range = caretDoc.caretRangeFromPoint(x, y);
    if (range) return { node: range.startContainer, offset: range.startOffset };
  }
  return undefined;
}

/// Transcript code may sit in an open shadow root (@pierre/diffs). Retargeted events still carry the composed path, so those presses stay with the browser's native shadow selection.
function shadowTextPress(event: PointerEvent): boolean {
  return event.composedPath().some((part) => {
    if (typeof ShadowRoot !== "undefined" && part instanceof ShadowRoot) return true;
    if (part instanceof Node && part.getRootNode() instanceof ShadowRoot) return true;
    return part instanceof Element && part.shadowRoot !== null;
  });
}

type CaretHit = { caret: Caret; row: HTMLElement };

function cachedStyle(element: HTMLElement, cache?: Map<HTMLElement, CSSStyleDeclaration>): CSSStyleDeclaration {
  if (!cache) return getComputedStyle(element);
  let style = cache.get(element);
  if (!style) {
    style = getComputedStyle(element);
    cache.set(element, style);
  }
  return style;
}

function elementVisibleInRow(
  element: HTMLElement,
  styleCache?: Map<HTMLElement, CSSStyleDeclaration>,
  visibleCache?: Map<HTMLElement, boolean>,
): boolean {
  const cached = visibleCache?.get(element);
  if (cached !== undefined) return cached;
  const style = cachedStyle(element, styleCache);
  if (style.visibility === "hidden" || style.pointerEvents === "none" || Number.parseFloat(style.opacity) <= 0) {
    visibleCache?.set(element, false);
    return false;
  }
  const visible =
    element.classList.contains("acpmux-row") ||
    !element.parentElement ||
    elementVisibleInRow(element.parentElement, styleCache, visibleCache);
  visibleCache?.set(element, visible);
  return visible;
}

/// A text node a native selection would include. Used only in the one pointerdown that resolves a gap anchor; mounted rows are bounded by virtualization.
function selectableTextNode(
  node: Node,
  styleCache?: Map<HTMLElement, CSSStyleDeclaration>,
  visibleCache?: Map<HTMLElement, boolean>,
  selectableCache?: Map<HTMLElement, boolean>,
): boolean {
  const element = node.parentElement;
  if (!element || !node.textContent?.trim()) return false;
  const cached = selectableCache?.get(element);
  if (cached !== undefined) return cached;
  const select = cachedStyle(element, styleCache);
  const ok =
    select.userSelect !== "none" &&
    select.getPropertyValue("-webkit-user-select") !== "none" &&
    elementVisibleInRow(element, styleCache, visibleCache);
  selectableCache?.set(element, ok);
  return ok;
}

/// Native selection owns presses on rendered selectable text. Padding can share the text's event target, so the actual text rectangles decide.
function hitsText(doc: Document, thread: HTMLElement, x: number, y: number): boolean {
  const caret = caretAt(doc, x, y);
  if (!caret || caret.node.nodeType !== 3 || !thread.contains(caret.node) || !selectableTextNode(caret.node))
    return false;
  const range = doc.createRange();
  range.selectNodeContents(caret.node);
  const rects = range.getClientRects();
  for (let i = 0; i < rects.length; i += 1) {
    const rect = rects[i]!;
    if (x >= rect.left && x <= rect.right && y >= rect.top && y <= rect.bottom) return true;
  }
  return false;
}

/// Finds the closest visible text line around a gap: a line above gives its end caret, below its start caret, and a side gutter uses the nearest line edge. Walks only the mounted thread subtree, once at pointerdown, never in the drag's frame path.
function nearestCaretAtPoint(
  doc: Document,
  thread: HTMLElement,
  x: number,
  y: number,
  view: GutterGeometry["view"],
): CaretHit | undefined {
  const walker = doc.createTreeWalker(thread, 4);
  const styleCache = new Map<HTMLElement, CSSStyleDeclaration>();
  const visibleCache = new Map<HTMLElement, boolean>();
  const selectableCache = new Map<HTMLElement, boolean>();
  const range = doc.createRange();
  let best:
    | { distance: number; boundary: "above" | "below" | "inside"; edge: number; node: Node; x: number; y: number }
    | undefined;
  try {
    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
      if (!selectableTextNode(node, styleCache, visibleCache, selectableCache)) continue;
      if (!rowOf(node)) continue;
      range.selectNodeContents(node);
      const rtl = cachedStyle(node.parentElement!, styleCache).direction === "rtl";
      const rects = range.getClientRects();
      for (let i = 0; i < rects.length; i += 1) {
        const rect = rects[i]!;
        if (rect.width <= 0 || rect.height <= 0 || rect.bottom <= view.top || rect.top >= view.bottom) continue;
        const above = y >= rect.bottom;
        const below = y <= rect.top;
        const distance = above ? y - rect.bottom : below ? rect.top - y : 0;
        const startX = rtl ? rect.right - 0.5 : rect.left + 0.5;
        const endX = rtl ? rect.left + 0.5 : rect.right - 0.5;
        const lineX = above ? endX : below ? startX : Math.min(Math.max(x, rect.left + 0.5), rect.right - 0.5);
        const horizontal = Math.max(rect.left - x, x - rect.right, 0);
        const edge = above ? (rtl ? rect.left : -rect.right) : below ? (rtl ? -rect.right : rect.left) : horizontal;
        // Prefer the nearest line; an exact midpoint picks the line above so its end is the anchor and moving toward the next row extends the right way.
        if (
          !best ||
          distance < best.distance - 0.01 ||
          (Math.abs(distance - best.distance) <= 0.01 &&
            ((above && best.boundary !== "above") ||
              (!above && !below && best.boundary === "below") ||
              (above === (best.boundary === "above") && edge < best.edge)))
        ) {
          best = {
            distance,
            boundary: above ? "above" : below ? "below" : "inside",
            edge,
            node,
            x: lineX,
            y: Math.min(Math.max(rect.top + rect.height / 2, view.top + 1), view.bottom - 1),
          };
        }
      }
    }
  } finally {
    range.detach?.();
  }
  const caret = best
    ? best.boundary === "above"
      ? { node: best.node, offset: best.node.textContent?.length ?? 0 }
      : best.boundary === "below"
        ? { node: best.node, offset: 0 }
        : caretAt(doc, best.x, best.y)
    : undefined;
  const row = caret && thread.contains(caret.node) ? rowOf(caret.node) : undefined;
  return caret && row ? { caret, row } : undefined;
}

/// The caret in a transcript row at a client point. Over a blank band Chromium snaps to the nearest line, but WebKit (the app's engine) returns the spacer at offset 0, read as the thread's start. So the point is retried inside the mounted row at that height (the last starting above it, else the first), where both engines find the nearest line.
function rowCaretAt(doc: Document, thread: HTMLElement, x: number, y: number): Caret | undefined {
  const caret = caretAt(doc, x, y);
  // Rows are absolutely placed, so order comes from their boxes, not the DOM.
  if (caret && thread.contains(caret.node) && rowOf(caret.node)) return caret;
  let row: { node: HTMLElement; box: DOMRect } | undefined;
  for (const node of thread.querySelectorAll<HTMLElement>(".acpmux-row")) {
    const box = node.getBoundingClientRect();
    if (box.height <= 0) continue;
    const better = !row
      ? true
      : box.top <= y
        ? row.box.top > y || box.top > row.box.top
        : row.box.top > y && box.top < row.box.top;
    if (better) row = { node, box };
  }
  if (!row) return caret;
  const { box } = row;
  const inRow = caretAt(doc, x, Math.min(Math.max(y, box.top + 1), box.bottom - 1));
  return inRow && row.node.contains(inRow.node) ? inRow : caret;
}

/// The gutter geometry now: column from a mounted row (rows sit --cv-inset in), view from the scroller less the bottom stack over its foot.
function measure(scroller: HTMLElement, thread: HTMLElement): GutterGeometry | undefined {
  const row = thread.querySelector<HTMLElement>(".acpmux-row");
  if (!row) return undefined;
  const rowBox = row.getBoundingClientRect();
  const box = scroller.getBoundingClientRect();
  const style = getComputedStyle(scroller);
  const named = Number.parseFloat(style.getPropertyValue("--acpmux-scrollbar-lane"));
  const classic = scroller.offsetWidth - scroller.clientWidth;
  const dock = Number.parseFloat(scroller.style.getPropertyValue("--acpmux-dock-space")) || 0;
  return {
    column: { left: rowBox.left, right: rowBox.right },
    view: { left: box.left, right: box.right, top: box.top, bottom: Math.max(box.top, box.bottom - dock) },
    lane: Math.max(Number.isFinite(named) ? named : DEFAULT_LANE, classic),
  };
}

/// Installs gutter drag-to-select on the transcript's scroller. `thread` holds the rows; selection ends always lie inside it. `onReaderScroll` is told each drag scroll step so the transcript treats it as the reader's scroll (stops following the latest message). `hold` keeps rows mounted that virtualization would unmount (a selection loses an unmounted end): the start row from the first move, both end rows once the button lifts, until the selection clears or leaves. Called at drag start, end and selection release, never per move. `scrollBy` moves the view for an edge scroll step instead of a write to the scroller, for a list whose scroller only its engine writes (list/listEngine.ts). Returns `release` (ends any drag and frees rows; called on chat change) and `remove`, the uninstaller.
export function installGutterSelect(
  scroller: HTMLElement,
  thread: HTMLElement,
  onReaderScroll: () => void = () => {},
  hold: (rows: HeldRow[] | undefined) => void = () => {},
  surface: HTMLElement | null = null,
  scrollBy?: (delta: number) => void,
): { release(): void; remove(): void } {
  const doc = scroller.ownerDocument;
  const win = doc.defaultView ?? window;
  // The floating composer is a sibling overlay of the scroller. Listening on their shared surface lets a blank location strip start the same drag as the spacer, while controls and the composer card keep their own presses.
  const eventSurface = surface ?? scroller;
  type Drag = {
    pointerId: number;
    startX: number;
    startY: number;
    x: number;
    y: number;
    geometry: GutterGeometry;
    /// The press point as a collapsed live Range: if text under it changes mid-drag (streaming markdown), the DOM moves the point but keeps it in range.
    anchor: Range;
    /// The row the press reads in. The start must stay inside it: a removed row moves a live Range's point to the thread, starting the selection elsewhere.
    row: HTMLElement;
    selecting: boolean;
  };
  let drag: Drag | undefined;
  let frame = 0;
  let stopDragVisibility: (() => void) | undefined;
  /// Rows held (`hold`) for the drag or its selection: the start row, and the end row once the button lifts.
  let held: { row: HTMLElement; focus?: HTMLElement } | undefined;
  const inThread = (caret: Caret | undefined): caret is Caret => caret != null && thread.contains(caret.node);
  /// Moves the selection's end to the pointer. False once the start left the transcript (row removed), ending the drag.
  const extend = (current: Drag): boolean => {
    const { startContainer, startOffset } = current.anchor;
    if (!current.row.isConnected || !thread.contains(current.row) || !current.row.contains(startContainer))
      return false;
    const point = clampIntoColumn(current.x, current.y, current.geometry);
    const focus = rowCaretAt(doc, thread, point.x, point.y);
    if (inThread(focus)) doc.getSelection()?.setBaseAndExtent(startContainer, startOffset, focus.node, focus.offset);
    return true;
  };
  const tick = () => {
    frame = 0;
    const current = drag;
    if (!current?.selecting) return;
    if (isPageHidden(doc)) {
      stop();
      return;
    }
    const step = edgeScrollStep(current.y, current.geometry.view);
    const before = scroller.scrollTop;
    if (step !== 0) {
      onReaderScroll();
      if (scrollBy) scrollBy(step);
      else scroller.scrollTop = before + step;
    }
    if (!extend(current)) {
      stop();
      return;
    }
    // A pointer still past an edge keeps scrolling one step per frame until it returns, the view ends, the button lifts or the window blurs.
    if (step !== 0 && scroller.scrollTop !== before) frame = win.requestAnimationFrame(tick);
  };
  /// The view scrolled under a still pointer (wheel or edge scroll), so the caret under it moved.
  const onScroll = () => {
    if (!drag?.selecting) return;
    if (isPageHidden(doc)) {
      stop();
      return;
    }
    if (!frame) frame = win.requestAnimationFrame(tick);
  };
  /// Frees the held rows: selection cleared, moved, or another press began.
  const release = () => {
    doc.removeEventListener("selectionchange", onSelectionChange);
    rowsGone.disconnect();
    if (!held) return;
    held = undefined;
    hold(undefined);
  };
  /// A held end row was removed: the selection's end moved with the DOM somewhere unchosen, so clear it. True when cleared. (Not all browsers send `selectionchange` for that, so `rowsGone` asks too.)
  const clearIfRowGone = (): boolean => {
    if (!held || (held.row.isConnected && (!held.focus || held.focus.isConnected))) return false;
    const selection = doc.getSelection();
    const anchor = selection?.anchorNode;
    if (selection && anchor && thread.contains(anchor)) selection.removeAllRanges();
    release();
    return true;
  };
  /// Watches only the held rows' parents' direct children, from button lift until the selection releases: one two-node check per batch of mounts or removals.
  const rowsGone = new MutationObserver(() => clearIfRowGone());
  function onSelectionChange() {
    if (clearIfRowGone()) return;
    const selection = doc.getSelection();
    const anchor = selection?.anchorNode;
    // Selection cleared, or moved off the drag's rows (e.g. Shift-click): it is the reader's now, and rows return to normal virtualization.
    const focus = selection?.focusNode;
    if (
      !held ||
      !selection ||
      selection.isCollapsed ||
      !anchor ||
      !held.row.contains(anchor) ||
      (held.focus && (!focus || !held.focus.contains(focus)))
    )
      release();
  }
  /// Ends the drag. A selection it made keeps its end rows mounted until `release`.
  const stop = () => {
    const current = drag;
    drag = undefined;
    const selection = doc.getSelection();
    const anchorRow = held?.row;
    if (current?.selecting && anchorRow?.isConnected && selection && !selection.isCollapsed) {
      const focusRow = rowOf(selection.focusNode);
      const distinctFocus = focusRow && focusRow !== anchorRow ? focusRow : undefined;
      held = { row: anchorRow, focus: focusRow };
      const heldRows: HeldRow[] = [];
      const heldAnchor = heldRow(anchorRow);
      if (heldAnchor) heldRows.push(heldAnchor);
      if (distinctFocus) {
        const heldFocus = heldRow(distinctFocus);
        if (heldFocus) heldRows.push(heldFocus);
      }
      hold(heldRows);
      doc.addEventListener("selectionchange", onSelectionChange);
      if (anchorRow.parentNode) rowsGone.observe(anchorRow.parentNode, { childList: true });
      if (distinctFocus?.parentNode && distinctFocus.parentNode !== anchorRow.parentNode) {
        rowsGone.observe(distinctFocus.parentNode, { childList: true });
      }
    } else release();
    if (frame) win.cancelAnimationFrame(frame);
    frame = 0;
    stopDragVisibility?.();
    stopDragVisibility = undefined;
    win.removeEventListener("pointermove", onMove, true);
    win.removeEventListener("pointerup", onUp, true);
    win.removeEventListener("pointercancel", stop, true);
    win.removeEventListener("blur", stop);
    scroller.removeEventListener("scroll", onScroll);
  };
  function onMove(event: PointerEvent) {
    const current = drag;
    if (!current || event.pointerId !== current.pointerId) return;
    // The button came up outside the page; no pointerup arrived.
    if ((event.buttons & 1) === 0) {
      stop();
      return;
    }
    current.x = event.clientX;
    current.y = event.clientY;
    if (!current.selecting) {
      if (!pastThreshold(current.x - current.startX, current.y - current.startY)) return;
      current.selecting = true;
      const start = heldRow(current.row);
      if (start) {
        held = { row: current.row };
        hold([start]);
      }
    }
    event.preventDefault();
    if (!frame) frame = win.requestAnimationFrame(tick);
  }
  function onUp(event: PointerEvent) {
    const current = drag;
    if (current && event.pointerId !== current.pointerId) return;
    if (current?.selecting) {
      current.x = event.clientX;
      current.y = event.clientY;
      extend(current);
    } else if (current) {
      // A plain margin click selects nothing and clears a transcript selection, as in a document. A field's caret (composer) stays.
      const selection = doc.getSelection();
      if (selection?.anchorNode && thread.contains(selection.anchorNode)) selection.removeAllRanges();
    }
    stop();
  }
  const onDown = (event: PointerEvent) => {
    if (
      event.button !== 0 ||
      event.pointerType === "touch" ||
      event.isPrimary === false ||
      event.metaKey ||
      event.ctrlKey ||
      event.altKey ||
      event.shiftKey
    )
      return;
    // Open shadow-root text surfaces own their selection; leave them native, since no range can be synthesized across that boundary.
    if (shadowTextPress(event)) return;
    // A press that only closes an open composer menu does nothing else (menuPressGuard.ts).
    if (swallowsPress(doc)) return;
    // Own only known empty layout boxes, never content or its descendants. Row padding has an explicit hit target, so media and future content need no denylist.
    const target = event.target;
    const directTranscriptTarget = target === scroller || target === thread || target === thread.parentElement;
    const targetElement = target instanceof Element ? target : undefined;
    const rowGapPress = Boolean(
      targetElement?.closest<HTMLElement>("[data-transcript-gap='row']") &&
      thread.contains(targetElement.closest("[data-transcript-gap='row']")),
    );
    // A blank row-room box (e.g. a reply's action row over a status row) counts only when pressed itself, not its controls.
    const blankPress = Boolean(
      targetElement?.getAttribute("data-transcript-gap") === "blank" && thread.contains(targetElement),
    );
    const strip = targetElement?.closest<HTMLElement>(".acpmux-composer-strip");
    const stripPress = Boolean(
      strip &&
      eventSurface.contains(strip) &&
      !targetElement?.closest(INTERACTIVE_TARGETS) &&
      !targetElement?.closest(".acpmux-location-readonly"),
    );
    if (!directTranscriptTarget && !stripPress && !rowGapPress && !blankPress) return;
    const geometry = measure(scroller, thread);
    if (!geometry) return;
    // The spacer band under the last row is transcript even inside the centered column's x range; the bottom stack's child strip is the overlay equivalent.
    const inBottomBand =
      event.clientY >= geometry.view.bottom &&
      event.clientX >= geometry.view.left &&
      event.clientX < geometry.view.right - geometry.lane;
    const sideGutter = inGutter(event.clientX, geometry);
    const inColumn = event.clientX >= geometry.column.left && event.clientX <= geometry.column.right;
    const transcriptGap =
      rowGapPress || blankPress || inBottomBand || stripPress || (directTranscriptTarget && inColumn && !sideGutter);
    if (!sideGutter && !transcriptGap) return;
    if ((rowGapPress || blankPress) && hitsText(doc, thread, event.clientX, event.clientY)) return;
    const point = clampIntoColumn(event.clientX, event.clientY, geometry);
    const resolved = nearestCaretAtPoint(doc, thread, point.x, point.y, geometry.view);
    // A gap with no mounted text clears an existing transcript selection, leaving native background focus alone.
    if (!resolved) {
      stop();
      release();
      const selection = doc.getSelection();
      if (selection?.anchorNode && thread.contains(selection.anchorNode)) selection.removeAllRanges();
      return;
    }
    const { caret, row } = resolved;
    // No native press, since it would select nothing here: focus leaves the composer (or row) for the page, as a native background press does.
    event.preventDefault();
    const active = doc.activeElement;
    if (active instanceof HTMLElement && active !== doc.body) active.blur();
    stop();
    release();
    drag = {
      pointerId: event.pointerId,
      startX: event.clientX,
      startY: event.clientY,
      x: event.clientX,
      y: event.clientY,
      geometry,
      anchor: anchorAt(doc, caret),
      row,
      selecting: false,
    };
    stopDragVisibility?.();
    stopDragVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) stop();
    }, doc);
    win.addEventListener("pointermove", onMove, true);
    win.addEventListener("pointerup", onUp, true);
    win.addEventListener("pointercancel", stop, true);
    win.addEventListener("blur", stop);
    scroller.addEventListener("scroll", onScroll, { passive: true });
  };
  eventSurface.addEventListener("pointerdown", onDown, true);
  /// Ends a drag without extending it and frees every held row.
  const end = () => {
    drag = undefined;
    stop();
    release();
  };
  return {
    release: end,
    remove: () => {
      eventSurface.removeEventListener("pointerdown", onDown, true);
      end();
    },
  };
}

/// A collapsed live Range at `caret`.
function anchorAt(doc: Document, caret: Caret): Range {
  const range = doc.createRange();
  range.setStart(caret.node, caret.offset);
  range.collapse(true);
  return range;
}

/// The transcript row holding `node`.
function rowOf(node: Node | null | undefined): HTMLElement | undefined {
  const element = node instanceof Element ? node : node?.parentElement;
  return element?.closest<HTMLElement>(".acpmux-row") ?? undefined;
}

/// A row to hold: id and index from its own attributes, no row walk.
function heldRow(row: HTMLElement): HeldRow | undefined {
  const index = Number(row.getAttribute("aria-posinset")) - 1;
  const id = row.dataset.rowId;
  return id && index >= 0 ? { id, index } : undefined;
}
