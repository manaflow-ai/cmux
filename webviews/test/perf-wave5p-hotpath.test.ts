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

describe("Wave 5P hot-path allocation & key-omission parity", () => {
  test("inlineThoughtRows preserves assistantPhase, streaming omission, and thought rows", async () => {
    const env = setupDom();
    try {
      const { inlineThoughtRows } = await importWithDom(
        () => import("../src/agent-session/acpmux/conversation/inlineThoughts"),
      );
      const rows = inlineThoughtRows({
        id: "m-1",
        version: 1,
        at: 100,
        kind: "assistant",
        assistantPhase: "final_answer",
        text: "First part\n<think>\nreasoning\n</think>\nFinal answer",
      });
      expect(rows?.length).toBe(3);
      expect(rows?.[0]?.assistantPhase).toBe("commentary");
      expect(rows?.[0] && "streaming" in rows[0]).toBe(false);
      expect(rows?.[1]?.kind).toBe("activity");
      expect(rows?.[1] && "streaming" in rows[1]).toBe(false);
      expect(rows?.[2]?.id).toBe("m-1");
      expect(rows?.[2]?.assistantPhase).toBe("final_answer");

      const streamingRows = inlineThoughtRows({
        id: "m-2",
        version: 1,
        at: 200,
        kind: "assistant",
        streaming: true,
        text: "<think>\nthinking\n</think>\nanswering",
      });
      expect(streamingRows?.[0]?.streaming).toBe(false);
      expect(streamingRows?.[1]?.streaming).toBe(true);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("githubCloudSetup and cloudV2Place preserve exact optional key omission", async () => {
    const env = setupDom();
    try {
      const { githubCloudSetupStateFromStatus, applyGitHubCloudSetupChoice } = await importWithDom(
        () => import("../src/agent-session/acpmux/githubCloudSetup"),
      );
      const { cloudV2PlaceState } = await importWithDom(() => import("../src/agent-session/acpmux/cloudV2Place"));

      const empty = githubCloudSetupStateFromStatus(undefined);
      expect(empty).toEqual({ useMyGitHubLogin: false, appConnected: false });
      expect("githubAuthMode" in empty).toBe(false);
      expect("localAccount" in empty).toBe(false);

      const patched = applyGitHubCloudSetupChoice(empty, "app");
      expect(patched.githubAuthMode).toBe("app");
      expect(patched.useMyGitHubLogin).toBe(false);

      const place = cloudV2PlaceState(undefined, "s-1", undefined, undefined, { lab: false, now: 100 });
      expect(place).toEqual({ mode: "local", at: "local", modes: ["local", "cloud"] });
      expect(place && "cloudName" in place).toBe(false);
      expect(place && "move" in place).toBe(false);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);

  test("ShellRuns start preserves cwd and sessionId omission parity", async () => {
    const env = setupDom();
    try {
      const { ShellRuns } = await importWithDom(() => import("../src/agent-session/acpmux/shell/shellRuns"));
      const calls: Array<{ method: string; params: Record<string, unknown> }> = [];
      const native = async <T>(method: string, params?: Record<string, unknown>): Promise<T> => {
        calls.push({ method, params: params ?? {} });
        if (method === "shell.run") return { id: "host-1" } as T;
        return { chunks: [], exit: { code: 0 } } as T;
      };
      const runs = new ShellRuns(native, () => 1234);
      const run = runs.start("echo hi", {});
      await Promise.resolve();
      await Promise.resolve();
      expect(run.command).toBe("echo hi");
      expect("cwd" in run).toBe(false);
      expect("sessionId" in run).toBe(false);
      expect(calls[0]?.method).toBe("shell.run");
      expect(calls[0]?.params).toEqual({ command: "echo hi" });
      expect("cwd" in (calls[0]?.params ?? {})).toBe(false);
    } finally {
      await teardownDom(env.saved, { window: env.dom.window });
    }
  }, 15_000);
});
