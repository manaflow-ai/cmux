/// Whether a scroller sits at its bottom (a log or transcript that follows new rows while the reader
/// is there), kept with no layout read in its scroll handler.
///
/// A scroll event decides at once from `scrollTop` against the scroll range (`scrollHeight -
/// clientHeight`) last read, and asks for one read of the range in the coming animation frame, however
/// many scroll events came first; the frame decides again from what it read. Reading scrollHeight in
/// the scroll event itself forced a layout of everything dirty on the page once per event: with rows
/// streaming in, every scroll frame laid the content out twice.
///
/// Why the event decides too, not only the frame: a row the owner commits between the scroll and the
/// frame is placed by the event's answer. Pinned, the owner scrolls to the new bottom in its commit
/// (and calls `measure`), so the frame reads the reader still at the bottom; scrolled up, nothing yanks
/// them back down. A read deferred to the frame alone answered the commit with the answer from before
/// the scroll.
///
/// `measure` reads the range now: call it where the owner already lays the content out (right after
/// it scrolls to the bottom or places the first rows), so the range is current at the next scroll.
export class BottomPin {
  pinned: boolean;
  private range: number | undefined;
  private frame = 0;
  private afterFrame: (() => void) | undefined;

  /// `slack`: how far above the bottom (px) still counts as at it.
  constructor(
    private readonly slack: number,
    pinned = true,
  ) {
    this.pinned = pinned;
  }

  measure(node: HTMLElement): void {
    this.range = node.scrollHeight - node.clientHeight;
  }

  /// A scroll event on `node`. `afterFrame` runs once in the frame after the range is read (the latest
  /// one given wins), where the owner can do its own reads.
  scrolled(node: HTMLElement, afterFrame?: () => void): void {
    if (this.range !== undefined) this.pinned = this.range - node.scrollTop <= this.slack;
    this.afterFrame = afterFrame;
    if (typeof requestAnimationFrame !== "function") {
      this.settle(node);
      return;
    }
    if (this.frame !== 0) return;
    this.frame = requestAnimationFrame(() => {
      this.frame = 0;
      this.settle(node);
    });
  }

  dispose(): void {
    if (this.frame !== 0 && typeof cancelAnimationFrame === "function") cancelAnimationFrame(this.frame);
    this.frame = 0;
    this.afterFrame = undefined;
  }

  private settle(node: HTMLElement): void {
    this.measure(node);
    this.pinned = (this.range ?? 0) - node.scrollTop <= this.slack;
    const after = this.afterFrame;
    this.afterFrame = undefined;
    after?.();
  }
}
