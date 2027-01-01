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
/// The origin moves only when the list scrolls, something outside the sticky rail's own transcript
/// scroller scrolls, the window or the list resizes, or the rail is placed anew; each of those drops
/// the cached value (`dropListOrigin` for the last, from the rail's commit), and the next read
/// measures once. One shared watcher per document tracks every live rail list and detaches as soon as
/// none remain connected, so chat switches never leak global scroll/resize listeners.
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

const origins = new WeakMap<Element, number>();
const stickyHosts = new WeakMap<Element, Element | null>();
const CAPTURE_PASSIVE_OPTIONS: AddEventListenerOptions = { capture: true, passive: true };
const PASSIVE_OPTIONS: AddEventListenerOptions = { passive: true };

type DocWatcher = {
  doc: Document;
  view: Window | null;
  nodes: Set<HTMLElement>;
  attached: boolean;
  dirtyWhileHidden: boolean;
  stopVisibility?: () => void;
  onScroll: (event: Event) => void;
  onResize: () => void;
  resizes: ResizeObserver | undefined;
};

const watchers = new WeakMap<Document, DocWatcher>();

const drop = (node: Element) => origins.delete(node);

function resolveStickyHost(node: HTMLElement): Element | null {
  return node.closest(".acpmux-minimap")?.parentElement ?? null;
}

function detach(watcher: DocWatcher): void {
  if (!watcher.attached) return;
  watcher.attached = false;
  watcher.dirtyWhileHidden = false;
  watcher.stopVisibility?.();
  watcher.stopVisibility = undefined;
  watcher.doc.removeEventListener("scroll", watcher.onScroll, true);
  watcher.view?.removeEventListener("resize", watcher.onResize);
}

function pruneNode(watcher: DocWatcher, node: HTMLElement): void {
  watcher.nodes.delete(node);
  watcher.resizes?.unobserve(node);
  drop(node);
  stickyHosts.delete(node);
  if (watcher.nodes.size === 0) detach(watcher);
}

function getWatcher(doc: Document): DocWatcher {
  let watcher = watchers.get(doc);
  if (watcher) return watcher;
  const view = doc.defaultView;
  const nodes = new Set<HTMLElement>();
  const onScroll = (event: Event) => {
    if (nodes.size === 0) return;
    if (isPageHidden(doc)) {
      watcher!.dirtyWhileHidden = true;
      return;
    }
    const target = event.target;
    const targetNode = target instanceof Node ? target : null;
    for (const node of nodes) {
      if (!node.isConnected) {
        pruneNode(watcher!, node);
        continue;
      }
      if (target === doc || target === node) {
        drop(node);
        continue;
      }
      if (targetNode) {
        // `.acpmux-minimap` is `position: sticky; top: 0` inside `.acpmux-scroll`: scrolling the
        // transcript does not move the sticky rail's client Y (matching PreviewCard.tsx). Dropping
        // the cache on transcript scrolls invalidated `listOrigin` on every 120Hz scroll frame.
        const host = stickyHosts.get(node);
        if (host && targetNode === host) continue;
        if (targetNode.contains(node)) drop(node);
      }
    }
  };
  const onResize = () => {
    if (isPageHidden(doc)) {
      watcher!.dirtyWhileHidden = true;
      return;
    }
    for (const node of nodes) {
      if (!node.isConnected) {
        pruneNode(watcher!, node);
        continue;
      }
      drop(node);
    }
  };
  const Observer = view?.ResizeObserver ?? (typeof ResizeObserver === "function" ? ResizeObserver : undefined);
  const resizes = Observer
    ? new Observer((entries) => {
        if (isPageHidden(doc)) {
          watcher!.dirtyWhileHidden = true;
          return;
        }
        for (let i = 0; i < entries.length; i += 1) {
          const target = entries[i]!.target as HTMLElement;
          if (!target.isConnected) pruneNode(watcher!, target);
          else drop(target);
        }
      })
    : undefined;
  watcher = { doc, view, nodes, attached: false, dirtyWhileHidden: false, onScroll, onResize, resizes };
  watchers.set(doc, watcher);
  return watcher;
}

function watch(node: HTMLElement): void {
  const watcher = getWatcher(node.ownerDocument);
  if (watcher.nodes.has(node)) {
    const cachedHost = stickyHosts.get(node);
    if (cachedHost === undefined || (cachedHost !== null && !cachedHost.isConnected)) {
      stickyHosts.set(node, resolveStickyHost(node));
    }
    return;
  }
  stickyHosts.set(node, resolveStickyHost(node));
  watcher.nodes.add(node);
  watcher.resizes?.observe(node);
  if (!watcher.attached) {
    watcher.attached = true;
    watcher.doc.addEventListener("scroll", watcher.onScroll, CAPTURE_PASSIVE_OPTIONS);
    watcher.view?.addEventListener("resize", watcher.onResize, PASSIVE_OPTIONS);
    if (typeof watcher.doc.addEventListener === "function") {
      watcher.stopVisibility = onPageVisibilityChange((hidden) => {
        if (hidden || !watcher.dirtyWhileHidden) return;
        watcher.dirtyWhileHidden = false;
        for (const tracked of watcher.nodes) {
          if (!tracked.isConnected) pruneNode(watcher, tracked);
          else drop(tracked);
        }
      }, watcher.doc);
    }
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
  if (!node) return;
  drop(node);
  if (!node.isConnected && node instanceof HTMLElement) {
    const watcher = watchers.get(node.ownerDocument);
    if (watcher && watcher.nodes.has(node)) pruneNode(watcher, node);
  }
}
