import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useSyncExternalStore } from "react";
import { createRoot, type Root } from "react-dom/client";
import { sceneMotion } from "../src/apps/scene/sceneMotion";
import { getColorScheme, subscribeColorScheme } from "../src/pages/changelog/colorScheme";
import { installAdaptiveSelection } from "../src/ui/adaptiveSelection";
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
      "matchMedia",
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
      IS_REACT_ACT_ENVIRONMENT: true,
    });
    delete scope.matchMedia;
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

function fakeMediaQuery(initialMatches: boolean) {
  let matches = initialMatches;
  const listeners = new Set<(event: MediaQueryListEvent) => void>();
  const mql = {
    media: "",
    get matches() {
      return matches;
    },
    addEventListener: (_type: string, listener: (event: MediaQueryListEvent) => void) => {
      listeners.add(listener);
    },
    removeEventListener: (_type: string, listener: (event: MediaQueryListEvent) => void) => {
      listeners.delete(listener);
    },
  } as unknown as MediaQueryList;
  return {
    mql,
    setMatches(next: boolean) {
      matches = next;
      const evt = { matches: next } as MediaQueryListEvent;
      for (const listener of listeners) listener(evt);
    },
    listenerCount: () => listeners.size,
  };
}

describe("Wave 48 — Shared colorScheme listener & remaining 19 ui/mediaQuery call sites", () => {
  test(
    "pages/changelog/colorScheme: consolidates N subscribers into 1 cmux-theme + 1 cached MediaQueryList listener",
    withDom(async (dom) => {
      const win = dom.window as unknown as Window;
      const darkMedia = fakeMediaQuery(false);
      let matchMediaCalls = 0;
      (win as unknown as { matchMedia: (q: string) => MediaQueryList }).matchMedia = function (this: Window) {
        expect(this).toBe(win);
        matchMediaCalls += 1;
        return darkMedia.mql;
      };

      const realAdd = win.addEventListener.bind(win);
      const realRemove = win.removeEventListener.bind(win);
      let activeThemeListeners = 0;
      win.addEventListener = ((type: string, listener: EventListenerOrEventListenerObject, options?: unknown) => {
        if (type === "cmux-theme") activeThemeListeners += 1;
        return realAdd(type, listener, options as AddEventListenerOptions);
      }) as typeof win.addEventListener;
      win.removeEventListener = ((type: string, listener: EventListenerOrEventListenerObject, options?: unknown) => {
        if (type === "cmux-theme") activeThemeListeners -= 1;
        return realRemove(type, listener, options as EventListenerOptions);
      }) as typeof win.removeEventListener;

      const host = dom.window.document.getElementById("root")!;
      let root: Root | undefined;
      try {
        function Probe({ id }: { id: number }) {
          const scheme = useSyncExternalStore(subscribeColorScheme, getColorScheme, () => "light");
          return <span data-id={id}>{scheme}</span>;
        }
        root = createRoot(host);
        await act(async () => {
          root!.render(
            <div>
              {Array.from({ length: 12 }, (_, i) => (
                <Probe key={i} id={i} />
              ))}
            </div>,
          );
        });
        // 12 subscribers -> 1 cmux-theme listener, 1 media change listener, 1 matchMedia() allocation total.
        expect(activeThemeListeners).toBe(1);
        expect(darkMedia.listenerCount()).toBe(1);
        expect(matchMediaCalls).toBe(1);
        expect(host.querySelector("[data-id='0']")?.textContent).toBe("light");

        await act(async () => {
          darkMedia.setMatches(true);
        });
        expect(host.querySelector("[data-id='0']")?.textContent).toBe("dark");
        expect(host.querySelector("[data-id='11']")?.textContent).toBe("dark");
        expect(matchMediaCalls).toBe(1);

        await act(async () => {
          root!.unmount();
        });
        root = undefined;
        expect(activeThemeListeners).toBe(0);
        expect(darkMedia.listenerCount()).toBe(0);
      } finally {
        if (root) await act(async () => root!.unmount());
        win.addEventListener = realAdd;
        win.removeEventListener = realRemove;
      }
    }),
  );

  test(
    "ui/adaptiveSelection, changelog colorScheme, and apps/scene/sceneMotion share cached MediaQueryLists per Window",
    withDom((dom) => {
      const win = dom.window as unknown as Window;
      const doc = dom.window.document;
      const darkMedia = fakeMediaQuery(true);
      const reducedMedia = fakeMediaQuery(false);
      let matchMediaCalls = 0;
      (win as unknown as { matchMedia: (q: string) => MediaQueryList }).matchMedia = function (
        this: Window,
        query: string,
      ) {
        matchMediaCalls += 1;
        return query.includes("reduced-motion") ? reducedMedia.mql : darkMedia.mql;
      };

      installAdaptiveSelection(doc);
      // adaptiveSelection + colorScheme share the single cached dark-scheme MediaQueryList.
      expect(getColorScheme()).toBe("dark");
      expect(matchMediaCalls).toBe(1);

      for (let i = 0; i < 50; i += 1) {
        expect(sceneMotion()).toBe("full");
      }
      expect(matchMediaCalls).toBe(2);

      reducedMedia.setMatches(true);
      expect(sceneMotion()).toBe("reduced");
      expect(matchMediaCalls).toBe(2);
    }),
  );
});
