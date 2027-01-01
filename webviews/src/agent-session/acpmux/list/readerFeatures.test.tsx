// l10n-allow-file: test fixtures.
// The reader's features on both lists: the shipped transcript (VirtualTranscript.tsx `TranscriptView`)
// and the anchored list (list/AnchoredList.tsx, behind its flag). Each test mounts a live chat's
// transcript on one list and expects the same behaviour: Find in Chat's reveal, a row reveal, the keys
// on a focused row, Jump up, "New since you looked", and the pointed turn.
import { afterAll, afterEach, beforeEach, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { readFileSync } from "node:fs";
import postcss from "postcss";
import type { ChatFind } from "../conversation/chatFind";
import type { AcpmuxRow } from "../model";
import type { VirtualTranscriptProps } from "../VirtualTranscript";
import { settleReact } from "../../../../test/support/domTeardown";
import { installJsdomScroller, scrollerEnd } from "../../../../test/support/jsdomScroller";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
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
  // A frame's time on the clock the code reads (`performance.now()`, Bun's), as in a browser.
  requestAnimationFrame: (callback: FrameRequestCallback) =>
    dom.window.requestAnimationFrame(() => callback(performance.now())),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

// jsdom has no layout: a 600 px view, rows at their estimated heights, and a scroll offset that moves
// only when written, with no scroll event.
const VIEWPORT = 600;
const HEADER = 44;
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 760 });
Object.defineProperty(dom.window.HTMLElement.prototype, "offsetHeight", {
  configurable: true,
  get(this: HTMLElement) {
    return this.classList.contains("acpmux-header") ? HEADER : 0;
  },
});
installJsdomScroller(dom.window as never, () => VIEWPORT);
const copied: string[] = [];
Object.defineProperty(dom.window.navigator, "clipboard", {
  value: { writeText: async (text: string) => void copied.push(text) },
});

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../VirtualTranscript");
const { turnView } = await import("../conversation/turns");
const { keepIdle, loadIdle } = await import("../jumpUp");
const { JUMP_LATEST } = await import("../transcriptSelectors");
const { SINCE_DIVIDER } = await import("../model");
const { resetUnreadForTest, readUnread } = await import("../conversation/unreadState");
const { topZoneOffset } = await import("../overlayLayout");
const { setUnreadBannerMode } = await import("../chatDisplay");

afterAll(async () => {
  await settleReact();
  dom.window.close();
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
});

const LISTS = ["shipped", "anchored"] as const;
type List = (typeof LISTS)[number];
const FLAG = "cmux.acpmux.anchoredList";
const SESSION = "chat-reader";
const doc = dom.window.document;
const noop = () => {};
const nextFrame = () => new Promise<void>((resolve) => dom.window.requestAnimationFrame(() => resolve()));
const settle = async (count = 3) => {
  for (let frame = 0; frame < count; frame += 1) await act(async () => nextFrame());
};

const row = (id: string, kind: string, text?: string): AcpmuxRow => ({ id, kind, text, version: 1, at: 1 });
const turn = (index: number): AcpmuxRow[] => [
  row(`t${index}-user`, "user", `Question ${index}`),
  row(`t${index}-answer`, "assistant", `Answer ${index}.\n\nWith a second paragraph so the turn has height.`),
  { ...row(`t${index}-end`, "turnSummary"), status: "completed", durationMs: 1_000 },
];
const TURNS = 22;
const turns = Array.from({ length: TURNS }, (_, index) => turn(index)).flat();

type Mounted = Awaited<ReturnType<typeof mount>>;
let open: Mounted | undefined;

/// A live chat's transcript on `list`, as the pane mounts it. `kept`: the idle stretch the chat kept.
async function mount(list: List, props: Partial<VirtualTranscriptProps> & { rows: readonly AcpmuxRow[] }) {
  // Named both ways, so the case draws the list it says whichever one is the default.
  dom.window.localStorage.setItem(FLAG, list === "anchored" ? "1" : "0");
  const root = createRoot(doc.getElementById("root")!);
  let now: Partial<VirtualTranscriptProps> & { rows: readonly AcpmuxRow[] } = props;
  const expanded = new Set<string>();
  const render = (change: Partial<VirtualTranscriptProps> = {}) => {
    now = { ...now, ...change };
    return act(async () =>
      root.render(
        <>
          <div className="acpmux-header" />
          <VirtualTranscript streams sessionId={SESSION} onToggleActivity={noop} expanded={expanded} {...now} />
        </>,
      ),
    );
  };
  await render();
  await settle();
  const scroller = doc.querySelector<HTMLElement>(".acpmux-scroll")!;
  const mounted = {
    root,
    render,
    scroller,
    rowNode: (id: string) =>
      [...scroller.querySelectorAll<HTMLElement>(".acpmux-row")].find((node) => node.dataset.rowId === id),
    /// Where a mounted row is drawn, in px under the scroller's top edge.
    screenY(id: string) {
      const node = this.rowNode(id);
      if (!node) return undefined;
      const thread = scroller.querySelector<HTMLElement>(".acpmux-thread")!;
      return (
        (parseFloat(thread.style.top) || 0) +
        (parseFloat(node.style.top) || 0) +
        (parseFloat(node.style.marginTop) || 0) -
        scroller.scrollTop
      );
    },
    /// The scroll event a browser sends the frame after an offset written from code (jsdom sends none).
    async scrollEvent() {
      await act(async () => {
        scroller.dispatchEvent(new dom.window.Event("scroll", { bubbles: true }));
      });
      await settle();
    },
    /// The reader scrolls by `delta` px with the wheel.
    async wheel(delta: number) {
      await act(async () => {
        scroller.dispatchEvent(new dom.window.WheelEvent("wheel", { bubbles: true, deltaY: delta }));
        // scroll-writer-ok: the reader's own scroll, as a browser moves the view.
        scroller.scrollTop += delta;
        scroller.dispatchEvent(new dom.window.Event("scroll", { bubbles: true }));
      });
      await settle();
    },
  };
  open = mounted;
  return mounted;
}

beforeEach(() => {
  dom.window.localStorage.clear();
  resetUnreadForTest();
  copied.length = 0;
  // The unread banner is a setting, off by default.
  setUnreadBannerMode("expanded");
});
afterEach(async () => {
  if (open) await act(async () => open!.root.unmount());
  open = undefined;
  delete (globalThis as { cmuxExperiments?: unknown }).cmuxExperiments;
  setUnreadBannerMode("off");
});

/// A turn whose reply is tall, with one match for "needle" at its end.
const tallTurn: AcpmuxRow[] = [
  row("tall-user", "user", "Question tall"),
  row("tall-answer", "assistant", `${"A filler paragraph.\n\n".repeat(60)}The needle is here.`),
  { ...row("tall-end", "turnSummary"), status: "completed", durationMs: 1_000 },
];

/// jsdom draws no text: this gives the scroller, the rows and a Find match their boxes, with the
/// match `within` px under its row's top in a view 600 px high, and a highlight registry for Find to
/// paint into. `restore` puts the page back.
function drawMatches(chat: Mounted, within: number) {
  const registry = new Map<string, Set<Range>>();
  const rect = (top: number, height: number) =>
    ({
      top,
      bottom: top + height,
      height,
      left: 0,
      right: 760,
      width: 760,
      x: 0,
      y: top,
      toJSON: () => ({}),
    }) as DOMRect;
  const elementRect = dom.window.HTMLElement.prototype.getBoundingClientRect;
  const rangeProto = dom.window.Range.prototype as { getBoundingClientRect?: () => DOMRect };
  const rangeRect = rangeProto.getBoundingClientRect;
  const drawn = {
    within,
    restore() {
      dom.window.HTMLElement.prototype.getBoundingClientRect = elementRect;
      if (rangeRect) rangeProto.getBoundingClientRect = rangeRect;
      else delete rangeProto.getBoundingClientRect;
      for (const [key, value] of Object.entries(before)) {
        if (value === undefined) delete scope[key];
        else scope[key] = value;
      }
    },
  };
  dom.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
    if (this === chat.scroller) return rect(0, VIEWPORT);
    const y = this.classList.contains("acpmux-row") ? chat.screenY(this.dataset.rowId!) : undefined;
    return y === undefined ? elementRect.call(this) : rect(y, 0);
  };
  rangeProto.getBoundingClientRect = function (this: Range) {
    const held = this.startContainer.parentElement?.closest<HTMLElement>(".acpmux-row");
    return rect((chat.screenY(held?.dataset.rowId ?? "") ?? 0) + drawn.within, 20);
  };
  const before = { CSS: scope.CSS, Highlight: scope.Highlight, NodeFilter: scope.NodeFilter };
  Object.assign(scope, {
    CSS: { highlights: registry },
    Highlight: class extends Set<Range> {
      priority = 0;
      constructor(...ranges: Range[]) {
        super(ranges);
      }
    },
    NodeFilter: dom.window.NodeFilter,
  });
  return drawn;
}

const findOf = (rows: readonly AcpmuxRow[], rowId: string, query: string): ChatFind => ({
  open: true,
  query,
  matches: [{ rowIndex: rows.findIndex((shown) => shown.id === rowId), rowId, occurrence: 0 }],
  active: 0,
  show: noop,
  hide: noop,
  setQuery: noop,
  next: noop,
  previous: noop,
  focusRequest: 1,
});

for (const list of LISTS) {
  describe(`Find in Chat on the ${list} list`, () => {
    test("a new match's row goes a third down the view, and the view stays there as the chat measures again", async () => {
      const rows = turnView(turns, new Set());
      const chat = await mount(list, { rows });
      expect(chat.scroller.scrollTop).toBe(scrollerEnd(chat.scroller));
      await chat.render({ find: findOf(rows, "t3-user", "Question 3") });
      const atMatch = chat.scroller.scrollTop;
      expect(atMatch).toBeLessThan(scrollerEnd(chat.scroller) - VIEWPORT);
      await settle();
      // The row's top is a third down the view, under the thread's own top padding.
      const y = chat.screenY("t3-user")!;
      expect(y).toBeGreaterThanOrEqual(VIEWPORT / 3);
      expect(y).toBeLessThanOrEqual(VIEWPORT / 3 + 17);
      // A new turn arrives: the view stays on the match, not back at the latest message.
      await chat.render({ rows: turnView([...turns, ...turn(TURNS)], new Set()) });
      await settle();
      expect(chat.scroller.scrollTop).toBe(atMatch);
    });

    test("a match already whole in view moves nothing, and the view stops following", async () => {
      const rows = turnView(turns, new Set());
      const chat = await mount(list, { rows });
      const atMatch = chat.scroller.scrollTop;
      await chat.render({ find: findOf(rows, `t${TURNS - 1}-user`, `Question ${TURNS - 1}`) });
      expect(chat.scroller.scrollTop).toBe(atMatch);
      await chat.render({ rows: turnView([...turns, ...turn(TURNS)], new Set()) });
      await settle();
      expect(chat.scroller.scrollTop).toBe(atMatch);
      await chat.render({ find: undefined });
      await settle();
      expect(chat.scroller.scrollTop).toBe(atMatch);
    });

    for (const mode of ["find", "count"] as const)
      test(`the reader's input cancels a pending ${mode} reveal before its row arrives, and a new one still moves`, async () => {
        const rows = turnView(turns, new Set());
        const late = row("late-answer", "assistant", "Late answer.\n\n".repeat(30));
        const find = findOf([...rows, late], late.id, "Late answer");
        const asked = (key: number) =>
          mode === "find"
            ? { find: { ...find, query: key === 1 ? "Late answer" : "Late" } }
            : { reveal: { rowId: late.id, key, toolId: "late" } };
        const chat = await mount(list, { rows, ...asked(1) });
        await chat.wheel(-80);
        const parked = chat.scroller.scrollTop;
        await chat.render({ rows: [...rows, late] });
        await settle();
        expect(chat.scroller.scrollTop).toBe(parked);
        // A new explicit request remains usable within the same input hold.
        await chat.render(asked(2));
        await settle();
        expect(chat.scroller.scrollTop).toBeGreaterThan(parked);
      });

    test("a match deep in a tall row comes a third down the view, and is brought back there until the reader scrolls", async () => {
      const rows = turnView([...turns.slice(0, 12), ...tallTurn, ...turns.slice(12)], new Set());
      const chat = await mount(list, { rows });
      const drawn = drawMatches(chat, 700);
      const matchY = () => chat.screenY("tall-answer")! + drawn.within;
      try {
        await chat.render({ find: findOf(rows, "tall-answer", "needle") });
        await chat.scrollEvent();
        expect(Math.abs(matchY() - VIEWPORT / 3)).toBeLessThanOrEqual(1);
        // What holds the match opens above it: the match moves down out of the view, and comes back.
        drawn.within = 1400;
        await settle(4);
        await chat.scrollEvent();
        expect(Math.abs(matchY() - VIEWPORT / 3)).toBeLessThanOrEqual(1);
        // The reader scrolls: the match is theirs to leave, whatever moves after.
        await chat.wheel(-50);
        const left = chat.scroller.scrollTop;
        drawn.within = 2100;
        await settle(4);
        expect(chat.scroller.scrollTop).toBe(left);
      } finally {
        await act(async () => chat.root.unmount());
        open = undefined;
        drawn.restore();
      }
    });

    // The shipped list's Find brings its match back for as long as it holds it. On the anchored list
    // the newer jump has the view.
    test.skipIf(list === "shipped")(
      "a jump to another row while Find holds its match takes the view: the match is not brought back",
      async () => {
        const rows = turnView([...turns.slice(0, 12), ...tallTurn, ...turns.slice(12)], new Set());
        const chat = await mount(list, { rows });
        const drawn = drawMatches(chat, 700);
        try {
          await chat.render({ find: findOf(rows, "tall-answer", "needle") });
          await chat.scrollEvent();
          expect(Math.abs(chat.screenY("tall-answer")! + drawn.within - VIEWPORT / 3)).toBeLessThanOrEqual(1);
          // A link's reveal of a row above goes there, inside Find's hold on its match.
          await chat.render({ reveal: { rowId: "t3-user", key: 1, toolId: "t3" } });
          await chat.scrollEvent();
          const y = chat.screenY("t3-user")!;
          expect(y).toBeGreaterThanOrEqual(VIEWPORT / 3);
          expect(y).toBeLessThanOrEqual(VIEWPORT / 3 + 17);
          const left = chat.scroller.scrollTop;
          // Find's hold still has frames to run: they leave the view where the reveal put it.
          await settle(6);
          expect(chat.scroller.scrollTop).toBe(left);
        } finally {
          await act(async () => chat.root.unmount());
          open = undefined;
          drawn.restore();
        }
      },
    );
  });

  describe(`a row reveal on the ${list} list`, () => {
    test("puts the row a third down the view, once per key, and leaves a row in view alone", async () => {
      const rows = turnView(turns, new Set());
      const chat = await mount(list, { rows });
      const end = scrollerEnd(chat.scroller);
      // A row whole in view, above a third of the view (a move there would show): nothing moves.
      const inView = turns.find((shown) => {
        const y = chat.screenY(shown.id);
        return y !== undefined && y > 40 && y < VIEWPORT / 3 - 80;
      })!;
      expect(inView).toBeDefined();
      await chat.render({ reveal: { rowId: inView.id, key: 1, toolId: "" } });
      await settle();
      expect(chat.scroller.scrollTop).toBe(end);
      await chat.render({ reveal: { rowId: "t3-user", key: 2, toolId: "" } });
      await settle();
      await chat.scrollEvent();
      const y = chat.screenY("t3-user")!;
      expect(y).toBeGreaterThanOrEqual(VIEWPORT / 3);
      expect(y).toBeLessThanOrEqual(VIEWPORT / 3 + 17);
      // The reader asked for this row: a turn that arrives pulls nothing back to the latest row.
      const atRow = chat.scroller.scrollTop;
      await chat.render({ rows: turnView([...turns, ...turn(TURNS)], new Set()) });
      await settle();
      expect(chat.scroller.scrollTop).toBe(atRow);
      // The same key asks nothing again once the reader moved on.
      await chat.wheel(200);
      const moved = chat.scroller.scrollTop;
      await chat.render({ reveal: { rowId: "t3-user", key: 2, toolId: "" } });
      await settle();
      expect(chat.scroller.scrollTop).toBe(moved);
    });

    test("a landing reveal (the unread line's return) moves only a view at the latest row", async () => {
      const rows = turnView(turns, new Set());
      const chat = await mount(list, { rows });
      await chat.wheel(-900);
      const parked = chat.scroller.scrollTop;
      await chat.render({ reveal: { rowId: "t3-user", key: 1, toolId: "", land: true } });
      await settle();
      expect(chat.scroller.scrollTop).toBe(parked);
      await act(async () => chat.root.unmount());
      const latest = await mount(list, { rows });
      await latest.render({ reveal: { rowId: "t3-user", key: 2, toolId: "", land: true } });
      await settle();
      expect(latest.scroller.scrollTop).toBeLessThan(scrollerEnd(latest.scroller) - VIEWPORT);
    });
  });
}

const { transcriptRangeText } = await import("../conversation/transcriptCopy");
const { turnFooterFrom } = await import("../conversation/turns");

const keyDown = (node: Element, key: string, modifiers: KeyboardEventInit = {}) =>
  act(async () => {
    node.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...modifiers }));
  });
const focused = () => (doc.activeElement as HTMLElement | null)?.dataset.rowId;
const selected = (chat: Mounted) =>
  [...chat.scroller.querySelectorAll<HTMLElement>('.acpmux-row[data-transcript-selected="true"]')].map(
    (node) => node.dataset.rowId!,
  );
const tabStops = (chat: Mounted) =>
  [...chat.scroller.querySelectorAll<HTMLElement>('.acpmux-row[tabindex="0"]')].map((node) => node.dataset.rowId!);

/// Each frame's offset until, once it has moved, it holds still for a few frames (or 120 frames run out).
async function frames(scroller: HTMLElement): Promise<number[]> {
  const seen = [scroller.scrollTop];
  let still = 0;
  for (let i = 0; i < 120 && still < 6; i++) {
    await act(async () => nextFrame());
    const moved = seen.some((top) => top !== seen[0]) || scroller.scrollTop !== seen[0];
    still = moved && scroller.scrollTop === seen.at(-1) ? still + 1 : 0;
    seen.push(scroller.scrollTop);
  }
  return seen;
}

/// Frames, with the scroll events a browser sends, until the view is at the latest row.
async function rideToEnd(scroller: HTMLElement) {
  for (let i = 0; i < 120 && scroller.scrollTop !== scrollerEnd(scroller); i++)
    await act(async () => {
      await nextFrame();
      scroller.dispatchEvent(new dom.window.Event("scroll"));
    });
  await settle();
}

for (const list of LISTS) {
  describe(`the keys on a focused row on the ${list} list`, () => {
    test("one row holds the tab stop; the arrows move focus, Shift selects a range, Escape drops it, Cmd-C copies it", async () => {
      const rows = turnView(turns, new Set());
      const chat = await mount(list, { rows });
      expect(tabStops(chat).length).toBe(1);
      const last = rows.length - 1;
      await act(async () => chat.rowNode(rows[last]!.id)!.focus());
      expect(chat.rowNode(rows[last]!.id)!.dataset.transcriptActive).toBe("true");
      expect(tabStops(chat)).toEqual([rows[last]!.id]);
      await keyDown(doc.activeElement!, "ArrowUp");
      expect(focused()).toBe(rows[last - 1]!.id);
      await keyDown(doc.activeElement!, "ArrowDown");
      expect(focused()).toBe(rows[last]!.id);
      expect(selected(chat)).toEqual([]);
      await keyDown(doc.activeElement!, "ArrowUp", { shiftKey: true });
      await keyDown(doc.activeElement!, "ArrowUp", { shiftKey: true });
      expect(focused()).toBe(rows[last - 2]!.id);
      const range = rows.slice(last - 2).map((shown) => shown.id);
      expect(selected(chat)).toEqual(range);
      await keyDown(doc.activeElement!, "c", { metaKey: true });
      expect(copied).toEqual([transcriptRangeText(rows, range)]);
      expect(copied[0]!.length).toBeGreaterThan(0);
      await keyDown(doc.activeElement!, "Escape");
      expect(selected(chat)).toEqual([]);
      // With no range, the focused row alone is copied.
      const answer = `t${TURNS - 1}-answer`;
      await act(async () => chat.rowNode(answer)!.focus());
      await keyDown(doc.activeElement!, "c", { metaKey: true });
      expect(copied[1]).toBe(transcriptRangeText(rows, [answer]));
      expect(copied[1]).toContain(`Answer ${TURNS - 1}.`);
    });

    test("Home reaches a row that is not mounted: the view goes to it and it takes focus; End goes back to the latest row", async () => {
      const rows = turnView(turns, new Set());
      const chat = await mount(list, { rows });
      const end = scrollerEnd(chat.scroller);
      expect(chat.rowNode(rows[0]!.id)).toBeUndefined();
      await act(async () => chat.rowNode(rows.at(-1)!.id)!.focus());
      await keyDown(doc.activeElement!, "Home");
      await chat.scrollEvent();
      expect(chat.scroller.scrollTop).toBe(0);
      expect(focused()).toBe(rows[0]!.id);
      expect(tabStops(chat)).toEqual([rows[0]!.id]);
      // A turn that arrives pulls nothing back: the reader went up there.
      await chat.render({ rows: turnView([...turns, ...turn(TURNS)], new Set()) });
      await settle();
      expect(chat.scroller.scrollTop).toBe(0);
      await chat.render({ rows });
      await settle();
      await keyDown(doc.activeElement!, "End");
      await rideToEnd(chat.scroller);
      expect(chat.scroller.scrollTop).toBe(end);
      expect(focused()).toBe(rows.at(-1)!.id);
      // Back at the latest row the view follows again.
      await chat.render({ rows: turnView([...turns, ...turn(TURNS)], new Set()) });
      await settle();
      expect(chat.scroller.scrollTop).toBe(scrollerEnd(chat.scroller));
      expect(scrollerEnd(chat.scroller)).toBeGreaterThan(end);
    });

    test("a focused row that scrolls out of the mounted rows hands the tab stop to the first mounted row", async () => {
      const rows = turnView(turns, new Set());
      const chat = await mount(list, { rows });
      await act(async () => chat.rowNode(rows.at(-1)!.id)!.focus());
      await keyDown(doc.activeElement!, "Home");
      await chat.scrollEvent();
      expect(tabStops(chat)).toEqual([rows[0]!.id]);
      // Past the history a view at rest holds over it, and the viewport more that it keeps.
      await chat.wheel(4500);
      await settle(12);
      expect(chat.rowNode(rows[0]!.id)).toBeUndefined();
      // One mounted row holds it, so Tab still reaches the transcript.
      expect(tabStops(chat).length).toBe(1);
      expect(chat.rowNode(tabStops(chat)[0]!)).toBeDefined();
    });
  });

  describe(`the pointed turn on the ${list} list`, () => {
    test("the pointer over a turn's row marks that turn's footer, and leaving takes the mark away", async () => {
      const rows = turnView(turns, new Set());
      const chat = await mount(list, { rows });
      const at = rows.findIndex((shown) => shown.id === `t${TURNS - 2}-answer`);
      const footer = turnFooterFrom(rows, at)!;
      expect(footer).toBeDefined();
      const marked = () =>
        [...chat.scroller.querySelectorAll<HTMLElement>("[data-turn-revealed]")].map((node) => node.dataset.rowId);
      expect(marked()).toEqual([]);
      const answer = chat.rowNode(rows[at]!.id)!;
      await act(async () => {
        answer.dispatchEvent(new dom.window.MouseEvent("pointerover", { bubbles: true }));
      });
      expect(marked()).toEqual([footer]);
      // The prompt shows its own actions, never its turn's too.
      const prompt = chat.rowNode(`t${TURNS - 2}-user`)!;
      await act(async () => {
        prompt.dispatchEvent(new dom.window.MouseEvent("pointerover", { bubbles: true }));
      });
      expect(marked()).toEqual([]);
      await act(async () => {
        answer.dispatchEvent(new dom.window.MouseEvent("pointerover", { bubbles: true }));
      });
      expect(marked()).toEqual([footer]);
      await act(async () => {
        answer.dispatchEvent(new dom.window.MouseEvent("pointerout", { bubbles: true, relatedTarget: null }));
      });
      expect(marked()).toEqual([]);
    });
  });

  describe(`"New since you looked" on the ${list} list`, () => {
    const KEY = "chat-reader:7";
    /// The drawn rows with the unread line after turn 2: every later answer is news.
    const withLine = () => {
      const rows = turnView(turns, new Set());
      const at = rows.findIndex((shown) => shown.id === "t3-user");
      const line: AcpmuxRow = { ...row(SINCE_DIVIDER, SINCE_DIVIDER), since: { key: KEY, seq: 7, turns: 19 } };
      return [...rows.slice(0, at), line, ...rows.slice(at)];
    };
    const banner = () => doc.querySelector<HTMLElement>(".acpmux-since-jump");

    test("the WebKit backdrop rules reach the mounted banner and jump buttons", async () => {
      globalThis.cmuxExperiments = { "jump-up": "on", "jump-pair-look": "frosted" };
      await mount(list, { rows: withLine(), sinceKey: KEY, onJumpToSince: noop, jumpButton: true });
      // jsdom doesn't evaluate @supports. Use the actual WebKit selectors and declarations.
      const style = doc.createElement("style");
      for (const sheet of ["unread", "conversation"]) {
        const css = readFileSync(new URL(`../conversation/${sheet}.css`, import.meta.url), "utf8");
        postcss.parse(css).walkAtRules("supports", (block) => {
          if (block.params !== "(-webkit-backdrop-filter: none)") return;
          block.walkRules(/\.acpmux-(since-jump|jump-latest)/, (rule) => {
            style.textContent += rule.toString();
          });
        });
      }
      const stage = doc.getElementById("root")!;
      stage.classList.add("acpmux-stage");
      doc.head.append(style);
      const backdrop = (pill: HTMLElement) => dom.window.getComputedStyle(pill).getPropertyValue("--glass-backdrop");
      try {
        expect(backdrop(banner()!)).toBe("var(--ds-glass-lens-blur)");
        expect(backdrop(doc.querySelector<HTMLElement>(JUMP_LATEST)!)).toBe("none");
        expect(backdrop(doc.querySelector<HTMLElement>(".acpmux-jump-up")!)).toBe("var(--ds-glass-lens-blur)");
        await act(async () => banner()!.querySelector<HTMLButtonElement>(".acpmux-since-jump__body")!.click());
        expect(backdrop(banner()!)).toBe("none");
      } finally {
        style.remove();
        stage.classList.remove("acpmux-stage");
      }
    });

    test("the banner shows under the clear line while the line is out of view, counts the news, and jumps to the line", async () => {
      const rows = withLine();
      let jumps = 0;
      const chat = await mount(list, { rows, sinceKey: KEY, onJumpToSince: () => (jumps += 1) });
      expect(banner()).not.toBeNull();
      expect(banner()!.hasAttribute("data-shown")).toBe(true);
      expect(readUnread()).toMatchObject({ mark: KEY, quiet: false, count: 19 });
      // Under the header's bottom, the lower of it and the scroller's top.
      expect(doc.querySelector<HTMLElement>(".acpmux-over-top")!.style.top).toBe(
        `${topZoneOffset({ clearTop: HEADER })}px`,
      );
      await act(async () => banner()!.querySelector<HTMLButtonElement>(".acpmux-since-jump__body")!.click());
      expect(jumps).toBe(1);
      expect(banner()!.hasAttribute("data-shown")).toBe(false);
      // The pane answers the jump with a reveal of the line's row: it goes a third down the view.
      await chat.render({ reveal: { rowId: SINCE_DIVIDER, key: 1, toolId: "" } });
      await chat.scrollEvent();
      const y = chat.screenY(SINCE_DIVIDER)!;
      expect(y).toBeGreaterThanOrEqual(VIEWPORT / 3);
      expect(y).toBeLessThanOrEqual(VIEWPORT / 3 + 17);
    });

    test("the reader's own return to the latest row ends the banner; opening at the latest row does not", async () => {
      const chat = await mount(list, { rows: withLine(), sinceKey: KEY, onJumpToSince: noop });
      expect(readUnread()?.seen).toBe(false);
      await chat.wheel(-900);
      expect(banner()!.hasAttribute("data-shown")).toBe(true);
      await chat.wheel(900);
      expect(chat.scroller.scrollTop).toBe(scrollerEnd(chat.scroller));
      expect(readUnread()?.seen).toBe(true);
      expect(banner()!.hasAttribute("data-shown")).toBe(false);
    });

    test("with no line among the rows, or no jump to offer, there is no banner", async () => {
      const chat = await mount(list, { rows: turnView(turns, new Set()), sinceKey: KEY, onJumpToSince: noop });
      expect(banner()).toBeNull();
      await chat.render({ rows: withLine(), onJumpToSince: undefined });
      expect(banner()).toBeNull();
    });
  });

  describe(`Jump up on the ${list} list`, () => {
    const one = (id: string, kind: string, text?: string): AcpmuxRow => ({ id, kind, text, version: 1, at: 1 });
    // One prompt, then a long reply: the prompt (where the reader left off) is many viewports up.
    const long: AcpmuxRow[] = [
      one("prompt", "user", "Look into the failing build."),
      ...Array.from({ length: 80 }, (_, index) =>
        one(`answer-${index}`, "assistant", `Step ${index}.\n\nWith a second paragraph so the row has height.`),
      ),
    ];
    const MARK = { mark: { place: { rowId: "prompt", offset: 0 }, at: 1, why: "idle" as const } };
    /// The chat as it opens, with what it kept of the reader's idle stretch.
    async function opened(kept: Parameters<typeof keepIdle>[2]) {
      // The pair look: `single`, the default, draws no Jump up even with it on.
      globalThis.cmuxExperiments = { "jump-up": "on", "jump-pair-look": "frosted" };
      keepIdle(dom.window.localStorage, SESSION, kept);
      const chat = await mount(list, { rows: turnView(long, new Set()), jumpButton: true });
      return {
        ...chat,
        up: doc.querySelector<HTMLButtonElement>(".acpmux-jump-up")!,
        latest: doc.querySelector<HTMLButtonElement>(JUMP_LATEST)!,
      };
    }
    const shown = (button: HTMLElement) => button.hasAttribute("data-shown");

    test("with nothing kept and nothing new since the chat opened, Jump up stays away", async () => {
      const { up } = await opened({});
      expect(up).not.toBeNull();
      expect(shown(up)).toBe(false);
    });

    test("glides to the place and back, never cutting a viewport or more in one frame", async () => {
      const { scroller, up, latest } = await opened(MARK);
      const end = scrollerEnd(scroller);
      expect(end).toBeGreaterThan(VIEWPORT * 4);
      expect(scroller.scrollTop).toBe(end);
      expect(shown(up)).toBe(true);
      expect(shown(latest)).toBe(false);

      await act(async () => up.click());
      // The press skips the far middle at once, to one viewport from the place: not there yet.
      const skipped = scroller.scrollTop;
      expect(skipped).toBeLessThan(end);
      const upFrames = await frames(scroller);
      const landed = upFrames.at(-1)!;
      expect(landed).toBeLessThan(skipped);
      expect(skipped - landed).toBeLessThanOrEqual(VIEWPORT + 1);
      // Eased over several frames, never back down, each one less than a viewport.
      expect(new Set(upFrames).size).toBeGreaterThan(4);
      for (let i = 1; i < upFrames.length; i++) {
        expect(upFrames[i]!).toBeLessThanOrEqual(upFrames[i - 1]!);
        expect(upFrames[i - 1]! - upFrames[i]!).toBeLessThan(VIEWPORT);
      }
      // The glide's own steps are not the reader's stop: the way back is still held. Up there Jump to
      // latest shows, so Jump up steps aside.
      expect(up.hasAttribute("data-back")).toBe(true);
      expect(shown(latest)).toBe(true);
      expect(shown(up)).toBe(false);

      // Esc goes back to the latest message, also on a glide.
      await act(async () => {
        dom.window.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Escape" }));
      });
      const backFrames = [scroller.scrollTop, ...(await frames(scroller))];
      expect(backFrames.at(-1)).toBe(scrollerEnd(scroller));
      expect(new Set(backFrames).size).toBeGreaterThan(4);
      // The way back is the press's return, not the reader's act: the mark stays, and Jump up with it.
      expect(up.hasAttribute("data-back")).toBe(false);
      expect(shown(up)).toBe(true);
    });

    test("pressing Jump to latest is the reader's act: Jump up does not come up at the bottom after it", async () => {
      const chat = await opened(MARK);
      const { scroller, up, latest } = chat;
      // Scrolled up to the top: only Jump to latest shows.
      await act(async () => {
        // scroll-writer-ok: a view moved by no input, as a browser moves it.
        scroller.scrollTop = 0;
        scroller.dispatchEvent(new dom.window.Event("scroll"));
      });
      await settle();
      expect(shown(latest)).toBe(true);
      expect(shown(up)).toBe(false);
      await act(async () => latest.click());
      await rideToEnd(scroller);
      expect(shown(up)).toBe(false);
      await act(async () => chat.root.unmount());
      open = undefined;
      // The press let go of the mark: what the chat keeps for its next load has none.
      expect(loadIdle(dom.window.localStorage, SESSION).mark).toBeUndefined();
    });

    for (const input of ["press", "wheel"] as const)
      test(`a ${input} while scrolled up, then a view that moves: ${input === "press" ? "no hand scroll, the mark stays" : "a hand scroll, the mark goes"}`, async () => {
        const chat = await opened(MARK);
        const { scroller } = chat;
        // Up in the reply, put there by no input of the reader's.
        await act(async () => {
          // scroll-writer-ok: a view moved by no input, as a browser moves it.
          scroller.scrollTop = VIEWPORT * 2;
          scroller.dispatchEvent(new dom.window.Event("scroll"));
        });
        await settle();
        const text = doc.querySelector<HTMLElement>(".acpmux-row")!;
        await act(async () => {
          if (input === "press") {
            // A click to select: pressed and released in place.
            text.dispatchEvent(new dom.window.MouseEvent("pointerdown", { bubbles: true, clientX: 200, clientY: 300 }));
            doc.dispatchEvent(new dom.window.MouseEvent("pointerup", { bubbles: true, clientX: 200, clientY: 300 }));
          } else text.dispatchEvent(new dom.window.WheelEvent("wheel", { bubbles: true, deltaY: -40 }));
          // The view moves inside that input's hold: a row settling for the press, the wheel's own step.
          // scroll-writer-ok: the browser's own move of the view.
          scroller.scrollTop = VIEWPORT * 2 - 40;
          scroller.dispatchEvent(new dom.window.Event("scroll"));
        });
        await settle();
        await act(async () => chat.root.unmount());
        open = undefined;
        // What the chat keeps for its next load.
        const mark = loadIdle(dom.window.localStorage, SESSION).mark;
        if (input === "press") expect(mark?.place.rowId).toBe("prompt");
        else expect(mark).toBeUndefined();
      });

    test("a hand scroll that draws no new row lets go of the mark: Jump up goes with it", async () => {
      const chat = await opened(MARK);
      const { scroller, up } = chat;
      // A little above the latest row, put there by no input: Jump to latest stays away, Jump up shows.
      await act(async () => {
        // scroll-writer-ok: a view moved by no input, as a browser moves it.
        scroller.scrollTop = scrollerEnd(scroller) - 40;
        scroller.dispatchEvent(new dom.window.Event("scroll"));
      });
      await settle();
      expect(shown(up)).toBe(true);
      await chat.wheel(-2);
      expect(shown(up)).toBe(false);
    });

    test("Jump up, then Jump to latest: at the bottom Jump up does not come back pointing down", async () => {
      const { scroller, up, latest } = await opened(MARK);
      await act(async () => up.click());
      await frames(scroller);
      expect(up.hasAttribute("data-back")).toBe(true);
      expect(shown(latest)).toBe(true);
      await act(async () => latest.click());
      await rideToEnd(scroller);
      expect(scroller.scrollTop).toBe(scrollerEnd(scroller));
      expect(shown(latest)).toBe(false);
      expect(up.hasAttribute("data-back")).toBe(false);
      expect(shown(up)).toBe(false);
    });

    test("the place a press goes to lands a third down the view", async () => {
      const chat = await opened({ mark: { place: { rowId: "answer-20", offset: 0 }, at: 1, why: "idle" } });
      await act(async () => chat.up.click());
      await frames(chat.scroller);
      await chat.scrollEvent();
      const y = chat.screenY("answer-20")!;
      expect(y).toBeGreaterThanOrEqual(VIEWPORT / 3);
      expect(y).toBeLessThanOrEqual(VIEWPORT / 3 + 17);
    });
  });
}
