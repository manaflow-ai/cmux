// Verifies runtime perf improvements in PR #2j:
// - turnRenderCache.putMarkdownParse estimates bytes in O(1) with zero JSON.stringify
// - subsessions.nameFields and presetApproval.keyOf avoid JSON.stringify
// - recentWallpapers memoizes localStorage JSON.parse and skips redundant setItem writes
// - reportPinch and createGlassHost register passive resize/scroll listeners
import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { TurnRenderCache, type CachedMarkdownParse } from "../src/agent-session/acpmux/conversation/turnRenderCache";
import { PresetApprovalFold } from "../src/agent-session/acpmux/conversation/presetApproval";
import { readRecentWallpapers, writeRecentWallpapers } from "../src/pages/settings/recentWallpapers";
import { reportPinch } from "../src/agent-session/acpmux/session-info/native/pinch";
import { SubsessionStore } from "../src/agent-session/acpmux/subagents/subsessions";
import { createGlassHost } from "../src/glass-host/index";

describe("PR #2j: zero-JSON hot paths, memoized storage, and passive resize/viewport listeners", () => {
  test("TurnRenderCache.putMarkdownParse runs zero JSON.stringify calls", () => {
    const stored = new Map<
      string,
      { key: string; schema: string; kind: "md" | "row"; usedAt: number; bytes: number; payload: unknown }
    >();
    const cache = new TurnRenderCache({
      backend: {
        async getMany(keys) {
          return keys.map((k) => stored.get(k)).filter((r): r is NonNullable<typeof r> => r !== undefined);
        },
        async putMany(records) {
          for (const rec of records) stored.set(rec.key, rec);
        },
        async prune() {},
      },
    });
    const parsed: CachedMarkdownParse = {
      closed: [{ key: "b0", block: { type: "paragraph", text: "Hello world".repeat(100) } }],
      closedEnd: 1100,
      tail: [{ key: "t0", block: { type: "code", lang: "ts", code: "const x = 1;".repeat(20) } }],
      closedFences: 0,
      fenceOpen: false,
    };
    let stringifyCalls = 0;
    const realStringify = JSON.stringify;
    JSON.stringify = ((...args: Parameters<typeof JSON.stringify>) => {
      stringifyCalls += 1;
      return realStringify(...args);
    }) as typeof JSON.stringify;
    try {
      cache.putMarkdownParse("Hello world".repeat(100), 1000, parsed);
      expect(cache.getMarkdownParse("Hello world".repeat(100), 1000)).toBe(parsed);
      expect(cache.l1ByteSize).toBeGreaterThan(3000);
    } finally {
      JSON.stringify = realStringify;
    }
    expect(stringifyCalls).toBe(0);
  });

  test("TurnRenderCache hydration clamps negative or NaN closedEnd to positive finite bytes", async () => {
    const badText = "corrupt closedEnd turn";
    const { markdownCacheKey } = await import("../src/agent-session/acpmux/conversation/turnRenderCache");
    const key = markdownCacheKey(badText, undefined);
    const cache = new TurnRenderCache({
      backend: {
        async getMany() {
          return [
            {
              key,
              schema: "v1",
              kind: "md",
              usedAt: 1,
              bytes: 0,
              payload: { closed: [], closedEnd: Number.NaN, tail: [], closedFences: 0, fenceOpen: false },
            },
          ];
        },
        async putMany() {},
        async prune() {},
      },
    });
    const hydrated = await cache.hydrateRows(
      [{ id: "r0", kind: "assistant", version: 1, text: badText }],
      700,
      1,
      "look",
    );
    expect(hydrated).toBe(1);
    expect(Number.isFinite(cache.l1ByteSize)).toBe(true);
    expect(cache.l1ByteSize).toBeGreaterThan(0);
  });

  test("SubsessionStore.set and PresetApprovalFold run zero JSON.stringify calls", () => {
    let stringifyCalls = 0;
    const realStringify = JSON.stringify;
    JSON.stringify = ((...args: Parameters<typeof JSON.stringify>) => {
      stringifyCalls += 1;
      return realStringify(...args);
    }) as typeof JSON.stringify;
    try {
      const store = new SubsessionStore();
      const entries = [
        {
          sessionId: "child-1",
          name: "Worker",
          harness: "claude",
          startedBy: "parent-1",
          formerNames: ["OldWorker"],
        },
        {
          sessionId: "child-2",
          name: "Reviewer",
          harness: "codex",
          startedBy: "parent-1",
        },
      ];
      store.set(entries);
      // Re-apply identical list to verify nameFields stability without JSON.stringify.
      store.set(entries.map((e) => ({ ...e })));
      expect(store.find("Worker")).toBe("child-1");

      // Injective nameFields: formerNames ["a","b"] vs ["a,b"] vs ["a\x1fb"] vs [] must update name index.
      store.set([{ sessionId: "edge-1", name: "Edge", harness: "claude", formerNames: ["a", "b"] }]);
      expect(store.find("a")).toBe("edge-1");
      store.set([{ sessionId: "edge-1", name: "Edge", harness: "claude", formerNames: ["a,b"] }]);
      expect(store.find("a")).toBeUndefined();
      expect(store.find("a,b")).toBe("edge-1");
      store.set([{ sessionId: "edge-1", name: "Edge", harness: "claude", formerNames: ["a\x1fb"] }]);
      expect(store.find("a\x1fb")).toBe("edge-1");
      store.set([{ sessionId: "edge-1", name: "Edge", harness: "claude", formerNames: [] }]);
      expect(store.find("a\x1fb")).toBeUndefined();

      const fold = new PresetApprovalFold();
      const first = fold.request(1, 100, { preset: "a:b", digest: "c", harness: "claude", policy: "ask" });
      const second = fold.request(2, 200, { preset: "a", digest: "b:c", harness: "claude", policy: "ask" });
      const decided = fold.decide(3, { preset: "a:b", digest: "c", outcome: "approved" });
      // Length-prefixed keys must distinguish ("a:b","c") from ("a","b:c").
      expect(first.cards.length).toBe(1);
      expect(second.cards.length).toBe(1);
      expect(decided.cards.length).toBe(1);
      expect(decided.cards[0]!.outcome).toBe("approved");
      expect(decided.cards[0]!.ask.preset).toBe("a:b");
    } finally {
      JSON.stringify = realStringify;
    }
    expect(stringifyCalls).toBe(0);
  });

  test("recentWallpapers memoizes JSON.parse reads and skips redundant localStorage writes", () => {
    const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "https://cmux.test/" });
    const scope = globalThis as Record<string, unknown>;
    const prevWindow = scope.window;
    scope.window = dom.window;
    let setCalls = 0;
    const realSetItem = dom.window.Storage.prototype.setItem;
    dom.window.Storage.prototype.setItem = function (k: string, v: string) {
      setCalls += 1;
      return realSetItem.call(this, k, v);
    };
    let parseCalls = 0;
    const realParse = JSON.parse;
    JSON.parse = ((...args: Parameters<typeof JSON.parse>) => {
      parseCalls += 1;
      return realParse(...args);
    }) as typeof JSON.parse;
    try {
      writeRecentWallpapers(["paper-a", "paper-b"]);
      writeRecentWallpapers(["paper-a", "paper-b"]);
      expect(setCalls).toBe(1);
      expect(readRecentWallpapers()).toEqual(["paper-a", "paper-b"]);
      expect(readRecentWallpapers()).toEqual(["paper-a", "paper-b"]);
      expect(parseCalls).toBe(0);

      // External localStorage.clear() must not be masked by stale module cache on same-list write.
      dom.window.localStorage.clear();
      writeRecentWallpapers(["paper-a", "paper-b"]);
      expect(setCalls).toBe(2);
      expect(dom.window.localStorage.getItem("cmux.settings.recentWallpapers")).toBe(
        JSON.stringify(["paper-a", "paper-b"]),
      );

      // writeRecentWallpapers caches the sanitized list so readRecentWallpapers filters non-pictures.
      writeRecentWallpapers(["none", "paper-x", "folder:/tmp", "desktop"]);
      expect(readRecentWallpapers()).toEqual(["paper-x"]);

      realSetItem.call(dom.window.localStorage, "cmux.settings.recentWallpapers", JSON.stringify(["paper-c"]));
      expect(readRecentWallpapers()).toEqual(["paper-c"]);
      expect(readRecentWallpapers()).toEqual(["paper-c"]);
      expect(parseCalls).toBe(1);
    } finally {
      JSON.parse = realParse;
      dom.window.Storage.prototype.setItem = realSetItem;
      scope.window = prevWindow;
      dom.window.close();
    }
  });

  test("reportPinch and createGlassHost register passive resize listeners", () => {
    const dom = new JSDOM("<!doctype html><html><body><div id=box></div></body></html>", {
      url: "https://cmux.test/",
      pretendToBeVisual: true,
    });
    const { window } = dom;
    const viewportListeners: { type: string; passive: boolean }[] = [];
    const fakeViewport = {
      scale: 1,
      offsetLeft: 0,
      offsetTop: 0,
      addEventListener(type: string, _fn: EventListener, opts?: AddEventListenerOptions) {
        viewportListeners.push({ type, passive: Boolean(opts?.passive) });
      },
      removeEventListener() {},
    };
    Object.defineProperty(window, "visualViewport", { configurable: true, value: fakeViewport });
    const stopPinch = reportPinch(window as unknown as Window, () => {});
    expect(viewportListeners).toEqual([
      { type: "resize", passive: true },
      { type: "scroll", passive: true },
    ]);
    stopPinch();

    let hostResizePassive: boolean | undefined;
    const realAdd = window.addEventListener.bind(window);
    window.addEventListener = ((type: string, listener: EventListenerOrEventListenerObject, opts?: unknown) => {
      if (type === "resize" && typeof opts === "object" && opts !== null && "passive" in opts) {
        hostResizePassive = Boolean((opts as AddEventListenerOptions).passive);
      }
      return realAdd(type, listener, opts as AddEventListenerOptions);
    }) as typeof window.addEventListener;
    const host = createGlassHost({
      view: window as unknown as Window & typeof globalThis,
      transport: async () => {},
    });
    const el = window.document.getElementById("box")!;
    const surface = host.attach(el, { level: "popover" });
    expect(hostResizePassive).toBe(true);
    surface.close();
    host.destroy();
    dom.window.close();
  });
});
