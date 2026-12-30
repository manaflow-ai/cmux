// A rail's hover card never stays over the text the reader is scrolling. Leo's report: the card, its
// prompt and bookmark, sat over the reply's lines; "bro the text getting overly hidden bug is here
// again". The card followed a still pointer: with the pointer parked on the rail, each wheel of the
// transcript moved the ticks under it, and the card re-opened on the row now under the pointer, over
// the words being read (ThreadMinimap.tsx `followPointer`; the full-height map's card just stayed).
// So a wheel that moves the transcript puts the card away, as macOS and the web put a tooltip away
// on scroll, and it comes back only when the pointer moves on the rail again. The wheel the rail
// keeps for itself (its own list, railWheel.ts, or its edge strip) is browsing the rail: the card
// follows that as before. The rail (ThreadMinimap.tsx) uses this. No imports but
// railWheel.ts, so a test reads it with no DOM.
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { railOwnsWheel } from "./railWheel";

/// Listens on the transcript `scroller`, in the capture phase so it hears the wheel before anything
/// below can stop it, and calls `hide` for each wheel that scrolls the transcript: not a pinch, not
/// mostly sideways, not one the rail owns (`railOwnsWheel`, or `railKeeps` for its target). A wheel
/// forwarded from over the card (wheelPassThrough.ts) reaches the scroller too, so it hides it.
/// `hide` gets where the pointer was (`ReaderQuiet.hold`). Returns the remover.
export function hideOnReaderWheel(
  scroller: EventTarget,
  hide: (at: { x: number; y: number }) => void,
  railKeeps: (target: EventTarget | null) => boolean = () => false,
): () => void {
  const wheel = (event: Event) => {
    const { ctrlKey, deltaX = 0, deltaY = 0, clientX = 0, clientY = 0 } = event as Partial<WheelEvent>;
    if (ctrlKey || Math.abs(deltaY) <= Math.abs(deltaX)) return;
    if (railOwnsWheel(event) || railKeeps(event.target)) return;
    hide({ x: clientX, y: clientY });
  };
  const doc =
    (scroller as { ownerDocument?: Document | null }).ownerDocument ??
    (typeof document === "undefined" ? undefined : document);
  let attached = false;
  const attach = () => {
    if (attached) return;
    attached = true;
    scroller.addEventListener("wheel", wheel, { capture: true, passive: true });
  };
  const detach = () => {
    if (!attached) return;
    attached = false;
    scroller.removeEventListener("wheel", wheel, { capture: true });
  };
  if (!isPageHidden(doc)) attach();
  const stopVisibility = onPageVisibilityChange((hidden) => {
    if (hidden) detach();
    else attach();
  }, doc);
  return () => {
    stopVisibility();
    detach();
  };
}

/// How far (CSS px) the pointer moves before the card it put away may come back. Chromium sends a
/// pointer event at the same spot once a scroll settles (the ticks moved under the pointer); that is
/// not the reader reaching for the rail, so the card stays away.
export const QUIET_SLOP = 2;

/// The card put away by a reader's wheel stays away until the pointer moves: `hold` at the wheel,
/// `moved` from each pointer event on the rail (true when the card may show for it).
export class ReaderQuiet {
  private at: { x: number; y: number } | undefined;

  get quiet() {
    return this.at !== undefined;
  }

  hold(at: { x: number; y: number }) {
    this.at = at;
  }

  moved(x: number, y: number): boolean {
    const at = this.at;
    if (at === undefined) return true;
    if (Math.abs(x - at.x) < QUIET_SLOP && Math.abs(y - at.y) < QUIET_SLOP) return false;
    this.at = undefined;
    return true;
  }

  clear() {
    this.at = undefined;
  }
}
