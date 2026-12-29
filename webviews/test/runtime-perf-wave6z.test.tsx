// l10n-allow-file: unit test fixtures, not shipped UI.
import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const DOM_KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "NodeFilter",
  "HTMLElement",
  "Element",
  "Event",
  "CustomEvent",
  "KeyboardEvent",
  "MutationObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
];

function saveGlobals(keys: readonly string[]): Array<[string, boolean, unknown]> {
  const scope = globalThis as Record<string, unknown>;
  return keys.map((key) => [key, key in scope, scope[key]]);
}

function createDomEnv(initialHidden: boolean) {
  const saved = saveGlobals(DOM_KEYS);
  const dom = new JSDOM("<!doctype html><html><body><div id=root></div></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  let hidden = initialHidden;
  Object.defineProperty(dom.window.document, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
  });
  Object.defineProperty(dom.window.document, "hidden", {
    configurable: true,
    get: () => hidden,
  });
  let visibilityListeners = 0;
  const origAdd = dom.window.document.addEventListener.bind(dom.window.document);
  const origRemove = dom.window.document.removeEventListener.bind(dom.window.document);
  dom.window.document.addEventListener = ((
    type: string,
    listener: EventListenerOrEventListenerObject,
    opts?: unknown,
  ) => {
    if (type === "visibilitychange") visibilityListeners += 1;
    return origAdd(type, listener, opts as AddEventListenerOptions);
  }) as typeof dom.window.document.addEventListener;
  dom.window.document.removeEventListener = ((
    type: string,
    listener: EventListenerOrEventListenerObject,
    opts?: unknown,
  ) => {
    if (type === "visibilitychange") visibilityListeners = Math.max(0, visibilityListeners - 1);
    return origRemove(type, listener, opts as AddEventListenerOptions);
  }) as typeof dom.window.document.removeEventListener;

  const w = dom.window as unknown as Record<string, unknown>;
  Object.assign(globalThis, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    NodeFilter: dom.window.NodeFilter,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Event: dom.window.Event,
    CustomEvent: dom.window.CustomEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    MutationObserver: dom.window.MutationObserver,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: w.requestAnimationFrame,
    cancelAnimationFrame: w.cancelAnimationFrame,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  const setHidden = (next: boolean) => {
    hidden = next;
    dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
  };
  return {
    dom,
    saved,
    container: dom.window.document.getElementById("root")!,
    setHidden,
    visibilityListenerCount: () => visibilityListeners,
  };
}

function createFakeTimers(startNow = 10_000) {
  let now = startNow;
  let nextId = 1;
  const active = new Map<number, { fn: () => void; at: number; delay: number }>();
  const origSetTimeout = globalThis.setTimeout;
  const origClearTimeout = globalThis.clearTimeout;
  const origDateNow = Date.now;

  Date.now = () => now;
  globalThis.setTimeout = ((fn: () => void, ms = 0) => {
    const id = nextId++;
    active.set(id, { fn, at: now + Math.max(0, ms), delay: ms });
    return id as unknown as ReturnType<typeof setTimeout>;
  }) as typeof globalThis.setTimeout;
  globalThis.clearTimeout = ((id?: ReturnType<typeof setTimeout>) => {
    if (id !== undefined) active.delete(id as unknown as number);
  }) as typeof globalThis.clearTimeout;

  const advance = (ms: number) => {
    const target = now + ms;
    while (true) {
      let nextEntry: [number, { fn: () => void; at: number; delay: number }] | undefined;
      for (const entry of active.entries()) {
        if (entry[1].at <= target && (!nextEntry || entry[1].at < nextEntry[1].at)) {
          nextEntry = entry;
        }
      }
      if (!nextEntry) break;
      now = nextEntry[1].at;
      active.delete(nextEntry[0]);
      nextEntry[1].fn();
    }
    now = target;
  };

  return {
    active,
    advance,
    restore: () => {
      globalThis.setTimeout = origSetTimeout;
      globalThis.clearTimeout = origClearTimeout;
      Date.now = origDateNow;
    },
  };
}

describe("Webviews Runtime Perf Wave 6Z — parked-tab timer hibernation", () => {
  test(
    "callWithin hibernates upload timeout while hidden and detaches on resolve, abort, or timeout",
    async () => {
      const env = createDomEnv(true);
      const timers = createFakeTimers(10_000);
      try {
        const { callWithin, UPLOAD_TIMED_OUT } = await importWithDom(
          () => import("../src/agent-session/acpmux/cloudUploads"),
        );
        const call = callWithin(() => new Promise(() => {}), 2_000);
        const pending = call("chat.upload.begin", {});

        expect(timers.active.size).toBe(0);
        expect(env.visibilityListenerCount()).toBe(1);

        timers.advance(500);
        env.setHidden(false);
        expect(timers.active.size).toBe(1);
        expect([...timers.active.values()][0]!.delay).toBe(1_500);

        timers.advance(1_500);
        await expect(pending).rejects.toThrow(UPLOAD_TIMED_OUT);
        expect(env.visibilityListenerCount()).toBe(0);

        // Resolving while hidden detaches listener immediately.
        env.setHidden(true);
        const okCall = callWithin(async () => ({ ok: true }), 2_000);
        expect(await okCall("chat.upload.begin", {})).toEqual({ ok: true });
        expect(env.visibilityListenerCount()).toBe(0);
      } finally {
        timers.restore();
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "videoShapeOf hibernates VIDEO_HEADER_WAIT_MS deadline while hidden and detaches on reveal timeout",
    async () => {
      const env = createDomEnv(true);
      const timers = createFakeTimers(20_000);
      try {
        const { videoShapeOf, VIDEO_HEADER_WAIT_MS } = await importWithDom(
          () => import("../src/agent-session/acpmux/composer/videoShape"),
        );
        const stalledBlob = {
          size: 32,
          slice: () => ({ arrayBuffer: () => new Promise<ArrayBuffer>(() => {}) }),
        } as unknown as Blob;

        const pending = videoShapeOf(stalledBlob);
        expect(timers.active.size).toBe(0);
        expect(env.visibilityListenerCount()).toBe(1);

        timers.advance(40);
        env.setHidden(false);
        expect(timers.active.size).toBe(1);
        expect([...timers.active.values()][0]!.delay).toBe(VIDEO_HEADER_WAIT_MS - 40);

        timers.advance(VIDEO_HEADER_WAIT_MS - 40);
        expect(await pending).toBeUndefined();
        expect(env.visibilityListenerCount()).toBe(0);
      } finally {
        timers.restore();
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "useSceneChildren hibernates departed node cleanup timer while hidden and cleans up on reveal",
    async () => {
      const env = createDomEnv(true);
      const timers = createFakeTimers(30_000);
      let root: { unmount: () => void } | undefined;
      try {
        const React = await import("react");
        const { act } = React;
        const { createRoot } = await import("react-dom/client");
        const { useSceneChildren, SCENE_LEAVE_MS } = await importWithDom(() => import("../src/apps/scene/sceneMotion"));

        const forgotten: string[] = [];
        const store = {
          getDeparted: (id: string) => (id === "b" ? { props: { transition: "opacity" } } : undefined),
          forgetDeparted: (id: string) => forgotten.push(id),
        } as never;

        let latest: Array<{ id: string; leaving: boolean }> = [];
        function Probe({ ids }: { ids: readonly string[] }) {
          latest = useSceneChildren(store, ids);
          return null;
        }

        const r = createRoot(env.container);
        root = r;
        await act(async () => {
          r.render(React.createElement(Probe, { ids: ["a", "b"] }));
        });
        expect(latest).toEqual([
          { id: "a", leaving: false },
          { id: "b", leaving: false },
        ]);

        await act(async () => {
          r.render(React.createElement(Probe, { ids: ["a"] }));
        });
        expect(latest).toEqual([
          { id: "a", leaving: false },
          { id: "b", leaving: true },
        ]);
        expect(timers.active.size).toBe(0);
        expect(env.visibilityListenerCount()).toBe(1);

        timers.advance(50);
        await act(async () => {
          env.setHidden(false);
        });
        expect(timers.active.size).toBe(1);
        expect([...timers.active.values()][0]!.delay).toBe(Math.max(0, SCENE_LEAVE_MS - 50));

        await act(async () => {
          timers.advance(SCENE_LEAVE_MS);
        });
        expect(forgotten).toEqual(["b"]);
        expect(latest).toEqual([{ id: "a", leaving: false }]);
        expect(env.visibilityListenerCount()).toBe(0);
      } finally {
        if (root) {
          const { act } = await import("react");
          await act(async () => {
            root!.unmount();
          });
        }
        timers.restore();
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );
});

describe("Webviews Runtime Perf Wave 6Z — hot-path allocation & GC cuts", () => {
  test("rowsReplaced detects disjoint pages without Set or map allocations", async () => {
    const { rowsReplaced } = await import("../src/agent-session/acpmux/conversation/newerReserve");
    const r = (id: string) => ({ id }) as never;
    expect(rowsReplaced([], [r("a")])).toBe(false);
    expect(rowsReplaced([r("a"), r("b")], [r("a"), r("c")])).toBe(false);
    expect(rowsReplaced([r("a"), r("b")], [r("x"), r("b")])).toBe(false);
    expect(rowsReplaced([r("a"), r("b")], [r("x"), r("a"), r("y")])).toBe(false);
    expect(rowsReplaced([r("a"), r("b")], [r("x"), r("y")])).toBe(true);
  });

  test("handoffStrings and formatHandoff build tables via precomputed entries and fast-path literal text", async () => {
    const { handoffStrings, formatHandoff } = await import("../src/agent-session/acpmux/handoff/strings");
    const table = handoffStrings(((key: string) => `L:${key}`) as never);
    expect(table.transcript).toBe("L:handoff.transcript");
    expect(table.failedReview).toBe("L:handoff.failedReview");
    expect(formatHandoff("plain text")).toBe("plain text");
    expect(formatHandoff("from %@ to %@", "A", "B")).toBe("from A to B");
  });

  test("subagentsIn and runningGroups scan rows and views directly without slice/Object.values churn", async () => {
    const { subagentsIn, runningGroups, SUBAGENTS } =
      await import("../src/agent-session/acpmux/subagents/subagentRows").then(async (m) => ({
        ...m,
        SUBAGENTS: (await import("../src/agent-session/acpmux/subagents/subagentFold")).SUBAGENTS,
      }));
    const rows = [
      { id: "u1", kind: "user", version: 1, at: 1 },
      {
        id: "g1",
        kind: SUBAGENTS,
        version: 1,
        at: 2,
        subagents: [{ id: "s1", state: "running", parent: null, startedAt: 2 }],
      },
    ] as never;
    const views = {
      s1: [
        {
          id: "g2",
          kind: SUBAGENTS,
          version: 1,
          at: 3,
          subagents: [{ id: "s2", state: "running", parent: "s1", startedAt: 3 }],
        },
      ],
    } as never;
    const found = subagentsIn(rows, views);
    expect(found.has("s1")).toBe(true);
    expect(found.has("s2")).toBe(true);
    expect(runningGroups(rows, views)).toEqual(["g1", "g2"]);
  });

  test("peekNativePosts and takeNativePosts return empty object cleanly without Object.fromEntries", async () => {
    const { peekNativePosts, takeNativePosts } = await import("../src/agent-session/acpmux/native");
    takeNativePosts();
    expect(peekNativePosts()).toEqual({});
    expect(takeNativePosts()).toEqual({});
  });
});
