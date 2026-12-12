// A Models row's mark is its provider's: Antigravity is Google's (the Gemini mark), never OpenAI's.
import { expect, test } from "bun:test";
import "./testCatalog";
import { agentBrand } from "../../agent-session/shared/agentBrand";
import { markOf } from "./components/modelConnections";

test("an Antigravity sign-in draws Google's mark, not OpenAI's", () => {
  const mark = markOf({ kind: "native-login", provider: "antigravity" });
  expect(agentBrand(mark)).toBe("gemini");
  expect(mark).not.toBe("openai");
});

test("ChatGPT and Claude sign-ins keep their own marks", () => {
  expect(markOf({ kind: "codex-login", provider: "openai" })).toBe("openai");
  expect(markOf({ kind: "chatgpt-plan", provider: "openai" })).toBe("openai");
  expect(markOf({ kind: "claude-login", provider: "anthropic" })).toBe("claude");
});
