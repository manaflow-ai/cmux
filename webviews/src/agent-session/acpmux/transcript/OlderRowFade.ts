import { hasIntersectionObserver, observeElementIntersection } from "../../../ui/sharedIntersectionObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

/// Rows from a page of older history that came late (readerAtLoadedTop) fade on their first mounted copy, including warm copies
/// outside the view. Eligibility is consumed before paint; an intersection only releases the
/// observation and never starts a second fade. Opacity only, so nothing measured moves.
export class OlderRowFade {
  private readonly pending = new Set<string>();
  private readonly waiting = new Map<Element, () => void>();
  private readonly deferred = new Map<HTMLElement, () => void>();
  private stopVisibility: (() => void) | undefined;
  constructor(private readonly root: () => HTMLElement | null) {}
  add(id: string) {
    this.pending.add(id);
  }
  has(id: string) {
    return this.pending.has(id);
  }
  shown(id: string) {
    this.pending.delete(id);
  }
  clear() {
    this.pending.clear();
  }
  private deferUntilVisible(node: HTMLElement, finish: () => void): void {
    this.deferred.set(node, finish);
    if (this.stopVisibility) return;
    const doc = node.ownerDocument;
    if (!doc || typeof doc.addEventListener !== "function") return;
    this.stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) return;
      this.stopVisibility?.();
      this.stopVisibility = undefined;
      if (this.deferred.size === 0) return;
      const entries = Array.from(this.deferred.entries());
      this.deferred.clear();
      for (let i = 0; i < entries.length; i += 1) {
        const [el, run] = entries[i]!;
        if (el.isConnected) run();
      }
    }, doc);
  }
  private cancelDeferred(node: HTMLElement): void {
    if (!this.deferred.delete(node)) return;
    if (this.deferred.size === 0 && this.stopVisibility) {
      this.stopVisibility();
      this.stopVisibility = undefined;
    }
  }
  /// Releases the first copy's observation when it intersects; returns the unwatch.
  watch(node: HTMLElement, shown: () => void): () => void {
    this.waiting.get(node)?.();
    this.waiting.delete(node);
    this.cancelDeferred(node);
    if (!hasIntersectionObserver(node)) {
      if (isPageHidden(node.ownerDocument)) {
        this.deferUntilVisible(node, shown);
        return () => this.cancelDeferred(node);
      }
      shown();
      return () => {};
    }
    let settled = false;
    const finish = () => {
      node.dataset.olderShown = "true";
      shown();
    };
    const stop = observeElementIntersection(
      node,
      (entry, unobserve) => {
        if (!entry.isIntersecting || settled) return;
        settled = true;
        if (this.waiting.get(node) === unobserve) this.waiting.delete(node);
        unobserve();
        if (isPageHidden(node.ownerDocument)) this.deferUntilVisible(node, finish);
        else finish();
      },
      { root: this.root() },
    );
    if (settled) return () => this.cancelDeferred(node);
    this.waiting.set(node, stop);
    return () => {
      this.cancelDeferred(node);
      if (this.waiting.get(node) === stop) this.waiting.delete(node);
      stop();
    };
  }
  disconnect() {
    this.stopVisibility?.();
    this.stopVisibility = undefined;
    this.deferred.clear();
    for (const stop of this.waiting.values()) stop();
    this.waiting.clear();
  }
}
