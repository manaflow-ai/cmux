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

describe("Wave 5R hot-path allocation & key-omission parity", () => {
  test("snapReserve, subsessionLimits, and subagentTarget preserve exact output and key omission", async () => {
    const env = setupDom();
    try {
      const { snapReserve } = await importWithDom(() => import("../src/agent-session/acpmux/place/autoReserveModel"));
      const { subsessionLimits } = await importWithDom(() => import("../src/agent-session/acpmux/subsessionLimits"));
      const { subagentTarget, workflowAgentTarget } = await importWithDom(
        () => import("../src/agent-session/acpmux/subagents/subagentMessage"),
      );

      expect(snapReserve(0.75)).toBe(0.75);
      expect(snapReserve(0.6)).toBe(0.5);
      expect(snapReserve(0.1)).toBe(0);
      expect(snapReserve(-1)).toBe(0);

      const limits = subsessionLimits({ maxRunning: 8, maxRunningSource: "invalid" });
      expect(limits).toEqual({ maxRunning: 8 });
      expect(limits && "maxRunningSource" in limits).toBe(false);
      expect(limits && "running" in limits).toBe(false);
      expect(limits && "queued" in limits).toBe(false);

      const fullLimits = subsessionLimits({ maxRunning: 4, maxRunningSource: "session", running: 2, queued: 1 });
      expect(fullLimits).toEqual({ maxRunning: 4, maxRunningSource: "session", running: 2, queued: 1 });

      const t1 = subagentTarget({ id: "sub-1", name: "Helper", task: undefined, agentId: undefined }, "claude");
      expect(t1).toEqual({ name: "Helper", claude: true });
      expect("id" in t1).toBe(false);

      const t2 = workflowAgentTarget({}, "Fallback");
      expect(t2).toEqual({ name: "Fallback", claude: false });
      expect("id" in t2).toBe(false);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("extensionCommands and editRun omit unset optional keys cleanly", async () => {
    const env = setupDom();
    try {
      const { extensionCommandsFrom, withExtensionCommands } = await importWithDom(
        () => import("../src/agent-session/acpmux/composer/extensionCommands"),
      );
      const { editRun } = await importWithDom(() => import("../src/pages/settings/components/cloudEnvironmentRun"));

      const parsed = extensionCommandsFrom({
        commands: [
          { name: "deploy", insert: "/deploy", description: "Deploy app" },
          { name: "lint", insert: "/lint", hint: "fast", extension: "ext-1" },
        ],
      });
      expect(parsed.length).toBe(2);
      expect("hint" in parsed[0]!).toBe(false);
      expect("extension" in parsed[0]!).toBe(false);
      expect(parsed[1]?.hint).toBe("fast");
      expect(parsed[1]?.extension).toBe("ext-1");

      const merged = withExtensionCommands([{ name: "deploy", insert: "/deploy", description: "Built-in" }], parsed);
      expect(merged.map((c) => c.name)).toEqual(["deploy", "lint"]);

      const unchanged = editRun(
        {
          id: "env-1",
          name: "Prod",
          repo: "org/repo",
          setup_script: "npm i",
          env: [],
          status: "ready",
          error: null,
          log_tail: null,
        },
        { name: "Prod", repo: "org/repo", setup_script: "npm i", env: [] },
      );
      expect(unchanged).toEqual({ action: "save", id: "env-1" });
      expect("name" in unchanged).toBe(false);
      expect("repo" in unchanged).toBe(false);
      expect("setup_script" in unchanged).toBe(false);
      expect("env" in unchanged).toBe(false);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
