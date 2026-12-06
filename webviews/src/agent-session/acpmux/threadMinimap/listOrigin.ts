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
///
/// One scroll around it is the exception: the rail is sticky at the top of the transcript scroller
/// (threadMinimap.css `.acpmux-minimap`), and that scroller moves every frame while a reply streams.
/// Dropping on it made each hover move measure again, so under load the hover read layout from script
/// as often as before (thread-rail-hover bench, ARMS=load TURN_MS=1000). A stuck sticky box doesn't
/// move when its scroller scrolls, so its scroller's scroll keeps the value and measures it again in
/// a task after that frame renders, when layout is clean, which corrects a box not yet stuck one frame
/// later. With no hover read since the last measure, nothing is measured: the next read does it.
const origins = new WeakMap<Element, number>();
const watched = new WeakSet<Element>();
/// Lists read since their origin was last measured: only those are measured again after a frame.
const read = new WeakSet<Element>();
/// Lists with a measure posted for after the next frame.
const posted = new WeakSet<Element>();
let resizes: ResizeObserver | undefined;

const drop = (node: Element) => origins.delete(node);
const measure = (node: HTMLElement) => node.getBoundingClientRect().top - node.scrollTop;

/// The sticky box holding `node` and the scroller it sticks in, read once (computed style, no layout).
function stickyScroller(node: HTMLElement): Element | undefined {
  const view = node.ownerDocument.defaultView;
  if (!view) return undefined;
  let sticky: Element | undefined;
  for (let at = node.parentElement; at; at = at.parentElement) {
    const style = view.getComputedStyle(at);
    if (!sticky) {
      if (style.position === "sticky") sticky = at;
      continue;
    }
    if (/(auto|scroll|hidden)/.test(`${style.overflowY} ${style.overflowX} ${style.overflow}`)) return at;
  }
  return undefined;
}

/// Runs `run` in a task after the next frame renders (as scrollers.ts installScrollerProximity);
/// without MessageChannel, in the frame callback.
function afterFrame(view: Window, run: () => void): void {
  view.requestAnimationFrame(() => {
    const Channel = (view as Window & { MessageChannel?: typeof MessageChannel }).MessageChannel;
    if (typeof Channel !== "function") return run();
    const channel = new Channel();
    channel.port1.onmessage = () => {
      channel.port1.close();
      run();
    };
    channel.port2.postMessage(null);
  });
}

function watch(node: HTMLElement): void {
  if (watched.has(node)) return;
  watched.add(node);
  const view = node.ownerDocument.defaultView;
  // The list's own scroll, or one of a box holding it (the page's), moves its origin; scroll events
  // don't bubble, so one capturing listener on the document hears them all. A scroller beside it (the
  // transcript, which scrolls every frame while the chat streams) doesn't move it and keeps the cache.
  const doc = node.ownerDocument;
  const stuckIn = stickyScroller(node);
  doc.addEventListener(
    "scroll",
    (event) => {
      const target = event.target as Node | null;
      if (target !== doc && !(target && typeof target.contains === "function" && target.contains(node))) return;
      if (target !== stuckIn || !view || typeof view.requestAnimationFrame !== "function") return void drop(node);
      if (!origins.has(node)) return;
      if (!read.has(node)) return void drop(node);
      if (posted.has(node)) return;
      posted.add(node);
      afterFrame(view, () => {
        posted.delete(node);
        if (!origins.has(node) || !node.isConnected) return;
        read.delete(node);
        origins.set(node, measure(node));
      });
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
  read.add(node);
  const cached = origins.get(node);
  if (cached !== undefined) return cached;
  watch(node);
  const origin = measure(node);
  origins.set(node, origin);
  return origin;
}

/// The rail was placed anew (its top, height or list offset changed): the next read measures.
export function dropListOrigin(node: Element | null | undefined): void {
  if (node) drop(node);
}
