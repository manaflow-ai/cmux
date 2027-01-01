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
  "__cmuxStrings",
];

function saveGlobals(keys: readonly string[]): Array<[string, boolean, unknown]> {
  const scope = globalThis as Record<string, unknown>;
  return keys.map((key) => [key, key in scope, scope[key]]);
}

function createDomEnv() {
  const saved = saveGlobals(DOM_KEYS);
  const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window as unknown as Window & typeof globalThis;
  Object.assign(globalThis, {
    window: win,
    document: dom.window.document,
    navigator: win.navigator,
    Node: win.Node,
    HTMLElement: win.HTMLElement,
    Element: win.Element,
    Event: win.Event,
    CustomEvent: win.CustomEvent,
    MutationObserver: win.MutationObserver,
  });
  return { dom, saved };
}

describe("Webviews Runtime Perf Wave 16Z", () => {
  test(
    "transcript/format, cloud/spendCap, and settings/tokens preserve exact formatting behavior",
    async () => {
      const env = createDomEnv();
      try {
        const fmt = await importWithDom(() => import("../src/pages/home-channels/transcript/format"));
        const spendCap = await importWithDom(() => import("../src/pages/cloud/spendCap"));
        await importWithDom(() => import("../src/pages/settings/testCatalog"));
        const tokens = await importWithDom(() => import("../src/pages/settings/tokens"));

        const strings = {
          language: "en-US",
          t: (key: string) => key,
          format: (key: string) => key,
        };
        const now = new Date(2026, 6, 15, 14, 30, 0).getTime();
        const yesterday = new Date(2026, 6, 14, 9, 15, 0).getTime();
        const threeDaysAgo = new Date(2026, 6, 12, 12, 0, 0).getTime();
        const lastYear = new Date(2025, 0, 5, 12, 0, 0).getTime();

        expect(fmt.daysBetween(now, now)).toBe(0);
        expect(fmt.daysBetween(yesterday, now)).toBe(1);
        expect(fmt.formatDay(now, now, strings)).toBe("separator.today");
        expect(fmt.formatDay(yesterday, now, strings)).toBe("separator.yesterday");
        expect(fmt.formatDay(threeDaysAgo, now, strings).length).toBeGreaterThan(0);
        expect(fmt.formatDay(lastYear, now, strings)).toContain("2025");
        // Repeated calls with same locale hit fast-path formatter bundle cache.
        expect(fmt.formatTime(now, strings)).toBe(fmt.formatTime(now, strings));

        expect(spendCap.usd(50, "en-US")).toBe("$50.00");
        expect(spendCap.usd(12.34, "en-US")).toBe("$12.34");
        expect(spendCap.clockTime(now, "en-US").length).toBeGreaterThan(0);
        expect(spendCap.day(now, "en-US")).toContain("2026");

        expect(tokens.capText(50, "en-US")).toContain("$50");
        expect(tokens.capText(12.5, "en-US")).toContain("$12.50");
        expect(tokens.lastUsedText(new Date(now - 90 * 86_400_000).toISOString(), now, "en-US")).toContain("2026");
        expect(tokens.lastUsedText(new Date(now - 5 * 60_000).toISOString(), now, "en-US")).toContain("5");
      } finally {
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );
});
