// The right edge of a block that scrolls sideways (a Shell command's body, a Markdown code block,
// a diff card, a wide table) fades out while more of its lines lie past that edge, so nothing reads
// as cut off (Leo 2026-10-28, on a diff whose last word sat hard against the frame). Scrolled to
// the end, the fade goes and the last character shows whole.
//
// `SIDEWAYS_ATTRIBUTE` marks the box whenever its content is wider than it, scrolled or not: the
// box's own horizontal scrollbar (a table, a Shell body) only shows while it has sideways overflow
// (and the app leaves a swipe over it to the page, PageInputReadiness `sideways`).
// A reply's table also fades its left edge once scrolled (`MORE_LEFT`, conversation.css).
import {
  followShownScrollerFade,
  installSidewaysScrollers,
  MORE_LEFT_ATTRIBUTE,
  MORE_RIGHT_ATTRIBUTE,
  SIDEWAYS_ATTRIBUTE,
  SIDEWAYS_INK,
  SIDEWAYS_SCROLLER_ATTRIBUTE,
  sidewaysEdges,
} from "../../../scrollers";
import { createSharedResizeBatchObserver } from "../../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { MORE_BELOW, moreBelow } from "./moreBelow";

/// On a sideways scroller while content lies past its right edge.
export const MORE_RIGHT = MORE_RIGHT_ATTRIBUTE;
/// On a sideways scroller while content lies past its left edge (it was scrolled).
export const MORE_LEFT = MORE_LEFT_ATTRIBUTE;

const NOOP = () => {};
const PASSIVE_SCROLL_OPTIONS: AddEventListenerOptions = { passive: true };
const MUTATION_OPTIONS: MutationObserverInit = { childList: true, subtree: true, characterData: true };

type BoxSnapshot = {
  box: Element;
  left: boolean;
  right: boolean;
  hasSideways: boolean;
  checkBelow: boolean;
  below: boolean;
};

/// Reads all layout metrics for `box` up front without writing any DOM attributes.
function readBox(box: Element): BoxSnapshot {
  const scrollLeft = box.scrollLeft;
  const clientWidth = box.clientWidth;
  const scrollWidth = box.scrollWidth;
  const edges = sidewaysEdges({ scrollLeft, clientWidth, scrollWidth });
  const checkBelow = box.hasAttribute("data-code");
  return {
    box,
    left: edges.left,
    right: edges.right,
    hasSideways: clientWidth < scrollWidth - 0.5,
    checkBelow,
    below: checkBelow ? moreBelow(box) : false,
  };
}

function setAttrIfChanged(box: Element, attr: string, next: boolean): void {
  if (box.hasAttribute(attr) !== next) box.toggleAttribute(attr, next);
}

/// Applies the measured edge/overflow attributes for `snap`, skipping no-op attribute writes.
function writeBox(snap: BoxSnapshot): void {
  setAttrIfChanged(snap.box, MORE_LEFT, snap.left);
  setAttrIfChanged(snap.box, MORE_RIGHT, snap.right);
  setAttrIfChanged(snap.box, SIDEWAYS_ATTRIBUTE, snap.hasSideways);
  if (snap.checkBelow) setAttrIfChanged(snap.box, MORE_BELOW, snap.below);
}

/// Two-phase read-then-write flush across `boxes`: reads every box's scroll/client geometry before
/// mutating any attribute so neither intra-box checks (`MORE_LEFT`/`MORE_RIGHT` -> `SIDEWAYS` ->
/// `MORE_BELOW`) nor multi-box batches (mount, `ResizeObserver`, rAF `flush`) force interleaved
/// style recalculations and layouts.
function flushBox(box: Element): void {
  writeBox(readBox(box));
}

function flushBoxes(boxes: Iterable<Element>): void {
  const snapshots: BoxSnapshot[] = [];
  for (const box of boxes) snapshots.push(readBox(box));
  for (let i = 0; i < snapshots.length; i += 1) writeBox(snapshots[i]!);
}

/// Keeps `MORE_LEFT`, `MORE_RIGHT` and `SIDEWAYS_ATTRIBUTE` current on `container` and on every Pierre code
/// box inside it (its sideways scrollers, `[data-code]` in the shadow roots Pierre draws in): on
/// each scroll and size change of one, and once a frame for the boxes whose lines changed.
///
/// Only mount walks the whole block. A change (a streamed token, a new line, Pierre drawing) marks
/// the box it is in, takes in only the nodes it added and lets go of those it removed, a removed
/// host's shadow root and all: no work per change grows with the block's lines, and nothing it
/// watched outlives its place in the block (Codex review of #23967). Its frame, its observers and
/// its listeners end with the returned stop function.
export function watchSideways(container: HTMLElement): () => void {
  // The page's desktop layer installs it at start (installScrollers); a page without one gets it here.
  installSidewaysScrollers(container.ownerDocument);
  const view = container.ownerDocument.defaultView;
  /// Each watched box: its scroll listener, the elements observed for resize, and its thumb-fade stop.
  const watched = new Map<Element, { onScroll: () => void; sized: Element[]; unfade: () => void }>();
  /// Maps each ResizeObserver target (`box` and its direct children) back to its owning watched `box`.
  const targetToBox = new Map<Element, Element>();
  /// Boxes whose lines changed since the last frame.
  const dirty = new Set<Element>();
  /// Custom elements without their shadow root yet: Pierre attaches it as it draws.
  const hosts = new Set<Element>();
  /// The change observer of `container` and of each shadow root in it, so one leaves with its host.
  const observers = new Map<Node, MutationObserver>();
  const doc = container.ownerDocument;
  let frame: number | undefined;
  const scheduleFlush = () => {
    if (frame !== undefined || isPageHidden(doc)) return;
    if (view?.requestAnimationFrame) {
      frame = view.requestAnimationFrame(flush);
    } else {
      flush();
    }
  };
  const resize = createSharedResizeBatchObserver((entries) => {
    if (entries.length === 1) {
      const target = entries[0]!.target;
      if (!hosts.has(target)) {
        const owner = targetToBox.get(target);
        if (owner && watched.has(owner)) {
          if (isPageHidden(doc)) dirty.add(owner);
          else flushBox(owner);
        }
        return;
      }
    }
    let batch: Set<Element> | undefined;
    for (let i = 0; i < entries.length; i += 1) {
      const target = entries[i]!.target;
      const owner = targetToBox.get(target);
      if (owner && watched.has(owner)) {
        if (!batch) batch = new Set();
        batch.add(owner);
      }
      if (hosts.has(target)) {
        if (!batch) batch = new Set();
        adopt(target, batch);
      }
    }
    if (batch && batch.size > 0) {
      if (isPageHidden(doc)) {
        for (const box of batch) dirty.add(box);
      } else if (batch.size === 1) {
        flushBox(batch.values().next().value!);
      } else {
        flushBoxes(batch);
      }
    }
  });
  const observe = (root: Node) => {
    if (!view?.MutationObserver || observers.has(root)) return;
    const observer = new view.MutationObserver(changed);
    observer.observe(root, MUTATION_OPTIONS);
    observers.set(root, observer);
  };
  const watch = (box: Element, pending?: Set<Element>) => {
    if (watched.has(box)) return;
    const onScroll = () => {
      dirty.add(box);
      scheduleFlush();
    };
    const boxChildren = box.children;
    const sized: Element[] = [box];
    for (let i = 0; i < boxChildren.length; i += 1) sized.push(boxChildren[i]!);
    // A page-side sideways box (a table, a Shell body) fades its thumb in and out by script: WebKit
    // never steps a CSS transition on a scrollbar part. Pierre's shadow-root boxes keep their own.
    const unfade = box.hasAttribute(SIDEWAYS_SCROLLER_ATTRIBUTE)
      ? followShownScrollerFade(box as HTMLElement, SIDEWAYS_INK)
      : NOOP;
    watched.set(box, { onScroll, sized, unfade });
    box.addEventListener("scroll", onScroll, PASSIVE_SCROLL_OPTIONS);
    for (let i = 0; i < sized.length; i += 1) {
      const element = sized[i]!;
      targetToBox.set(element, box);
      resize?.observe(element);
    }
    if (pending) pending.add(box);
    else flushBox(box);
  };
  /// Stops watching `element`, and everything in its shadow root if it hosts one.
  function forget(element: Element) {
    const box = watched.get(element);
    if (box) {
      element.removeEventListener("scroll", box.onScroll);
      box.unfade();
      const sizedList = box.sized;
      for (let i = 0; i < sizedList.length; i += 1) {
        const sized = sizedList[i]!;
        if (targetToBox.get(sized) === element) targetToBox.delete(sized);
        resize?.unobserve(sized);
      }
      watched.delete(element);
      dirty.delete(element);
    }
    if (hosts.delete(element)) resize?.unobserve(element);
    const shadow = element.shadowRoot;
    const observer = shadow && observers.get(shadow);
    if (!observer) return;
    observer.disconnect();
    observers.delete(shadow);
    walkElements(shadow, forget);
  }
  /// A shadow host: its root's code boxes, and the root's own changes. One without a root yet
  /// waits in `hosts` until it resizes or the next frame.
  function adopt(host: Element, pending?: Set<Element>) {
    const shadow = host.shadowRoot;
    if (!shadow) {
      if (!hosts.has(host)) {
        hosts.add(host);
        resize?.observe(host);
      }
      return;
    }
    if (hosts.delete(host)) resize?.unobserve(host);
    if (observers.has(shadow)) return;
    observe(shadow);
    take(shadow, pending);
  }
  const visit = (element: Element, pending?: Set<Element>) => {
    if (element.hasAttribute("data-code")) watch(element, pending);
    if (element.shadowRoot || element.localName.includes("-")) adopt(element, pending);
  };
  /// Walks descendant elements without allocating a NodeList; short-circuits leaf elements in O(1).
  function walkElements(parent: ParentNode, fn: (element: Element) => void) {
    for (let child = parent.firstElementChild; child; child = child.nextElementSibling) {
      fn(child);
      if (child.firstElementChild) walkElements(child, fn);
    }
  }
  function walkVisit(parent: ParentNode, pending?: Set<Element>) {
    for (let child = parent.firstElementChild; child; child = child.nextElementSibling) {
      visit(child, pending);
      if (child.firstElementChild) walkVisit(child, pending);
    }
  }
  /// `node` and what lies under it: an added node, a shadow root, or the block at mount.
  function take(node: Node, pending?: Set<Element>) {
    if (node.nodeType === 1) {
      const element = node as Element;
      visit(element, pending);
      if (!element.firstElementChild) return;
      walkVisit(element, pending);
      return;
    }
    if (node.nodeType !== 11) return;
    walkVisit(node as ParentNode, pending);
  }
  /// A removed node and what lies under it, shadow roots too.
  function drop(node: Node) {
    if (node.nodeType !== 1) return;
    const element = node as Element;
    forget(element);
    if (!element.firstElementChild) return;
    walkElements(element, forget);
  }
  function changed(records: MutationRecord[]) {
    for (let i = 0; i < records.length; i += 1) {
      const record = records[i]!;
      if (watched.size > 1) {
        const at = record.target.nodeType === 1 ? (record.target as Element) : record.target.parentElement;
        const box = at?.closest("[data-code]");
        dirty.add(box && watched.has(box) ? box : container);
      } else {
        dirty.add(container);
      }
      const added = record.addedNodes;
      if (added.length > 0) {
        for (let j = 0; j < added.length; j += 1) take(added[j]!, dirty);
      }
      const removed = record.removedNodes;
      if (removed.length > 0 && (watched.size > 1 || hosts.size > 0 || observers.size > 1)) {
        for (let j = 0; j < removed.length; j += 1) drop(removed[j]!);
      }
    }
    scheduleFlush();
  }
  function flush() {
    frame = undefined;
    if (hosts.size > 0) {
      for (const host of hosts) adopt(host, dirty);
    }
    if (dirty.size === 1) {
      const only = dirty.values().next().value!;
      dirty.clear();
      if (watched.has(only)) flushBox(only);
    } else if (dirty.size > 1) {
      const batch: Element[] = [];
      for (const box of dirty) if (watched.has(box)) batch.push(box);
      dirty.clear();
      if (batch.length === 1) flushBox(batch[0]!);
      else if (batch.length > 1) flushBoxes(batch);
    }
  }
  const initial = new Set<Element>();
  watch(container, initial);
  const stopVisibility = onPageVisibilityChange((hidden) => {
    if (hidden) {
      if (frame !== undefined) {
        view?.cancelAnimationFrame(frame);
        frame = undefined;
      }
    } else if (dirty.size > 0 || hosts.size > 0) {
      scheduleFlush();
    }
  }, doc);
  observe(container);
  take(container, initial);
  if (initial.size > 0) flushBoxes(initial);
  return () => {
    stopVisibility();
    if (frame !== undefined) {
      view?.cancelAnimationFrame(frame);
      frame = undefined;
    }
    for (const observer of observers.values()) observer.disconnect();
    observers.clear();
    resize?.disconnect();
    for (const [box, { onScroll, unfade }] of watched) {
      box.removeEventListener("scroll", onScroll);
      unfade();
    }
    watched.clear();
    targetToBox.clear();
    dirty.clear();
    hosts.clear();
  };
}

/// Added to the `unsafeCSS` of Pierre's diff and code in a transcript block: a wrapped line hangs
/// under its first row (the continuation starts two characters further in), an unwrapped row
/// that runs past the right edge fades out there while it does, and a long block (`--cv-block-cut`,
/// conversation.css) cuts the code box too, which then scrolls down itself, so the box's sideways
/// scrollbar sits at the cut's bottom, in view, rather than under the last line past it. Its bottom
/// fades above that scrollbar's lane while more lines lie under it (`MORE_BELOW`).
export const PIERRE_BLOCK_CSS = /* css */ `
[data-overflow="wrap"] [data-line] { padding-inline-start: 4ch; text-indent: -2ch; }
[data-code][${MORE_RIGHT}] { mask-image: linear-gradient(to left, transparent, #000 32px); }
[data-code] { max-height: var(--cv-block-cut, none); overflow-y: auto; }
[data-code][${MORE_BELOW}] {
  mask-image:
    linear-gradient(to bottom, #000 calc(100% - 28px - var(--cv-lane, 0px)), transparent calc(100% - var(--cv-lane, 0px)), #000 calc(100% - var(--cv-lane, 0px))),
    linear-gradient(to left, transparent, #000 var(--cv-more-right-fade, 0px));
  mask-composite: intersect;
}
[data-code][${MORE_BELOW}][${MORE_RIGHT}] { --cv-more-right-fade: 32px; }
`;
