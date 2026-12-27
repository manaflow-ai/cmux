import { hasIntersectionObserver, observeElementIntersection } from "../../../ui/sharedIntersectionObserver";

/// Rows from a page of older history that came late (readerAtLoadedTop) fade on their first mounted copy, including warm copies
/// outside the view. Eligibility is consumed before paint; an intersection only releases the
/// observation and never starts a second fade. Opacity only, so nothing measured moves.
export class OlderRowFade {
  private readonly pending = new Set<string>();
  private readonly waiting = new Map<Element, () => void>();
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
  /// Releases the first copy's observation when it intersects; returns the unwatch.
  watch(node: HTMLElement, shown: () => void): () => void {
    this.waiting.get(node)?.();
    this.waiting.delete(node);
    if (!hasIntersectionObserver(node)) {
      shown();
      return () => {};
    }
    let settled = false;
    const stop = observeElementIntersection(
      node,
      (entry, unobserve) => {
        if (!entry.isIntersecting || settled) return;
        settled = true;
        node.dataset.olderShown = "true";
        if (this.waiting.get(node) === unobserve) this.waiting.delete(node);
        unobserve();
        shown();
      },
      { root: this.root() },
    );
    if (settled) return () => {};
    this.waiting.set(node, stop);
    return () => {
      if (this.waiting.get(node) === stop) this.waiting.delete(node);
      stop();
    };
  }
  disconnect() {
    for (const stop of this.waiting.values()) stop();
    this.waiting.clear();
  }
}
