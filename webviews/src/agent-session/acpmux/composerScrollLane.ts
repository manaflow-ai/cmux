import { SETTLING_SCROLLER_ATTRIBUTE, markScrolling } from "../../scrollers";
import { createSharedResizeObserver, hasDeliveredInitialResize } from "../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { growthPending } from "./composer/fieldGrowthEvent";

// The composer box's trailing actions (Codex's bolt, steer's ↵, Stop, the mic and Send), measured
// onto the box as `--acpmux-actions-width` (composerLocation.css): the prompt in Claude's inline box
// spans the actions' column too, so its scrollbar runs down the box's own right edge, and this width
// is the padding that keeps its text clear of the actions. A box with no actions (or a DOM with no
// layout) keeps the stylesheet's fallback.
//
// The actions draw over the prompt (raised), so a stale width puts the text under a button and its
// hover or focus pill instead of wrapping (https://github.com/manaflow-ai/cmux/issues/28672). The
// width follows whichever actions element the box holds now (one rendered later, or a new one after
// a remount, is picked up), and it is written again whenever the box no longer carries it.

const ACTIONS = ":scope > .acpmux-chrome-area .acpmux-composer-actions";
const PROPERTY = "--acpmux-actions-width";
const BOX_MUTATION_OPTIONS: MutationObserverInit = {
  childList: true,
  subtree: true,
  attributes: true,
  attributeFilter: ["style"],
};
const CHILD_LIST_OPTIONS: MutationObserverInit = { childList: true };

/** Keeps `--acpmux-actions-width` on the box around `field` in step with its actions; returns the cleanup. */
export function followActionsWidth(field: HTMLElement): (() => void) | undefined {
  const box = field.closest<HTMLElement>(".acpmux-composer-box");
  if (!box) return undefined;
  const doc = box.ownerDocument;
  const view = doc.defaultView;
  let actions: HTMLElement | null = null;
  let lastValue = box.style.getPropertyValue(PROPERTY);
  let sawPositiveWidth = Number.parseFloat(lastValue) > 0;
  let mutationFrame = 0;
  let pendingFollow = false;
  const planApply = (checkStyleAttr = false): (() => void) | undefined => {
    if (!actions?.isConnected) return undefined;
    if (isPageHidden(doc)) {
      pendingFollow = true;
      return undefined;
    }
    const width = Math.ceil(actions.getBoundingClientRect().width);
    // Ignore hidden-tab 0px collapse once a positive actions width was measured.
    if (width <= 0 && sawPositiveWidth) return undefined;
    const value = `${width}px`;
    if (checkStyleAttr) lastValue = box.style.getPropertyValue(PROPERTY);
    if (lastValue === value) return undefined;
    // The new padding rewraps the draft after this frame's own scrolls ran (a resize observer is
    // told after animation frames): a draft shown to its end, as a paste or typing at the end leaves
    // it, stays at its end.
    const atEnd = field.scrollHeight - field.clientHeight - field.scrollTop <= 1;
    return () => {
      if (!box.isConnected) return;
      if (lastValue === value) return;
      lastValue = value;
      if (width > 0) sawPositiveWidth = true;
      box.style.setProperty(PROPERTY, value);
      if (atEnd) field.scrollTop = field.scrollHeight;
    };
  };
  const apply = (checkStyleAttr = false) => {
    planApply(checkStyleAttr)?.();
  };
  // Shares the per-window ResizeObserver hub across composer fields; Phase 1 reads, Phase 2 writes.
  const observer = createSharedResizeObserver(() => planApply(false));
  const follow = (checkStyleAttr = false) => {
    const now = box.querySelector<HTMLElement>(ACTIONS);
    if (now !== actions) {
      if (actions) observer.unobserve(actions);
      actions = now;
      if (actions) observer.observe(actions);
    }
    apply(checkStyleAttr);
  };
  const scheduleFollow = () => {
    if (isPageHidden(doc)) {
      pendingFollow = true;
      return;
    }
    if (mutationFrame) return;
    if (view?.requestAnimationFrame) {
      mutationFrame = view.requestAnimationFrame(() => {
        mutationFrame = 0;
        if (box.isConnected) follow(true);
      });
    } else {
      follow(true);
    }
  };
  // The actions element can come after the field, or be replaced; and a write that cleared the
  // box's style (a field leaving the same box) is put back.
  const mutations =
    typeof MutationObserver === "function"
      ? new MutationObserver((records) => {
          // The prompt's own edits (every keystroke) are not the actions'.
          for (let i = 0; i < records.length; i += 1) {
            const target = records[i]!.target;
            if (target === box || !field.contains(target)) {
              scheduleFollow();
              return;
            }
          }
        })
      : undefined;
  mutations?.observe(box, BOX_MUTATION_OPTIONS);
  const stopVisibility = onPageVisibilityChange((hidden) => {
    if (hidden) {
      if (mutationFrame) {
        view?.cancelAnimationFrame?.(mutationFrame);
        mutationFrame = 0;
        pendingFollow = true;
      }
    } else if (pendingFollow) {
      pendingFollow = false;
      scheduleFollow();
    }
  }, doc);
  follow(true);
  return () => {
    stopVisibility();
    if (mutationFrame) {
      view?.cancelAnimationFrame?.(mutationFrame);
      mutationFrame = 0;
    }
    observer.disconnect();
    mutations?.disconnect();
    box.style.removeProperty(PROPERTY);
  };
}

// The draft's thumb shows only for a moment (scrollers.ts MINIMAL_SCROLLER_CSS; Leo 2026-11-23: "it
// should only appear briefly when the length changes, or when you scroll. not all the time. never
// all the time."). A scroll marks the field itself (scrollers.ts installScrollingMarks); this marks it
// when the draft's length changes while it overflows: a line typed, pasted or deleted past the cap,
// or a rewrap after the pane is resized. The field's box and its text are observed: past the cap the
// box keeps its height and only the text's grows. Nothing is marked as the field first lays out (a
// restored draft does not flash) or while the draft fits (it has nothing to scroll). The fade in and
// out is the shown scroller's (MarkdownField.tsx followShownScrollerFade).

// The frames a length change waits for a pending growth to start (fieldGrowth.ts waits two for the edit).
const PENDING_FRAMES = 6;

/** Marks `field` scrolling when its draft's length changes while it overflows; returns the cleanup. */
export function flashThumbOnLength(field: HTMLElement): () => void {
  const doc = field.ownerDocument;
  let length = !isPageHidden(doc) && hasDeliveredInitialResize(field) ? field.scrollHeight : -1;
  let waiting = 0;
  let pendingSync = isPageHidden(doc);
  const cancelWaiting = () => {
    if (!waiting) return;
    cancelAnimationFrame(waiting);
    waiting = 0;
  };
  const observer = createSharedResizeObserver(() => {
    if (isPageHidden(doc)) {
      pendingSync = true;
      return;
    }
    const now = field.scrollHeight;
    const clientHeight = field.clientHeight;
    const clientWidth = field.clientWidth;
    // Ignore hidden-tab 0x0 collapse once measured so switching back does not falsely flash the thumb.
    if (clientWidth <= 0 && clientHeight <= 0 && length > 0) return;
    if (pendingSync) {
      pendingSync = false;
      length = now;
      return;
    }
    const first = length < 0;
    if (now === length) return;
    length = now;
    if (first) return;
    // A field growing to a height its draft fits (composer/fieldGrowth.ts, settling) overflows only the
    // motion's height: a line typed is not past the cap. An edit whose growth has yet to start is decided
    // once the growth (which waits frames for the edit to settle) took the field or not: checked each
    // frame while it is still pending, a few frames at most.
    // Marked, its thumb faded in under the growth and lingered after it landed (Leo, 2026-12-08: "the
    // scroll thumb flickers intermittently").
    if (!growthPending(field)) {
      const shouldMark = now > clientHeight + 1 && !field.hasAttribute(SETTLING_SCROLLER_ATTRIBUTE);
      if (!shouldMark) return;
      return () => {
        if (field.isConnected && !isPageHidden(doc)) markScrolling(field);
      };
    }
    if (typeof requestAnimationFrame !== "function") return;
    return () => {
      if (!field.isConnected || isPageHidden(doc)) return;
      cancelWaiting();
      let frames = 0;
      const decide = () => {
        waiting = 0;
        if (!field.isConnected || isPageHidden(doc)) return;
        if (growthPending(field) && ++frames < PENDING_FRAMES) {
          waiting = requestAnimationFrame(decide);
          return;
        }
        if (field.scrollHeight > field.clientHeight + 1 && !field.hasAttribute(SETTLING_SCROLLER_ATTRIBUTE)) {
          markScrolling(field);
        }
      };
      waiting = requestAnimationFrame(decide);
    };
  });
  observer.observe(field);
  const stopVisibility = onPageVisibilityChange((hidden) => {
    if (hidden) {
      cancelWaiting();
    } else if (pendingSync && field.isConnected) {
      pendingSync = false;
      const clientWidth = field.clientWidth;
      const clientHeight = field.clientHeight;
      if (clientWidth > 0 || clientHeight > 0 || length < 0) length = field.scrollHeight;
    }
  }, doc);
  const watchedChildren = new Set<HTMLElement>();
  const watchText = () => {
    const fieldChildren = field.children;
    if (watchedChildren.size === 0) {
      for (let i = 0; i < fieldChildren.length; i += 1) {
        const child = fieldChildren[i]!;
        if (child instanceof HTMLElement) {
          watchedChildren.add(child);
          observer.observe(child);
        }
      }
      return;
    }
    const live = new Set<HTMLElement>();
    for (let i = 0; i < fieldChildren.length; i += 1) {
      const child = fieldChildren[i]!;
      if (child instanceof HTMLElement) live.add(child);
    }
    for (const prev of watchedChildren) {
      if (!live.has(prev)) {
        observer.unobserve(prev);
        watchedChildren.delete(prev);
      }
    }
    for (const child of live) {
      if (watchedChildren.has(child)) continue;
      watchedChildren.add(child);
      observer.observe(child);
    }
  };
  watchText();
  // The editor mounts after the field (MarkdownField.tsx): its element is observed once it is there.
  const children = typeof MutationObserver === "function" ? new MutationObserver(watchText) : undefined;
  children?.observe(field, CHILD_LIST_OPTIONS);
  return () => {
    stopVisibility();
    cancelWaiting();
    watchedChildren.clear();
    observer.disconnect();
    children?.disconnect();
  };
}
