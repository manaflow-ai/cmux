// A tool output's vertical edge. Observe only this body; streaming a sibling call never walks
// this output's lines. Resize notifications share one ResizeObserver per window, scroll and
// mutation updates coalesce to one read per animation frame, and expanded streaming outputs
// reuse their observed compact cap height instead of flipping `data-preview` back and forth
// every frame.

import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { MORE_ABOVE } from "./moreBelow";

type SharedResize = {
  observer: ResizeObserver;
  callbacks: WeakMap<Element, Set<() => void>>;
};

const sharedResizes = new WeakMap<Window & typeof globalThis, SharedResize>();
const PASSIVE_SCROLL: AddEventListenerOptions = { passive: true };
const OUTPUT_OBSERVE_OPTS: MutationObserverInit = {
  childList: true,
  characterData: true,
  subtree: true,
  attributes: true,
  attributeFilter: ["data-preview", "data-wrap"],
};

function sharedResizeObserver(view: Window & typeof globalThis): SharedResize | undefined {
  const existing = sharedResizes.get(view);
  if (existing) return existing;
  const Observer = view.ResizeObserver;
  if (!Observer) return undefined;
  const callbacks = new WeakMap<Element, Set<() => void>>();
  const observer = new Observer((entries) => {
    if (entries.length === 1) {
      const listeners = callbacks.get(entries[0]!.target);
      if (!listeners || listeners.size === 0) return;
      if (listeners.size === 1) {
        listeners.values().next().value!();
        return;
      }
      const snap = Array.from(listeners);
      for (let i = 0; i < snap.length; i += 1) if (listeners.has(snap[i]!)) snap[i]!();
      return;
    }
    const fired = new Set<() => void>();
    for (let i = 0; i < entries.length; i += 1) {
      const listeners = callbacks.get(entries[i]!.target);
      if (!listeners) continue;
      for (const fn of listeners) fired.add(fn);
    }
    for (const fn of fired) fn();
  });
  const shared: SharedResize = { observer, callbacks };
  sharedResizes.set(view, shared);
  return shared;
}

function observeSharedResize(shared: SharedResize, target: Element, cb: () => void): () => void {
  let set = shared.callbacks.get(target);
  if (!set) {
    set = new Set();
    shared.callbacks.set(target, set);
    shared.observer.observe(target);
  }
  set.add(cb);
  return () => {
    const cur = shared.callbacks.get(target);
    if (!cur) return;
    cur.delete(cb);
    if (cur.size === 0) {
      shared.callbacks.delete(target);
      shared.observer.unobserve(target);
    }
  };
}

export function watchOutputViewport(node: HTMLElement, onOverflow: (overflow: boolean) => void): () => void {
  const view = node.ownerDocument.defaultView;
  let frame: number | undefined;
  let edgeFrame: number | undefined;
  let alive = true;
  let lastMoreBelow: boolean | undefined;
  let lastMoreAbove: boolean | undefined;
  let lastOverflow: boolean | undefined;
  // Compact (`data-preview="cut"`) clientHeight captured while overflowing, so an expanded
  // (`data-preview="all"`) streaming output can verify it still exceeds the compact cap with a
  // single geometry read instead of toggling `data-preview` and forcing two reflows per frame.
  let cutCapHeight: number | undefined;

  const setMoreBelow = (next: boolean) => {
    if (lastMoreBelow === next) return;
    lastMoreBelow = next;
    node.toggleAttribute("data-more-below", next);
  };

  const setMoreAbove = (next: boolean) => {
    if (lastMoreAbove === next) return;
    lastMoreAbove = next;
    node.toggleAttribute(MORE_ABOVE, next);
  };

  const applyEdge = (height: number, client: number, scrollTop = node.scrollTop) => {
    const overflow = height > client + 1;
    setMoreBelow(overflow && scrollTop + client < height - 1);
    setMoreAbove(overflow && scrollTop > 1);
  };

  const edge = () => {
    if (!alive) return;
    const height = node.scrollHeight;
    const client = node.clientHeight;
    applyEdge(height, client);
  };

  let pendingMeasure = false;
  let pendingEdge = false;
  const doc = node.ownerDocument;
  const scheduleEdge = () => {
    if (!alive) return;
    if (isPageHidden(doc)) {
      pendingEdge = true;
      return;
    }
    if (view?.requestAnimationFrame) {
      if (edgeFrame !== undefined) return;
      edgeFrame = view.requestAnimationFrame(() => {
        edgeFrame = undefined;
        edge();
      });
    } else {
      edge();
    }
  };

  const emitOverflow = (overflow: boolean) => {
    if (lastOverflow === overflow) return;
    lastOverflow = overflow;
    onOverflow(overflow);
  };

  const measure = () => {
    if (!alive) return;
    const expanded = node.dataset.preview === "all";
    if (!expanded) {
      const height = node.scrollHeight;
      const client = node.clientHeight;
      const overflow = height > client + 1;
      if (overflow && client > 0) cutCapHeight = client;
      emitOverflow(overflow);
      applyEdge(height, client);
      return;
    }
    if (cutCapHeight !== undefined) {
      const height = node.scrollHeight;
      const client = node.clientHeight;
      if (height > cutCapHeight + 1) {
        emitOverflow(true);
        applyEdge(height, client);
        return;
      }
    }
    // Measure the compact cap even while expanded: its own content or width may have shrunk.
    // Restore the attribute before paint, and discard only these synchronous observer records.
    const scrollTop = node.scrollTop;
    node.dataset.preview = "cut";
    const cutHeight = node.scrollHeight;
    const cutClient = node.clientHeight;
    const overflow = cutHeight > cutClient + 1;
    if (overflow && cutClient > 0) cutCapHeight = cutClient;
    node.dataset.preview = "all";
    node.scrollTop = scrollTop;
    observer?.takeRecords();
    emitOverflow(overflow);
    edge();
  };

  const schedule = () => {
    if (!alive) return;
    if (isPageHidden(doc)) {
      pendingMeasure = true;
      return;
    }
    if (frame !== undefined) return;
    if (view?.requestAnimationFrame) {
      frame = view.requestAnimationFrame(() => {
        frame = undefined;
        measure();
      });
    } else {
      measure();
    }
  };

  const invalidateAndSchedule = () => {
    cutCapHeight = undefined;
    schedule();
  };

  const observer =
    view &&
    new view.MutationObserver((records) => {
      for (let i = 0; i < records.length; i += 1) {
        const record = records[i]!;
        if (record.type === "attributes" && record.attributeName === "data-wrap") {
          cutCapHeight = undefined;
          break;
        }
      }
      schedule();
    });
  observer?.observe(node, OUTPUT_OBSERVE_OPTS);

  const unobserveResize: (() => void)[] = [];
  const shared = view ? sharedResizeObserver(view) : undefined;
  if (shared) {
    unobserveResize.push(observeSharedResize(shared, node, invalidateAndSchedule));
    if (node.firstElementChild) {
      unobserveResize.push(observeSharedResize(shared, node.firstElementChild, invalidateAndSchedule));
    }
  }

  const stopVisibility = onPageVisibilityChange((hidden) => {
    if (!alive) return;
    if (hidden) {
      if (frame !== undefined) {
        view?.cancelAnimationFrame(frame);
        frame = undefined;
        pendingMeasure = true;
      }
      if (edgeFrame !== undefined) {
        view?.cancelAnimationFrame(edgeFrame);
        edgeFrame = undefined;
        pendingEdge = true;
      }
    } else if (pendingMeasure) {
      pendingMeasure = false;
      pendingEdge = false;
      schedule();
    } else if (pendingEdge) {
      pendingEdge = false;
      scheduleEdge();
    }
  }, doc);
  node.addEventListener("scroll", scheduleEdge, PASSIVE_SCROLL);
  if (isPageHidden(doc)) pendingMeasure = true;
  else measure();
  return () => {
    alive = false;
    stopVisibility();
    if (frame !== undefined) view?.cancelAnimationFrame(frame);
    if (edgeFrame !== undefined) view?.cancelAnimationFrame(edgeFrame);
    observer?.disconnect();
    for (let i = 0; i < unobserveResize.length; i += 1) unobserveResize[i]!();
    node.removeEventListener("scroll", scheduleEdge);
  };
}
