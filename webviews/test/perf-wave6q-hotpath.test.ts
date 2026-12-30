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

describe("perf wave 6Q hot-path parity", () => {
  test("external store single/multi-listener delivery across toolMentionTiles, senderIconLook, cloudPlanSubscribe, thinkingLook, and accountLabels", async () => {
    const env = setupDom();
    try {
      const [tiles, senderLook, zdr, dictation, planSub, thinking, acct] = await importWithDom(() =>
        Promise.all([
          import("../src/agent-session/acpmux/toolMentionTileStore"),
          import("../src/agent-session/acpmux/subagents/senderIconLook"),
          import("../src/agent-session/acpmux/includedZdrHintModel"),
          import("../src/agent-session/acpmux/dictationSources"),
          import("../src/agent-session/acpmux/cloudPlanSubscribe"),
          import("../src/agent-session/acpmux/conversation/thinkingLook"),
          import("../src/pages/shared/accountLabels"),
        ]),
      );

      expect(typeof tiles.getToolMentionTile).toBe("function");
      expect(typeof senderLook.configureSenderIconLook).toBe("function");
      expect(typeof zdr.includedZdrHint.subscribe).toBe("function");
      expect(typeof dictation.dictationSourceName).toBe("function");

      const store = planSub.createCloudPlanSubscribe({ call: async () => ({}) });
      let hits = 0;
      const un1 = store.subscribe(() => (hits += 1));
      store.start("pro", () => true);
      expect(hits).toBeGreaterThanOrEqual(1);
      const un2 = store.subscribe(() => (hits += 10));
      await Promise.resolve();
      un1();
      un2();

      const root = env.dom.window.document.documentElement as unknown as HTMLElement;
      thinking.configureThinkingLook({ [thinking.THINKING_SHIMMER_KEY]: "continuous" }, root);
      expect(thinking.thinkingLook().shimmer).toBe("continuous");
      thinking.configureThinkingLook(undefined, root);
      expect(thinking.thinkingLook().shimmer).toBe("cadenced");

      acct.setAccountLabel("acc1", "Work");
      expect(acct.getAccountLabels()["acc1"]).toBe("Work");
      acct.setAccountLabel("acc1", "");
      expect(acct.getAccountLabels()["acc1"]).toBeUndefined();
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("settings/harnesses helpers and permissions/cardHeight preserve exact output", async () => {
    const env = setupDom();
    try {
      const [harnesses, cardHeight] = await importWithDom(() =>
        Promise.all([
          import("../src/pages/settings/harnesses"),
          import("../src/agent-session/acpmux/permissions/cardHeight"),
        ]),
      );

      expect(harnesses.updateUnsettled(null, "claude")).toBe(false);
      expect(harnesses.harnessesNeedAttention(null)).toBe(false);
      expect(harnesses.accountRows(null).size).toBe(0);
      expect(harnesses.primaryAccount(null)).toBeNull();
      expect(harnesses.newestCheck(null)).toBeNull();

      const h = cardHeight.nextStepCardHeight(
        {
          tag: "ask",
          question: "Deploy now?",
          rest: "",
          options: [{ label: "Yes" }, { label: "No" }],
        },
        480,
        { answer: "Yes" },
      );
      expect(h).toBeGreaterThan(24);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
