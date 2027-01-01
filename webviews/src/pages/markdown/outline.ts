// The heading outline (the rail at the left of the document, OutlineRail.tsx): the editor's
// headings (`MarkdownEditorOptions.onOutline`) and the one the reader is in, which follows the
// scroll once a frame. A click goes through the link router's `#heading` path, so it scrolls the
// way an anchor link does and Back returns.
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import type { HeadingTarget } from "./links";

export interface OutlineState {
  headings: readonly HeadingTarget[];
  /** The index of the heading whose section is at the top of the pane; -1 above the first. */
  active: number;
}

export interface OutlineDeps {
  /** The element a heading draws as (`MarkdownEditor.headingElement` / `headingElementAt`). */
  element(pos: number, index: number): HTMLElement | null;
  scroller(): HTMLElement | null;
  /** Scrolls to a heading by its anchor (the link router's `#slug`). */
  go(slug: string): void;
}

/** Whether two heading lists present the same outline entries (ignoring document `pos` shifts). */
export function sameOutlineHeadings(a: readonly HeadingTarget[], b: readonly HeadingTarget[]): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i++) {
    const left = a[i]!;
    const right = b[i]!;
    if (left.slug !== right.slug || left.text !== right.text || left.level !== right.level) return false;
  }
  return true;
}

/**
 * Position-independent unique React keys for outline headings.
 * Using `pos` in the key caused React to unmount and remount every subsequent dash and list item
 * whenever an edit shifted heading positions; `slug` is stable across edits outside that heading.
 */
export function outlineHeadingKeys(headings: readonly HeadingTarget[]): string[] {
  const len = headings.length;
  if (len === 0) return [];
  if (len === 1) return [headings[0]!.slug];
  const seen = new Map<string, number>();
  const keys: string[] = [];
  for (let i = 0; i < len; i++) {
    const slug = headings[i]!.slug;
    const count = seen.get(slug) ?? 0;
    seen.set(slug, count + 1);
    keys.push(count === 0 ? slug : `${slug}\u0000${count}`);
  }
  return keys;
}

/** A section counts as current once its heading is this far under the pane's top edge or higher. */
const ACTIVE_LINE = 24;
const NOOP = () => {};

/** The last of `count` headings in document order whose top (`top(index)`) is at or above `line`; -1 for none. */
export function activeHeading(count: number, top: (index: number) => number, line: number): number {
  let low = 0;
  let high = count - 1;
  let found = -1;
  while (low <= high) {
    const middle = (low + high) >> 1;
    if (top(middle) <= line) {
      found = middle;
      low = middle + 1;
    } else high = middle - 1;
  }
  return found;
}

export class Outline {
  private state: OutlineState = { headings: [], active: -1 };
  private positions: readonly HeadingTarget[] = [];
  private readonly listeners = new Set<() => void>();
  private frame = 0;
  private pending = false;

  constructor(private readonly deps: OutlineDeps) {}

  readonly subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  };

  readonly getState = (): OutlineState => this.state;

  setHeadings(headings: readonly HeadingTarget[]): void {
    this.positions = headings;
    if (!sameOutlineHeadings(this.state.headings, headings)) {
      this.set({ headings, active: this.state.active });
    }
    this.track();
  }

  /** Re-tracks the active section after a non-heading edit shifted positions without changing the outline. */
  positionsChanged(): void {
    this.track();
  }

  go(slug: string): void {
    this.deps.go(slug);
  }

  /** Follows the scroll of the pane while the rail shows; the returned function stops. */
  attach(): () => void {
    const scroller = this.deps.scroller();
    if (!scroller) return NOOP;
    const doc = scroller.ownerDocument;
    const onScroll = () => this.track();
    scroller.addEventListener("scroll", onScroll, { passive: true });
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        if (this.frame) {
          cancelAnimationFrame(this.frame);
          this.frame = 0;
          this.pending = true;
        }
      } else if (this.pending) {
        this.pending = false;
        this.track();
      }
    }, doc);
    this.track();
    return () => {
      scroller.removeEventListener("scroll", onScroll);
      stopVisibility();
      if (this.frame) cancelAnimationFrame(this.frame);
      this.frame = 0;
      this.pending = false;
    };
  }

  /** The current heading again, on the next frame (a binary search: a few layout reads). */
  private track(): void {
    const doc = this.deps.scroller()?.ownerDocument;
    if (isPageHidden(doc)) {
      this.pending = true;
      return;
    }
    if (this.frame) return;
    this.frame = requestAnimationFrame(() => {
      this.frame = 0;
      const scroller = this.deps.scroller();
      if (isPageHidden(scroller?.ownerDocument)) {
        this.pending = true;
        return;
      }
      this.pending = false;
      const { headings } = this.state;
      if (!scroller || headings.length < 2) return;
      const line = scroller.getBoundingClientRect().top + ACTIVE_LINE;
      // At the end of the page the last section is current, though its heading cannot reach the top.
      const atEnd =
        scroller.scrollHeight > scroller.clientHeight &&
        scroller.scrollTop > 0 &&
        scroller.scrollTop + scroller.clientHeight >= scroller.scrollHeight - 2;
      const positions = this.positions.length === headings.length ? this.positions : headings;
      const active = atEnd
        ? headings.length - 1
        : activeHeading(
            headings.length,
            (index) =>
              this.deps.element(positions[index]!.pos, index)?.getBoundingClientRect().top ?? Number.POSITIVE_INFINITY,
            line,
          );
      if (active !== this.state.active) this.set({ headings, active });
    });
  }

  private set(next: OutlineState): void {
    this.state = next;
    if (this.listeners.size === 0) return;
    if (this.listeners.size === 1) {
      this.listeners.values().next().value!();
      return;
    }
    for (const listener of this.listeners) listener();
  }
}
