// Leaving a harness and coming back starts on the model it last ran, and a family tab opens on the
// route picked last in it: Claude Code on Opus, then OpenCode, then Claude Code again is Opus.
import { beforeAll, beforeEach, expect, test } from "bun:test";

const store = new Map<string, string>();
beforeAll(() => {
  (globalThis as Record<string, unknown>).localStorage ??= {
    getItem: (key: string) => store.get(key) ?? null,
    setItem: (key: string, value: string) => void store.set(key, value),
    removeItem: (key: string) => void store.delete(key),
    clear: () => store.clear(),
  };
});

const { lastHarnessOf, lastModel, rememberPick, seedLastPicks } = await import("../src/agent-session/acpmux/lastPick");
const post = () => Promise.resolve(undefined);

beforeEach(() => {
  globalThis.localStorage.clear();
});

test("coming back to a harness keeps the model last picked on it", () => {
  rememberPick({ harness: "claude", model: "claude-opus-5-5" }, "/work", post);
  rememberPick({ harness: "opencode", model: "openrouter/kimi-k3" }, "/work", post);
  expect(lastModel("claude", "/work")).toBe("claude-opus-5-5");
  expect(lastModel("claude")).toBe("claude-opus-5-5");
  // A pick of the harness that names no model (its rail row) keeps that model.
  rememberPick({ harness: "claude" }, "/work", post);
  expect(lastModel("claude", "/work")).toBe("claude-opus-5-5");
  expect(lastModel("opencode", "/work")).toBe("openrouter/kimi-k3");
});

test("a family tab's route is the one picked last", () => {
  rememberPick({ harness: "claude-sr2", model: "claude-opus-5-5" }, undefined, post);
  rememberPick({ harness: "claude", model: "claude-sonnet-5-5" }, undefined, post);
  rememberPick({ harness: "opencode", model: "openrouter/kimi-k3" }, undefined, post);
  expect(lastHarnessOf(["claude", "claude-sr2"])).toBe("claude");
  rememberPick({ harness: "claude-sr2", model: "claude-opus-5-5" }, undefined, post);
  rememberPick({ harness: "opencode", model: "openrouter/kimi-k3" }, undefined, post);
  expect(lastHarnessOf(["claude", "claude-sr2"])).toBe("claude-sr2");
  expect(lastHarnessOf(["codex"])).toBeUndefined();
});

test("the app's copy brings each harness's model back after a relaunch", () => {
  seedLastPicks({
    global: { harness: "opencode", model: "openrouter/kimi-k3" },
    folders: [],
    harnesses: [
      { harness: "claude", model: "claude-opus-5-5" },
      { harness: "opencode", model: "openrouter/kimi-k3" },
    ],
  });
  expect(lastModel("claude")).toBe("claude-opus-5-5");
  expect(lastHarnessOf(["claude", "opencode"])).toBe("opencode");
});
