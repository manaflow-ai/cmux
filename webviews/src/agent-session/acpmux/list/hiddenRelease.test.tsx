// l10n-allow-file: test fixtures.
// A hidden page's chat lets go of its transcript's rows and draws them again where they lay
// (transcript/useHiddenRelease.ts), on both lists: the shipped transcript (VirtualTranscript.tsx
// `TranscriptView`) and the anchored list (list/AnchoredList.tsx, behind its flag). Each case mounts a
// live chat's pane on one list and expects the same: hidden, no row is mounted, the scroller is marked
// for the chat copy's writer and keeps its offset; shown, the rows the view shows are back in the same
// task, fewer than before, with the same top row at the same place and no entrance; the rest come back
// in the frames after. A focused row, selected text and a page the host keeps drawn keep the rows.
// The last cases are the anchored list's own: what its client hears while the rows are let go, and what it draws of a
// streaming reply under the app's own transcript (metalRows/useCoveredRows.ts).
//
// In a browser, with painted frames: test/agent-pane-hidden-release-anchor.test.ts.
import { afterAll, afterEach, beforeEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../model";
import type { VirtualTranscriptProps } from "../VirtualTranscript";
import { teardownDom } from "../../../../test/support/domTeardown";
import { installJsdomScroller, scrollerEnd } from "../../../../test/support/jsdomScroller";

const dom = new JSDOM("<!doctype html><body></body>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
/// The page's clock and its frames, which only the test moves.
let now = 1_000;
const pageClock = performance.now;
performance.now = () => now;
const frames = new Map<number, FrameRequestCallback>();
let lastFrame = 0;
const requestFrame = (callback: FrameRequestCallback) => {
  frames.set(++lastFrame, callback);
  return lastFrame;
};
const cancelFrame = (handle: number) => void frames.delete(handle);
dom.window.requestAnimationFrame = requestFrame;
dom.window.cancelAnimationFrame = cancelFrame;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  localStorage: dom.window.localStorage,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  customElements: dom.window.customElements,
  Node: dom.window.Node,
  MutationObserver: dom.window.MutationObserver,
  IntersectionObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  ResizeObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: requestFrame,
  cancelAnimationFrame: cancelFrame,
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation|WheelEvent|KeyboardEvent)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

// jsdom has no layout: a 600 px view 760 px wide, rows at their estimated heights, and a scroll offset
// that moves only when written, with no scroll event.
const VIEWPORT = 600;
const proto = dom.window.HTMLElement.prototype;
Object.defineProperty(proto, "clientWidth", { configurable: true, get: () => 760 });
installJsdomScroller(dom.window as never, () => VIEWPORT);
/// Where a mounted row is drawn, in px under the scroller's top edge.
const screenY = (row: HTMLElement) => {
  const scroller = row.closest<HTMLElement>(".acpmux-scroll");
  const thread = row.closest<HTMLElement>(".acpmux-thread");
  if (!scroller || !thread) return 0;
  return (
    (parseFloat(thread.style.top) || 0) +
    (parseFloat(row.style.top) || 0) +
    (parseFloat(row.style.marginTop) || 0) -
    scroller.scrollTop
  );
};
const box = (top: number, width: number, height: number) =>
  ({ left: 0, top, width, height, right: width, bottom: top + height, x: 0, y: top, toJSON: () => ({}) }) as DOMRect;
// A row's own box has a place and no height: a height here is read as the row's drawn height
// (transcript/drawnHeight.ts), and the rows keep their estimates.
proto.getBoundingClientRect = function (this: HTMLElement) {
  if (this.classList.contains("acpmux-scroll")) return box(0, 760, VIEWPORT);
  if (this.classList.contains("acpmux-row")) return box(screenY(this), 760, 0);
  return box(0, 0, 0);
};
(proto as unknown as { animate: unknown }).animate = () => ({
  cancel() {},
  finish() {},
  onfinish: null,
  playState: "running",
});

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../VirtualTranscript");
const { TRANSCRIPT_ROWS_RELEASED_ATTRIBUTE } = await import("../chatSnapshot/shared");
const { turnView, turnViewFrom } = await import("../conversation/turns");
const { releaseReaderScroll } = await import("../summary/heldWhileScrolling");
const { TRANSCRIPT_ROW } = await import("../transcriptSelectors");
const { drawnNow } = await import("../transcript/drawnNow");

afterAll(async () => {
  performance.now = pageClock;
  await teardownDom(saved, { window: dom.window, scope });
});

const LISTS = ["shipped", "anchored"] as const;
type List = (typeof LISTS)[number];
const FLAG = "cmux.acpmux.anchoredList";
const doc = dom.window.document;
const noop = () => {};
/// A task of the page: the release waits one, and the lists' own timers run in it.
const task = () => new Promise<void>((resolve) => setTimeout(resolve, 0));
/// One display frame, then the task after it.
const nextFrame = async () => {
  now += 16;
  const due = [...frames.values()];
  frames.clear();
  for (const callback of due) callback(now);
  await task();
};
const settle = async (count = 60) => {
  for (let frame = 0; frame < count; frame += 1) await act(nextFrame);
};

/// An hour ago: history.
const past = Date.now() - 3_600_000;
const row = (id: string, kind: string, text?: string, at = past): AcpmuxRow => ({ id, kind, text, version: 1, at });
const turn = (index: number, at = past): AcpmuxRow[] => [
  row(`t${index}-user`, "user", `Question ${index} of the chat`, at),
  row(`t${index}-answer`, "assistant", `Answer ${index}.\n\nWith a second paragraph so the turn has height.`, at),
  { ...row(`t${index}-end`, "turnSummary", undefined, at), status: "completed", durationMs: 1_000 },
];
const turnsOf = (count: number) => Array.from({ length: count }, (_, index) => turn(index)).flat();
const TURNS = 40;

type Mounted = Awaited<ReturnType<typeof mount>>;
let open: Mounted | undefined;
let chats = 0;

/// A live chat's transcript on `list`, settled at its latest row.
async function mount(list: List, given: Partial<VirtualTranscriptProps> = {}) {
  if (list === "anchored") dom.window.localStorage.setItem(FLAG, "1");
  else dom.window.localStorage.removeItem(FLAG);
  const stage = doc.createElement("div");
  stage.className = "acpmux-stage";
  doc.body.append(stage);
  const root = createRoot(stage);
  const sessionId = `chat-hidden-${(chats += 1)}`;
  let props: Partial<VirtualTranscriptProps> & { rows: readonly AcpmuxRow[] } = {
    rows: turnView(turnsOf(TURNS), new Set()),
    ...given,
  };
  const expanded = new Set<string>();
  const render = (change: Partial<VirtualTranscriptProps> = {}) => {
    props = { ...props, ...change };
    return act(async () =>
      root.render(
        <VirtualTranscript
          streams
          jumpButton
          sessionId={sessionId}
          onToggleActivity={noop}
          expanded={expanded}
          {...props}
        />,
      ),
    );
  };
  await render();
  await settle();
  const scroller = doc.querySelector<HTMLElement>(".acpmux-scroll")!;
  const rows = () => [...scroller.querySelectorAll<HTMLElement>(`.acpmux-thread ${TRANSCRIPT_ROW}`)];
  const mounted = {
    list,
    root,
    stage,
    render,
    scroller,
    rows,
    ids: () =>
      rows()
        .map((node) => node.dataset.rowId!)
        .sort(),
    rowNode: (id: string) => rows().find((node) => node.dataset.rowId === id),
    /// The transcript as drawn: its mounted rows, and the last row that starts at or over the view's
    /// top with where it is drawn.
    read() {
      const drawn = rows()
        .map((node) => ({ id: node.dataset.rowId!, y: screenY(node) }))
        .sort((a, b) => a.y - b.y);
      const top = drawn.filter((each) => each.y <= 0).at(-1) ?? drawn[0];
      return {
        count: drawn.length,
        released: scroller.hasAttribute(TRANSCRIPT_ROWS_RELEASED_ATTRIBUTE),
        scrollTop: scroller.scrollTop,
        top: top?.id ?? "",
        y: top?.y ?? 0,
      };
    },
    /// The rows drawn with a motion: an entrance or the load fade.
    animated: () =>
      [...scroller.querySelectorAll<HTMLElement>(".acpmux-row--enter, .acpmux-row--message-enter, .cmux-load-fade")]
        .map((each) => each.closest<HTMLElement>("[data-row-id]")?.dataset.rowId)
        .filter(Boolean),
    /// The reader scrolls by `delta` px with a trackpad: the wheel, then the browser's own move and its event.
    async wheel(delta: number) {
      await act(async () => {
        const event = new dom.window.WheelEvent("wheel", { bubbles: true, deltaY: delta });
        Object.defineProperty(event, "timeStamp", { value: now });
        (scroller.querySelector(".acpmux-row") ?? scroller).dispatchEvent(event);
        // scroll-writer-ok: the reader's own scroll, as a browser moves the view.
        scroller.scrollTop += delta;
        scroller.dispatchEvent(new dom.window.Event("scroll"));
      });
      await settle();
      // The scroll rests: each list lets go of the rows it mounted ahead of it.
      // fixed-wait: the lists' own rest timers run on the real clock (400 ms, listEngine.ts REST_MS).
      await act(() => new Promise<void>((resolve) => setTimeout(resolve, 500)));
      await settle();
    },
  };
  open = mounted;
  return mounted;
}

/// The page hides as the app's hidden chat pages do: `visibilityState` reads "hidden" and
/// `visibilitychange` fires. `drawn`: the host keeps it drawn out of sight (pages/shared/drawnAway.ts).
/// Returns once the task the release waits has passed.
async function hide(drawn = false) {
  (dom.window as unknown as { __cmuxDrawnAway?: { away: boolean } }).__cmuxDrawnAway = { away: drawn };
  Object.defineProperty(doc, "visibilityState", { configurable: true, get: () => "hidden" });
  await act(async () => {
    doc.dispatchEvent(new dom.window.Event("visibilitychange"));
    await task();
  });
}
/// The page shows again. Returns with no frame run: what is drawn then is the first frame back.
async function show() {
  delete (dom.window as unknown as { __cmuxDrawnAway?: unknown }).__cmuxDrawnAway;
  delete (doc as unknown as Record<string, unknown>).visibilityState;
  await act(async () => {
    doc.dispatchEvent(new dom.window.Event("visibilitychange"));
  });
}

beforeEach(() => {
  dom.window.localStorage.clear();
  delete doc.documentElement.dataset.agentMotion;
});
afterEach(async () => {
  delete (dom.window as unknown as { __cmuxDrawnAway?: unknown }).__cmuxDrawnAway;
  delete (doc as unknown as Record<string, unknown>).visibilityState;
  releaseReaderScroll();
  if (open) {
    await act(async () => open!.root.unmount());
    open.stage.remove();
  }
  open = undefined;
  doc.getSelection()?.removeAllRanges();
  // Past every hold of the last case (the reader's input).
  now += 10_000;
});

for (const list of LISTS) {
  describe(`a hidden page's transcript on the ${list} list`, () => {
    const places: { name: string; place: (chat: Mounted) => Promise<unknown> }[] = [
      { name: "following the latest row", place: async () => {} },
      { name: "scrolled up into the middle", place: (chat) => chat.wheel(-2_407) },
    ];
    for (const { name, place } of places)
      test(`${name}: hidden, no rows; shown, the same rows at the same place in the first frame`, async () => {
        const chat = await mount(list);
        await place(chat);
        const before = chat.read();
        const ids = chat.ids();
        expect(before.count).toBeGreaterThan(0);
        expect(before.released).toBe(false);
        expect(before.top).not.toBe("");
        if (name.startsWith("following")) expect(before.scrollTop).toBe(scrollerEnd(chat.scroller));
        else expect(before.scrollTop).toBe(scrollerEnd(chat.scroller) - 2_407);

        await hide();
        const hidden = chat.read();
        expect({ count: hidden.count, released: hidden.released }).toEqual({ count: 0, released: true });
        // The scroll range and position stay: the rows' heights outlive the rows.
        expect(hidden.scrollTop).toBe(before.scrollTop);

        await show();
        const shown = chat.read();
        expect(shown.released).toBe(false);
        expect(shown.count).toBeGreaterThan(0);
        expect({ top: shown.top, y: shown.y }).toEqual({ top: before.top, y: before.y });
        expect(shown.scrollTop).toBe(before.scrollTop);
        // That frame built only the rows it shows, and none of them enters.
        expect(shown.count).toBeLessThan(before.count);
        expect(chat.animated()).toEqual([]);
        await settle();
        const after = chat.read();
        expect(chat.ids()).toEqual(ids);
        expect({ top: after.top, y: after.y, scrollTop: after.scrollTop }).toEqual({
          top: before.top,
          y: before.y,
          scrollTop: before.scrollTop,
        });
        expect(chat.animated()).toEqual([]);
      });

    test("a reply that arrives while hidden: a view that follows shows its end in the first frame back, in place", async () => {
      const chat = await mount(list);
      await hide();
      // A turn made now: live rows, which would enter on a page that shows.
      const rows = turnView([...turnsOf(TURNS), ...turn(TURNS, Date.now())], new Set());
      await chat.render({ rows });
      expect(chat.read()).toMatchObject({ count: 0, released: true });
      await show();
      expect(chat.read().released).toBe(false);
      expect(chat.scroller.scrollTop).toBe(scrollerEnd(chat.scroller));
      expect(chat.ids()).toContain(`t${TURNS}-answer`);
      expect(chat.animated()).toEqual([]);
      await settle();
      expect(chat.scroller.scrollTop).toBe(scrollerEnd(chat.scroller));
      expect(chat.animated()).toEqual([]);
    });

    test("a reply that arrives while hidden under a reader scrolled up: the reader's place stays", async () => {
      const chat = await mount(list);
      await chat.wheel(-2_407);
      const before = chat.read();
      await hide();
      await chat.render({ rows: turnView([...turnsOf(TURNS), ...turn(TURNS, Date.now())], new Set()) });
      expect(chat.read()).toMatchObject({ count: 0, released: true });
      await show();
      const shown = chat.read();
      expect({ top: shown.top, y: shown.y, scrollTop: shown.scrollTop }).toEqual({
        top: before.top,
        y: before.y,
        scrollTop: before.scrollTop,
      });
      expect(chat.animated()).toEqual([]);
    });

    test("the rows stay for the task the page hides in: the chat copy's writer reads them first", async () => {
      const chat = await mount(list);
      const before = chat.ids();
      Object.defineProperty(doc, "visibilityState", { configurable: true, get: () => "hidden" });
      await act(async () => {
        doc.dispatchEvent(new dom.window.Event("visibilitychange"));
      });
      expect(chat.read().released).toBe(false);
      expect(chat.ids()).toEqual(before);
      await act(task);
      expect(chat.read()).toMatchObject({ count: 0, released: true });
    });

    test("a focused row keeps the rows", async () => {
      const chat = await mount(list);
      const before = chat.ids();
      const focused = chat.rows().at(-1)!;
      focused.tabIndex = 0;
      await act(async () => focused.focus());
      expect(doc.activeElement === focused).toBe(true);
      await hide();
      expect(chat.read().released).toBe(false);
      expect(chat.ids()).toEqual(before);
      await show();
      expect(chat.ids()).toEqual(before);
    });

    test("selected text that starts in the transcript keeps the rows", async () => {
      const chat = await mount(list);
      const before = chat.ids();
      doc.getSelection()!.selectAllChildren(chat.rows().at(-2)!);
      expect(doc.getSelection()!.isCollapsed).toBe(false);
      await hide();
      expect(chat.read().released).toBe(false);
      expect(chat.ids()).toEqual(before);
    });

    test("a page the host keeps drawn out of sight keeps the rows, and lets them go once the engine stops drawing it", async () => {
      const chat = await mount(list);
      const before = chat.ids();
      await hide(true);
      expect(chat.read().released).toBe(false);
      expect(chat.ids()).toEqual(before);
      // Past its keep the host lets the page go hidden for real.
      await hide();
      expect(chat.read()).toMatchObject({ count: 0, released: true });
      // Drawn again by the engine, still out of the reader's sight: the rows are back at once.
      (dom.window as unknown as { __cmuxDrawnAway?: { away: boolean } }).__cmuxDrawnAway = { away: true };
      await act(async () => {
        doc.dispatchEvent(new dom.window.Event("visibilitychange"));
      });
      expect(doc.visibilityState).toBe("hidden");
      expect(chat.read().released).toBe(false);
      expect(chat.read().count).toBeGreaterThan(0);
    });
  });
}

describe("what the anchored list tells the chat's client while its rows are let go", () => {
  test("no row as seen and no ask for history; the row to keep from in the commit that moves it", async () => {
    const seen: string[][] = [];
    const kept: (string | null)[] = [];
    let older = 0;
    const chat = await mount("anchored", {
      canLoadOlder: true,
      onSeenRows: (rows) => seen.push(rows.map((each) => each.id)),
      onKeepFrom: (id) => kept.push(id),
      onLoadOlder: async () => void (older += 1),
    });
    expect(seen.length).toBeGreaterThan(0);
    expect(kept.length).toBeGreaterThan(0);
    // A reply arrives, and the page hides before the frame that tells its rows as seen.
    const grown = [...turnsOf(TURNS), ...turn(TURNS, Date.now())];
    await chat.render({ rows: turnView(grown, new Set()) });
    await hide();
    const told = { seen: seen.length, kept: kept.length, older };
    // More of it streams into the hidden page. The view the list keeps follows it: the client hears
    // its oldest row in that commit, with no frame.
    await chat.render({ rows: turnView([...grown, ...turn(TURNS + 1, Date.now())], new Set()) });
    expect(kept.length).toBe(told.kept + 1);
    expect(kept.at(-1)).not.toBe(kept.at(-2));
    // Frames that run all the same tell no row the page did not show, and ask for no history.
    await settle(5);
    expect(seen.length).toBe(told.seen);
    expect(older).toBe(told.older);
    // Shown again: the rows on screen are seen in the next frame.
    await show();
    await settle(3);
    expect(seen.length).toBeGreaterThan(told.seen);
    expect(seen.at(-1)).toContain(`t${TURNS + 1}-answer`);
  });
});

test("a list under the app's transcript takes a streaming reply's text on a slow beat and the rest at once, and the app each chunk", async () => {
  const said = ["The ferns", " need water", " twice a week", " in summer."];
  // What did not move is the same row at each chunk, as the pane keeps it.
  const before = [...turnsOf(TURNS), row("ferns-user", "user", "And the ferns?")];
  const over = { ...row("ferns-end", "turnSummary"), status: "completed", durationMs: 1_000 };
  let last: ReturnType<typeof turnViewFrom> | undefined;
  const ferns = (chunks: number, ended = false) => {
    const answer = { ...row("ferns-answer", "assistant", said.slice(0, chunks).join("")), version: chunks };
    const rows = [...before, ...(ended ? [answer, over] : [{ ...answer, streaming: true }])];
    last = turnViewFrom(rows, new Set(), { working: !ended }, last);
    return last.rows;
  };
  const mode = (value: string) =>
    act(async () => {
      doc.documentElement.dataset.metalTranscript = value;
      await task();
    });
  try {
    await mode("solo");
    const chat = await mount("anchored", { rows: ferns(1) });
    /// The reply as the page draws it once the frames that bring its words in have run.
    const drawn = async () => {
      await settle();
      return chat.rowNode("ferns-answer")?.textContent ?? "";
    };
    const forApp = (rows: readonly AcpmuxRow[]) => drawnNow(rows).find((each) => each.id === "ferns-answer")?.text;
    const first = await drawn();
    for (const chunks of [2, 3]) {
      const rows = ferns(chunks);
      await chat.render({ rows });
      expect([await drawn(), forApp(rows)]).toEqual([first, said.slice(0, chunks).join("")]);
    }
    // fixed-wait: the beat runs on the real clock (useCoveredRows.ts BEAT_MS).
    await act(() => new Promise<void>((resolve) => setTimeout(resolve, 600)));
    const second = await drawn();
    expect(second).toContain("need water twice");
    await chat.render({ rows: ferns(4) });
    expect(await drawn()).toBe(second);
    // The turn's end brings another row: the whole reply with it.
    await chat.render({ rows: ferns(4, true) });
    expect(await drawn()).toBe(said.join(""));
    // Side by side the page's transcript is one the reader sees.
    await mode("split");
    await chat.render({ rows: ferns(1) });
    await chat.render({ rows: ferns(2) });
    expect(await drawn()).toContain("need");
  } finally {
    delete doc.documentElement.dataset.metalTranscript;
  }
});
