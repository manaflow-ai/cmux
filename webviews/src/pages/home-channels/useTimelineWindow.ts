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
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  useSyncExternalStore,
  type RefObject,
} from "react";
import { createSharedResizeBatchObserver, type SharedResizeObserverHandle } from "../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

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
  private listenersSnapshot: (() => void)[] | null = null;
  private readonly observed = new Set<HTMLElement>();
  private observer?: SharedResizeObserverHandle;
  private doc: Document | null = null;
  private stopVisibility?: () => void;
  private pendingSync = false;

  getSnapshot = (): Metrics => this.snapshot;

  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    this.listenersSnapshot = null;
    return () => {
      if (this.listeners.delete(listener)) this.listenersSnapshot = null;
    };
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
    const ownerDoc = element.ownerDocument;
    if (ownerDoc && this.doc !== ownerDoc) {
      this.stopVisibility?.();
      this.doc = ownerDoc;
      this.stopVisibility = onPageVisibilityChange((hidden) => {
        if (!hidden && this.pendingSync) this.flushVisible();
      }, ownerDoc);
    }
    if (!this.observer) {
      this.observer = createSharedResizeBatchObserver((entries) => {
        if (isPageHidden(this.doc)) {
          this.pendingSync = true;
          return;
        }
        this.pendingSync = false;
        let heights: Map<string, number> | undefined;
        for (let i = 0; i < entries.length; i += 1) {
          const entry = entries[i]!;
          const key = (entry.target as HTMLElement).dataset.key;
          if (!key) continue;
          const height = entry.borderBoxSize?.[0]?.blockSize ?? entry.contentRect.height;
          const current = heights ? heights.get(key) : this.snapshot.heights.get(key);
          if (current !== height) {
            if (!heights) heights = new Map(this.snapshot.heights);
            heights.set(key, height);
          }
        }
        if (heights) this.publish({ ...this.snapshot, heights });
      });
    }
    this.observed.add(element);
    this.observer.observe(element);
    const observer = this.observer;
    return () => {
      this.observed.delete(element);
      observer.unobserve(element);
    };
  };

  private flushVisible(): void {
    this.pendingSync = false;
    let heights: Map<string, number> | undefined;
    for (const element of this.observed) {
      if (!element.isConnected) continue;
      const key = element.dataset.key;
      if (!key) continue;
      const height = element.getBoundingClientRect().height;
      if (!(height > 0)) continue;
      const current = heights ? heights.get(key) : this.snapshot.heights.get(key);
      if (current !== height) {
        if (!heights) heights = new Map(this.snapshot.heights);
        heights.set(key, height);
      }
    }
    if (heights) this.publish({ ...this.snapshot, heights });
  }

  dispose(): void {
    this.stopVisibility?.();
    this.stopVisibility = undefined;
    this.doc = null;
    this.pendingSync = false;
    this.observed.clear();
    this.observer?.disconnect();
    this.observer = undefined;
  }

  private publish(next: Metrics): void {
    this.snapshot = next;
    const size = this.listeners.size;
    if (size === 0) return;
    if (size === 1) {
      this.listeners.values().next().value!();
      return;
    }
    let snap = this.listenersSnapshot;
    if (snap === null) {
      snap = Array.from(this.listeners);
      this.listenersSnapshot = snap;
    }
    for (let i = 0; i < snap.length; i += 1) {
      const listener = snap[i]!;
      if (this.listeners.has(listener)) listener();
    }
  }
}

export interface WindowRow {
  key: string;
  estimate: number;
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
  const snapshot = useSyncExternalStore(metrics.subscribe, metrics.getSnapshot);
  const scroller = useRef<HTMLDivElement | null>(null);
  const { starts, total } = useMemo(() => layout(rows, snapshot.heights), [rows, snapshot.heights]);
  const rowIndexByKey = useMemo(() => {
    const map = new Map<string, number>();
    for (let i = 0; i < rows.length; i += 1) map.set(rows[i]!.key, i);
    return map;
  }, [rows]);
  const from = snapshot.scrollTop - OVERSCAN_PX;
  const to = snapshot.scrollTop + snapshot.viewport + OVERSCAN_PX;
  useEffect(() => () => metrics.dispose(), [metrics]);

  const items: WindowItem[] = [];
  // O(log N) binary search for the first row whose end reaches `from`.
  let first = 0;
  let hi = rows.length;
  while (first < hi) {
    const mid = (first + hi) >>> 1;
    const end = mid + 1 < rows.length ? starts[mid + 1]! : total;
    if (end < from) first = mid + 1;
    else hi = mid;
  }
  for (let index = first; index < rows.length; index += 1) {
    const start = starts[index]!;
    if (start > to) break;
    items.push({ index, key: rows[index]!.key, start });
  }

  // What the scroll effect remembers between renders (written only in the effect and the handler).
  const memory = useRef({
    conversation: undefined as string | undefined,
    atBottom: true,
    anchor: undefined as { key: string; offset: number } | undefined,
    focused: undefined as string | undefined,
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
      // The new rows re-render from estimates and re-measure; this effect runs again after that.
      if (!first) metrics.reset();
    }
    const focusIndex = focus && focus !== state.focused ? (rowIndexByKey.get(focus) ?? -1) : -1;
    if (focusIndex >= 0) {
      // Once per focus: the row's middle at the viewport's middle; then the anchor keeps it there.
      state.focused = focus;
      state.atBottom = false;
      const end = focusIndex + 1 < rows.length ? starts[focusIndex + 1]! : total;
      element.scrollTop = Math.max(0, (starts[focusIndex]! + end - element.clientHeight) / 2);
    } else if (state.atBottom) {
      element.scrollTop = element.scrollHeight;
    } else if (state.anchor) {
      const index = rowIndexByKey.get(state.anchor.key) ?? -1;
      if (index >= 0) {
        const wanted = starts[index]! + state.anchor.offset;
        if (Math.abs(element.scrollTop - wanted) >= 1) element.scrollTop = wanted;
      }
    }
    state.anchor = anchorFor(element);
    // Sync, before paint: the window renders the rows at the new position in the same frame.
    metrics.readScroll(element, true);
  }, [rows, rowIndexByKey, conversation, focus, starts, total, metrics, anchorFor]);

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
      metrics.readScroll(element);
      return element.scrollTop < LOAD_OLDER_PX;
    },
  };
}
