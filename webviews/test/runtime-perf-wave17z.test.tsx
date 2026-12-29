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

describe("Webviews Runtime Perf Wave 17Z", () => {
  test(
    "sceneDate, cronWords, cloudLimit, and settings/keys preserve exact formatting and parsing behavior",
    async () => {
      const env = createDomEnv();
      try {
        const sceneDate = await importWithDom(() => import("../src/apps/scene/sceneDate"));
        const cron = await importWithDom(() => import("../src/agent-session/acpmux/session-info/cronWords"));
        const limit = await importWithDom(() => import("../src/agent-session/acpmux/cloudLimit"));
        const keys = await importWithDom(() => import("../src/pages/settings/keys"));

        const now = Date.UTC(2026, 6, 15, 14, 30, 0);
        expect(sceneDate.formatSceneDate("time", now, now, { locale: "en-US", timeZone: "UTC" })).toContain("2:30");
        expect(sceneDate.formatSceneDate("date", now, now, { locale: "en-US", timeZone: "UTC" })).toContain("2026");
        expect(
          sceneDate.formatSceneDate("relative", now + 2 * 3_600_000 + 5 * 60_000, now, { locale: "en-US" }),
        ).toContain("2");
        expect(sceneDate.formatSceneDate("offset", now + 180_000, now, { locale: "en-US" })).toContain("+3");

        const t = (key: string, vars?: Record<string, string | number>) =>
          vars ? `${key}:${JSON.stringify(vars)}` : key;
        expect(cron.cronWords("17 * * * *", t as never, "en")).toContain("cron.hourly");
        expect(cron.cronWords("0 9 * * 1", t as never, "en")).toContain("Monday");
        const nextFire = cron.nextCronFire("0,30 9 * * *", new Date(2026, 0, 5, 8, 50, 0).getTime());
        expect(nextFire).toBe(new Date(2026, 0, 5, 9, 0, 0).getTime());

        const parsed = limit.cloudLimit("cloud_inference_limit", {
          limit: {
            kind: "inference_zdr",
            used: 40,
            limit: 100,
            window_hours: 5,
            resets_at: now,
            switch_to: "retained",
            retained_multiplier: 5,
          },
        });
        expect(parsed?.kind).toBe("inference_zdr");
        const words = limit.cloudLimitWords(parsed!, t as never, "en-US");
        expect(words.used).toContain("40%");
        expect(words.window).toContain("5");
        expect(limit.cloudLimitMultiple(parsed!, "en-US")).toBe("5");

        const localMorning = new Date(2026, 6, 15, 9, 15, 0).getTime();
        const localEvening = new Date(2026, 6, 15, 18, 45, 0).getTime();
        const prevDay = new Date(2026, 6, 14, 9, 15, 0).getTime();
        expect(keys.keyDate(localMorning, localEvening, "en-US")).toContain("9:15");
        expect(keys.keyDate(prevDay, localEvening, "en-US")).toContain("14");
      } finally {
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );
});
