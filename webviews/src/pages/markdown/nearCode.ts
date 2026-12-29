// Which code blocks are near the markdown editor's viewport (editor.ts, codeHighlightPlugin). Coloring
// a block loads its language's grammar and tokenizes it on the main thread, so the editor colors only
// the blocks near what the reader sees: a long file with code in many languages opens without
// coloring code nobody has scrolled to, and a block is colored a screen before it scrolls in.

import { hasIntersectionObserver, observeElementIntersection } from "../../ui/sharedIntersectionObserver";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

/** The nearest ancestor that scrolls vertically, or null for the page itself. */
function scrollParent(element: Element): Element | null {
  for (let at = element.parentElement; at; at = at.parentElement) {
    const overflow = getComputedStyle(at).overflowY;
    if (overflow === "auto" || overflow === "scroll" || overflow === "overlay") return at;
  }
  return null;
}

/**
 * Watches one editor's code blocks and reports the document positions of those that come within a
 * screen of its scroll box. A reported block is not watched again until `watch` re-arms it (its
 * position stopped being near: the block was replaced).
 */
export class NearCodeBlocks {
  private rootResolved = false;
  private root: Element | null = null;
  private readonly positions = new Map<Element, () => number | undefined>();
  private readonly stops = new Map<Element, () => void>();
  private readonly deferred = new Set<Element>();
  private stopVisibility: (() => void) | undefined;
  private readonly pendingNear: number[] = [];
  private flushing = false;
  private disposed = false;

  constructor(
    private readonly editor: Element,
    private readonly report: (positions: number[]) => void,
  ) {}

  /** Whether the page can tell; without an observer every block counts as near. */
  static get supported(): boolean {
    return typeof IntersectionObserver !== "undefined";
  }

  private resolveRoot(): Element | null {
    if (!this.rootResolved) {
      this.root = scrollParent(this.editor);
      this.rootResolved = true;
    }
    return this.root;
  }

  private queueNear(position: number): void {
    this.pendingNear.push(position);
    if (this.flushing) return;
    this.flushing = true;
    queueMicrotask(() => {
      this.flushing = false;
      if (this.disposed || this.pendingNear.length === 0) {
        this.pendingNear.length = 0;
        return;
      }
      const batch = this.pendingNear.splice(0, this.pendingNear.length);
      this.report(batch);
    });
  }

  private deferUntilVisible(element: Element): void {
    const stop = this.stops.get(element);
    if (stop) {
      this.stops.delete(element);
      stop();
    }
    this.deferred.add(element);
    if (this.stopVisibility) return;
    const doc = element.ownerDocument ?? this.editor.ownerDocument;
    this.stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) return;
      this.stopVisibility?.();
      this.stopVisibility = undefined;
      if (this.disposed || this.deferred.size === 0) {
        this.deferred.clear();
        return;
      }
      const ready = Array.from(this.deferred);
      this.deferred.clear();
      for (let i = 0; i < ready.length; i += 1) {
        const el = ready[i]!;
        const pos = this.positions.get(el)?.();
        this.forget(el);
        if (pos !== undefined) this.queueNear(pos);
      }
    }, doc);
  }

  watch(element: Element, position: () => number | undefined): void {
    if (!hasIntersectionObserver(element)) return;
    this.disposed = false;
    // Observing anew delivers the element's current state, so a re-armed block in view reports.
    this.stops.get(element)?.();
    this.stops.delete(element);
    this.deferred.delete(element);
    this.positions.set(element, position);
    const stop = observeElementIntersection(
      element,
      (entry) => {
        if (!entry.isIntersecting) return;
        if (isPageHidden(element.ownerDocument)) {
          this.deferUntilVisible(element);
          return;
        }
        const pos = this.positions.get(element)?.();
        this.forget(element);
        if (pos !== undefined) this.queueNear(pos);
      },
      { root: this.resolveRoot(), rootMargin: "100% 0px" },
    );
    if (this.positions.has(element) && !this.deferred.has(element)) this.stops.set(element, stop);
    else stop();
  }

  forget(element: Element): void {
    this.positions.delete(element);
    this.deferred.delete(element);
    if (this.deferred.size === 0 && this.stopVisibility) {
      this.stopVisibility();
      this.stopVisibility = undefined;
    }
    const stop = this.stops.get(element);
    if (stop) {
      this.stops.delete(element);
      stop();
    }
  }

  disconnect(): void {
    this.disposed = true;
    this.stopVisibility?.();
    this.stopVisibility = undefined;
    this.deferred.clear();
    this.pendingNear.length = 0;
    this.flushing = false;
    for (const stop of this.stops.values()) stop();
    this.stops.clear();
    this.positions.clear();
    this.rootResolved = false;
    this.root = null;
  }
}
