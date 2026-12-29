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
    setHidden,
    visibilityListeners: () => visibilityListeners,
  };
}

describe("Webviews Runtime Perf Wave 10Z", () => {
  test(
    "connectWebSocket hibernates handshake timeout while hidden and times out immediately on restore past deadline",
    async () => {
      const env = createDomEnv(true);
      const origDateNow = Date.now;
      const origSetTimeout = globalThis.setTimeout;
      let fakeNow = 10_000;
      let armedTimers = 0;
      Date.now = () => fakeNow;
      globalThis.setTimeout = ((...args: Parameters<typeof setTimeout>) => {
        armedTimers += 1;
        return origSetTimeout(...args);
      }) as typeof setTimeout;
      try {
        const { connectWebSocket } = await importWithDom(() => import("../src/protocol/adapters/websocket"));
        let closed = false;
        const fakeSocket = {
          readyState: 0,
          binaryType: "",
          send() {},
          close() {
            closed = true;
          },
          addEventListener() {},
        };

        let settled = false;
        let errorMessage = "";
        const promise = connectWebSocket({
          url: "ws://example.test:9000",
          token: "tok",
          timeoutMs: 250,
          createSocket: () => fakeSocket,
        }).then(
          () => {
            settled = true;
          },
          (err: Error) => {
            settled = true;
            errorMessage = err.message;
          },
        );

        // Zero timers armed while hidden, and listener subscribed
        expect(armedTimers).toBe(0);
        expect(env.visibilityListeners()).toBeGreaterThan(0);
        expect(settled).toBe(false);

        // Advancing wall clock past deadline and restoring visibility rejects immediately & unsubscribes
        fakeNow += 500;
        env.setHidden(false);
        await promise;
        expect(settled).toBe(true);
        expect(closed).toBe(true);
        expect(errorMessage).toBe("closed locally");
        expect(env.visibilityListeners()).toBe(0);
      } finally {
        globalThis.setTimeout = origSetTimeout;
        Date.now = origDateNow;
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "fetchScrollAnchor hibernates timeout while hidden and cleans up visibility listener on completion",
    async () => {
      const env = createDomEnv(true);
      const origDateNow = Date.now;
      const origSetTimeout = globalThis.setTimeout;
      let fakeNow = 20_000;
      let armedTimers = 0;
      Date.now = () => fakeNow;
      globalThis.setTimeout = ((...args: Parameters<typeof setTimeout>) => {
        armedTimers += 1;
        return origSetTimeout(...args);
      }) as typeof setTimeout;
      try {
        const w = env.dom.window as unknown as {
          cmuxAcpmuxActions?: Record<string, (params: unknown) => Promise<unknown>>;
        };
        w.cmuxAcpmuxActions = {
          "chat.scrollAnchor.get": () => new Promise(() => {}),
        };
        const { fetchScrollAnchor } = await importWithDom(
          () => import("../src/agent-session/acpmux/pane/scrollAnchorHost"),
        );

        let settled = false;
        const promise = fetchScrollAnchor("sess-1").then((val) => {
          settled = true;
          return val;
        });

        expect(armedTimers).toBe(0);
        expect(env.visibilityListeners()).toBeGreaterThan(0);
        expect(settled).toBe(false);

        fakeNow += 1_000;
        env.setHidden(false);
        const result = await promise;
        expect(settled).toBe(true);
        expect(result).toBeUndefined();
        expect(env.visibilityListeners()).toBe(0);
      } finally {
        globalThis.setTimeout = origSetTimeout;
        Date.now = origDateNow;
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "draftAttachmentsStore hibernates connect wait while hidden and resolves on visibility restore past deadline",
    async () => {
      const env = createDomEnv(true);
      const origDateNow = Date.now;
      const origSetTimeout = globalThis.setTimeout;
      let fakeNow = 30_000;
      let armedTimers = 0;
      Date.now = () => fakeNow;
      globalThis.setTimeout = ((...args: Parameters<typeof setTimeout>) => {
        armedTimers += 1;
        return origSetTimeout(...args);
      }) as typeof setTimeout;
      try {
        const { draftAttachmentsStore } = await importWithDom(
          () => import("../src/agent-session/acpmux/composer/draftAttachmentsStore"),
        );
        let actionsUnsubscribed = false;
        const stored = [
          { id: "a1", kind: "pasted" as const, name: "note.txt", mimeType: "text/plain", size: 1, text: "x" },
        ];
        const store = draftAttachmentsStore(
          () => ({}),
          {
            read: async () => stored,
            write: async (_sid, items) => ({ held: items }),
          },
          {
            actionsChanged: () => () => {
              actionsUnsubscribed = true;
            },
            connectWaitMs: 300,
          },
        );

        let settled = false;
        const promise = store.read("sess-2").then((items) => {
          settled = true;
          return items;
        });
        await Promise.resolve();
        await Promise.resolve();

        expect(armedTimers).toBe(0);
        expect(env.visibilityListeners()).toBeGreaterThan(0);
        expect(settled).toBe(false);

        fakeNow += 500;
        env.setHidden(false);
        const items = await promise;
        expect(settled).toBe(true);
        expect(items).toEqual(stored);
        expect(actionsUnsubscribed).toBe(true);
        expect(env.visibilityListeners()).toBe(0);
      } finally {
        globalThis.setTimeout = origSetTimeout;
        Date.now = origDateNow;
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "cloudV2GitHub, waitingSubagents, keepCountOf, moveMachineRow, hostSettings, and cloud cost preserve exact behavior",
    async () => {
      const env = createDomEnv(false);
      try {
        const { cloudV2PickerOf } = await importWithDom(() => import("../src/agent-session/acpmux/cloudV2GitHub"));
        const { waitingSubagents } = await importWithDom(
          () => import("../src/agent-session/acpmux/summary/subagentStatusListModel"),
        );
        const { keepCountOf } = await importWithDom(() => import("../src/agent-session/acpmux/keep-count/keepCount"));
        const { moveMachineRow } = await importWithDom(() => import("../src/agent-session/acpmux/header/chatRows"));
        const { settingArms, switchFor } = await importWithDom(() => import("../src/experiments/hostSettings"));
        const { costLine } = await importWithDom(() => import("../src/pages/cloud/cost"));

        // cloudV2PickerOf
        const picker = cloudV2PickerOf({
          _meta: {
            "cmux.cloud": {
              githubPicker: {
                accounts: [{ host: "github.com", user: "demo", active: true }, null],
                carried: true,
                repos: [{ full_name: "demo/app", private: false, default_branch: "main" }],
                truncated: false,
                pending: true,
              },
            },
          },
        });
        expect(picker?.accounts).toHaveLength(1);
        expect(picker?.pending).toBe(true);

        // waitingSubagents
        type ViewsArg = NonNullable<Parameters<typeof waitingSubagents>[1]>;
        const waiting = waitingSubagents(new Set(["call-2"]), {
          s1: [{ id: "r1", items: [{ tool: { id: "call-1" } }] }] as unknown as ViewsArg[string],
          s2: [{ id: "r2", items: [{ tool: { id: "call-2" } }] }] as unknown as ViewsArg[string],
        });
        expect([...waiting]).toEqual(["s2"]);

        // keepCountOf
        expect(
          keepCountOf({
            plan: "pro",
            kept: 2,
            slots: 5,
            hoursUsed: 10,
            hours: 100,
            window: "month",
            hoursLow: false,
            next: { do: "keeps", after: 3 },
          })?.next,
        ).toEqual({ do: "keeps", after: 3 });
        expect(
          keepCountOf({
            plan: "pro",
            kept: 2,
            slots: 5,
            hoursUsed: 10,
            hours: 100,
            window: "month",
            hoursLow: false,
            next: { do: "keeps", after: 3 },
            extra: 1,
          }),
        ).toBeUndefined();

        // moveMachineRow
        const t = ((k: string) => k) as Parameters<typeof moveMachineRow>[2];
        const row = moveMachineRow(
          {
            move: true,
            bringBack: true,
            targets: [
              { id: "m1", label: "Box 1", kind: "cloud" },
              { id: "m2", label: "Skipped", kind: "cloud", reason: "offline" },
            ],
          },
          { moveTo: () => {}, bringBack: () => {} },
          t,
          [{ key: "auto", label: "Auto", onSelect: () => {} }],
        );
        expect(row?.children?.map((c) => c.key)).toEqual(["machine:m1", "bringBack", "auto"]);
        expect(row?.children?.[2]?.separatorBefore).toBe(true);

        // hostSettings
        expect(switchFor("subagent-tray-fold-head")).toBe("composerHatGroups");
        expect(switchFor("__unknown__")).toBeUndefined();
        expect(
          settingArms(
            (name) => name === "jumpUp",
            () => false,
          ),
        ).toEqual({ "jump-up": "on" });

        // cloud cost
        const line = costLine(
          {
            id: "m1",
            status: "running",
            hourly_rate_usd: 0.5,
            running_since: 0,
          } as unknown as Parameters<typeof costLine>[0],
          (2 * 60 + 15) * 60_000,
          (k) => k,
          "en-US",
        );
        expect(line).toBeDefined();
      } finally {
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );
});
