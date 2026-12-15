/// Whether a scroller sits at its bottom (a log or transcript that follows new rows while the reader
/// is there), with no layout read in its scroll handler.
///
/// A scroll event reads nothing: in Chromium even `scrollTop` lays out whatever is dirty, so a scroll
/// handler that read it (or scrollHeight, clientHeight) laid the page out in the frame's scroll step,
/// and again after the frame callbacks wrote. The scroll is decided at the first of:
/// - the owner's next commit (`pinnedAt`, in a layout effect, where it reads layout anyway): against the
///   scroll range (`scrollHeight - clientHeight`) read before that commit. A row the commit appended
///   between the scroll and the frame does not count against the reader: pinned, the owner follows
///   it to the new bottom; scrolled up, it does not yank them back down;
/// - the coming animation frame: against the range read there, with no commit since the scroll.
///
/// `measure` reads the range now: the owner calls it at the end of its commits (after it follows the
/// bottom), so the range a later scroll is judged against is the content the reader scrolled over.
export class BottomPin {
  private pinnedNow: boolean;
  private range: number | undefined;
  private undecided = false;
  private frame = 0;
  private afterFrame: (() => void) | undefined;

  /// `slack`: how far above the bottom (px) still counts as at it.
  constructor(
    private readonly slack: number,
    pinned = true,
  ) {
    this.pinnedNow = pinned;
  }

  /// The last answer decided, with no read: a scroll since then is not in it.
  get pinned(): boolean {
    return this.pinnedNow;
  }

  /// The answer with any scroll since the last one decided; reads layout only when one is undecided.
  /// Call it where the owner reads layout anyway (a layout effect), before `measure`.
  pinnedAt(node: HTMLElement): boolean {
    if (this.undecided) this.decide(node);
    return this.pinnedNow;
  }

  measure(node: HTMLElement): void {
    this.range = node.scrollHeight - node.clientHeight;
  }

  /// A scroll event on `node`: no read. `afterFrame` runs once in the coming frame, after the answer
  /// is decided (the latest one given wins), where the owner can do its own reads.
  scrolled(node: HTMLElement, afterFrame?: () => void): void {
    this.undecided = true;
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

  private decide(node: HTMLElement): void {
    if (this.range === undefined) this.measure(node);
    this.pinnedNow = (this.range ?? 0) - node.scrollTop <= this.slack;
    this.undecided = false;
  }

  private settle(node: HTMLElement): void {
    if (this.undecided) {
      this.measure(node);
      this.decide(node);
    } else this.measure(node);
    const after = this.afterFrame;
    this.afterFrame = undefined;
    after?.();
  }
}
