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

describe("Webviews Runtime Perf Wave 20Z", () => {
  test(
    "settings/format, waitingOn, customizeLibrary, durableHistory, and mentionChips preserve exact behavior",
    async () => {
      const env = createDomEnv();
      try {
        const format = await importWithDom(() => import("../src/pages/settings/format"));
        const waitingOn = await importWithDom(() => import("../src/agent-session/acpmux/conversation/waitingOn"));
        const library = await importWithDom(() => import("../src/pages/settings/customizeLibrary"));
        const durable = await importWithDom(() => import("../src/pages/settings/durableHistory"));
        const mentions = await importWithDom(() => import("../src/agent-session/acpmux/composer/mentionChips"));

        expect(format.settingsFileName({ settings_file: "/Users/test/cmux-next.json" } as never)).toBe(
          "cmux-next.json",
        );
        expect(format.parseNumber(" 1,5 ", { min: 0, max: 10, step: 0.5, unit: "seconds", placeholder: 0 })).toBe(1.5);
        expect(format.unitLabel({ min: 0, max: 1000, step: 50, unit: "milliseconds", placeholder: 0 })).toBeTruthy();
        expect(format.unitLabel({ min: 900, max: 86400, step: 900, unit: "seconds", placeholder: 0 })).toBeTruthy();
        expect(
          format.valueText({ kind: "map", default_label: { text: "" } } as never, { "example.com": "webkit" }),
        ).toBe("example.com webkit");

        expect(
          waitingOn.chatWaitsOn({
            isWorking: false,
            trust: { state: "ask" } as never,
            permissionGroups: [{ state: "pending" }],
            secret: true,
            cards: [{ state: "ask" }],
          }),
        ).toBe("trust");
        expect(
          waitingOn.chatWaitsOn({
            isWorking: true,
            permissionGroups: [{ state: "collecting" }],
            secret: true,
            cards: [],
          }),
        ).toBe("permission");
        expect(
          waitingOn.chatWaitsOn({
            isWorking: true,
            secret: false,
            cards: [{ state: "ask" }],
          }),
        ).toBe("question");

        const beaten = library.beatenByEntry({
          entries: [],
          conflicts: [
            { winner: "Night", losers: ["Day"], key: "theme.bg" },
            { winner: "Night", losers: ["Day"], key: "code:web" },
          ],
        } as never);
        expect(beaten.get("Day")).toEqual([{ winner: "Night", keys: ["theme.bg", "code:web"] }]);
        expect(library.experimentsOn(null)).toEqual([]);

        const entries = [{ revision: 5, at: 100, origin: "app", keys: ["theme"], undoes: null }];
        expect(durable.nextDurableUndo(entries)?.revision).toBe(5);
        expect(durable.planUndo(null, entries)).toEqual({ kind: "foreign", pick: entries[0] });

        expect(mentions.mentionRanges("check @src/app.ts, please")).toEqual([[6, 17]]);
        expect(mentions.mentionRanges("plain text without mentions")).toEqual([]);
      } finally {
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );
});
