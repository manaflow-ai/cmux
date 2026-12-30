import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement } from "react";
import { createRoot } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const [
  { inlineParts },
  { sentPageMatches },
  { PaneLoadingMark },
  { samePanelProps },
  { Stabilizer },
  { draftMessage, keepSubagentDraft, resetSubagentDraftsForTests, wakeIntoSubagentDrafts, wakeSubagentDrafts },
  { playTrayExit, sameWords, settleTrayExit },
  { boundedRankRequest, PALETTE_RANK_V2, rankPalette },
  { distinctSwatches },
  { CONFIG_ROW, pickerRows },
] = await importWithDom(() =>
  Promise.all([
    import("../src/agent-session/acpmux/conversation/inlineThoughts"),
    import("../src/agent-session/acpmux/conversation/sentPageMatches"),
    import("../src/agent-session/acpmux/PaneLoadingMark"),
    import("../src/agent-session/acpmux/session-info/samePanelProps"),
    import("../src/agent-session/acpmux/stableProps"),
    import("../src/agent-session/acpmux/subagents/subagentDrafts"),
    import("../src/agent-session/acpmux/subagents/trayMotionModel"),
    import("../src/pages/home-channels/paletteRank"),
    import("../src/pages/settings/accentChoices"),
    import("../src/pages/settings/themePickerModel"),
  ]),
);

function saveGlobals(keys: readonly string[]): Array<readonly [string, boolean, unknown]> {
  const scope = globalThis as Record<string, unknown>;
  return keys.map((key) => [key, Object.prototype.hasOwnProperty.call(scope, key), scope[key]] as const);
}

const hex = (digits: string) => `#${digits}`;

let activeDom: JSDOM | null = null;
afterEach(() => {
  resetSubagentDraftsForTests();
  activeDom?.window.close();
  activeDom = null;
});

function makeDom() {
  const dom = new JSDOM("<!doctype html><html><body><div id='root'></div></body></html>", { url: "http://localhost/" });
  activeDom = dom;
  return dom;
}

describe("stableProps and samePanelProps zero-allocation structural equality", () => {
  test("Stabilizer preserves references on equal objects and skips __proto__ keys", () => {
    const stabilizer = new Stabilizer();
    const first = stabilizer.run({
      label: "ok",
      nested: { a: 1, b: "two" },
      onClick: () => "v1",
    });
    const second = stabilizer.run({
      label: "ok",
      nested: { a: 1, b: "two" },
      onClick: () => "v2",
    });
    expect(second).toBe(first);
    expect((first.onClick as () => string)()).toBe("v2");

    const parsed = JSON.parse('{"__proto__":{"polluted":true},"safe":42}');
    const cleaned = stabilizer.run(parsed);
    expect(cleaned.safe).toBe(42);
    expect(({} as Record<string, unknown>).polluted).toBeUndefined();
  });

  test("samePanelProps compares nested arrays, objects, and elements without Object.keys churn", () => {
    const shared = [1, 2];
    const elA = createElement("div", { id: "s1", items: shared });
    const elB = createElement("div", { id: "s1", items: shared });
    const elC = createElement("div", { id: "s1", items: [1, 3] });
    expect(
      samePanelProps(
        { section: elA, presence: { list: [1, 2], open: true } },
        { section: elB, presence: { list: [1, 2], open: true } },
      ),
    ).toBe(true);
    expect(
      samePanelProps(
        { section: elA, presence: { list: [1, 2], open: true } },
        { section: elC, presence: { list: [1, 2], open: true } },
      ),
    ).toBe(false);
    expect(samePanelProps({ presence: { a: 1 } }, { presence: { a: 1, b: 2 } })).toBe(false);
  });
});

describe("trayMotionModel rAF cancellation and PaneLoadingMark parked-tab deferral", () => {
  test("playTrayExit cancels queued startOnFirstFrames rAF when settled early", async () => {
    const dom = makeDom();
    const doc = dom.window.document;
    const win = dom.window as unknown as Window & typeof globalThis;

    let nextId = 1;
    const queued = new Map<number, FrameRequestCallback>();
    const cancelled: number[] = [];
    win.requestAnimationFrame = (cb) => {
      const id = nextId++;
      queued.set(id, cb);
      return id;
    };
    win.cancelAnimationFrame = (id) => {
      cancelled.push(id);
      queued.delete(id);
    };

    const host = doc.createElement("div");
    const card = doc.createElement("div");
    card.id = "card-1";
    card.style.animationName = "acpmux-tray-leave";
    card.style.animationDuration = "0.2s";
    host.append(card);
    doc.body.append(host);

    Object.defineProperty(card, "offsetParent", { configurable: true, get: () => host });
    Object.defineProperty(card, "offsetHeight", { configurable: true, get: () => 40 });
    card.getBoundingClientRect = () => ({
      width: 200,
      height: 40,
      top: 0,
      left: 0,
      right: 200,
      bottom: 40,
      x: 0,
      y: 0,
      toJSON: () => ({}),
    });
    host.getBoundingClientRect = () => ({
      width: 200,
      height: 100,
      top: 0,
      left: 0,
      right: 200,
      bottom: 100,
      x: 0,
      y: 0,
      toJSON: () => ({}),
    });
    (card as unknown as { animate: () => unknown }).animate = () => ({});
    (dom.window.HTMLElement.prototype as unknown as { getAnimations?: () => unknown[] }).getAnimations = () => [];

    const saved = saveGlobals(["HTMLElement"]);
    (globalThis as Record<string, unknown>).HTMLElement = dom.window.HTMLElement;
    try {
      playTrayExit(card);
      expect(queued.size).toBe(1);
      settleTrayExit(host);
      expect(cancelled.length).toBe(1);
      expect(queued.size).toBe(0);
      expect(sameWords("9 subagents · 13 commands", "10 subagents · 14 commands")).toBe(true);
      expect(sameWords("9 subagents", "9 commands")).toBe(false);
    } finally {
      activeDom = null;
      await teardownDom(saved, { window: dom.window });
    }
  });

  test("PaneLoadingMark defers loading timer while page is hidden and arms on reveal", async () => {
    const dom = makeDom();
    const saved = saveGlobals(["document", "window", "setTimeout", "clearTimeout", "IS_REACT_ACT_ENVIRONMENT"]);

    (globalThis as Record<string, unknown>).document = dom.window.document;
    (globalThis as Record<string, unknown>).window = dom.window;
    (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;

    let hidden = true;
    Object.defineProperty(dom.window.document, "visibilityState", {
      configurable: true,
      get: () => (hidden ? "hidden" : "visible"),
    });
    Object.defineProperty(dom.window.document, "hidden", { configurable: true, get: () => hidden });

    let nextTimer = 1;
    const timers = new Map<number, () => void>();
    const cleared: number[] = [];
    (globalThis as Record<string, unknown>).setTimeout = (fn: () => void) => {
      const id = nextTimer++;
      timers.set(id, fn);
      return id;
    };
    (globalThis as Record<string, unknown>).clearTimeout = (id: number) => {
      cleared.push(id);
      timers.delete(id);
    };

    const container = dom.window.document.getElementById("root")!;
    const root = createRoot(container);
    try {
      await act(async () => {
        root.render(<PaneLoadingMark label="Loading" />);
      });
      // Hidden on mount -> no timer armed!
      expect(timers.size).toBe(0);

      // Reveal -> timer armed
      await act(async () => {
        hidden = false;
        dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
      });
      expect(timers.size).toBe(1);

      // Hide before timer fires -> timer cancelled
      await act(async () => {
        hidden = true;
        dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
      });
      expect(timers.size).toBe(0);
      expect(cleared.length).toBeGreaterThanOrEqual(1);

      await act(async () => {
        root.unmount();
      });
    } finally {
      activeDom = null;
      await teardownDom(saved, { window: dom.window });
    }
  });
});

describe("subagentDrafts, sentPageMatches, themePickerModel, accentChoices, inlineThoughts, paletteRank", () => {
  test("subagentDrafts fast-paths draftMessage and guards __proto__ on wakeIntoSubagentDrafts", () => {
    expect(draftMessage({ text: "  hello world  ", attachments: [] })).toBe("hello world");
    keepSubagentDraft("c1\u0000sub1", { text: "keep me", attachments: [] }, 1000);
    const woken = wakeSubagentDrafts("c1", 2000);
    expect(woken?.["c1\u0000sub1"]).toEqual({ text: "keep me", at: 1000 });

    const payload = JSON.parse('{"__proto__":{"text":"bad","at":9999},"c1\\u0000sub2":{"text":"good","at":5000}}');
    wakeIntoSubagentDrafts(payload, 6000);
    const after = wakeSubagentDrafts("c1", 6000);
    expect(after?.["c1\u0000sub2"]).toEqual({ text: "good", at: 5000 });
    expect(({} as Record<string, unknown>).text).toBeUndefined();
  });

  test("sentPageMatches deduplicates shared payload hits and returns sorted indices", () => {
    const itemA = { kind: "tool", tool: { id: "t1", title: "send batch", status: "completed" } } as never;
    const itemB = { kind: "tool", tool: { id: "t2", title: "needle-call", status: "completed" } } as never;
    const entries = [
      { type: "send", item: itemA, send: { target: "alice", text: "shared hello" } },
      { type: "send", item: itemA, send: { target: "bob", text: "shared hello" } },
      { type: "send", item: itemB, send: { target: "carol", text: "other" } },
    ] as never;
    expect(sentPageMatches(entries, { toolId: "t2", needle: "" })).toEqual([2]);
    expect(sentPageMatches(entries, { needle: "hello" })).toEqual([0]);
    expect(sentPageMatches(entries, { needle: "needle-call" })).toEqual([2]);
  });

  test("themePickerModel trims query once and preserves starred + all order", () => {
    const rows = pickerRows({
      names: ["Rose Pine", "Nord", "Dracula"],
      query: "  ",
      nullChoice: true,
      favorites: ["Nord", "Missing", "Nord", "Dracula"],
    });
    expect(rows[0]).toBe(CONFIG_ROW);
    expect(rows.slice(1, 3)).toEqual(["\u0001starred:Nord", "\u0001starred:Dracula"]);
    expect(rows.slice(3)).toEqual(["Rose Pine", "Nord", "Dracula"]);

    const filtered = pickerRows({
      names: ["Rose Pine", "Nord", "Dracula"],
      query: "  nord ",
      nullChoice: true,
      favorites: ["Nord", "Dracula"],
    });
    expect(filtered).toEqual(["\u0001starred:Nord", "Nord"]);
  });

  test("accentChoices distinctSwatches drops theme alias when it matches a named accent", () => {
    const same = hex("3366cc");
    const other = hex("cc3333");
    const choices = [
      { value: "theme", label: "Theme", art: false, swatch: same },
      { value: "blue", label: "Blue", art: false, swatch: same },
      { value: "red", label: "Red", art: false, swatch: other },
    ];
    expect(distinctSwatches(choices, "blue").map((c) => c.value)).toEqual(["blue", "red"]);
    expect(distinctSwatches(choices, "theme").map((c) => c.value)).toEqual(["theme", "blue", "red"]);
  });

  test("inlineThoughts parses reasoning blocks and trims leading blank lines in one pass", () => {
    const parts = inlineParts("<think>\nstep 1\n</think>\n\n\n  const x = 1;");
    expect(parts).toEqual([
      { thought: true, text: "step 1" },
      { thought: false, text: "  const x = 1;" },
    ]);
  });

  test("paletteRank boundedRankRequest returns original request when nothing clips", async () => {
    const req = {
      query: "hello",
      entries: [
        { title: "Alpha", sectionIndex: 0 },
        { title: "Beta", keywords: ["one", "two"], sectionIndex: 1 },
      ],
    };
    expect(boundedRankRequest(req, PALETTE_RANK_V2)).toBe(req);

    const longReq = {
      query: "q",
      entries: [{ title: "a".repeat(2000), sectionIndex: 0 }],
    };
    const clipped = boundedRankRequest(longReq, PALETTE_RANK_V2);
    expect(clipped).not.toBe(longReq);
    expect(clipped.entries[0]!.title.length).toBe(PALETTE_RANK_V2.titleBytes);

    const ranked = await rankPalette(req, async () => ({
      sections: [{ sectionIndex: 0, rows: [{ index: 0, score: 10, highlights: [0] }] }],
      strictMatches: 1,
    }));
    expect(ranked.sections.length).toBe(1);
  });
});
