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

describe("Webviews Runtime Perf Wave 6A hot-path parity", () => {
  test("inlineMedia, managedBy, cloudStartOpened, and permissions protocol preserve exact optional keys", async () => {
    const env = setupDom();
    try {
      const [{ imageOnlyItems }, { managedBy }, { cloudStartClockFor }, { permissionGroups }] = await importWithDom(
        () =>
          Promise.all([
            import("../src/agent-session/acpmux/conversation/inlineMedia"),
            import("../src/agent-session/acpmux/managedBy"),
            import("../src/agent-session/acpmux/cloudStartOpened"),
            import("../src/agent-session/acpmux/permissions/protocol"),
          ]),
      );

      const unlabelled = imageOnlyItems("![shot](/tmp/a.png)");
      expect(unlabelled).toEqual([{ src: "/tmp/a.png", alt: "shot" }]);
      expect("label" in unlabelled![0]!).toBe(false);

      const labelled = imageOnlyItems("Before: ![shot](/tmp/a.png)");
      expect(labelled).toEqual([{ src: "/tmp/a.png", alt: "shot", label: "Before" }]);

      const parentOnlyTitle = managedBy("child", [
        { sessionId: "child", startedBy: "parent" },
        { sessionId: "parent", displayTitle: "Parent Chat" },
      ]);
      expect(parentOnlyTitle).toEqual({ kind: "agent", name: "Parent Chat", sessionId: "parent" });
      expect("signs" in parentOnlyTitle!).toBe(false);

      const parentWithSigns = managedBy("child", [
        { sessionId: "child", startedBy: "parent" },
        { sessionId: "parent", displayTitle: "Parent Chat", name: "parent-a", shortName: "p" },
      ]);
      expect(parentWithSigns).toEqual({
        kind: "agent",
        name: "Parent Chat",
        sessionId: "parent",
        signs: ["parent-a", "p"],
      });

      const idleClock = cloudStartClockFor(
        { key: "k1", task: "hi", state: "starting", opened: true, startedAt: 1000 },
        { sessionId: "s1", rows: [{ kind: "user", at: 1 }], isWorking: false },
      );
      expect(idleClock).toEqual({ sessionId: "s1", startedAt: 1000 });
      expect("worked" in idleClock!).toBe(false);

      const workingClock = cloudStartClockFor(
        { key: "k1", task: "hi", state: "starting", opened: true, startedAt: 1000 },
        { sessionId: "s1", rows: [{ kind: "user", at: 1 }], isWorking: true },
      );
      expect(workingClock).toEqual({ sessionId: "s1", startedAt: 1000, worked: true });

      const basePayload = {
        groups: [],
        chatAllowance: { active: false, expires: "session_stop_or_daemon_restart" },
        coverage: { label: "acp_requests_only", isolation: "unverified", detail: "ok" },
        batching: { windowMs: 100, maxItems: 5, maxPendingGroups: 2, maxReceipts: 10 },
      };
      const noRefusal = permissionGroups(basePayload);
      expect("allowRefused" in noRefusal).toBe(false);
      const withRefusal = permissionGroups({ ...basePayload, allowRefused: "denied" });
      expect(withRefusal.allowRefused).toBe("denied");
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("usageLimits, savedPrompts, sendSlotTransitions, and cloud account migrationLater preserve parity", async () => {
    const env = setupDom();
    try {
      const [{ usageLimitsOf }, { promptsFrom }, { SLOT_TRANSITIONS }, { keepMigrationLater, migrationLater }] =
        await importWithDom(() =>
          Promise.all([
            import("../src/agent-session/acpmux/usageLimits"),
            import("../src/agent-session/acpmux/savedPrompts"),
            import("../src/agent-session/acpmux/composer/sendSlotTransitions"),
            import("../src/pages/cloud/account"),
          ]),
        );

      const minLimits = usageLimitsOf({ windows: [{ id: "session", usedPercent: 40 }] });
      expect(minLimits).toEqual({ windows: [{ id: "session", usedPercent: 40 }] });
      expect("plan" in minLimits!).toBe(false);
      expect("credits" in minLimits!).toBe(false);

      const fullLimits = usageLimitsOf({
        windows: [{ id: "session", usedPercent: 40 }],
        plan: " Pro ",
        credits: { unlimited: true },
      });
      expect(fullLimits).toEqual({
        windows: [{ id: "session", usedPercent: 40 }],
        plan: "Pro",
        credits: { unlimited: true },
      });

      const parsedPrompts = promptsFrom([
        { name: " A ", text: "body", source: "saved" },
        { name: "B", text: "body2", source: "settings", updatedAt: 42 },
      ]);
      expect(parsedPrompts).toEqual([
        { name: "A", text: "body", source: "saved" },
        { name: "B", text: "body2", source: "settings", updatedAt: 42 },
      ]);
      expect("updatedAt" in parsedPrompts[0]!).toBe(false);

      expect("morph" in SLOT_TRANSITIONS.states.idle.idle).toBe(false);

      keepMigrationLater("acct-a", undefined);
      const mem = new Map<string, string>();
      const store = {
        getItem: (k: string) => mem.get(k) ?? null,
        setItem: (k: string, v: string) => {
          mem.set(k, v);
        },
      };
      keepMigrationLater("acct-a", store);
      keepMigrationLater("acct-b", store);
      keepMigrationLater("acct-a", store);
      expect(migrationLater("acct-a", store)).toBe(true);
      expect(migrationLater("acct-b", store)).toBe(true);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
