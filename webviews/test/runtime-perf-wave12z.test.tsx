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
  "localStorage",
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
    localStorage: dom.window.localStorage,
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

describe("Webviews Runtime Perf Wave 12Z", () => {
  test(
    "githubRefsStore hibernates debounced save timer while hidden and flushes on visibility restore past deadline",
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
        const { rememberRepository, resetGithubRefs, observeTexts } = await importWithDom(
          () => import("../src/githubRefsStore"),
        );
        resetGithubRefs();
        rememberRepository("example/demo");
        observeTexts("chat-1", [
          [1, "plain prose without refs"],
          [2, "example/demo#42"],
        ]);

        // Zero raw timers armed while hidden, and listener subscribed
        expect(armedTimers).toBe(0);
        expect(env.visibilityListeners()).toBeGreaterThan(0);
        expect(env.dom.window.localStorage.getItem("cmux.githubRefs.v1")).toBeNull();

        // Advancing wall clock past 2s save delay and restoring visibility flushes & unsubscribes
        fakeNow += 5_000;
        env.setHidden(false);
        expect(env.dom.window.localStorage.getItem("cmux.githubRefs.v1")).toContain("example/demo");
        expect(env.visibilityListeners()).toBe(0);

        resetGithubRefs();
      } finally {
        globalThis.setTimeout = origSetTimeout;
        Date.now = origDateNow;
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "settings/harnesses, pullRequestOps, and localAccountSignIn preserve exact behavior",
    async () => {
      const env = createDomEnv(false);
      try {
        const { updatable, agoText } = await importWithDom(() => import("../src/pages/settings/harnesses"));
        const { pullRequestStatus } = await importWithDom(
          () => import("../src/agent-session/acpmux/header/pullRequestOps"),
        );
        const { loginFor } = await importWithDom(() => import("../src/agent-session/acpmux/localAccountSignIn"));

        // harnesses updatable + agoText
        const hState = {
          harnesses: [
            { id: "h1", outdated: true, ownerUpdate: true, update: { elevated: false } },
            { id: "h2", outdated: true, ownerUpdate: true, update: { elevated: false } },
          ],
          jobs: [{ profiles: ["h1"], state: "running" }],
        } as unknown as Parameters<typeof updatable>[0];
        expect(updatable(hState).map((r) => r.id)).toEqual(["h2"]);
        expect(agoText(0, 5 * 60_000, "en-US")).toContain("5");

        // pullRequestStatus
        const pr = {
          number: 42,
          state: "open",
          url: "https://github.com/example/demo/pull/42",
          checks: { passed: 1, total: 3, state: "failing", failingOnBase: 0 },
          checkList: [
            { name: "lint", state: "passed" },
            { name: "unit", state: "failed", onBase: true },
            { name: "build", state: "pending" },
          ],
        } as unknown as Parameters<typeof pullRequestStatus>[0];
        const status = pullRequestStatus(pr, ((k: string) => k) as Parameters<typeof pullRequestStatus>[1]);
        expect(status.badge).toContain("#42");
        expect(status.badge).toContain("1/3");

        // localAccountSignIn
        expect(
          loginFor([{ id: "agy", login: "agy login" }], [{ id: "agy", family: "antigravity" }], "antigravity"),
        ).toBe("agy login");
        expect(loginFor([], [{ id: "custom-acp", kind: "acp" }], "custom-acp")).toBe("cmux harness login custom-acp");
      } finally {
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );
});
