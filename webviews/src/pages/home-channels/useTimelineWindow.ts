// The timeline's virtual window, written for the React Compiler: only rows near the viewport are
// rendered, at offsets computed in render from two pure inputs, the rows and a metrics snapshot
// (measured row heights, scroll position, viewport height). The snapshot lives in a small external
// store (useSyncExternalStore) that the scroll handler and one ResizeObserver update, so render
// never reads a ref and nothing a memoized child receives is mutated in place.
//
// Scroll position has one narrow layout effect: a conversation opens at its newest message; while
// the reader is at the bottom it follows new content (a new message, a growing draft); otherwise
// the row at the top of the viewport keeps its place when rows above it change height or older
// messages are prepended. A `focus` row (a message a link opened) is scrolled to the middle once,
// after layout, and the reader stops following the bottom.
import {
  useCallback,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  useSyncExternalStore,
  type RefObject,
} from "react";

const NEAR_BOTTOM_PX = 48;
const OVERSCAN_PX = 800;
/// Hysteresis window for scroll-driven window recomputation: keeps >= 600 px overscan on both sides
/// while avoiding a React commit + O(N) layout scan on every 120Hz scroll pixel.
const SCROLL_PUBLISH_STEP_PX = 200;
const LOAD_OLDER_PX = 200;

interface Metrics {
  heights: ReadonlyMap<string, number>;
  scrollTop: number;
  viewport: number;
}

class TimelineMetrics {
  private snapshot: Metrics = { heights: new Map(), scrollTop: 0, viewport: 1200 };
  private readonly listeners = new Set<() => void>();
  private observer?: ResizeObserver;

  getSnapshot = (): Metrics => this.snapshot;

  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  };

  /** Reads the scroller's position (a scroll event, or after the effect moved it). */
  readScroll(element: HTMLElement, force = false): void {
    const { scrollTop, clientHeight } = element;
    // A hidden scroller has no height: keep the last viewport, and publish only a real change.
    const viewport = clientHeight || this.snapshot.viewport;
    if (scrollTop === this.snapshot.scrollTop && viewport === this.snapshot.viewport) return;
    if (
      !force &&
      viewport === this.snapshot.viewport &&
      scrollTop > 0 &&
      Math.abs(scrollTop - this.snapshot.scrollTop) < SCROLL_PUBLISH_STEP_PX
    )
      return;
    this.publish({ ...this.snapshot, scrollTop, viewport });
  }

  /** Another conversation: the old rows' heights are dropped (rows re-measure as they render). */
  reset(): void {
    if (this.snapshot.heights.size === 0) return;
    this.publish({ ...this.snapshot, heights: new Map() });
  }

  /** A row's ref: its height is measured now and whenever it changes. */
  observe = (element: HTMLElement | null): (() => void) | undefined => {
    if (!element) return undefined;
    this.observer ??= new ResizeObserver((entries) => {
      const heights = new Map(this.snapshot.heights);
      let changed = false;
      for (const entry of entries) {
        const key = (entry.target as HTMLElement).dataset.key;
        const height = entry.borderBoxSize[0]?.blockSize ?? entry.contentRect.height;
        if (key && heights.get(key) !== height) {
          heights.set(key, height);
          changed = true;
        }
      }
      if (changed) this.publish({ ...this.snapshot, heights });
    });
    this.observer.observe(element);
    const observer = this.observer;
    return () => observer.unobserve(element);
  };

  private publish(next: Metrics): void {
    this.snapshot = next;
    for (const listener of this.listeners) listener();
  }
}

export interface WindowRow {
  key: string;
  estimate: number;
  /** A newly appended row that represents someone else's message. */
  unread?: boolean;
  /** This row is the newest message row, excluding drafts and separators. */
  latest?: boolean;
}

export interface WindowItem {
  index: number;
  key: string;
  start: number;
}

export interface TimelineWindow {
  items: WindowItem[];
  total: number;
  /** The scroller's ref. */
  scroller: RefObject<HTMLDivElement | null>;
  /** Each rendered row's ref (the row element carries `data-key`). */
  measure: (element: HTMLElement | null) => (() => void) | undefined;
  /** True after the reader has left the newest content. */
  behind: boolean;
  /** New message rows appended while the reader was behind the newest content. */
  unreadCount: number;
  /** Move to the newest content and resume following it. */
  jumpToLatest(): void;
  /** The scroller's scroll handler; true when the reader reached the top (load older). */
  onScroll(): boolean;
}

/** Row offsets: every row's start, and the total height. */
function layout(rows: readonly WindowRow[], heights: ReadonlyMap<string, number>) {
  const starts: number[] = [];
  let total = 0;
  for (let index = 0; index < rows.length; index += 1) {
    starts[index] = total;
    total += heights.get(rows[index]!.key) ?? rows[index]!.estimate;
  }
  return { starts, total };
}

export function useTimelineWindow(
  rows: readonly WindowRow[],
  conversation: string | undefined,
  focus?: string,
): TimelineWindow {
  const [metrics] = useState(() => new TimelineMetrics());
  const [navigation, setNavigation] = useState({ behind: false, unreadCount: 0 });
  const snapshot = useSyncExternalStore(metrics.subscribe, metrics.getSnapshot);
  const scroller = useRef<HTMLDivElement | null>(null);
  const { starts, total } = useMemo(() => layout(rows, snapshot.heights), [rows, snapshot.heights]);
  const from = snapshot.scrollTop - OVERSCAN_PX;
  const to = snapshot.scrollTop + snapshot.viewport + OVERSCAN_PX;
  const items: WindowItem[] = [];
  for (let index = 0; index < rows.length; index += 1) {
    const start = starts[index]!;
    const end = index + 1 < rows.length ? starts[index + 1]! : total;
    if (end < from) continue;
    if (start > to) break;
    items.push({ index, key: rows[index]!.key, start });
  }

  // What the scroll effect remembers between renders (written only in the effect and the handler).
  const memory = useRef({
    conversation: undefined as string | undefined,
    atBottom: true,
    anchor: undefined as { key: string; offset: number } | undefined,
    focused: undefined as string | undefined,
    latestKey: undefined as string | undefined,
    unreadCount: 0,
  });
  const anchorFor = useCallback(
    (element: HTMLElement) => {
      const top = element.scrollTop;
      // O(log N) binary search for the first row whose end exceeds `top`.
      let lo = 0;
      let hi = starts.length;
      while (lo < hi) {
        const mid = (lo + hi) >>> 1;
        const end = mid + 1 < starts.length ? starts[mid + 1]! : total;
        if (end <= top) lo = mid + 1;
        else hi = mid;
      }
      const row = lo < rows.length ? rows[lo] : undefined;
      return row ? { key: row.key, offset: top - starts[lo]! } : undefined;
    },
    [rows, starts, total],
  );

  useLayoutEffect(() => {
    const element = scroller.current;
    const state = memory.current;
    if (!element) return;
    if (conversation !== state.conversation) {
      const first = state.conversation === undefined;
      state.conversation = conversation;
      state.atBottom = true;
      state.latestKey = undefined;
      state.unreadCount = 0;
      if (!first) setNavigation({ behind: false, unreadCount: 0 });
      // The new rows re-render from estimates and re-measure; this effect runs again after that.
      if (!first) metrics.reset();
    }
    const latestKey = rows.find((row) => row.latest)?.key;
    if (latestKey !== state.latestKey) {
      const oldIndex = state.latestKey === undefined ? -1 : rows.findIndex((row) => row.key === state.latestKey);
      const appended = rows.slice(oldIndex + 1).reduce((count, row) => count + (row.unread ? 1 : 0), 0);
      if (state.atBottom) state.unreadCount = 0;
      else if (oldIndex >= 0) state.unreadCount += appended;
      state.latestKey = latestKey;
    }
    const focusIndex = focus && focus !== state.focused ? rows.findIndex((row) => row.key === focus) : -1;
    if (focusIndex >= 0) {
      // Once per focus: the row's middle at the viewport's middle; then the anchor keeps it there.
      state.focused = focus;
      state.atBottom = false;
      const end = focusIndex + 1 < rows.length ? starts[focusIndex + 1]! : total;
      element.scrollTop = Math.max(0, (starts[focusIndex]! + end - element.clientHeight) / 2);
    } else if (state.atBottom) {
      element.scrollTop = element.scrollHeight;
    } else if (state.anchor) {
      const index = rows.findIndex((row) => row.key === state.anchor!.key);
      if (index >= 0) {
        const wanted = starts[index]! + state.anchor.offset;
        if (Math.abs(element.scrollTop - wanted) >= 1) element.scrollTop = wanted;
      }
    }
    state.anchor = anchorFor(element);
    // Sync, before paint: the window renders the rows at the new position in the same frame.
    metrics.readScroll(element, true);
    setNavigation((current) =>
      current.behind === !state.atBottom && current.unreadCount === state.unreadCount
        ? current
        : { behind: !state.atBottom, unreadCount: state.unreadCount },
    );
  }, [rows, conversation, focus, starts, total, metrics, anchorFor]);

  const jumpToLatest = useCallback(() => {
    const element = scroller.current;
    if (!element) return;
    const state = memory.current;
    state.atBottom = true;
    state.anchor = undefined;
    state.unreadCount = 0;
    element.scrollTop = element.scrollHeight;
    metrics.readScroll(element, true);
    setNavigation({ behind: false, unreadCount: 0 });
  }, [metrics]);

  return {
    items,
    total,
    scroller,
    measure: metrics.observe,
    onScroll() {
      const element = scroller.current;
      if (!element) return false;
      const state = memory.current;
      state.atBottom = element.scrollHeight - element.scrollTop - element.clientHeight < NEAR_BOTTOM_PX;
      state.anchor = anchorFor(element);
      if (state.atBottom) state.unreadCount = 0;
      metrics.readScroll(element);
      setNavigation((current) =>
        current.behind === !state.atBottom && current.unreadCount === state.unreadCount
          ? current
          : { behind: !state.atBottom, unreadCount: state.unreadCount },
      );
      return element.scrollTop < LOAD_OLDER_PX;
    },
    behind: navigation.behind,
    unreadCount: navigation.unreadCount,
    jumpToLatest,
  };
}
