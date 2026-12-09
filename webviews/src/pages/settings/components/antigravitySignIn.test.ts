// Settings > Accounts' Antigravity row (Leo, 2026-12-08: Antigravity is badly broken on his install): it draws
// Antigravity's own mark, never the route provider's (OpenAI's), and an older daemon's fallback is
// the harness's own sign-in.
import { expect, test } from "bun:test";
import { markOf } from "./modelConnections";
import { terminalSignIn } from "./useSettingsSignIn";

test("a sign-in that serves one agent family draws that agent's mark", () => {
  expect(markOf({ kind: "subscription", provider: "openai", families: ["antigravity"] })).toBe("antigravity");
  expect(markOf({ kind: "native-login", provider: "antigravity", families: ["antigravity"] })).toBe("antigravity");
  expect(markOf({ kind: "subscription", provider: "anthropic", families: ["claude"] })).toBe("claude");
  expect(markOf({ kind: "codex-login", provider: "openai", families: ["codex"] })).toBe("openai");
  // An API key keeps its provider's mark.
  expect(markOf({ kind: "api-key", provider: "openai", families: ["antigravity"] })).not.toBe("antigravity");
});

test("an older daemon's fallback for an own-login CLI is its harness sign-in", () => {
  expect(terminalSignIn("antigravity", null)).toEqual({ action: "signIn", id: "antigravity" });
  expect(terminalSignIn("codex", null)).toEqual({ action: "accountAdd", family: "codex", way: "new" });
  expect(terminalSignIn("claude", "claude-2")).toEqual({ action: "accountSignIn", account: "claude-2" });
});
