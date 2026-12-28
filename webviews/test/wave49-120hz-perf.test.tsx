import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { useStripReorder } from "../src/agent-session/acpmux/composer/stripReorder";
import { renderFrameCSS } from "../src/agent-session/acpmux/conversation/renderBase";
import { useOptionHeld } from "../src/agent-session/acpmux/useOptionHeld";
import { motionHeld } from "../src/ui/glass/engine/engineRenderer";
import { prefersReducedMotion } from "../src/ui/mediaQuery";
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
      "KeyboardEvent",
      "PointerEvent",
      "MouseEvent",
      "getComputedStyle",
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
      KeyboardEvent: dom.window.KeyboardEvent,
      PointerEvent: dom.window.MouseEvent,
      MouseEvent: dom.window.MouseEvent,
      getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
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

describe("Wave 49 — Shared useOptionHeld store, lazy stripReorder drag listeners & unified ui/mediaQuery", () => {
  test(
    "useOptionHeld: consolidates N mounted subscribers into 1 shared window listener set (4 listeners, not 4N)",
    withDom(async (dom) => {
      // Warm JSDOM's lazy DOMSelector (:focus-visible registers internal keydown/keyup listeners on first querySelector).
      dom.window.document.querySelector("div");
      const win = dom.window as unknown as Window;
      const realAdd = win.addEventListener.bind(win);
      const realRemove = win.removeEventListener.bind(win);
      const added = new Map<string, number>();
      const removed = new Map<string, number>();
      win.addEventListener = ((type: string, listener: EventListenerOrEventListenerObject, options?: unknown) => {
        added.set(type, (added.get(type) ?? 0) + 1);
        return realAdd(type, listener, options as AddEventListenerOptions);
      }) as typeof win.addEventListener;
      win.removeEventListener = ((type: string, listener: EventListenerOrEventListenerObject, options?: unknown) => {
        removed.set(type, (removed.get(type) ?? 0) + 1);
        return realRemove(type, listener, options as EventListenerOptions);
      }) as typeof win.removeEventListener;
      const activeCount = (type: string) => (added.get(type) ?? 0) - (removed.get(type) ?? 0);

      const host = dom.window.document.getElementById("root")!;
      let root: Root | undefined;
      try {
        function Probe({ id }: { id: number }) {
          return <span data-id={id}>{useOptionHeld() ? "alt" : "plain"}</span>;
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
        expect(activeCount("keydown")).toBe(1);
        expect(activeCount("keyup")).toBe(1);
        expect(activeCount("pointermove")).toBe(1);
        expect(activeCount("blur")).toBe(1);
        expect(host.querySelector("[data-id='0']")?.textContent).toBe("plain");

        await act(async () => {
          win.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Alt", altKey: true }));
        });
        expect(host.querySelector("[data-id='0']")?.textContent).toBe("alt");
        expect(host.querySelector("[data-id='9']")?.textContent).toBe("alt");

        await act(async () => {
          win.dispatchEvent(new dom.window.Event("blur"));
        });
        expect(host.querySelector("[data-id='0']")?.textContent).toBe("plain");

        await act(async () => {
          root!.unmount();
        });
        root = undefined;
        expect({
          keydown: [added.get("keydown") ?? 0, removed.get("keydown") ?? 0],
          keyup: [added.get("keyup") ?? 0, removed.get("keyup") ?? 0],
          pointermove: [added.get("pointermove") ?? 0, removed.get("pointermove") ?? 0],
          blur: [added.get("blur") ?? 0, removed.get("blur") ?? 0],
        }).toEqual({
          keydown: [1, 1],
          keyup: [1, 1],
          pointermove: [1, 1],
          blur: [1, 1],
        });
      } finally {
        if (root) await act(async () => root!.unmount());
        win.addEventListener = realAdd;
        win.removeEventListener = realRemove;
      }
    }),
  );

  test(
    "stripReorder: holds 0 window listeners and 0 strip pointermove listeners at rest; attaches lazily on press and cleans up on release",
    withDom(async (dom) => {
      const win = dom.window as unknown as Window;
      const realWinAdd = win.addEventListener.bind(win);
      const realWinRemove = win.removeEventListener.bind(win);
      let activeWinListeners = 0;
      win.addEventListener = ((type: string, listener: EventListenerOrEventListenerObject, options?: unknown) => {
        if (type === "pointerup" || type === "pointercancel" || type === "blur") activeWinListeners += 1;
        return realWinAdd(type, listener, options as AddEventListenerOptions);
      }) as typeof win.addEventListener;
      win.removeEventListener = ((type: string, listener: EventListenerOrEventListenerObject, options?: unknown) => {
        if (type === "pointerup" || type === "pointercancel" || type === "blur") activeWinListeners -= 1;
        return realWinRemove(type, listener, options as EventListenerOptions);
      }) as typeof win.removeEventListener;

      const host = dom.window.document.getElementById("root")!;
      let root: Root | undefined;
      try {
        function Strip() {
          const { ref } = useStripReorder(["a", "b"], () => {});
          return (
            <div ref={ref} data-strip>
              <div data-attachment-index="0">A</div>
              <div data-attachment-index="1">B</div>
            </div>
          );
        }
        root = createRoot(host);
        await act(async () => {
          root!.render(<Strip />);
        });
        // At rest: zero global window listeners attached.
        expect(activeWinListeners).toBe(0);

        // On pointerdown on a chip: window listeners attach lazily.
        const chip = host.querySelector<HTMLElement>('[data-attachment-index="0"]')!;
        const downEvent = new dom.window.MouseEvent("pointerdown", {
          bubbles: true,
          button: 0,
          clientX: 10,
          clientY: 10,
        });
        Object.defineProperty(downEvent, "pointerId", { value: 1 });
        await act(async () => {
          chip.dispatchEvent(downEvent);
        });
        expect(activeWinListeners).toBe(3);

        // On blur/release: all 3 window listeners immediately detach.
        await act(async () => {
          win.dispatchEvent(new dom.window.Event("blur"));
        });
        expect(activeWinListeners).toBe(0);

        await act(async () => {
          root!.unmount();
        });
        root = undefined;
      } finally {
        if (root) await act(async () => root!.unmount());
        win.addEventListener = realWinAdd;
        win.removeEventListener = realWinRemove;
      }
    }),
  );

  test(
    "unified ui/mediaQuery: renderBase, engineRenderer, and prefersReducedMotion share one MediaQueryList per query",
    withDom((dom) => {
      const win = dom.window as unknown as Window;
      const doc = dom.window.document;
      let calls = 0;
      const queries = new Map<string, MediaQueryList>();
      (win as unknown as { matchMedia: (q: string) => MediaQueryList }).matchMedia = function (
        this: Window,
        query: string,
      ) {
        calls += 1;
        let mql = queries.get(query);
        if (!mql) {
          mql = {
            media: query,
            matches: false,
            addEventListener: () => {},
            removeEventListener: () => {},
          } as unknown as MediaQueryList;
          queries.set(query, mql);
        }
        return mql;
      };

      renderFrameCSS();
      expect(motionHeld(doc.documentElement, win)).toBe(false);
      expect(prefersReducedMotion(win)).toBe(false);
      // 1 call for dark scheme (renderBase) + 1 shared call for reduced-motion (engineRenderer + prefersReducedMotion).
      expect(calls).toBe(2);
    }),
  );
});
