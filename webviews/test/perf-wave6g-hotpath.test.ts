import { describe, expect, test } from "bun:test";
import { Window } from "happy-dom";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

function setupDom() {
  const dom = new Window({ url: "http://localhost/" });
  const saved: Array<readonly [string, boolean, unknown]> = [];
  const bind = (key: string, value: unknown) => {
    saved.push([key, key in globalThis, (globalThis as Record<string, unknown>)[key]]);
    (globalThis as Record<string, unknown>)[key] = value;
  };
  bind("window", dom.window);
  bind("document", dom.window.document);
  bind("HTMLElement", dom.window.HTMLElement);
  bind("Element", dom.window.Element);
  bind("Node", dom.window.Node);
  bind("localStorage", dom.window.localStorage);
  return { dom, saved };
}

describe("Webviews Runtime Perf Wave 6G hot-path parity", () => {
  test("collapsed-files, ghosttyTheme, widgetEditingModel, and fileKinds preserve exact parity", async () => {
    const env = setupDom();
    try {
      const [
        { collapsedFileKey, sanitizeCollapsedFiles },
        { parseGhosttyTheme },
        { movedCell, droppedCell },
        { fileKind },
      ] = await importWithDom(() =>
        Promise.all([
          import("../src/collapsed-files"),
          import("../src/theme/ghosttyTheme"),
          import("../src/agent-session/acpmux/newtab/widgetEditingModel"),
          import("../src/fileKinds"),
        ]),
      );

      const k1 = collapsedFileKey("/repo", "a.ts");
      const k2 = collapsedFileKey("/repo", "b.ts");
      expect(sanitizeCollapsedFiles([k1, "invalid", k2, k1, 42])).toEqual([k1, k2]);

      const theme = parseGhosttyTheme(
        "Nord",
        "\ufeffbackground = #2e3440\r\nforeground = #eceff4\r\npalette = 0=#3b4252\r\n# comment\r\nselection-background = #434c5e",
      );
      expect(theme).not.toBeNull();
      expect(theme!.background).toBe("#2e3440");
      expect(theme!.foreground).toBe("#eceff4");
      expect(theme!.palette[0]).toBe("#3b4252");

      const orig = ["a", "b", "c"];
      expect(movedCell(orig, "a", 1)).toEqual(["b", "a", "c"]);
      expect(movedCell(orig, "missing", 1)).not.toBe(orig);
      expect(droppedCell(orig, "c", "a", false)).toEqual(["c", "a", "b"]);
      expect(droppedCell(orig, "a", "c", true)).toEqual(["b", "c", "a"]);

      expect(fileKind("src/__tests__/foo.test.ts")).toBe("tests");
      expect(fileKind("docs/guide.md")).toBe("docs");
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("featureTips/policy picks first visible open tip without intermediate filter array", async () => {
    const env = setupDom();
    try {
      const { pickTip } = await importWithDom(() => import("../src/ui/featureTips/policy"));
      const tips = [
        { id: "t1", anchor: "a1", title: "T1", body: "B1" },
        { id: "t2", anchor: "a2", title: "T2", body: "B2" },
      ];
      const moment = {
        enabled: true,
        hostReady: true,
        streaming: false,
        typing: false,
        pageAgeMs: 60_000,
        idleMs: 20_000,
        overlayOpen: false,
        focused: true,
        spent: false,
      };
      const state = { records: {}, used: new Set<string>() };

      expect(pickTip(moment, tips, state, (a) => a === "a2")).toEqual({
        tip: { id: "t2", anchor: "a2", title: "T2", body: "B2" },
      });
      expect(pickTip(moment, tips, state, () => false)).toEqual({ block: "no-anchor" });
      expect(pickTip(moment, tips, { records: { t1: "closed", t2: "used" }, used: new Set() }, () => true)).toEqual({
        block: "done",
      });
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
