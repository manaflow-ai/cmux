import { Plugin } from "@milkdown/kit/prose/state";
import type { EditorView } from "@milkdown/kit/prose/view";

// A typed key's caret scroll runs in the frame that draws the key, not in the key's own task.
// ProseMirror scrolls the caret into view inside every dispatch that asks for it (each typed
// character does): `coordsAtPos` and a rect per scrolling ancestor, a synchronous layout of the
// edit in WebKit. The edit's other DOM writes come after it (the composer's commit, the
// placeholder, the field's growth mark), so the frame laid the field out twice, once inside the
// key (goal typing-latency, the bench's `to_work`). Here a collapsed caret's scroll waits for the
// next animation frame and then runs ProseMirror's own scroll against that frame's layout, which
// the paint reuses: the caret is in view on the same frame as before, and the key does no layout.
// A selection (Shift-arrows, select all) keeps the immediate scroll, and an engine without
// `requestAnimationFrame` does too.

/** The plugin: defers ProseMirror's scroll-to-selection for a collapsed caret to the next frame. */
export function frameCaretScroll(): Plugin {
  let frame: number | undefined;
  let through = false;
  let target: EditorView | undefined;
  const run = () => {
    frame = undefined;
    const view = target;
    if (!view || view.isDestroyed) return;
    through = true;
    try {
      // ProseMirror's own scroll (the other handleScrollToSelection props still asked, a
      // NodeSelection's rect as before), called without a transaction: an empty
      // `tr.scrollIntoView()` dispatch ran the key's whole pipeline a second time (every plugin's
      // apply and appendTransaction, the plugin views, the field's update listener; two
      // whole-document walks per key in a long draft). The dispatch stays as the fallback for a
      // ProseMirror without the method.
      const scroll = (view as unknown as { scrollToSelection?: () => void }).scrollToSelection;
      if (typeof scroll === "function") scroll.call(view);
      else view.dispatch(view.state.tr.scrollIntoView());
    } finally {
      through = false;
    }
  };
  return new Plugin({
    props: {
      handleScrollToSelection(view) {
        if (through || typeof requestAnimationFrame !== "function" || !view.state.selection.empty) return false;
        target = view;
        frame ??= requestAnimationFrame(run);
        return true;
      },
    },
    view: () => ({
      destroy() {
        if (frame !== undefined) cancelAnimationFrame(frame);
        frame = undefined;
        target = undefined;
      },
    }),
  });
}
