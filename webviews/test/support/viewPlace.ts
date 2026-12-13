import { userScrollIntent } from "../../src/agent-session/acpmux/conversation/userScroll";

/// The view's exact offset into the chat, in px. The anchored list writes the scroller a whole px
/// and puts the rest of the px on the thread's top (list/listEngine.ts `write`), so a view 1498.5 px
/// in reads 1499 on the scroller with the thread 0.5 px down. The shipped list writes the exact
/// offset and moves no thread: there this is the scroller's own offset.
export function viewOffset(scroller: HTMLElement): number {
  const top = Number.parseFloat(scroller.querySelector<HTMLElement>(".acpmux-thread")?.style.top ?? "") || 0;
  return scroller.scrollTop - (top - Math.floor(top));
}

/// Counts the inputs the transcript takes as the reader's own. Both lists hear them from the
/// scroller's one input signal (conversation/userScroll.ts), which is what this counts.
export function readerInputs(scroller: HTMLElement) {
  let count = 0;
  const stop = userScrollIntent(scroller).subscribe((event) => void (event && (count += 1)));
  return {
    get count() {
      return count;
    },
    clear: () => void (count = 0),
    stop,
  };
}
