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
  "localStorage",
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
    localStorage: win.localStorage,
  });
  return { dom, saved };
}

describe("Webviews Runtime Perf Wave 14Z", () => {
  test(
    "startMode cache, videoPlaybackModel, and recentBackgrounds preserve exact behavior",
    async () => {
      const env = createDomEnv();
      try {
        const startMode = await importWithDom(() => import("../src/agent-session/acpmux/startMode"));
        const video = await importWithDom(() => import("../src/agent-session/acpmux/chips/videoPlaybackModel"));
        const recents = await importWithDom(() => import("../src/pages/settings/recentBackgrounds"));

        startMode.resetStartModesForTests();
        startMode.rememberStartMode("claude", "/repo/a", { modeId: "plan", name: "Plan" });
        startMode.rememberStartMode("claude", "/repo/b", { modeId: "code", name: "Code" });
        // Re-recording the latest key with the same mode is a no-op.
        startMode.rememberStartMode("claude", "/repo/b", { modeId: "code", name: "Code" });
        expect(startMode.exactStartMode("claude", "/repo/a")).toEqual({ modeId: "plan", name: "Plan" });
        expect(startMode.cachedStartMode("claude", "/repo/c")).toEqual({
          modeId: "code",
          name: "Code",
          borrowed: true,
        });
        expect(startMode.exactStartMode("claude", "/repo/c")).toBeUndefined();
        startMode.resetStartModesForTests();

        expect(video.nextRate(1, 1)).toBe(2);
        expect(video.nextRate(1, -1)).toBe(0.5);
        expect(
          video.pairCaptions(
            [
              { src: "https://example.test/media/demo-before.mp4?v=1#t=2", alt: "" },
              { src: "https://example.test/media/demo-after.mp4?v=2", alt: "" },
            ],
            { before: "Before", after: "After" },
          ),
        ).toEqual(["Before", "After"]);
        expect(
          video.pairCaptions(
            [
              { src: "/tmp/clips/first.mp4?foo=1", alt: "" },
              { src: "/tmp/clips/second.mp4/#top", alt: "" },
            ],
            { before: "Before", after: "After" },
          ),
        ).toEqual(["first.mp4", "second.mp4"]);

        expect(recents.lastName("folder:/Users/demo/Pictures/Wallpapers///")).toBe("Wallpapers");
        expect(recents.lastName("file:///")).toBe("file:///");
        expect(recents.recentWrites("pic-1", "time")).toEqual([
          ["appearance.background", "pic-1"],
          ["appearance.backgroundDynamic", null],
        ]);
        expect(recents.recentWrites("pic-1", null)).toEqual([["appearance.background", "pic-1"]]);
        const tiles = recents.recentTiles(
          ["pic-1", "pic-2", "folder:/tmp/shots/", "daily", "pic-2"],
          "pic-1",
          [
            { id: "pic-2", title: "Sunset" },
            { id: "pic-3", title: "Dusk" },
            { id: "pic-4", title: "Dawn" },
            { id: "pic-5", title: "Noon" },
            { id: "pic-6", title: "Night" },
          ],
          { shuffle: "Shuffle", none: "None", appearance: "Appearance", schedule: "Schedule" },
        );
        expect(tiles).toEqual([
          { id: "pic-2", kind: "picture", title: "Sunset" },
          { id: "folder:/tmp/shots/", kind: "folder", title: "shots" },
          { id: "daily", kind: "shuffle", title: "Shuffle" },
        ]);
      } finally {
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );
});
