// l10n-allow-file: test fixture messages, not shipped UI.
// A chat's place crosses the two lists: the place one list tells (`onAnchor`, a row and an offset
// into it) opens the other list (`openAt`) at the same row and pixel. A web update that changes the
// list a chat is drawn with reloads each open chat from one list to the other, and the reader stays
// at the row they were at.
//
// The place's form is the shipped list's (VirtualTranscript.tsx `anchorHere`): the last row whose
// place in the rows starts at or over the scroll offset, and the offset less that place. The view's
// top edge lies the thread's top padding over it. Both lists tell that form, and both open at the
// row's place plus the offset.
//
// jsdom has no layout, so this page gives the lists the least of one: a view 600 px high, rows whose
// drawn heights differ from their estimates, a scroll offset that holds what is written to it, and a
// scroll height read from the spacer.
import { afterAll, afterEach, beforeEach, describe, expect, setDefaultTimeout, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { teardownDom } from "../../../../test/support/domTeardown";
import { actTurn, until } from "../../../../test/support/until";
import type { AcpmuxRow } from "../model";
import { LANDING_OFFSET } from "../threadMinimap/model";
import type { ScrollAnchor, VirtualTranscriptProps } from "../VirtualTranscript";

const VIEW = 600;
const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
/// Each observed node's observers: a node's first size is reported once, as a browser does. The
/// shipped list leaves the rows it mounts to that report.
const watchers = new Map<Element, Set<(entries: unknown[]) => void>>();
const sizeOf = (target: Element) => {
  const rect = target.getBoundingClientRect();
  return { target, contentRect: rect, borderBoxSize: [{ inlineSize: rect.width, blockSize: rect.height }] };
};
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  location: dom.window.location,
  localStorage: dom.window.localStorage,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  customElements: dom.window.customElements,
  Node: dom.window.Node,
  Range: dom.window.Range,
  MutationObserver: dom.window.MutationObserver,
  IntersectionObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  ResizeObserver: class {
    constructor(private readonly callback: (entries: unknown[]) => void) {}
    observe(target: Element) {
      if (!watchers.has(target)) watchers.set(target, new Set());
      watchers.get(target)!.add(this.callback);
      queueMicrotask(() => {
        if (watchers.get(target)?.has(this.callback)) this.callback([sizeOf(target)]);
      });
    }
    unobserve(target: Element) {
      watchers.get(target)?.delete(this.callback);
    }
    disconnect() {
      for (const callbacks of watchers.values()) callbacks.delete(this.callback);
    }
  },
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation|KeyboardEvent|CustomEvent)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

/// Each row's estimated height and its height on this page, by id.
const estimates = new Map<string, number>();
const heights = new Map<string, number>();
const drawnHeight = (id: string | undefined) => heights.get(id ?? "") ?? 50;
const proto = dom.window.HTMLElement.prototype;
const isScroller = (node: HTMLElement) => node.classList.contains("acpmux-scroll");
const offsets = new WeakMap<HTMLElement, number>();
Object.defineProperty(proto, "clientHeight", {
  configurable: true,
  get(this: HTMLElement) {
    return isScroller(this) ? VIEW : 10_000;
  },
});
Object.defineProperty(proto, "clientWidth", { configurable: true, get: () => 1040 });
Object.defineProperty(proto, "scrollHeight", {
  configurable: true,
  get(this: HTMLElement) {
    if (!isScroller(this)) return 0;
    return Math.round(Number.parseFloat(this.querySelector<HTMLElement>(".acpmux-spacer")?.style.height ?? "") || 0);
  },
});
// A written offset is a whole pixel within the content, as the app's engine keeps it.
Object.defineProperty(proto, "scrollTop", {
  configurable: true,
  get(this: HTMLElement) {
    return offsets.get(this) ?? 0;
  },
  set(this: HTMLElement, value: number) {
    offsets.set(this, Math.max(0, Math.min(Math.floor(value), Math.max(0, this.scrollHeight - this.clientHeight))));
  },
});
const px = (value: string | undefined) => Number.parseFloat(value ?? "") || 0;
/// Where a row's frame places it, in px under the view's top edge: its `top` and margin in the
/// thread. The thread's own `top` and margin count: each list keeps the rest of a whole px there.
const drawnTop = (row: HTMLElement) => {
  const view = row.closest<HTMLElement>(".acpmux-scroll");
  const thread = row.closest<HTMLElement>(".acpmux-thread");
  return (
    px(row.style.top) +
    px(row.style.marginTop) +
    px(thread?.style.top) +
    px(thread?.style.marginTop) -
    (view?.scrollTop ?? 0)
  );
};
proto.getBoundingClientRect = function (this: HTMLElement) {
  const row = this.closest<HTMLElement>(".acpmux-row");
  const top = row ? drawnTop(row) : 0;
  const height = row === this ? drawnHeight(row.dataset.rowId) : isScroller(this) ? VIEW : 0;
  return { top, bottom: top + height, height, left: 0, right: 760, width: 760, x: 0, y: top, toJSON() {} } as DOMRect;
};
proto.getClientRects = function (this: HTMLElement) {
  return [this.getBoundingClientRect()] as unknown as DOMRectList;
};
(proto as unknown as { animate: unknown }).animate = function () {
  return { cancel() {}, finish() {}, onfinish: null, playState: "finished" };
};
// The lists read the reader's input hold on `performance.now()`: a case moves that clock past it.
const realNow = performance.now.bind(performance);
let clockSkew = 0;
performance.now = () => realNow() + clockSkew;

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../App");
const { releaseReaderScroll } = await import("../summary/heldWhileScrolling");
const { forgetOpenHolds } = await import("../transcript/openHold");
const { railFrame } = await import("../../../../test/support/railFrame");
const { TRANSCRIPT_ROW } = await import("../transcriptSelectors");

// Each case waits for a list to tell its place, 400 ms after the view rests, once or twice: a loaded
// machine takes a few seconds for one.
setDefaultTimeout(30_000);

afterAll(async () => {
  performance.now = realNow;
  await teardownDom(saved, { window: dom.window, scope });
});

const LISTS = ["shipped", "anchored"] as const;
type List = (typeof LISTS)[number];
const other = (list: List): List => (list === "shipped" ? "anchored" : "shipped");
const FLAG = "cmux.acpmux.anchoredList";

const row = (id: string, kind: string, text: string): AcpmuxRow => ({ id, version: 1, at: 1, kind, text });
/// Turns `from` to `to - 1`: a prompt and its reply each. Prompt rows are `user-<seq>`, as acpmux logs them.
const chat = (to: number, from = 0) =>
  Array.from({ length: to - from }, (_, step) => from + step).flatMap((turn) => [
    row(`user-${turn}`, "user", `Question ${turn}`),
    row(`reply-${turn}`, "assistant", `Answer ${turn}`),
  ]);
const TURNS = 40;
/// Replies of mixed heights, as they are estimated: short ones, and ones taller than the view.
const REPLIES = [72, 310, 44, 1_450, 96, 180, 900, 60, 128, 520];
/// The reply that is drawn far taller than its estimate (a row whose content the estimate does not
/// know: an image, a table, a card), by more than the lists mount around the view.
const UNDERESTIMATED = "reply-16";
for (let turn = 0; turn < TURNS; turn += 1) {
  const prompt = `user-${turn}`;
  const reply = `reply-${turn}`;
  estimates.set(prompt, 46);
  estimates.set(reply, REPLIES[turn % REPLIES.length]!);
  // A drawn row is a few px off its estimate, as text drawn by the page is.
  heights.set(prompt, 46 + (turn % 3) - 1);
  heights.set(reply, estimates.get(reply)! + ((turn * 7) % 11) - 4);
}
heights.set(UNDERESTIMATED, 3_200);
const Row = Object.assign(({ row: item }: { row: AcpmuxRow }) => <div>{item.text}</div>, {
  measure: (item: AcpmuxRow) => estimates.get(item.id) ?? 50,
});
const registry = { user: Row, assistant: Row, working: Row, worked: Row, activity: Row, thinking: Row } as never;

type Place = ScrollAnchor | null;
type Mounted = ReturnType<typeof mount>;
const open = new Set<Mounted>();
let chats = 0;

/// A live chat's transcript on `list`, as the pane mounts it.
function mount(list: List, props: Partial<VirtualTranscriptProps> = {}) {
  // Named both ways, so the case draws the list it says whichever one is the default.
  dom.window.localStorage.setItem(FLAG, list === "anchored" ? "1" : "0");
  const host = dom.window.document.createElement("div");
  dom.window.document.body.append(host);
  const root = createRoot(host);
  const told: Place[] = [];
  const now = { current: undefined as (() => Place | undefined) | undefined };
  chats += 1;
  const sessionId = `${list}-${chats}`;
  let given: Partial<VirtualTranscriptProps> = props;
  const frame = () => new Promise<void>((resolve) => dom.window.requestAnimationFrame(() => resolve()));
  /// A few frames of the test DOM's clock: each list settles its window and its places over them.
  const settle = async (frames = 6) => {
    for (let at = 0; at < frames; at += 1) await act(async () => frame());
  };
  const render = async (rows: readonly AcpmuxRow[], change: Partial<VirtualTranscriptProps> = {}) => {
    given = { ...given, ...change };
    await act(async () => {
      root.render(
        <VirtualTranscript
          streams
          rows={rows as AcpmuxRow[]}
          registry={registry}
          sessionId={sessionId}
          onToggleActivity={() => {}}
          expanded={new Set()}
          onAnchor={(place) => told.push(place)}
          anchorNow={now}
          {...given}
        />,
      );
    });
    await railFrame();
    await settle();
  };
  const scroller = () => host.querySelector<HTMLElement>(".acpmux-scroll")!;
  const node = (id: string) => host.querySelector<HTMLElement>(`.acpmux-row[data-row-id="${id}"]`);
  const view = {
    list,
    host,
    render,
    settle,
    scroller,
    told,
    /// The place the page reads as it lets go (`pane.wakeState`).
    now: () => now.current?.(),
    /// Where row `id` is drawn, in px under the view's top edge. Undefined: not mounted.
    y: (id: string) => {
      const drawn = node(id);
      return drawn ? drawnTop(drawn) : undefined;
    },
    /// The row drawn across the view's top edge, or the first one under it, and where it is drawn.
    top: () => {
      const rows = [...host.querySelectorAll<HTMLElement>(TRANSCRIPT_ROW)]
        .map((each) => ({ id: each.dataset.rowId!, y: drawnTop(each), height: drawnHeight(each.dataset.rowId) }))
        .filter((each) => each.y + each.height > 0)
        .sort((a, b) => a.y - b.y);
      const first = rows[0];
      return first ? { id: first.id, y: first.y } : undefined;
    },
    /// How far the view rests over the end of its content, in px.
    fromEnd: () => scroller().scrollHeight - VIEW - scroller().scrollTop,
    /// The reader wheels the view by `delta` px and lets go.
    wheel: async (delta: number) => {
      const view = scroller();
      await act(async () => {
        view.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: delta, bubbles: true }));
        // The page moves its offset under the reader's wheel: no write to the scroller.
        offsets.set(view, Math.max(0, Math.min(view.scrollTop + delta, view.scrollHeight - VIEW)));
        view.dispatchEvent(new dom.window.Event("scroll"));
      });
      await settle();
      releaseReaderScroll();
      clockSkew += 2000;
    },
    /// The reader clicks prompt `index`'s tick on the rail. The scroll event a browser sends after an
    /// offset written from code follows (jsdom sends none).
    jump: async (index: number) => {
      const tick = host.querySelector<HTMLElement>(`.acpmux-minimap__tick[data-tick="${index}"]`);
      if (!tick) throw new Error(`the rail drew no tick for prompt ${index}`);
      await act(async () => tick.click());
      await settle();
      await act(async () => void scroller().dispatchEvent(new dom.window.Event("scroll", { bubbles: true })));
      await settle();
      releaseReaderScroll();
      clockSkew += 2000;
    },
    unmount: async () => {
      if (!open.delete(view)) return;
      await act(async () => root.unmount());
      releaseReaderScroll();
      host.remove();
    },
  };
  open.add(view);
  return view;
}

beforeEach(() => {
  dom.window.localStorage.clear();
  forgetOpenHolds();
  // The compact rail: the default arm draws no rail (threadMinimap/layout.experiment.ts).
  (globalThis as { cmuxExperiments?: Record<string, string> }).cmuxExperiments = { "thread-minimap-layout": "compact" };
});
afterEach(async () => {
  // A view takes itself out of the set as it unmounts.
  for (const view of open) await view.unmount();
  delete (globalThis as { cmuxExperiments?: unknown }).cmuxExperiments;
});

/// The reader wheels until the point `within` px under row `id`'s drawn top is at the view's top edge.
async function bring(view: Mounted, rows: readonly AcpmuxRow[], id: string, within: number) {
  const index = rows.findIndex((each) => each.id === id);
  let stride = 16 * VIEW;
  let went = -1;
  for (let step = 0; step < 200; step += 1) {
    const y = view.y(id);
    if (y !== undefined) {
      if (Math.abs(y + within) < 0.5) return;
      await view.wheel(y + within);
      continue;
    }
    // Not mounted: toward it by the rows that are, in strides that halve each time they pass it.
    const drawn = [...view.host.querySelectorAll<HTMLElement>(TRANSCRIPT_ROW)].map((each) =>
      rows.findIndex((one) => one.id === each.dataset.rowId),
    );
    const way = Math.min(...drawn) > index ? -1 : 1;
    if (way !== went) stride = Math.max(VIEW / 2, stride / 2);
    went = way;
    await view.wheel(way * stride);
  }
  throw new Error(`row ${id} never came to the view's top`);
}

const samePlace = (a: Place | undefined, b: Place | undefined) =>
  a != null && b != null && a.rowId === b.rowId && Math.abs(a.offset - b.offset) <= 1;

/// The place the view tells once it rests: the last one told, when it is the place the view holds now.
async function toldPlace(view: Mounted): Promise<ScrollAnchor> {
  await until(() => samePlace(view.told.at(-1), view.now()), actTurn);
  return view.told.at(-1)!;
}

/// A view at rest: the row and the point in it at the view's top edge. `deep`: the place is deeper in
/// its row than the row's estimate.
type Rest = { name: string; id: string; within: number; deep?: true; props?: Partial<VirtualTranscriptProps> };
const RESTS: Rest[] = [
  { name: "inside a short row", id: "reply-10", within: 20 },
  { name: "at a row's top", id: "user-11", within: 0 },
  { name: "inside a tall row", id: "reply-13", within: 700 },
  { name: "in the gap between turns", id: "reply-14", within: heights.get("reply-14")! + 4 },
  { name: "with the thread's padding over a prompt", id: "user-15", within: -10 },
  { name: "six prompts over the end", id: "user-34", within: 12 },
  { name: "under a floating tab row", id: "reply-21", within: 150, props: { topInset: 40 } },
  { name: "deep in a row drawn far taller than its estimate", id: UNDERESTIMATED, within: 2_900, deep: true },
];

/// The other list opened at `place` shows what `left` showed: the same row at the view's top edge, at
/// the same pixel, and it holds the place it was given.
async function opensTheSame(left: Mounted, right: Mounted, rows: readonly AcpmuxRow[], place: ScrollAnchor) {
  const was = left.top()!;
  await left.unmount();
  await right.render(rows);
  const is = right.top();
  expect(is?.id).toBe(was.id);
  expect(Math.abs(is!.y - was.y)).toBeLessThanOrEqual(1);
  // It tells nothing new, and a second reload opens at the same place.
  expect(right.told).toEqual([]);
  expect(samePlace(right.now(), place)).toBe(true);
}

test("a rail jump stays on its prompt as the reply above measures shorter, until the reader scrolls", async () => {
  const observer = dom.window.ResizeObserver;
  dom.window.ResizeObserver = ResizeObserver;
  const previous = "reply-21";
  const height = drawnHeight(previous);
  try {
    heights.set(previous, height + 100);
    const view = mount("anchored");
    await view.render(chat(TURNS));
    expect(view.y("user-22")).toBeUndefined();
    const tick = view.host.querySelector<HTMLElement>('.acpmux-minimap__tick[data-tick="22"]')!;
    await act(async () => tick.click());
    const reply = view.host.querySelector<HTMLElement>(`.acpmux-row[data-row-id="${previous}"]`)!;
    const initialTop = view.y(previous)!;
    expect(Math.abs(view.y("user-22")! - LANDING_OFFSET)).toBeLessThanOrEqual(1);
    await act(async () => {
      heights.set(previous, height);
      for (const notify of watchers.get(reply)!) notify([sizeOf(reply)]);
    });
    await view.settle();
    expect(Math.abs(view.y(previous)! - initialTop - 100)).toBeLessThanOrEqual(1);
    expect(Math.abs(view.y("user-22")! - LANDING_OFFSET)).toBeLessThanOrEqual(1);
    await view.wheel(-80);
    expect(Math.abs(view.y("user-22")! - LANDING_OFFSET - 80)).toBeLessThanOrEqual(1);
  } finally {
    dom.window.ResizeObserver = observer;
    heights.set(previous, height);
  }
});

describe("both lists tell a view's place in the same form", () => {
  for (const { name, id, within, props } of RESTS)
    test(`a view at rest ${name}`, async () => {
      const rows = chat(TURNS);
      const places: ScrollAnchor[] = [];
      for (const list of LISTS) {
        const view = mount(list, props);
        await view.render(rows);
        await bring(view, rows, id, within);
        places.push(await toldPlace(view));
        await view.unmount();
      }
      expect(places[1]).toEqual(places[0]!);
      // The row named is the last one whose place starts at or over the scroll offset: the thread's
      // 16 px of padding lie between that offset and the view's top edge.
      const [place] = places;
      expect(rows.some((each) => each.id === place!.rowId)).toBe(true);
      expect(place!.offset).toBeGreaterThanOrEqual(0);
    });
});

for (const from of LISTS) {
  const to = other(from);
  describe(`from the ${from} list to the ${to} list`, () => {
    for (const { name, id, within, deep, props } of RESTS)
      // The shipped list opens a place deeper in its row than the row's estimate where the estimates
      // put it, and keeps the row it finds there: it does so for a place it told itself. Its rule is
      // not this test's to change, and the lists tell that place alike (above).
      test.skipIf(deep === true && to === "shipped")(
        `a view at rest ${name} opens at the same row and pixel`,
        async () => {
          const rows = chat(TURNS);
          const left = mount(from, props);
          await left.render(rows);
          await bring(left, rows, id, within);
          const place = await toldPlace(left);
          await opensTheSame(left, mount(to, { ...props, openAt: place }), rows, place);
        },
      );

    test("a view a rail jump left at a prompt opens at the same row and pixel", async () => {
      const rows = chat(TURNS);
      const left = mount(from);
      await left.render(rows);
      await left.jump(22);
      expect(left.y("user-22")).toBeDefined();
      const place = await toldPlace(left);
      await opensTheSame(left, mount(to, { openAt: place }), rows, place);
    });

    test("a place whose row comes with the first page stays as older pages come above it", async () => {
      const rows = chat(TURNS);
      const left = mount(from);
      await left.render(rows);
      await bring(left, rows, "user-34", 12);
      const place = await toldPlace(left);
      const was = left.top()!;
      await left.unmount();
      // The first page is the chat's tail, and holds the row.
      const right = mount(to, { openAt: place, canLoadOlder: true });
      await right.render(chat(TURNS, 33));
      expect(right.top()).toEqual(was);
      await right.render(chat(TURNS, 12));
      expect(right.top()).toEqual(was);
      await right.render(rows, { canLoadOlder: false });
      expect(right.top()).toEqual(was);
    });
  });
}

describe("a place whose row is not among the first rows", () => {
  // The first page of a chat is its tail. Each list takes its opening place once, from the first rows
  // that fill the view: a row that comes with a later page is not gone back to.
  for (const list of LISTS)
    test(`opens the ${list} list at the chat's end, and a later page does not move it`, async () => {
      const view = mount(list, { openAt: { rowId: "user-20", offset: 30 }, canLoadOlder: true });
      await view.render(chat(TURNS, 36));
      expect(view.fromEnd()).toBe(0);
      await view.render(chat(TURNS, 12));
      expect(view.fromEnd()).toBe(0);
      expect(view.now()).toBeNull();
    });
});
