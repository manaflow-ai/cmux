// A page for the anchored list's engine tests: a scroller that clamps its offset as a browser does, row
// nodes with a height each, and the part of React the engine sees (render, commit, the rows' reports).

import {
  type AcpmuxRow,
  type ConversationLayout,
  keepsReplyRoom,
  nextDrawnRow,
  prevDrawnRow,
  statusEdge,
} from "../model";
import { type ListFrame, type ListInput, ListEngine } from "./listEngine";

type Listener = (event: Event) => void;

class FakeTarget {
  readonly listeners = new Map<string, Set<Listener>>();
  addEventListener(type: string, listener: Listener) {
    if (!this.listeners.has(type)) this.listeners.set(type, new Set());
    this.listeners.get(type)!.add(listener);
  }
  removeEventListener(type: string, listener: Listener) {
    this.listeners.get(type)?.delete(listener);
  }
  dispatch(type: string, event: Record<string, unknown> = {}) {
    for (const listener of this.listeners.get(type) ?? [])
      listener({ type, target: this, ...event } as unknown as Event);
  }
}

class FakeNode extends FakeTarget {
  readonly style: Record<string, string> & {
    getPropertyValue(name: string): string;
    setProperty(name: string, value: string): void;
  } = Object.assign(
    Object.create({
      getPropertyValue(this: Record<string, string>, name: string) {
        return this[name] ?? "";
      },
      setProperty(this: Record<string, string>, name: string, value: string) {
        this[name] = value;
      },
    }),
    {},
  );
  readonly dataset: Record<string, string> = {};
  readonly classList = { contains: () => false };
  readonly attributes = new Map<string, string>();
  isConnected = true;
  height = 0;
  getBoundingClientRect() {
    return { height: this.height, top: 0, bottom: this.height, left: 0, width: 0 };
  }
  getClientRects() {
    return [{}];
  }
  getAttribute(name: string) {
    return this.attributes.get(name) ?? null;
  }
  setAttribute(name: string, value: string) {
    this.attributes.set(name, value);
  }
  closest() {
    return null;
  }
  contains() {
    return true;
  }
}

/// A scroller whose offset stays within its content, as a browser keeps it. `writes` counts the
/// offsets set on it.
class FakeScroller extends FakeNode {
  readonly spacer = new FakeNode();
  readonly thread = new FakeNode();
  readonly ownerDocument = Object.assign(new FakeTarget(), { body: {}, defaultView: new FakeTarget() });
  /// Not shown (`display: none`): no box, an offset that reads 0 and takes no write. The offset it had
  /// is back when it shows again.
  hidden = false;
  /// A DOM without layout (a test's JSDOM): the content reads no height, and an offset stays as set.
  layoutless = false;
  writes = 0;
  /// The px the offset is held in: 2 for a chat too tall for a browser's scroller to hold each px.
  coarse = 1;
  private top = 0;
  private view = 400;
  get clientHeight() {
    return this.hidden ? 0 : this.view;
  }
  getBoundingClientRect() {
    return { height: this.clientHeight, top: 0, bottom: this.clientHeight, left: 0, width: 0 };
  }
  set clientHeight(value: number) {
    this.view = value;
  }
  get scrollHeight() {
    if (this.hidden || this.layoutless) return 0;
    return Math.round(parseFloat(this.spacer.style.height ?? "0") || 0);
  }
  get scrollTop() {
    if (this.hidden) return 0;
    if (this.layoutless) return this.top;
    this.top = Math.max(0, Math.min(this.top, this.scrollHeight - this.clientHeight));
    return this.top;
  }
  set scrollTop(value: number) {
    if (this.hidden) return;
    this.writes += 1;
    this.top = Math.round(value / this.coarse) * this.coarse;
  }
  /// The reader's own scroll: the offset moves and the scroll event follows.
  readerScroll(delta: number) {
    this.top = this.scrollTop + delta;
  }
  querySelector(selector: string) {
    return selector.includes("thread") ? this.thread : this.spacer;
  }
}

export const makeRows = (count: number, from = 0): AcpmuxRow[] =>
  Array.from(
    { length: count },
    (_, index) => ({ id: `row-${from + index}`, kind: "user", version: 1, text: "text" }) as AcpmuxRow,
  );

/// An estimate of `height` px a row with `gap` px between rows, placed by its gaps (no marks).
export function estimateOf(rows: readonly AcpmuxRow[], height = 50, gap = 8): ConversationLayout {
  return {
    tops: new Float64Array(rows.length),
    heights: new Float64Array(rows.length).fill(height),
    totalHeight: 0,
    gaps: Float64Array.from(rows, (_, index) => (index === 0 ? 0 : gap)),
    tailGap: 7,
    restBand: 3,
    scale: 1,
  };
}

export function makeRig(given: Partial<ListInput> & { rows: readonly AcpmuxRow[] }) {
  let now = 0;
  const frames = new Map<number, () => void>();
  /// Frames cancelled since the last animation frame began.
  const cancelled = new Set<number>();
  let frameIds = 0;
  const timers: { run: () => void; at: number }[] = [];
  const engine = new ListEngine({
    now: () => now,
    frame: (run) => {
      frameIds += 1;
      frames.set(frameIds, run);
      return frameIds;
    },
    cancelFrame: (id) => {
      frames.delete(id);
      cancelled.add(id);
    },
    timer: (run, ms) => {
      const timer = { run, at: now + ms };
      timers.push(timer);
      return timer;
    },
    cancelTimer: (id) => {
      const at = timers.indexOf(id as (typeof timers)[number]);
      if (at >= 0) timers.splice(at, 1);
    },
  });
  const scroller = new FakeScroller();
  engine.attach(scroller as unknown as HTMLElement);
  /// Each row's real height on the page, by id; a row not named is 50 px.
  const heights = new Map<string, number>();
  const mounted = new Map<string, { node: FakeNode; version: number; release: () => void }>();
  let input: Omit<ListInput, "revision"> = {
    estimate: estimateOf(given.rows),
    sessionId: "chat",
    width: 600,
    viewHeight: scroller.clientHeight,
    topInset: 0,
    threadTop: 16,
    dockSpace: 0,
    restExtra: 56,
    loadsOlder: false,
    ...given,
  };
  let frame: ListFrame | undefined;
  let renders = 0;
  /// Run once between the next render and its commit (`update`'s `midRender`).
  let midRender: (() => void) | undefined;
  const events = { nearTop: [] as boolean[], nearEnd: 0, placed: [] as number[] };
  /// What an ask for older history returns: a read that settles, or nothing. `newer`: the same for newer history.
  const older: { read?: () => Promise<void> } = {};
  const newer: { read?: () => Promise<void> } = {};
  engine.listen({
    nearTop: (rising) => {
      events.nearTop.push(rising);
      return older.read?.();
    },
    nearEnd: () => {
      events.nearEnd += 1;
      return newer.read?.();
    },
    placed: (top) => events.placed.push(top),
  });
  const observed = (entries: { target: unknown; contentRect?: { height: number } }[]) =>
    (engine as unknown as { observed(entries: unknown[]): void }).observed(entries);
  /// One React render and commit: the frame's rows mount, report, and the engine adopts the frame.
  const commit = () => {
    renders += 1;
    const next = engine.plan({ ...input, revision: engine.getRevision() });
    const between = midRender;
    midRender = undefined;
    between?.();
    const { rows } = next.input;
    // React writes what it rendered: the spacer's height and each drawn row's top.
    scroller.spacer.style.height = `${next.layout.totalHeight}px`;
    const wanted = new Set<string>();
    // The window, and each row kept mounted outside it (`ListEngine.keep`).
    const drawn = next.ranges.flatMap(({ first, last }) => Array.from({ length: last - first }, (_, at) => first + at));
    for (const index of drawn) wanted.add(rows[index]!.id);
    for (const [id, row] of mounted)
      if (!wanted.has(id)) {
        row.release();
        mounted.delete(id);
      }
    for (const index of drawn) {
      const row = rows[index]!;
      const before = mounted.get(row.id);
      // A row frame reports on its mount and when its row's version changes, not on every commit.
      if (before && before.version === row.version) continue;
      const node = before?.node ?? new FakeNode();
      node.dataset.rowId = row.id;
      node.height = heights.get(row.id) ?? 50;
      const fresh = !before;
      before?.release();
      const following = nextDrawnRow(rows, index);
      const release = engine.queueDrawn(
        node as unknown as HTMLElement,
        row.id,
        row.version,
        keepsReplyRoom(row, following),
        statusEdge(row, following, prevDrawnRow(rows, index)),
        !fresh,
        row,
      );
      mounted.set(row.id, { node, version: row.version, release });
    }
    frame = next;
    engine.adopt(next);
  };
  /// Renders until the engine asks for no more, as React does before a frame paints.
  const render = () => {
    let revision: number;
    let guard = 0;
    do {
      revision = engine.getRevision();
      commit();
      guard += 1;
    } while (engine.getRevision() !== revision && guard < 20);
    if (guard >= 20) throw new Error("the list never settled");
  };
  engine.subscribe(() => {});
  return {
    engine,
    scroller,
    events,
    get frame() {
      return frame!;
    },
    get renders() {
      return renders;
    },
    /// Animation frames the engine waits for.
    get pendingFrames() {
      return frames.size;
    },
    render,
    /// New rows or a new view, rendered. `between`: what happens on the page after React rendered
    /// them and before it commits (a row's observer reporting).
    update(change: Partial<Omit<ListInput, "revision">>, between?: () => void) {
      midRender = between;
      const rows = change.rows ?? input.rows;
      input = { ...input, ...change, estimate: change.estimate ?? (change.rows ? estimateOf(rows) : input.estimate) };
      render();
    },
    /// A mounted row's height on the page changes, and its observer reports it.
    resize(id: string, height: number) {
      heights.set(id, height);
      const row = mounted.get(id);
      if (!row) return;
      row.node.height = height;
      observed([{ target: row.node }]);
    },
    /// The pane is hidden or shown again, and the scroller's size report says so.
    show(shown: boolean) {
      const revision = engine.getRevision();
      scroller.hidden = !shown;
      observed([{ target: scroller, contentRect: { height: scroller.clientHeight } }]);
      if (engine.getRevision() !== revision) render();
    },
    older,
    newer,
    /// A mounted row is drawn at another height and no observer reports it yet (a new look restyles every row).
    redraw(id: string, height: number) {
      heights.set(id, height);
      const row = mounted.get(id);
      if (row) row.node.height = height;
    },
    setHeight(id: string, height: number) {
      heights.set(id, height);
    },
    /// The reader scrolls by `delta` px. A wheel is heard before its scroll, as on the page.
    scroll(delta: number, wheel = true) {
      const revision = engine.getRevision();
      if (wheel) scroller.dispatch("wheel", { deltaY: delta, deltaX: 0 });
      scroller.readerScroll(delta);
      engine.scrolled();
      if (engine.getRevision() !== revision) render();
    },
    /// Where row `id` is drawn in the view, in px from the view's top, or undefined if not mounted.
    screenY(id: string): number | undefined {
      const row = mounted.get(id);
      if (!row) return undefined;
      const top = parseFloat(row.node.style.top ?? "0") + parseFloat(row.node.style.marginTop ?? "0");
      return top + parseFloat(scroller.thread.style.top ?? "0") - scroller.scrollTop;
    },
    mountedIds: () => [...mounted.keys()],
    /// A part drawn inside mounted row `id` (a Find match): `within` px under the row's top, `height`
    /// px high. Its box and its row's are read where the row is drawn now.
    part(id: string, within: number, height = 20) {
      const row = mounted.get(id)!.node;
      const top = () => this.screenY(id)!;
      row.getBoundingClientRect = () => ({
        height: row.height,
        top: top(),
        bottom: top() + row.height,
        left: 0,
        width: 0,
      });
      return {
        parentNode: row,
        getBoundingClientRect: () => ({ height, top: top() + within, bottom: top() + within + height }) as DOMRect,
      };
    },
    /// Time passes: due timers run, then one animation frame. `each`: a render the engine asks for in
    /// one of the frame's callbacks is drawn before the next callback runs, as on the page (React draws
    /// a store's change in a microtask).
    advance(ms: number, each = false) {
      now += ms;
      let revision = engine.getRevision();
      for (const timer of timers.filter((each) => each.at <= now)) {
        timers.splice(timers.indexOf(timer), 1);
        timer.run();
      }
      const due = [...frames.entries()];
      frames.clear();
      cancelled.clear();
      for (const [id, run] of due) {
        // A callback of this frame that an earlier one cancelled does not run, as on the page.
        if (cancelled.has(id)) continue;
        run();
        if (!each || engine.getRevision() === revision) continue;
        render();
        revision = engine.getRevision();
      }
      if (engine.getRevision() !== revision) render();
    },
  };
}
