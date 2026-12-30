// The annotation overlay every surface shares (Lucas, 2026-12-03: chat replies, the markdown viewer,
// the diff viewer and the browser behave and look the same): the selection toolbar ("Add to chat")
// over selected text, a numbered marker on each annotation, the hover preview of its comment, and the
// comment editor. A surface says what text it offers and where an annotation's words are now
// (`AnnotationSurface`); a store holds the annotations (`AnnotationOverlayStore`). Drawn on the
// document's body. It reads the DOM only on a selection's end, and, while there are annotations,
// when the page scrolls or a watched element changes size.
import { observeElementResize } from "../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../ui/visibleInterval";
import {
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type CSSProperties,
  memo,
  useMemo,
  type ReactNode,
  type ReactPortal,
  type RefObject,
} from "react";
import { createPortal, flushSync } from "react-dom";
import { Button } from "../ui/Button";
import { Tooltip } from "../ui/Tooltip";
import { Surface } from "../ui/surface/Surface";
import { focusRoute } from "../ui/focusRoute";
import { ViewerIcon as Icon } from "../agent-session/acpmux/icons/ViewerIcon";
import { ArrowUpIcon } from "../agent-session/acpmux/icons/arrowUpIcon";
import { SCROLL_ONLY_THUMB_ATTRIBUTE, installScrollers, unmarkScrolling } from "../scrollers";
import { MAX_ANNOTATION_ATTACHMENTS } from "./attachmentLimits";
import { annotationElementOf, unionOf, visibleRects } from "./annotationAnchor";
import { HALF, previewPlacement, spreadMarkers } from "./markerLayout";
import { coversText, markerSpot, textNear } from "./markerClearance";
import "../ui/glass/composerMaterial.css";
import "./annotations.css";
import "../theme/annotationEditor.css";

const EDITOR_WIDTH = 294;
const FIELD_INSET = 16;
/** The text row: one 24 px line per line typed, 10 above and 10 below (44 for one line), at most 4 lines. */
const EDITOR_LINE = 24;
const EDITOR_COLLAPSED = 44;
const FIELD_VERTICAL_INSET = (EDITOR_COLLAPSED - EDITOR_LINE) / 2;
const EDITOR_MAX_LINES = 4;
/** Edit mode: the text row is 36 tall, the button row 44: 8 above the 28 px buttons, 8 under them (80 in all). */
const EDITOR_FOOTER = 36;
/** The comment's files: a 28 px row of chips, 8 under it (36), between the text and the buttons. */
const EDITOR_FILES = 36;
/** What was refused, under the chips: wrapped words, 16 px a line, up to 5 lines, 8 under. */
const EDITOR_NOTE_LINE = 16;
const EDITOR_NOTE_CHARS = 36;
const EDITOR_NOTE_MAX_LINES = 5;
const EDITOR_NOTE_GAP = 8;
const EDITOR_NOTE_MAX_HEIGHT = EDITOR_NOTE_MAX_LINES * EDITOR_NOTE_LINE + EDITOR_NOTE_GAP;
const estimateNoteHeight = (note: string) =>
  Math.min(EDITOR_NOTE_MAX_LINES, Math.max(1, Math.ceil(note.length / EDITOR_NOTE_CHARS))) * EDITOR_NOTE_LINE +
  EDITOR_NOTE_GAP;
const GAP = 8;
/** The toolbar's height and ring with room to spare: less room than this above the words puts it under them. */
const TOOLBAR_ROOM = 36;
const HIGHLIGHT = "cmux-response-annotation";
const isMac = typeof navigator !== "undefined" && /Mac/.test(navigator.platform);

/** What the overlay needs of an annotation. */
/** `number`: its marker's number, when the store numbers them (else its place in the list). */
export type OverlayAnnotation = {
  id: string;
  annotation?: string;
  number?: number;
  /** Files on the comment (a store with `attach`). */
  attachments?: readonly OverlayAttachment[];
};
/** A file on a comment: an image's bytes or a video's poster for its thumbnail. */
export type OverlayAttachment = {
  id: string;
  name: string;
  kind: string;
  mimeType: string;
  data?: string;
  poster?: string;
  video?: { poster?: string };
};
/** How files reached the annotation editor, so the host can match its dropped/pasted/chosen paths. */
export type AnnotationAttachKind = "choose" | "paste" | "drop";
/** The annotation whose editor is open: `create` just made it (Escape deletes it), `edit` reopened it. */
export type OverlayEditing = { id: string; mode: "create" | "edit" };
export type OverlayDraft<A extends OverlayAnnotation> = {
  annotations: readonly A[];
  editing?: OverlayEditing;
  /** Bumped by a request to focus the open editor's field. */
  focusTick?: number;
};

/** Text the toolbar offers: its box for the toolbar, and what the surface keeps to make it. */
export type OverlayCandidate = { rect: DOMRect };

/** One surface's text: what a selection may annotate and where each annotation's words are now. */
export type AnnotationSurface<A extends OverlayAnnotation, C extends OverlayCandidate> = {
  /** The current selection, when the surface offers it. */
  candidate(doc: Document): C | undefined;
  /** An annotation's words as a range, while the surface shows them. */
  range(doc: Document, annotation: A): Range | undefined;
  /** The band (viewport px) where markers and the editor may show, for text at `node`. */
  clip(doc: Document, node: Node): { top: number; bottom: number };
  /** The editor's sideways bounds for text at `node`. */
  bounds(doc: Document, node: Node): { left: number; right: number };
  /** Elements whose size changes move the words, watched while there are annotations: `root`, each
   *  of its `rows`, and rows mounted into `mounts` (default `root`, any depth when there is no `rows`). */
  watched(doc: Document): Watched;
  /** A press outside the editor here keeps a new annotation with no comment (else it is dropped). */
  keeps(target: Element): boolean;
  /** The element that scrolls the text at `node`. Markers are drawn inside it, so the compositor moves
   *  them with the words while it scrolls and no script runs per frame. Absent: markers are drawn fixed
   *  over the page and placed again on each scroll. */
  scroller?(doc: Document, node: Node): Element | null | undefined;
};

/** Where the annotations live: the chat's draft, or a viewer's copy of it. */
export type AnnotationOverlayStore<A extends OverlayAnnotation, C extends OverlayCandidate> = {
  draft: OverlayDraft<A>;
  add(candidate: C): void;
  setComment(id: string, comment: string): void;
  remove(id: string): void;
  open(editing: OverlayEditing | undefined): void;
  focus(): void;
  /** ⌘Return: sends the annotation alone at once. Absent: ⌘Return saves. */
  send?(annotation: A, comment: string): void;
  /** The editor closed (saved, cancelled, dropped): focus goes back where the surface keeps it. */
  closed?(): void;
  /** Reads `files` onto annotation `id`'s comment; the note to show when some were refused. */
  attach?(id: string, files: File[], kind?: AnnotationAttachKind): Promise<string | undefined>;
  /** Takes file `attachmentId` off annotation `id`'s comment. */
  detach?(id: string, attachmentId: string): void;
};

export type AnnotationLabels = {
  addToChat: string;
  marker(number: number): string;
  note: string;
  placeholder: string;
  send: string;
  comment: string;
  add: string;
  delete: string;
  cancel: string;
  save: string;
  /** The editor's attach button (a store with `attach`). */
  attach?: string;
  /** A file chip's ×. */
  removeAttachment?(name: string): string;
  /** A chip standing for a file still being read. */
  reading?: string;
  /** The Send button's title while a file is still being read. */
  stillReading?: string;
};

type Watched = { root: Element | null; rows?: string; mounts?: Element | null };

/** A marker's place in viewport px when measured; `shown`: its words were in the surface's band then.
 *  `scroller`: the scroller it is drawn in (anchored), where it stays while the scroller scrolls. */
type Placed = {
  id: string;
  number: number;
  x: number;
  y: number;
  selection: DOMRect;
  range: Range;
  shown: boolean;
  scroller?: Element;
  /** The text lines in the row of its words and the one before (measured with the marker, never walked in render). */
  near: DOMRect[];
  /** Anchored: the viewport place of the scroller's content origin when measured (its layer's 0, 0). */
  origin?: { x: number; y: number };
};

/** Whether a scroller lays its children out in flow (block): if it is not already a containing block,
 *  its layer is a zero-size positioned float at its content's top left. A flex or grid scroller would
 *  take that as an item (a gap), so it is made the layer's containing block instead (`ANCHOR_ATTR`). */
const FLEX_OR_GRID_RE = /flex|grid/;
const CONTAIN_BLOCK_RE = /strict|content|layout|paint/;
const EMPTY_ELEMENTS: Element[] = [];
const EMPTY_NODES: readonly ReactNode[] = [];

function isInFlow(style: CSSStyleDeclaration): boolean {
  return !FLEX_OR_GRID_RE.test(style.display);
}

/** Whether `style` already establishes a containing block for `position: absolute` children. */
function isContainingBlock(style: CSSStyleDeclaration): boolean {
  return (
    style.position !== "static" ||
    CONTAIN_BLOCK_RE.test(style.contain ?? "") ||
    Boolean(style.transform && style.transform !== "none")
  );
}

/** Whether a scroller's anchored layer uses the zero-size float (`data-flow`) inserted at its start.
 *  Scrollers that are already containing blocks (like `.acpmux-scroll` with `contain: strict`) append
 *  the layer last as `position: absolute`, so it paints and hit-tests after all scrolled content. */
function usesFlowLayer(style: CSSStyleDeclaration | undefined, scroller: Element): boolean {
  return Boolean(style && !scroller.hasAttribute(ANCHOR_ATTR) && !isContainingBlock(style) && isInFlow(style));
}

/** The viewport place of a scroller's layer origin: its content's top left (the padding edge when it is
 *  its containing block), scrolled with it. */
function layerOrigin(doc: Document, scroller: Element, existingBox?: DOMRect): { x: number; y: number } {
  const box = existingBox ?? scroller.getBoundingClientRect();
  const style = doc.defaultView?.getComputedStyle?.(scroller);
  const inFlow = usesFlowLayer(style, scroller);
  return {
    x: box.left + scroller.clientLeft - scroller.scrollLeft + (inFlow ? Number.parseFloat(style!.paddingLeft) || 0 : 0),
    y: box.top + scroller.clientTop - scroller.scrollTop + (inFlow ? Number.parseFloat(style!.paddingTop) || 0 : 0),
  };
}

/** Marks a scroller made the containing block of its marker layer (annotations.css: position: relative). */
export const ANCHOR_ATTR = "data-cv-annotation-anchor";

/** The element markers, the toolbar and the open editor are drawn in, so the browser moves them with
 *  their words and no script runs per scrolled frame (Leo, 2026-12-12: "bro why is the design a
 *  listener? dont do taht"): the words' scroller, or the page's body when the surface names none. One
 *  that is static, uncontained and untransformed is made its absolute children's containing block
 *  (`ANCHOR_ATTR`): position: relative with no offsets moves nothing itself. There is no fixed fallback
 *  placed again on scroll. */
function anchorable(
  doc: Document,
  scroller: Element | null | undefined,
  pendingAnchors?: Set<Element>,
): Element | undefined {
  const box = scroller ?? doc.body;
  if (!box) return undefined;
  const style = doc.defaultView?.getComputedStyle?.(box);
  if (!style || box.hasAttribute(ANCHOR_ATTR)) return box;
  if (isContainingBlock(style)) return box;
  // A static, uncontained block scroller is not mutated: its layer is a zero-size float (`data-flow`),
  // so no descendant of the page's changes its containing block.
  if (isInFlow(style)) return box;
  if (pendingAnchors) pendingAnchors.add(box);
  else box.setAttribute(ANCHOR_ATTR, "");
  return box;
}

function readPlacedMarkers<A extends OverlayAnnotation>(
  doc: Document,
  annotations: readonly A[],
  surface: AnnotationSurface<A, OverlayCandidate>,
): { placed: Placed[] & { fixed?: boolean }; anchorsToMark: Set<Element> } {
  const view = doc.defaultView;
  const width = view?.innerWidth ?? 0;
  const out: Placed[] & { fixed?: boolean } = [];
  const anchorsToMark = new Set<Element>();
  const scrollers = new Map<Element, { box: DOMRect; origin: { x: number; y: number } }>();
  const rows = surface.watched(doc).rows;
  for (let index = 0; index < annotations.length; index += 1) {
    const annotation = annotations[index]!;
    const range = surface.range(doc, annotation);
    if (!range) continue;
    const rects = visibleRects(range);
    if (!rects.length) continue;
    const clip = surface.clip(doc, range.startContainer);
    const scroller = anchorable(doc, surface.scroller?.(doc, range.startContainer), anchorsToMark);
    // An anchored marker is kept out of view too: the scroller brings it in with its words, unmeasured.
    if (!scroller) continue;
    let inBand = false;
    let minTop = Infinity;
    let maxRight = -Infinity;
    for (let i = 0; i < rects.length; i += 1) {
      const rect = rects[i]!;
      if (!inBand && rect.bottom > clip.top && rect.top < clip.bottom) inBand = true;
      if (rect.top < minTop) minTop = rect.top;
      if (rect.right > maxRight) maxRight = rect.right;
    }
    const top = minTop - HALF;
    let metrics = scrollers.get(scroller);
    if (!metrics) {
      const box = scroller.getBoundingClientRect();
      metrics = { box, origin: layerOrigin(doc, scroller, box) };
      scrollers.set(scroller, metrics);
    }
    const right = Math.min(width, metrics.box.left + scroller.clientLeft + scroller.clientWidth);
    const end = Math.min(right - HALF, maxRight);
    const near = textNear(range, scroller, rows);
    const spot = markerSpot(near, rects, end, right - HALF);
    const shown = inBand && top >= clip.top && top <= clip.bottom;
    out.push({
      id: annotation.id,
      number: annotation.number ?? index + 1,
      x: spot.x,
      y: spot.y,
      selection: unionOf(rects),
      range,
      shown,
      scroller,
      near,
      origin: metrics.origin,
    });
  }
  spreadMarkers(out, width);
  return { placed: out, anchorsToMark };
}

function placeMarkers<A extends OverlayAnnotation>(
  doc: Document,
  annotations: readonly A[],
  surface: AnnotationSurface<A, OverlayCandidate>,
): Placed[] & { fixed?: boolean } {
  const { placed, anchorsToMark } = readPlacedMarkers(doc, annotations, surface);
  for (const box of anchorsToMark) box.setAttribute(ANCHOR_ATTR, "");
  return placed;
}

/** A scroller's marker layer: absolute at its content's top left, so its markers scroll with the words.
 *  `scrollers` keeps its identity while the set stays the same (useScrollerSet), so layers are made only
 *  when a scroller comes or goes. */
function useScrollerLayers(doc: Document, scrollers: readonly Element[]): Map<Element, HTMLElement> {
  const [layers, setLayers] = useState(() => new Map<Element, HTMLElement>());
  // A scroller's layer is kept while it stays in the set, so a toolbar coming or going (a scroller added
  // or dropped) does not remake the layers of the markers already drawn.
  const kept = useRef(new Map<Element, HTMLElement>());
  useLayoutEffect(() => {
    if (scrollers.length === 0 && kept.current.size === 0) return;
    const made = new Map<Element, HTMLElement>();
    const toCreate: { scroller: Element; prev: HTMLElement | undefined; flow: boolean }[] = [];
    // Read computed styles for every new scroller before mutating the DOM (no layout thrash in loop).
    for (let i = 0; i < scrollers.length; i += 1) {
      const scroller = scrollers[i]!;
      const prev = kept.current.get(scroller);
      if (prev && prev.parentNode === scroller && prev.ownerDocument === doc) {
        made.set(scroller, prev);
      } else {
        const style = doc.defaultView?.getComputedStyle?.(scroller);
        toCreate.push({ scroller, prev, flow: usesFlowLayer(style, scroller) });
      }
    }
    for (let i = 0; i < toCreate.length; i += 1) {
      const { scroller, prev, flow } = toCreate[i]!;
      prev?.remove();
      const layer = doc.createElement("div");
      layer.className = "cv-annotation-layer cv-annotation-markers cv-annotation-markers--anchored";
      if (flow) {
        layer.dataset.flow = "";
        scroller.insertBefore(layer, scroller.firstChild);
      } else {
        scroller.appendChild(layer);
      }
      made.set(scroller, layer);
    }
    for (const [scroller, layer] of kept.current) if (made.get(scroller) !== layer) layer.remove();
    if (toCreate.length === 0 && made.size === kept.current.size) return;
    kept.current = made;
    setLayers(made);
  }, [doc, scrollers]);
  useLayoutEffect(
    () => () => {
      for (const layer of kept.current.values()) layer.remove();
      kept.current = new Map();
    },
    [],
  );
  return layers;
}

/** The scrollers markers (and a shown toolbar) are anchored in, the same array while the set stays the same. */
function useScrollerSet(placed: readonly Placed[], toolbar?: Element, editor?: Element): Element[] {
  const last = useRef<Element[]>(EMPTY_ELEMENTS);
  if (placed.length === 0 && !toolbar && !editor) {
    if (last.current.length > 0) last.current = EMPTY_ELEMENTS;
    return last.current;
  }
  const next: Element[] = [];
  let seen: Set<Element> | undefined;
  const add = (scroller: Element | undefined) => {
    if (!scroller) return;
    if (seen) {
      if (seen.has(scroller)) return;
      seen.add(scroller);
      next.push(scroller);
      return;
    }
    for (let i = 0; i < next.length; i += 1) {
      if (next[i] === scroller) return;
    }
    next.push(scroller);
    if (next.length >= 8) seen = new Set(next);
  };
  for (let i = 0; i < placed.length; i += 1) add(placed[i]!.scroller);
  add(toolbar);
  add(editor);
  const prev = last.current;
  if (next.length === prev.length) {
    let same = true;
    for (let i = 0; i < next.length; i += 1) {
      if (next[i] !== prev[i]) {
        same = false;
        break;
      }
    }
    if (same) return prev;
  }
  last.current = next;
  return next;
}

/** Updates marker placement when the page resizes or mounts or resizes watched rows. ResizeObserver
 *  notifications run two-phase (pure DOM reads in Phase 1, synchronous commit in Phase 2 before paint)
 *  and defer hidden-tab work until the page becomes visible again. Never on scroll: what it places
 *  rides its scroller (`anchorable`). */
function useSurfaceChanges(
  doc: Document,
  active: boolean,
  watched: () => Watched,
  prepare: (fromObserver: boolean) => (() => void) | undefined,
) {
  const latest = useRef({ prepare, watched });
  useLayoutEffect(() => {
    latest.current = { prepare, watched };
  });
  useEffect(() => {
    if (!active) return;
    const view = doc.defaultView as (Window & typeof globalThis) | null;
    if (!view) return;
    let live = true;
    let frame = 0;
    let pending = isPageHidden(doc);
    let observing = false;
    const cancelFrame = () => {
      if (frame) {
        view.cancelAnimationFrame(frame);
        frame = 0;
      }
    };
    const runNow = () => {
      if (!live) return;
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      pending = false;
      latest.current.prepare(false)?.();
    };
    const schedule = () => {
      if (!live) return;
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      pending = false;
      if (frame) return;
      frame = view.requestAnimationFrame(() => {
        frame = 0;
        runNow();
      });
    };
    const onResize = (): (() => void) | undefined => {
      if (!live) return;
      if (isPageHidden(doc)) {
        pending = true;
        cancelFrame();
        return;
      }
      pending = false;
      cancelFrame();
      const commit = latest.current.prepare(true);
      if (!commit) return;
      const apply = () => {
        if (!live) return;
        commit();
      };
      return observing ? () => flushSync(apply) : apply;
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        if (frame) {
          pending = true;
          cancelFrame();
        }
        return;
      }
      if (pending) {
        pending = false;
        runNow();
      }
    }, doc);
    view.addEventListener("resize", schedule, { passive: true });
    // The watched elements, from when the surface has its root (a page can mount it later).
    const watch = (root: Element, rows: string | undefined, mountPoint: Element | null | undefined) => {
      const seen = new Map<Element, () => void>();
      const isLayer = (node: Node) => node instanceof view.Element && node.classList.contains("cv-annotation-layer");
      const unobserveElement = (element: Element) => {
        const stop = seen.get(element);
        if (!stop) return;
        seen.delete(element);
        stop();
      };
      const observeElement = (element: Element) => {
        if (seen.has(element)) return;
        seen.set(element, observeElementResize(element, onResize));
      };
      const watchRows = (records?: MutationRecord[]) => {
        if (!view.ResizeObserver) return;
        if (records && records.length > 0) {
          let onlyLayers = true;
          for (let r = 0; r < records.length; r += 1) {
            const record = records[r]!;
            const added = record.addedNodes;
            for (let i = 0; i < added.length; i += 1) {
              if (!isLayer(added[i]!)) {
                onlyLayers = false;
                break;
              }
            }
            if (!onlyLayers) break;
            const removed = record.removedNodes;
            for (let i = 0; i < removed.length; i += 1) {
              if (!isLayer(removed[i]!)) {
                onlyLayers = false;
                break;
              }
            }
            if (!onlyLayers) break;
          }
          if (onlyLayers) return;
        }
        // A row the page let go of is no longer watched (nor held).
        if (records) {
          for (let r = 0; r < records.length; r += 1) {
            const removed = records[r]!.removedNodes;
            for (let i = 0; i < removed.length; i += 1) {
              const node = removed[i]!;
              if (!(node instanceof view.Element)) continue;
              unobserveElement(node);
              if (rows) {
                const nested = node.querySelectorAll(rows);
                for (let j = 0; j < nested.length; j += 1) unobserveElement(nested[j]!);
              }
            }
          }
        }
        const wasObserving = observing;
        observing = false;
        try {
          observeElement(root);
          if (rows) {
            const currentRows = root.querySelectorAll(rows);
            for (let i = 0; i < currentRows.length; i += 1) observeElement(currentRows[i]!);
          }
        } finally {
          observing = wasObserving;
        }
        if (records?.length) schedule();
      };
      watchRows();
      const mounts = view.MutationObserver ? new view.MutationObserver(watchRows) : undefined;
      mounts?.observe(mountPoint ?? root, { childList: true, subtree: !rows });
      return () => {
        for (const stop of seen.values()) stop();
        seen.clear();
        mounts?.disconnect();
      };
    };
    let unwatch: (() => void) | undefined;
    let waiting: MutationObserver | undefined;
    const start = (fromMutation: boolean) => {
      const { root, rows, mounts } = latest.current.watched();
      if (!root) return false;
      waiting?.disconnect();
      waiting = undefined;
      unwatch = watch(root, rows, mounts);
      if (fromMutation) schedule();
      return true;
    };
    if (!start(false) && view.MutationObserver && doc.body) {
      waiting = new view.MutationObserver(() => void start(true));
      waiting.observe(doc.body, { childList: true, subtree: true });
    }
    observing = true;
    return () => {
      live = false;
      cancelFrame();
      stopVisibility();
      view.removeEventListener("resize", schedule);
      waiting?.disconnect();
      unwatch?.();
    };
  }, [doc, active]);
}

/** The selection toolbar's candidate, with the scroller it rides when it can (as markers do). */
type ToolbarPlace<C extends OverlayCandidate> = {
  candidate: C;
  /** The scroller of the selected words, the toolbar drawn inside it: the compositor moves it with them. */
  scroller?: Element;
  /** Anchored: the scroller's box and its content origin in viewport px when read. */
  box?: { left: number; top: number; right: number };
  origin?: { x: number; y: number };
};

/** The selection toolbar's candidate: set when a selection ends on offered text, cleared on a press. */
function useSelectionCandidate<C extends OverlayCandidate>(
  doc: Document,
  enabled: boolean,
  read: (doc: Document) => C | undefined,
  scrollerOf?: (doc: Document, node: Node) => Element | null | undefined,
  clipOf?: (doc: Document, node: Node) => { top: number; bottom: number },
): [ToolbarPlace<C> | undefined, () => void] {
  const [shown, setShown] = useState<ToolbarPlace<C>>();
  const latest = useRef({ read, scrollerOf, clipOf });
  useLayoutEffect(() => {
    latest.current = { read, scrollerOf, clipOf };
  });
  if (!enabled && shown !== undefined) setShown(undefined);
  useEffect(() => {
    if (!enabled) return;
    const view = doc.defaultView;
    if (!view) return;
    let down = false;
    let frame = 0;
    let pending = false;
    const isToolbarTarget = (target: EventTarget | null) =>
      Boolean(annotationElementOf(target as Node | null)?.closest(".cv-annotation-toolbar"));
    const update = () => {
      frame = 0;
      if (down) return;
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      pending = false;
      const candidate = latest.current.read(doc);
      if (!candidate) return setShown(undefined);
      const selection = doc.getSelection();
      const anchorNode = selection?.anchorNode ?? null;
      const focusNode = selection?.focusNode ?? null;
      const resolvedScroller =
        (anchorNode ? latest.current.scrollerOf?.(doc, anchorNode) : undefined) ??
        (focusNode ? latest.current.scrollerOf?.(doc, focusNode) : undefined);
      // Drawn in the words' scroller (or the body): it rides the scroll, nothing reads it per frame.
      const scroller = anchorable(doc, resolvedScroller);
      if (!scroller) return setShown({ candidate });
      const box = scroller.getBoundingClientRect();
      const left = box.left + scroller.clientLeft;
      const rawTop = box.top + scroller.clientTop;
      const clipNode = anchorNode ?? focusNode;
      const clipTop = clipNode && latest.current.clipOf ? latest.current.clipOf(doc, clipNode).top : rawTop;
      setShown({
        candidate,
        scroller,
        box: { left, top: Math.max(rawTop, clipTop), right: left + scroller.clientWidth },
        origin: layerOrigin(doc, scroller),
      });
    };
    const schedule = () => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      pending = false;
      if (!frame) frame = view.requestAnimationFrame(update);
    };
    const pointerDown = (event: PointerEvent) => {
      // A right-click (or ⌃-click on a Mac) keeps the toolbar: it opens the selection's menu.
      if (event.button !== 0 || (isMac && event.ctrlKey)) return;
      if (isToolbarTarget(event.target)) return;
      down = true;
      setShown(undefined);
    };
    const endPointer = (event: Event) => {
      // Do not re-read/race while the user is completing a click on the toolbar itself.
      if (!down && isToolbarTarget(event.target)) return;
      down = false;
      schedule();
    };
    const onBlur = () => {
      if (!down) return;
      down = false;
      schedule();
    };
    doc.addEventListener("pointerdown", pointerDown, true);
    doc.addEventListener("pointerup", endPointer, true);
    doc.addEventListener("pointercancel", endPointer, true);
    view.addEventListener("pointerup", endPointer, true);
    view.addEventListener("pointercancel", endPointer, true);
    view.addEventListener("mouseup", endPointer, true);
    view.addEventListener("blur", onBlur);
    doc.addEventListener("keyup", schedule);
    doc.addEventListener("dblclick", schedule);
    doc.addEventListener("selectionchange", schedule);
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        if (frame) {
          pending = true;
          view.cancelAnimationFrame(frame);
          frame = 0;
        }
        return;
      }
      if (pending) {
        pending = false;
        update();
      }
    }, doc);
    view.addEventListener("resize", schedule, { passive: true });
    return () => {
      stopVisibility();
      if (frame) view.cancelAnimationFrame(frame);
      doc.removeEventListener("pointerdown", pointerDown, true);
      doc.removeEventListener("pointerup", endPointer, true);
      doc.removeEventListener("pointercancel", endPointer, true);
      view.removeEventListener("pointerup", endPointer, true);
      view.removeEventListener("pointercancel", endPointer, true);
      view.removeEventListener("mouseup", endPointer, true);
      view.removeEventListener("blur", onBlur);
      doc.removeEventListener("keyup", schedule);
      doc.removeEventListener("dblclick", schedule);
      doc.removeEventListener("selectionchange", schedule);
      view.removeEventListener("resize", schedule);
    };
  }, [doc, enabled]);
  return [shown, () => setShown(undefined)];
}

/** The open editor's text, marked as the browser marks a find (CSS Custom Highlight API). */
function useHighlight(range: Range | undefined) {
  useEffect(() => {
    const registry = (globalThis.CSS as unknown as { highlights?: Map<string, unknown> } | undefined)?.highlights;
    const Highlight = (globalThis as unknown as { Highlight?: new (...ranges: Range[]) => unknown }).Highlight;
    if (!registry || !Highlight || !range) return;
    registry.set(HIGHLIGHT, new Highlight(range));
    return () => void registry.delete(HIGHLIGHT);
  }, [range]);
}

/** A marker's comment on hover: centred on the marker at its own width, measured before it paints. */
function CommentPreview({
  marker,
  width,
  comment,
  origin,
}: {
  marker: { x: number; y: number };
  width: number;
  comment: string;
  /** Drawn in a scroller's layer: the layer's viewport origin, taken off the viewport place. */
  origin?: { x: number; y: number };
}) {
  const ref = useRef<HTMLDivElement>(null);
  const [shown, setShown] = useState<number | undefined>(undefined);
  useLayoutEffect(() => {
    const own = ref.current?.offsetWidth;
    if (own !== undefined && own !== shown) setShown(own);
  }, [comment, width, shown]);
  const place = previewPlacement(marker, width, EDITOR_WIDTH, shown ?? 0);
  return (
    <Surface
      ref={ref}
      role="tooltip"
      className="cv-annotation-preview"
      style={{
        ...place,
        left: place.left - (origin?.x ?? 0),
        top: place.top - (origin?.y ?? 0),
        visibility: shown === undefined ? "hidden" : undefined,
      }}
    >
      {comment}
    </Surface>
  );
}

export function AnnotationOverlay<A extends OverlayAnnotation, C extends OverlayCandidate>({
  doc = document,
  enabled,
  surface,
  store,
  labels,
}: {
  doc?: Document;
  enabled: boolean;
  surface: AnnotationSurface<A, C>;
  store: AnnotationOverlayStore<A, C>;
  labels: AnnotationLabels;
}) {
  const draft = store.draft;
  const [shownToolbar, dismissToolbar] = useSelectionCandidate(
    doc,
    enabled,
    surface.candidate,
    surface.scroller,
    surface.clip,
  );
  const candidate = shownToolbar?.candidate;
  const [placed, setPlaced] = useState<Placed[] & { fixed?: boolean }>([]);
  const [hovered, setHovered] = useState<string>();
  const [lastPlace, setLastPlace] = useState<Placed>();
  const annotations = draft.annotations;
  const preparePlace = (fromObserver: boolean): (() => void) | undefined => {
    const typedSurface = surface as AnnotationSurface<A, OverlayCandidate>;
    const { placed: next, anchorsToMark } = readPlacedMarkers(doc, annotations, typedSurface);
    if (fromObserver && next.length === 0) {
      const root = typedSurface.watched(doc).root;
      if (root) {
        const rect = root.getBoundingClientRect();
        if (rect.width <= 0 && rect.height <= 0) return undefined;
      }
    }
    return () => {
      for (const box of anchorsToMark) box.setAttribute(ANCHOR_ATTR, "");
      setPlaced(next);
    };
  };
  const editing = draft.editing;
  // The open editor rides its words' scroller as their marker does (Leo, 2026-12-12: "please fix the
  // annotation text box so that it ALSO has the fix for following the scroll like the annotation
  // number does"): drawn in the marker's layer, so the compositor moves it and no script runs per
  // scrolled frame. Every surface has a layer (`anchorable`: the body when it names no scroller). Its scroller's
  // layer is kept while it is open, also while its row is out of the list (a long chat's rows are
  // virtual): the editor stays in the same parent, so it is never mounted again and keeps its words.
  const editingMarker = editing ? placed.find((marker) => marker.id === editing.id) : undefined;
  const editorScrollerKept = useRef<{ id: string; scroller: Element } | undefined>(undefined);
  const editorScroller =
    editingMarker?.scroller ??
    (editing && editorScrollerKept.current?.id === editing.id ? editorScrollerKept.current.scroller : undefined);
  useLayoutEffect(() => {
    editorScrollerKept.current = editing && editorScroller ? { id: editing.id, scroller: editorScroller } : undefined;
  }, [editing, editorScroller]);
  const layers = useScrollerLayers(doc, useScrollerSet(placed, shownToolbar?.scroller, editorScroller));
  // The scrollers made containing blocks (`anchorable`) are given back as the overlay goes.
  useEffect(
    () => () => {
      const boxes = doc.querySelectorAll(`[${ANCHOR_ATTR}]`);
      for (let i = 0; i < boxes.length; i += 1) boxes[i]!.removeAttribute(ANCHOR_ATTR);
    },
    [doc],
  );
  const editorLayer = editorScroller ? layers.get(editorScroller) : undefined;
  // Markers, toolbar and editor ride their scroller: no script runs per scrolled frame.
  useSurfaceChanges(doc, annotations.length > 0, () => surface.watched(doc), preparePlace);
  useLayoutEffect(() => {
    setPlaced(
      annotations.length ? placeMarkers(doc, annotations, surface as AnnotationSurface<A, OverlayCandidate>) : [],
    );
  }, [doc, annotations, surface]);
  // The editor stays mounted (its words kept) while its text scrolls out of view: hidden at its last
  // place until the text shows again. An anchored one is placed while its words are drawn, shown or
  // not: the scroller clips it, and no scroll measures it again.
  const shownPlace = editingMarker && (editingMarker.shown || editingMarker.scroller) ? editingMarker : undefined;
  useLayoutEffect(() => {
    if (shownPlace) setLastPlace(shownPlace);
  }, [shownPlace]);

  if (!enabled) return null;
  const view = doc.defaultView;
  const width = view?.innerWidth ?? 0;
  let annotationsById: Map<string, A> | undefined;
  if (annotations.length > 0) {
    annotationsById = new Map();
    for (let i = 0; i < annotations.length; i += 1) {
      const item = annotations[i]!;
      annotationsById.set(item.id, item);
    }
  }
  const keptPlace = lastPlace !== undefined && editing !== undefined && lastPlace.id === editing.id;
  const editingPlaced = shownPlace ?? (keptPlace ? lastPlace : undefined);
  const editingAnnotation = editing ? annotationsById?.get(editing.id) : undefined;

  const add = () => {
    if (!candidate) return;
    store.add(candidate);
    doc.getSelection()?.removeAllRanges();
    dismissToolbar();
  };

  // Anchored in the scroller of its words (Leo, 2026-12-10: "the post-highlight Add to chat thing it
  // needs to also follow"): placed once in the scroller's content, so it moves with the selection and
  // no script runs per scrolled frame. Fixed over the page (and placed again on scroll) otherwise.
  const toolbarLayer = shownToolbar?.scroller ? layers.get(shownToolbar.scroller) : undefined;
  // When the toolbar targets a scroller layer that is about to mount in the synchronous useLayoutEffect,
  // wait for that layer instead of briefly mounting fixed in doc.body and remounting one frame later.
  const waitingForToolbarLayer = Boolean(shownToolbar?.scroller && !toolbarLayer);
  const toolbar =
    candidate && !waitingForToolbarLayer
      ? (() => {
          const anchored = toolbarLayer ? shownToolbar : undefined;
          const origin = anchored?.origin ?? { x: 0, y: 0 };
          const box = anchored?.box ?? { left: 0, top: 0, right: width };
          const left = candidate.rect.left + candidate.rect.width / 2;
          // With no room above the words inside the visible band, place the toolbar cleanly below them.
          const below = candidate.rect.top - GAP - TOOLBAR_ROOM < box.top;
          const top = below ? candidate.rect.bottom + GAP : candidate.rect.top - GAP;
          const style: CSSProperties = {
            left: left - origin.x,
            top: top - origin.y,
            maxWidth: box.right - box.left - 16,
            transform: `translateX(clamp(${box.left + GAP - left}px, -50%, calc(${box.right - GAP - left}px - 100%)))${below ? "" : " translateY(-100%)"}`,
          };
          return (
            <div
              className={`cv-annotation-toolbar-anchor${anchored ? " cv-annotation-toolbar-anchor--anchored" : ""}`}
              style={style}
            >
              {/* The press keeps the selection: the toolbar reads it on click. */}
              <Surface role="popover" className="cv-annotation-toolbar" onMouseDown={(event) => event.preventDefault()}>
                <Button bare className="cv-annotation-toolbar__button" onClick={add}>
                  {labels.addToChat}
                </Button>
              </Surface>
            </div>
          );
        })()
      : null;

  const originOf = (marker: Placed) => (marker.scroller && layers.get(marker.scroller) ? marker.origin : undefined);
  const markerButton = (marker: Placed) => {
    const annotation = annotationsById?.get(marker.id);
    const selected = editing?.id === marker.id || hovered === marker.id;
    const origin = originOf(marker);
    return (
      <Button
        bare
        key={marker.id}
        className="cv-annotation-marker"
        data-annotation-id={marker.id}
        data-selected={selected ? "" : undefined}
        aria-label={labels.marker(marker.number)}
        style={{ left: marker.x - (origin?.x ?? 0), top: marker.y - (origin?.y ?? 0) }}
        onPointerEnter={() => setHovered(marker.id)}
        onPointerLeave={() => setHovered((current) => (current === marker.id ? undefined : current))}
        onMouseDown={(event) => event.preventDefault()}
        onClick={() => {
          // focus-route: store.focus only asks the open editor to refocus; the editor moves the keyboard through focusRoute.
          if (editing?.id === marker.id) store.focus();
          else if (annotation) store.open({ id: marker.id, mode: "edit" });
        }}
      >
        <span className="cv-annotation-marker__bubble">{marker.number}</span>
      </Button>
    );
  };
  const previewOf = (marker: Placed) => {
    if (hovered !== marker.id || hovered === editing?.id) return null;
    const comment = annotationsById?.get(hovered)?.annotation;
    if (!comment) return null;
    return (
      <CommentPreview
        key={`preview-${marker.id}`}
        marker={marker}
        width={width}
        comment={comment}
        origin={originOf(marker)}
      />
    );
  };
  const fixedNodes: ReactNode[] = [];
  let anchoredByScroller: Map<Element, ReactNode[]> | undefined;
  for (let i = 0; i < placed.length; i += 1) {
    const marker = placed[i]!;
    const scroller = marker.scroller;
    let bucket: ReactNode[];
    if (scroller && layers.has(scroller)) {
      if (!anchoredByScroller) anchoredByScroller = new Map();
      let existing = anchoredByScroller.get(scroller);
      if (!existing) {
        existing = [];
        anchoredByScroller.set(scroller, existing);
      }
      bucket = existing;
    } else {
      bucket = fixedNodes;
    }
    bucket.push(markerButton(marker));
    const preview = previewOf(marker);
    if (preview) bucket.push(preview);
  }
  const anchored: ReactPortal[] = [];
  for (const [scroller, layer] of layers) {
    anchored.push(createPortal(anchoredByScroller?.get(scroller) ?? EMPTY_NODES, layer));
  }

  return createPortal(
    <div className="cv-annotation-layer">
      {anchored}
      <div className="cv-annotation-markers">{fixedNodes}</div>
      {editing && editingAnnotation && editingPlaced
        ? (() => {
            const editor = (
              <AnnotationEditor
                key={editing.id}
                store={store}
                surface={surface}
                focusTick={draft.focusTick}
                annotation={editingAnnotation}
                mode={editing.mode}
                marker={editingPlaced}
                hidden={!shownPlace}
                origin={editorLayer ? editingPlaced.origin : undefined}
                doc={doc}
                labels={labels}
              />
            );
            return editorLayer && editingPlaced.origin ? createPortal(editor, editorLayer, editing.id) : editor;
          })()
        : null}
      {toolbarLayer ? createPortal(toolbar, toolbarLayer) : toolbar}
    </div>,
    doc.body,
  );
}

function AnnotationEditor<A extends OverlayAnnotation, C extends OverlayCandidate>({
  store,
  surface,
  focusTick,
  annotation,
  mode,
  marker,
  hidden,
  origin,
  doc,
  labels,
}: {
  store: AnnotationOverlayStore<A, C>;
  surface: AnnotationSurface<A, C>;
  focusTick: number | undefined;
  annotation: A;
  mode: "create" | "edit";
  marker: Placed;
  hidden: boolean;
  /** Drawn in its words' scroller layer: the layer's viewport origin when measured. */
  origin?: { x: number; y: number };
  doc: Document;
  labels: AnnotationLabels;
}) {
  const [value, setValue] = useState(annotation.annotation ?? "");
  const [commandHeld, setCommandHeld] = useState(false);
  const [lines, setLines] = useState(1);
  const [linePx, setLinePx] = useState(EDITOR_LINE);
  const multiline = lines > 1;
  const overflowing = lines > EDITOR_MAX_LINES;
  const field = useRef<HTMLTextAreaElement>(null);
  const frame = useRef<HTMLDivElement>(null);
  // The words as typed, for handlers bound before the next draw.
  const valueRef = useRef(value);
  useHighlight(hidden ? undefined : marker.range);

  const attaches = Boolean(store.attach);
  const files = annotation.attachments ?? [];
  const [reading, setReading] = useState(0);
  const [note, setNote] = useState<string>();
  const [measuredNoteHeight, setMeasuredNoteHeight] = useState<number>();
  const noteRef = useRef<HTMLOutputElement>(null);
  const chooser = useRef<HTMLInputElement>(null);
  const mounted = useRef(true);
  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
    };
  }, []);
  useLayoutEffect(() => {
    if (!note) {
      setMeasuredNoteHeight(undefined);
      return;
    }
    const measured = noteRef.current?.scrollHeight ?? 0;
    setMeasuredNoteHeight(measured > 0 ? Math.min(EDITOR_NOTE_MAX_HEIGHT, measured + EDITOR_NOTE_GAP) : undefined);
  }, [note]);
  const chipsRow = files.length > 0 || reading > 0 ? EDITOR_FILES : 0;
  const noteRow = note ? (measuredNoteHeight ?? estimateNoteHeight(note)) : 0;
  const filesRow = chipsRow + noteRow;
  const footer = (mode === "edit" ? EDITOR_FOOTER : 0) + filesRow;
  const visibleLines = Math.min(lines, EDITOR_MAX_LINES);
  const fieldHeight = visibleLines * linePx;
  const bodyHeight = Math.round(fieldHeight + 2 * FIELD_VERTICAL_INSET);
  const height = bodyHeight + footer;
  // Files picked, pasted or dropped on the editor go on this comment, never the composer's prompt.
  const attach = (list: File[], kind: AnnotationAttachKind) => {
    if (!store.attach || !list.length) return;
    frame.current?.setAttribute("data-resize-ready", "");
    setNote(undefined);
    setReading((count) => count + list.length);
    void store
      .attach(annotation.id, list, kind)
      .catch(() => undefined)
      .then((refused) => {
        if (!mounted.current) return;
        setReading((count) => Math.max(0, count - list.length));
        setNote(refused);
      });
  };
  const attachRef = useRef(attach);
  attachRef.current = attach;
  // A file drag over the editor is its own: the composer's drop overlay (document listeners) never
  // sees it, so a drop here never lands in the prompt too.
  useEffect(() => {
    const node = frame.current;
    if (!node || !attaches) return;
    const hasFiles = (event: DragEvent) => {
      const transfer = event.dataTransfer;
      if (!transfer) return false;
      if (transfer.files && transfer.files.length > 0) return true;
      const types = transfer.types;
      if (types) {
        for (let i = 0; i < types.length; i += 1) {
          if (types[i] === "Files") return true;
        }
      }
      return false;
    };
    const own = (event: DragEvent) => {
      if (!hasFiles(event)) return;
      event.preventDefault();
      event.stopPropagation();
    };
    const drop = (event: DragEvent) => {
      if (!hasFiles(event)) return;
      own(event);
      const dropped = extractTransferFiles(event.dataTransfer);
      // Clear any active composer drop overlay that armed while dragging across the pane.
      doc.dispatchEvent(new (doc.defaultView?.Event ?? Event)("dragend"));
      if (dropped.length) attachRef.current(dropped, "drop");
    };
    node.addEventListener("dragenter", own);
    node.addEventListener("dragover", own);
    node.addEventListener("dragleave", own);
    node.addEventListener("drop", drop);
    return () => {
      node.removeEventListener("dragenter", own);
      node.removeEventListener("dragover", own);
      node.removeEventListener("dragleave", own);
      node.removeEventListener("drop", drop);
    };
  }, [attaches]);

  // Place: 8 px above the selection (and above its marker when the editor would cover it); below it
  // when that slot would cover text or leave the surface's band. The side comes from the one-line
  // height, so a line typed grows the editor away from the selection and never flips it (Lucas,
  // 2026-12-06: "adding a single line completely layout shifts").
  const bounds = surface.bounds(doc, marker.range.startContainer);
  const clip = surface.clip(doc, marker.range.startContainer);
  // The comment's words start where the selected words start (the field's 16 px inset).
  const left = Math.min(
    Math.max(marker.selection.left - FIELD_INSET, bounds.left + GAP),
    bounds.right - GAP - EDITOR_WIDTH,
  );
  const coversMarker = marker.x + HALF > left && marker.x - HALF < left + EDITOR_WIDTH;
  const spanTop = coversMarker ? Math.min(marker.selection.top, marker.y - HALF) : marker.selection.top;
  const spanBottom = marker.selection.bottom;
  const oneLine = Math.round(linePx + 2 * FIELD_VERTICAL_INSET) + footer;
  // Anchored, its side and its nudge into the band are taken once, as it opens: a later measure (a
  // row grown above, a reply streaming in) while the words are scrolled away moves it with the words,
  // never back into the band.
  const placedOnce = useRef<{ below: boolean; anchorBottom: boolean; nudge: number; height: number } | undefined>(
    undefined,
  );
  const settled = placedOnce.current;
  // Its own size changing (a file row, a line typed) is the one thing that re-takes the nudge: a taller
  // editor must not be left running off the band it was nudged into at its old height.
  const resized = settled !== undefined && settled.height !== height;
  const below =
    settled?.below ??
    (spanBottom + GAP + oneLine <= clip.bottom - GAP &&
      (spanTop - GAP - oneLine < clip.top + GAP ||
        coversText(marker.near, {
          left,
          right: left + EDITOR_WIDTH,
          top: spanTop - GAP - oneLine,
          bottom: spanTop - GAP,
        })));
  const free = below ? spanBottom + GAP : spanTop - GAP - height;
  const nudge =
    (!resized ? settled?.nudge : undefined) ??
    Math.max(clip.top + GAP, Math.min(free, clip.bottom - GAP - height)) - free;
  // Anchor by the stationary edge so height transitions expand away from the selection (or away from
  // the band edge when clamped) instead of snapping `top` ahead of `height`. Keep the anchor edge
  // stable once placed so crossing a band edge glides `top` + `height` together without teleporting.
  const anchorBottom = settled?.anchorBottom ?? (below ? nudge < 0 : nudge <= 0);
  const top = free + nudge;
  const anchorY = anchorBottom ? top + height : top;
  const nudgedOnResize = resized && settled !== undefined && nudge !== settled.nudge;
  // Kept after the draw (no write while rendering): the next render reads it.
  useLayoutEffect(() => {
    if (nudgedOnResize && frame.current) {
      frame.current.setAttribute("data-nudge-transition", "");
    }
    if (!origin) placedOnce.current = undefined;
    else if (!placedOnce.current || resized) placedOnce.current = { below, anchorBottom, nudge, height };
  });

  const close = () => {
    store.open(undefined);
    store.closed?.();
  };
  // No scroll: drawn in the transcript's scroller, a focus must not move the chat to it.
  const focusField = () =>
    focusRoute(field.current, "person", "annotation editor: open or refocused by the person", { preventScroll: true });
  const save = () => {
    store.setComment(annotation.id, valueRef.current);
    close();
  };
  const sendNow = () => {
    store.setComment(annotation.id, valueRef.current);
    store.send?.(annotation, valueRef.current.trim());
    close();
  };
  const discard = () => {
    store.remove(annotation.id);
    store.closed?.();
  };

  // Enable height transitions after initial layout so opening a multi-line annotation does not
  // animate from 1 line, while every subsequent edit transitions smoothly.
  useEffect(() => {
    const node = frame.current;
    if (!node) return;
    const view = doc.defaultView;
    if (!view?.requestAnimationFrame) {
      node.setAttribute("data-resize-ready", "");
      return;
    }
    const raf = view.requestAnimationFrame(() => {
      node.setAttribute("data-resize-ready", "");
    });
    return () => view.cancelAnimationFrame(raf);
  }, [doc]);

  useLayoutEffect(() => {
    focusField();
    const end = field.current?.value.length ?? 0;
    field.current?.setSelectionRange(end, end);
  }, [focusTick]);

  // Ensure the shared scroll-only thumb rules and scrolling marks are active on every surface
  // hosting the editor (chat, markdown viewer, diff viewer), and clear any mark on unmount.
  useEffect(() => {
    installScrollers(doc);
    const node = field.current;
    return () => {
      if (node) unmarkScrolling(node);
    };
  }, [doc]);

  // Shrinking back within the 4-line cap drops scrollability and immediately clears any thumb mark.
  useLayoutEffect(() => {
    const node = field.current;
    if (node && !overflowing) unmarkScrolling(node);
  }, [overflowing]);

  // The lines the words take at the field's width: measured at no height with overflow hidden so
  // measuring never flashes a scrollbar or loses scroll position while typing past the 4-line cap.
  // Lines 1..4 size the field directly to the target line count and clear any browser pre-resize
  // scrollTop/scrollLeft so Shift+Enter, soft-wrapped text, paste, and deletion never jump text
  // during the height transition.
  useLayoutEffect(() => {
    const node = field.current;
    if (!node) return;
    const savedScrollTop = node.scrollTop;
    const computed = doc.defaultView?.getComputedStyle(node);
    const hasSheetLine = Boolean(computed?.getPropertyValue("--cv-annotation-line").trim());
    const computedLine = hasSheetLine ? Number.parseFloat(computed?.lineHeight ?? "") : Number.NaN;
    const nextLinePx = Number.isFinite(computedLine) && computedLine > 0 ? computedLine : EDITOR_LINE;
    const { overflowY } = node.style;
    node.style.overflowY = "hidden";
    node.style.height = "0px";
    const taken = node.scrollHeight;
    const nextLines = Math.max(1, Math.round(taken / nextLinePx));
    const nextFieldHeight = Math.min(nextLines, EDITOR_MAX_LINES) * nextLinePx;
    node.style.overflowY = overflowY;
    node.style.height = `${nextFieldHeight}px`;
    if (node.scrollLeft !== 0) node.scrollLeft = 0;
    if (nextLines <= EDITOR_MAX_LINES) {
      if (node.scrollTop !== 0) node.scrollTop = 0;
    } else if (savedScrollTop > 0 && node.scrollTop !== savedScrollTop) {
      node.scrollTop = savedScrollTop;
    }
    setLinePx(nextLinePx);
    setLines(nextLines);
  }, [value, mode, attaches, doc]);

  // Escape anywhere (no menu or dialog open) cancels/closes cleanly; a press outside always dismisses
  // without swallowing clicks on the composer chip (`×`), preview card (`🗑️`/`✏️`), markers, or Send.
  useEffect(() => {
    const keyDown = (event: KeyboardEvent) => {
      if (event.key !== "Escape" || event.defaultPrevented || event.isComposing || event.keyCode === 229) return;
      if (event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return;
      if (doc.querySelector('[role="dialog"], [role="menu"], [role="listbox"]')) return;
      event.preventDefault();
      if (mode === "create") discard();
      else close();
    };
    const pointerDown = (event: PointerEvent) => {
      const target = annotationElementOf(event.target as Node | null);
      if (!target || frame.current?.contains(target)) return;
      const markerEl = target.closest(".cv-annotation-marker");
      if (markerEl?.getAttribute("data-annotation-id") === annotation.id) return;
      if (mode === "edit") {
        if (!markerEl) store.open(undefined);
        return;
      }
      const hasText = Boolean(valueRef.current.trim());
      const hasDraft = hasText || files.length > 0 || reading > 0;
      const onAnnotationControl = Boolean(target.closest(".cv-annotation-chip, .cv-annotation-list"));
      if (onAnnotationControl) {
        const removeAll = Boolean(target.closest(".cv-annotation-chip__remove"));
        const deleteBtn = target.closest(".cv-annotation-list__action[data-action='delete']");
        const deletingSelf = removeAll || deleteBtn?.getAttribute("data-annotation-id") === annotation.id;
        if (hasText && !deletingSelf) store.setComment(annotation.id, valueRef.current);
        store.open(undefined);
        return;
      }
      if (markerEl) {
        if (hasText) store.setComment(annotation.id, valueRef.current);
        return;
      }
      if (hasDraft) {
        if (hasText) store.setComment(annotation.id, valueRef.current);
        store.open(undefined);
        return;
      }
      if (target.closest(".ui-popup") || surface.keeps(target)) store.open(undefined);
      else store.remove(annotation.id);
    };
    doc.addEventListener("keydown", keyDown, true);
    doc.addEventListener("pointerdown", pointerDown, true);
    return () => {
      doc.removeEventListener("keydown", keyDown, true);
      doc.removeEventListener("pointerdown", pointerDown, true);
    };
  });

  const modifier = isMac ? "⌘" : "Ctrl+";
  // ⌘Return sends in both modes; an opened annotation also shows Send beside Save (Lucas, 2026-12-06:
  // "introduce send button to individual annotations (keep save there too)").
  const canSend = Boolean(store.send);
  const sending = commandHeld && canSend;
  return (
    <Surface
      role="popover"
      ref={frame}
      className={`cv-annotation-editor ui-glass-floats${origin ? " cv-annotation-editor--anchored" : ""}`}
      data-composer-material=""
      data-mode={mode}
      data-anchor={anchorBottom ? "bottom" : "top"}
      data-attaches={attaches ? "" : undefined}
      style={{
        left: left - (origin?.x ?? 0),
        top: anchorY - (origin?.y ?? 0),
        width: EDITOR_WIDTH,
        height,
        visibility: hidden ? "hidden" : undefined,
      }}
      // Any file or picture pasted inside the editor goes on this comment, never the composer's prompt.
      onPaste={(event) => {
        if (!attaches) return;
        const direct = extractTransferFiles(event.clipboardData);
        const pasted = direct.length
          ? direct
          : extractPastedHtmlImages(event.clipboardData?.getData("text/html") ?? "");
        if (!pasted.length) return;
        if (direct.length) event.preventDefault();
        event.stopPropagation();
        attach(pasted, "paste");
      }}
      onAnimationEnd={(event) => {
        if (event.animationName === "cv-annotation-editor-enter") event.currentTarget.setAttribute("data-entered", "");
      }}
      onTransitionEnd={(event) => {
        if (event.target === event.currentTarget && event.propertyName === "top") {
          event.currentTarget.removeAttribute("data-nudge-transition");
        }
      }}
    >
      <div className="cv-annotation-editor__body" style={{ height: bodyHeight }}>
        {attaches ? (
          <input
            ref={chooser}
            type="file"
            multiple
            hidden
            aria-hidden="true"
            tabIndex={-1}
            onChange={(event) => {
              const picked = Array.from(event.currentTarget.files ?? []);
              event.currentTarget.value = "";
              attach(picked, "choose");
              focusField();
            }}
          />
        ) : null}
        <textarea
          ref={field}
          className="cv-annotation-editor__field"
          data-multiline={multiline ? "" : undefined}
          data-overflowing={overflowing ? "" : undefined}
          data-mode={mode}
          style={{ height: fieldHeight }}
          {...{ [SCROLL_ONLY_THUMB_ATTRIBUTE]: "" }}
          value={value}
          rows={1}
          aria-label={labels.note}
          placeholder={labels.placeholder}
          onChange={(event) => {
            frame.current?.setAttribute("data-resize-ready", "");
            valueRef.current = event.target.value;
            setValue(event.target.value);
          }}
          onBlur={() => setCommandHeld(false)}
          onKeyUp={(event) => setCommandHeld(isMac ? event.metaKey : event.ctrlKey)}
          onKeyDown={(event) => {
            setCommandHeld(isMac ? event.metaKey : event.ctrlKey);
            if (event.defaultPrevented || event.nativeEvent.isComposing || event.keyCode === 229) return;
            if (event.key === "Enter" && !event.shiftKey && !event.altKey) {
              const primaryMod = isMac ? event.metaKey && !event.ctrlKey : event.ctrlKey && !event.metaKey;
              const plain = !event.metaKey && !event.ctrlKey;
              if (primaryMod) {
                if (canSend) {
                  event.preventDefault();
                  sendNow();
                }
              } else if (plain) {
                event.preventDefault();
                save();
              }
            }
          }}
        />
        {mode === "create" && attaches ? (
          <AttachButton label={labels.attach} onPick={() => chooser.current?.click()} />
        ) : null}
        {mode === "create" ? (
          <Button
            bare
            className="cv-annotation-editor__submit"
            data-ready={value.trim() || files.length ? "" : undefined}
            aria-label={sending ? labels.send : labels.comment}
            title={canSend ? `${labels.add} ⏎  ·  ${labels.send} ${modifier}⏎` : `${labels.add} ⏎`}
            onMouseDown={(event) => event.preventDefault()}
            onClick={() => (sending ? sendNow() : save())}
          >
            {sending ? <ArrowUpIcon /> : <Icon name="action.confirm" size={16} />}
          </Button>
        ) : null}
      </div>
      {filesRow ? (
        <AttachmentRow
          files={files}
          reading={reading}
          chips={chipsRow > 0}
          note={note}
          noteRef={noteRef}
          remove={(id) => store.detach?.(annotation.id, id)}
          removeLabel={labels.removeAttachment}
        />
      ) : null}
      {mode === "edit" ? (
        <div className="cv-annotation-editor__footer" data-sends={canSend ? "" : undefined}>
          <Button
            bare
            className="cv-annotation-editor__delete"
            aria-label={labels.delete}
            title={labels.delete}
            onMouseDown={(event) => event.preventDefault()}
            onClick={discard}
          >
            <Icon name="action.delete" size={16} />
          </Button>
          {attaches ? <AttachButton label={labels.attach} onPick={() => chooser.current?.click()} /> : null}
          <span className="cv-annotation-editor__spacer" />
          <Button
            bare
            className="cv-annotation-editor__cancel"
            onMouseDown={(event) => event.preventDefault()}
            onClick={close}
          >
            {labels.cancel}
          </Button>
          <Button
            bare
            className="cv-annotation-editor__save"
            onMouseDown={(event) => event.preventDefault()}
            onClick={save}
          >
            {labels.save}
          </Button>
          {canSend ? (
            <Button
              bare
              className="cv-annotation-editor__send"
              title={`${labels.send} ${modifier}⏎`}
              onMouseDown={(event) => event.preventDefault()}
              onClick={sendNow}
            >
              {labels.send}
            </Button>
          ) : null}
        </div>
      ) : null}
    </Surface>
  );
}

/** The editor's attach button: the composer's attach glyph, a quiet 28 px disc. */
function AttachButton({ label, onPick }: { label?: string; onPick: () => void }) {
  return (
    <Button
      bare
      className="cv-annotation-editor__attach"
      aria-label={label}
      title={label}
      onMouseDown={(event) => event.preventDefault()}
      onClick={onPick}
    >
      <Icon name="composer.attach" size={16} />
    </Button>
  );
}

/** The comment's files: one row that scrolls sideways (any number keeps the editor's height), each a
 *  chip with its thumbnail or file glyph, its name and an ×; a quiet chip per file still being read;
 *  the note of what was refused. Drawn again only when its files change (not per key typed). */
const AttachmentRow = memo(function AttachmentRow({
  files,
  reading,
  chips,
  note,
  noteRef,
  remove,
  removeLabel,
}: {
  files: readonly OverlayAttachment[];
  reading: number;
  chips: boolean;
  note?: string;
  noteRef: RefObject<HTMLOutputElement | null>;
  remove: (id: string) => void;
  removeLabel?: (name: string) => string;
}) {
  const removeRef = useRef(remove);
  removeRef.current = remove;
  return (
    <>
      {chips ? (
        <div className="cv-annotation-editor__files">
          {files.slice(0, MAX_ANNOTATION_ATTACHMENTS).map((file) => (
            <AttachmentChip
              key={file.id}
              file={file}
              removeLabel={removeLabel}
              remove={() => removeRef.current(file.id)}
            />
          ))}
          {Array.from({ length: Math.min(reading, MAX_ANNOTATION_ATTACHMENTS) }, (_, index) => (
            <span key={`reading-${index}`} className="cv-annotation-editor__file" data-reading="" aria-busy="true" />
          ))}
        </div>
      ) : null}
      {note ? (
        <output ref={noteRef} className="cv-annotation-editor__file-note">
          {note}
        </output>
      ) : null}
    </>
  );
});

const PASTED_IMAGE_TYPES = new Set(["image/png", "image/jpeg", "image/gif", "image/webp"]);
const MIN_PASTED_IMAGE_BYTES = 256;
const IMG_TAG_TEST_RE = /<img[\s>]/i;
const IMG_TAG_RE = /<img\b[^<>]*>/gi;
const IMG_SRC_RE = /\ssrc\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))/i;
const DATA_URI_RE = /^data:(image\/[a-z0-9.+-]+)(?:;[^,;]+)*;base64,([a-z0-9+/=\s]+)$/i;
const WHITESPACE_RE = /\s+/g;

function extractTransferFiles(transfer: DataTransfer | null | undefined): File[] {
  if (!transfer) return [];
  const fileList = transfer.files;
  if (fileList && fileList.length > 0) {
    const direct: File[] = [];
    for (let i = 0; i < fileList.length; i += 1) {
      const file = fileList[i];
      if (file) direct.push(file);
    }
    if (direct.length > 0) return direct;
  }
  const items = transfer.items;
  if (!items || items.length === 0) return [];
  const out: File[] = [];
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    if (item.kind !== "file" || typeof item.getAsFile !== "function") continue;
    const file = item.getAsFile();
    if (file) out.push(file);
  }
  return out;
}

function extractPastedHtmlImages(html: string): File[] {
  if (!html || !IMG_TAG_TEST_RE.test(html)) return [];
  const files: File[] = [];
  const tags = html.match(IMG_TAG_RE);
  if (!tags) return files;
  for (let t = 0; t < tags.length; t += 1) {
    const source = IMG_SRC_RE.exec(tags[t]!);
    const uri = DATA_URI_RE.exec((source?.[1] ?? source?.[2] ?? source?.[3] ?? "").trim());
    if (!uri) continue;
    const mimeType = uri[1]!.toLowerCase();
    if (!PASTED_IMAGE_TYPES.has(mimeType)) continue;
    try {
      const binary = atob(uri[2]!.replace(WHITESPACE_RE, ""));
      if (binary.length < MIN_PASTED_IMAGE_BYTES) continue;
      const bytes = new Uint8Array(binary.length);
      for (let i = 0; i < binary.length; i += 1) bytes[i] = binary.charCodeAt(i);
      files.push(
        new File([bytes], `image.${mimeType === "image/jpeg" ? "jpg" : mimeType.slice(6)}`, { type: mimeType }),
      );
    } catch {
      // Ignore malformed data URIs.
    }
  }
  return files;
}

function AttachmentChip({
  file,
  remove,
  removeLabel,
}: {
  file: OverlayAttachment;
  remove: () => void;
  removeLabel?: (name: string) => string;
}) {
  // The thumbnail's URL is made once per file, not per draw.
  const thumb = useMemo(
    () =>
      file.kind === "image" && file.data
        ? `data:${file.mimeType};base64,${file.data}`
        : (file.poster ?? file.video?.poster),
    [file.kind, file.mimeType, file.data, file.poster, file.video?.poster],
  );
  return (
    <span className="cv-annotation-editor__file">
      {thumb ? (
        <img className="cv-annotation-editor__file-thumb" src={thumb} alt="" decoding="async" draggable={false} />
      ) : (
        <Icon name="composer.attach" size={14} />
      )}
      <Tooltip label={file.name}>
        <span className="cv-annotation-editor__file-name">{file.name}</span>
      </Tooltip>
      <Button
        bare
        className="cv-annotation-editor__file-remove"
        aria-label={removeLabel?.(file.name)}
        onMouseDown={(event) => event.preventDefault()}
        onClick={remove}
      >
        <Icon name="action.close" size={12} />
      </Button>
    </span>
  );
}
