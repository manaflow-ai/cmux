// Session Info's sections in the person's one order (sectionOrder.ts), every section movable anywhere
// in the panel, as Claude desktop's are (Leo, 2026-10-31: "The click drag" ... "Where is my
// PARITY"; 2026-10-28: "the six dots or whatever, to, like, reorder and rearrange things with a nice
// little drag-and-drop thing").
//
// - No boxes and no hairlines: the sections stand one gap apart, and the Show more line (an item of
//   the order, sectionOrder.ts `MORE_LINE`) splits what is in view from what is folded away.
// - Drag: the six-dot handle (SessionInfoSection's `ReorderHandle`) lifts the section. It follows the
//   pointer; once its middle passes a neighbour's middle the order changes, and the neighbours slide
//   out of the way (FLIP on `--cmux-motion-standard`, Web Animations on `transform` only). On release
//   it settles into its place on the same step and the order is saved; Escape puts it back where it
//   was. Up and Down Arrow on the focused handle move it one place, also animated, focus kept.
// - Stop and cleanup: every animation is a finite 180 ms Web Animation, cancelled when the section
//   moves again or the list unmounts; the window listeners exist only while a drag runs (pointer up,
//   pointer cancel, Escape and window blur end it). Reduce Motion or the host's motion switch
//   (`data-agent-motion="off"`) moves everything in one frame.
import { prefersReducedMotion } from "../../../ui/mediaQuery";
import { useEffect, useLayoutEffect, useMemo, useRef, useState, type ReactNode } from "react";
import { MOTION_EASE_OUT, MOTION_MS } from "../../../motion/scale.generated";
import { isAgentMotionOff } from "../../shared/motion";
import { watchPress } from "../../../ui/pressRelease";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { useT } from "../i18n";
import { useStableHandlers } from "../stableHandlers";
import { useFoldMotion } from "./foldMotion";
import { heldPlace } from "./heldPlace";
import { SessionInfoFold } from "./SessionInfoSection";
import { isAppId, MORE_LINE, moveTo, setSectionOrder, tuckedSections, useSectionOrder } from "./sectionOrder";
import type { SessionInfoSectionId } from "./sessionInfoState";
import { type Reorder, ReorderContext } from "./sessionInfoGroupModel";
type Drag = {
  id: SessionInfoSectionId;
  /// The pointer's clientY at the press and now.
  startY: number;
  y: number;
  /// The section's layout top in the list at the press, and the scroller's offset then.
  grabTop: number;
  startScroll: number;
  scroller: HTMLElement | null;
  /// The order when the drag began, for Escape.
  before: SessionInfoSectionId[];
};

function motionOn(): boolean {
  if (isAgentMotionOff()) return false;
  return !prefersReducedMotion();
}

const MATRIX_RE = /^matrix(?:3d)?\((.+)\)$/;
const EMPTY_SECTION_SET: ReadonlySet<SessionInfoSectionId> = new Set();
const EMPTY_SECTIONS: readonly SessionInfoSectionId[] = [];
const REORDER_HANDLER_KEYS = ["start", "step"] as const;

function nthCsvNumber(raw: string, target: number): number {
  let start = 0;
  for (let index = 0; index < target; index += 1) {
    const comma = raw.indexOf(",", start);
    if (comma < 0) return Number.NaN;
    start = comma + 1;
  }
  const end = raw.indexOf(",", start);
  return Number(end < 0 ? raw.slice(start) : raw.slice(start, end));
}

function ensureMap<K, V>(ref: { current: Map<K, V> | null }): Map<K, V> {
  if (!ref.current) ref.current = new Map();
  return ref.current;
}

/// The vertical shift a section is drawn with now (a running slide included).
function drawnShift(element: HTMLElement): number {
  if (isPageHidden(element.ownerDocument)) return 0;
  const transform = getComputedStyle(element).transform;
  if (!transform || transform === "none") return 0;
  const match = MATRIX_RE.exec(transform);
  if (!match) return 0;
  const y = nthCsvNumber(match[1]!, transform.startsWith("matrix3d") ? 13 : 5);
  return Number.isFinite(y) ? y : 0;
}

/// Slides `node` from `from` px above or below its place into it; none where Web Animations is missing.
function slideFrom(node: HTMLElement, from: number): Animation | undefined {
  if (typeof node.animate !== "function") return undefined;
  return node.animate([{ transform: `translateY(${from}px)` }, { transform: "translateY(0)" }], {
    duration: MOTION_MS.standard,
    easing: MOTION_EASE_OUT,
  });
}

function findSlot(root: HTMLElement | null | undefined, id: SessionInfoSectionId): HTMLElement | undefined {
  if (!root) return undefined;
  const { children } = root;
  for (let i = 0; i < children.length; i += 1) {
    const node = children[i] as HTMLElement;
    if (node.dataset.slot === id) return node;
  }
  return undefined;
}

/// How the panel keeps its default view short (SessionInfo.gallery.tsx `compact-*` compares them):
/// - `more`, shipped: the sections above the Show more line in view, the ones under it folded away
///   behind it (sectionOrder.ts `MORE_LINE`, `tuckedSections`). The line is an item of the order:
///   a drag across it pins a section into view or tucks it away.
/// - `all`: every section in view (the less-used ones folded to their head is the gallery's `folded`).
/// - `capped`: every section in view, each body cut at three rows with a Show more of its own.
export type SessionInfoCompactLook = "more" | "all" | "capped";

export function SessionInfoSectionList({
  sections,
  more = true,
  onMoreChange,
  look = onMoreChange ? "more" : "all",
}: {
  /// Every section by id; a falsy node is a section not shown.
  sections: Partial<Record<SessionInfoSectionId, ReactNode>>;
  /// The panel's Show more is open (`look` `more`): the less-used sections show.
  more?: boolean;
  onMoreChange?: (more: boolean) => void;
  look?: SessionInfoCompactLook;
}) {
  const t = useT();
  const appIds: SessionInfoSectionId[] = [];
  for (const id in sections) {
    if (Object.hasOwn(sections, id) && isAppId(id)) appIds.push(id);
  }
  const saved = useSectionOrder(appIds);
  // The pointer listeners last for the drag, while the catalog/storage can change underneath it.
  const latestOrder = useRef(saved);
  useLayoutEffect(() => {
    latestOrder.current = saved;
  }, [saved]);
  // While a drag runs, the order it shows; saved when the drag ends.
  const [draft, setDraft] = useState<SessionInfoSectionId[]>();
  const [dragging, setDragging] = useState<SessionInfoSectionId>();
  // `capped`: the sections whose own Show more is open.
  const [uncapped, setUncapped] = useState<ReadonlySet<SessionInfoSectionId>>(EMPTY_SECTION_SET);
  let base: readonly SessionInfoSectionId[];
  if (draft) {
    const draftSet = new Set(draft);
    const merged = draft.slice();
    for (let i = 0; i < saved.length; i += 1) {
      const id = saved[i]!;
      if (!draftSet.has(id)) merged.push(id);
    }
    base = merged;
  } else {
    base = saved;
  }
  // The Show more line is an item of the order (sectionOrder.ts `MORE_LINE`); drawn only while a
  // section is under it, and only in the `more` look.
  const present: SessionInfoSectionId[] = [];
  const allowMoreLine = look === "more" && !!onMoreChange;
  for (let i = 0; i < base.length; i += 1) {
    const id = base[i]!;
    if (id === MORE_LINE ? allowMoreLine : sections[id]) present.push(id);
  }
  const tucked = look === "more" ? tuckedSections(present, base) : EMPTY_SECTIONS;
  const list = useRef<HTMLDivElement>(null);
  // Show more opens the sections under the line in place, and Show less closes the list over them, as
  // one motion with the panel's edge; they stay drawn until it has (foldMotion.ts).
  const moreFold = useFoldMotion(
    more,
    (box) => {
      if (isPageHidden(box.ownerDocument)) return 0;
      const line = findSlot(box, MORE_LINE);
      return line ? line.getBoundingClientRect().bottom - box.getBoundingClientRect().top : box.offsetHeight;
    },
    list,
  );
  // The held section stays drawn while it is under a closed line: it folds away on the drop.
  const tuckedSet = !moreFold.drawn && tucked.length > 0 ? new Set(tucked) : undefined;
  const shown: SessionInfoSectionId[] = [];
  for (let i = 0; i < present.length; i += 1) {
    const id = present[i]!;
    if (id === MORE_LINE && tucked.length === 0) continue;
    if (tuckedSet && tuckedSet.has(id) && id !== dragging) continue;
    shown.push(id);
  }
  const drag = useRef<Drag | undefined>(undefined);
  // Each section's layout top at the last commit, the order then, and the slides running.
  const places = useRef<Map<SessionInfoSectionId, number> | null>(null);
  const lastOrder = useRef<string>("");
  const slides = useRef<Map<SessionInfoSectionId, Animation> | null>(null);
  // The section to settle into its place (from where it is drawn), and the handle to keep focused.
  const settle = useRef<{ id: SessionInfoSectionId; top: number } | undefined>(undefined);
  const focus = useRef<SessionInfoSectionId | undefined>(undefined);

  const slot = (id: SessionInfoSectionId) => findSlot(list.current, id);

  useLayoutEffect(() => {
    const root = list.current;
    if (!root) return;
    const order = shown.join(" ");
    const moved = order !== lastOrder.current;
    lastOrder.current = order;
    if (isPageHidden(root.ownerDocument)) {
      const activeSlides = slides.current;
      if (activeSlides) {
        for (const slide of activeSlides.values()) slide.cancel();
        activeSlides.clear();
      }
      if (settle.current) {
        const settlingNode = findSlot(root, settle.current.id);
        if (settlingNode) {
          settlingNode.style.transform = "";
          delete settlingNode.dataset.settling;
        }
      }
      places.current?.clear();
      settle.current = undefined;
      focus.current = undefined;
      return;
    }
    const animate = motionOn();
    const placeMap = ensureMap(places);
    if (moved && placeMap.size > 0) {
      // A section that left keeps no place: shown again, it appears where it lands.
      const shownSet = new Set(shown);
      for (const id of placeMap.keys()) if (!shownSet.has(id)) placeMap.delete(id);
    }
    const held = drag.current;
    const slideMap = slides.current;
    // Read scroll offset and every section's layout place and drawn shift before any DOM write so
    // neither settling nor following triggers a second synchronous layout (cmux-perf/layout-thrash-in-loop).
    const heldScrolled = held ? (held.scroller?.scrollTop ?? 0) - held.startScroll : 0;
    const children = root.children as HTMLCollectionOf<HTMLElement>;
    const measured: { node: HTMLElement; top: number; shift: number }[] = [];
    for (let i = 0; i < children.length; i += 1) {
      const node = children[i]!;
      measured.push({
        node,
        top: node.offsetTop,
        // Only a slot with an active slide animation or inline transform can have a non-zero drawn shift.
        shift:
          moved &&
          animate &&
          (slideMap?.has(node.dataset.slot as SessionInfoSectionId) ||
            held?.id === node.dataset.slot ||
            node.style.transform !== "")
            ? drawnShift(node)
            : 0,
      });
    }
    for (let i = 0; i < measured.length; i += 1) {
      const { node, top, shift } = measured[i]!;
      const id = node.dataset.slot as SessionInfoSectionId | undefined;
      if (!id) continue;
      const was = placeMap.get(id);
      placeMap.set(id, top);
      if (held?.id === id) {
        node.style.transform = `translateY(${held.grabTop + (held.y - held.startY) + heldScrolled - top}px)`;
        continue;
      }
      if (settle.current?.id === id) {
        const from = settle.current.top - top;
        settle.current = undefined;
        node.style.transform = "";
        slides.current?.get(id)?.cancel();
        if (!animate || from === 0) {
          delete node.dataset.settling;
          continue;
        }
        const slide = slideFrom(node, from);
        if (!slide) {
          delete node.dataset.settling;
          continue;
        }
        node.dataset.settling = "";
        const runningSlides = ensureMap(slides);
        runningSlides.set(id, slide);
        const done = () => {
          if (runningSlides.get(id) === slide) runningSlides.delete(id);
          delete node.dataset.settling;
        };
        slide.onfinish = done;
        slide.oncancel = done;
        continue;
      }
      if (!moved || !animate || was === undefined || was === top) continue;
      // From where it is drawn now (its old place plus any slide still running) to its new place.
      const from = was + shift - top;
      slides.current?.get(id)?.cancel();
      if (from === 0) continue;
      const slide = slideFrom(node, from);
      if (!slide) continue;
      const runningSlides = ensureMap(slides);
      runningSlides.set(id, slide);
      slide.onfinish = () => {
        if (runningSlides.get(id) === slide) runningSlides.delete(id);
      };
    }
    // React moves a section's node to reorder it, which drops the focus of its handle.
    const keep = focus.current;
    focus.current = undefined;
    const handle = keep && findSlot(root, keep)?.querySelector<HTMLElement>(".acpmux-session-info-section__handle");
    if (handle && handle.ownerDocument.activeElement !== handle) handle.focus({ preventScroll: true });
  });

  useEffect(() => {
    const doc = list.current?.ownerDocument ?? document;
    const cancelSlides = () => {
      const running = slides.current;
      if (!running) return;
      for (const slide of running.values()) slide.cancel();
      running.clear();
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) cancelSlides();
    }, doc);
    if (isPageHidden(doc)) cancelSlides();
    return () => {
      stopVisibility();
      cancelSlides();
    };
  }, []);

  // The drag follows the pointer on the window, not the handle: moving the section moves the handle's
  // node, which would drop a pointer capture on it. The listeners go with the drag.
  useEffect(() => {
    if (!dragging) return;
    let placeFrame = 0;
    const cachedGap = list.current ? Number.parseFloat(getComputedStyle(list.current).rowGap) || 0 : 0;
    const cancelPendingPlace = () => {
      if (placeFrame) {
        cancelAnimationFrame(placeFrame);
        placeFrame = 0;
      }
    };
    const sameOrder = (a: SessionInfoSectionId[] | undefined, b: SessionInfoSectionId[]) =>
      a !== undefined && a.length === b.length && a.every((id, i) => id === b[i]);
    const end = (cancel: boolean) => {
      let flushedOrder: SessionInfoSectionId[] | undefined;
      if (!cancel && placeFrame) {
        cancelPendingPlace();
        flushedOrder = place();
      } else {
        cancelPendingPlace();
      }
      const held = drag.current;
      if (!held) return;
      const node = findSlot(list.current, held.id);
      // Where it is drawn now: the settle starts there (skip layout reads if page hid).
      const hidden = isPageHidden(list.current?.ownerDocument ?? document);
      if (hidden) {
        if (node) {
          node.style.transform = "";
          delete node.dataset.settling;
        }
        settle.current = undefined;
      } else {
        settle.current = { id: held.id, top: node ? node.offsetTop + drawnShift(node) : held.grabTop };
      }
      drag.current = undefined;
      const final = cancel ? held.before : (flushedOrder ?? (list.current ? shownNow() : held.before));
      if (!cancel) setSectionOrder(final, latestOrder.current);
      setDraft(undefined);
      setDragging(undefined);
    };
    const shownNow = (): SessionInfoSectionId[] => {
      const result: SessionInfoSectionId[] = [];
      const { children } = list.current!;
      for (let i = 0; i < children.length; i += 1) {
        const id = (children[i] as HTMLElement).dataset.slot as SessionInfoSectionId | undefined;
        if (id) result.push(id);
      }
      return result;
    };
    // Where the held section belongs now (heldPlace).
    const place = (): SessionInfoSectionId[] | undefined => {
      placeFrame = 0;
      const held = drag.current;
      const root = list.current;
      if (!held || !root || isPageHidden(root.ownerDocument)) return undefined;
      // Batch every layout read (scrollTop, offsetTop, offsetHeight) before writing the dragged
      // section's transform so 120Hz pointer/scroll updates never trigger write-then-read thrash.
      const scrolled = (held.scroller?.scrollTop ?? 0) - held.startScroll;
      const withoutHeld: SessionInfoSectionId[] = [];
      const boxes: { top: number; height: number }[] = [];
      let heldIndex = -1;
      let heldNode: HTMLElement | undefined;
      let heldTop = 0;
      const { children } = root;
      for (let i = 0; i < children.length; i += 1) {
        const other = children[i] as HTMLElement;
        const id = other.dataset.slot as SessionInfoSectionId | undefined;
        if (!id) continue;
        const top = other.offsetTop;
        if (id === held.id) {
          heldIndex = boxes.length;
          heldNode = other;
          heldTop = top;
        } else {
          withoutHeld.push(id);
        }
        boxes.push({ top, height: other.offsetHeight });
      }
      const targetY = held.grabTop + (held.y - held.startY) + scrolled;
      if (heldNode) {
        heldNode.style.transform = `translateY(${targetY - heldTop}px)`;
      }
      if (heldIndex < 0) return undefined;
      const at = heldPlace(boxes, heldIndex, targetY, cachedGap);
      const next = moveTo(withoutHeld, held.id, at);
      setDraft((current) => (sameOrder(current, next) ? current : next));
      return next;
    };
    const schedulePlace = () => {
      if (isPageHidden(list.current?.ownerDocument ?? document)) return;
      if (typeof requestAnimationFrame !== "function") {
        place();
        return;
      }
      if (!placeFrame) placeFrame = requestAnimationFrame(place);
    };
    const move = (event: PointerEvent) => {
      if (!drag.current) return;
      drag.current.y = event.clientY;
      schedulePlace();
    };
    const up = () => end(false);
    const key = (event: KeyboardEvent) => {
      if (event.key !== "Escape" || event.defaultPrevented || event.isComposing || event.keyCode === 229) return;
      if (event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return;
      event.preventDefault();
      event.stopPropagation();
      end(true);
    };
    // Scrolling under a still pointer carries the section past its neighbours too.
    const scroll = () => schedulePlace();
    const scroller = drag.current?.scroller;
    // Every end of the press drops the section where it is drawn: its pointerup or pointercancel,
    // the window's blur, and a move with no button down (released where the page never heard it).
    const stopPress = watchPress(list.current?.ownerDocument ?? document, { move, end: up });
    window.addEventListener("keydown", key, true);
    scroller?.addEventListener("scroll", scroll, { passive: true });
    return () => {
      cancelPendingPlace();
      stopPress();
      window.removeEventListener("keydown", key, true);
      scroller?.removeEventListener("scroll", scroll);
    };
  }, [dragging]);

  const { start: reorderStart, step: reorderStep } = useStableHandlers(
    {
      start: (id: SessionInfoSectionId, event: Parameters<Reorder["start"]>[1]) => {
        if (event.button !== 0 || isPageHidden(event.currentTarget.ownerDocument)) return;
        const node = slot(id);
        if (!node) return;
        event.preventDefault();
        slides.current?.get(id)?.cancel();
        const scroller = node.closest<HTMLElement>(".acpmux-session-info__body");
        drag.current = {
          id,
          startY: event.clientY,
          y: event.clientY,
          grabTop: node.offsetTop,
          startScroll: scroller?.scrollTop ?? 0,
          scroller,
          before: shown,
        };
        setDraft(shown);
        setDragging(id);
      },
      step: (id: SessionInfoSectionId, by: -1 | 1) => {
        const at = shown.indexOf(id);
        const to = at + by;
        // A pointer drag owns the order until it drops or Escape puts it back.
        if (drag.current || at < 0 || to < 0 || to >= shown.length) return;
        focus.current = id;
        setSectionOrder(moveTo(shown, id, to), saved);
      },
    },
    REORDER_HANDLER_KEYS,
  );
  const reorder: Reorder = useMemo(
    () => ({ dragging, start: reorderStart, step: reorderStep }),
    [dragging, reorderStart, reorderStep],
  );

  return (
    <div ref={list} className="acpmux-session-info-sections" data-dragging={dragging ? "" : undefined}>
      <ReorderContext.Provider value={shown.length > 1 ? reorder : undefined}>
        {shown.map((id) =>
          id === MORE_LINE ? (
            // The Show more line: its words on the rows' icon column, in the same place open or closed.
            // Open, it reads Show less with a hairline to the row's end, over the sections it holds.
            // It has no handle: sections drag across it, into view or under it.
            <div key={id} className="acpmux-session-info-slot" data-slot={id}>
              <SessionInfoFold
                className="acpmux-session-info-more"
                open={more}
                onToggle={() => onMoreChange && moreFold.toggle(!more, onMoreChange)}
              >
                <span>{t(more ? "sessionInfo.changes.showLess" : "sessionInfo.changes.showMore")}</span>
                {more && <span className="acpmux-session-info-more__rule" aria-hidden="true" />}
              </SessionInfoFold>
            </div>
          ) : (
            <div
              key={id}
              className="acpmux-session-info-slot"
              data-slot={id}
              data-lifted={dragging === id ? "" : undefined}
              data-capped={look === "capped" && !uncapped.has(id) ? "" : undefined}
            >
              {sections[id]}
              {look === "capped" && id !== "environment" && (
                <SessionInfoFold
                  className="acpmux-session-info-cap-fold"
                  open={uncapped.has(id)}
                  onToggle={() =>
                    setUncapped((now) => {
                      const next = new Set(now);
                      if (!next.delete(id)) next.add(id);
                      return next;
                    })
                  }
                >
                  {t(uncapped.has(id) ? "sessionInfo.changes.showLess" : "sessionInfo.changes.showMore")}
                </SessionInfoFold>
              )}
            </div>
          ),
        )}
      </ReorderContext.Provider>
    </div>
  );
}
