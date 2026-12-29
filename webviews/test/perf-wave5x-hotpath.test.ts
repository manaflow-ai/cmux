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
  bind("Node", dom.window.Node);
  bind("Event", dom.window.Event);
  bind("CustomEvent", dom.window.CustomEvent);
  return { dom, saved };
}

describe("runtime perf wave 5X hot-path parity & key omission", () => {
  test("autoResumeStatus, readingLookValues, readWake, and cloudV2CatalogOf preserve key omission", async () => {
    const env = setupDom();
    try {
      const [{ autoResumeStatus }, { readingLookValues }, { readWake }, { cloudV2CatalogOf }, { newSlotMemory }] =
        await Promise.all([
          importWithDom(() => import("../src/agent-session/acpmux/autoResumeStatus")),
          importWithDom(() => import("../src/agent-session/acpmux/readingLook.experiment")),
          importWithDom(() => import("../src/agent-session/acpmux/pane/wake")),
          importWithDom(() => import("../src/agent-session/acpmux/cloudV2Catalog")),
          importWithDom(() => import("../src/agent-session/acpmux/composer/sendSlotGlyphModel")),
        ]);

      const retryOnly = autoResumeStatus({ attempt: 1, of: 3, reason: "rate" }, undefined);
      expect(retryOnly?.retry).toBeDefined();
      expect("attempt" in retryOnly!).toBe(false);
      expect(autoResumeStatus(undefined, 2)).toEqual({ attempt: 2 });
      expect(autoResumeStatus(undefined, undefined)).toBeUndefined();

      const saved = { custom: 1 };
      expect(readingLookValues(saved, "off")).toBe(saved);
      const typeOnly = readingLookValues(saved, "type");
      expect("agentPane.display.width" in typeOnly).toBe(false);
      expect(readingLookValues(saved, "reading")["agentPane.display.width"]).toBe(720);

      const bareWake = readWake({ shell: false });
      expect(bareWake).toBeDefined();
      expect("subagentPane" in bareWake!).toBe(false);
      expect(readWake({ subagentPane: "sa-1" })?.subagentPane).toBe("sa-1");

      const okCat = cloudV2CatalogOf({ _meta: { "cmux.cloud": { catalog: { snapshots: [] } } } });
      expect(okCat).toEqual({ snapshots: [] });
      expect("error" in okCat!).toBe(false);
      expect(
        cloudV2CatalogOf({ _meta: { "cmux.cloud": { catalog: { snapshots: [], error: "offline" } } } })?.error,
      ).toBe("offline");

      const noScope = newSlotMemory();
      expect("scope" in noScope).toBe(false);
      expect(newSlotMemory("chat-1").scope).toBe("chat-1");
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("paneContext, agentSideRows, recordSteer, and subagentChipFacts preserve exact behavior", async () => {
    const env = setupDom();
    try {
      const [{ paneContext }, { agentSideRows }, { recordSteer }, { subagentChipFacts }] = await Promise.all([
        importWithDom(() => import("../src/agent-session/acpmux/paneContext")),
        importWithDom(() => import("../src/agent-session/acpmux/session-info/agentSide")),
        importWithDom(() => import("../src/agent-session/acpmux/steerQueue/log")),
        importWithDom(() => import("../src/agent-session/acpmux/subagents/subagentForkChipsModel")),
      ]);

      const ctxNoCwd = paneContext({ rows: [], sessions: [], sessionId: undefined });
      expect(ctxNoCwd).toEqual({ urls: [] });
      expect("cwd" in ctxNoCwd).toBe(false);

      const t = ((key: string, params?: Record<string, unknown>) =>
        params ? `${key}:${JSON.stringify(params)}` : key) as never;
      const rows = agentSideRows(t, { seq: 1, held: 2, needYou: 0 }, []);
      expect(rows.length).toBe(1);
      expect("detail" in rows[0]!).toBe(false);

      const log = recordSteer([], { sessionId: "s1", act: "steer", text: "x".repeat(320), at: 1 });
      expect(log[0]?.text?.length).toBe(280);

      const facts = subagentChipFacts(
        { chat: "Main", family: "claude", models: [], modes: [], subagentModel: "sonnet", canFork: false },
        t,
      );
      expect(facts.model).toBe("Sonnet");
      expect("mode" in facts).toBe(false);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
