// The thread minimap as the Codex desktop app's prompt rail (minimap-ref SPEC): it shows from one
// prompts at any pane width (a narrow one: thread-minimap-narrow.test.tsx); hover magnifies like
// the Dock and opens a preview card at once; every row is a tab stop whose focus opens
// the card at once; a click or Return jumps; a drag scrubs; bookmarks show as a dot past the tick,
// toggle from the dot, the card and the prompt's own row, and the Previous and Next Bookmarked
// Prompt actions step through them. Scroll motion and the landing highlight run under Reduce
// Motion here (instant); the browser test (thread-minimap-motion.test.ts) checks their curves.
import { afterAll, afterEach, expect, jest, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { teardownDom } from "./support/domTeardown";
import { readerInputs, viewOffset } from "./support/viewPlace";
// These tests drive the compact (Codex) rail; the default arm draws no minimap (layout.experiment.ts).
(globalThis as { cmuxExperiments?: Record<string, string> }).cmuxExperiments = { "thread-minimap-layout": "compact" };

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const observed: Element[] = [];
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  customElements: dom.window.customElements,
  Node: dom.window.Node,
  MutationObserver: dom.window.MutationObserver,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  // Reduce Motion: scrolls land at once, so a test reads where they land.
  matchMedia: (query: string) => ({ matches: query.includes("reduce"), media: query }),
  IntersectionObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  // Each observed element is recorded, so a test can bound the observers a hover sweep puts on the card.
  ResizeObserver: class {
    observe(target: Element) {
      observed.push(target);
    }
    unobserve() {}
    disconnect() {}
  },
  WheelEvent: dom.window.WheelEvent,
  KeyboardEvent: dom.window.KeyboardEvent,
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);
const { turnView } = await import("../src/agent-session/acpmux/conversation/turns");

// jsdom has no layout: a 600 px viewport, a pane `paneWidth` wide, and a scroll offset.
const VIEWPORT = 600;
let paneWidth = 1040;
Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", { configurable: true, get: () => VIEWPORT });
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => paneWidth });
// The scroller's content height is its spacer's (the transcript sizes it inline). jsdom reports 0, which
// put every offset past the scroller's end: since #48114 that reads as the browser's spring back at the
// end, never the reader's own scroll up, so the rail's browse, drag and jump paths never ran here.
Object.defineProperty(dom.window.HTMLElement.prototype, "scrollHeight", {
  configurable: true,
  get(this: HTMLElement) {
    const spacer = this.querySelector<HTMLElement>(":scope > .acpmux-spacer, :scope > * > .acpmux-spacer");
    const height = spacer ? Number.parseFloat(spacer.style.height) : Number.NaN;
    return Number.isFinite(height) ? Math.max(height, VIEWPORT) : VIEWPORT;
  },
});
const offsets = new WeakMap<object, number>();
Object.defineProperty(dom.window.HTMLElement.prototype, "scrollTop", {
  configurable: true,
  get(this: object) {
    return offsets.get(this) ?? 0;
  },
  set(this: object, value: number) {
    offsets.set(this, value);
  },
});
dom.window.HTMLElement.prototype.scrollTo = function (this: HTMLElement, options?: ScrollToOptions | number) {
  this.scrollTop = typeof options === "number" ? 0 : (options?.top ?? 0);
} as typeof HTMLElement.prototype.scrollTo;

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { VirtualTranscript } = await import("../src/agent-session/acpmux/App");
const { setBookmarkTransport } = await import("../src/agent-session/acpmux/threadMinimap/bookmarks");
// acpmux's bookmarks for the chat, answering at once (thread-bookmarks.test.tsx covers its replies).
const acpmuxMarks = new Set<number>();
setBookmarkTransport({
  get: async (sessionId) => ({ sessionId, bookmarks: [...acpmuxMarks] }),
  set: async (sessionId, seq, bookmarked) => {
    if (bookmarked) acpmuxMarks.add(seq);
    else acpmuxMarks.delete(seq);
    return { sessionId, bookmarks: [...acpmuxMarks] };
  },
});

afterAll(async () => {
  setBookmarkTransport(undefined);
  await teardownDom(saved, { window: dom.window, scope });
});
afterEach(() => {
  jest.useRealTimers();
  paneWidth = 1040;
});

const document = dom.window.document;
const row = (id: string, kind: string, text?: string): AcpmuxRow => ({ id, kind, text, version: 1, at: 1 });
const chat = (count: number) =>
  Array.from({ length: count }, (_, index) => [
    // Prompt rows are `user-<seq>`, the seq acpmux logs them at (a bookmark names it).
    row(`user-${index + 1}`, "user", `Question ${index}`),
    row(`t${index}-answer`, "assistant", `Answer ${index}.\n\nWith a second paragraph so the turn has height.`),
    { ...row(`t${index}-end`, "turnSummary"), status: "completed", durationMs: 1_000 },
  ]).flat();

// The rail places its list in the frame after the commit that moved its band (#54847), so a check of the
// list's offset waits that frame out too, as a browser would have painted it by then.
const nextFrame = () =>
  act(async () => {
    await new Promise((resolve) => dom.window.requestAnimationFrame(() => resolve(null)));
  });

async function mount(prompts: number) {
  const root = createRoot(document.getElementById("root")!);
  await act(async () =>
    root.render(
      <VirtualTranscript
        rows={turnView(chat(prompts), new Set())}
        sessionId="rail-test"
        onToggleActivity={() => {}}
        expanded={new Set()}
      />,
    ),
  );
  const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
  // The minimap places its band in the frame after a scroll event, as a browser runs it.
  const scrolled = async () => {
    await act(async () => {
      scroller.dispatchEvent(new dom.window.Event("scroll"));
      await new Promise((resolve) => dom.window.requestAnimationFrame(() => resolve(null)));
    });
    await nextFrame();
  };
  await act(async () => {
    scroller.scrollTop = 0;
    scroller.dispatchEvent(new dom.window.Event("scroll"));
    await new Promise((resolve) => dom.window.requestAnimationFrame(() => resolve(null)));
  });
  await nextFrame();
  return { root, scroller, scrolled, unmount: () => act(async () => root.unmount()) };
}

const ticks = () => [...document.querySelectorAll<HTMLElement>(".acpmux-minimap__tick")];
const tick = (index: number) => ticks()[index]!;
const card = () => document.querySelector<HTMLElement>(".acpmux-minimap__card");
/// A tick's drawn length in px, from its bar's scale of the 26 px box.
const length = (index: number) =>
  26 *
  Number(
    /scaleX\(([\d.]+)\)/.exec(tick(index).querySelector<HTMLElement>(".acpmux-minimap__bar")!.style.transform)?.[1],
  );
const pointer = (type: string, target: Element, init: Record<string, unknown> = {}) =>
  act(async () => {
    const Event = (dom.window as unknown as { PointerEvent?: typeof MouseEvent }).PointerEvent ?? dom.window.MouseEvent;
    target.dispatchEvent(new Event(type, { bubbles: true, cancelable: true, button: 0, ...init }));
  });
const enter = (index: number) => pointer("pointerover", tick(index), { relatedTarget: document.body });
const leave = (index: number) => pointer("pointerout", tick(index), { relatedTarget: document.body });
const advance = (ms: number) => act(async () => void jest.advanceTimersByTime(ms));
/// The place of a mounted row in the thread: its CSS offset less the thread's 16 px top padding.
const rowTop = (id: string) => {
  const row = document.querySelector<HTMLElement>(`.acpmux-row[data-row-id="${id}"]`)!;
  return Number.parseFloat(row.style.top) + (Number.parseFloat(row.style.marginTop) || 0) - 16;
};
/// Where a jump to turn `index` leaves the scroller: the prompt's bubble 35 px below the viewport
/// top (the thread pads its rows 16 px down).
const landing = (index: number) => {
  const total = parseFloat(document.querySelector<HTMLElement>(".acpmux-spacer")!.style.height);
  return Math.max(0, Math.min(16 + rowTop(`user-${index + 1}`) - 35, total - VIEWPORT));
};

test("the rail shows from one prompt, at any pane width", async () => {
  for (const [prompts, width, shown] of [
    [0, 1040, false],
    [1, 1040, true],
    [1, 800, true],
    [3, 1040, true],
    [4, 1040, true],
    // An 800 px pane starts the column 40 px in: the narrow rail (thread-minimap-narrow.test.tsx).
    [6, 800, true],
    [6, 1040, true],
  ] as const) {
    paneWidth = width;
    const view = await mount(prompts);
    try {
      expect({ prompts, width, shown: document.querySelector(".acpmux-minimap__rail") !== null }).toEqual({
        prompts,
        width,
        shown,
      });
    } finally {
      await view.unmount();
    }
  }
});

test("rows are 10 px tab stops; every prompt on screen is current; hover magnifies like the Dock", async () => {
  const view = await mount(12);
  try {
    expect(ticks()).toHaveLength(12);
    // Every row is a tab stop (Tab and Shift-Tab walk them), each a button in the nav.
    expect(ticks().every((node) => node.tabIndex === 0 && node.tagName === "BUTTON")).toBe(true);
    // At rest every tick is 6 px, and the prompts on screen are all current.
    expect(ticks().map((_, index) => Math.round(length(index)))).toEqual(Array(12).fill(6));
    expect(tick(0).getAttribute("aria-current")).toBe("true");
    expect(ticks().filter((node) => node.getAttribute("aria-current") === "true").length).toBeGreaterThan(1);
    // Hovering row 5: 26 px, then 20, 14 and 10 px either side, 6 px beyond.
    await enter(5);
    expect(ticks().map((_, index) => Math.round(length(index)))).toEqual([6, 6, 10, 14, 20, 26, 20, 14, 10, 6, 6, 6]);
    expect(tick(5).dataset.tone).toBe("active");
    // Leaving the rail puts every tick back to rest.
    await leave(5);
    expect(ticks().map((_, index) => Math.round(length(index)))).toEqual(Array(12).fill(6));
  } finally {
    await view.unmount();
  }
});

test("the card opens with the hover, follows the pointer at once, and goes as the pointer leaves", async () => {
  const view = await mount(8);
  jest.useFakeTimers();
  try {
    // No dwell (Leo, 2026-10-29: "faster scrttoll/hover over"): the card is there on the pointer's commit.
    await enter(3);
    expect(card()).not.toBeNull();
    expect(card()!.textContent).toContain("Question 3");
    // Moving to another row moves the card with it, on the same frame.
    await enter(4);
    expect(card()!.textContent).toContain("Question 4");
    expect(tick(4).getAttribute("aria-describedby")).toBe(card()!.id);
    // Leaving the rail (not for the card): the card goes at once.
    await leave(4);
    expect(card()).toBeNull();
    // Back: at once.
    await advance(300);
    await enter(2);
    expect(card()!.textContent).toContain("Question 2");
    // Into the card: it stays.
    await pointer("pointerout", tick(2), { relatedTarget: card() });
    await advance(1_000);
    expect(card()!.textContent).toContain("Question 2");
    await pointer("pointerout", card()!, { relatedTarget: document.body });
    expect(card()).toBeNull();
    await advance(600);
    // Cooled: still at once.
    await enter(6);
    expect(card()).not.toBeNull();
  } finally {
    await view.unmount();
  }
});

// Leo, 2026-10-31: "the left scroll rail still lags when i hover over a lot of it it needs to be
// faster". Each row the pointer crosses changes the card's content. A measuring copy of the reply
// appended to the card and removed again, and a fresh ResizeObserver per row (each notifying on
// observe), restyled the whole page twice more per move under the page's `:has()` rules
// (test/latency/rail-sweep.ts). The card now measures its reply in place and keeps one observer.
test("sweeping the pointer across the rail adds no measuring node to the card and makes no observer per row", async () => {
  const view = await mount(40);
  try {
    await enter(4);
    const shown = card()!;
    expect(shown).not.toBeNull();
    const inserted: string[] = [];
    const watch = new dom.window.MutationObserver((records) => {
      for (const record of records)
        for (const node of record.addedNodes)
          if (node instanceof dom.window.HTMLElement) inserted.push(node.className || node.tagName);
    });
    watch.observe(shown, { childList: true });
    const observersBefore = observed.length;
    for (let index = 5; index < 25; index += 1) {
      await enter(index);
      expect(card()!.textContent).toContain(`Question ${index}`);
    }
    watch.disconnect();
    // The card is the same element throughout, and its own children never come and go to measure it.
    expect(card()).toBe(shown);
    expect(inserted).toEqual([]);
    expect(observed.slice(observersBefore).filter((target) => target === shown)).toEqual([]);
  } finally {
    await view.unmount();
  }
});

test("the tall initial rail does not make empty space a hit target", async () => {
  const view = await mount(4);
  jest.useFakeTimers();
  try {
    await enter(1);
    await advance(260);
    expect(card()?.textContent).toContain("Question 1");
    const list = document.querySelector<HTMLElement>(".acpmux-minimap__list")!;
    // Four rows occupy the first 40 px; the rest of the initial rail is intentionally empty.
    await pointer("pointermove", list, { clientY: 100 });
    expect(card()).toBeNull();
    await pointer("pointerdown", list, { clientY: 100, pointerId: 1 });
    await pointer("pointermove", list, { clientY: 100, pointerId: 1, buttons: 1 });
    expect(list.closest("nav")!.hasAttribute("data-scrubbing")).toBe(false);
    await pointer("pointerup", list, { clientY: 100, pointerId: 1 });
  } finally {
    await view.unmount();
  }
});

test("keyboard focus grows its row alone and opens the card at once; Escape closes it; Return jumps", async () => {
  const view = await mount(12);
  try {
    await act(async () => tick(6).focus());
    expect(card()?.textContent).toContain("Question 6");
    expect(Math.round(length(6))).toBe(26);
    // No neighbor magnification for focus.
    expect([5, 7].map((index) => Math.round(length(index)))).toEqual([6, 6]);
    await act(async () => {
      tick(6).dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
    });
    expect(card()).toBeNull();
    expect(document.activeElement).toBe(tick(6));
    // Return on a button is its click: the transcript lands on the prompt.
    await act(async () => tick(6).click());
    await view.scrolled();
    expect(viewOffset(view.scroller)).toBe(landing(6));
  } finally {
    await view.unmount();
  }
});

test("focus in the card keeps it; Escape there or focus leaving rail and card closes it", async () => {
  const view = await mount(12);
  try {
    await act(async () => tick(6).focus());
    const bookmark = () => card()!.querySelector<HTMLButtonElement>(".acpmux-minimap__bookmark")!;
    await act(async () => bookmark().focus());
    expect(card()?.textContent).toContain("Question 6");
    await act(async () => {
      bookmark().dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
    });
    expect(card()).toBeNull();
    await act(async () => tick(6).focus());
    await act(async () => bookmark().focus());
    expect(card()).not.toBeNull();
    // Tab on past the card: focus goes to the page.
    await act(async () => {
      bookmark().blur();
      document.body.focus();
    });
    expect(card()).toBeNull();
  } finally {
    await view.unmount();
  }
});

test("the rail never outgrows a short transcript", async () => {
  const { railHeight, RAIL_HEIGHTS } = await import("../src/agent-session/acpmux/threadMinimap/model");
  // 60 prompts in an 820 px window over a 200 px transcript: the rail fits the transcript, less the
  // mask's 24 px top band and 4 px past each end (the foot has no band since 2026-11-17).
  expect(railHeight(60, 820, 200)).toBe(200 - 28 - 4);
  // Not measured yet: the window caps it alone.
  expect(railHeight(60, 820, 0)).toBe(railHeight(60, 820));
  // The visible transcript band no longer controls the rail's initial height.
  expect(railHeight(18, 720, 720, 720, 1)).toBe(railHeight(18, 720, 720, 720, 4));
  expect(railHeight(18, 720, 720, 720, 4, RAIL_HEIGHTS["initial-240-max-80"])).toBe(240);
});

test("the rail is never taller than 480 px, whatever the prompt count or the pane's height", async () => {
  const { railHeight } = await import("../src/agent-session/acpmux/threadMinimap/model");
  // Leo, 2026-11-04: "make it look like codex's size" and "the height of the left scroll rail should
  // never be affected by anything". As tall as its ticks up to 480 px; past 48 prompts its list scrolls.
  for (const count of [1, 4, 12, 24, 70, 1000])
    for (const view of [540, 720, 1100, 2100]) expect(railHeight(count, view, view)).toBe(Math.min(count * 10, 480));
  // Nor the prompts on screen: a view showing 50 short prompts at once keeps 480, and its list
  // scrolls to keep them in view (railScrollTop).
  for (const band of [1, 24, 50, 1000]) expect(railHeight(1000, 1000, 1000, 1000, band)).toBe(480);
});

test("the rail keeps one tick pitch at every prompt count, as tall as its ticks up to 480 px, on one middle", async () => {
  // Leo, 2026-11-05, on a rail whose ticks sat 20 px apart in a fixed 480 px box: "the rail, ok keep it at
  // this max size, but don't reduce the density. y'all reduced the density". The ticks go back to the
  // 10 px pitch in a rail as tall as they are. Its middle is the view's middle at every count (Lucas,
  // 2026-11-17: "always vertically aligned, and is on the vertical center of the screen"), so it grows
  // at both ends and its middle never shifts.
  const drawn: { count: number; pitch: number; height: number; top: number }[] = [];
  for (const count of [3, 13, 24, 100]) {
    const view = await mount(count);
    try {
      const rail = document.querySelector<HTMLElement>(".acpmux-minimap__rail")!;
      const list = document.querySelector<HTMLElement>(".acpmux-minimap__list")!;
      drawn.push({
        count,
        pitch: Number.parseFloat(list.style.getPropertyValue("--acpmux-minimap-pitch")),
        height: Number.parseFloat(rail.style.height),
        top: Number.parseFloat(rail.style.top),
      });
    } finally {
      await view.unmount();
    }
  }
  expect(drawn.map(({ count, pitch, height }) => ({ count, pitch, height }))).toEqual(
    [3, 13, 24, 100].map((count) => ({ count, pitch: 10, height: Math.min(count * 10, 480) })),
  );
  const middles = drawn.map(({ top, height }) => top + height / 2);
  expect(Math.max(...middles) - Math.min(...middles)).toBeLessThanOrEqual(1);
});

test("wheel browsing belongs to the rail and is not snapped back by transcript scrolling", async () => {
  const view = await mount(70);
  try {
    const list = document.querySelector<HTMLElement>(".acpmux-minimap__list")!;
    const before = view.scroller.scrollTop;
    const heard: string[] = [];
    view.scroller.addEventListener("wheel", () => heard.push("transcript"));
    await act(async () => {
      list.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: 120, bubbles: true, cancelable: true }));
    });
    expect(heard).toEqual([]);
    expect(view.scroller.scrollTop).toBe(before);

    // Simulate the browser's native list scroll, then move the transcript. The browsing latch keeps
    // the user's rail offset instead of running the reader-following railScrollTop correction.
    list.scrollTop = 240;
    await act(async () => list.dispatchEvent(new dom.window.Event("scroll", { bubbles: true })));
    await act(async () => {
      view.scroller.scrollTop = 500;
      view.scroller.dispatchEvent(new dom.window.Event("scroll"));
      await new Promise((resolve) => dom.window.requestAnimationFrame(() => resolve(null)));
    });
    expect(list.scrollTop).toBe(240);
  } finally {
    await view.unmount();
  }
});

test("wheel browsing fades both ends from the rail's position while the transcript stays put", async () => {
  const count = 120;
  const view = await mount(count);
  try {
    const rail = document.querySelector<HTMLElement>(".acpmux-minimap__rail")!;
    const list = rail.querySelector<HTMLElement>(".acpmux-minimap__list")!;
    const pitch = Number.parseFloat(list.style.getPropertyValue("--acpmux-minimap-pitch"));
    const end = count * pitch - Number.parseFloat(rail.style.height);
    expect(end).toBeGreaterThan(0);
    // Browse away from the latest message, then return to it. The highlighted prompts stay at the end.
    view.scroller.scrollTop =
      Number.parseFloat(document.querySelector<HTMLElement>(".acpmux-spacer")!.style.height) - VIEWPORT;
    await view.scrolled();
    const transcriptTop = view.scroller.scrollTop;
    expect(list.scrollTop).toBe(end);
    await act(async () => list.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -120, bubbles: true })));
    for (const [offset, top, bottom] of [
      [end / 2, true, true],
      [0, false, true],
      [end, true, false],
    ] as const) {
      list.scrollTop = offset;
      // A scroll that turns a fade on or off commits in its frame, before paint (the list's onScroll).
      await act(async () => {
        list.dispatchEvent(new dom.window.Event("scroll", { bubbles: true }));
        await new Promise((resolve) => dom.window.requestAnimationFrame(() => resolve(null)));
      });
      expect([list.hasAttribute("data-fade-top"), list.hasAttribute("data-fade-bottom")]).toEqual([top, bottom]);
      expect(view.scroller.scrollTop).toBe(transcriptTop);
    }
  } finally {
    await view.unmount();
  }
});

test("the wheel over the rail's pane-edge padding scrolls the rail, not the transcript", async () => {
  // Leo, 2026-10-28: "I said me scroll on it, cover area, it scroll, plus the padding". The strip
  // between the pane edge and the rail reveals it on hover, so the wheel over it is the rail's too.
  const view = await mount(70);
  try {
    const list = document.querySelector<HTMLElement>(".acpmux-minimap__list")!;
    const strip = document.querySelector<HTMLElement>(".acpmux-minimap__strip")!;
    expect(list.hasAttribute("data-rail-scrolls")).toBe(true);
    expect(strip.hasAttribute("data-rail-scrolls")).toBe(true);
    const before = view.scroller.scrollTop;
    const heard: string[] = [];
    view.scroller.addEventListener("wheel", () => heard.push("transcript"));
    const down = new dom.window.WheelEvent("wheel", { deltaY: 120, bubbles: true, cancelable: true });
    await act(async () => {
      strip.dispatchEvent(down);
    });
    expect(list.scrollTop).toBe(120);
    expect(down.defaultPrevented).toBe(true);
    expect(heard).toEqual([]);
    expect(view.scroller.scrollTop).toBe(before);
    // A line-mode wheel moves it by lines, and back up.
    await act(async () => {
      strip.dispatchEvent(
        new dom.window.WheelEvent("wheel", { deltaY: -3, deltaMode: 1, bubbles: true, cancelable: true }),
      );
    });
    expect(list.scrollTop).toBe(72);
  } finally {
    await view.unmount();
  }
});

test("the wheel over the padding of a rail that fits its prompts reaches the transcript", async () => {
  const view = await mount(4);
  try {
    const strip = document.querySelector<HTMLElement>(".acpmux-minimap__strip")!;
    expect(strip.hasAttribute("data-rail-scrolls")).toBe(false);
    const heard: number[] = [];
    view.scroller.addEventListener("wheel", (event) => heard.push((event as WheelEvent).deltaY));
    const wheel = new dom.window.WheelEvent("wheel", { deltaY: 120, bubbles: true, cancelable: true });
    await act(async () => {
      strip.dispatchEvent(wheel);
    });
    expect(heard).toEqual([120]);
    expect(wheel.defaultPrevented).toBe(false);
  } finally {
    await view.unmount();
  }
});

test("a wheel over a rail that scrolls itself is not the reader's: the transcript keeps following", async () => {
  const view = await mount(70);
  const input = readerInputs(view.scroller);
  try {
    const list = document.querySelector<HTMLElement>(".acpmux-minimap__list")!;
    expect(list.hasAttribute("data-rail-scrolls")).toBe(true);
    // The transcript's reader listener is a capture listener on the scroller, an ancestor of the rail:
    // it runs before anything on the list can stop the event, so it must skip the rail's wheel itself.
    // An upward wheel there released the transcript's follow (App.tsx `followIntent(false)`).
    const captured: number[] = [];
    view.scroller.addEventListener("wheel", (event) => captured.push((event as WheelEvent).deltaY), { capture: true });
    input.clear();
    await act(async () => {
      list.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -120, bubbles: true, cancelable: true }));
      tick(10).dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -40, bubbles: true, cancelable: true }));
    });
    expect(captured).toEqual([-120, -40]);
    expect(input.count).toBe(0);
    // The same wheel over the transcript is the reader's.
    await act(async () => {
      view.scroller.dispatchEvent(
        new dom.window.WheelEvent("wheel", { deltaY: -120, bubbles: true, cancelable: true }),
      );
    });
    expect(input.count).toBe(1);
  } finally {
    input.stop();
    await view.unmount();
  }
});

test("a wheel over a rail that scrolls itself leaves a jump's landing correction running", async () => {
  const { settleScroll } = await import("../src/agent-session/acpmux/threadMinimap/scrollMotion");
  const view = await mount(70);
  const frames = (count: number) =>
    act(async () => {
      for (let frame = 0; frame < count; frame += 1) await new Promise((resolve) => requestAnimationFrame(resolve));
    });
  try {
    const list = document.querySelector<HTMLElement>(".acpmux-minimap__list")!;
    // A clicked tick's row is not mounted yet: the landing keeps measuring (offset() undefined) frame
    // by frame until it lands. A wheel over the rail browses the rail; the landing goes on.
    let measured = 0;
    settleScroll(view.scroller, () => void (measured += 1), 45);
    await frames(2);
    expect(measured).toBeGreaterThan(0);
    await act(async () => {
      list.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -120, bubbles: true, cancelable: true }));
    });
    const before = measured;
    await frames(3);
    expect(measured).toBeGreaterThan(before);
    // The reader's wheel over the transcript ends it where it is.
    await act(async () => {
      view.scroller.dispatchEvent(
        new dom.window.WheelEvent("wheel", { deltaY: -120, bubbles: true, cancelable: true }),
      );
    });
    const ended = measured;
    await frames(3);
    expect(measured).toBe(ended);
  } finally {
    await view.unmount();
  }
});

test("a rail that fits its prompts passes the wheel through to the transcript", async () => {
  const view = await mount(8);
  const input = readerInputs(view.scroller);
  try {
    const list = document.querySelector<HTMLElement>(".acpmux-minimap__list")!;
    // No mark: the list is no scroll container (threadMinimap.css), so the browser scrolls the
    // transcript, and every transcript wheel listener hears it as the reader's.
    expect(list.hasAttribute("data-rail-scrolls")).toBe(false);
    const heard: number[] = [];
    view.scroller.addEventListener("wheel", (event) => heard.push((event as WheelEvent).deltaY));
    input.clear();
    await act(async () => {
      tick(3).dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -120, bubbles: true, cancelable: true }));
    });
    expect(heard).toEqual([-120]);
    expect(input.count).toBe(1);
  } finally {
    input.stop();
    await view.unmount();
  }
});

test("a rail browsed in one chat follows the reader again in the next chat the transcript shows", async () => {
  const view = await mount(70);
  try {
    const list = () => document.querySelector<HTMLElement>(".acpmux-minimap__list")!;
    // Browse the rail: a wheel over it, and the list's native scroll.
    await act(async () => {
      list().dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: 120, bubbles: true, cancelable: true }));
    });
    list().scrollTop = 240;
    await act(async () => list().dispatchEvent(new dom.window.Event("scroll", { bubbles: true })));
    // The same transcript shows another chat of the same length.
    await act(async () =>
      view.root.render(
        <VirtualTranscript
          rows={turnView(chat(70), new Set())}
          sessionId="rail-test-other"
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
    // Its reader goes far down and back to the top: the rail follows the band to its top, rather
    // than holding the first chat's browsing offset.
    await act(async () => {
      view.scroller.scrollTop = 5000;
      view.scroller.dispatchEvent(new dom.window.Event("scroll"));
      await new Promise((resolve) => dom.window.requestAnimationFrame(() => resolve(null)));
    });
    await act(async () => {
      view.scroller.scrollTop = 0;
      view.scroller.dispatchEvent(new dom.window.Event("scroll"));
      await new Promise((resolve) => dom.window.requestAnimationFrame(() => resolve(null)));
    });
    // Two jumps that far inside 120 ms read as a fling, whose rail catches up once at rest: wait for it.
    await act(async () => {
      // fixed-wait: the 120 ms fling-rest window is the behavior under test, on jsdom's real timers.
      await new Promise((resolve) => setTimeout(resolve, 160));
    });
    await nextFrame();
    expect(list().scrollTop).toBe(0);
  } finally {
    await view.unmount();
  }
});

test("a clicked row takes focus, as a clicked button does in Codex, so Tab goes on from the rail; the click does not hold the card open", async () => {
  const view = await mount(12);
  jest.useFakeTimers();
  try {
    await enter(4);
    await advance(500);
    expect(card()?.textContent).toContain("Question 4");
    // WebKit does not focus a clicked button; the rail does, so Tab moves to the next row.
    await act(async () => tick(4).click());
    expect(document.activeElement).toBe(tick(4));
    await leave(4);
    await advance(200);
    expect(card()).toBeNull();
    expect(Math.round(length(4))).toBe(6);
  } finally {
    await view.unmount();
  }
});

test("dragging on the rail scrubs: each row crossed jumps the transcript to it, and the drag's click does not", async () => {
  const view = await mount(12);
  try {
    const list = document.querySelector<HTMLElement>(".acpmux-minimap__list")!;
    // jsdom lays nothing out: the list's top is 0, so row n spans n*10 to n*10+10.
    await pointer("pointerdown", tick(1), { clientY: 15 });
    await pointer("pointermove", list, { clientY: 45, buttons: 1 });
    await view.scrolled();
    expect(list.closest("nav")!.hasAttribute("data-scrubbing")).toBe(true);
    expect(viewOffset(view.scroller)).toBe(landing(4));
    await pointer("pointermove", list, { clientY: 75, buttons: 1 });
    await view.scrolled();
    expect(viewOffset(view.scroller)).toBe(landing(7));
    expect(Math.round(length(7))).toBe(26);
    await pointer("pointerup", list, { clientY: 75 });
    await act(async () => tick(1).click());
    await view.scrolled();
    expect(viewOffset(view.scroller)).toBe(landing(7));
    expect(list.closest("nav")!.hasAttribute("data-scrubbing")).toBe(false);
  } finally {
    await view.unmount();
  }
});

test("a press released off the rail ends there: a later hover does not scrub", async () => {
  const view = await mount(12);
  try {
    const list = document.querySelector<HTMLElement>(".acpmux-minimap__list")!;
    await pointer("pointerdown", tick(1), { clientY: 15 });
    // The press itself lands its row, before any release.
    await view.scrolled();
    expect(viewOffset(view.scroller)).toBe(landing(1));
    // Slid sideways off the rail and released over the transcript.
    await pointer("pointerup", document.body, { clientY: 15 });
    await pointer("pointermove", list, { clientY: 45 });
    await pointer("pointermove", list, { clientY: 75 });
    await view.scrolled();
    expect(list.closest("nav")!.hasAttribute("data-scrubbing")).toBe(false);
    expect(viewOffset(view.scroller)).toBe(landing(1));
  } finally {
    await view.unmount();
  }
});

// A release the page never hears (over another window, or after the window lost focus mid-press;
// the rail takes no capture before the slop) ends the press too: the window's own blur, or the first
// move with no button down. Either way a later hover past the slop does not scrub.
for (const missed of ["the window's blur", "a move with no button down"] as const)
  test(`a press released where the page never hears it ends on ${missed}: a later move does not scrub`, async () => {
    const view = await mount(12);
    try {
      const list = document.querySelector<HTMLElement>(".acpmux-minimap__list")!;
      await pointer("pointerdown", tick(1), { clientY: 15 });
      // The press itself lands its row.
      await view.scrolled();
      expect(viewOffset(view.scroller)).toBe(landing(1));
      if (missed === "the window's blur") {
        await act(async () => void dom.window.dispatchEvent(new dom.window.FocusEvent("blur")));
        // A move with a button down: only the blur can have ended the press.
        await pointer("pointermove", list, { clientY: 45, buttons: 1 });
      } else await pointer("pointermove", list, { clientY: 45, buttons: 0 });
      await pointer("pointermove", list, { clientY: 75, buttons: 1 });
      await view.scrolled();
      expect(list.closest("nav")!.hasAttribute("data-scrubbing")).toBe(false);
      expect(viewOffset(view.scroller)).toBe(landing(1));
    } finally {
      await view.unmount();
    }
  });

test("a bookmark shows as the tick's dot; the prompt row, dot and card share its state", async () => {
  const view = await mount(8);
  try {
    // The first prompt row the transcript mounts: it windows its rows, and which ones it mounts here
    // follows the row estimates (user-1 is not mounted since #31690). Row `user-<n>` is tick n - 1.
    const promptButton = document.querySelector<HTMLButtonElement>(
      '.acpmux-row[data-row-id^="user-"] .cv-message-pin',
    )!;
    expect(promptButton).not.toBeNull();
    const promptTick = Number(promptButton.closest("[data-row-id]")!.getAttribute("data-row-id")!.slice(5)) - 1;
    expect(promptButton.getAttribute("aria-pressed")).toBe("false");
    await act(async () => promptButton.click());
    expect(tick(promptTick).hasAttribute("data-bookmarked")).toBe(true);
    expect(tick(promptTick).querySelector(".acpmux-minimap__dot")).not.toBeNull();
    await act(async () => tick(promptTick).focus());
    const cardButton = () => card()!.querySelector<HTMLElement>(".acpmux-minimap__bookmark")!;
    expect(cardButton().getAttribute("aria-pressed")).toBe("true");
    await act(async () => cardButton().click());
    expect(promptButton.getAttribute("aria-pressed")).toBe("false");
    expect(tick(2).hasAttribute("data-bookmarked")).toBe(false);
    // The card marks it: the rail's tick gets its dot.
    await act(async () => tick(2).focus());
    await act(async () => cardButton().click());
    expect(tick(2).hasAttribute("data-bookmarked")).toBe(true);
    expect(tick(2).querySelector(".acpmux-minimap__dot")).not.toBeNull();
    // Its spoken label says so: a row's kept label (TickList `labelOf`) follows its mark.
    expect(tick(2).getAttribute("aria-label")).toBe("Message 3 of 8, bookmarked: Question 2");
    // The card shows it filled, and its button removes it.
    expect(cardButton().getAttribute("aria-pressed")).toBe("true");
    await act(async () => cardButton().click());
    expect(tick(2).hasAttribute("data-bookmarked")).toBe(false);
    expect(tick(2).getAttribute("aria-label")).toBe("Message 3 of 8: Question 2");
    // A click on the dot's spot past a hovered tick toggles the mark and does not jump.
    const before = view.scroller.scrollTop;
    await enter(5);
    await act(async () => tick(5).querySelector<HTMLElement>("[data-dot-hit]")!.click());
    expect(tick(5).hasAttribute("data-bookmarked")).toBe(true);
    expect(view.scroller.scrollTop).toBe(before);
    await act(async () => tick(5).querySelector<HTMLElement>("[data-dot-hit]")!.click());
    expect(tick(5).hasAttribute("data-bookmarked")).toBe(false);
  } finally {
    await view.unmount();
  }
});

test("Next and Previous Bookmarked Prompt scroll to the bookmarked prompts after and before the one being read", async () => {
  const view = await mount(12);
  const nextFrame = () => new Promise<void>((resolve) => dom.window.requestAnimationFrame(() => resolve()));
  // Marked from the card: the later prompts' rows are not mounted at the top of the chat.
  const mark = async (index: number) => {
    await act(async () => tick(index).focus());
    await act(async () => card()!.querySelector<HTMLElement>(".acpmux-minimap__bookmark")!.click());
  };
  const step = async (name: "nextBookmarkedPrompt" | "previousBookmarkedPrompt") => {
    await act(async () => void dom.window.dispatchEvent(new dom.window.CustomEvent(`cmux-acpmux-${name}`)));
    await view.scrolled();
    // The jump's direct scroll and the transcript's paced state commit land on consecutive frames;
    // wait through both before reading the virtualized target row.
    await act(async () => {
      await nextFrame();
      await nextFrame();
    });
  };
  try {
    await mark(2);
    await mark(8);
    await step("nextBookmarkedPrompt");
    expect(viewOffset(view.scroller)).toBe(landing(2));
    await step("nextBookmarkedPrompt");
    expect(viewOffset(view.scroller)).toBe(landing(8));
    // Past the last mark, Next stays.
    await step("nextBookmarkedPrompt");
    expect(viewOffset(view.scroller)).toBe(landing(8));
    await step("previousBookmarkedPrompt");
    expect(viewOffset(view.scroller)).toBe(landing(2));
    await mark(2);
    await mark(8);
  } finally {
    await view.unmount();
  }
});

test("the card draws outside the transcript scroller, whose edge mask would keep its blur from the rows", async () => {
  const view = await mount(8);
  try {
    await act(async () => tick(3).focus());
    expect(card()?.textContent).toContain("Question 3");
    // The scroller masks its soft edges (conversation.css), and a masked ancestor is the card's
    // backdrop root: inside it the glass showed the rows sharp through its tint (#23782).
    expect(card()!.closest(".acpmux-scroll")).toBeNull();
    expect(card()!.parentElement).toBe(view.scroller.parentElement);
    // The rail keeps an anchor where the card's x and y count from.
    expect(view.scroller.querySelector(".acpmux-minimap > .acpmux-minimap__anchor")).not.toBeNull();
  } finally {
    await view.unmount();
  }
});

test("the wheel and the scrolling keys over the card reach the transcript's own listeners, as inside it", async () => {
  const { animateScroll } = await import("../src/agent-session/acpmux/threadMinimap/scrollMotion");
  const view = await mount(8);
  const input = readerInputs(view.scroller);
  try {
    await act(async () => tick(3).focus());
    expect(card()?.textContent).toContain("Question 3");
    // jsdom has no scrollBy: a card that only called it (and skipped the listeners) would scroll here.
    view.scroller.scrollBy = ((options: ScrollToOptions) => {
      view.scroller.scrollTop += options.top ?? 0;
    }) as typeof view.scroller.scrollBy;
    const heard: string[] = [];
    view.scroller.addEventListener("wheel", (event) => heard.push(`wheel ${(event as WheelEvent).deltaY}`));
    view.scroller.addEventListener("keydown", (event) => heard.push(`key ${(event as KeyboardEvent).key}`));
    // A minimap jump in flight: the reader's own wheel over the card ends it where it is.
    view.scroller.scrollTop = 1000;
    animateScroll(view.scroller, () => 5000, 60_000, [0, 0, 1, 1]);
    input.clear();
    await act(async () => {
      card()!.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: -3, bubbles: true, cancelable: true }));
    });
    // The transcript's own wheel listeners ran: the scroll is the reader's (App.tsx), so a slow
    // scroll up from the latest row is not taken for a stray and snapped back.
    expect(heard).toEqual(["wheel -3"]);
    expect(input.count).toBe(1);
    // The jump ended where it was: the frames that follow move the transcript no further.
    const after = view.scroller.scrollTop;
    for (let frame = 0; frame < 4; frame += 1) await new Promise((resolve) => requestAnimationFrame(resolve));
    expect(view.scroller.scrollTop).toBe(after);
    // A page (deltaMode 2) is the scroller's height.
    view.scroller.scrollTop = 1000;
    await act(async () => {
      card()!.dispatchEvent(
        new dom.window.WheelEvent("wheel", { deltaY: 1, deltaMode: 2, bubbles: true, cancelable: true }),
      );
    });
    expect(view.scroller.scrollTop).toBe(1000 + VIEWPORT);
    // A pinch (ctrl) is not a scroll.
    await act(async () => {
      card()!.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: 40, ctrlKey: true, bubbles: true }));
    });
    expect(view.scroller.scrollTop).toBe(1000 + VIEWPORT);
    // Page Down with focus on the card's bookmark pages the transcript, as it did inside it.
    heard.length = 0;
    input.clear();
    const bookmark = card()!.querySelector<HTMLButtonElement>(".acpmux-minimap__bookmark")!;
    await act(async () => {
      bookmark.dispatchEvent(
        new dom.window.KeyboardEvent("keydown", { key: "PageDown", bubbles: true, cancelable: true }),
      );
    });
    expect(heard).toEqual(["key PageDown"]);
    expect(input.count).toBe(1);
    expect(view.scroller.scrollTop).toBe(1000 + VIEWPORT + VIEWPORT * 0.875);
    // Return on the bookmark is its own: it scrolls nothing.
    await act(async () => {
      bookmark.dispatchEvent(
        new dom.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }),
      );
    });
    expect(heard).toEqual(["key PageDown"]);
  } finally {
    input.stop();
    await view.unmount();
  }
});

test("scrolling down inside the hovered preview card keeps it open and does not scroll the transcript", async () => {
  const view = await mount(8);
  try {
    // Hover tick 3 so the preview card opens beside the rail.
    await enter(3);
    expect(card()?.textContent).toContain("Question 3");

    // Move pointer from the tick into the hover preview card so it expands (`data-open`).
    await pointer("pointerout", tick(3), { relatedTarget: card() });
    await pointer("pointerover", card()!, { relatedTarget: tick(3) });
    expect(card()?.hasAttribute("data-open")).toBe(true);

    const reply = card()!.querySelector<HTMLElement>(".acpmux-minimap__reply")!;
    Object.defineProperty(reply, "clientHeight", { configurable: true, value: 120 });
    Object.defineProperty(reply, "scrollHeight", { configurable: true, value: 360 });
    reply.scrollTop = 240; // already at the bottom (trackpad overscroll / momentum case)

    const transcriptScrollBefore = 1000;
    view.scroller.scrollTop = transcriptScrollBefore;
    const scrollerWheels: number[] = [];
    view.scroller.addEventListener("wheel", (event) => scrollerWheels.push((event as WheelEvent).deltaY));

    // Scrolling down past the bottom of `.acpmux-minimap__reply` must NOT forward to the transcript
    // and must NOT close the hover preview card.
    await act(async () => {
      reply.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: 80, bubbles: true, cancelable: true }));
    });
    expect(card()).not.toBeNull();
    expect(card()?.hasAttribute("data-open")).toBe(true);
    expect(scrollerWheels).toEqual([]);
    expect(view.scroller.scrollTop).toBe(transcriptScrollBefore);

    // Scrolling down over the prompt header / padding inside the hovered card scrolls the reply
    // without closing the card or moving the transcript.
    reply.scrollTop = 0;
    const promptHeader = card()!.querySelector<HTMLElement>(".acpmux-minimap__prompt")!;
    await act(async () => {
      promptHeader.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: 60, bubbles: true, cancelable: true }));
    });
    expect(card()).not.toBeNull();
    expect(reply.scrollTop).toBe(60);
    expect(scrollerWheels).toEqual([]);
    expect(view.scroller.scrollTop).toBe(transcriptScrollBefore);

    // Scrolling on a non-overflowing card still keeps it open while the pointer is inside it.
    Object.defineProperty(reply, "scrollHeight", { configurable: true, value: 120 });
    await act(async () => {
      reply.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: 40, bubbles: true, cancelable: true }));
    });
    expect(card()).not.toBeNull();
    expect(scrollerWheels).toEqual([]);

    // Once the reader scrolls the transcript directly, hideOnReaderWheel still dismisses the card.
    await act(async () => {
      view.scroller.dispatchEvent(new dom.window.WheelEvent("wheel", { deltaY: 80, bubbles: true, cancelable: true }));
    });
    expect(card()).toBeNull();
  } finally {
    await view.unmount();
  }
});

test("a layout correction rebases an in-flight rail jump", async () => {
  const { animateScroll, stopScroll } = await import("../src/agent-session/acpmux/threadMinimap/scrollMotion");
  const view = await mount(8);
  try {
    view.scroller.scrollTop = 1000;
    animateScroll(view.scroller, () => 5000, 60_000, [0, 0, 1, 1]);
    await new Promise<void>((resolve) => requestAnimationFrame(() => resolve()));
    view.scroller.scrollTop += 10_000;
    await new Promise<void>((resolve) => requestAnimationFrame(() => resolve()));
    expect(view.scroller.scrollTop).toBeGreaterThan(9000);
  } finally {
    stopScroll(view.scroller);
    await view.unmount();
  }
});

test("a person steer inside a notice-opened turn draws a rail tick and lights when scrolled into view", async () => {
  const longReply = (n: number) =>
    row(
      `a-${n}`,
      "assistant",
      Array.from({ length: 18 }, (_, i) => `Reply ${n} paragraph ${i} with enough text to span a viewport.`).join(
        "\n\n",
      ),
    );
  const rawRows: AcpmuxRow[] = [
    { ...row("user-23", "user", "Capture menus on mac mini"), promptId: "p-23" },
    longReply(23),
    { ...row("s-23", "turnSummary"), status: "completed", durationMs: 1_000 },
    { ...row("user-815", "user", "yes can you try that now please"), promptId: "p-815" },
    longReply(815),
    { ...row("s-815", "turnSummary"), status: "completed", durationMs: 1_000 },
    {
      ...row("user-3066", "user", "[notice from acpmux · WARN] Background command finished"),
      incoming: { kind: "notice", text: "[notice from acpmux · WARN] Background command finished" },
      untyped: true,
    },
    longReply(3066),
    { ...row("user-3222", "user", "here is another screen as well"), promptId: "p-3222", steer: "landed" },
    longReply(3222),
    { ...row("s-3222", "turnSummary"), status: "completed", durationMs: 1_000 },
    { ...row("user-4591", "user", "this is another example of a bad screen"), promptId: "p-4591" },
    longReply(4591),
    { ...row("s-4591", "turnSummary"), status: "completed", durationMs: 1_000 },
  ];
  const root = createRoot(document.getElementById("root")!);
  try {
    await act(async () =>
      root.render(
        <VirtualTranscript
          rows={turnView(rawRows, new Set())}
          sessionId="rail-steer-lit"
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
    await nextFrame();
    await nextFrame();
    const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
    const ticks = () => [...document.querySelectorAll<HTMLButtonElement>(".acpmux-minimap__tick")];
    expect(ticks()).toHaveLength(4);
    expect(ticks()[2]!.getAttribute("aria-label")).toContain("here is another screen as well");
    // Click the steered prompt's tick; it jumps to the steer row and lights tick 2 as current.
    await act(async () => {
      ticks()[2]!.dispatchEvent(new dom.window.MouseEvent("click", { bubbles: true, detail: 1 }));
    });
    await act(async () => {
      scroller.dispatchEvent(new dom.window.Event("scroll"));
      await new Promise((resolve) => dom.window.requestAnimationFrame(() => resolve(null)));
    });
    await nextFrame();
    const lit = ticks()
      .filter((t) => t.dataset.tone === "current")
      .map((t) => Number(t.dataset.tick));
    expect(lit).toContain(2);
    expect(ticks()[2]!.getAttribute("aria-current")).toBe("true");
  } finally {
    await act(async () => root.unmount());
  }
});

test("clicking an unloaded carried-steer tick lands when the loaded page keeps the earlier steer row id", async () => {
  const { PromptHeads } = await import("../src/agent-session/acpmux/promptHeads");
  const sessionId = "rail-carried-steer-jump";
  const tailRows: AcpmuxRow[] = [
    { ...row("user-500", "user", "Latest prompt"), promptId: "p-500" },
    row("a-500", "assistant", "Latest answer.\n\n".repeat(12)),
    { ...row("s-500", "turnSummary"), status: "completed", durationMs: 1_000 },
  ];
  const earlier = PromptHeads.of([{ seq: 330, at: 330, text: "carried steer prompt", promptId: "p-carried" }]);
  const loadedRows: AcpmuxRow[] = [
    { ...row("user-322", "user", "carried steer prompt"), promptId: "p-carried", steer: "landed" },
    {
      ...row("carried-user-322", "user", ""),
      untyped: true,
      incoming: { kind: "hidden" },
      carries: "user-322",
    },
    row("a-322", "assistant", "Carried answer.\n\n".repeat(20)),
    { ...row("s-322", "turnSummary"), status: "completed", durationMs: 1_000 },
    ...tailRows,
  ];
  const root = createRoot(document.getElementById("root")!);
  let currentRows = tailRows;
  let currentEarlier = earlier;
  const render = () =>
    act(async () =>
      root.render(
        <VirtualTranscript
          rows={turnView(currentRows, new Set())}
          earlier={currentEarlier}
          loadThrough={async (seq) => {
            expect(seq).toBe(330);
            currentRows = loadedRows;
            currentEarlier = PromptHeads.EMPTY;
            await render();
            return true;
          }}
          sessionId={sessionId}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
  try {
    await render();
    await nextFrame();
    await nextFrame();
    const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
    const beforeTop = scroller.scrollTop;
    const tick0 = document.querySelector<HTMLButtonElement>('.acpmux-minimap__tick[data-tick="0"]')!;
    expect(tick0.getAttribute("aria-label")).toContain("carried steer prompt");
    await act(async () => {
      tick0.dispatchEvent(new dom.window.MouseEvent("click", { bubbles: true, detail: 1 }));
    });
    await nextFrame();
    await nextFrame();
    await act(async () => {
      scroller.dispatchEvent(new dom.window.Event("scroll"));
      await new Promise((resolve) => dom.window.requestAnimationFrame(() => resolve(null)));
    });
    await nextFrame();
    expect(scroller.scrollTop).toBeLessThan(beforeTop);
    const landedTick0 = document.querySelector<HTMLButtonElement>('.acpmux-minimap__tick[data-tick="0"]')!;
    expect(landedTick0.dataset.tone).toBe("current");
  } finally {
    await act(async () => root.unmount());
  }
});

test("clicking an unloaded steer tick that disappears when loaded clears pending jump cleanly", async () => {
  const { PromptHeads } = await import("../src/agent-session/acpmux/promptHeads");
  const sessionId = "rail-withdrawn-steer-jump";
  const tailRows: AcpmuxRow[] = [
    { ...row("user-500", "user", "Latest prompt"), promptId: "p-500" },
    row("a-500", "assistant", "Latest answer.\n\n".repeat(12)),
    { ...row("s-500", "turnSummary"), status: "completed", durationMs: 1_000 },
  ];
  const earlier = PromptHeads.of([{ seq: 310, at: 310, text: "withdrawn ghost steer", promptId: "p-ghost" }]);
  const root = createRoot(document.getElementById("root")!);
  let currentRows = tailRows;
  let currentEarlier = earlier;
  const render = () =>
    act(async () =>
      root.render(
        <VirtualTranscript
          rows={turnView(currentRows, new Set())}
          earlier={currentEarlier}
          loadThrough={async () => {
            // Loading the page revealed `steer_withdrawn`, removing the ghost tick with no held row.
            currentEarlier = PromptHeads.EMPTY;
            await render();
            return true;
          }}
          sessionId={sessionId}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
  try {
    await render();
    await nextFrame();
    await nextFrame();
    const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
    const beforeTop = scroller.scrollTop;
    const tick0 = document.querySelector<HTMLButtonElement>('.acpmux-minimap__tick[data-tick="0"]')!;
    await act(async () => {
      tick0.dispatchEvent(new dom.window.MouseEvent("click", { bubbles: true, detail: 1 }));
    });
    await nextFrame();
    await nextFrame();
    // Ghost tick is gone, and a later render prepending an unrelated row sharing the old seq/promptId
    // does not jump up to it (stays scrolled near Latest prompt instead of jumping to scrollTop ~0).
    expect(document.querySelectorAll(".acpmux-minimap__tick")).toHaveLength(1);
    currentRows = [
      { ...row("user-310", "user", "unrelated later row"), promptId: "p-ghost" },
      row("a-310", "assistant", "Unrelated answer.\n\n".repeat(12)),
      ...tailRows,
    ];
    await render();
    await nextFrame();
    await nextFrame();
    expect(scroller.scrollTop).toBeGreaterThanOrEqual(beforeTop);
    const ticksAfter = [...document.querySelectorAll<HTMLButtonElement>(".acpmux-minimap__tick")];
    expect(ticksAfter[0]!.dataset.tone).not.toBe("current");
  } finally {
    await act(async () => root.unmount());
  }
});

test("clicking an unloaded steer tick clears pending jump when loadThrough resolves before commit", async () => {
  const { PromptHeads } = await import("../src/agent-session/acpmux/promptHeads");
  const sessionId = "rail-withdrawn-steer-resolve-before-commit";
  const tailRows: AcpmuxRow[] = [
    { ...row("user-500", "user", "Latest prompt"), promptId: "p-500" },
    row("a-500", "assistant", "Latest answer.\n\n".repeat(12)),
    { ...row("s-500", "turnSummary"), status: "completed", durationMs: 1_000 },
  ];
  const earlier = PromptHeads.of([{ seq: 310, at: 310, text: "withdrawn ghost steer", promptId: "p-ghost" }]);
  const root = createRoot(document.getElementById("root")!);
  let currentRows = tailRows;
  let currentEarlier = earlier;
  const render = () =>
    act(async () =>
      root.render(
        <VirtualTranscript
          rows={turnView(currentRows, new Set())}
          earlier={currentEarlier}
          loadThrough={async () => true}
          sessionId={sessionId}
          onToggleActivity={() => {}}
          expanded={new Set()}
        />,
      ),
    );
  try {
    await render();
    await nextFrame();
    await nextFrame();
    const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
    const beforeTop = scroller.scrollTop;
    const tick0 = document.querySelector<HTMLButtonElement>('.acpmux-minimap__tick[data-tick="0"]')!;
    // `loadThrough` resolves immediately before `currentEarlier` updates; then the commit removes the ghost tick.
    await act(async () => {
      tick0.dispatchEvent(new dom.window.MouseEvent("click", { bubbles: true, detail: 1 }));
    });
    currentEarlier = PromptHeads.EMPTY;
    await render();
    await nextFrame();
    expect(document.querySelectorAll(".acpmux-minimap__tick")).toHaveLength(1);
    currentRows = [
      { ...row("user-310", "user", "unrelated later row"), promptId: "p-ghost" },
      row("a-310", "assistant", "Unrelated answer.\n\n".repeat(12)),
      ...tailRows,
    ];
    await render();
    await nextFrame();
    await nextFrame();
    expect(scroller.scrollTop).toBeGreaterThanOrEqual(beforeTop);
    const ticksAfter = [...document.querySelectorAll<HTMLButtonElement>(".acpmux-minimap__tick")];
    expect(ticksAfter[0]!.dataset.tone).not.toBe("current");
  } finally {
    await act(async () => root.unmount());
  }
});
