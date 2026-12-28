import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, type KeyboardEvent as ReactKeyboardEvent } from "react";
import { createRoot, type Root } from "react-dom/client";
import { watchLiveComposer } from "../src/agent-session/acpmux/chatSnapshot/liveComposer";
import {
  notifyHarnessHealthChanged,
  resetHarnessHealthForTests,
  subscribeHarnessHealth,
} from "../src/agent-session/acpmux/harnessHealthStore";
import { usePaneWidth } from "../src/agent-session/acpmux/session-info/environmentCardModel";
import { journalKeys } from "../src/pages/changelog/journalDays";
import { readLocalViewerPrefs, saveViewerPrefs } from "../src/viewer-prefs";
import { settleReact } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;

function withDom(run: (dom: JSDOM) => void | Promise<void>) {
  return async () => {
    const dom = new JSDOM("<!doctype html><html><head></head><body><div id=root></div></body></html>", {
      url: "http://localhost/",
    });
    const keys = [
      "window",
      "document",
      "navigator",
      "Node",
      "HTMLElement",
      "Element",
      "localStorage",
      "StorageEvent",
      "IS_REACT_ACT_ENVIRONMENT",
    ] as const;
    const saved = new Map<string, unknown>();
    for (const key of keys) saved.set(key, scope[key]);
    Object.assign(scope, {
      window: dom.window,
      document: dom.window.document,
      navigator: dom.window.navigator,
      Node: dom.window.Node,
      HTMLElement: dom.window.HTMLElement,
      Element: dom.window.Element,
      localStorage: dom.window.localStorage,
      StorageEvent: dom.window.StorageEvent,
      IS_REACT_ACT_ENVIRONMENT: true,
    });
    try {
      await run(dom);
    } finally {
      await settleReact();
      dom.window.close();
      for (const [key, value] of saved) {
        if (value === undefined) delete scope[key];
        else scope[key] = value;
      }
    }
  };
}

function spyJsonParse() {
  const real = JSON.parse;
  let calls = 0;
  JSON.parse = ((...args: Parameters<typeof JSON.parse>) => {
    calls += 1;
    return real(...args);
  }) as typeof JSON.parse;
  return {
    get calls() {
      return calls;
    },
    reset() {
      calls = 0;
    },
    restore() {
      JSON.parse = real;
    },
  };
}

describe("Wave 46 — Webviews 120Hz shared resize/channel teardown, viewer-prefs memoization & passive snapshot resize", () => {
  test(
    "environmentCardModel usePaneWidth: consolidates N subscribers into 1 shared passive window resize listener",
    withDom(async (dom) => {
      const win = dom.window as unknown as Window;
      const realAdd = win.addEventListener.bind(win);
      const realRemove = win.removeEventListener.bind(win);
      let activeResize = 0;
      let resizeOpts: unknown;
      win.addEventListener = ((type: string, listener: EventListenerOrEventListenerObject, options?: unknown) => {
        if (type === "resize") {
          activeResize += 1;
          resizeOpts = options;
        }
        return realAdd(type, listener, options as AddEventListenerOptions);
      }) as typeof win.addEventListener;
      win.removeEventListener = ((type: string, listener: EventListenerOrEventListenerObject, options?: unknown) => {
        if (type === "resize") activeResize -= 1;
        return realRemove(type, listener, options as EventListenerOptions);
      }) as typeof win.removeEventListener;

      let root: Root | undefined;
      try {
        Object.defineProperty(win, "innerWidth", { value: 1100, configurable: true });
        const host = dom.window.document.getElementById("root")!;
        function Probe({ id }: { id: number }) {
          return <span data-id={id}>{usePaneWidth()}</span>;
        }
        root = createRoot(host);
        await act(async () => {
          root!.render(
            <div>
              {Array.from({ length: 10 }, (_, i) => (
                <Probe key={i} id={i} />
              ))}
            </div>,
          );
        });
        expect(activeResize).toBe(1);
        expect(resizeOpts).toEqual({ passive: true });
        expect(host.querySelector("[data-id='0']")?.textContent).toBe("1100");

        Object.defineProperty(win, "innerWidth", { value: 1440, configurable: true });
        await act(async () => {
          win.dispatchEvent(new dom.window.Event("resize"));
        });
        expect(host.querySelector("[data-id='0']")?.textContent).toBe("1440");
        expect(host.querySelector("[data-id='9']")?.textContent).toBe("1440");

        await act(async () => {
          root!.unmount();
        });
        root = undefined;
        expect(activeResize).toBe(0);
      } finally {
        if (root) await act(async () => root!.unmount());
        win.addEventListener = realAdd;
        win.removeEventListener = realRemove;
      }
    }),
  );

  test(
    "harnessHealthStore: tears down BroadcastChannel and storage listener when last subscriber unsubscribes",
    withDom(() => {
      const target = globalThis as unknown as {
        addEventListener: (type: string, ...rest: unknown[]) => void;
        removeEventListener: (type: string, ...rest: unknown[]) => void;
        BroadcastChannel?: unknown;
      };
      const realAdd = target.addEventListener;
      const realRemove = target.removeEventListener;
      const realBC = target.BroadcastChannel;
      let activeStorage = 0;
      let openChannels = 0;
      let postedMessages = 0;

      target.addEventListener = function (this: unknown, type: string, ...rest: unknown[]) {
        if (type === "storage") activeStorage += 1;
        return realAdd.call(this, type, ...rest);
      };
      target.removeEventListener = function (this: unknown, type: string, ...rest: unknown[]) {
        if (type === "storage") activeStorage -= 1;
        return realRemove.call(this, type, ...rest);
      };
      target.BroadcastChannel = class FakeBC {
        constructor(_name: string) {
          openChannels += 1;
        }
        addEventListener() {}
        postMessage() {
          postedMessages += 1;
        }
        close() {
          openChannels -= 1;
        }
      };

      try {
        resetHarnessHealthForTests();
        const u1 = subscribeHarnessHealth(() => {});
        const u2 = subscribeHarnessHealth(() => {});
        expect(activeStorage).toBe(1);
        expect(openChannels).toBe(1);

        u1();
        expect(activeStorage).toBe(1);
        expect(openChannels).toBe(1);

        // Unsubscribing the last listener closes the channel & removes the storage listener.
        u2();
        expect(activeStorage).toBe(0);
        expect(openChannels).toBe(0);

        // Notifying with 0 local subscribers broadcasts via transient channel and leaks nothing.
        notifyHarnessHealthChanged();
        expect(postedMessages).toBe(1);
        expect(openChannels).toBe(0);
        expect(activeStorage).toBe(0);
      } finally {
        resetHarnessHealthForTests();
        target.addEventListener = realAdd;
        target.removeEventListener = realRemove;
        if (realBC === undefined) delete target.BroadcastChannel;
        else target.BroadcastChannel = realBC;
      }
    }),
  );

  test(
    "viewer-prefs: memoizes readLocalViewerPrefs across steady reads, guards mutation, and respects legacy layout updates",
    withDom((dom) => {
      const parseSpy = spyJsonParse();
      try {
        const key = "/repo\u0000a.ts";
        const fakeWrites = { dispatch: () => {} } as unknown as Parameters<typeof saveViewerPrefs>[1];
        saveViewerPrefs({ layout: "split", wordWrap: true, collapsedFiles: [key] }, fakeWrites);
        parseSpy.reset();

        for (let i = 0; i < 50; i += 1) {
          const prefs = readLocalViewerPrefs();
          expect(prefs.layout).toBe("split");
          expect(prefs.wordWrap).toBe(true);
          expect(prefs.collapsedFiles).toEqual([key]);
        }
        expect(parseSpy.calls).toBe(0);

        // Mutating the returned object or collapsedFiles array does not corrupt the cache.
        const copy = readLocalViewerPrefs();
        copy.layout = "unified";
        copy.collapsedFiles?.push("/repo\u0000mutated.ts");
        expect(readLocalViewerPrefs().layout).toBe("split");
        expect(readLocalViewerPrefs().collapsedFiles).toEqual([key]);

        // External write without layout falls back to legacy layout key and updates cache when legacy key changes.
        dom.window.localStorage.setItem("cmux.diffViewer.options", JSON.stringify({ wordWrap: false }));
        dom.window.localStorage.setItem("cmux.diffViewer.layout", "unified");
        expect(readLocalViewerPrefs()).toEqual({ wordWrap: false, layout: "unified" });
        expect(parseSpy.calls).toBe(1);

        dom.window.localStorage.setItem("cmux.diffViewer.layout", "split");
        expect(readLocalViewerPrefs()).toEqual({ wordWrap: false, layout: "split" });
        expect(parseSpy.calls).toBe(2);
      } finally {
        parseSpy.restore();
      }
    }),
  );

  test(
    "journalDays journalKeys: WeakMap-caches reduced-motion MediaQueryList across j/k presses and scans backwards cleanly",
    withDom((dom) => {
      const view = dom.window as unknown as Window;
      const doc = dom.window.document;
      let matchMediaCalls = 0;
      let reduced = false;
      (view as unknown as { matchMedia: (q: string) => MediaQueryList }).matchMedia = function (this: Window) {
        expect(this).toBe(view);
        matchMediaCalls += 1;
        return {
          get matches() {
            return reduced;
          },
        } as MediaQueryList;
      };

      const container = doc.createElement("div");
      const behaviors: string[] = [];
      const scrolled: string[] = [];
      for (const [id, top] of [
        ["s0", -120],
        ["s1", 0],
        ["s2", 140],
      ] as const) {
        const el = doc.createElement("section");
        el.className = "clj-section";
        el.id = id;
        el.getBoundingClientRect = () =>
          ({ top, bottom: top + 100, left: 0, right: 100, width: 100, height: 100 }) as DOMRect;
        el.scrollIntoView = (arg?: boolean | ScrollIntoViewOptions) => {
          scrolled.push(id);
          if (arg && typeof arg === "object" && arg.behavior) behaviors.push(arg.behavior);
        };
        container.appendChild(el);
      }
      doc.body.appendChild(container);

      const press = (key: string) => {
        journalKeys({
          key,
          metaKey: false,
          ctrlKey: false,
          altKey: false,
          defaultPrevented: false,
          currentTarget: container,
          preventDefault: () => {},
        } as unknown as ReactKeyboardEvent<HTMLDivElement>);
      };

      for (let i = 0; i < 10; i += 1) {
        press("j");
        press("k");
      }
      expect(matchMediaCalls).toBe(1);
      expect(scrolled.slice(0, 2)).toEqual(["s2", "s0"]);
      expect(behaviors.every((b) => b === "smooth")).toBe(true);

      reduced = true;
      press("j");
      expect(matchMediaCalls).toBe(1);
      expect(behaviors[behaviors.length - 1]).toBe("auto");
    }),
  );

  test(
    "chatSnapshot liveComposer: registers window resize listener as passive",
    withDom((dom) => {
      const view = dom.window as unknown as Window;
      const doc = dom.window.document;
      let resizeOpts: unknown;
      const realAdd = view.addEventListener.bind(view);
      view.addEventListener = ((type: string, listener: EventListenerOrEventListenerObject, options?: unknown) => {
        if (type === "resize") resizeOpts = options;
        return realAdd(type, listener, options as AddEventListenerOptions);
      }) as typeof view.addEventListener;
      (view as unknown as Record<string, unknown>).CSS = { supports: () => true };
      (view as unknown as Record<string, unknown>).requestAnimationFrame = () => 1;
      (view as unknown as Record<string, unknown>).cancelAnimationFrame = () => {};

      const stop = watchLiveComposer(doc);
      expect(resizeOpts).toEqual({ passive: true });
      stop();
    }),
  );
});
