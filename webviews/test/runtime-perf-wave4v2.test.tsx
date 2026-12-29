// l10n-allow-file: unit test fixtures, not shipped UI.
import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const DOM_KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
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
  "__cmuxStrings",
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

function createFakeTimers(startNow = 10_000, opts?: { freezePerfNow?: boolean }) {
  let now = startNow;
  let nextId = 1;
  const active = new Map<number, { fn: () => void; at: number; delay: number }>();
  const origSetTimeout = globalThis.setTimeout;
  const origClearTimeout = globalThis.clearTimeout;
  const origDateNow = Date.now;
  const origPerfNow = performance.now.bind(performance);

  Date.now = () => now;
  performance.now = () => (opts?.freezePerfNow ? startNow : now);
  const fakeSet = ((fn: () => void, ms = 0) => {
    const id = nextId++;
    active.set(id, { fn, at: now + Math.max(0, ms), delay: ms });
    return id as unknown as ReturnType<typeof setTimeout>;
  }) as typeof globalThis.setTimeout;
  const fakeClear = ((id?: ReturnType<typeof setTimeout>) => {
    if (id !== undefined) active.delete(id as unknown as number);
  }) as typeof globalThis.clearTimeout;

  globalThis.setTimeout = fakeSet;
  globalThis.clearTimeout = fakeClear;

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

  const fireEarliestEarly = (earlyByMs = 1) => {
    let nextEntry: [number, { fn: () => void; at: number; delay: number }] | undefined;
    for (const entry of active.entries()) {
      if (!nextEntry || entry[1].at < nextEntry[1].at) nextEntry = entry;
    }
    if (!nextEntry) return;
    now = Math.max(now, nextEntry[1].at - earlyByMs);
    active.delete(nextEntry[0]);
    nextEntry[1].fn();
  };

  return {
    active,
    advance,
    fireEarliestEarly,
    restore: () => {
      globalThis.setTimeout = origSetTimeout;
      globalThis.clearTimeout = origClearTimeout;
      Date.now = origDateNow;
      performance.now = origPerfNow;
    },
  };
}

describe("Webviews Runtime Perf Wave 4V-2", () => {
  test(
    "ChatGPTDeviceForm hibernates 1s expiry countdown timer while hidden and snaps on wake",
    async () => {
      const env = createDomEnv(true);
      const timers = createFakeTimers(50_000);
      const root = createRoot(env.container);
      try {
        const { ChatGPTDeviceForm } = await importWithDom(
          () => import("../src/pages/settings/components/ChatGPTDevicePanel"),
        );
        const { SettingsContext } = await importWithDom(() => import("../src/pages/settings/context"));
        const baseModels = {
          deviceProvider: "chatgpt",
          deviceTarget: undefined,
          chatgptDevice: {
            phase: "waiting",
            userCode: "ABCD-1234",
            verificationURL: "https://example.com/device",
            expiresAt: 110,
          },
          personal: { connections: [] },
        };
        const fakeStore = { copy: async () => {} };
        await act(async () => {
          root.render(
            <SettingsContext.Provider value={{ store: fakeStore as never, router: {} as never }}>
              <ChatGPTDeviceForm
                models={baseModels as never}
                signIn="chatgpt"
                busy={false}
                run={async () => true}
                onClose={() => {}}
                onCancel={() => {}}
                error={null}
              />
            </SettingsContext.Provider>,
          );
        });
        expect(timers.active.size).toBe(0);
        expect(env.visibilityListenerCount()).toBe(1);

        timers.advance(10_000);
        await act(async () => {
          env.setHidden(false);
        });
        expect(env.container.querySelector("[data-chatgpt-device-remaining]")?.textContent).toBe("0:50");
        expect(timers.active.size).toBe(1);

        await act(async () => {
          env.setHidden(true);
        });
        expect(timers.active.size).toBe(0);

        await act(async () => {
          root.unmount();
        });
        expect(env.visibilityListenerCount()).toBe(0);
      } finally {
        await act(async () => {
          root.unmount();
        });
        timers.restore();
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "ChatGPTDeviceForm hibernates connected successDisplayMs auto-close timer while hidden",
    async () => {
      const env = createDomEnv(true);
      const timers = createFakeTimers(55_000);
      const root = createRoot(env.container);
      try {
        const { ChatGPTDeviceForm } = await importWithDom(
          () => import("../src/pages/settings/components/ChatGPTDevicePanel"),
        );
        const { SettingsContext } = await importWithDom(() => import("../src/pages/settings/context"));
        const fakeStore = { copy: async () => {} };
        let closed = 0;
        const waitingModels = {
          deviceProvider: "chatgpt",
          deviceTarget: undefined,
          chatgptDevice: {
            phase: "waiting",
            userCode: "ABCD-1234",
            verificationURL: "https://example.com/device",
            expiresAt: 120,
          },
          personal: { connections: [] },
        };
        const connectedModels = {
          deviceProvider: "chatgpt",
          deviceTarget: undefined,
          chatgptDevice: {
            phase: "connected",
            id: "conn-1",
          },
          personal: { connections: [] },
        };

        await act(async () => {
          root.render(
            <SettingsContext.Provider value={{ store: fakeStore as never, router: {} as never }}>
              <ChatGPTDeviceForm
                models={waitingModels as never}
                signIn="chatgpt"
                busy={false}
                run={async () => true}
                onClose={() => {
                  closed += 1;
                }}
                onCancel={() => {}}
                error={null}
              />
            </SettingsContext.Provider>,
          );
        });
        // Transition to connected while still parked -> auto-close timer hibernates (0 active timers).
        await act(async () => {
          root.render(
            <SettingsContext.Provider value={{ store: fakeStore as never, router: {} as never }}>
              <ChatGPTDeviceForm
                models={connectedModels as never}
                signIn="chatgpt"
                busy={false}
                run={async () => true}
                onClose={() => {
                  closed += 1;
                }}
                onCancel={() => {}}
                error={null}
              />
            </SettingsContext.Provider>,
          );
        });
        expect(closed).toBe(0);
        expect(timers.active.size).toBe(0);
        expect(env.visibilityListenerCount()).toBe(1);

        // Wake after 500ms -> arms single timer for remaining 1000ms.
        timers.advance(500);
        await act(async () => {
          env.setHidden(false);
        });
        expect(closed).toBe(0);
        expect(timers.active.size).toBe(1);
        expect([...timers.active.values()][0]!.delay).toBe(1_000);

        // Hide again -> clears timer; advance past deadline -> wake fires onClose once and detaches.
        await act(async () => {
          env.setHidden(true);
        });
        expect(timers.active.size).toBe(0);
        timers.advance(1_000);
        await act(async () => {
          env.setHidden(false);
        });
        expect(closed).toBe(1);
        expect(timers.active.size).toBe(0);
        expect(env.visibilityListenerCount()).toBe(0);
      } finally {
        await act(async () => {
          root.unmount();
        });
        timers.restore();
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "useSettledItems coalesces N->1 timers, handles staggered items + 1ms early wake, and preserves allShown zero-alloc identity",
    async () => {
      const env = createDomEnv(true);
      const timers = createFakeTimers(10_000);
      const root = createRoot(env.container);
      try {
        const { useSettledItems } = await importWithDom(() => import("../src/agent-session/acpmux/afterDelay"));
        const idOf = (item: string) => item;
        const results: Array<readonly string[]> = [];
        function Probe({ items }: { items: readonly string[] }) {
          const settled = useSettledItems(items, idOf, "chat-1", 200);
          results.push(settled);
          return <span data-settled={settled.join(",")} />;
        }

        const initial = ["item-a"];
        await act(async () => {
          root.render(<Probe items={initial} />);
        });
        // Wave 4F fast path: when all items are shown, exact input reference is returned.
        expect(results.at(-1)).toBe(initial);

        // Add 3 transient items while hidden -> 0 timers armed while parked.
        const batch1 = ["item-a", "item-b", "item-c", "item-d"];
        await act(async () => {
          root.render(<Probe items={batch1} />);
        });
        expect(timers.active.size).toBe(0);
        expect(env.container.querySelector("span")?.getAttribute("data-settled")).toBe("item-a");
        expect(results.at(-1)).not.toBe(batch1);

        // Stagger a 4th transient item 80ms later, then wake up -> still ONLY 1 coalesced timer!
        timers.advance(80);
        const batch2 = ["item-a", "item-b", "item-c", "item-d", "item-e"];
        await act(async () => {
          root.render(<Probe items={batch2} />);
        });
        await act(async () => {
          env.setHidden(false);
        });
        expect(timers.active.size).toBe(1);
        expect([...timers.active.values()][0]!.delay).toBe(120);

        // 1ms early wake re-arms cleanly for 1ms without prematurely settling.
        await act(async () => {
          timers.fireEarliestEarly(1);
        });
        expect(env.container.querySelector("span")?.getAttribute("data-settled")).toBe("item-a");
        expect(timers.active.size).toBe(1);
        expect([...timers.active.values()][0]!.delay).toBe(1);

        // Advance 1ms -> batch1 settles together in one addMany update; 1 timer armed for item-e (80ms left).
        await act(async () => {
          timers.advance(1);
        });
        expect(env.container.querySelector("span")?.getAttribute("data-settled")).toBe("item-a,item-b,item-c,item-d");
        expect(timers.active.size).toBe(1);
        expect([...timers.active.values()][0]!.delay).toBe(80);

        // Advance 80ms -> all items settled -> Wave 4F allShown fast path returns exact `batch2` reference!
        await act(async () => {
          timers.advance(80);
        });
        expect(env.container.querySelector("span")?.getAttribute("data-settled")).toBe(
          "item-a,item-b,item-c,item-d,item-e",
        );
        expect(results.at(-1)).toBe(batch2);
        expect(timers.active.size).toBe(0);
        expect(env.visibilityListenerCount()).toBe(0);
      } finally {
        await act(async () => {
          root.unmount();
        });
        timers.restore();
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "useListKeptLayouts hibernates persistHeights and hydrateRows timers while hidden",
    async () => {
      const env = createDomEnv(true);
      const timers = createFakeTimers(60_000);
      const root = createRoot(env.container);
      const { turnRenderCache } = await importWithDom(
        () => import("../src/agent-session/acpmux/conversation/turnRenderCache"),
      );
      const origHydrate = turnRenderCache.hydrateRows;
      let hydrateCalls = 0;
      turnRenderCache.hydrateRows = (() => {
        hydrateCalls += 1;
        return Promise.resolve(0);
      }) as typeof turnRenderCache.hydrateRows;
      try {
        const { useListKeptLayouts } = await importWithDom(
          () => import("../src/agent-session/acpmux/list/useListKeptLayouts"),
        );
        let persisted = 0;
        const estimator = {
          record: () => {},
          persistHeights: () => {
            persisted += 1;
          },
          isPartial: () => true,
        };
        const estimate = { total: 0, offsets: [], heights: [] };
        const rows = [{ id: "r1", kind: "user" }];
        function Probe({ width }: { width: number }) {
          useListKeptLayouts(
            estimator as never,
            {
              rows: rows as never,
              width,
              estimate: estimate as never,
              sessionId: "chat-1",
              look: "default" as never,
              attachments: "inline" as never,
              registry: {} as never,
              view: "default" as never,
            } as never,
          );
          return null;
        }

        // Initial render at width 600: hydrateRows runs immediately; partial persistHeights hibernates while hidden.
        await act(async () => {
          root.render(<Probe width={600} />);
        });
        expect(hydrateCalls).toBe(1);
        expect(persisted).toBe(0);
        expect(timers.active.size).toBe(0);

        // Resize width to 720 while hidden -> BOTH persistHeights and hydrateRows debounce timers hibernate (0 active).
        await act(async () => {
          root.render(<Probe width={720} />);
        });
        expect(hydrateCalls).toBe(1);
        expect(persisted).toBe(0);
        expect(timers.active.size).toBe(0);

        // Wake after 150ms -> arms both debounce timers for remaining 200ms.
        timers.advance(150);
        await act(async () => {
          env.setHidden(false);
        });
        expect(hydrateCalls).toBe(1);
        expect(persisted).toBe(0);
        const settleTimers = [...timers.active.values()].filter((t) => t.delay > 0);
        expect(settleTimers.map((t) => t.delay)).toEqual([200, 200]);

        // Re-hide -> cancels both debounce timers.
        await act(async () => {
          env.setHidden(true);
        });
        expect(timers.active.size).toBe(0);

        // Advance past 350ms while hidden, then wake -> both flush immediately.
        timers.advance(250);
        await act(async () => {
          env.setHidden(false);
        });
        expect(persisted).toBe(1);
        expect(hydrateCalls).toBe(2);
        expect([...timers.active.values()].filter((t) => t.delay > 0)).toHaveLength(0);

        await act(async () => {
          root.unmount();
        });
        expect(timers.active.size).toBe(0);
        expect(env.visibilityListenerCount()).toBe(0);
      } finally {
        await act(async () => {
          root.unmount();
        });
        turnRenderCache.hydrateRows = origHydrate;
        timers.restore();
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "useListKeptLayouts scheduleVisiblePerfTimeout completes cleanly under fake timers with frozen performance.now()",
    async () => {
      const env = createDomEnv(false);
      const timers = createFakeTimers(70_000, { freezePerfNow: true });
      const root = createRoot(env.container);
      try {
        const { useListKeptLayouts } = await importWithDom(
          () => import("../src/agent-session/acpmux/list/useListKeptLayouts"),
        );
        let persisted = 0;
        const estimator = {
          record: () => {},
          persistHeights: () => {
            persisted += 1;
          },
          isPartial: () => true,
        };
        const estimate = { total: 0, offsets: [], heights: [] };
        function Probe({ width }: { width: number }) {
          useListKeptLayouts(
            estimator as never,
            {
              rows: [],
              width,
              estimate: estimate as never,
              sessionId: "chat-2",
              look: "default" as never,
              attachments: "inline" as never,
              registry: {} as never,
              view: "default" as never,
            } as never,
          );
          return null;
        }

        await act(async () => {
          root.render(<Probe width={640} />);
        });
        expect(persisted).toBe(0);
        const settleTimers = [...timers.active.values()].filter((t) => t.delay > 0);
        expect(settleTimers.map((t) => t.delay)).toEqual([350]);

        // Advance setTimeout by 350ms while performance.now() remains frozen at 70_000 -> must fire once without looping.
        await act(async () => {
          timers.advance(350);
        });
        expect(persisted).toBe(1);
        expect(timers.active.size).toBe(0);
      } finally {
        await act(async () => {
          root.unmount();
        });
        timers.restore();
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );
});
