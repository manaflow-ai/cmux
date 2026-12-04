// l10n-allow-file: test fixture prompts, answers and stack labels, not shipped UI.
// The bottom stack moves no row on its own, in both lists (https://github.com/manaflow-ai/cmux/issues/66758:
// "the transcript keeps shifting up and down" while an agent works). The stack floats over the view's
// foot, and its reach is room under the last row, so a view that follows would move every row with each
// change of the stack. Three parts of it move none:
// - the running tray: a line that leaves on its own while a turn runs keeps its room, and the next
//   line comes back into it; what the reader opens lies over the rows' foot until the rows move anyway,
//   Jump to latest, or the wheel past the end;
// - a notice (the host's line, Retrying…): it lies over the rows' foot, within the rest gap;
// - the saved copy's stack: room it took that the live stack lacks until acpmux's state comes;
// - a queued prompt's card that leaves as the prompt is sent: its room stays for the prompt's row.
//
// The shipped list keeps one room number for this (conversation/roomUnder.ts `stackHolds`); the anchored
// list takes the same holds out of the room its engine places (list/listStackRoom.ts). Each case here
// mounts the transcript once as each list and reads where the rows are drawn and how far the last
// row's foot is from the stack's top.
//
// jsdom has no layout, so this page gives the lists the least of one: a view 600 px high, rows 50 px
// high drawn where their frames place them, a scroll height read from the spacer, an offset the page
// clamps to it, and a stack whose parts are as tall as the case says.
import { afterAll, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { teardownDom } from "../../../../test/support/domTeardown";
import { mountedSettled } from "../../../../test/support/mountedSettled";
import type { AcpmuxRow } from "../model";

const VIEW = 600;
const ROW = 50;
const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
type Observed = (entries: { target: Element; contentRect: { height: number } }[]) => void;
/// Each observed element's ResizeObserver callbacks, which a case fires as the stack's resize would.
const observers = new Map<Element, Set<Observed>>();
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  location: dom.window.location,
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
    private readonly seen = new Set<Element>();
    constructor(private readonly callback: Observed) {}
    observe(target: Element) {
      this.seen.add(target);
      if (!observers.has(target)) observers.set(target, new Set());
      observers.get(target)!.add(this.callback);
    }
    unobserve(target: Element) {
      this.seen.delete(target);
      observers.get(target)?.delete(this.callback);
    }
    disconnect() {
      for (const target of this.seen) observers.get(target)?.delete(this.callback);
      this.seen.clear();
    }
  },
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (
    /^(HTML|SVG|CSS|Shadow|Document|Mutation|KeyboardEvent|MouseEvent|WheelEvent|CustomEvent)/.test(key) &&
    !(key in scope)
  )
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);
// No motion plays here: the rows are read where the lists place them.
dom.window.document.documentElement.dataset.agentMotion = "off";
const doc = dom.window.document;
const proto = dom.window.HTMLElement.prototype;
const isScroller = (node: HTMLElement) => node.classList.contains("acpmux-scroll");
const offsets = new WeakMap<HTMLElement, number>();
const px = (value: string | undefined) => Number.parseFloat(value ?? "") || 0;
const contentOf = (node: HTMLElement) =>
  Math.round(px(node.querySelector<HTMLElement>(".acpmux-spacer")?.style.height));
Object.defineProperty(proto, "clientHeight", {
  configurable: true,
  get(this: HTMLElement) {
    return isScroller(this) ? VIEW : 10_000;
  },
});
Object.defineProperty(proto, "clientWidth", { configurable: true, get: () => 760 });
Object.defineProperty(proto, "scrollHeight", {
  configurable: true,
  get(this: HTMLElement) {
    return isScroller(this) ? Math.max(VIEW, contentOf(this)) : 0;
  },
});
// A browser never shows an offset past the content's end: it is clamped when read and when written.
const clamped = (node: HTMLElement, value: number) => Math.max(0, Math.min(value, node.scrollHeight - VIEW));
Object.defineProperty(proto, "scrollTop", {
  configurable: true,
  get(this: HTMLElement) {
    return isScroller(this) ? clamped(this, offsets.get(this) ?? 0) : 0;
  },
  set(this: HTMLElement, value: number) {
    offsets.set(this, clamped(this, Math.round(value)));
  },
});
/// The height each row is drawn at, where a case set one.
const drawn = new Map<string, number>();
/// The height of a part of a stack: the element says it (`data-height`), and a stack is its parts.
const partHeight = (node: HTMLElement): number =>
  node.dataset.height !== undefined
    ? Number(node.dataset.height)
    : [...node.children].reduce((sum, child) => sum + partHeight(child as HTMLElement), 0);
/// A row is drawn where its frame places it: its `top` and margin in the thread, under the view's
/// offset. A stack lies on the view's foot.
proto.getBoundingClientRect = function (this: HTMLElement) {
  const box = (top: number, height: number) =>
    ({ top, bottom: top + height, height, left: 0, right: 760, width: 760, x: 0, y: top, toJSON() {} }) as DOMRect;
  const stack = this.closest<HTMLElement>(".acpmux-dock");
  if (stack) {
    const height = partHeight(this);
    return box(stack === this ? VIEW - height : 0, height);
  }
  const row = this.closest<HTMLElement>(".acpmux-row");
  const view = this.closest<HTMLElement>(".acpmux-scroll");
  const thread = row?.closest<HTMLElement>(".acpmux-thread");
  const top = row && view ? px(row.style.top) + px(row.style.marginTop) + px(thread?.style.top) - view.scrollTop : 0;
  return box(top, row === this ? (drawn.get(row.dataset.rowId ?? "") ?? ROW) : isScroller(this) ? VIEW : 0);
};
proto.getClientRects = function (this: HTMLElement) {
  return [this.getBoundingClientRect()] as unknown as DOMRectList;
};

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../App");
const { HELD_ROOM_QUIET_MS } = await import("../conversation/roomUnder");
const { restRoom } = await import("../model");
const { SNAPSHOT_HOST_TAG, SNAPSHOT_SHOWN_GLOBAL } = await import("../chatSnapshot/shared");
const { JUMP_LATEST } = await import("../transcriptSelectors");
const { releaseReaderScroll } = await import("../summary/heldWhileScrolling");

afterAll(async () => {
  dom.window.location.hash = "";
  await teardownDom(saved, { window: dom.window, scope });
});

let at = 0;
const row = (id: string, kind: string, extra: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  version: 1,
  at: (at += 1_000),
  ...extra,
});
/// A chat several views long: the view follows its end.
const history = Array.from({ length: 40 }, (_, index) =>
  row(`h${index}`, index % 2 ? "assistant" : "user", { text: `Message ${index}` }),
);
/// The running turn's live line, the last row while it thinks.
const liveLine = () => row("live", "thinking", { text: "Thinking", below: true });
/// The view is still past the wait after which held blank room goes.
// fixed-wait: the quiet window itself (HELD_ROOM_QUIET_MS) is the input under test.
const quiet = () => act(async () => new Promise((resolve) => setTimeout(resolve, HELD_ROOM_QUIET_MS + 150)));
const REST = restRoom();
/// How far `gap` is from `want`. A list writes its offset in whole px, so a gap named from the rest gap
/// is under a px off it (the rows' heights do not sum to a whole px).
const offBy = (gap: number, want: number) => Math.abs(gap - want);

type Parts = { tray?: number; notice?: number; queue?: number; card?: number };
type Props = {
  rows: AcpmuxRow[];
  working?: boolean;
  dockPending?: boolean;
  jumpButton?: boolean;
  queueWithdrawn?: readonly string[];
};

/// A bottom stack as the pane draws it (bottomStack.css): the running tray with its header's
/// disclosure, a notice, the queue, and the composer's card.
function makeStack(parts: Parts) {
  const dock = doc.createElement("div");
  dock.className = "acpmux-dock";
  const part = (className: string, height: number, tag = "div") => {
    const node = doc.createElement(tag);
    node.className = className;
    node.dataset.height = String(height);
    return node;
  };
  const tray = part("acpmux-running-tray", parts.tray ?? 0);
  const header = doc.createElement("button");
  header.setAttribute("aria-expanded", "false");
  header.dataset.height = "0";
  tray.append(header);
  const notice = part("acpmux-host-line", parts.notice ?? 0);
  // The queue is as tall as what it holds: a filler of the case's height, and each queued prompt's card.
  const queue = doc.createElement("div");
  queue.className = "acpmux-composer-queue";
  const filler = part("", parts.queue ?? 0);
  queue.append(filler);
  const composer = doc.createElement("form");
  composer.className = "acpmux-composer";
  const card = part("acpmux-composer-box", parts.card ?? 88);
  composer.append(queue, card);
  dock.append(tray, composer);
  if (parts.notice) dock.insertBefore(notice, composer);
  doc.body.append(dock);
  /// The stack resized: its observers hear it, as in the frame a browser lays it out.
  const resized = () =>
    act(async () => {
      for (const callback of observers.get(dock) ?? [])
        callback([{ target: dock, contentRect: { height: partHeight(dock) } }]);
    });
  return {
    dock,
    header,
    height: () => partHeight(dock),
    /// Sets the parts' heights, as the stack changes on its own.
    set: async (next: Parts) => {
      if (next.tray !== undefined) tray.dataset.height = String(next.tray);
      if (next.queue !== undefined) filler.dataset.height = String(next.queue);
      if (next.card !== undefined) card.dataset.height = String(next.card);
      if (next.notice !== undefined) {
        notice.dataset.height = String(next.notice);
        if (next.notice > 0) dock.insertBefore(notice, composer);
        else notice.remove();
      }
      await resized();
    },
    /// Prompt `id` waits in the queue: its card is drawn, `height` px high.
    queue: async (id: string, height: number) => {
      const card = part("acpmux-queued", height);
      card.dataset.promptId = id;
      queue.append(card);
      await resized();
    },
    /// Prompt `id`'s card leaves the queue.
    unqueue: async (id: string) => {
      queue.querySelector(`[data-prompt-id="${id}"]`)?.remove();
      await resized();
    },
  };
}

for (const list of ["shipped", "anchored"] as const) {
  async function mount(name: string, parts: Parts, first: Props) {
    // Named both ways, so the case draws the list it says whichever one is the default.
    dom.window.location.hash = list === "anchored" ? "#anchoredList=1" : "#anchoredList=0";
    const stack = makeStack(parts);
    const host = doc.createElement("div");
    doc.body.append(host);
    const root = createRoot(host);
    let props = first;
    const render = async (next: Partial<Props> = {}) => {
      props = { ...props, ...next };
      await act(async () =>
        root.render(
          <VirtualTranscript
            streams
            sessionId={`${list}-${name}`}
            expanded={new Set()}
            onToggleActivity={() => {}}
            dock={stack.dock}
            {...props}
          />,
        ),
      );
    };
    await render();
    await mountedSettled(dom.window);
    const scroller = () => host.querySelector<HTMLElement>(".acpmux-scroll")!;
    const rowNodes = () => [...host.querySelectorAll<HTMLElement>(".acpmux-row")];
    return {
      stack,
      render,
      scroller,
      /// Where each mounted row is drawn in the view.
      tops: () => new Map(rowNodes().map((node) => [node.dataset.rowId!, node.getBoundingClientRect().top])),
      /// How far the last row's foot is from the stack's top: under 0 the stack lies over the foot.
      gap: () => VIEW - stack.height() - Math.max(...rowNodes().map((node) => node.getBoundingClientRect().bottom)),
      /// How far the content goes on under the view.
      under: () => scroller().scrollHeight - VIEW - scroller().scrollTop,
      /// The reader wheels the view by `delta` px.
      wheelBy: async (delta: number) => {
        const view = scroller();
        await act(async () => {
          view.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: delta, bubbles: true }));
          // The page moves its offset under the reader's wheel: no write to the scroller.
          offsets.set(view, clamped(view, view.scrollTop + delta));
          view.dispatchEvent(new dom.window.Event("scroll"));
        });
        releaseReaderScroll();
        await mountedSettled(dom.window);
      },
      /// Row `id` draws `height` px high from now, and its observers hear it: a reply that streams on.
      grow: async (id: string, height: number) => {
        const node = host.querySelector<HTMLElement>(`[data-row-id="${id}"]`)!;
        drawn.set(id, height);
        await act(async () => {
          for (const callback of observers.get(node) ?? []) callback([{ target: node, contentRect: { height } }]);
        });
      },
      jump: () => host.querySelector<HTMLButtonElement>(JUMP_LATEST)!,
      unmount: async () => {
        await act(async () => root.unmount());
        releaseReaderScroll();
        host.remove();
        stack.dock.remove();
        drawn.clear();
      },
    };
  }
  /// Rows in view at both reads that moved between them, with how far.
  const moved = (before: Map<string, number>, after: Map<string, number>) => {
    const out: string[] = [];
    for (const [id, top] of after) {
      const was = before.get(id);
      if (was !== undefined && Math.abs(top - was) > 0.5) out.push(`${id} ${Math.round(top - was)}px`);
    }
    return out;
  };

  describe(`the ${list} list`, () => {
    test("at rest the last row's foot is the rest gap over the stack", async () => {
      const chat = await mount("rest", { tray: 32 }, { rows: history });
      try {
        expect(offBy(chat.gap(), REST)).toBeLessThan(1);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    test("a running chat opens with the rest gap over the stack, and nothing moves once the view is still", async () => {
      const chat = await mount("rest-running", { tray: 32 }, { rows: history, working: true });
      try {
        const before = chat.tops();
        expect(offBy(chat.gap(), REST)).toBeLessThan(1);
        await quiet();
        expect(moved(before, chat.tops())).toEqual([]);
        expect(offBy(chat.gap(), REST)).toBeLessThan(1);
      } finally {
        await chat.unmount();
      }
    });

    test("a tray line that leaves on its own while the turn runs moves no row, and the next line comes back into its room", async () => {
      const chat = await mount("tray-line", { tray: 64 }, { rows: history, working: true });
      try {
        const rest = chat.gap();
        const before = chat.tops();
        // A background command ends: its line leaves the tray.
        await chat.stack.set({ tray: 32 });
        expect(moved(before, chat.tops())).toEqual([]);
        expect(chat.gap()).toBeCloseTo(rest + 32, 0);
        // The next one runs: its line takes the room the last one left.
        await chat.stack.set({ tray: 64 });
        expect(moved(before, chat.tops())).toEqual([]);
        expect(chat.gap()).toBeCloseTo(rest, 0);
        // It ends too, and nothing follows: once the view is still the rows rest over the stack again.
        await chat.stack.set({ tray: 32 });
        expect(moved(before, chat.tops())).toEqual([]);
        await quiet();
        expect(chat.gap()).toBeCloseTo(rest, 0);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    test("rows that grow fill the room a tray line left", async () => {
      const chat = await mount("tray-fill", { tray: 64 }, { rows: history, working: true });
      try {
        const rest = chat.gap();
        const before = chat.tops();
        await chat.stack.set({ tray: 14 });
        expect(chat.gap()).toBeCloseTo(rest + 50, 0);
        // The reply's last row grows by as much: it fills the room, and no row moves.
        await chat.grow("h39", ROW + 50);
        expect(moved(before, chat.tops())).toEqual([]);
        expect(chat.gap()).toBeCloseTo(rest, 0);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    test("with no turn running, a tray that shrinks brings the rows down at once", async () => {
      const chat = await mount("tray-idle", { tray: 64 }, { rows: history });
      try {
        const rest = chat.gap();
        await chat.stack.set({ tray: 32 });
        expect(chat.gap()).toBeCloseTo(rest, 0);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    test("a tray that grows on its own takes its room at once", async () => {
      const chat = await mount("tray-grows", { tray: 32 }, { rows: history, working: true });
      try {
        const rest = chat.gap();
        await chat.stack.set({ tray: 64 });
        expect(chat.gap()).toBeCloseTo(rest, 0);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    test("what the reader opens in the tray lies over the rows' foot; rows that grow take it into the room", async () => {
      const chat = await mount("tray-open", { tray: 32 }, { rows: history, working: true });
      try {
        const rest = chat.gap();
        const before = chat.tops();
        await act(async () => chat.stack.header.click());
        await chat.stack.set({ tray: 152 });
        expect(moved(before, chat.tops())).toEqual([]);
        expect(chat.gap()).toBeCloseTo(rest - 120, 0);
        expect(chat.under()).toBe(0);
        // The reply goes on: the rows move anyway, and rest over the opened tray.
        await chat.grow("h39", ROW + 10);
        expect(chat.gap()).toBeCloseTo(rest, 0);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    test("under the running turn's live line the opened tray covers half the rest gap at most", async () => {
      const chat = await mount("tray-live", { tray: 32 }, { rows: [...history, liveLine()], working: true });
      try {
        const rest = chat.gap();
        await act(async () => chat.stack.header.click());
        await chat.stack.set({ tray: 152 });
        expect(chat.gap()).toBeCloseTo(rest - REST / 2, 0);
      } finally {
        await chat.unmount();
      }
    });

    test("the wheel past the end takes the opened tray into the room: the rows under it are a scroll away", async () => {
      const chat = await mount("tray-wheel", { tray: 32 }, { rows: history, working: true });
      try {
        const rest = chat.gap();
        const before = chat.tops();
        await act(async () => chat.stack.header.click());
        await chat.stack.set({ tray: 152 });
        expect(chat.under()).toBe(0);
        await chat.wheelBy(40);
        // The wheel went into the room the tray took: the rows rose by its step, with 80 px to go.
        expect(moved(before, chat.tops()).every((each) => each.endsWith(" -40px"))).toBe(true);
        expect(chat.under()).toBe(80);
        await chat.wheelBy(200);
        expect(chat.under()).toBe(0);
        expect(chat.gap()).toBeCloseTo(rest, 0);
      } finally {
        await chat.unmount();
      }
    });

    test("a notice that comes lies over the rest gap and moves no row; gone again, nothing moved", async () => {
      const chat = await mount("notice", { tray: 32 }, { rows: history });
      try {
        const rest = chat.gap();
        const before = chat.tops();
        await chat.stack.set({ notice: 24 });
        expect(moved(before, chat.tops())).toEqual([]);
        expect(chat.gap()).toBeCloseTo(rest - 24, 0);
        await chat.stack.set({ notice: 0 });
        expect(moved(before, chat.tops())).toEqual([]);
        expect(chat.gap()).toBeCloseTo(rest, 0);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    test("a chat that opens with a notice in its stack draws the notice over the rest gap", async () => {
      const chat = await mount("notice-open", { notice: 24 }, { rows: history });
      try {
        expect(offBy(chat.gap(), REST - 24)).toBeLessThan(1);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    test("Jump to latest gives a notice its room; when it goes its room stays until the view is still", async () => {
      const chat = await mount("notice-jump", {}, { rows: history, jumpButton: true });
      try {
        const rest = chat.gap();
        await chat.wheelBy(-900);
        await chat.stack.set({ notice: 80 });
        await act(async () => chat.jump().click());
        await mountedSettled(dom.window);
        expect(chat.under()).toBe(0);
        expect(chat.gap()).toBeCloseTo(rest, 0);
        const before = chat.tops();
        await chat.stack.set({ notice: 0 });
        expect(moved(before, chat.tops())).toEqual([]);
        expect(chat.gap()).toBeCloseTo(rest + 80, 0);
        await quiet();
        expect(chat.gap()).toBeCloseTo(rest, 0);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    test("scrolled up a little, a tray that shrinks moves no row", async () => {
      const chat = await mount("tray-up", { tray: 64 }, { rows: history });
      try {
        await chat.wheelBy(-30);
        const before = chat.tops();
        // Less room under the rows would end the content over the view's foot, and bring the rows down.
        await chat.stack.set({ tray: 14 });
        expect(moved(before, chat.tops())).toEqual([]);
      } finally {
        await chat.unmount();
      }
    });

    test("a queued prompt's card that leaves as the prompt is sent moves no row; its row then comes into the room", async () => {
      const chat = await mount("queue-sent", {}, { rows: history });
      try {
        await chat.stack.queue("q1", 34);
        const rest = chat.gap();
        const before = chat.tops();
        await chat.stack.unqueue("q1");
        expect(moved(before, chat.tops())).toEqual([]);
        expect(chat.gap()).toBeCloseTo(rest + 34, 0);
        // The prompt's row lands: it takes the room first, so the rows go up by the rest only, never down.
        await chat.render({ rows: [...history, row("q1", "user", { text: "Then check the release notes." })] });
        const rose = [...chat.tops()].flatMap(([id, top]) => (before.has(id) ? [top - before.get(id)!] : []));
        expect(rose.filter((by) => by > 0.5)).toEqual([]);
        expect(Math.min(...rose)).toBeGreaterThan(-ROW);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    test("a card that left with no row to come gives its room back once the view is still", async () => {
      const chat = await mount("queue-none", {}, { rows: history });
      try {
        await chat.stack.queue("q1", 34);
        const rest = chat.gap();
        await chat.stack.unqueue("q1");
        expect(chat.gap()).toBeCloseTo(rest + 34, 0);
        // fixed-wait: past both lists' waits for the prompt's row (HELD_ROOM_QUIET_MS here, FLOOR_HOLD_MS 1000 ms on the shipped list).
        await act(async () => new Promise((resolve) => setTimeout(resolve, 1250)));
        expect(chat.gap()).toBeCloseTo(rest, 0);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    test("a withdrawn prompt's card leaves and the rows come down at once", async () => {
      const chat = await mount("queue-withdrawn", {}, { rows: history });
      try {
        await chat.stack.queue("q1", 34);
        const rest = chat.gap();
        await chat.render({ queueWithdrawn: ["q1"] });
        await chat.stack.unqueue("q1");
        expect(chat.gap()).toBeCloseTo(rest, 0);
        expect(chat.under()).toBe(0);
      } finally {
        await chat.unmount();
      }
    });

    test("the room the saved copy's stack took stays until the stack has acpmux's state", async () => {
      // The copy drew a queued prompt over the composer; the live stack's first frame has no queue.
      const copy = doc.createElement(SNAPSHOT_HOST_TAG);
      const drawn = copy.attachShadow({ mode: "open" });
      drawn.innerHTML = `<div class="acpmux-scroll"></div><div class="acpmux-dock"><div data-height="34"></div><div data-height="88"></div></div>`;
      doc.body.append(copy);
      (dom.window as unknown as Record<string, unknown>)[SNAPSHOT_SHOWN_GLOBAL] = { at: 1 };
      const chat = await mount("copy", { card: 88 }, { rows: history, dockPending: true });
      try {
        // The rows rest where the copy drew them: the rest gap over a stack 34 px taller.
        expect(offBy(chat.gap(), REST + 34)).toBeLessThan(1);
        expect(chat.under()).toBe(0);
        const before = chat.tops();
        // acpmux's list comes with the queue, and the copy gives way to the live page.
        await chat.stack.set({ queue: 34 });
        await chat.render({ dockPending: false });
        expect(moved(before, chat.tops())).toEqual([]);
        delete (dom.window as unknown as Record<string, unknown>)[SNAPSHOT_SHOWN_GLOBAL];
        copy.remove();
        await mountedSettled(dom.window);
        expect(moved(before, chat.tops())).toEqual([]);
        expect(offBy(chat.gap(), REST)).toBeLessThan(1);
        // The queued prompt is sent later: no room of the copy's is left to hold the rows up.
        await chat.stack.set({ queue: 0 });
        expect(offBy(chat.gap(), REST)).toBeLessThan(1);
      } finally {
        delete (dom.window as unknown as Record<string, unknown>)[SNAPSHOT_SHOWN_GLOBAL];
        copy.remove();
        await chat.unmount();
      }
    });
  });
}
