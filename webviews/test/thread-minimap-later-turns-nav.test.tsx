// Previous/Next Turn (Ctrl+Opt+Up/Down) and Previous/Next Bookmarked Prompt must bound their
// transcript-position scan to held turns `[all.heldStart, all.laterStart)` so unloaded `later`
// turns (`index === -1`, `tops(-1) === undefined` -> 0) do not overwrite `reading = all.length - 1`.
// Also verifies `endScrub` closes the PreviewCard when a scrub ends outside the rail.
import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { PromptHeads } from "../src/agent-session/acpmux/promptHeads";
import { teardownDom } from "./support/domTeardown";
import { railFrame as drawRailTicks } from "./support/railFrame";

(globalThis as { cmuxExperiments?: Record<string, string> }).cmuxExperiments = { "thread-minimap-layout": "compact" };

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
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const offsets = new WeakMap<object, number>();
Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", { configurable: true, get: () => 600 });
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 1040 });
Object.defineProperty(dom.window.HTMLElement.prototype, "scrollTop", {
  configurable: true,
  get(this: object) {
    return offsets.get(this) ?? 0;
  },
  set(this: object, value: number) {
    offsets.set(this, value);
  },
});
const jumps: number[] = [];
dom.window.HTMLElement.prototype.scrollTo = function (this: HTMLElement, options?: ScrollToOptions | number) {
  const top = typeof options === "number" ? 0 : (options?.top ?? 0);
  jumps.push(top);
  this.scrollTop = top;
} as typeof HTMLElement.prototype.scrollTo;

const { act, createElement } = await import("react");
const { createRoot } = await import("react-dom/client");
const { ThreadMinimap } = await import("../src/agent-session/acpmux/threadMinimap/ThreadMinimap");
const { setBookmarkTransport } = await import("../src/agent-session/acpmux/threadMinimap/bookmarks");

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

const framesAfterScroll = async () => {
  for (let frames = 0; frames < 2; frames++)
    await new Promise((resolve) => dom.window.requestAnimationFrame(() => resolve(null)));
};
const railFrame = async () => {
  await drawRailTicks();
  await act(async () => {
    await framesAfterScroll();
  });
};

const row = (id: string, kind: string, text?: string, seq?: number): AcpmuxRow => ({
  id,
  kind,
  text,
  version: 1,
  at: 1,
  ...(seq !== undefined ? { seq } : {}),
});

test("Previous/Next Turn and Bookmarked Prompt navigate correctly when unloaded later turns exist", async () => {
  const storedBookmarks = new Set<number>([60]);
  setBookmarkTransport({
    get: async () => ({ bookmarks: [...storedBookmarks] }),
    set: async (_sid, seq, bookmarked) => {
      if (bookmarked) storedBookmarks.add(seq);
      else storedBookmarks.delete(seq);
      return { bookmarks: [...storedBookmarks] };
    },
  });

  const scrollerEl = dom.window.document.createElement("div");
  scrollerEl.className = "acpmux-scroll";
  dom.window.document.body.append(scrollerEl);
  const scroller = { current: scrollerEl };

  const earlier = PromptHeads.of([
    { seq: 10, text: "Earlier 1", at: 1 },
    { seq: 20, text: "Earlier 2", at: 2 },
  ]);
  const heldRows: AcpmuxRow[] = [
    row("user-30", "user", "Held 1", 30),
    row("a-31", "assistant", "Reply 1", 31),
    row("user-40", "user", "Held 2", 40),
    row("a-41", "assistant", "Reply 2", 41),
    row("user-50", "user", "Held 3", 50),
    row("a-51", "assistant", "Reply 3", 51),
  ];
  const later = PromptHeads.of([
    { seq: 60, text: "Later 1", at: 6 },
    { seq: 70, text: "Later 2", at: 7 },
  ]);
  // Row tops: held user prompts at indices 0 -> 0px, 2 -> 500px, 4 -> 1000px.
  const layout = {
    tops: new Float64Array([0, 200, 500, 700, 1000, 1200]),
    heights: new Float64Array([200, 200, 200, 200, 200, 200]),
    totalHeight: 1800,
  };
  const loadedSeqs: number[] = [];
  const loadThrough = async (seq: number) => {
    loadedSeqs.push(seq);
    return true;
  };
  const movedTo: string[] = [];
  const mover = {
    toRow: (id: string) => {
      movedTo.push(id);
      return true;
    },
    stop: () => {},
  };

  const host = dom.window.document.createElement("div");
  dom.window.document.body.append(host);
  const root = createRoot(host);
  try {
    jumps.length = 0;
    scrollerEl.scrollTop = 0;
    await act(async () => {
      root.render(
        createElement(ThreadMinimap, {
          rows: heldRows,
          layout,
          scrollTop: 0,
          scrolls: true,
          earlier,
          later,
          loadThrough,
          mover,
          sessionId: "s-later",
          scroller,
          viewportHeight: 600,
          width: 1040,
        }),
      );
    });
    await railFrame();

    // At top (Held 1, seq 30): Next Turn must jump to Held 2 (user-40), NOT be a dead no-op!
    await act(async () => {
      dom.window.dispatchEvent(new dom.window.Event("cmux-acpmux-nextTurn"));
    });
    expect(movedTo).toEqual(["user-40"]);
    expect(loadedSeqs).toEqual([]);

    // Reset back to Held 1 (clear pending step via wheel event) and press Previous Turn:
    // must jump to Earlier 2 (seq 20), NOT Later 1 at the bottom of the chat!
    scrollerEl.scrollTop = 0;
    await act(async () => {
      scrollerEl.dispatchEvent(new dom.window.Event("wheel"));
      dom.window.dispatchEvent(new dom.window.Event("cmux-acpmux-previousTurn"));
    });
    expect(loadedSeqs).toEqual([20]);

    // Move viewport to Held 3 (seq 50, top = 1000) and press Next Turn -> loads Later 1 (seq 60).
    scrollerEl.scrollTop = 1000;
    await act(async () => {
      scrollerEl.dispatchEvent(new dom.window.Event("wheel"));
      dom.window.dispatchEvent(new dom.window.Event("cmux-acpmux-nextTurn"));
    });
    expect(loadedSeqs).toEqual([20, 60]);

    // From Held 1 (top = 0), Next Bookmarked Prompt must reach bookmarked Later 1 (seq 60).
    scrollerEl.scrollTop = 0;
    await act(async () => {
      scrollerEl.dispatchEvent(new dom.window.Event("wheel"));
      dom.window.dispatchEvent(new dom.window.Event("cmux-acpmux-nextBookmarkedPrompt"));
    });
    expect(loadedSeqs).toEqual([20, 60, 60]);
  } finally {
    await act(async () => {
      root.unmount();
    });
    host.remove();
    scrollerEl.remove();
  }
});

test("releasing a minimap scrub outside the rail closes the PreviewCard instead of leaving it stuck open", async () => {
  const prevMatchMedia = dom.window.matchMedia;
  dom.window.matchMedia = ((query: string) => ({
    matches: query.includes("reduced-motion"),
    media: query,
    onchange: null,
    addListener: () => {},
    removeListener: () => {},
    addEventListener: () => {},
    removeEventListener: () => {},
    dispatchEvent: () => false,
  })) as typeof dom.window.matchMedia;
  const scrollerEl = dom.window.document.createElement("div");
  scrollerEl.className = "acpmux-scroll";
  dom.window.document.body.append(scrollerEl);
  const scroller = { current: scrollerEl };
  const rows: AcpmuxRow[] = Array.from({ length: 6 }, (_, i) => [
    row(`u-${i}`, "user", `Prompt ${i}`, i * 2 + 1),
    row(`a-${i}`, "assistant", `Answer ${i}`, i * 2 + 2),
  ]).flat();
  const layout = {
    tops: new Float64Array(rows.map((_, i) => i * 200)),
    heights: new Float64Array(rows.map(() => 200)),
    totalHeight: 2400,
  };
  const host = dom.window.document.createElement("div");
  dom.window.document.body.append(host);
  const root = createRoot(host);
  try {
    await act(async () => {
      root.render(
        createElement(ThreadMinimap, {
          rows,
          layout,
          scrollTop: 0,
          scrolls: true,
          sessionId: "s-scrub",
          scroller,
          viewportHeight: 600,
          width: 1040,
        }),
      );
    });
    await railFrame();

    const rail = host.querySelector<HTMLElement>(".acpmux-minimap__rail")!;
    const list = host.querySelector<HTMLElement>(".acpmux-minimap__list")!;
    const firstTick = host.querySelector<HTMLElement>('[data-tick="0"]')!;
    expect(rail).not.toBeNull();
    expect(firstTick).not.toBeNull();

    // Hover a tick so PreviewCard opens.
    const card = () => dom.window.document.querySelector(".acpmux-minimap__card");
    await act(async () => {
      firstTick.dispatchEvent(new dom.window.MouseEvent("pointerover", { bubbles: true, clientX: 10, clientY: 10 }));
    });
    await railFrame();
    expect(card()).not.toBeNull();

    // Start scrubbing on tick 0, drag past SCRUB_SLOP, leave the rail, then release pointer outside.
    await act(async () => {
      firstTick.dispatchEvent(
        new dom.window.MouseEvent("pointerdown", { bubbles: true, button: 0, buttons: 1, clientX: 10, clientY: 10 }),
      );
      list.dispatchEvent(
        new dom.window.MouseEvent("pointermove", { bubbles: true, button: 0, buttons: 1, clientX: 10, clientY: 40 }),
      );
      // Pointer leaves the rail while dragging: card stays open during the scrub.
      rail.dispatchEvent(new dom.window.MouseEvent("pointerout", { bubbles: true, relatedTarget: scrollerEl }));
    });
    expect(card()).not.toBeNull();

    // Release outside the rail: PreviewCard must dismiss cleanly.
    await act(async () => {
      dom.window.dispatchEvent(
        new dom.window.MouseEvent("pointerup", { bubbles: true, button: 0, buttons: 0, clientX: 500, clientY: 40 }),
      );
    });
    await railFrame();
    expect(card()).toBeNull();
  } finally {
    dom.window.matchMedia = prevMatchMedia;
    await act(async () => {
      root.unmount();
    });
    host.remove();
    scrollerEl.remove();
  }
});
