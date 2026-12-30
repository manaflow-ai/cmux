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

describe("Webviews Runtime Perf Wave 7Z — parked-tab timer hibernation", () => {
  test(
    "clientWaiter hibernates finite timeout while hidden and detaches on connected or expiry",
    async () => {
      const env = createDomEnv(true);
      const timers = createFakeTimers(10_000);
      try {
        const { clientWaiter } = await importWithDom(() => import("../src/agent-session/acpmux/lostPrompt"));
        const waiter = clientWaiter<{ id: number }>();
        const prev = { id: 1 };

        const p1 = waiter.next(prev, 2_000);
        expect(timers.active.size).toBe(0);
        expect(env.visibilityListenerCount()).toBe(1);

        timers.advance(600);
        env.setHidden(false);
        expect(timers.active.size).toBe(1);
        expect([...timers.active.values()][0]!.delay).toBe(1_400);

        timers.advance(1_400);
        expect(await p1).toBeUndefined();
        expect(env.visibilityListenerCount()).toBe(0);

        // Connecting while hidden detaches listener immediately.
        env.setHidden(true);
        const p2 = waiter.next(prev, 2_000);
        expect(env.visibilityListenerCount()).toBe(1);
        const nextClient = { id: 2 };
        waiter.connected(nextClient);
        expect(await p2).toBe(nextClient);
        expect(env.visibilityListenerCount()).toBe(0);
      } finally {
        timers.restore();
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "ChatRowsHost.open and SessionListHost.open hibernate answerMs timers while hidden and clean up",
    async () => {
      const env = createDomEnv(true);
      const timers = createFakeTimers(20_000);
      try {
        const { ChatRowsHost, CHAT_ROWS_LATE } = await importWithDom(
          () => import("../src/agent-session/acpmux/rows/host"),
        );
        const { SessionListHost, SESSION_LIST_LATE } = await importWithDom(
          () => import("../src/agent-session/acpmux/session-list/host"),
        );

        const rowsHost = new ChatRowsHost(() => new Promise(() => {}));
        rowsHost.answerMs = 250;
        const pRows = rowsHost.open("chat-1");
        expect(timers.active.size).toBe(0);
        expect(env.visibilityListenerCount()).toBe(1);

        timers.advance(100);
        env.setHidden(false);
        expect(timers.active.size).toBe(1);
        expect([...timers.active.values()][0]!.delay).toBe(150);

        timers.advance(150);
        expect(await pRows).toEqual({ fallen: CHAT_ROWS_LATE });
        expect(env.visibilityListenerCount()).toBe(0);

        env.setHidden(true);
        const listHost = new SessionListHost(() => new Promise(() => {}));
        listHost.answerMs = 300;
        const pList = listHost.open("all");
        expect(timers.active.size).toBe(0);
        expect(env.visibilityListenerCount()).toBe(1);

        timers.advance(100);
        env.setHidden(false);
        expect(timers.active.size).toBe(1);
        expect([...timers.active.values()][0]!.delay).toBe(200);

        timers.advance(200);
        expect(await pList).toEqual({ fallen: SESSION_LIST_LATE });
        expect(env.visibilityListenerCount()).toBe(0);
        listHost.dispose();
      } finally {
        timers.restore();
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "RequestBudget.retryLater hibernates default realTimers retry while hidden and cleans up on reset",
    async () => {
      const env = createDomEnv(true);
      const timers = createFakeTimers(30_000);
      try {
        const { RequestBudget } = await importWithDom(() => import("../src/agent-session/acpmux/requestBudget"));
        const budget = new RequestBudget(4);
        let sent = 0;
        budget.retryLater(
          "r1",
          () => {
            sent += 1;
          },
          1_000,
        );

        expect(timers.active.size).toBe(0);
        expect(env.visibilityListenerCount()).toBe(1);

        timers.advance(300);
        env.setHidden(false);
        expect(timers.active.size).toBe(1);
        expect([...timers.active.values()][0]!.delay).toBe(700);

        timers.advance(700);
        expect(sent).toBe(1);
        expect(env.visibilityListenerCount()).toBe(0);

        // Reset while hidden cancels pending retry and detaches listener cleanly.
        env.setHidden(true);
        budget.retryLater(
          "r2",
          () => {
            sent += 1;
          },
          1_000,
        );
        expect(env.visibilityListenerCount()).toBe(1);
        expect(budget.reset()).toEqual(["r2"]);
        expect(env.visibilityListenerCount()).toBe(0);
      } finally {
        timers.restore();
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );
});

describe("Webviews Runtime Perf Wave 7Z — hot-path allocation & GC cuts", () => {
  test("mergeRanges fast-paths 0/1 ranges and merges overlapping ranges cleanly", async () => {
    const { mergeRanges } = await import("../src/pages/markdown/redecorate");
    expect(mergeRanges([])).toEqual([]);
    expect(mergeRanges([{ from: 2, to: 5 }])).toEqual([{ from: 2, to: 5 }]);
    expect(
      mergeRanges([
        { from: 10, to: 20 },
        { from: 0, to: 5 },
        { from: 4, to: 12 },
      ]),
    ).toEqual([{ from: 0, to: 20 }]);
  });

  test("bundleAssetURL validates segments and encodes once without intermediate map arrays", async () => {
    const { bundleAssetURL } = await import("../src/apps/scene/panelsClient");
    expect(bundleAssetURL("https://assets.example/", "icons/my%20logo.png")).toBe(
      "https://assets.example/icons/my%20logo.png",
    );
    expect(bundleAssetURL("https://assets.example/", "../secret.png")).toBeUndefined();
    expect(bundleAssetURL("https://assets.example/", "a/%2F/b.png")).toBeUndefined();
  });
});
