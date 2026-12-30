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

describe("Webviews Runtime Perf Wave 22Z", () => {
  test(
    "useDraftStash, foldAnchor, useDiffFind, and notesCheck preserve exact behavior",
    async () => {
      const env = createDomEnv();
      try {
        const draftStash = await importWithDom(() => import("../src/agent-session/acpmux/composer/useDraftStash"));
        const foldAnchor = await importWithDom(() => import("../src/agent-session/acpmux/conversation/foldAnchor"));
        const diffFind = await importWithDom(() => import("../src/find/useDiffFind"));
        const notesCheck = await importWithDom(() => import("../src/pages/changelog/notesCheck"));

        expect(
          draftStash.isStashKey({
            key: "s",
            ctrlKey: true,
            metaKey: false,
            altKey: false,
            shiftKey: false,
          } as KeyboardEvent),
        ).toBe(true);
        expect(
          draftStash.isStashKey({
            key: "s",
            ctrlKey: true,
            metaKey: true,
            altKey: false,
            shiftKey: false,
          } as KeyboardEvent),
        ).toBe(false);

        const btn = env.dom.window.document.createElement("button");
        btn.setAttribute("data-tool-id", 't-"1"');
        expect(foldAnchor.lineSelector(btn)).toBe(
          'button[data-tool-id="t-\\"1\\""], button[data-tool-group="t-\\"1\\""], button[data-tool-run="t-\\"1\\""]',
        );
        expect(foldAnchor.pushUpCut(0, 0)).toEqual([]);

        expect(diffFind.isSearchableItem({ id: "a", collapsed: false } as never)).toBe(true);
        expect(
          diffFind.isSearchableItem({
            id: "b",
            collapsed: true,
            fileDiff: { cmuxDeferredReason: "large" },
          } as never),
        ).toBe(false);

        const items = notesCheck.cardItems(
          {
            build: "2026.12.30",
            date: "2026-12-30",
            highlights: [],
            whatsNew: {
              entries: [
                { id: "e1", category: "fixed", title: { en: "Fix one" }, summary: { en: "Line A\nLine B" } },
                { id: "e2", category: "new", title: { en: "New feature" }, summary: { en: "Summary text" } },
                { id: "e3", category: "security", title: { en: "Sec fix" }, summary: { en: "Details" } },
                { id: "e4", category: "improved", title: { en: "Faster boot" }, summary: { en: "Cut startup" } },
              ],
            },
          } as never,
          "en",
        );
        expect(items.map((item) => item.id)).toEqual(["e2", "e4", "e1"]);
        expect(items[2]?.summary).toBe("Line A");
      } finally {
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );
});
