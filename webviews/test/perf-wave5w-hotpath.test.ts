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
  bind("HTMLAnchorElement", dom.window.HTMLAnchorElement);
  bind("Node", dom.window.Node);
  bind("Event", dom.window.Event);
  bind("CustomEvent", dom.window.CustomEvent);
  return { dom, saved };
}

describe("runtime perf wave 5W hot-path parity & key omission", () => {
  test("initializeParams, startFromContext, trustRefusal, and harnessRefusal preserve key omission", async () => {
    const env = setupDom();
    try {
      const [{ initializeParams, FRAME_CODEC }, { startFromContext }, { trustRefusal, harnessRefusal }] =
        await Promise.all([
          importWithDom(() => import("../src/agent-session/acpmux/initializeParams")),
          importWithDom(() => import("../src/agent-session/acpmux/newtab/startHint")),
          importWithDom(() => import("../src/agent-session/acpmux/direct/refusals")),
        ]);

      const plainInit = initializeParams();
      expect("compression" in plainInit._meta.acpmux).toBe(false);
      const compressedInit = initializeParams({ compression: true });
      expect(compressedInit._meta.acpmux.compression).toEqual([FRAME_CODEC]);

      const noCwd = startFromContext({ chooseFolder: true });
      expect(noCwd).toEqual({ newSession: true, chooseFolder: true });
      expect("projectDraft" in noCwd!).toBe(false);
      const withCwd = startFromContext({ cwd: "/tmp/proj", chooseFolder: false });
      expect(withCwd).toEqual({ newSession: true, projectDraft: "/tmp/proj", chooseFolder: false });

      const bareTrust = trustRefusal({ reason: "trust.pending" });
      expect(bareTrust).toEqual({ reason: "trust.pending" });
      expect("cwd" in bareTrust!).toBe(false);
      expect(trustRefusal({ reason: "trust.untrusted", cwd: "/tmp/x" })).toEqual({
        reason: "trust.untrusted",
        cwd: "/tmp/x",
      });

      expect(harnessRefusal(undefined)).toBeUndefined();
      expect(harnessRefusal({ unavailable: "missing", probeError: "err" })).toBe("missing");
      expect(harnessRefusal({ unavailable: "", probeError: "err" })).toBe("err");
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("menuPartAt, mergeWorkflowAgents, and opensBesideRows preserve exact behavior", async () => {
    const env = setupDom();
    try {
      const [{ menuPartAt }, { mergeWorkflowAgents }, { opensBesideRows }] = await Promise.all([
        importWithDom(() => import("../src/agent-session/acpmux/conversation/menuParts")),
        importWithDom(() => import("../src/agent-session/acpmux/subagents/workflowAgents")),
        importWithDom(() => import("../src/agent-session/acpmux/header/sideChatRow")),
      ]);

      const a = env.dom.window.document.createElement("a");
      a.href = "https://example.com/chat";
      a.setAttribute("data-open-session", "s-1");
      const partPlain = menuPartAt(a as unknown as Element);
      expect(partPlain).toEqual({ session: "s-1", link: "https://example.com/chat" });
      expect("sender" in partPlain!).toBe(false);

      a.setAttribute("data-open-session-sender", "");
      expect(menuPartAt(a as unknown as Element)).toEqual({
        session: "s-1",
        sender: true,
        link: "https://example.com/chat",
      });

      const merged = mergeWorkflowAgents(undefined, [{ index: 0, label: "A", cached: true }]);
      const updated = mergeWorkflowAgents(merged, [{ index: 0, state: "running", cached: false }]);
      expect(updated?.get(0)).toEqual({ index: 0, label: "A", state: "running" });
      expect("cached" in updated!.get(0)!).toBe(false);

      const t = ((k: string) => k) as never;
      const withoutSide = opensBesideRows(
        { sideChat: undefined, quick: false },
        { terminal: () => {}, browser: () => {} },
        t,
      );
      expect(withoutSide.map((r) => r.key)).toEqual(["newTerminal", "newBrowser"]);
      const withSide = opensBesideRows(
        { sideChat: { key: "sideChat", label: "Side", icon: "agent.chat.new", onSelect: () => {} }, quick: false },
        { terminal: () => {}, browser: () => {} },
        t,
      );
      expect(withSide.map((r) => r.key)).toEqual(["sideChat", "newTerminal", "newBrowser"]);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
