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

describe("Webviews Runtime Perf Wave 11Z", () => {
  test(
    "PreviewIntent realTimers hibernates dwell timer while hidden and fires on visibility restore past deadline",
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
        const { PreviewIntent, PREVIEW_DWELL_MS } = await importWithDom(
          () => import("../src/pages/changelog/updatedPreview"),
        );
        const states: boolean[] = [];
        const intent = new PreviewIntent((open) => states.push(open));
        intent.page(true);

        expect(armedTimers).toBe(0);
        expect(env.visibilityListeners()).toBeGreaterThan(0);
        expect(states).toEqual([]);

        fakeNow += PREVIEW_DWELL_MS + 100;
        env.setHidden(false);
        expect(states).toEqual([true]);
        expect(env.visibilityListeners()).toBe(0);

        intent.dispose();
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
    "createUnsentDraftThrottle default timer hibernates while hidden and flushes on visibility restore past interval",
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
        const { createUnsentDraftThrottle } = await importWithDom(
          () => import("../src/agent-session/acpmux/unsentDraftThrottle"),
        );
        const sent: string[] = [];
        const throttle = createUnsentDraftThrottle({
          send: (text) => sent.push(text),
          intervalMs: 300,
          now: () => fakeNow,
        });

        // Leading edge sends immediately
        throttle.push("a");
        expect(sent).toEqual(["a"]);
        // Trailing edge while hidden arms 0 raw timers and subscribes to visibility
        fakeNow += 50;
        throttle.push("ab");
        expect(armedTimers).toBe(0);
        expect(env.visibilityListeners()).toBeGreaterThan(0);
        expect(sent).toEqual(["a"]);

        // Restoring visibility past interval immediately delivers trailing text and unsubscribes
        fakeNow += 500;
        env.setHidden(false);
        expect(sent).toEqual(["a", "ab"]);
        expect(env.visibilityListeners()).toBe(0);

        throttle.dispose();
      } finally {
        globalThis.setTimeout = origSetTimeout;
        Date.now = origDateNow;
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "modelCatalogHost loadModelCatalog hibernates fetch timeout while hidden and rejects once visible past deadline",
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
        const w = env.dom.window as unknown as {
          webkit?: { messageHandlers?: Record<string, { postMessage: () => void }> };
          cmuxAcpmuxActions?: Record<string, (params: unknown) => Promise<unknown>>;
        };
        w.webkit = { messageHandlers: { cmux: { postMessage: () => {} } } };
        w.cmuxAcpmuxActions = undefined;

        const { loadModelCatalog, resetModelCatalogForTests } = await importWithDom(
          () => import("../src/agent-session/acpmux/modelCatalogHost"),
        );
        resetModelCatalogForTests();

        let settled = false;
        const promise = loadModelCatalog(false).then(
          () => {
            settled = true;
          },
          () => {
            settled = true;
          },
        );

        expect(armedTimers).toBe(0);
        expect(env.visibilityListeners()).toBeGreaterThan(0);
        expect(settled).toBe(false);

        fakeNow += 20_000;
        env.setHidden(false);
        await promise;
        expect(settled).toBe(true);
        expect(env.visibilityListeners()).toBe(0);
        resetModelCatalogForTests();
      } finally {
        globalThis.setTimeout = origSetTimeout;
        Date.now = origDateNow;
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "workflowTranscript, usedRules, startedProject, runBlocks, and clockModel preserve exact behavior",
    async () => {
      const env = createDomEnv(false);
      try {
        const { workflowPaneId, workflowPaneRequest } = await importWithDom(
          () => import("../src/agent-session/acpmux/summary/workflowTranscript"),
        );
        const { usedRules } = await importWithDom(() => import("../src/agent-session/acpmux/chatSnapshot/usedRules"));
        const { isStartableProject, startedProjectChoices } = await importWithDom(
          () => import("../src/agent-session/acpmux/newtab/startedProject"),
        );
        const { homeToolGroup } = await importWithDom(() => import("../src/pages/home-channels/runBlocks"));
        const { clockTime, clockDate } = await importWithDom(
          () => import("../src/agent-session/acpmux/newtab/clockModel"),
        );

        // workflowTranscript
        const paneId = workflowPaneId({ sessionId: "s1", runId: "r1", agentId: "a1" });
        expect(workflowPaneRequest(paneId)).toEqual({ sessionId: "s1", runId: "r1", agentId: "a1" });
        expect(workflowPaneRequest("workflow:[1,2,3]")).toBeUndefined();

        // usedRules
        const fakeSheet = {
          cssRules: [
            { selectorText: ".kept", cssText: ".kept { font-family: MyFont; }" },
            { selectorText: ".unused", cssText: ".unused { color: red; }" },
            {
              constructor: { name: "CSSFontFaceRule" },
              style: { getPropertyValue: () => '"MyFont"' },
              cssText: '@font-face { font-family: "MyFont"; }',
            },
          ],
        } as unknown as CSSStyleSheet;
        const css = usedRules(fakeSheet, { classes: new Set(["kept"]), ids: new Set() }, "");
        expect(css).toContain("@font-face");
        expect(css).toContain(".kept");
        expect(css).not.toContain(".unused");

        // startedProject
        expect(isStartableProject("/Users/demo/project")).toBe(true);
        expect(isStartableProject("/Users/demo")).toBe(false);
        expect(startedProjectChoices("/Users/demo/project///")).toEqual(["/Users/demo/project"]);

        // runBlocks
        const group = homeToolGroup([
          {
            id: "1",
            kind: "tool",
            at: 1,
            attachments: [],
            tool: { name: "bash", title: "Run build", input: { command: "echo hi" }, files: [], output: "hi" },
          } as unknown as Parameters<typeof homeToolGroup>[0][number],
        ]);
        expect(group.summary).toBe("Ran 1 command");
        expect(homeToolGroup([]).summary).toBe("No visible tool calls");

        // clockModel
        const sampleDate = new Date(2026, 0, 15, 14, 5);
        expect(clockTime(sampleDate, "en-US")).toMatch(/2:05|14:05/);
        expect(clockDate(sampleDate, "en-US")).toContain("15");
      } finally {
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );
});
