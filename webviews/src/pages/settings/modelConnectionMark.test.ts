import { expect, test } from "bun:test";
import "./testCatalog";
import { agentBrand } from "../../agent-session/shared/agentBrand";
import { markOf } from "./components/modelConnections";

test("Antigravity and Gemini CLI sign-ins keep their distinct marks", () => {
  expect(agentBrand(markOf({ kind: "native-login", provider: "antigravity" }))).toBe("antigravity");
  expect(agentBrand(markOf({ kind: "native-login", provider: "gemini" }))).toBe("gemini");
});

test("an older daemon's OpenAI fallback preserves the Antigravity mark", () => {
  const mark = markOf({ kind: "native-login", provider: "openai", id: "antigravity-login" });
  expect(mark).not.toBe("openai");
  expect(agentBrand(mark)).toBe("antigravity");
});

test("ChatGPT and Claude sign-ins keep their own marks", () => {
  expect(markOf({ kind: "codex-login", provider: "openai" })).toBe("openai");
  expect(markOf({ kind: "chatgpt-plan", provider: "openai" })).toBe("openai");
  expect(markOf({ kind: "claude-login", provider: "anthropic" })).toBe("claude");
});
