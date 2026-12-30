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

describe("perf wave 6L hot-path parity", () => {
  test("store listeners (topRightLayout, appearanceHistory, terminal-history, cloudLastPick) preserve single- and multi-subscriber delivery", async () => {
    const env = setupDom();
    try {
      const [layoutMod, historyMod, termMod, cloudMod] = await importWithDom(() =>
        Promise.all([
          import("../src/agent-session/acpmux/header/topRightLayout"),
          import("../src/pages/settings/appearanceHistory"),
          import("../src/pages/terminal-history/store"),
          import("../src/agent-session/acpmux/cloudLastPick"),
        ]),
      );

      layoutMod.resetRecentPanes();
      let layoutA = 0;
      let layoutB = 0;
      const stopA = layoutMod.subscribeRecentPanes(() => {
        layoutA += 1;
      });
      layoutMod.notePaneOpened("files");
      expect(layoutA).toBe(1);
      const stopB = layoutMod.subscribeRecentPanes(() => {
        layoutB += 1;
      });
      layoutMod.notePaneOpened("changes");
      expect(layoutA).toBe(2);
      expect(layoutB).toBe(1);
      stopA();
      stopB();
      layoutMod.resetRecentPanes();

      const history = new historyMod.AppearanceHistory();
      let histCount = 0;
      const stopHist = history.subscribe(() => {
        histCount += 1;
      });
      expect(
        history.record({
          label: "Change",
          changes: [
            {
              before: { kind: "theme", level: "dark", spec: null },
              after: { kind: "theme", level: "dark", spec: "mocha" },
            },
          ],
        }),
      ).toBe(true);
      expect(histCount).toBe(1);
      stopHist();

      let termCount = 0;
      const term = new termMod.TerminalHistoryStore(null, "k1");
      const stopTerm = term.subscribe(() => {
        termCount += 1;
      });
      await term.load();
      expect(termCount).toBe(1);
      expect(term.getSnapshot().loading).toBe(false);
      stopTerm();

      cloudMod.clearCloudLastPick();
      cloudMod.seedCloudLastPick({ harness: "claude", model: "opus" });
      expect(cloudMod.cloudLastPick()).toEqual({ harness: "claude", model: "opus" });
      cloudMod.clearCloudLastPick();
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("subagentFooter and scopedPageClient preserve exact key omission and filter routing", async () => {
    const env = setupDom();
    try {
      const [subMod, paneMod] = await importWithDom(() =>
        Promise.all([
          import("../src/agent-session/acpmux/subagents/subagentRows"),
          import("../src/agent-session/acpmux/paneView"),
        ]),
      );

      const footer = subMod.subagentFooter(
        { id: "sub-1", parent: null, name: "worker", state: "done", startedAt: 100, endedAt: 250 },
        [{ id: "r1", version: 1, at: 200, kind: "assistant", text: "Completed the task." }],
      );
      expect(footer?.kind).toBe("turnSummary");
      expect(footer?.durationMs).toBe(150);
      expect("turnWork" in footer!).toBe(false);

      const seenFilters: unknown[] = [];
      const base = {
        call: async () => undefined,
        subscribe: async (_stream: string, _onEvent: unknown, filter?: Record<string, unknown>) => {
          seenFilters.push(filter);
          return () => {};
        },
        handle: () => () => {},
      };
      const scoped = paneMod.scopedPageClient(base as never, "view-1");
      await scoped.subscribe("events", () => {});
      await scoped.subscribe("events", () => {}, { sessionId: "s1" });
      expect(seenFilters).toEqual([{ view: "view-1" }, { sessionId: "s1", view: "view-1" }]);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
