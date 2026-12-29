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
  bind("localStorage", dom.window.localStorage);
  bind("Node", dom.window.Node);
  bind("Event", dom.window.Event);
  bind("CustomEvent", dom.window.CustomEvent);
  return { dom, saved };
}

describe("runtime perf wave 5Y hot-path parity & key omission", () => {
  test("configuredRule, diffFileOpenCall, and setupConnect preserve optional key omission", async () => {
    const env = setupDom();
    try {
      const [{ configuredRule }, { diffFileOpenCall, DIFF_OPEN_FILE_OP }, { setupConnect }] = await Promise.all([
        importWithDom(() => import("../src/agent-session/acpmux/session-info/commandLabelSettings")),
        importWithDom(() => import("../src/diff-viewer/openFile")),
        importWithDom(() => import("../src/agent-session/acpmux/claudeConnect")),
      ]);

      const matchOnly = configuredRule({ label: "Deploy {0}", match: "deploy" }, 0);
      expect(matchOnly).toBeDefined();
      expect("program" in matchOnly!).toBe(false);
      const readNoLink = matchOnly!.read(["deploy", "prod"]);
      expect(readNoLink).toEqual({ text: "Deploy deploy" });
      expect("link" in readNoLink!).toBe(false);

      const withLink = configuredRule(
        { label: "PR {1}", program: ["gh", "  "], match: "pr (\\d+)", link: "https://example.com/{1}" },
        1,
      );
      expect(withLink?.program).toEqual(["gh"]);
      expect(withLink?.read(["gh", "pr", "42"])).toEqual({
        text: "PR 42",
        link: { url: "https://example.com/42" },
      });

      const calls: unknown[] = [];
      const call = diffFileOpenCall(
        {
          call: async (_op: string, params: unknown) => {
            calls.push(params);
          },
        } as never,
        [DIFF_OPEN_FILE_OP],
      );
      await call!("a.ts");
      await call!("b.ts", 12, "editor");
      expect(calls[0]).toEqual({ path: "a.ts", where: "tab" });
      expect("line" in (calls[0] as Record<string, unknown>)).toBe(false);
      expect(calls[1]).toEqual({ path: "b.ts", where: "editor", line: 12 });

      const connect = setupConnect(
        { family: "claude", reason: "missing", action: "openSettings" } as never,
        false,
        () => {},
      );
      expect(connect).toBeDefined();
      expect("cancel" in connect!).toBe(false);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("loadChatChips and accountUsage bars preserve optional key omission", async () => {
    const env = setupDom();
    try {
      const [{ rememberChatChips, loadChatChips, forgetChatChipsCacheForTests }, { usageCells }] = await Promise.all([
        importWithDom(() => import("../src/agent-session/acpmux/chatChipMemory")),
        importWithDom(() => import("../src/pages/shared/accountUsage")),
      ]);

      forgetChatChipsCacheForTests();
      rememberChatChips("s-bare", { harness: "claude", model: "sonnet" });
      const bare = loadChatChips("s-bare");
      expect(bare).toEqual({ harness: "claude", model: "sonnet" });
      expect("effort" in bare!).toBe(false);

      rememberChatChips("s-effort", { harness: "claude", model: "sonnet", effort: "high" });
      expect(loadChatChips("s-effort")).toEqual({ harness: "claude", model: "sonnet", effort: "high" });

      const bars = usageCells(
        [
          { id: "session", usedPercent: 50, resetsAt: 100 },
          { id: "weekly", usedPercent: 25, resetsAt: 500 },
        ],
        200,
      );
      expect(bars).toHaveLength(2);
      expect("resetsAt" in bars[0]!).toBe(false);
      expect(bars[1]?.resetsAt).toBe(500);
      forgetChatChipsCacheForTests();
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
