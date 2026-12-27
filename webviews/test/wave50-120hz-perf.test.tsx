import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { loadRecents, rememberCombo } from "../src/agent-session/acpmux/composerPickerModel";
import { gridScale } from "../src/agent-session/acpmux/transcriptGrid";
import { keepMigrationLater, migrationLater } from "../src/pages/cloud/account";
import { writeCachedMachines, type CachedMachines } from "../src/pages/cloud/machineCache";
import { readDismissed, writeDismissed } from "../src/pages/cloud/retention";
import { INTERFACE_SCALE_EVENT, interfaceScale, onInterfaceScaleChange, scaledPx } from "../src/ui/interfaceScale";

const scope = globalThis as Record<string, unknown>;

function withDom(run: (dom: JSDOM) => void | Promise<void>) {
  return async () => {
    const dom = new JSDOM("<!doctype html><html><head></head><body></body></html>", {
      url: "http://localhost/",
    });
    const keys = [
      "window",
      "document",
      "Node",
      "HTMLElement",
      "Element",
      "MutationObserver",
      "getComputedStyle",
      "localStorage",
    ] as const;
    const saved = new Map<string, unknown>();
    for (const key of keys) saved.set(key, scope[key]);
    Object.assign(scope, {
      window: dom.window,
      document: dom.window.document,
      Node: dom.window.Node,
      HTMLElement: dom.window.HTMLElement,
      Element: dom.window.Element,
      MutationObserver: dom.window.MutationObserver,
      getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
      localStorage: dom.window.localStorage,
    });
    try {
      await run(dom);
    } finally {
      dom.window.close();
      for (const [key, value] of saved) {
        if (value === undefined) delete scope[key];
        else scope[key] = value;
      }
    }
  };
}

function makeTrackedStorage() {
  const data = new Map<string, string>();
  let writes = 0;
  return {
    get writes() {
      return writes;
    },
    getItem(key: string): string | null {
      return data.has(key) ? data.get(key)! : null;
    },
    setItem(key: string, value: string): void {
      writes += 1;
      data.set(key, value);
    },
    removeItem(key: string): void {
      data.delete(key);
    },
  };
}

describe("Wave 50 — Zero-recalc interfaceScale, shared scale-change hub & cloud/picker storage memoization", () => {
  test(
    "interfaceScale, scaledPx, and gridScale perform 0 getComputedStyle calls on inline scale and cache computed fallback",
    withDom((dom) => {
      const win = dom.window as unknown as Window;
      const root = dom.window.document.documentElement;
      const realComputed = win.getComputedStyle.bind(win);
      let computedCalls = 0;
      win.getComputedStyle = ((el: Element, pseudo?: string | null) => {
        computedCalls += 1;
        return realComputed(el, pseudo);
      }) as typeof win.getComputedStyle;

      // Inline path (production DesignSettings.interfaceScaleScript): 0 getComputedStyle calls across 300 reads.
      root.style.setProperty("--cmux-interface-scale", "1.25");
      for (let i = 0; i < 100; i += 1) {
        expect(interfaceScale(win)).toBe(1.25);
        expect(scaledPx(100, win)).toBe(125);
        expect(gridScale()).toBe(1.25);
      }
      expect(computedCalls).toBe(0);

      // Computed fallback path (no inline value): 1 getComputedStyle call across 100 reads until scale-change event.
      root.style.removeProperty("--cmux-interface-scale");
      for (let i = 0; i < 100; i += 1) {
        expect(interfaceScale(win)).toBe(1);
      }
      expect(computedCalls).toBe(1);

      // Dispatching cmux-ui-scale-change invalidates the computed fallback cache immediately.
      win.dispatchEvent(new dom.window.Event(INTERFACE_SCALE_EVENT));
      expect(interfaceScale(win)).toBe(1);
      expect(computedCalls).toBe(2);
    }),
  );

  test(
    "onInterfaceScaleChange consolidates N subscribers into 1 window listener and detaches cleanly on unsubscribe",
    withDom((dom) => {
      const win = dom.window as unknown as Window;
      const realAdd = win.addEventListener.bind(win);
      const realRemove = win.removeEventListener.bind(win);
      let adds = 0;
      let removes = 0;
      win.addEventListener = ((type: string, listener: EventListenerOrEventListenerObject, options?: unknown) => {
        if (type === INTERFACE_SCALE_EVENT) adds += 1;
        return realAdd(type, listener, options as AddEventListenerOptions);
      }) as typeof win.addEventListener;
      win.removeEventListener = ((type: string, listener: EventListenerOrEventListenerObject, options?: unknown) => {
        if (type === INTERFACE_SCALE_EVENT) removes += 1;
        return realRemove(type, listener, options as EventListenerOptions);
      }) as typeof win.removeEventListener;

      let heard = 0;
      const stops = Array.from({ length: 10 }, () =>
        onInterfaceScaleChange(() => {
          heard += 1;
        }, win),
      );
      expect(adds).toBe(1);
      expect(removes).toBe(0);

      win.dispatchEvent(new dom.window.Event(INTERFACE_SCALE_EVENT));
      expect(heard).toBe(10);

      for (const stop of stops) stop();
      expect(removes).toBe(1);

      win.dispatchEvent(new dom.window.Event(INTERFACE_SCALE_EVENT));
      expect(heard).toBe(10);

      // A throwing listener must not block subsequent listeners or computed-scale cache invalidation.
      const realError = console.error;
      const reported: unknown[] = [];
      console.error = (...args: unknown[]) => reported.push(args);
      let healthyHeard = 0;
      const stopThrow = onInterfaceScaleChange(() => {
        throw new Error("boom");
      }, win);
      const stopHealthy = onInterfaceScaleChange(() => {
        healthyHeard += 1;
      }, win);
      try {
        win.dispatchEvent(new dom.window.Event(INTERFACE_SCALE_EVENT));
        expect(healthyHeard).toBe(1);
        expect(reported.length).toBe(1);
      } finally {
        stopThrow();
        stopHealthy();
        console.error = realError;
      }
    }),
  );

  test(
    "composerPickerModel rememberCombo writes through cache so subsequent loadRecents performs 0 JSON.parse calls",
    withDom(() => {
      const realParse = JSON.parse;
      let parseCalls = 0;
      JSON.parse = ((...args: Parameters<typeof JSON.parse>) => {
        parseCalls += 1;
        return realParse(...args);
      }) as typeof JSON.parse;
      try {
        rememberCombo([], { harness: "claude", model: "claude-opus-4-6" });
        parseCalls = 0;
        for (let i = 0; i < 50; i += 1) {
          const recents = loadRecents();
          expect(recents[0]?.model).toBe("claude-opus-4-6");
        }
        expect(parseCalls).toBe(0);
      } finally {
        JSON.parse = realParse;
      }
    }),
  );

  test("cloud account, retention, and machineCache memoize unchanged JSON.parse reads and skip redundant setItem writes", () => {
    const storage = makeTrackedStorage();
    const realParse = JSON.parse;
    let parseCalls = 0;
    JSON.parse = ((...args: Parameters<typeof JSON.parse>) => {
      parseCalls += 1;
      return realParse(...args);
    }) as typeof JSON.parse;
    try {
      // cloud/account
      keepMigrationLater("acct-1", storage);
      expect(storage.writes).toBe(1);
      keepMigrationLater("acct-1", storage);
      expect(storage.writes).toBe(1);
      parseCalls = 0;
      for (let i = 0; i < 50; i += 1) {
        expect(migrationLater("acct-1", storage)).toBe(true);
      }
      expect(parseCalls).toBe(0);

      // cloud/retention
      const beforeRetentionWrites = storage.writes;
      writeDismissed(new Set(["m1:2026-01-01"]), storage);
      expect(storage.writes).toBe(beforeRetentionWrites + 1);
      writeDismissed(new Set(["m1:2026-01-01"]), storage);
      expect(storage.writes).toBe(beforeRetentionWrites + 1);
      parseCalls = 0;
      for (let i = 0; i < 50; i += 1) {
        expect(readDismissed(storage).has("m1:2026-01-01")).toBe(true);
      }
      expect(parseCalls).toBe(0);

      // cloud/machineCache
      const snap: CachedMachines = {
        team: "team-1",
        machines: [{ id: "vm-1" } as CachedMachines["machines"][number]],
        revision: 7,
      };
      const beforeCacheWrites = storage.writes;
      writeCachedMachines(storage, snap);
      expect(storage.writes).toBe(beforeCacheWrites + 1);
      writeCachedMachines(storage, snap);
      expect(storage.writes).toBe(beforeCacheWrites + 1);
    } finally {
      JSON.parse = realParse;
    }
  });
});
