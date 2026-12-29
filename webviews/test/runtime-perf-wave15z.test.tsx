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
  "HTMLElement",
  "Element",
  "Event",
  "CustomEvent",
  "MutationObserver",
  "IS_REACT_ACT_ENVIRONMENT",
];

function saveGlobals(keys: readonly string[]): Array<[string, boolean, unknown]> {
  const scope = globalThis as Record<string, unknown>;
  return keys.map((key) => [key, key in scope, scope[key]]);
}

function createDomEnv(initialHidden = false) {
  const saved = saveGlobals(DOM_KEYS);
  const dom = new JSDOM("<!doctype html><html><body><div id=root></div></body></html>", { url: "http://localhost/" });
  const win = dom.window as unknown as Window & typeof globalThis;
  const doc = dom.window.document;
  let hidden = initialHidden;
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
  });
  Object.defineProperty(doc, "hidden", {
    configurable: true,
    get: () => hidden,
  });
  Object.assign(globalThis, {
    window: win,
    document: doc,
    navigator: win.navigator,
    Node: win.Node,
    HTMLElement: win.HTMLElement,
    Element: win.Element,
    Event: win.Event,
    CustomEvent: win.CustomEvent,
    MutationObserver: win.MutationObserver,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return {
    dom,
    saved,
    setHidden(next: boolean) {
      hidden = next;
      doc.dispatchEvent(new win.Event("visibilitychange"));
    },
  };
}

describe("Webviews Runtime Perf Wave 15Z", () => {
  test(
    "pageClock.pageClocks & subscribePageDeadline batch deadline checks with zero leaked timers on hidden tabs",
    async () => {
      const env = createDomEnv(false);
      const origDateNow = Date.now;
      let fakeNow = 100_000;
      let nowCalls = 0;
      Date.now = () => {
        nowCalls += 1;
        return fakeNow;
      };
      try {
        const { pageClocks, subscribePageDeadline } = await importWithDom(() => import("../src/ui/pageClock"));
        let firedA = 0;
        let firedB = 0;
        const stopA = subscribePageDeadline(
          () => {
            firedA += 1;
          },
          () => fakeNow + 5_000,
        );
        const stopB = subscribePageDeadline(
          () => {
            firedB += 1;
          },
          () => fakeNow + 10_000,
        );

        const active = pageClocks(env.dom.window.document);
        expect(active.running).toBe(1);
        expect(active.subscribers).toBe(2);

        env.setHidden(true);
        const hiddenSummary = pageClocks(env.dom.window.document);
        expect(hiddenSummary.running).toBe(0);
        expect(hiddenSummary.subscribers).toBe(2);

        fakeNow += 6_000;
        nowCalls = 0;
        env.setHidden(false);
        expect(firedA).toBe(1);
        expect(firedB).toBe(0);
        // tick() captures Date.now() once before scanning all deadline entries.
        expect(nowCalls).toBeLessThanOrEqual(4);

        stopA();
        stopB();
        const cleared = pageClocks(env.dom.window.document);
        expect(cleared.running).toBe(0);
        expect(cleared.subscribers).toBe(0);
      } finally {
        Date.now = origDateNow;
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );

  test(
    "RowSlots renders exact className with and without extra className",
    async () => {
      const env = createDomEnv(false);
      try {
        const React = await import("react");
        const { createRoot } = await import("react-dom/client");
        const { act } = await import("react");
        const { RowSlots } = await importWithDom(() => import("../src/agent-session/acpmux/conversation/RowSlots"));

        const container = env.dom.window.document.getElementById("root")!;
        const root = createRoot(container);
        await act(async () => {
          root.render(React.createElement(RowSlots, { body: "plain" }));
        });
        expect(container.querySelector("span")?.className).toBe("cv-row-slots");

        await act(async () => {
          root.render(React.createElement(RowSlots, { body: "extra", className: "custom-row", actions: "Copy" }));
        });
        expect(container.querySelector("span")?.className).toBe("cv-row-slots custom-row");
        expect(container.querySelector(".cv-row-slots__actions")?.textContent).toBe("Copy");

        await act(async () => {
          root.unmount();
        });
      } finally {
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );
});
