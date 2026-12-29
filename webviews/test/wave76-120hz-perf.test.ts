// l10n-allow-file: Wave 76 120Hz performance parity and allocation-guard tests.
import { afterEach, describe, expect, test } from "bun:test";
import { Window as HappyWindow } from "happy-dom";
import {
  PageSpace,
  notifyDisclosure,
  rowRevision,
  subscribeDisclosure,
} from "../src/agent-session/acpmux/conversation/disclosureStore";
import {
  RECENT_WALLPAPERS_STORAGE_KEY,
  readRecentWallpapers,
  writeRecentWallpapers,
} from "../src/pages/settings/recentWallpapers";
import { INTERFACE_SCALE_EVENT, onInterfaceScaleChange } from "../src/ui/interfaceScale";
import { intl, resetIntlCacheForTests } from "../src/ui/intl";
import { observeElementIntersection } from "../src/ui/sharedIntersectionObserver";
import { onPageVisibilityChange } from "../src/ui/visibleInterval";

describe("Wave 76 120Hz perf optimizations", () => {
  const originalWindow = Object.getOwnPropertyDescriptor(globalThis, "window");

  afterEach(() => {
    resetIntlCacheForTests();
    if (originalWindow) Object.defineProperty(globalThis, "window", originalWindow);
    else delete (globalThis as { window?: unknown }).window;
  });

  describe("ui/sharedIntersectionObserver: single-listener fast path with zero Array.from", () => {
    test("delivers entries to a single observed listener without calling Array.from", async () => {
      const dom = new HappyWindow({ url: "http://localhost/" });
      let observerCb: IntersectionObserverCallback | undefined;
      class FakeIO {
        constructor(cb: IntersectionObserverCallback) {
          observerCb = cb;
        }
        observe() {}
        unobserve() {}
        disconnect() {}
        takeRecords(): IntersectionObserverEntry[] {
          return [];
        }
        root = null;
        rootMargin = "";
        thresholds = [0];
      }
      (dom.window as unknown as { IntersectionObserver: unknown }).IntersectionObserver = FakeIO;
      const el = dom.window.document.createElement("div");

      let hits = 0;
      const stop = observeElementIntersection(
        el as unknown as Element,
        () => {
          hits += 1;
        },
        { threshold: [0.5] },
      );

      const originalFrom = Array.from;
      let arrayFromCalls = 0;
      Array.from = ((...args: Parameters<typeof Array.from>) => {
        arrayFromCalls += 1;
        return originalFrom(...args);
      }) as typeof Array.from;

      try {
        observerCb!(
          [{ target: el as unknown as Element, isIntersecting: true } as IntersectionObserverEntry],
          {} as IntersectionObserver,
        );
        expect(hits).toBe(1);
        expect(arrayFromCalls).toBe(0);
      } finally {
        Array.from = originalFrom;
        stop();
        await dom.happyDOM.close();
      }
    });
  });

  describe("ui/visibleInterval and ui/interfaceScale: single-listener zero-Array.from fast path", () => {
    test("onPageVisibilityChange and onInterfaceScaleChange notify single listener with zero Array.from calls", async () => {
      const dom = new HappyWindow({ url: "http://localhost/" });
      const doc = dom.window.document as unknown as Document;
      const win = dom.window as unknown as Window;

      let visChanges = 0;
      const unsubVis = onPageVisibilityChange(() => {
        visChanges += 1;
      }, doc);

      let scaleChanges = 0;
      const unsubScale = onInterfaceScaleChange(
        () => {
          scaleChanges += 1;
        },
        win as unknown as Window,
      );

      const originalFrom = Array.from;
      let arrayFromCalls = 0;
      Array.from = ((...args: Parameters<typeof Array.from>) => {
        arrayFromCalls += 1;
        return originalFrom(...args);
      }) as typeof Array.from;

      try {
        Object.defineProperty(doc, "visibilityState", { value: "hidden", configurable: true });
        doc.dispatchEvent(new dom.window.Event("visibilitychange") as unknown as Event);
        Object.defineProperty(doc, "visibilityState", { value: "visible", configurable: true });
        doc.dispatchEvent(new dom.window.Event("visibilitychange") as unknown as Event);
        expect(visChanges).toBe(2);

        win.dispatchEvent(new dom.window.Event(INTERFACE_SCALE_EVENT) as unknown as Event);
        expect(scaleChanges).toBe(1);

        expect(arrayFromCalls).toBe(0);
      } finally {
        Array.from = originalFrom;
        unsubVis();
        unsubScale();
        await dom.happyDOM.close();
      }
    });
  });

  describe("conversation/disclosureStore: single-listener fast path and single-row notification", () => {
    test("PageSpace.set updates rowRevision and notifies a single listener with zero Array.from calls", () => {
      let notifications = 0;
      const unsub = subscribeDisclosure(() => {
        notifications += 1;
      });
      const space = new PageSpace("wave76-test-space", (key) => `row-${key}`);

      const originalFrom = Array.from;
      let arrayFromCalls = 0;
      Array.from = ((...args: Parameters<typeof Array.from>) => {
        arrayFromCalls += 1;
        return originalFrom(...args);
      }) as typeof Array.from;

      try {
        space.set("a", true, "chat-76");
        expect(notifications).toBe(1);
        expect(rowRevision("chat-76", "row-a")).toBeGreaterThan(0);
        // Setting same value is a no-op.
        space.set("a", true, "chat-76");
        expect(notifications).toBe(1);
        // Global notification still works.
        notifyDisclosure(undefined, ["row-global"]);
        expect(notifications).toBe(2);
        expect(rowRevision("chat-76", "row-global")).toBeGreaterThan(0);
        expect(arrayFromCalls).toBe(0);
      } finally {
        Array.from = originalFrom;
        unsub();
      }
    });
  });

  describe("ui/intl: zero-JSON.stringify cache keys for string-array locales", () => {
    test("caches string[] locales with and without options without calling JSON.stringify", () => {
      const originalStringify = JSON.stringify;
      let stringifyCalls = 0;
      JSON.stringify = ((...args: Parameters<typeof JSON.stringify>) => {
        stringifyCalls += 1;
        return originalStringify(...args);
      }) as typeof JSON.stringify;

      try {
        const nf1 = intl.NumberFormat(["en-US", "fr-FR"]);
        const nf2 = intl.NumberFormat(["en-US", "fr-FR"]);
        expect(nf1).toBe(nf2);

        const df1 = intl.DateTimeFormat(["en-US"], { hour: "numeric", minute: "2-digit" });
        const df2 = intl.DateTimeFormat(["en-US"], { hour: "numeric", minute: "2-digit" });
        const dfOther = intl.DateTimeFormat(["de-DE"], { hour: "numeric", minute: "2-digit" });
        expect(df1).toBe(df2);
        expect(df1).not.toBe(dfOther);

        // Distinct from string locale "en-US".
        const dfStr = intl.DateTimeFormat("en-US", { hour: "numeric", minute: "2-digit" });
        expect(dfStr).not.toBe(df1);

        expect(stringifyCalls).toBe(0);
      } finally {
        JSON.stringify = originalStringify;
      }
    });

    test("preserves inherited formatting options on prototype objects and bypasses JSON fallback cache", () => {
      const plainFmt = intl.NumberFormat("en-US", {});
      const inheritedPercent = intl.NumberFormat(
        "en-US",
        Object.create({ style: "percent" }) as Intl.NumberFormatOptions,
      );
      expect(inheritedPercent).not.toBe(plainFmt);
      expect(inheritedPercent.format(0.5)).toBe("50%");

      // Custom prototype with a non-primitive value falls back without colliding in JSON cache.
      const customProto = Object.create({ style: "percent", extra: { nested: true } }) as Intl.NumberFormatOptions;
      const customFmt = intl.NumberFormat("en-US", customProto);
      expect(customFmt).not.toBe(plainFmt);
      expect(customFmt.format(0.5)).toBe("50%");
    });
  });

  describe("pages/settings/recentWallpapers: cached no-op write fast path", () => {
    test("skips redundant localStorage.setItem writes and returns accurate filtered recents", () => {
      const data = new Map<string, string>();
      let setCalls = 0;
      const fakeWindow = {
        localStorage: {
          getItem: (k: string) => data.get(k) ?? null,
          setItem: (k: string, v: string) => {
            setCalls += 1;
            data.set(k, v);
          },
          removeItem: (k: string) => {
            data.delete(k);
          },
        },
      };
      Object.defineProperty(globalThis, "window", { value: fakeWindow, configurable: true, writable: true });

      writeRecentWallpapers(["wall-1", "none", "wall-2"]);
      expect(setCalls).toBe(1);
      expect(data.get(RECENT_WALLPAPERS_STORAGE_KEY)).toBe('["wall-1","none","wall-2"]');
      expect(readRecentWallpapers()).toEqual(["wall-1", "wall-2"]);

      // Rewriting identical recents triggers zero setItem calls.
      writeRecentWallpapers(["wall-1", "none", "wall-2"]);
      expect(setCalls).toBe(1);
      expect(readRecentWallpapers()).toEqual(["wall-1", "wall-2"]);
    });
  });
});
