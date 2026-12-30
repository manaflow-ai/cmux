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

describe("Webviews Runtime Perf Wave 18Z", () => {
  test(
    "skillWords, mcpPresentation, retention, sharedLinks, and editor colors preserve exact behavior",
    async () => {
      const env = createDomEnv();
      try {
        const skills = await importWithDom(() => import("../src/agent-session/acpmux/conversation/skillWords"));
        const mcp = await importWithDom(() => import("../src/agent-session/acpmux/conversation/mcpPresentation"));
        const retention = await importWithDom(() => import("../src/pages/cloud/retention"));
        const sharedLinks = await importWithDom(() => import("../src/pages/settings/sharedLinks"));
        const colors = await importWithDom(() => import("../src/pages/editor/colors"));

        const words = new Map<string, string>([["deploy", "Ship build"]]);
        const pieces = skills.splitSkillText("run /deploy now and /deploy", words);
        expect(pieces).toEqual([
          "run ",
          { word: "/deploy", description: "Ship build" },
          " now and ",
          { word: "/deploy", description: "Ship build" },
        ]);
        expect(skills.leadCommand("  /deploy arg", words)).toEqual({
          start: 2,
          word: "deploy",
          description: "Ship build",
        });

        expect(mcp.isMcpLifecycleOutput('{"status":"running"}')).toBe(true);
        expect(mcp.isMcpLifecycleOutput('{"content":[{"type":"text","text":"waiting..."}],"isError":false}')).toBe(
          true,
        );
        expect(mcp.isMcpLifecycleOutput('{"content":[{"type":"text","text":"done"}],"isError":false}')).toBe(false);
        expect(mcp.isMcpLifecycleOutput('{"status":"running","extra":1}')).toBe(false);

        const baseNow = new Date(2026, 6, 15, 10, 0, 0).getTime();
        expect(retention.calendarDays(baseNow, baseNow + 2 * retention.DAY_MS)).toBe(2);
        expect(retention.retentionLimit("worked_in_days")).toEqual({ min: 2, max: 3650 });

        const sameDay = new Date(2026, 6, 15, 15, 30, 0).getTime();
        const prevDay = new Date(2026, 6, 14, 15, 30, 0).getTime();
        expect(sharedLinks.shareDate(sameDay, baseNow, "en-US")).toContain("3:30");
        expect(sharedLinks.shareDate(prevDay, baseNow, "en-US")).toContain("14");

        expect(colors.parseHexRgba("#abc")).toEqual([0xaa, 0xbb, 0xcc, 255]);
        expect(colors.parseHexRgba("#abcd")).toEqual([0xaa, 0xbb, 0xcc, 0xdd]);
        expect(colors.compositeOverOpaque("#ffffff80", "#000000ff")).toBe("#808080ff");
        expect(colors.ensureOpaqueHex("#123456ff", "#000000ff")).toBe("#123456ff");
      } finally {
        await teardownDom(env.saved, { window: env.dom.window });
      }
    },
    { timeout: 15_000 },
  );
});
