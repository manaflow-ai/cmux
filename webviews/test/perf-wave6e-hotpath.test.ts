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

describe("Webviews Runtime Perf Wave 6E hot-path parity", () => {
  test("toolbarFileLabel, parseThemeSpec, orderedEnvironments, and orderedSessions preserve exact semantics", async () => {
    const env = setupDom();
    try {
      const [{ toolbarFileLabel }, { parseThemeSpec }, { orderedEnvironments }, { orderedSessions }] =
        await importWithDom(() =>
          Promise.all([
            import("../src/pages/markdown/toolbarFile"),
            import("../src/pages/settings/themeSpec"),
            import("../src/pages/settings/components/projectSetup"),
            import("../src/agent-session/acpmux/session-info/childSessionRowsModel"),
          ]),
        );

      expect(toolbarFileLabel({ path: "/a/b/README.md/" }, { loading: false, navigating: null }, "Loading")).toBe(
        "README.md",
      );
      expect(toolbarFileLabel({ path: "///" }, { loading: false, navigating: null }, "Loading")).toBe("///");
      expect(toolbarFileLabel({ path: "notes.md" }, { loading: false, navigating: null }, "Loading")).toBe("notes.md");

      expect(parseThemeSpec("")).toBeNull();
      expect(parseThemeSpec("  Nord  ")).toEqual({ kind: "single", name: "Nord" });
      expect(parseThemeSpec("Light: Day, dark: Night")).toEqual({ kind: "pair", light: "Day", dark: "Night" });
      expect(parseThemeSpec("dark: Night")).toEqual({ kind: "pair", light: "Night", dark: "Night" });

      const envs = orderedEnvironments([
        { id: "t1", name: "Team B", scope: "team", is_default: false } as never,
        { id: "p1", name: "Personal A", scope: "personal", is_default: false } as never,
        { id: "d1", name: "Default", scope: "team", is_default: true } as never,
      ]);
      expect(envs.map((e) => e.id)).toEqual(["d1", "p1", "t1"]);

      const sessions = orderedSessions([
        { sessionId: "s1", state: "idle", createdAt: 100 } as never,
        { sessionId: "s2", state: "waiting", createdAt: 50 } as never,
        { sessionId: "s3", state: "waiting", createdAt: 200 } as never,
        { sessionId: "s4", state: "running", createdAt: 10 } as never,
      ]);
      expect(sessions.map((s) => s.sessionId)).toEqual(["s3", "s2", "s4", "s1"]);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("movedToast joins optional message and reason cleanly without array churn", async () => {
    const env = setupDom();
    try {
      const { movedToast } = await importWithDom(() => import("../src/agent-session/acpmux/MoveLanded"));
      const base = { id: "t1", title: "Moved", message: "Done." } as never;
      const withReason = movedToast(
        base,
        { how: "copied", skipped: [], reason: "Copied files.", headline: "Copied" } as never,
        "compact" as never,
      );
      expect(withReason.message).toBe("Done. Copied files.");

      const noBaseMsg = movedToast(
        { id: "t2", title: "Moved" } as never,
        { how: "copied", skipped: [], reason: "Only reason." } as never,
        "compact" as never,
      );
      expect(noBaseMsg.message).toBe("Only reason.");
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
