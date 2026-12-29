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

describe("Webviews Runtime Perf Wave 6F hot-path parity", () => {
  test("worktreeSetupStore, passwords/model, and treeMotion preserve exact parity and fresh sort copies", async () => {
    const env = setupDom();
    try {
      const [
        { rememberWorktreeSetup, forgetWorktreeSetup },
        { sortPasskeys, sortExceptions },
        { rowVisual, TREE_ARMS, startFolder },
      ] = await importWithDom(() =>
        Promise.all([
          import("../src/agent-session/acpmux/worktreeSetupStore"),
          import("../src/pages/passwords/model"),
          import("../src/agent-session/acpmux/changes/treeMotion"),
        ]),
      );

      const noPort = rememberWorktreeSetup("/tmp/wt-a", { state: "running" });
      expect(noPort).toEqual({ state: "running" });
      expect("port" in noPort!).toBe(false);
      forgetWorktreeSetup("/tmp/wt-a");

      const withPort = rememberWorktreeSetup("/tmp/wt-b", { state: "running", port: 8080 });
      expect(withPort).toEqual({ state: "running", port: 8080 });
      forgetWorktreeSetup("/tmp/wt-b");

      const onePasskey = [{ id: "1", rp_id: "b.com", user_name: "u" } as never];
      const sortedOne = sortPasskeys(onePasskey);
      expect(sortedOne).not.toBe(onePasskey);
      expect(sortedOne).toEqual(onePasskey);

      const oneExc = [{ site: "a.com" } as never];
      expect(sortExceptions(oneExc)).not.toBe(oneExc);

      const arm = TREE_ARMS.a;
      const folderA = startFolder(
        undefined,
        { path: "src", open: true, height: 100, travel: 100, top: 0, rowHeight: 24 },
        arm,
        0,
      );
      const folderB = startFolder(
        undefined,
        { path: "src/sub", open: true, height: 48, travel: 48, top: 24, rowHeight: 24 },
        arm,
        0,
      );
      const vSorted = rowVisual({ path: "src/sub/file.ts", top: 48, height: 24 }, [folderA, folderB], arm, 50);
      const vUnsorted = rowVisual({ path: "src/sub/file.ts", top: 48, height: 24 }, [folderB, folderA], arm, 50);
      expect(vSorted).toEqual(vUnsorted);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("continueIn preserves exact state filtering for draft/starting vs completed", async () => {
    const env = setupDom();
    try {
      const { reviewingHandoff } = await importWithDom(() => import("../src/agent-session/acpmux/handoff/continueIn"));

      expect(
        reviewingHandoff({
          sessionId: "s1",
          handoff: { record: { state: "draft", target: { sessionId: "s1" } } },
        } as never),
      ).toBe(true);
      expect(
        reviewingHandoff({
          sessionId: "s1",
          handoff: { record: { state: "completed", target: { sessionId: "s1" } } },
        } as never),
      ).toBe(false);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
