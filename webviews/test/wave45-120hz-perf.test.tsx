import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { lastHarnessOf, lastModel, lastPick, rememberPick } from "../src/agent-session/acpmux/lastPick";
import { setModelChipIcon, useModelChipIcon } from "../src/agent-session/acpmux/modelChipIcon";
import { setQueueing, useQueueing } from "../src/agent-session/acpmux/queueing";
import { resetSummaryCards, useSummaryCard } from "../src/agent-session/acpmux/summary/cardState";
import { watchToastAvoidance } from "../src/agent-session/acpmux/toastAvoidance";
import { useFileSearchDismiss } from "../src/diff-viewer/page-effects";
import {
  ACCOUNT_EMAILS_KEY,
  ACCOUNT_LABELS_KEY,
  useAccountEmails,
  useAccountLabels,
} from "../src/pages/shared/accountLabels";
import { sizeStore } from "../src/ui/popupResizeDrag";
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
      KeyboardEvent: dom.window.KeyboardEvent,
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

function trackGlobalStorageListeners() {
  const target = globalThis as unknown as {
    addEventListener: (type: string, ...rest: unknown[]) => void;
    removeEventListener: (type: string, ...rest: unknown[]) => void;
  };
  const realAdd = target.addEventListener;
  const realRemove = target.removeEventListener;
  let active = 0;
  target.addEventListener = function (this: unknown, type: string, ...rest: unknown[]) {
    if (type === "storage") active += 1;
    return realAdd.call(this, type, ...rest);
  };
  target.removeEventListener = function (this: unknown, type: string, ...rest: unknown[]) {
    if (type === "storage") active -= 1;
    return realRemove.call(this, type, ...rest);
  };
  return {
    get active() {
      return active;
    },
    restore() {
      target.addEventListener = realAdd;
      target.removeEventListener = realRemove;
    },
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

describe("Wave 45 — Webviews 120Hz listener consolidation & localStorage/matchMedia memoization", () => {
  test(
    "modelChipIcon, queueing, and summary/cardState: consolidate N subscribers into 1 shared storage listener each",
    withDom(async (dom) => {
      const tracker = trackGlobalStorageListeners();
      let root: Root | undefined;
      try {
        resetSummaryCards();
        const host = dom.window.document.getElementById("root")!;
        function Consumer({ id }: { id: number }) {
          const icon = useModelChipIcon();
          const queue = useQueueing();
          const card = useSummaryCard(true, true);
          return <span data-id={id}>{`${icon}:${queue}:${card.shown}`}</span>;
        }
        root = createRoot(host);
        await act(async () => {
          root!.render(
            <div>
              {Array.from({ length: 10 }, (_, i) => (
                <Consumer key={i} id={i} />
              ))}
            </div>,
          );
        });
        // 10 mounted subscribers across 3 stores -> 3 shared storage listeners total (not 30).
        expect(tracker.active).toBe(3);

        // Cross-tab updates propagate to all 10 subscribers.
        dom.window.localStorage.setItem("cmux.acpmux.modelChipIcon", "off");
        dom.window.localStorage.setItem("cmux.acpmux.queueing", "off");
        dom.window.localStorage.setItem("cmux.acpmux.summaryPanel", "hidden");
        for (const key of ["cmux.acpmux.modelChipIcon", "cmux.acpmux.queueing", "cmux.acpmux.summaryPanel"]) {
          const event = new Event("storage");
          Object.assign(event, { key });
          await act(async () => {
            globalThis.dispatchEvent(event);
          });
        }
        expect(host.querySelector("[data-id='0']")?.textContent).toBe("false:false:false");
        expect(host.querySelector("[data-id='9']")?.textContent).toBe("false:false:false");

        // Restore defaults and unmount -> 0 storage listeners remain.
        await act(async () => {
          setModelChipIcon(true);
          setQueueing(true);
          resetSummaryCards();
        });
        await act(async () => {
          root!.unmount();
        });
        root = undefined;
        expect(tracker.active).toBe(0);
      } finally {
        if (root) await act(async () => root!.unmount());
        tracker.restore();
      }
    }),
  );

  test(
    "popupResizeDrag sizeStore: 1 shared storage listener & O(N) notifications (no O(N^2) fan-out)",
    withDom((dom) => {
      const tracker = trackGlobalStorageListeners();
      const unsubs: Array<() => void> = [];
      try {
        const store = sizeStore("cmux.test.wave45.popupSize", 200);
        let notifications = 0;
        for (let i = 0; i < 10; i += 1) {
          unsubs.push(
            store.subscribe(() => {
              notifications += 1;
            }),
          );
        }
        expect(tracker.active).toBe(1);

        dom.window.localStorage.setItem("cmux.test.wave45.popupSize", "340");
        const event = new Event("storage");
        Object.assign(event, { key: "cmux.test.wave45.popupSize" });
        globalThis.dispatchEvent(event);

        expect(store.get()).toBe(340);
        // Exactly 10 notifications (1 per subscriber), not 100 (O(N^2)).
        expect(notifications).toBe(10);

        for (const unsub of unsubs.splice(0)) unsub();
        expect(tracker.active).toBe(0);
      } finally {
        for (const unsub of unsubs) unsub();
        tracker.restore();
      }
    }),
  );

  test(
    "accountLabels & accountEmails: 1 shared window storage/custom-event listener pair and 1 JSON.parse across N subscribers",
    withDom(async (dom) => {
      const win = dom.window as unknown as Window;
      const realAdd = win.addEventListener.bind(win);
      const realRemove = win.removeEventListener.bind(win);
      const activeByType = new Map<string, number>();
      win.addEventListener = ((type: string, listener: EventListenerOrEventListenerObject, options?: unknown) => {
        activeByType.set(type, (activeByType.get(type) ?? 0) + 1);
        return realAdd(type, listener, options as AddEventListenerOptions);
      }) as typeof win.addEventListener;
      win.removeEventListener = ((type: string, listener: EventListenerOrEventListenerObject, options?: unknown) => {
        activeByType.set(type, (activeByType.get(type) ?? 0) - 1);
        return realRemove(type, listener, options as EventListenerOptions);
      }) as typeof win.removeEventListener;

      const parseSpy = spyJsonParse();
      let root: Root | undefined;
      try {
        const host = dom.window.document.getElementById("root")!;
        function Consumer({ id }: { id: number }) {
          const labels = useAccountLabels();
          const emails = useAccountEmails();
          return <span data-id={id}>{`${labels.a ?? ""}|${emails.a ?? ""}`}</span>;
        }
        root = createRoot(host);
        await act(async () => {
          root!.render(
            <div>
              {Array.from({ length: 8 }, (_, i) => (
                <Consumer key={i} id={i} />
              ))}
            </div>,
          );
        });
        // 8 subscribers for labels + 8 for emails -> 2 storage listeners + 1 label event + 1 email event (not 32).
        expect(activeByType.get("storage")).toBe(2);
        expect(activeByType.get("cmux:account-labels")).toBe(1);
        expect(activeByType.get("cmux:account-emails")).toBe(1);

        parseSpy.reset();
        dom.window.localStorage.setItem(ACCOUNT_LABELS_KEY, JSON.stringify({ a: "Work" }));
        dom.window.localStorage.setItem(ACCOUNT_EMAILS_KEY, JSON.stringify({ a: "work@cmux.dev" }));
        for (const key of [ACCOUNT_LABELS_KEY, ACCOUNT_EMAILS_KEY]) {
          const event = new dom.window.Event("storage");
          Object.assign(event, { key });
          await act(async () => {
            win.dispatchEvent(event);
          });
        }
        // 1 JSON.parse per changed key across all 8 subscribers.
        expect(parseSpy.calls).toBe(2);
        expect(host.querySelector("[data-id='0']")?.textContent).toBe("Work|work@cmux.dev");
        expect(host.querySelector("[data-id='7']")?.textContent).toBe("Work|work@cmux.dev");

        await act(async () => {
          root!.unmount();
        });
        root = undefined;
        expect(activeByType.get("storage")).toBe(0);
        expect(activeByType.get("cmux:account-labels")).toBe(0);
        expect(activeByType.get("cmux:account-emails")).toBe(0);
      } finally {
        if (root) await act(async () => root!.unmount());
        win.addEventListener = realAdd;
        win.removeEventListener = realRemove;
        parseSpy.restore();
      }
    }),
  );

  test(
    "lastPick: memoizes read() across steady lookups and invalidates on external localStorage updates",
    withDom((dom) => {
      const parseSpy = spyJsonParse();
      try {
        rememberPick({ harness: "claude", model: "claude-opus-5-5" }, "/repo/a", async () => ({}));
        parseSpy.reset();

        for (let i = 0; i < 50; i += 1) {
          expect(lastPick("/repo/a")).toEqual({ harness: "claude", model: "claude-opus-5-5" });
          expect(lastModel("claude", "/repo/a")).toBe("claude-opus-5-5");
          expect(lastHarnessOf(["codex", "claude"])).toBe("claude");
        }
        expect(parseSpy.calls).toBe(0);

        // External write invalidates cache once, then steady reads hit cache again.
        dom.window.localStorage.setItem(
          "cmux.acpmux.lastPick",
          JSON.stringify({
            global: { harness: "codex", model: "gpt-6" },
            harnesses: { codex: "gpt-6" },
            folders: {},
          }),
        );
        expect(lastPick("/repo/a")).toEqual({ harness: "codex", model: "gpt-6" });
        expect(parseSpy.calls).toBe(1);
        for (let i = 0; i < 25; i += 1) {
          expect(lastPick("/repo/a")?.harness).toBe("codex");
        }
        expect(parseSpy.calls).toBe(1);
      } finally {
        parseSpy.restore();
      }
    }),
  );

  test(
    "toastAvoidance: marks window and visualViewport resize listeners passive",
    withDom((dom) => {
      const view = dom.window as unknown as Window;
      let winResizeOpts: unknown;
      let vvResizeOpts: unknown;
      const realAdd = view.addEventListener.bind(view);
      view.addEventListener = ((type: string, listener: EventListenerOrEventListenerObject, options?: unknown) => {
        if (type === "resize") winResizeOpts = options;
        return realAdd(type, listener, options as AddEventListenerOptions);
      }) as typeof view.addEventListener;
      (view as unknown as Record<string, unknown>).ResizeObserver = class {
        observe() {}
        disconnect() {}
      };
      (view as unknown as Record<string, unknown>).requestAnimationFrame = () => 1;
      (view as unknown as Record<string, unknown>).cancelAnimationFrame = () => {};
      (view as unknown as Record<string, unknown>).visualViewport = {
        addEventListener: (type: string, _listener: unknown, options?: unknown) => {
          if (type === "resize") vvResizeOpts = options;
        },
        removeEventListener: () => {},
      };

      const dock = dom.window.document.createElement("div");
      dom.window.document.body.appendChild(dock);
      const stop = watchToastAvoidance(dock, () => {});
      expect(winResizeOpts).toEqual({ passive: true });
      expect(vvResizeOpts).toEqual({ passive: true });
      stop();
    }),
  );

  test(
    "diff-viewer useFileSearchDismiss: skips matchMedia on non-Escape keys and WeakMap-caches narrow MediaQueryList",
    withDom(async (dom) => {
      const view = dom.window as unknown as Window;
      let narrow = false;
      let matchMediaCalls = 0;
      const mql = {
        get matches() {
          return narrow;
        },
      } as MediaQueryList;
      (view as unknown as { matchMedia: (q: string) => MediaQueryList }).matchMedia = function (this: Window) {
        expect(this).toBe(view);
        matchMediaCalls += 1;
        return mql;
      };

      const actions: unknown[] = [];
      const host = dom.window.document.getElementById("root")!;
      let root: Root | undefined;
      try {
        function Probe() {
          useFileSearchDismiss(true, (action) => actions.push(action));
          return <div>probe</div>;
        }
        root = createRoot(host);
        await act(async () => {
          root!.render(<Probe />);
        });

        // 50 typing keystrokes trigger 0 matchMedia calls.
        for (let i = 0; i < 50; i += 1) {
          dom.window.document.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "a" }));
        }
        expect(matchMediaCalls).toBe(0);
        expect(actions).toHaveLength(0);

        // 20 Escape presses on wide viewport trigger only 1 matchMedia allocation total.
        for (let i = 0; i < 20; i += 1) {
          dom.window.document.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Escape" }));
        }
        expect(matchMediaCalls).toBe(1);
        expect(actions).toHaveLength(0);

        // Live MediaQueryList flip to narrow dismisses on Escape with 0 extra matchMedia calls.
        narrow = true;
        dom.window.document.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Escape" }));
        expect(matchMediaCalls).toBe(1);
        expect(actions).toEqual([{ type: "set-file-search-open", open: false }]);

        await act(async () => {
          root!.unmount();
        });
        root = undefined;
      } finally {
        if (root) await act(async () => root!.unmount());
      }
    }),
  );
});
