/// The rail list's content origin in client coordinates (its box top less its scrollTop), kept between
/// pointer moves so hovering the rail reads no layout.
///
/// Every pointermove over the rail mapped the pointer to a row with `getBoundingClientRect()` and
/// `scrollTop`, three to four times per move (the tick-content check, the hover wave, the row under
/// the pointer). While the chat streams, each frame's transcript commit has just dirtied layout, so the
/// first of those reads laid out the whole transcript inside the input handler, and the frame laid it
/// out again after the hover render: the rail's hover cost grew with the event rate (Leo, 2026-11-30:
/// "me scrolling through the scroll rail and hovering shouldnt be lagging so hard"). The thread rail
/// hover bench (bench/thread-rail-hover.bench.ts) counted 340 forced layouts idle and 2,217 at 120
/// events/s over the same sweep.
///
/// The origin moves only when the list scrolls, something scrolls around it, the window or the list
/// resizes, or the rail is placed anew; each of those drops the cached value (`dropListOrigin` for the
/// last, from the rail's commit), and the next read measures once.
const origins = new WeakMap<Element, number>();
const watched = new WeakSet<Element>();
let resizes: ResizeObserver | undefined;

const drop = (node: Element) => origins.delete(node);

function watch(node: HTMLElement): void {
  if (watched.has(node)) return;
  watched.add(node);
  const view = node.ownerDocument.defaultView;
  // The list's own scroll, or one of a box holding it (the page's), moves its origin; scroll events
  // don't bubble, so one capturing listener on the document hears them all. A scroller beside it (the
  // transcript, which scrolls every frame while the chat streams) doesn't move it and keeps the cache.
  const doc = node.ownerDocument;
  doc.addEventListener(
    "scroll",
    (event) => {
      const target = event.target;
      if (target === doc || (target instanceof Node && target.contains(node))) drop(node);
    },
    { capture: true, passive: true },
  );
  view?.addEventListener("resize", () => drop(node), { passive: true });
  if (typeof ResizeObserver === "function") {
    resizes ??= new ResizeObserver((entries) => {
      for (const entry of entries) drop(entry.target);
    });
    resizes.observe(node);
  }
}

/// The client y of row 0's top in `node`, measured at most once between moves of the list.
export function listOrigin(node: HTMLElement): number {
  const cached = origins.get(node);
  if (cached !== undefined) return cached;
  watch(node);
  const origin = node.getBoundingClientRect().top - node.scrollTop;
  origins.set(node, origin);
  return origin;
}

/// The rail was placed anew (its top, height or list offset changed): the next read measures.
export function dropListOrigin(node: Element | null | undefined): void {
  if (node) drop(node);
}
