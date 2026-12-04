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

const { lastHarnessOf, lastModel, lastPick, rememberHarnessPick, rememberPick, seedLastPicks } = await import(
  "../src/agent-session/acpmux/lastPick"
);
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

// cmux#74125: in a started chat, Claude Code on claude-sr2 with Opus, then Antigravity, then back to
// Claude Code opened on the plain Claude Code route and its default model: only a New Tab's pick was
// remembered. A started chat's pick is its harness's own, and never the next New Tab's start.
test("a started chat's pick is its harness's own last choice, and never the New Tab's start", () => {
  const sent: Record<string, unknown>[] = [];
  const record = (_method: string, params: Record<string, unknown>) => {
    sent.push(params);
    return Promise.resolve(undefined);
  };
  rememberPick({ harness: "claude", model: "claude-sonnet-5-5" }, "/work", post);
  rememberHarnessPick({ harness: "claude-sr2", model: "claude-opus-5-5" }, record);
  rememberHarnessPick({ harness: "agy", model: "gemini-4-pro" }, record);
  expect(lastHarnessOf(["claude", "claude-sr2"])).toBe("claude-sr2");
  expect(lastModel("claude-sr2")).toBe("claude-opus-5-5");
  expect(lastModel("agy")).toBe("gemini-4-pro");
  // The New Tab still starts where the New Tab last picked.
  expect(lastPick("/work")).toEqual({ harness: "claude", model: "claude-sonnet-5-5" });
  expect(lastPick()).toEqual({ harness: "claude", model: "claude-sonnet-5-5" });
  // An account or launch row names no model: the harness keeps the one last picked on it.
  rememberHarnessPick({ harness: "claude-sr2" }, record);
  expect(lastModel("claude-sr2")).toBe("claude-opus-5-5");
  // The app keeps it in its per-harness picks only (NewTabChoiceMemory).
  expect(sent.at(-1)).toEqual({ agent: "claude-sr2", model: "claude-opus-5-5", scope: "harness" });
});
