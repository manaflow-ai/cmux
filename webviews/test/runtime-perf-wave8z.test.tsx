// l10n-allow-file: unit test fixtures, not shipped UI.
import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";
import { actTurn, until } from "./support/until";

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
    setHidden,
    visibilityListeners: () => visibilityListeners,
  };
}

function spyActiveTimers() {
  const origSet = globalThis.setTimeout;
  const origClear = globalThis.clearTimeout;
  const active = new Map<ReturnType<typeof setTimeout>, number>();
  globalThis.setTimeout = ((fn: (...args: unknown[]) => void, delay?: number, ...args: unknown[]) => {
    const ms = Number(delay ?? 0);
    let handle: ReturnType<typeof setTimeout>;
    handle = origSet(
      (...cbArgs: unknown[]) => {
        active.delete(handle);
        fn(...cbArgs);
      },
      delay,
      ...args,
    );
    active.set(handle, ms);
    return handle;
  }) as typeof setTimeout;
  globalThis.clearTimeout = ((id?: ReturnType<typeof setTimeout>) => {
    if (id !== undefined) active.delete(id);
    return origClear(id);
  }) as typeof clearTimeout;
  return {
    activeDelays: () => [...active.values()],
    restore() {
      globalThis.setTimeout = origSet;
      globalThis.clearTimeout = origClear;
    },
  };
}

describe("Webviews Runtime Perf Wave 8Z", () => {
  test(
    "catalog useRefreshOnPickerOpen hibernates 3s retry while hidden and fires on visibility restore",
    async () => {
      const env = createDomEnv(true);
      const origDateNow = Date.now;
      let fakeNow = 10_000;
      Date.now = () => fakeNow;
      const timers = spyActiveTimers();
      try {
        const React = await import("react");
        const { act } = React;
        const { createRoot } = await import("react-dom/client");
        const { QueryClientProvider, useQuery } = await import("@tanstack/react-query");
        const { createPaneQueryClient, useRefreshOnPickerOpen } = await importWithDom(
          () => import("../src/agent-session/acpmux/catalog"),
        );

        let fetchCount = 0;
        const client = createPaneQueryClient();
        const queryFn = async () => {
          fetchCount += 1;
          return [{ id: "alpha", label: "Alpha", models: [{ id: "default", label: "Default" }] }];
        };
        await client.prefetchQuery({ queryKey: ["acpmux", "harnesses", 1], queryFn, staleTime: 60_000 });
        fetchCount = 0;

        function PickerProbe({ open }: { open: boolean }) {
          useQuery({ queryKey: ["acpmux", "harnesses", 1], queryFn, staleTime: 60_000 });
          useRefreshOnPickerOpen(open);
          return null;
        }

        const container = env.dom.window.document.createElement("div");
        env.dom.window.document.body.appendChild(container);
        const root = createRoot(container);

        await act(async () => {
          root.render(
            React.createElement(QueryClientProvider, { client }, React.createElement(PickerProbe, { open: true })),
          );
        });
        await until(() => fetchCount === 1, actTurn);
        const initialFetches = fetchCount;
        expect(initialFetches).toBe(1);
        expect(env.visibilityListeners()).toBeGreaterThan(0);

        // While hidden, no 3s catalog retry timer is armed and advancing past 3s does NOT fire a retry
        fakeNow += 5_000;
        await actTurn();
        expect(timers.activeDelays().some((ms) => ms >= 1_000 && ms <= 5_000)).toBe(false);
        expect(fetchCount).toBe(initialFetches);

        // Restoring visibility past deadline immediately runs the deferred retry and unsubscribes
        await act(async () => {
          env.setHidden(false);
        });
        await until(() => fetchCount === initialFetches + 1 && client.isFetching() === 0, actTurn);
        expect(fetchCount).toBe(initialFetches + 1);
        await actTurn();

        await act(async () => {
          root.unmount();
        });
        client.clear();
        await actTurn();
        expect(env.visibilityListeners()).toBe(0);
      } finally {
        timers.restore();
        Date.now = origDateNow;
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "DaemonSocket upgrade deadline hibernates while hidden and rejects once visible past deadline",
    async () => {
      const env = createDomEnv(true);
      const origWebSocket = globalThis.WebSocket;
      const origDateNow = Date.now;
      let fakeNow = 20_000;
      Date.now = () => fakeNow;

      class StalledWebSocket extends EventTarget {
        static OPEN = 1;
        readyState = 0;
        closed = false;
        close() {
          this.closed = true;
        }
        send() {}
      }
      globalThis.WebSocket = StalledWebSocket as unknown as typeof WebSocket;
      const timers = spyActiveTimers();

      try {
        const { DaemonSocket } = await importWithDom(() => import("../src/pages/shared/daemonSocket"));

        let settled = false;
        let errorCode: string | undefined;
        const promise = DaemonSocket.connect("ws://example.test:9000", { origin: true }, 200).then(
          () => {
            settled = true;
          },
          (err: { code?: string }) => {
            settled = true;
            errorCode = err.code;
          },
        );

        await Promise.resolve();
        await Promise.resolve();
        expect(timers.activeDelays()).toEqual([]);
        expect(settled).toBe(false);

        fakeNow += 500;
        env.setHidden(false);
        await promise;
        expect(settled).toBe(true);
        expect(errorCode).toBe("unreachable");
        expect(env.visibilityListeners()).toBe(0);
      } finally {
        timers.restore();
        globalThis.WebSocket = origWebSocket;
        Date.now = origDateNow;
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "machineLoginApi request abort timer hibernates while hidden and aborts on visibility restore past deadline",
    async () => {
      const env = createDomEnv(true);
      const origFetch = globalThis.fetch;
      const origDateNow = Date.now;
      let fakeNow = 50_000;
      Date.now = () => fakeNow;

      let aborted = false;
      globalThis.fetch = ((_url: unknown, init?: RequestInit) =>
        new Promise((_resolve, reject) => {
          init?.signal?.addEventListener("abort", () => {
            aborted = true;
            reject(new Error("aborted"));
          });
        })) as unknown as typeof fetch;

      const timers = spyActiveTimers();

      try {
        const { machineLoginApi } = await importWithDom(() => import("../src/chief-web/machineLogin"));

        const caller = new AbortController();
        const req = machineLoginApi.status("run_12345", caller.signal).catch((err: unknown) => err);

        await Promise.resolve();
        await Promise.resolve();
        expect(timers.activeDelays()).toEqual([]);
        expect(aborted).toBe(false);

        fakeNow += 35_000;
        env.setHidden(false);
        const err = await req;
        expect(aborted).toBe(true);
        expect(err).toBeInstanceOf(Error);
        expect(env.visibilityListeners()).toBe(0);
      } finally {
        timers.restore();
        globalThis.fetch = origFetch;
        Date.now = origDateNow;
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "ChiefTranscript, cloudStartCarry, surge, sourceLink, and shikiLanguages preserve exact behavior",
    async () => {
      const env = createDomEnv(false);
      try {
        const { ChiefTranscript } = await importWithDom(() => import("../src/chief-web/transcript"));
        const { promptBeforeTyped } = await importWithDom(() => import("../src/agent-session/acpmux/cloudStartCarry"));
        const { shownSurge, seconds } = await importWithDom(() => import("../src/pages/cloud/surge"));
        const { sourceLink } = await importWithDom(() => import("../src/pages/apps/sourceLinkTarget"));
        const { fileLanguage } = await importWithDom(() => import("../src/agent-session/acpmux/shikiLanguages"));
        const { HarnessCatalogCache, unknownUntilFetched } = await importWithDom(
          () => import("../src/agent-session/acpmux/catalog"),
        );

        // ChiefTranscript
        const tr = new ChiefTranscript();
        let structuralCalls = 0;
        let rowACalls = 0;
        let rowBCalls = 0;
        const unsub = tr.subscribe(() => {
          structuralCalls += 1;
        });
        const unsubA = tr.subscribeRow("a", () => {
          rowACalls += 1;
        });
        const unsubB = tr.subscribeRow("b", () => {
          rowBCalls += 1;
        });
        const committed: never[] = [];
        const rowA1 = { id: "a", streaming: true } as unknown as Parameters<typeof tr.update>[1][number];
        const rowA2 = { id: "a", streaming: true } as unknown as Parameters<typeof tr.update>[1][number];
        const rowB1 = { id: "b", streaming: false } as unknown as Parameters<typeof tr.update>[1][number];
        tr.update(committed, [rowA1, rowB1]);
        expect(structuralCalls).toBe(1);
        expect(tr.snapshot().working).toBe(true);
        expect(rowACalls).toBe(1);
        expect(rowBCalls).toBe(1);
        // Token-only update: non-structural, notifies only row A
        tr.update(committed, [rowA2, rowB1]);
        expect(structuralCalls).toBe(1);
        expect(rowACalls).toBe(2);
        expect(rowBCalls).toBe(1);
        // Removal of row B notifies row B
        tr.update(committed, [rowA2]);
        expect(structuralCalls).toBe(2);
        expect(rowBCalls).toBe(2);
        unsub();
        unsubA();
        unsubB();

        // cloudStartCarry
        const chip1 = { id: "c1" } as unknown as Parameters<typeof promptBeforeTyped>[0]["attachments"][number];
        const chip2 = { id: "c2" } as unknown as Parameters<typeof promptBeforeTyped>[0]["attachments"][number];
        const split = promptBeforeTyped(
          { text: "hello\n\nfollow up", attachments: [chip1, chip2] },
          { text: "follow up", attachments: [chip2] },
        );
        expect(split?.prompt.text).toBe("hello");
        expect(split?.prompt.attachments).toEqual([chip1]);
        expect(
          promptBeforeTyped(
            { text: "hello\n\nfollow up", attachments: [chip1] },
            { text: "follow up", attachments: [chip2] },
          ),
        ).toBeUndefined();

        // surge
        const surge = {
          count: 2,
          ready: 1,
          starting: 1,
          failed: 0,
          drained: false,
          machines: ["m1", "m2"],
          started_at: 0,
        } as unknown as NonNullable<Parameters<typeof shownSurge>[0]>;
        expect(shownSurge(surge, [{ id: "m2" } as unknown as Parameters<typeof shownSurge>[1][number]])).toBe(surge);
        expect(
          shownSurge(surge, [{ id: "m9" } as unknown as Parameters<typeof shownSurge>[1][number]]),
        ).toBeUndefined();
        expect(seconds(65_000, "en-US")).toContain("1");

        // sourceLink
        expect(
          sourceLink({
            repository: "https://github.com/example/demo.git",
            commit: "abcdef123456",
            path: "apps/hello world",
          }),
        ).toEqual({
          text: "github.com/example/demo/apps/hello world @ abcdef1",
          href: "https://github.com/example/demo/tree/abcdef123456/apps/hello%20world",
        });
        expect(
          sourceLink({
            repository: "https://git.example.org/team/repo",
            commit: "abcdef123456",
            path: "sub/dir",
          }),
        ).toEqual({
          text: "git.example.org/team/repo/sub/dir @ abcdef1",
          href: "https://git.example.org/team/repo",
        });

        // shikiLanguages
        expect(fileLanguage("src/main.rs")).toBe("rust");
        expect(fileLanguage("Makefile")).toBe("make");
        expect(fileLanguage("Dockerfile")).toBe("dockerfile");
        expect(fileLanguage("foo.unknownext")).toBe("text");

        // HarnessCatalogCache + unknownUntilFetched
        const cache = new HarnessCatalogCache(() => undefined);
        const initial = [
          {
            id: "h1",
            label: "H1",
            models: [{ id: "m-real", label: "M Real" }],
          },
        ] as unknown as Parameters<typeof cache.merge>[0];
        cache.merge(initial, 100, cache.beginFetch());
        const placeholder = [
          {
            id: "h1",
            label: "H1",
            models: [{ id: "default", label: "Default" }],
          },
        ] as unknown as Parameters<typeof cache.merge>[0];
        const merged = cache.merge(placeholder, 200, cache.beginFetch());
        expect(merged[0]?.models[0]?.id).toBe("m-real");
        expect(unknownUntilFetched(initial)).toBe(initial);
      } finally {
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );
});
