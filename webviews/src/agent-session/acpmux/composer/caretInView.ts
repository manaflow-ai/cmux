import { observeElementsResize } from "../../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { Plugin } from "@milkdown/kit/prose/state";
import type { EditorView } from "@milkdown/kit/prose/view";
import { growthHoldsText } from "./fieldGrowth";

// The prompt's caret stays in view when the draft rewraps under it (https://github.com/manaflow-ai/cmux/issues/28672).
// ProseMirror scrolls the caret into view when a transaction asks for it, against the layout of
// that moment. The draft can rewrap later without a transaction: the actions beside it change width
// (Send takes the mic's place on the first character, Stop comes with a turn) and their padding
// (composerScrollLane.ts) narrows the text column, the pane is resized, or the field's height cap
// changes with the window. The caret's line then moved, often below the field's bottom edge, and
// stayed hidden until the next key. This keeps it in view across those changes, while the field has
// focus and the person has not scrolled the draft away from the caret since their last edit.

/** Scrolls `scroller` the least that shows `view`'s caret, `margin` px clear of its edges where the
 *  field is tall enough for that. */
function planRevealCaret(view: EditorView, scroller: HTMLElement, margin: number): number {
  let caret: { top: number; bottom: number };
  try {
    // The side ProseMirror's own reveal reads (scrollToSelection), so both agree at a soft wrap.
    caret = view.coordsAtPos(view.state.selection.head, 1);
  } catch {
    return 0;
  }
  const top = scroller.getBoundingClientRect().top + scroller.clientTop;
  const bottom = top + scroller.clientHeight;
  // A field only a few lines tall keeps the caret's line whole before it keeps the margin.
  const clear = Math.max(0, Math.min(margin, (scroller.clientHeight - (caret.bottom - caret.top)) / 2));
  if (caret.bottom > bottom - clear) return caret.bottom - (bottom - clear);
  if (caret.top < top + clear) return -(top + clear - caret.top);
  return 0;
}

export function revealCaret(view: EditorView, scroller: HTMLElement, margin: number): void {
  const delta = planRevealCaret(view, scroller, margin);
  if (delta !== 0) scroller.scrollTop += delta;
}

/** The plugin: watches the text column's width and the scroller's height, both of which move the
 *  caret's line without an edit. `margin` is ProseMirror's own `scrollMargin` for this field. */
export function caretInView(margin: number): Plugin {
  return new Plugin({
    view(view) {
      if (typeof ResizeObserver !== "function") return {};
      // Set when the person scrolls the draft themselves (wheel, touch, the scrollbar); an edit or a
      // caret move clears it. While set, a rewrap leaves the scroll where they put it.
      let away = false;
      let stop: (() => void) | undefined;
      // The editor may be made before its element joins the field: it attaches on the first update
      // that finds the field around it.
      const attach = () => {
        const scroller = view.dom.closest<HTMLElement>(".acpmux-md-field");
        if (!scroller) return;
        const leave = () => {
          away = true;
        };
        // A press on the scrollbar's lane at the field's right edge, not on its padding (a padding
        // press places the caret, which clears `away` again).
        const scrollbarPress = (event: PointerEvent) => {
          if (event.target === scroller && event.offsetX >= scroller.clientWidth) away = true;
        };
        scroller.addEventListener("wheel", leave, { passive: true });
        scroller.addEventListener("touchmove", leave, { passive: true });
        scroller.addEventListener("pointerdown", scrollbarPress);
        let width = -1;
        let height = -1;
        const doc = scroller.ownerDocument;
        let pending = false;
        let active = true;
        const planSync = (fromObserver: boolean): (() => void) | undefined => {
          if (isPageHidden(doc)) {
            pending = true;
            return undefined;
          }
          pending = false;
          const nextWidth = view.dom.clientWidth;
          const nextHeight = scroller.clientHeight;
          if (fromObserver && nextWidth <= 0 && nextHeight <= 0) return undefined;
          if (nextWidth === width && nextHeight === height) return undefined;
          const first = width < 0;
          width = nextWidth;
          height = nextHeight;
          if (first || away || !view.hasFocus()) return undefined;
          // A move holds the text on the field's bottom edge (fieldGrowth.ts): the
          // caret's line comes into view with it.
          if (growthHoldsText(scroller)) return undefined;
          const delta = planRevealCaret(view, scroller, margin);
          if (delta === 0) return undefined;
          return () => {
            if (active && !away && scroller.isConnected) scroller.scrollTop += delta;
          };
        };
        const stopVisibility = onPageVisibilityChange((hidden) => {
          if (!hidden && pending) {
            pending = false;
            planSync(false)?.();
          }
        }, doc);
        const stopResize = observeElementsResize([view.dom, scroller], () => planSync(true));
        stop = () => {
          active = false;
          stopVisibility();
          stopResize();
          scroller.removeEventListener("wheel", leave);
          scroller.removeEventListener("touchmove", leave);
          scroller.removeEventListener("pointerdown", scrollbarPress);
        };
      };
      attach();
      return {
        update(next, previous) {
          if (!stop) attach();
          if (!next.state.doc.eq(previous.doc) || !next.state.selection.eq(previous.selection)) away = false;
        },
        destroy() {
          stop?.();
        },
      };
    },
  });
}
